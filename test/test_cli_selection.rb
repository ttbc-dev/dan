# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"
require "json"
require "tmpdir"
require "timeout"
require "fileutils"

# Subprocess golden tests for the frozen CLI contract (docs/cli-v1.md):
# stdout/exit codes, strict JSON streams, scope bounds, ambiguous issue
# addressing, profiles producing distinct order, offline replay, sidecar
# retention and fail-closed input classification.
class TestCliSelection < Minitest::Test
  EXE = File.expand_path("../exe/dan", __dir__)
  CLI_FIXTURES = File.expand_path("fixtures/cli", __dir__)
  SELECTION_FIXTURES = File.expand_path("fixtures/selection", __dir__)
  CONFIG_FIXTURES = File.expand_path("fixtures/config", __dir__)

  def run_cli(*argv, env: {})
    Open3.capture3(env, RbConfig.ruby, EXE, *argv)
  end

  def fixture(dir, name)
    File.join(dir, name)
  end

  def cli_fixture(name)
    fixture(CLI_FIXTURES, name)
  end

  def selection_fixture(name)
    fixture(SELECTION_FIXTURES, name)
  end

  def parse_json(text)
    JSON.parse(text)
  end

  def diagnostic(stderr)
    parse_json(stderr)
  end

  def assert_diagnostic(stderr, code, exit_code)
    doc = diagnostic(stderr)
    assert_equal "dan.cli-diagnostic/v1", doc["schema"], "stderr must be a cli diagnostic: #{stderr}"
    assert_equal code, doc["error"]["code"]
    assert_equal exit_code, doc["exit_code"]
    doc
  end

  def with_tmpdir
    Dir.mktmpdir("dan-cli-test") do |dir|
      yield dir
    end
  end

  # INV-001: the CLI emits the Core record byte-for-byte (same digest and
  # semantic content) and decodes through the frozen record loader.
  def test_select_matches_core_record_and_digest
    snapshot_path = selection_fixture("backlog.json")
    config_path = selection_fixture("config.json")
    stdout, stderr, status = run_cli(
      "select", "--snapshot", snapshot_path, "--config", config_path,
      "--profile", "milestone", "--max-candidates", "2"
    )
    assert_equal 0, status.exitstatus, stderr
    assert_equal_empty stderr
    doc = parse_json(stdout)
    decoded = Dan::Domain::Loader.record(doc)

    snapshot = Dan::Domain::Loader.snapshot(parse_json(File.read(snapshot_path)))
    config = parse_json(File.read(config_path))
    result = Dan::Selection::Service.run(
      snapshot: snapshot, config: config, profile: "milestone", max_candidates: 2
    )
    assert_nil result.failure
    assert_equal result.record.digest, decoded.digest
    assert_equal result.record.semantic_h, decoded.semantic_h
    assert_equal %w[I_crit I_feat], decoded.candidates.map { |c| c.issue.identity.issue }
  end

  def assert_equal_empty(text)
    assert_equal "", text
  end

  # INV-002: documented exit taxonomy across every failure class.
  def test_exit_code_taxonomy_golden
    # 0 success
    _out, err, status = run_cli("validate-config", "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json"))
    assert_equal 0, status.exitstatus, err

    # 64 usage: missing required option
    out, err, status = run_cli("select", "--snapshot", selection_fixture("backlog.json"))
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "missing_required_option", 64)

    # 65 invalid config
    out, err, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-single.json"),
      "--config", File.join(CONFIG_FIXTURES, "invalid", "empty-rules.json")
    )
    assert_equal 65, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_config", 65)

    # 66 source failure: incomplete coverage
    out, err, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-incomplete.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "incomplete_observation", 66)

    # 66 source failure: missing sort fact among ranked candidates
    out, err, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-created-missing.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "missing_sort_fact", 66)

    # 67 invalid retained record
    out, err, status = run_cli("replay", "--record", cli_fixture("record-malformed.json"))
    assert_equal 67, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_record", 67)

    # 69 rule unknown top-level failure
    out, err, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-labels-unknown.json"),
      "--config", cli_fixture("config-mandatory-priority.json"), "--profile", "p"
    )
    assert_equal 69, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "mandatory_predicate_unknown", 69)

    # 74 sidecar IO failure
    with_tmpdir do |dir|
      out, err, status = run_cli(
        "select", "--snapshot", cli_fixture("snapshot-single.json"),
        "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json"),
        "--sidecar", File.join(dir, "missing", "record.json")
      )
      assert_equal 74, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "sidecar_write_failed", 74)
    end

    # 76 incompatible protocol
    out, err, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-v2.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    )
    assert_equal 76, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "incompatible_protocol", 76)

    # 77 replay mismatch: a self-consistent retained record whose
    # retained external outcome is unbound (no matching request_id) fails
    # closed on replay instead of being guessed or re-served.
    with_tmpdir do |dir|
      record = unbound_external_record
      record_path = File.join(dir, "unbound.json")
      File.write(record_path, Dan::Schema::CanonicalJson.emit(record.to_h))
      out, err, status = run_cli("replay", "--record", record_path)
      assert_equal 77, status.exitstatus
      assert_equal "", out
      doc = assert_diagnostic(err, "replay_mismatch", 77)
      assert_equal record.digest, doc["error"]["detail"]["expected_digest"]
      refute_equal record.digest, doc["error"]["detail"]["actual_digest"]
    end
  end

  # Builds a self-consistent record whose retained external-rule outcome
  # carries opaque metadata without the engine-issued request_id: replay
  # cannot verify it and must fail with replay_mismatch (77).
  def unbound_external_record
    host = Class.new do
      def observe(request)
        response = {
          "schema" => "dan.rule/v1", "message" => "response",
          "request_id" => request["request_id"], "rule" => request["rule"],
          "result" => "PASS", "reason_code" => "stub_ok", "reason" => nil,
          "evidence" => { "rule" => request["rule"]["id"] }
        }
        external = {
          "executable" => {
            "id" => request["rule"]["id"], "version" => request["rule"]["version"]
          },
          "argv_digest" => "a" * 64, "input_digest" => "b" * 64,
          "response" => { "opaque" => "unbound" },
          "observation" => { "exit_status" => 0 }
        }
        Dan::Readiness::Observation.new(response: response, external: external)
      end
    end.new
    config = {
      "schema" => "dan.config/v1",
      "repository_policy" => {
        "readiness" => {
          "rules" => [
            { "type" => "custom/unbound", "version" => 1, "params" => {}, "when" => nil }
          ],
          "allow_empty" => false
        },
        "custom_rules" => [
          {
            "id" => "custom/unbound", "version" => 1,
            "argv" => ["/opt/rules/unbound"],
            "env_allowlist" => [], "inputs" => [],
            "limits" => {
              "max_request_bytes" => 65_536, "max_response_bytes" => 65_536,
              "max_wall_ms" => 30_000, "max_stderr_bytes" => 8192
            }
          }
        ]
      },
      "selection_profiles" => {}
    }
    snapshot = Dan::Domain::Loader.snapshot(
      parse_json(File.read(cli_fixture("snapshot-single.json")))
    )
    result = Dan::Selection::Service.run(
      snapshot: snapshot, config: config, max_candidates: 1, rule_host: host
    )
    assert_nil result.failure
    result.record
  end

  # INV-003: stdout and stderr are each exactly one strict JSON document.
  def test_stdout_and_stderr_are_strict_json
    stdout, stderr, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-single.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    )
    assert_equal 0, status.exitstatus, stderr
    assert_equal "", stderr
    assert_equal 1, stdout.lines.length
    assert_equal "dan.selection-record/v1", parse_json(stdout)["schema"]

    stdout, stderr, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-missing.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    )
    assert_equal 66, status.exitstatus
    assert_equal "", stdout
    assert_equal 1, stderr.lines.length
    doc = parse_json(stderr)
    assert_equal "dan.cli-diagnostic/v1", doc["schema"]
    assert_equal "source_unavailable", doc["error"]["code"]
  end

  # INV-004: a valid empty selection is success with a normal record.
  def test_valid_empty_selection_is_success
    stdout, stderr, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-empty.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    )
    assert_equal 0, status.exitstatus, stderr
    assert_equal "", stderr
    doc = parse_json(stdout)
    assert_equal "dan.selection-record/v1", doc["schema"]
    assert_equal [], doc["candidates"]
    assert_equal [], doc["evaluations"]
    decoded = Dan::Domain::Loader.record(doc)
    assert_equal [], decoded.candidates
  end

  # INV-005: UNKNOWN never authorizes candidates; mandatory predicate
  # UNKNOWN fails top-level with exit 69 and no record.
  def test_unknown_never_authorizes_and_mandatory_unknown_exits_69
    stdout, stderr, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-labels-unknown.json"),
      "--config", cli_fixture("config-required-label.json")
    )
    assert_equal 0, status.exitstatus, stderr
    doc = parse_json(stdout)
    assert_equal [], doc["candidates"]
    evaluation = doc["evaluations"].first
    assert_equal false, evaluation["selected"]
    assert_equal "UNKNOWN", evaluation["readiness"]["outcome"]

    stdout, stderr, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-labels-unknown.json"),
      "--config", cli_fixture("config-mandatory-priority.json"), "--profile", "p"
    )
    assert_equal 69, status.exitstatus
    assert_equal "", stdout
    doc = diagnostic(stderr)
    assert_equal "mandatory_predicate_unknown", doc["error"]["code"]
    assert_equal "I_unknown", doc["error"]["detail"]["identity"]["issue"]
  end

  # INV-006: replay is offline and never reruns external rules.
  def test_replay_is_offline_and_does_not_rerun_external_rules
    with_tmpdir do |dir|
      counter = File.join(dir, "count.txt")
      script = File.join(dir, "counting_rule.rb")
      File.write(script, <<~RUBY)
        # frozen_string_literal: true
        require "json"
        File.open(#{counter.dump}, "a") { |f| f.write("x") }
        request = JSON.parse($stdin.read)
        response = {
          "schema" => "dan.rule/v1", "message" => "response",
          "request_id" => request["request_id"], "rule" => request["rule"],
          "result" => "PASS", "reason_code" => "counting_ok",
          "reason" => nil, "evidence" => { "rule" => "counting" }
        }
        $stdout.write(JSON.generate(response))
      RUBY
      config = {
        "schema" => "dan.config/v1",
        "repository_policy" => {
          "readiness" => {
            "rules" => [
              { "type" => "custom/counting", "version" => 1, "params" => {}, "when" => nil }
            ],
            "allow_empty" => false
          },
          "custom_rules" => [
            {
              "id" => "custom/counting", "version" => 1,
              "argv" => [RbConfig.ruby, script],
              "env_allowlist" => [], "inputs" => [],
              "limits" => {
                "max_request_bytes" => 65_536, "max_response_bytes" => 65_536,
                "max_wall_ms" => 30_000, "max_stderr_bytes" => 8192
              }
            }
          ]
        },
        "selection_profiles" => {}
      }
      config_path = File.join(dir, "config.json")
      File.write(config_path, JSON.generate(config))
      record_path = File.join(dir, "record.json")

      stdout, stderr, status = run_cli(
        "select", "--snapshot", cli_fixture("snapshot-single.json"),
        "--config", config_path, "--sidecar", record_path
      )
      assert_equal 0, status.exitstatus, stderr
      assert_equal 1, File.read(counter).length, "select must run the external rule once"
      doc = parse_json(stdout)
      assert_equal ["I_single"], doc["candidates"].map { |c| c["issue"] }
      assert_equal stdout, File.read(record_path)

      replayed_stdout, replayed_stderr, replayed_status = run_cli("replay", "--record", record_path)
      assert_equal 0, replayed_status.exitstatus, replayed_stderr
      assert_equal "", replayed_stderr
      assert_equal 1, File.read(counter).length, "replay must not rerun the external rule"
      assert_equal stdout, replayed_stdout
    end
  end

  # INV-007: OWNER/NAME#N addressing fails closed and resolves through
  # stored identities and captured display numbers.
  def test_issue_addressing_fails_closed
    # malformed address -> usage error 64
    out, err, status = run_cli(
      "explain", "--issue", "acme-widgets-42",
      "--snapshot", selection_fixture("backlog.json"),
      "--config", selection_fixture("config.json")
    )
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_issue_address", 64)

    # zero matches -> unresolvable 66
    out, err, status = run_cli(
      "explain", "--issue", "acme/widgets#999",
      "--snapshot", selection_fixture("backlog.json"),
      "--config", selection_fixture("config.json")
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unresolvable_issue_address", 66)

    # duplicate display number -> ambiguous 66
    out, err, status = run_cli(
      "explain", "--issue", "acme/widgets#101",
      "--snapshot", cli_fixture("snapshot-ambiguous.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "ambiguous_issue_address", 66)

    # success: resolved through stored display number
    stdout, stderr, status = run_cli(
      "explain", "--issue", "acme/widgets#101",
      "--snapshot", selection_fixture("backlog.json"),
      "--config", selection_fixture("config.json"),
      "--profile", "milestone", "--max-candidates", "2"
    )
    assert_equal 0, status.exitstatus, stderr
    doc = parse_json(stdout)
    assert_equal "dan.cli-explain/v1", doc["schema"]
    assert_equal "snapshot", doc["mode"]
    assert_equal "I_crit", doc["issue"]["issue"]
    assert_equal 101, doc["issue"]["display_number"]
    assert_equal true, doc["selected"]
    assert_equal 1, doc["rank"]
    assert_equal "ELIGIBLE", doc["evaluation"]["scope"]["result"]

    # unselected issue is explained with its evidence and rank null
    stdout, stderr, status = run_cli(
      "explain", "--issue", "acme/widgets#105",
      "--snapshot", selection_fixture("backlog.json"),
      "--config", selection_fixture("config.json"),
      "--profile", "milestone", "--max-candidates", "2"
    )
    assert_equal 0, status.exitstatus, stderr
    doc = parse_json(stdout)
    assert_equal "I_unready", doc["issue"]["issue"]
    assert_equal false, doc["selected"]
    assert_nil doc["rank"]
    assert_equal "NOT_READY", doc["evaluation"]["readiness"]["outcome"]

    # record mode uses retained evidence (no config/snapshot required)
    with_tmpdir do |dir|
      record_path = File.join(dir, "record.json")
      _out, err, status = run_cli(
        "select", "--snapshot", selection_fixture("backlog.json"),
        "--config", selection_fixture("config.json"),
        "--profile", "milestone", "--max-candidates", "2",
        "--sidecar", record_path
      )
      assert_equal 0, status.exitstatus, err
      stdout, stderr, status = run_cli("explain", "--issue", "acme/widgets#102", "--record", record_path)
      assert_equal 0, status.exitstatus, stderr
      doc = parse_json(stdout)
      assert_equal "record", doc["mode"]
      assert_equal "I_feat", doc["issue"]["issue"]
      assert_equal true, doc["selected"]

      # mixing --record with snapshot options is a usage error
      out, err, status = run_cli(
        "explain", "--issue", "acme/widgets#102", "--record", record_path,
        "--snapshot", selection_fixture("backlog.json")
      )
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "conflicting_options", 64)
    end
  end

  # INV-008: repeated --repo bounds and scope matching.
  def test_repo_scope_bounds
    config = fixture(CONFIG_FIXTURES, "valid-minimal.json")
    two = cli_fixture("snapshot-two-repos.json")

    # matching authorized set succeeds
    stdout, stderr, status = run_cli(
      "select", "--snapshot", two, "--config", config,
      "--repo", "acme/widgets", "--repo", "acme/parts"
    )
    assert_equal 0, status.exitstatus, stderr
    assert_equal 2, parse_json(stdout)["scope"].length

    # subset or superset of snapshot scope is a scope mismatch; the
    # diagnostic detail carries resolved repository ref objects
    out, err, status = run_cli(
      "select", "--snapshot", two, "--config", config, "--repo", "acme/widgets"
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    doc = assert_diagnostic(err, "scope_mismatch", 66)
    assert_equal(
      [{ "host" => "github.com", "repository" => "acme/widgets" }],
      doc["error"]["detail"]["requested"]
    )
    assert_equal(
      [
        { "host" => "github.com", "repository" => "acme/parts" },
        { "host" => "github.com", "repository" => "acme/widgets" }
      ],
      doc["error"]["detail"]["scope"]
    )

    out, err, status = run_cli(
      "select", "--snapshot", two, "--config", config,
      "--repo", "acme/widgets", "--repo", "acme/parts", "--repo", "acme/extra"
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unresolvable_repo", 66)

    # duplicate repo -> usage 64
    out, err, status = run_cli(
      "select", "--snapshot", two, "--config", config,
      "--repo", "acme/widgets", "--repo", "acme/widgets"
    )
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "duplicate_repo", 64)

    # malformed repo -> usage 64
    out, err, status = run_cli(
      "select", "--snapshot", two, "--config", config, "--repo", "not-a-repo"
    )
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_repo", 64)

    # 64 unique repos accepted by the grammar (scope mismatch later, but
    # not a usage error), 65 rejected as usage.
    repos64 = (1..64).map { |i| "org/repo-#{i}" }.flat_map { |r| ["--repo", r] }
    _out, err, status = run_cli("select", "--snapshot", two, "--config", config, *repos64)
    assert_equal 66, status.exitstatus
    assert_diagnostic(err, "unresolvable_repo", 66)

    repos65 = (1..65).map { |i| "org/repo-#{i}" }.flat_map { |r| ["--repo", r] }
    out, err, status = run_cli("select", "--snapshot", two, "--config", config, *repos65)
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "too_many_repos", 64)
  end

  # INV-009: profiles produce distinct candidate order; whole-field
  # overrides replace the profile field and record invocation origin.
  def test_profiles_and_whole_field_overrides
    snapshot = selection_fixture("backlog.json")
    config = selection_fixture("config.json")

    milestone, err, status = run_cli(
      "select", "--snapshot", snapshot, "--config", config,
      "--profile", "milestone", "--max-candidates", "2"
    )
    assert_equal 0, status.exitstatus, err
    bugfix, err, status = run_cli(
      "select", "--snapshot", snapshot, "--config", config,
      "--profile", "bug-fix", "--max-candidates", "2"
    )
    assert_equal 0, status.exitstatus, err
    milestone_doc = parse_json(milestone)
    bugfix_doc = parse_json(bugfix)
    assert_equal %w[I_crit I_feat], milestone_doc["candidates"].map { |c| c["issue"] }
    assert_equal %w[I_crit I_bug_outside], bugfix_doc["candidates"].map { |c| c["issue"] }
    assert_equal "profile", milestone_doc["policy"]["origins"]["filter"]
    assert_equal "profile", milestone_doc["policy"]["origins"]["priority"]

    # whole-field filter override replaces the profile's filter
    override, err, status = run_cli(
      "select", "--snapshot", snapshot, "--config", config,
      "--profile", "milestone", "--max-candidates", "2",
      "--filter", "{\"label\":\"type:feature\"}"
    )
    assert_equal 0, status.exitstatus, err
    override_doc = parse_json(override)
    assert_equal %w[I_feat], override_doc["candidates"].map { |c| c["issue"] }
    assert_equal "invocation", override_doc["policy"]["origins"]["filter"]
    assert_equal "profile", override_doc["policy"]["origins"]["priority"]
    assert_equal({ "label" => "type:feature" }, override_doc["policy"]["effective"]["filter"])

    # explicit empty filter widens to repository-policy scope but never
    # bypasses standing exclusions
    widened, err, status = run_cli(
      "select", "--snapshot", snapshot, "--config", config,
      "--profile", "milestone", "--max-candidates", "4",
      "--filter", "{\"all\":[]}"
    )
    assert_equal 0, status.exitstatus, err
    widened_doc = parse_json(widened)
    assert_includes widened_doc["candidates"].map { |c| c["issue"] }, "I_bug_outside"
    refute_includes widened_doc["candidates"].map { |c| c["issue"] }, "I_excluded"
    assert_equal "invocation", widened_doc["policy"]["origins"]["filter"]

    # whole-field priority override replaces the profile's priority
    priority_override, err, status = run_cli(
      "select", "--snapshot", snapshot, "--config", config,
      "--profile", "milestone", "--max-candidates", "2",
      "--priority", "{\"rules\":[{\"when\":{\"label\":\"type:feature\"}}],\"order_by\":{\"field\":\"created_at\",\"direction\":\"asc\"}}"
    )
    assert_equal 0, status.exitstatus, err
    priority_doc = parse_json(priority_override)
    assert_equal %w[I_feat I_crit], priority_doc["candidates"].map { |c| c["issue"] }
    assert_equal "invocation", priority_doc["policy"]["origins"]["priority"]
    assert_equal "profile", priority_doc["policy"]["origins"]["filter"]
  end

  # INV-010: sidecar is atomic and write failures are explicit.
  def test_sidecar_is_atomic_and_failures_are_explicit
    with_tmpdir do |dir|
      sidecar = File.join(dir, "record.json")
      stdout, stderr, status = run_cli(
        "select", "--snapshot", cli_fixture("snapshot-single.json"),
        "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json"),
        "--sidecar", sidecar
      )
      assert_equal 0, status.exitstatus, stderr
      assert_equal stdout, File.read(sidecar)
      assert_equal ["record.json"], Dir.children(dir).sort

      # sidecar equal to an input path is a usage error
      out, err, status = run_cli(
        "select", "--snapshot", cli_fixture("snapshot-single.json"),
        "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json"),
        "--sidecar", cli_fixture("snapshot-single.json")
      )
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "sidecar_conflict", 64)

      # unwritable directory: no stdout record, no leftover temp file
      locked = File.join(dir, "locked")
      FileUtils.mkdir_p(locked)
      FileUtils.chmod(0o500, locked)
      begin
        out, err, status = run_cli(
          "select", "--snapshot", cli_fixture("snapshot-single.json"),
          "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json"),
          "--sidecar", File.join(locked, "record.json")
        )
        assert_equal 74, status.exitstatus
        assert_equal "", out
        assert_diagnostic(err, "sidecar_write_failed", 74)
        assert_equal [], Dir.children(locked)
      ensure
        FileUtils.chmod(0o700, locked)
      end
    end
  end

  # INV-011: inputs are bounded and strictly parsed.
  def test_inputs_are_bounded_and_strict
    skip "requires /dev/zero" unless File.readable?("/dev/zero")

    stdout = stderr = status = nil
    Open3.popen3(
      RbConfig.ruby, EXE, "select", "--snapshot", "/dev/zero",
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    ) do |_in, out, err, thr|
      begin
        Timeout.timeout(30) do
          stdout = out.read
          stderr = err.read
          status = thr.value
        end
      rescue Timeout::Error
        Process.kill("KILL", thr.pid)
        thr.value
        flunk "select read the snapshot path without the byte bound"
      end
    end
    assert_equal 66, status.exitstatus
    assert_equal "", stdout
    assert_diagnostic(stderr, "input_too_large", 66)

    # config byte bound: an over-bound .json config reaches the bound
    # branch (not the extension check) and fails closed with 65.
    with_tmpdir do |dir|
      over = File.join(dir, "over.json")
      File.write(over, " " * (Dan::Policy::DataSource::MAX_SOURCE_BYTES + 1))
      out, err, status = run_cli(
        "validate-config", "--config", over
      )
      assert_equal 65, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_config", 65)

      out, err, status = run_cli(
        "select", "--snapshot", cli_fixture("snapshot-single.json"), "--config", over
      )
      assert_equal 65, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_config", 65)
    end

    # record byte bound: an over-bound record stream fails closed with 67.
    stdout = stderr = status = nil
    Open3.popen3(RbConfig.ruby, EXE, "replay", "--record", "/dev/zero") do |_in, out, err, thr|
      begin
        Timeout.timeout(30) do
          stdout = out.read
          stderr = err.read
          status = thr.value
        end
      rescue Timeout::Error
        Process.kill("KILL", thr.pid)
        thr.value
        flunk "replay read the record path without the byte bound"
      end
    end
    assert_equal 67, status.exitstatus
    assert_equal "", stdout
    assert_diagnostic(stderr, "input_too_large", 67)

    with_tmpdir do |dir|
      dup = File.join(dir, "dup.json")
      File.write(dup, '{"schema": "dan.snapshot/v1", "schema": "dan.snapshot/v1"}')
      out, err, status = run_cli(
        "select", "--snapshot", dup, "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
      )
      assert_equal 66, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_snapshot", 66)

      dup_record = File.join(dir, "dup-record.json")
      File.write(dup_record, '{"schema": "dan.selection-record/v1", "schema": "dan.selection-record/v1"}')
      out, err, status = run_cli("replay", "--record", dup_record)
      assert_equal 67, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_record", 67)
    end
  end

  # INV-012: incompatible protocol is distinct from an invalid document.
  def test_incompatible_protocol_is_distinct
    config = fixture(CONFIG_FIXTURES, "valid-minimal.json")

    out, err, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-v2.json"), "--config", config
    )
    assert_equal 76, status.exitstatus
    assert_equal "", out
    doc = assert_diagnostic(err, "incompatible_protocol", 76)
    assert_equal "dan.snapshot/v2", doc["error"]["detail"]
    refute_includes doc["error"]["message"], "dan.snapshot/v2",
                    "diagnostic message must not echo the document-supplied schema value"

    with_tmpdir do |dir|
      config_v2 = File.join(dir, "config-v2.json")
      File.write(config_v2, JSON.generate("schema" => "dan.config/v2"))
      out, err, status = run_cli(
        "select", "--snapshot", cli_fixture("snapshot-single.json"), "--config", config_v2
      )
      assert_equal 76, status.exitstatus
      assert_equal "", out
      config_doc = assert_diagnostic(err, "incompatible_protocol", 76)
      assert_equal "dan.config/v2", config_doc["error"]["detail"]
      refute_includes config_doc["error"]["message"], "dan.config/v2",
                      "diagnostic message must not echo the config-supplied schema value"
    end

    out, err, status = run_cli("replay", "--record", cli_fixture("record-v2.json"))
    assert_equal 76, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "incompatible_protocol", 76)
  end

  # INV-013: invalid config and overrides fail closed before any record.
  def test_invalid_config_and_overrides_fail_closed
    snapshot = cli_fixture("snapshot-single.json")
    valid = fixture(CONFIG_FIXTURES, "valid-minimal.json")

    out, err, status = run_cli(
      "select", "--snapshot", snapshot, "--config", valid, "--profile", "missing"
    )
    assert_equal 65, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_selection_input", 65)

    out, err, status = run_cli(
      "select", "--snapshot", snapshot, "--config", valid, "--filter", "{not json"
    )
    assert_equal 65, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_override", 65)

    out, err, status = run_cli(
      "select", "--snapshot", snapshot, "--config", valid, "--priority", "[]"
    )
    assert_equal 65, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_override", 65)

    out, err, status = run_cli(
      "select", "--snapshot", snapshot,
      "--config", File.join(CONFIG_FIXTURES, "invalid", "unknown-builtin.json")
    )
    assert_equal 65, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_config", 65)

    out, err, status = run_cli(
      "select", "--snapshot", snapshot,
      "--config", File.join(CONFIG_FIXTURES, "invalid", "custom-argv-bare-name.json")
    )
    assert_equal 65, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_config", 65)
  end

  # INV-014: custom rules run only through the bounded RuleHost; rule
  # failure becomes UNKNOWN and never PASS.
  def test_custom_rules_run_only_through_rule_host
    with_tmpdir do |dir|
      crash_script = File.join(dir, "crash.rb")
      File.write(crash_script, "exit 3\n")
      config = {
        "schema" => "dan.config/v1",
        "repository_policy" => {
          "readiness" => {
            "rules" => [
              { "type" => "custom/crash", "version" => 1, "params" => {}, "when" => nil }
            ],
            "allow_empty" => false
          },
          "custom_rules" => [
            {
              "id" => "custom/crash", "version" => 1,
              "argv" => [RbConfig.ruby, crash_script],
              "env_allowlist" => [], "inputs" => [],
              "limits" => {
                "max_request_bytes" => 65_536, "max_response_bytes" => 65_536,
                "max_wall_ms" => 30_000, "max_stderr_bytes" => 8192
              }
            }
          ]
        },
        "selection_profiles" => {}
      }
      config_path = File.join(dir, "config.json")
      File.write(config_path, JSON.generate(config))

      stdout, stderr, status = run_cli(
        "select", "--snapshot", cli_fixture("snapshot-single.json"), "--config", config_path
      )
      assert_equal 0, status.exitstatus, stderr
      doc = parse_json(stdout)
      assert_equal [], doc["candidates"]
      evaluation = doc["evaluations"].first
      assert_equal false, evaluation["selected"]
      assert_equal "UNKNOWN", evaluation["readiness"]["outcome"]
      rule = evaluation["readiness"]["rules"].first
      assert_equal "UNKNOWN", rule["result"]
      assert_equal "custom/crash", rule["rule_id"]
    end
  end

  # INV-015: CLI and snapshot adapter never read environment credentials
  # or perform network access.
  def test_cli_and_snapshot_adapter_do_not_read_environment_or_network
    files = [
      File.expand_path("../lib/dan/cli.rb", __dir__),
      File.expand_path("../lib/dan/cli/options.rb", __dir__),
      File.expand_path("../lib/dan/adapters/snapshot_file.rb", __dir__)
    ]
    forbidden = /\bENV\b|\bNet\b|\bSocket\b|\bOpenSSL\b|\bTCPSocket\b|\bHTTPS\b|\bhttp\b/
    files.each do |file|
      text = File.read(file).lines.reject { |l| l.lstrip.start_with?("#") }.join
      refute_match forbidden, text, "#{file} must not read environment or network"
    end
  end

  # INV-017: malformed retained records fail closed with a classified
  # record diagnostic, never NoMethodError/TypeError.
  def test_malformed_records_fail_closed
    out, err, status = run_cli("replay", "--record", cli_fixture("record-malformed.json"))
    assert_equal 67, status.exitstatus
    assert_equal "", out
    doc = assert_diagnostic(err, "invalid_record", 67)
    assert doc["error"].key?("violations")

    with_tmpdir do |dir|
      bad_json = File.join(dir, "bad.json")
      File.write(bad_json, "{")
      out, err, status = run_cli("replay", "--record", bad_json)
      assert_equal 67, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_record", 67)

      # ref-only record cannot be replayed (ArgumentError path)
      snapshot = Dan::Domain::Loader.snapshot(
        parse_json(File.read(cli_fixture("snapshot-single.json")))
      )
      result = Dan::Selection::Service.run(
        snapshot: snapshot,
        config: parse_json(File.read(fixture(CONFIG_FIXTURES, "valid-minimal.json"))),
        max_candidates: 1, retain_snapshot: false, snapshot_ref: "snap-ref-1"
      )
      assert_nil result.failure
      ref_only = File.join(dir, "ref-only.json")
      File.write(ref_only, Dan::Schema::CanonicalJson.emit(result.record.to_h))
      out, err, status = run_cli("replay", "--record", ref_only)
      assert_equal 67, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_record", 67)

      # explain from a ref-only record needs the retained payload
      out, err, status = run_cli(
        "explain", "--issue", "acme/widgets#42", "--record", ref_only
      )
      assert_equal 67, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "retained_snapshot_missing", 67)
    end

    out, err, status = run_cli("replay", "--record", "/nonexistent/record.json")
    assert_equal 67, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "cannot_read_record", 67)
  end

  def test_usage_errors_are_strict_diagnostics
    out, err, status = run_cli("select")
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "missing_required_option", 64)

    out, err, status = run_cli("select", "--unknown", "x")
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unknown_option", 64)

    out, err, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-single.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json"),
      "--max-candidates", "33"
    )
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_max_candidates", 64)

    out, err, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-single.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json"),
      "--format", "yaml"
    )
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unsupported_format", 64)

    out, err, status = run_cli("replay")
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "missing_required_option", 64)

    out, err, status = run_cli("explain")
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "missing_required_option", 64)
  end

  # INV-018: the sidecar temp file is created exclusively with no-follow
  # protection under a random name; a pre-existing file or symlink at a
  # temp path is never truncated or followed.
  def test_sidecar_temp_is_exclusive_and_does_not_follow_symlinks
    assert (Dan::CLI::SIDECAR_TEMP_FLAGS & File::EXCL) != 0
    assert (Dan::CLI::SIDECAR_TEMP_FLAGS & File::NOFOLLOW) != 0

    with_tmpdir do |dir|
      target = File.join(dir, "record.json")
      victim = File.join(dir, "victim.txt")
      File.write(victim, "victim-content")
      candidate = File.join(
        dir, ".record.json.tmp." + Process.pid.to_s + ".deadbeef"
      )
      File.symlink(victim, candidate)

      assert_raises(Errno::EEXIST) do
        Dan::CLI.create_sidecar_temp(target, hex: -> { "deadbeef" })
      end
      assert_equal "victim-content", File.read(victim)
      assert File.symlink?(candidate)

      # a pre-existing regular file at the temp path is likewise untouched
      File.delete(candidate)
      File.write(candidate, "pre-existing")
      assert_raises(Errno::EEXIST) do
        Dan::CLI.create_sidecar_temp(target, hex: -> { "deadbeef" })
      end
      assert_equal "pre-existing", File.read(candidate)
      File.delete(candidate)

      # created temp is a fresh private regular file with a random name
      first_path, first_io = Dan::CLI.create_sidecar_temp(target)
      second_path, second_io = Dan::CLI.create_sidecar_temp(target)
      begin
        refute_equal first_path, second_path
        assert File.file?(first_path)
        refute File.symlink?(first_path)
        assert_equal 0o600, File.stat(first_path).mode & 0o777
        assert_includes File.basename(first_path), ".record.json.tmp."
      ensure
        first_io.close
        second_io.close
        File.delete(first_path)
        File.delete(second_path)
      end
    end
  end

  # FIND-010 regression: the sidecar temp IO is binary (no transcoding)
  # and writes bytes unchanged even when the process default external
  # encoding is not UTF-8 (no EncodingError / internal 70).
  def test_sidecar_writes_non_ascii_record_under_non_utf8_default_external
    with_tmpdir do |dir|
      sidecar = File.join(dir, "record.json")
      text = "{\"title\":\"\u00e9\u65e5\"}\n"
      opts = Struct.new(:sidecar).new(sidecar)
      temp_path, temp_io = Dan::CLI.create_sidecar_temp(sidecar)
      begin
        assert_nil temp_io.external_encoding
      ensure
        temp_io.close
        File.delete(temp_path)
      end
      previous = Encoding.default_external
      begin
        Encoding.default_external = Encoding::US_ASCII
        Dan::CLI.write_sidecar!(opts, text)
      ensure
        Encoding.default_external = previous
      end
      assert_equal text.bytes, File.binread(sidecar).bytes
      assert_equal ["record.json"], Dir.children(dir).sort
    end
  end

  # INV-019: sidecar conflict detection uses canonical file identity, so
  # symlinked files, symlinked directories and hard links to an input are
  # rejected before any write and the input file is untouched.
  def test_sidecar_conflict_uses_canonical_file_identity
    with_tmpdir do |dir|
      snapshot = File.join(dir, "snap.json")
      config = File.join(dir, "conf.json")
      FileUtils.cp(cli_fixture("snapshot-single.json"), snapshot)
      FileUtils.cp(fixture(CONFIG_FIXTURES, "valid-minimal.json"), config)
      original_snapshot = File.binread(snapshot)
      original_config = File.binread(config)

      # sidecar through a symlinked directory pointing at the snapshot
      linkdir = File.join(dir, "linkdir")
      File.symlink(dir, linkdir)
      out, err, status = run_cli(
        "select", "--snapshot", snapshot, "--config", config,
        "--sidecar", File.join(linkdir, "snap.json")
      )
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "sidecar_conflict", 64)

      # sidecar as a symlink to the snapshot
      alias_path = File.join(dir, "alias.json")
      File.symlink(snapshot, alias_path)
      out, err, status = run_cli(
        "select", "--snapshot", snapshot, "--config", config,
        "--sidecar", alias_path
      )
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "sidecar_conflict", 64)

      # snapshot given through a symlink, sidecar as the real file
      snap_link = File.join(dir, "snap-link.json")
      File.symlink(snapshot, snap_link)
      out, err, status = run_cli(
        "select", "--snapshot", snap_link, "--config", config,
        "--sidecar", snapshot
      )
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "sidecar_conflict", 64)

      # hard link to the config file
      hard = File.join(dir, "hard-conf.json")
      File.link(config, hard)
      out, err, status = run_cli(
        "select", "--snapshot", snapshot, "--config", config,
        "--sidecar", hard
      )
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "sidecar_conflict", 64)

      # sidecar equal to --repo-map, directly and through a symlinked dir
      map = File.join(dir, "map.json")
      FileUtils.cp(cli_fixture("repo-map.json"), map)
      original_map = File.binread(map)
      out, err, status = run_cli(
        "select", "--snapshot", snapshot, "--config", config,
        "--repo-map", map, "--sidecar", map
      )
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "sidecar_conflict", 64)

      out, err, status = run_cli(
        "select", "--snapshot", snapshot, "--config", config,
        "--repo-map", map, "--sidecar", File.join(linkdir, "map.json")
      )
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "sidecar_conflict", 64)

      assert_equal original_snapshot, File.binread(snapshot)
      assert_equal original_config, File.binread(config)
      assert_equal original_map, File.binread(map)
    end
  end

  # INV-020: invalid UTF-8 argv is a usage diagnostic (64), never an
  # internal error or an unserializable diagnostic.
  def test_invalid_utf8_argv_is_a_usage_diagnostic
    bad = "bad\xFF".dup.force_encoding(Encoding::UTF_8)
    refute bad.valid_encoding?

    out, err, status = run_cli(bad)
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_equal "invalid_encoding", parse_json(err)["error"]["code"]

    out, err, status = run_cli(
      "select", "--snapshot", cli_fixture("snapshot-single.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json"),
      "--repo", bad
    )
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_encoding", 64)
    assert stderr_utf8?(err)

    out, err, status = run_cli(
      "explain", "--issue", bad,
      "--snapshot", cli_fixture("snapshot-single.json"),
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    )
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_encoding", 64)
    assert stderr_utf8?(err)

    out, err, status = run_cli(
      "select", "--snapshot", bad,
      "--config", fixture(CONFIG_FIXTURES, "valid-minimal.json")
    )
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "invalid_encoding", 64)
    assert stderr_utf8?(err)

    # human commands also reject invalid UTF-8 argv (every argv string)
    ["version", "help"].each do |cmd|
      out, err, status = run_cli(cmd, bad)
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_encoding", 64)
      assert stderr_utf8?(err)
    end
  end

  # FIND-016 regression: the invalid-encoding diagnostic names the invoked
  # command when the command token itself is valid UTF-8.
  def test_invalid_utf8_diagnostic_names_the_invoked_command
    bad = "bad\xFF".dup.force_encoding(Encoding::UTF_8)

    out, err, status = run_cli("select", "--repo", bad)
    doc = assert_diagnostic(err, "invalid_encoding", 64)
    assert_equal "select", doc["command"]

    out, err, status = run_cli("explain", "--issue", bad)
    doc = assert_diagnostic(err, "invalid_encoding", 64)
    assert_equal "explain", doc["command"]

    out, err, status = run_cli("version", bad)
    doc = assert_diagnostic(err, "invalid_encoding", 64)
    assert_equal "version", doc["command"]

    # the program label appears only when the command token is unusable
    out, err, status = run_cli(bad)
    doc = assert_diagnostic(err, "invalid_encoding", 64)
    assert_equal "dan", doc["command"]

    # version/help aliases normalize to their command names
    [["--version", "version"], ["-v", "version"], ["--help", "help"], ["-h", "help"]].each do |token, name|
      out, err, status = run_cli(token, bad)
      doc = assert_diagnostic(err, "invalid_encoding", 64)
      assert_equal name, doc["command"]
    end

    # an unknown but usable command token is reported verbatim, both for
    # invalid_encoding and for unknown_command diagnostics
    out, err, status = run_cli("bogus", bad)
    doc = assert_diagnostic(err, "invalid_encoding", 64)
    assert_equal "bogus", doc["command"]

    out, err, status = run_cli("bogus")
    doc = assert_diagnostic(err, "unknown_command", 64)
    assert_equal "bogus", doc["command"]
  end

  # FIND-017 regression: version/help take no arguments at all; any
  # additional option or positional is a usage error, not silent success.
  def test_version_and_help_reject_extra_arguments
    ["version", "help"].each do |cmd|
      stdout, stderr, status = run_cli(cmd)
      assert_equal 0, status.exitstatus, stderr
    end

    out, err, status = run_cli("version", "--bogus")
    assert_equal 64, status.exitstatus
    assert_equal "", out
    doc = assert_diagnostic(err, "unknown_option", 64)
    assert_equal "version", doc["command"]
    assert_equal "--bogus", doc["error"]["detail"]

    out, err, status = run_cli("help", "extra")
    assert_equal 64, status.exitstatus
    assert_equal "", out
    doc = assert_diagnostic(err, "unexpected_argument", 64)
    assert_equal "help", doc["command"]
    assert_equal "extra", doc["error"]["detail"]

    out, err, status = run_cli("version", "-x")
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unknown_option", 64)

    out, err, status = run_cli("--version", "positional")
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unexpected_argument", 64)

    out, err, status = run_cli("help", "--format", "json")
    assert_equal 64, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unknown_option", 64)
  end

  def stderr_utf8?(text)
    text.dup.force_encoding(Encoding::UTF_8).valid_encoding?
  end

  # FIND-014 regression: machine streams carry UTF-8 JSON bytes even when
  # the process default_external is US-ASCII (-EUS-ASCII), both for
  # non-ASCII records on stdout and non-ASCII paths in diagnostics.
  def test_cli_emits_utf8_json_under_non_utf8_default_external
    with_tmpdir do |dir|
      doc = parse_json(File.read(cli_fixture("snapshot-single.json")))
      doc["issues"][0]["title"] = "\u00c9v\u00e9nement \u65e5\u672c\u8a9e"
      doc["issues"][0]["body"] = "## Objective\n\n\u65e5\u672c\u8a9e body"
      doc["issues"][0]["milestone"] = "\u65e5\u672c\u8a9e"
      snapshot = File.join(dir, "utf8-snapshot.json")
      File.write(snapshot, JSON.generate(doc))
      config = fixture(CONFIG_FIXTURES, "valid-minimal.json")

      stdout, stderr, status = run_cli(
        "select", "--snapshot", snapshot, "--config", config,
        env: { "RUBYOPT" => "-EUS-ASCII" }
      )
      assert_equal 0, status.exitstatus, stderr
      assert_equal "", stderr
      assert stderr_utf8?(stdout)
      out_doc = parse_json(stdout)
      assert_equal ["I_single"], out_doc["candidates"].map { |c| c["issue"] }
      assert_equal "\u00c9v\u00e9nement \u65e5\u672c\u8a9e",
                   out_doc["snapshot"]["payload"]["issues"][0]["title"]

      missing_config = File.join(dir, "caf\u00e9.json")
      out, err, status = run_cli(
        "select", "--snapshot", snapshot, "--config", missing_config,
        env: { "RUBYOPT" => "-EUS-ASCII" }
      )
      assert_equal 64, status.exitstatus
      assert_equal "", out
      assert stderr_utf8?(err)
      diag = assert_diagnostic(err, "cannot_read_file", 64)
      assert_includes diag["error"]["message"], "caf\u00e9.json"

      # non-ASCII JSON and YAML configs validate and select under -EUS-ASCII
      json_config = File.join(dir, "utf8-config.json")
      File.write(json_config, JSON.generate(
        "schema" => "dan.config/v1",
        "repository_policy" => { "readiness" => { "rules" => [], "allow_empty" => true } },
        "selection_profiles" => {
          "p" => { "filter" => { "milestone" => "\u65e5\u672c\u8a9e" }, "priority" => nil }
        }
      ))
      yaml_config = File.join(dir, "utf8-config.yaml")
      File.write(yaml_config, <<~YAML)
        schema: dan.config/v1
        repository_policy:
          readiness:
            rules: []
            allow_empty: true
        selection_profiles:
          p:
            filter:
              milestone: "\u65e5\u672c\u8a9e"
            priority: null
      YAML
      [json_config, yaml_config].each do |path|
        out, err, status = run_cli(
          "validate-config", path, env: { "RUBYOPT" => "-EUS-ASCII" }
        )
        assert_equal 0, status.exitstatus, err
        assert_equal "", err
        assert stderr_utf8?(out)
        assert_equal true, parse_json(out)["valid"]
      end
      out, err, status = run_cli(
        "select", "--snapshot", snapshot, "--config", json_config, "--profile", "p",
        env: { "RUBYOPT" => "-EUS-ASCII" }
      )
      assert_equal 0, status.exitstatus, err
      assert_equal "", err
      assert stderr_utf8?(out)
      assert_equal ["I_single"], parse_json(out)["candidates"].map { |c| c["issue"] }
    end
  end

  # INV-021: OWNER/NAME designators resolve through the source adapter's
  # explicit repository map; opaque-id snapshots fail closed without it.
  def test_owner_name_resolution_uses_explicit_repo_map
    config = fixture(CONFIG_FIXTURES, "valid-minimal.json")
    opaque = cli_fixture("snapshot-opaque.json")
    repo_map = cli_fixture("repo-map.json")

    stdout, stderr, status = run_cli(
      "select", "--snapshot", opaque, "--config", config,
      "--repo", "acme/widgets", "--repo-map", repo_map
    )
    assert_equal 0, status.exitstatus, stderr
    doc = parse_json(stdout)
    assert_equal [{ "host" => "github.com", "repository" => "R_kgDO_abc" }], doc["scope"]
    assert_equal ["I_opaque"], doc["candidates"].map { |c| c["issue"] }

    stdout, stderr, status = run_cli(
      "explain", "--issue", "acme/widgets#7", "--snapshot", opaque,
      "--config", config, "--repo-map", repo_map
    )
    assert_equal 0, status.exitstatus, stderr
    doc = parse_json(stdout)
    assert_equal "I_opaque", doc["issue"]["issue"]
    assert_equal 7, doc["issue"]["display_number"]
    assert_equal true, doc["selected"]

    # explain from a retained record with the same explicit map
    with_tmpdir do |dir|
      record_path = File.join(dir, "record.json")
      _out, err, status = run_cli(
        "select", "--snapshot", opaque, "--config", config,
        "--repo", "acme/widgets", "--repo-map", repo_map,
        "--sidecar", record_path
      )
      assert_equal 0, status.exitstatus, err
      stdout, stderr, status = run_cli(
        "explain", "--issue", "acme/widgets#7", "--record", record_path,
        "--repo-map", repo_map
      )
      assert_equal 0, status.exitstatus, stderr
      assert_equal "record", parse_json(stdout)["mode"]
      assert_equal "I_opaque", parse_json(stdout)["issue"]["issue"]
    end

    # without a map, opaque ids fail closed instead of being guessed
    out, err, status = run_cli(
      "select", "--snapshot", opaque, "--config", config, "--repo", "acme/widgets"
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unresolvable_repo", 66)

    out, err, status = run_cli(
      "explain", "--issue", "acme/widgets#7", "--snapshot", opaque, "--config", config
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unresolvable_issue_address", 66)

    # map entry outside the snapshot scope fails closed
    out, err, status = run_cli(
      "select", "--snapshot", opaque, "--config", config,
      "--repo", "acme/widgets", "--repo-map", cli_fixture("repo-map-outside.json")
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unresolvable_repo", 66)

    # designator absent from an explicit map fails closed (no fallback)
    out, err, status = run_cli(
      "select", "--snapshot", opaque, "--config", config,
      "--repo", "other/repo", "--repo-map", repo_map
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "unresolvable_repo", 66)

    # an explicit map suppresses direct designator matching even when a
    # scope entry stores the designator string
    with_tmpdir do |dir|
      other_map = File.join(dir, "other-map.json")
      File.write(other_map, JSON.generate(
        "other/repo" => { "host": "github.com", "repository": "acme/widgets" }
      ))
      out, err, status = run_cli(
        "select", "--snapshot", cli_fixture("snapshot-multihost.json"),
        "--config", config, "--repo", "acme/widgets", "--repo-map", other_map
      )
      assert_equal 66, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "unresolvable_repo", 66)
    end

    # two designators resolving to the same identity is a scope mismatch
    with_tmpdir do |dir|
      dup_map = File.join(dir, "dup-map.json")
      File.write(dup_map, JSON.generate(
        "acme/widgets" => { "host" => "github.com", "repository" => "R_kgDO_abc" },
        "acme/alias" => { "host" => "github.com", "repository" => "R_kgDO_abc" }
      ))
      out, err, status = run_cli(
        "select", "--snapshot", opaque, "--config", config,
        "--repo", "acme/widgets", "--repo", "acme/alias",
        "--repo-map", dup_map
      )
      assert_equal 66, status.exitstatus
      assert_equal "", out
      diag = assert_diagnostic(err, "scope_mismatch", 66)
      assert_equal "duplicate_resolved_repository", diag["error"]["detail"]["reason"]
    end

    # malformed maps fail closed
    ["repo-map-invalid.json", "repo-map-bad-key.json"].each do |name|
      out, err, status = run_cli(
        "select", "--snapshot", opaque, "--config", config,
        "--repo", "acme/widgets", "--repo-map", cli_fixture(name)
      )
      assert_equal 66, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_repo_map", 66)
    end

    out, err, status = run_cli(
      "select", "--snapshot", opaque, "--config", config,
      "--repo", "acme/widgets", "--repo-map", "/nonexistent/map.json"
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "source_unavailable", 66)

    with_tmpdir do |dir|
      array_map = File.join(dir, "array.json")
      File.write(array_map, "[]")
      out, err, status = run_cli(
        "select", "--snapshot", opaque, "--config", config,
        "--repo", "acme/widgets", "--repo-map", array_map
      )
      assert_equal 66, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_repo_map", 66)

      big_map = File.join(dir, "big.json")
      entries = (1..65).map { |i| "\"org/repo-#{i}\":{\"host\":\"github.com\",\"repository\":\"R_#{i}\"}" }
      File.write(big_map, "{" + entries.join(",") + "}")
      out, err, status = run_cli(
        "select", "--snapshot", opaque, "--config", config,
        "--repo", "acme/widgets", "--repo-map", big_map
      )
      assert_equal 66, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "invalid_repo_map", 66)

      # byte bound: 64 schema-valid entries whose values exceed 64 KiB
      long_map = File.join(dir, "long.json")
      long_entries = (1..64).map do |i|
        "\"org/repo-#{i}\":{\"host\":\"#{"h" * 510}\",\"repository\":\"#{"R" * 510}\"}"
      end
      File.write(long_map, "{" + long_entries.join(",") + "}")
      assert File.size(long_map) > Dan::Adapters::SnapshotFile::MAX_REPO_MAP_BYTES
      out, err, status = run_cli(
        "select", "--snapshot", opaque, "--config", config,
        "--repo", "acme/widgets", "--repo-map", long_map
      )
      assert_equal 66, status.exitstatus
      assert_equal "", out
      assert_diagnostic(err, "input_too_large", 66)
    end

    # ambiguous direct designator match across hosts fails closed
    multi = cli_fixture("snapshot-multihost.json")
    out, err, status = run_cli(
      "select", "--snapshot", multi, "--config", config, "--repo", "acme/widgets"
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "ambiguous_repo", 66)

    out, err, status = run_cli(
      "explain", "--issue", "acme/widgets#7", "--snapshot", multi, "--config", config
    )
    assert_equal 66, status.exitstatus
    assert_equal "", out
    assert_diagnostic(err, "ambiguous_issue_address", 66)

    # a map disambiguates the same repository name across hosts
    with_tmpdir do |dir|
      map = File.join(dir, "multi-map.json")
      File.write(map, JSON.generate(
        "acme/widgets" => { "host" => "github.com", "repository" => "acme/widgets" }
      ))
      stdout, stderr, status = run_cli(
        "explain", "--issue", "acme/widgets#7", "--snapshot", multi,
        "--config", config, "--repo-map", map
      )
      assert_equal 0, status.exitstatus, stderr
      assert_equal "I_gh", parse_json(stdout)["issue"]["issue"]
    end
  end
end
