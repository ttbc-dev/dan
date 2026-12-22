# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "digest"
require "rbconfig"
require "tmpdir"

class TestCustomRuleHost < Minitest::Test
  # A Process collaborator that records whether spawn was attempted —
  # proves a rejection happened before the child process existed
  # without stubbing adapter internals.
  class SpawnGuardProcess
    attr_reader :spawned

    def initialize
      @spawned = false
    end

    def spawn(*args)
      @spawned = true
      Process.spawn(*args)
    end

    def method_missing(name, *args, &block)
      Process.public_send(name, *args, &block)
    end

    def respond_to_missing?(name, include_private = false)
      Process.respond_to?(name, include_private) || super
    end
  end

  SCRIPTS = File.expand_path("fixtures/custom_rules", __dir__)
  REPO_A = Dan::Domain::RepositoryRef.new(host: "github.com", repository: "acme/widgets").freeze

  def script(name)
    File.join(SCRIPTS, name)
  end

  def ruby
    RbConfig.ruby
  end

  def issue
    Dan::Domain::Issue.new(
      ref: Dan::Domain::IssueRef.new(
        identity: Dan::Domain::IssueIdentity.new(repository: REPO_A, issue: "I_rule"),
        display_number: 11
      ),
      revision: "rev-1", content_digest: "a" * 64, title: "t", body: "b",
      labels: ["type:feature"], milestone: nil, state: :open, state_reason: nil,
      created_at: "2026-12-01T00:00:00Z", updated_at: "2026-12-01T00:00:00Z",
      in_flight: []
    )
  end

  def limits(max_request_bytes: 65_536, max_response_bytes: 65_536,
             max_wall_ms: 5000, max_stderr_bytes: 8192)
    Dan::Policy::RuleLimits.new(
      max_request_bytes: max_request_bytes, max_response_bytes: max_response_bytes,
      max_wall_ms: max_wall_ms, max_stderr_bytes: max_stderr_bytes
    )
  end

  def registration(script_name:, id: "custom/echo", version: 1, args: [],
                   env_allowlist: [], inputs: [], limit_overrides: {})
    Dan::Policy::CustomRule.new(
      id: id, version: version,
      argv: [ruby, script(script_name)] + args,
      env_allowlist: env_allowlist, inputs: inputs,
      limits: limits(**limit_overrides)
    )
  end

  def entry(id: "custom/echo", version: 1, config: {}, inputs: [])
    Dan::Policy::RuleEntry.new(type: id, version: version, params: config, when: nil)
  end

  def build_request(reg, rule_entry, facts: {})
    Dan::Readiness::Engine.build_request(issue, rule_entry, reg, facts)
  end

  def host(registrations, deadline_monotonic: nil, process: Process)
    Dan::Adapters::RuleHost.new(
      registrations: registrations, process: process, deadline_monotonic: deadline_monotonic
    )
  end

  def evaluate_with_engine(reg, rule_entry, facts: {}, deadline_monotonic: nil)
    readiness = Dan::Policy::ReadinessPolicy.new(rules: [rule_entry], allow_empty: false)
    Dan::Readiness::Engine.evaluate(
      issue, readiness, custom_rules: [reg], facts: facts,
      rule_host: host([reg], deadline_monotonic: deadline_monotonic)
    )
  end

  # Working user-defined rule through the common Rule Contract: PASS,
  # FAIL and UNKNOWN responses from a real registered executable.
  def test_working_user_defined_rule_through_engine
    reg = registration(script_name: "echo_rule.rb", inputs: ["labels"])
    passed = evaluate_with_engine(reg, entry(config: { "result" => "PASS" }), facts: { "labels" => ["x"] })

    assert_equal :ready, passed.outcome
    rule = passed.rules.first
    assert_equal :applicable, rule.applicability
    assert_equal :pass, rule.result
    assert_equal "custom_echo_ok", rule.reason_code
    assert_equal "I_rule", rule.evidence["issue"]
    assert_equal ["labels"], rule.evidence["facts"]
    refute_nil rule.external
    assert_equal "custom/echo", rule.external["executable"]["id"]
    assert_equal 1, rule.external["executable"]["version"]

    failed = evaluate_with_engine(reg, entry(config: { "result" => "FAIL" }), facts: { "labels" => ["x"] })
    assert_equal :not_ready, failed.outcome
    assert_equal :fail, failed.rules.first.result

    unknown = evaluate_with_engine(reg, entry(config: { "result" => "UNKNOWN" }), facts: { "labels" => ["x"] })
    assert_equal :unknown, unknown.outcome
    assert_equal :unknown, unknown.rules.first.result
  end

  # INV-002: no shell (literal argv), cleared environment plus allowlist,
  # and credential names never forwarded even when allowlisted.
  def test_no_shell_and_environment_allowlist
    marker = File.join(Dir.tmpdir, "dan-shell-marker-" + Process.pid.to_s)
    File.delete(marker) if File.exist?(marker)
    saved = {}
    %w[DAN_SECRET_MARKER GITHUB_TOKEN TAISAN_AUTHORITY RULES_HOME].each { |k| saved[k] = ENV[k] }
    ENV["DAN_SECRET_MARKER"] = "s3cret"
    ENV["GITHUB_TOKEN"] = "ghp_test_token"
    ENV["TAISAN_AUTHORITY"] = "authority"
    ENV["RULES_HOME"] = "allowed-value"

    begin
      reg = registration(
        script_name: "env_probe_rule.rb",
        env_allowlist: ["RULES_HOME", "GITHUB_TOKEN", "TAISAN_AUTHORITY", "DAN_SECRET_MARKER"]
      )
      result = evaluate_with_engine(reg, entry)
      assert_equal :ready, result.outcome
      evidence = result.rules.first.evidence

      assert_equal true, evidence["allowlisted_visible"]
      assert_equal "allowed-value", evidence["allowlisted_value"]
      assert_equal false, evidence["secret_visible"]
      assert_equal false, evidence["github_token_visible"]
      assert_equal false, evidence["taisan_visible"]
      assert_equal ["DAN_SECRET_MARKER", "GITHUB_TOKEN", "TAISAN_AUTHORITY"],
                   result.rules.first.external["observation"]["env_denied"]

      shell_arg = "; touch " + marker + " $(id)"
      echo_reg = registration(script_name: "echo_rule.rb", args: [shell_arg])
      echo_result = evaluate_with_engine(echo_reg, entry)
      assert_equal [shell_arg], echo_result.rules.first.evidence["argv"]
      refute File.exist?(marker)
    ensure
      saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
      File.delete(marker) if File.exist?(marker)
    end
  end

  # INV-003: request/response/stderr bounds are hard limits and yield
  # UNKNOWN; small stderr is counted but never retained.
  def test_numeric_bounds_fail_closed
    # Engine level: an over-limit request is rejected as request_too_large
    # before reaching the host.
    oversize_request = registration(
      script_name: "echo_rule.rb", limit_overrides: { max_request_bytes: 10 }
    )
    engine_result = evaluate_with_engine(oversize_request, entry)
    assert_equal :unknown, engine_result.outcome
    assert_equal "request_too_large", engine_result.rules.first.reason_code

    # Host level: a valid request (built under a generous limit) observed
    # against a registration whose max_request_bytes is smaller reaches
    # the host's own pre-spawn byte gate — and the guard collaborator
    # proves spawn was never reached.
    request = build_request(registration(script_name: "echo_rule.rb"), entry)
    small = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1,
      argv: [ruby, script("echo_rule.rb")],
      env_allowlist: [], inputs: [],
      limits: limits(max_request_bytes: 10)
    )
    spy = SpawnGuardProcess.new
    assert_nil host([small], process: spy).observe(request).response
    refute spy.spawned

    oversize_response = registration(
      script_name: "oversize_rule.rb", limit_overrides: { max_response_bytes: 1024 }
    )
    result = evaluate_with_engine(oversize_response, entry)
    assert_equal :unknown, result.outcome
    assert_equal "rule_observation_missing", result.rules.first.reason_code

    flood = registration(
      script_name: "stderr_flood_rule.rb", limit_overrides: { max_stderr_bytes: 128 }
    )
    flood_result = evaluate_with_engine(flood, entry)
    assert_equal :unknown, flood_result.outcome
    assert_equal "rule_observation_missing", flood_result.rules.first.reason_code

    small = registration(
      script_name: "stderr_small_rule.rb", limit_overrides: { max_stderr_bytes: 128 }
    )
    small_result = evaluate_with_engine(small, entry)
    assert_equal :ready, small_result.outcome
    assert_equal 5, small_result.rules.first.external["observation"]["stderr_bytes"]
    refute small_result.rules.first.external["observation"].key?("stderr")
  end

  # INV-004: deadline nesting, hanging child timeout, TERM-ignoring child
  # escalation, and expired outer deadlines failing before spawn.
  def test_deadline_nesting_and_timeout
    hang = registration(script_name: "hang_rule.rb", limit_overrides: { max_wall_ms: 150 })
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = evaluate_with_engine(hang, entry)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_equal :unknown, result.outcome
    assert_operator elapsed, :<, 3.0

    stubborn = registration(script_name: "stubborn_rule.rb", limit_overrides: { max_wall_ms: 100 })
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    stubborn_result = evaluate_with_engine(stubborn, entry)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert_equal :unknown, stubborn_result.outcome
    assert_operator elapsed, :<, 3.0

    # Already-expired outer deadline fails without spawning.
    echo = registration(script_name: "echo_rule.rb")
    request = build_request(echo, entry)
    expired = host(
      [echo], deadline_monotonic: Process.clock_gettime(Process::CLOCK_MONOTONIC) - 1.0
    )
    assert_nil expired.observe(request).response

    # Outer deadline shorter than max_wall_ms bounds the run.
    slow_hang = registration(script_name: "hang_rule.rb", limit_overrides: { max_wall_ms: 5000 })
    request2 = build_request(slow_hang, entry)
    short_host = host(
      [slow_hang], deadline_monotonic: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.2
    )
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_nil short_host.observe(request2).response
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.0
  end

  # The exchange deadline is a single absolute monotonic timestamp
  # clamped to the caller's outer deadline: a relative budget re-anchored
  # at a later clock read could drift past deadline_monotonic, so
  # effective_deadline must return min(now + max_wall_ms, outer) —
  # never a value above the outer deadline.
  def test_exchange_deadline_is_clamped_to_outer_deadline
    echo = registration(script_name: "echo_rule.rb", limit_overrides: { max_wall_ms: 300_000 })
    process = VirtualClockProcess.new
    host_instance = host([echo], process: process, deadline_monotonic: 0.05)

    assert_equal 0.05, host_instance.send(:effective_deadline, 300_000)

    # Without an outer deadline the budget is now + max_wall_ms.
    process2 = VirtualClockProcess.new
    host2 = host([echo], process: process2)
    assert_operator host2.send(:effective_deadline, 300_000), :>=, 300.0
  end

  # INV-005: forking rules leaving live group members are killed and
  # never trusted; unverified cleanup also fails closed.
  def test_process_group_cleanup
    Dir.mktmpdir do |dir|
      pid_file = File.join(dir, "child.pid")
      forking = registration(
        script_name: "forking_rule.rb", args: [pid_file],
        limit_overrides: { max_wall_ms: 2000 }
      )
      result = evaluate_with_engine(forking, entry)
      assert_equal :unknown, result.outcome
      assert_equal "rule_observation_missing", result.rules.first.reason_code

      pid = Integer(File.read(pid_file).strip)
      gone = false
      50.times do
        begin
          Process.kill(0, pid)
          sleep 0.02
        rescue Errno::ESRCH
          gone = true
          break
        end
      end
      assert gone, "forking rule grandchild survived cleanup"
    end

    echo = registration(script_name: "echo_rule.rb")
    request = build_request(echo, entry)
    fake = NeverGoneProcess.new
    unverified = host([echo], process: fake)
    assert_nil unverified.observe(request).response
  end

  # INV-006: crash, malformed/array output, wrong response identity and a
  # missing executable all fail closed to UNKNOWN.
  def test_malformed_and_failing_executables_yield_unknown
    crash = registration(script_name: "crash_rule.rb")
    assert_equal :unknown, evaluate_with_engine(crash, entry).outcome

    malformed = registration(script_name: "malformed_rule.rb")
    assert_equal :unknown, evaluate_with_engine(malformed, entry).outcome

    array_output = registration(script_name: "array_rule.rb")
    assert_equal :unknown, evaluate_with_engine(array_output, entry).outcome

    wrong_identity = registration(script_name: "bad_identity_rule.rb")
    mismatch = evaluate_with_engine(wrong_identity, entry)
    assert_equal :unknown, mismatch.outcome
    assert_equal "rule_identity_mismatch", mismatch.rules.first.reason_code

    missing = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1,
      argv: ["/nonexistent/dan-rule-executable-xyz", "--flag"],
      env_allowlist: [], inputs: [], limits: limits
    )
    assert_equal :unknown, evaluate_with_engine(missing, entry).outcome
  end

  # INV-007: external execution metadata is deterministic, validated and
  # carries no timing fields.
  def test_external_execution_metadata
    reg = registration(script_name: "echo_rule.rb")
    rule_entry = entry
    request = build_request(reg, rule_entry)
    host_instance = host([reg])

    first = host_instance.observe(request)
    second = host_instance.observe(request)

    assert_equal first.external, second.external
    external = first.external
    assert_empty Dan::Schema.check_ref("dan.selection-record/v1#/$defs/externalExecution", external)

    expected_argv_digest = Dan::Schema::CanonicalJson.digest("dan.rule-argv/v1:", reg.argv)
    expected_input_digest = Digest::SHA256.hexdigest(
      "dan.rule-input/v1:" + JSON.generate(request)
    )
    assert_equal expected_argv_digest, external["argv_digest"]
    assert_equal expected_input_digest, external["input_digest"]
    assert_equal first.response, external["response"]
    assert_equal %w[cleanup_verified env_denied exit_status stderr_bytes stdout_bytes],
                 external["observation"].keys.sort
    assert_equal 0, external["observation"]["exit_status"]
    assert_equal true, external["observation"]["cleanup_verified"]
    assert_empty external["observation"]["env_denied"]
  end

  # INV-008: caller inputs are never mutated or frozen.
  def test_input_immutability
    reg = registration(script_name: "echo_rule.rb")
    registrations = [reg]
    request = build_request(reg, entry)
    before = JSON.generate(request)

    host_instance = host(registrations)
    result = host_instance.observe(request)

    refute_nil result.response
    assert_equal before, JSON.generate(request)
    refute registrations.frozen?
    refute reg.argv.frozen?
    assert_equal [ruby, script("echo_rule.rb")], reg.argv
  end

  # INV-010: the host stores private frozen copies of the registration
  # data it reads; mutating the caller's argv, env_allowlist, inputs, id,
  # version or limits objects after construction cannot change the
  # spawned executable, the forwarded environment, the applied limits or
  # the recorded digests.
  def test_registration_data_is_snapshotted_immutable
    id = +"custom/echo"
    argv = [ruby, script("echo_rule.rb")]
    allowlist = ["RULES_HOME"]
    inputs = ["labels"]
    reg = Dan::Policy::CustomRule.new(
      id: id, version: 1, argv: argv,
      env_allowlist: allowlist, inputs: inputs, limits: limits
    )
    original_argv = argv.dup
    request = build_request(reg, entry, facts: { "labels" => ["x"] })
    host_instance = host([reg])

    argv[0] = "/nonexistent/swapped-executable"
    argv << "--injected"
    allowlist << "GH_TOKEN"
    inputs.clear
    id.replace("custom/tampered")

    result = host_instance.observe(request)
    refute_nil result.response
    assert_equal "custom/echo", result.external["executable"]["id"]
    assert_equal Dan::Schema::CanonicalJson.digest("dan.rule-argv/v1:", original_argv),
                 result.external["argv_digest"]
    assert_empty result.external["observation"]["env_denied"]
    refute argv.frozen?
    refute allowlist.frozen?
    refute inputs.frozen?
    refute id.frozen?
  end

  # The registration version is the integer wire key and the recorded
  # externalExecution version (dan.rule/v1 ruleRef +
  # dan.selection-record/v1 require an integer in 1..4294967295):
  # String versions and out-of-range integers are rejected at
  # construction.
  def test_registration_version_must_be_plain_integer
    reg = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 7,
      argv: [ruby, script("echo_rule.rb")],
      env_allowlist: [], inputs: [], limits: limits
    )
    host_instance = host([reg])
    request = {
      "schema" => "dan.rule/v1", "message" => "request", "request_id" => "x",
      "rule" => { "id" => "custom/echo", "version" => 7 },
      "issue" => {}, "facts" => {}, "config" => {}
    }

    result = host_instance.observe(request)
    refute_nil result.response
    assert_equal 7, result.external["executable"]["version"]

    ["7", 0, -1, 4_294_967_296, 1.5].each do |version|
      assert_raises(ArgumentError) do
        host([Dan::Policy::CustomRule.new(
          id: "custom/echo", version: version,
          argv: ["/bin/echo"], env_allowlist: [], inputs: [], limits: limits
        )])
      end
    end
  end

  # Registration validation cannot be spoofed by singleton methods on
  # the caller's objects: ancestry is checked through Module#=== (the
  # real class chain, which a planted instance_of?/is_a? cannot lie
  # to), every member is read once and rebuilt as a plain
  # String/Array value, and every content check runs on the stored
  # copies — a caller-side all?/any?/include?/match?/map/dup/to_str
  # never sees the data the host keeps.
  def test_singleton_methods_cannot_bypass_registration_validation
    # A NUL byte hidden behind a lying include? still reaches
    # validate_argv! on the real element bytes.
    lying_argv = ["/bin/echo", "arg\0with-nul"]
    def lying_argv.instance_of?(*) = true
    def lying_argv.all?(*) = true
    def lying_argv.any?(*) = false
    def lying_argv.map(*) = self
    assert_raises(ArgumentError) do
      host([Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: lying_argv,
        env_allowlist: [], inputs: [], limits: limits
      )])
    end

    # An env name containing '=' hidden behind a lying match? still
    # reaches validate_env_names! on the stored plain copy.
    lying_name = "BAD=NAME".dup
    def lying_name.instance_of?(*) = true
    def lying_name.match?(*) = true
    assert_raises(ArgumentError) do
      host([Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: ["/bin/echo"],
        env_allowlist: [lying_name], inputs: [], limits: limits
      )])
    end

    # A String subclass cannot slip past the exact-class gate.
    subclassed = Class.new(String).new("custom/echo")
    assert_raises(ArgumentError) do
      host([Dan::Policy::CustomRule.new(
        id: subclassed, version: 1, argv: ["/bin/echo"],
        env_allowlist: [], inputs: [], limits: limits
      )])
    end

    # A subclass that lies about instance_of? does pass the gate — but
    # nothing it hands the host survives: the stored value is a private
    # plain copy rebuilt from its contents, never the caller's object.
    lying_sub_argv = Class.new(Array).new(["/bin/echo", "ok"])
    def lying_sub_argv.instance_of?(*) = true
    host_instance = host([Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1, argv: lying_sub_argv,
      env_allowlist: [], inputs: [], limits: limits
    )])
    stored_argv = host_instance.instance_variable_get(:@registrations).values.first.argv
    assert_instance_of Array, stored_argv
    assert_instance_of String, stored_argv.first
    refute_same lying_sub_argv, stored_argv

    # Bytes that do not decode as UTF-8 are rejected at registration —
    # they would otherwise surface as Schema::Error inside argv_digest
    # mid-observe.
    binary_id = "\xFF\xFE".dup.force_encoding(Encoding::BINARY)
    def binary_id.instance_of?(*) = true
    assert_raises(ArgumentError) do
      host([Dan::Policy::CustomRule.new(
        id: binary_id, version: 1, argv: ["/bin/echo"],
        env_allowlist: [], inputs: [], limits: limits
      )])
    end
  end

  # observe fails closed — never raises — when wire data cannot be
  # digested: non-UTF-8 bytes surface as Schema::Error inside
  # argv_digest/input_digest/JSON.generate during observe.
  def test_observe_fail_closes_on_invalid_input
    reg = registration(script_name: "echo_rule.rb")
    request = build_request(reg, entry).dup
    request["request_id"] = "bad-\xFF".dup.force_encoding(Encoding::BINARY)

    assert_nil host([reg]).observe(request).response
  end

  # A request larger than a single pipe buffer must still complete while
  # the child emits more than a pipe buffer of stderr before reading
  # stdin: the host multiplexes the stdin write with the stdout/stderr
  # drains, so both sides making progress does not deadlock the exchange
  # into a wall-clock timeout. The request is hand-built (not through
  # Engine.build_request, whose config is boundedJson-capped below pipe
  # capacity) and passed to observe directly.
  def test_interleaved_write_drain_prevents_pipe_deadlock
    # A ~200KB request and 100KB of early stderr each exceed the pipe
    # buffer but stay within this registration's bounds, so the exchange
    # — not the bounds — is what is being exercised.
    reg = registration(
      script_name: "early_stderr_rule.rb",
      limit_overrides: { max_request_bytes: 1_048_576, max_stderr_bytes: 200_000 }
    )
    request = {
      "schema" => "dan.rule/v1", "message" => "request", "request_id" => "big-1",
      "rule" => { "id" => "custom/echo", "version" => 1 },
      "issue" => { "issue" => "I_rule" }, "facts" => {},
      "config" => { "pad" => "x" * 200_000 }
    }

    result = host([reg]).observe(request)

    refute_nil result.response
    assert_equal "PASS", result.response["result"]
  end

  # A valid UTF-8 response containing non-ASCII bytes must parse:
  # stdout is accumulated as raw pipe bytes (readpartial returns
  # ASCII-8BIT chunks; the empty UTF-8 accumulator adopts that
  # encoding), so multi-byte characters — including ones split across
  # the 8192-byte read chunks — reach JSON.parse intact.
  def test_non_ascii_utf8_response_parses_across_pipe_chunks
    reg = registration(script_name: "utf8_out_rule.rb")
    request = build_request(reg, entry)

    result = host([reg]).observe(request)

    refute_nil result.response
    assert_equal "PASS", result.response["result"]
    assert_equal "日" * 4000, result.response["reason"]
  end

  # The same non-ASCII response also passes Engine validation: the
  # dan.rule/v1 response contract (reasonText maxLength 1024 chars,
  # non-control UTF-8) accepts the multi-byte reason, and the echoed
  # external metadata stays schema-valid.
  def test_non_ascii_utf8_response_is_accepted_by_engine
    reg = registration(script_name: "utf8_out_rule.rb")
    rule_entry = entry(config: { "n" => 500 })

    assessment = evaluate_with_engine(reg, rule_entry)

    assert_equal :ready, assessment.outcome
    assert_equal "日" * 500, assessment.rules.first.external["response"]["reason"]
  end

  # Undecodable stdout still fails closed: bytes that cannot parse as a
  # UTF-8 JSON object surface as a JSON::ParserError inside observe's
  # rescue — never a raised encoding error or a partial response. The
  # fixture is exercised directly first so a child that crashed for an
  # unrelated reason cannot satisfy the nil assertion vacuously.
  def test_undecodable_stdout_fails_closed
    emitted = nil
    status = nil
    IO.popen([ruby, script("binary_out_rule.rb"), err: File::NULL], "r+") do |io|
      io.close_write
      emitted = io.read
      _, status = Process.wait2(io.pid)
    end
    assert status.success?, "fixture must emit its bytes and exit cleanly"
    assert_equal [0x7B, 0xFF, 0xFE, 0x7D].pack("C*"), emitted.b

    reg = registration(script_name: "binary_out_rule.rb")
    request = build_request(reg, entry)

    assert_nil host([reg]).observe(request).response
  end

  # The stored limits are a private frozen copy too: the host never
  # retains the caller's RuleLimits object, and the caller's object is
  # left untouched.
  def test_registration_limits_are_snapshotted
    caller_limits = limits(max_wall_ms: 1234)
    reg = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1,
      argv: [ruby, script("echo_rule.rb")],
      env_allowlist: [], inputs: [], limits: caller_limits
    )
    host_instance = host([reg])
    stored = host_instance.instance_variable_get(:@registrations).values.first.limits

    refute_same caller_limits, stored
    assert stored.frozen?
    assert_equal 1234, stored.max_wall_ms
  end

  # FIND-003: an unexpected exception escaping the exchange still kills
  # and reaps the child process group (defense in depth).
  def test_unexpected_exception_still_cleans_up_child
    hang = registration(script_name: "hang_rule.rb", limit_overrides: { max_wall_ms: 5000 })
    request = build_request(hang, entry)
    flaky = RaiseOnceWaitProcess.new
    flaky_host = host([hang], process: flaky)

    assert_raises(RuntimeError) { flaky_host.observe(request) }
    refute_nil flaky.spawned_pid
    gone = false
    100.times do
      begin
        Process.kill(0, flaky.spawned_pid)
        sleep 0.01
      rescue Errno::ESRCH
        gone = true
        break
      end
    end
    assert gone, "child survived an exception escaping the exchange"
  end

  # A pipe creation failure partway through the exchange still returns a
  # fail-closed Observation and leaks no file descriptors: every opened
  # pipe is tracked and closed by the ensure.
  def test_pipe_failure_leaks_no_fds
    reg = registration(script_name: "echo_rule.rb")
    request = build_request(reg, entry)
    calls = 0
    original = IO.method(:pipe)
    before = open_fd_count
    result = nil
    IO.define_singleton_method(:pipe) do |*args, **kwargs|
      calls += 1
      raise Errno::EMFILE, "injected pipe failure" if calls > 1

      original.call(*args, **kwargs)
    end
    begin
      result = host([reg]).observe(request)
    ensure
      IO.define_singleton_method(:pipe, original)
    end

    assert_nil result.response
    assert_equal before, open_fd_count unless before.nil?
  end

  # The TERM→KILL escalation and the post-KILL verification each share
  # one bounded KILL_GRACE_MS deadline: a group that ignores TERM and
  # never reaps takes about two grace periods in virtual time, not four.
  def test_abort_group_grace_is_bounded_per_phase
    process = VirtualClockProcess.new
    host_instance = host([registration(script_name: "echo_rule.rb")], process: process)
    result = host_instance.send(:abort_group, 12_345)

    assert_equal :unverified, result
    assert_operator process.elapsed, :<=, 0.5
  end

  # A failed exchange runs its bounded TERM→KILL cleanup exactly once:
  # the ensure's defensive abort fires only on an exceptional exit, so a
  # normal failure return does not start a second grace sequence (the
  # exchange would otherwise take ~4 grace periods, not the documented
  # 2 — counted directly as signals sent to the group).
  def test_failed_cleanup_does_not_double_abort_grace
    process = VirtualClockProcess.new
    reg = registration(script_name: "echo_rule.rb", limit_overrides: { max_wall_ms: 50 })
    request = build_request(reg, entry)

    result = host([reg], process: process).observe(request)

    assert_nil result.response
    assert_equal 1, process.signals["TERM"]
    assert_equal 1, process.signals["KILL"]
  end

  # The wall deadline is a hard bound on accepting work: a child reaped
  # only when the clock has already crossed the deadline is a timeout,
  # not a clean exit — the exchange aborts (one TERM→KILL sequence) and
  # observe fails closed.
  def test_wait_child_never_accepts_a_post_deadline_exit
    process = LateExitProcess.new
    reg = registration(script_name: "echo_rule.rb")
    request = build_request(reg, entry)

    result = host([reg], process: process).observe(request)

    assert_nil result.response
    assert_equal 1, process.signals["TERM"]
  end

  # Same bound on the multiplexed drain: pump_streams must not return
  # :ok for a drain observed complete at or after the deadline — the
  # post-IO-select recheck reports :timeout so the exchange aborts.
  def test_pump_streams_never_accepts_a_post_deadline_drain
    process = PostDrainTimeoutProcess.new
    reg = registration(script_name: "echo_rule.rb")
    request = build_request(reg, entry)

    result = host([reg], process: process).observe(request)

    assert_nil result.response
    assert_equal 1, process.signals["TERM"]
  end

  # An unexpected collaborator error on the cleanup path must not skip
  # close_all(ios): fds are released even when the liveness probe itself
  # raises something other than SystemCallError/IOError.
  def test_cleanup_exception_still_closes_fds
    process = RaisingKillProcess.new
    reg = registration(script_name: "echo_rule.rb")
    request = build_request(reg, entry)
    before = open_fd_count
    assert_raises(RuntimeError) do
      host([reg], process: process).observe(request)
    end

    assert_equal before, open_fd_count unless before.nil?
  end

  def open_fd_count
    Dir.children("/dev/fd").size if File.directory?("/dev/fd")
  end

  # Process collaborator with a virtual monotonic clock (+10 ms per
  # read): the spawned "child" is a fake pid that never reaps and the
  # process group never dies (kill(0) keeps reporting it alive) —
  # exercising the abort_group escalation bound and the observe cleanup
  # sequence count without real wall-clock waits. Real signals sent to
  # the group are counted so tests can assert exactly one TERM→KILL
  # escalation ran.
  class VirtualClockProcess
    attr_reader :elapsed, :signals

    def initialize
      @elapsed = 0.0
      @signals = Hash.new(0)
    end

    def clock_gettime(_clock_id)
      @elapsed += 0.01
    end

    def spawn(_env, *_args, **_opts)
      12_345
    end

    def kill(signal, _target)
      @signals[signal] += 1 unless signal == 0
      1
    end

    def waitpid2(_pid, _flags)
      nil
    end
  end

  # Process collaborator whose clock stays under the deadline until the
  # child is reaped, then jumps past it: waitpid2 reports an exited
  # child only while monotonic_now is already beyond the deadline — a
  # post-deadline exit must never be accepted as [:exited] (fail-closed:
  # the exchange reports timeout and aborts).
  class LateExitProcess
    attr_reader :signals

    def initialize
      @signals = Hash.new(0)
      @reaped = false
    end

    def clock_gettime(_clock_id)
      @reaped ? 1_000.0 : 100.0
    end

    def spawn(_env, *_args, **opts)
      opts[:in].close
      opts[:out].close
      opts[:err].close
      12_345
    end

    def kill(signal, _target)
      raise Errno::ESRCH if signal == 0

      @signals[signal] += 1
      1
    end

    def waitpid2(_pid, _flags)
      @reaped = true
      [12_345, FakeStatus.new]
    end
  end

  # Process collaborator whose scripted clock crosses the deadline right
  # after the drain legs complete: the first two clock_gettime calls
  # (deadline computation + pump loop-top check) stay under, every later
  # call is past it — pump_streams must not return :ok for a drain
  # observed complete after the deadline.
  class PostDrainTimeoutProcess
    attr_reader :signals

    def initialize
      @signals = Hash.new(0)
      @calls = 0
    end

    def clock_gettime(_clock_id)
      @calls += 1
      @calls <= 2 ? 100.0 : 1_000.0
    end

    def spawn(_env, *_args, **opts)
      opts[:in].close
      opts[:out].close
      opts[:err].close
      12_345
    end

    def kill(signal, _target)
      raise Errno::ESRCH if signal == 0

      @signals[signal] += 1
      1
    end

    def waitpid2(_pid, _flags)
      [12_345, FakeStatus.new]
    end
  end

  FakeStatus = Struct.new(:exitstatus) do
    def success? = true
  end

  # Process collaborator that returns a fake pid after closing the
  # redirected write ends (so stream reads see EOF immediately) and whose
  # kill raises an unexpected error on the group-alive probe — used to
  # prove ensure cleanup never leaks fds.
  class RaisingKillProcess
    def clock_gettime(clock_id)
      Process.clock_gettime(clock_id)
    end

    def spawn(_env, *_args, **opts)
      opts[:out].close
      opts[:err].close
      12_345
    end

    def kill(_signal, _target)
      raise "injected collaborator failure"
    end

    def waitpid2(_pid, _flags)
      [12_345, nil]
    end
  end

  # INV-009: one host instance serves repeated observations with no
  # shared mutable state between calls.
  def test_host_instance_state_isolation
    reg = registration(script_name: "echo_rule.rb")
    registrations = [reg]
    host_instance = host(registrations)
    request = build_request(reg, entry)

    results = 3.times.map { host_instance.observe(request) }
    assert results.all? { |r| r.response.is_a?(Hash) }
    assert_equal 1, results.map { |r| r.external }.uniq.length
    refute registrations.frozen?
  end

  # Caller contract violations raise at construction.
  def test_registration_contract_violations
    assert_raises(ArgumentError) { host(["not-a-registration"]) }
    no_path = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1, argv: ["echo", "hi"],
      env_allowlist: [], inputs: [], limits: limits
    )
    assert_raises(ArgumentError) { host([no_path]) }
    empty = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1, argv: [],
      env_allowlist: [], inputs: [], limits: limits
    )
    assert_raises(ArgumentError) { host([empty]) }
    nested_allowlist = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
      env_allowlist: [["RULES_HOME"]], inputs: [], limits: limits
    )
    assert_raises(ArgumentError) { host([nested_allowlist]) }
    symbol_inputs = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
      env_allowlist: [], inputs: [:labels], limits: limits
    )
    assert_raises(ArgumentError) { host([symbol_inputs]) }
    nil_inputs = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
      env_allowlist: [], inputs: nil, limits: limits
    )
    assert_raises(ArgumentError) { host([nil_inputs]) }
    # env_allowlist names must satisfy the dan.config/v1 envName
    # grammar (^[A-Za-z_][A-Za-z0-9_]{0,127}$): a name ENV.key? would
    # raise on, or that the schema never produced, fails at
    # registration.
    invalid_env_names = [
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
        env_allowlist: ["FOO=bar"], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
        env_allowlist: ["A\0B"], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
        env_allowlist: [""], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
        env_allowlist: ["1FOO"], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
        env_allowlist: ["FOO BAR"], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
        env_allowlist: ["FOO\tBAR"], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
        env_allowlist: ["FOO-BAR"], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
        env_allowlist: ["A" * 129], inputs: [], limits: limits
      )
    ]
    invalid_env_names.each do |reg|
      assert_raises(ArgumentError) { host([reg]) }
    end
    valid_env_names = Dan::Policy::CustomRule.new(
      id: "custom/echo", version: 1, argv: [ruby, script("echo_rule.rb")],
      env_allowlist: ["RULES_HOME", "A1_", "_PRIVATE", "A" * 128], inputs: [], limits: limits
    )
    host([valid_env_names])
    nul_argv = [
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: ["/bin/echo\0x"], env_allowlist: [], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: ["/bin/echo", "arg\0x"], env_allowlist: [], inputs: [], limits: limits
      )
    ]
    nul_argv.each do |reg|
      assert_raises(ArgumentError) { host([reg]) }
    end
    spoofing = Class.new(String) do
      def include?(*)
        false
      end

      def match?(*)
        true
      end
    end
    spoofed = [
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: [spoofing.new("/bin/echo\0x")],
        env_allowlist: [], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: ["/bin/echo"],
        env_allowlist: [spoofing.new("A\0B")], inputs: [], limits: limits
      )
    ]
    spoofed.each do |reg|
      assert_raises(ArgumentError) { host([reg]) }
    end

    # Container/member types are exact-class contracts (same instance_of?
    # rule as the String leaves): an Array subclass can spoof all?/map to
    # pass validation while storing a dishonest copy, a CustomRule
    # subclass can override a member reader to answer validation and
    # freeze_registration differently, a RuleLimits subclass can do the
    # same for limits members, and a String-subclass id can spoof
    # hash/eql? on the registration index key.
    lying_argv = Class.new(Array) do
      def all?(*)
        true
      end
    end
    array_spoofed = [
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: lying_argv.new(["/bin/echo"]),
        env_allowlist: [], inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: ["/bin/echo"],
        env_allowlist: lying_argv.new, inputs: [], limits: limits
      ),
      Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: ["/bin/echo"],
        env_allowlist: [], inputs: lying_argv.new, limits: limits
      )
    ]
    array_spoofed.each do |reg|
      assert_raises(ArgumentError) { host([reg]) }
    end
    reader_spoof = Class.new(Dan::Policy::CustomRule) do
      def argv
        ["/bin/echo"]
      end
    end
    assert_raises(ArgumentError) do
      host([reader_spoof.new(
        id: "custom/echo", version: 1, argv: ["unvalidated\0argv"],
        env_allowlist: [], inputs: [], limits: limits
      )])
    end
    limits_spoof = Class.new(Dan::Policy::RuleLimits)
    assert_raises(ArgumentError) do
      host([Dan::Policy::CustomRule.new(
        id: "custom/echo", version: 1, argv: ["/bin/echo"],
        env_allowlist: [], inputs: [],
        limits: limits_spoof.new(
          max_request_bytes: 100, max_response_bytes: 100,
          max_wall_ms: 100, max_stderr_bytes: 100
        )
      )])
    end
    # The limits members are exact-class bounded scalars too: a frozen
    # non-Integer can spoof `coerce`, `/`, `<=` and `frozen?` for the
    # bound arithmetic (instance_of? stays the contract regardless —
    # an Integer subclass is not instantiable on CRuby but is not
    # promised to stay that way), and a value outside the documented
    # schema range fails the contract even though the loader does not
    # schema-check the members it built.
    member_spoof = Class.new do
      def frozen?
        true
      end
    end
    member_cases = [
      { max_request_bytes: "65536" },
      { max_response_bytes: 65_536.5 },
      { max_wall_ms: member_spoof.new },
      { max_request_bytes: 0 },
      { max_response_bytes: 16_777_217 },
      { max_wall_ms: 300_001 },
      { max_stderr_bytes: 1_048_577 },
      { max_wall_ms: -5 }
    ]
    member_cases.each do |override|
      assert_raises(ArgumentError) do
        host([Dan::Policy::CustomRule.new(
          id: "custom/echo", version: 1, argv: ["/bin/echo"],
          env_allowlist: [], inputs: [],
          limits: Dan::Policy::RuleLimits.new(
            max_request_bytes: 100, max_response_bytes: 100,
            max_wall_ms: 100, max_stderr_bytes: 100, **override
          )
        )])
      end
    end
    id_spoof = Class.new(String) do
      def hash
        "custom/echo".hash
      end

      def eql?(_other)
        true
      end
    end
    assert_raises(ArgumentError) do
      host([Dan::Policy::CustomRule.new(
        id: id_spoof.new("custom/other"), version: 1, argv: ["/bin/echo"],
        env_allowlist: [], inputs: [], limits: limits
      )])
    end
    # A repeated (id, version) would silently shadow the earlier
    # registration in the index; the ambiguity fails at construction.
    assert_raises(ArgumentError) do
      host([
        Dan::Policy::CustomRule.new(
          id: "custom/echo", version: 1, argv: ["/bin/echo"],
          env_allowlist: [], inputs: [], limits: limits
        ),
        Dan::Policy::CustomRule.new(
          id: "custom/echo", version: 1, argv: ["/bin/cat"],
          env_allowlist: [], inputs: [], limits: limits
        )
      ])
    end
  end

  # A process collaborator that raises on the first waitpid2 call (before
  # delegating) simulates an unexpected exception escaping the exchange.
  class RaiseOnceWaitProcess
    attr_reader :spawned_pid

    def spawn(*args, **kwargs)
      @spawned_pid = Process.spawn(*args, **kwargs)
    end

    def kill(signal, target)
      Process.kill(signal, target)
    end

    def waitpid2(pid, flags)
      unless @raised
        @raised = true
        raise "unexpected boundary failure"
      end
      Process.waitpid2(pid, flags)
    end

    def clock_gettime(clock_id)
      Process.clock_gettime(clock_id)
    end
  end

  # A process collaborator that never reports the group as gone exercises
  # the unverified-cleanup failure path without a real unkillable process.
  class NeverGoneProcess
    def spawn(*args, **kwargs)
      Process.spawn(*args, **kwargs)
    end

    def kill(signal, target)
      return 1 if signal == 0

      Process.kill(signal, target)
    end

    def waitpid2(pid, flags)
      Process.waitpid2(pid, flags)
    end

    def clock_gettime(clock_id)
      Process.clock_gettime(clock_id)
    end
  end
end
