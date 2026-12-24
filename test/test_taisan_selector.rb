# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"
require "json"
require "tmpdir"
require "fileutils"
require "digest"
require "stringio"
require "socket"
require "timeout"

# Subprocess contract tests for the bounded Taisan selector executable
# (docs/taisan-selector-v1.md): stdin framing, request failure taxonomy,
# policy revision resolution, monotonic deadline, golden singleton
# mapping, response bounds, sidecar evidence and stdout hygiene.
class TestTaisanSelector < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  EXE = File.join(ROOT, "exe", "dan-selector")
  FIXTURES = File.expand_path("fixtures/taisan", __dir__)
  CUSTOM_RULES = File.expand_path("fixtures/custom_rules", __dir__)
  POLICY = File.join(FIXTURES, "policy-revision.json")
  SNAPSHOT = File.join(FIXTURES, "snapshot.json")
  REQUEST = File.join(FIXTURES, "request.json")
  SUCCESS = File.join(FIXTURES, "success-response.json")
  EMPTY = File.join(FIXTURES, "empty-response.json")

  def fixture(path)
    JSON.parse(File.read(path))
  end

  def now_ms
    (Time.now.to_r * 1000).floor
  end

  def base_request(overrides = {})
    request = fixture(REQUEST)
    request["deadline_unix_ms"] = now_ms + 60_000
    overrides.each { |key, value| request[key] = value }
    request
  end

  def request_bytes(request = base_request)
    JSON.generate(request)
  end

  def run_selector(bytes, policy: POLICY, snapshot: SNAPSHOT, sidecar: nil, argv: nil)
    args = argv || ["--policy", policy, "--snapshot", snapshot]
    args += ["--sidecar", sidecar] unless sidecar.nil?
    Open3.capture3(RbConfig.ruby, EXE, *args, stdin_data: bytes)
  end


  def run_selector_with_timeout(bytes, argv:, timeout:)
    stdout = stderr = status = nil
    Open3.popen3(RbConfig.ruby, EXE, *argv) do |stdin, out, err, thr|
      stdin.write(bytes)
      stdin.close
      begin
        Timeout.timeout(timeout) do
          stdout = out.read
          stderr = err.read
          status = thr.value
        end
      rescue Timeout::Error
        begin
          Process.kill("KILL", thr.pid)
        rescue SystemCallError
          nil
        end
        flunk "selector blocked on input: #{argv.inspect}"
      ensure
        out.close unless out.closed?
        err.close unless err.closed?
      end
    end
    [stdout, stderr, status]
  end

  def assert_wire(stdout, stderr, status, expected_status, code: nil, request_id: :unset)
    assert_equal 0, status.exitstatus, "wire responses must exit 0 (stderr=#{stderr})"
    assert_equal "", stderr
    assert_equal 1, stdout.count("\n"), "stdout must be one canonical JSON line"
    doc = JSON.parse(stdout)
    violations = Dan::Schema.check("taisan.selector-protocol/v1", doc)
    assert_empty violations.map(&:code), "response must satisfy the pinned Taisan schema"
    assert_equal expected_status, doc["status"]
    if code
      assert_equal code, doc["error"]["code"]
      message = doc["error"]["message"]
      assert_operator message.bytesize, :>=, 1
      assert_operator message.bytesize, :<=, 256
      refute_match(/[\u0000-\u001f\u007f-\u009f]/, message)
    end
    unless request_id == :unset
      if request_id.nil?
        assert_nil doc["request_id"]
      else
        assert_equal request_id, doc["request_id"]
      end
    end
    doc
  end

  def write_json(dir, name, doc)
    path = File.join(dir, name)
    File.write(path, JSON.generate(doc))
    path
  end

  # INV-005, INV-006: golden singleton mapping matches the frozen
  # success fixture exactly (fields, key, provenance, order), and a valid
  # empty selection is distinct from failure.
  def test_golden_singleton_mapping_matches_wire_fixture
    stdout, stderr, status = run_selector(request_bytes)
    doc = assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
    assert_equal fixture(SUCCESS), doc
    assert_equal Dan::Schema::CanonicalJson.emit(fixture(SUCCESS)) + "\n", stdout

    candidate = doc["candidates"].first
    assert_equal 1, candidate["sources"].length
    assert_equal "a49da6a1b3afb4329ffc90ba2e6a92eb3b8aa247dda2d99e3125368e2d04bd5d",
                 Dan::Taisan::Wire.proposal_key(
                   selector: candidate["selector"],
                   selector_version: candidate["selector_version"],
                   policy_revision: candidate["policy_revision"],
                   sources: candidate["sources"], task: candidate["task"],
                   required_permissions: candidate["required_permissions"]
                 )
    assert_equal ["Do not change public interfaces.", "Run the full test suite."],
                 candidate["task"]["constraints"]
    assert_equal ["bundle", "exec", "rake"], candidate["task"]["verification_argv"]
    assert_equal ["read_repository", "workspace_write"], candidate["required_permissions"]
    assert_equal({ "snapshot_cursor" => nil, "fetched_unix_seconds" => 1_797_638_400 },
                 candidate["provenance"])

    request = base_request
    request["excluded_sources"] << {
      "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
      "issue" => "I_kwDO_issue1",
      "display_number" => 11
    }
    empty_out, empty_err, empty_status = run_selector(request_bytes(request))
    empty = assert_wire(empty_out, empty_err, empty_status, "ok", request_id: "req-001")
    assert_equal fixture(EMPTY), empty
  end

  # INV-002, INV-003, INV-004, INV-006, INV-010: a request declaring the
  # optional task members gets a schema-valid response echoing them
  # verbatim with the golden key, while malformed/oversized declarations
  # fail closed as bounded wire errors.
  def test_optional_task_members_end_to_end_bounded_response
    request = base_request(
      "additional_verification_argv" => [["bundle", "exec", "rubocop"],
                                         ["ruby", "-Ilib", "exe/dan"]],
      "verification_writable_paths" => ["dist", "coverage"]
    )
    stdout, stderr, status = run_selector(request_bytes(request))
    doc = assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
    candidate = doc["candidates"].first
    assert_equal [["bundle", "exec", "rubocop"], ["ruby", "-Ilib", "exe/dan"]],
                 candidate["task"]["additional_verification_argv"]
    assert_equal ["dist", "coverage"], candidate["task"]["verification_writable_paths"]
    assert_equal "175e060222e3178a4e8710b7d760e155f80da62e4043017f2d6150b5f87318aa",
                 candidate["key"]
    assert_equal candidate["key"],
                 Dan::Taisan::Wire.proposal_key(
                   selector: candidate["selector"],
                   selector_version: candidate["selector_version"],
                   policy_revision: candidate["policy_revision"],
                   sources: candidate["sources"], task: candidate["task"],
                   required_permissions: candidate["required_permissions"]
                 )

    bad_primary = base_request(
      "verification_argv" => [],
      "additional_verification_argv" => [["bundle", "exec", "rake"]]
    )
    bad_out, bad_err, bad_status = run_selector(request_bytes(bad_primary))
    assert_wire(bad_out, bad_err, bad_status, "error",
                code: "invalid_request", request_id: "req-001")

    bad_path = base_request("verification_writable_paths" => ["../dist"])
    path_out, path_err, path_status = run_selector(request_bytes(bad_path))
    assert_wire(path_out, path_err, path_status, "error",
                code: "invalid_request", request_id: "req-001")

    over_path = base_request("verification_writable_paths" => ["あ" * 200])
    over_out, over_err, over_status = run_selector(request_bytes(over_path))
    assert_wire(over_out, over_err, over_status, "error",
                code: "input_limit", request_id: "req-001")
  end

  # INV-008: full evidence only in the caller-configured sidecar; stdout
  # stays clean and contains no selection-record fields.
  def test_sidecar_holds_evidence_and_stdout_is_hygienic
    Dir.mktmpdir("dan-selector-sidecar") do |dir|
      sidecar = File.join(dir, "record.json")
      stdout, stderr, status = run_selector(request_bytes, sidecar: sidecar)
      doc = assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
      refute doc.key?("record")
      refute doc.key?("evaluations")
      refute doc["candidates"].first.key?("evaluations")

      raw = File.read(sidecar)
      assert_equal 1, raw.count("\n")
      record_doc = JSON.parse(raw)
      assert_equal "dan.selection-record/v1", record_doc["schema"]
      record = Dan::Domain::Loader.record(record_doc)
      assert_equal record.digest, record_doc["digest"]
      assert_equal ["req-001"], record.operational.request_ids
      assert_equal "7", record.policy.revision
      assert_equal ["I_kwDO_issue1"], record.candidates.map { |c| c.issue.identity.issue }
      assert_equal 2, record.evaluations.length
      assert_equal 0o600, File.stat(sidecar).mode & 0o777

      # #51: the evidence keeps Dan's internal node_id identity while the
      # wire source carries the decimal display_number identity.
      assert_equal "11", doc["candidates"].first["sources"].first["issue"]["issue"]
      missing = File.join(dir, "missing", "record.json")
      fail_out, fail_err, fail_status = run_selector(request_bytes, sidecar: missing)
      failed = assert_wire(fail_out, fail_err, fail_status, "error",
                           code: "internal_error", request_id: "req-001")
      refute failed.key?("candidates")
      refute File.exist?(missing)
    end
  end

  # INV-001: every malformed/oversize request boundary yields one bounded
  # schema-valid failure response, never a crash or partial success.
  def test_malformed_request_boundaries_return_bounded_failures
    valid = request_bytes
    depth = "[" * 17 + "]" * 17
    deeply_nested = '{"protocol_version":"1","capabilities":["grouped_sources_v1"],"x":' + depth + "}"

    cases = [
      ["empty", "", "invalid_request"],
      ["bad json", "{bad", "invalid_request"],
      ["duplicate key", '{"protocol_version":"1","protocol_version":"2"}', "invalid_request"],
      ["bom", "\uFEFF" + valid, "invalid_request"],
      ["trailing content", valid + " trailing", "invalid_request"],
      ["two values", valid + valid, "invalid_request"],
      ["invalid utf8", "{\xff}".dup.force_encoding(Encoding::BINARY), "invalid_request"],
      ["non-object root", "[]", "invalid_request"],
      ["depth over 16", deeply_nested, "invalid_request"],
      ["oversize", " " * (Dan::Taisan::Selector::MAX_REQUEST_BYTES + 1), "input_limit"]
    ]

    refute Dan::Taisan::Selector.container_depth_exceeded?(JSON.parse("[" * 16 + "]" * 16))
    assert Dan::Taisan::Selector.container_depth_exceeded?(JSON.parse("[" * 17 + "]" * 17))

    cases.each do |label, bytes, expected_code|
      stdout, stderr, status = run_selector(bytes)
      doc = assert_wire(stdout, stderr, status, "error",
                        code: expected_code, request_id: nil)
      refute doc.key?("candidates"), "#{label} must not carry candidates"
      assert_operator stdout.bytesize, :<=, Dan::Taisan::Selector::MAX_RESPONSE_BYTES
    end
  end

  # INV-002: version/capability precede schema; byte bounds, exclusion
  # scope/uniqueness and protocol deadline bounds fail closed.
  def test_request_semantics_and_byte_bounds_fail_closed
    request = base_request("protocol_version" => "2")
    doc = assert_wire(*run_selector(request_bytes(request)), "error",
                     code: "unsupported_version", request_id: "req-001")
    assert_equal "The selector protocol version is not supported.", doc["error"]["message"]

    request = base_request("capabilities" => ["grouped_sources_v1", "other"])
    assert_wire(*run_selector(request_bytes(request)), "error",
                code: "unsupported_capability", request_id: "req-001")

    request = base_request
    request.delete("capabilities")
    assert_wire(*run_selector(request_bytes(request)), "error",
                code: "unsupported_capability", request_id: "req-001")

    request = base_request("unknown_field" => true)
    assert_wire(*run_selector(request_bytes(request)), "error",
                code: "invalid_request", request_id: "req-001")

    request = base_request("max_candidates" => 1.0)
    assert_wire(*run_selector(request_bytes(request)), "error",
                code: "invalid_request", request_id: "req-001")

    request = base_request("request_id" => "あ" * 200)
    assert_wire(*run_selector(request_bytes(request)), "error",
                code: "input_limit", request_id: nil)

    request = base_request("task_constraints" => ["あ" * 1_500])
    assert_wire(*run_selector(request_bytes(request)), "error",
                code: "input_limit", request_id: "req-001")

    request = base_request
    request["excluded_sources"].first["repository"]["repository"] = "other-repo"
    assert_wire(*run_selector(request_bytes(request)), "error",
                code: "invalid_request", request_id: "req-001")

    request = base_request
    request["excluded_sources"] << request["excluded_sources"].first.merge("display_number" => 99)
    assert_wire(*run_selector(request_bytes(request)), "error",
                code: "invalid_request", request_id: "req-001")

    request = base_request("deadline_unix_ms" => now_ms + 600_000)
    assert_wire(*run_selector(request_bytes(request)), "error",
                code: "invalid_request", request_id: "req-001")
  end

  # INV-003: policy_revision resolves exact-match from the configured
  # registry only; unknown revision, invalid registry/config/profile and
  # oversized defaults fail closed.
  def test_policy_revision_resolution_is_fail_closed
    Dir.mktmpdir("dan-selector-policy") do |dir|
      request = base_request("policy_revision" => 8)
      assert_wire(*run_selector(request_bytes(request)), "error",
                  code: "invalid_request", request_id: "req-001")

      missing = File.join(dir, "missing.json")
      assert_wire(*run_selector(request_bytes, policy: missing), "error",
                  code: "invalid_request", request_id: "req-001")

      bad_json = File.join(dir, "bad.json")
      File.write(bad_json, "{bad")
      assert_wire(*run_selector(request_bytes, policy: bad_json), "error",
                  code: "invalid_request", request_id: "req-001")

      registry = fixture(POLICY)
      registry.delete("task_defaults")
      schema_bad = write_json(dir, "schema-bad.json", registry)
      assert_wire(*run_selector(request_bytes, policy: schema_bad), "error",
                  code: "invalid_request", request_id: "req-001")

      selector_bad = fixture(POLICY).merge("selector" => "other")
      assert_wire(*run_selector(request_bytes, policy: write_json(dir, "selector-bad.json", selector_bad)),
                  "error", code: "invalid_request", request_id: "req-001")

      version_bad = fixture(POLICY).merge("selector_version" => 2)
      assert_wire(*run_selector(request_bytes, policy: write_json(dir, "version-bad.json", version_bad)),
                  "error", code: "invalid_request", request_id: "req-001")

      profile_bad = fixture(POLICY).merge("profile" => "missing")
      assert_wire(*run_selector(request_bytes, policy: write_json(dir, "profile-bad.json", profile_bad)),
                  "error", code: "invalid_request", request_id: "req-001")

      config_bad = fixture(POLICY)
      config_bad["config"] = { "schema" => "dan.config/v1" }
      assert_wire(*run_selector(request_bytes, policy: write_json(dir, "config-bad.json", config_bad)),
                  "error", code: "invalid_request", request_id: "req-001")

      defaults_bad = fixture(POLICY)
      defaults_bad["task_defaults"]["constraints"] = [""]
      assert_wire(*run_selector(request_bytes, policy: write_json(dir, "defaults-bad.json", defaults_bad)),
                  "error", code: "invalid_request", request_id: "req-001")

      defaults_overflow = fixture(POLICY)
      defaults_overflow["task_defaults"]["constraints"] =
        (1..64).map { |i| "default constraint " + i.to_s }
      overflow_path = write_json(dir, "defaults-overflow.json", defaults_overflow)
      assert_wire(*run_selector(request_bytes, policy: overflow_path), "error",
                  code: "member_limit", request_id: "req-001")
    end
  end

  # INV-004: deadline already reached or reached during staged work
  # (including a hanging custom rule) is a wire deadline_exceeded error,
  # never a partial success.
  def test_deadline_exceeded_is_wire_error
    expired = base_request("deadline_unix_ms" => now_ms - 1)
    doc = assert_wire(*run_selector(request_bytes(expired)), "error",
                     code: "deadline_exceeded", request_id: "req-001")
    refute doc.key?("candidates")

    Dir.mktmpdir("dan-selector-hang") do |dir|
      marker = File.join(dir, "rule-started")
      registry = fixture(POLICY)
      registry["config"]["repository_policy"]["readiness"] = {
        "rules" => [
          { "type" => "custom/hang", "version" => 1, "params" => {}, "when" => nil }
        ],
        "allow_empty" => false
      }
      registry["config"]["repository_policy"]["custom_rules"] = [
        {
          "id" => "custom/hang", "version" => 1,
          "argv" => [
            RbConfig.ruby, File.join(CUSTOM_RULES, "marker_hang_rule.rb"), marker
          ],
          "env_allowlist" => [], "inputs" => [],
          "limits" => {
            "max_request_bytes" => 65_536, "max_response_bytes" => 65_536,
            "max_wall_ms" => 30_000, "max_stderr_bytes" => 8192
          }
        }
      ]
      policy_path = write_json(dir, "hang-policy.json", registry)
      # The deadline must be long enough for the selector and rule
      # subprocess startup, and the marker proves the custom rule was
      # actually spawned (a request that expired before spawn never
      # writes it) before RuleHost cancelled it at the invocation deadline.
      request = base_request("deadline_unix_ms" => now_ms + 2_000)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      stdout, stderr, status = run_selector(request_bytes(request), policy: policy_path)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      hang_doc = assert_wire(stdout, stderr, status, "error",
                             code: "deadline_exceeded", request_id: "req-001")
      refute hang_doc.key?("candidates")
      assert File.exist?(marker), "custom rule must start before the deadline expires"
      assert_equal "started\n", File.read(marker)
      assert_operator elapsed, :<, 5.0
    end

    timed_request = base_request
    advancing = AdvanceOnReadClock.new(timed_request["deadline_unix_ms"] - 1000, 400)
    options = Dan::Adapters::TaisanSelector::Options.new(
      policy: POLICY, snapshot: SNAPSHOT, sidecar: nil
    )
    text = Dan::Adapters::TaisanSelector.handle(
      request_bytes: request_bytes(timed_request), options: options, clock: advancing
    )
    parsed = JSON.parse(text)
    assert_equal "error", parsed["status"]
    assert_equal "deadline_exceeded", parsed["error"]["code"]
    assert_equal "req-001", parsed["request_id"]
  end

  # INV-007: a later failing candidate or an over-bound response rejects
  # the complete invocation with zero partial candidates.
  def test_no_partial_response_on_candidate_or_response_failure
    Dir.mktmpdir("dan-selector-partial") do |dir|
      snapshot = fixture(SNAPSHOT)
      snapshot["issues"][1]["content_digest"] = "f" * 64
      snapshot_path = write_json(dir, "mismatch-snapshot.json", snapshot)
      sidecar = File.join(dir, "partial.json")
      request = base_request
      request["excluded_sources"] = []
      stdout, stderr, status = run_selector(
        request_bytes(request), snapshot: snapshot_path, sidecar: sidecar
      )
      doc = assert_wire(stdout, stderr, status, "error",
                        code: "internal_error", request_id: "req-001")
      refute doc.key?("candidates")
      refute File.exist?(sidecar)
    end

    Dir.mktmpdir("dan-selector-oversize") do |dir|
      issues = (1..18).map do |index|
        issue_id = "I_oversize_" + index.to_s
        title = "Oversize candidate " + index.to_s
        body = "body"
        {
          "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
          "issue" => issue_id,
          "display_number" => index,
          "revision" => "rev-" + index.to_s,
          "content_digest" => Dan::Taisan::Wire.issue_content_digest(title, body),
          "title" => title, "body" => body, "labels" => [], "milestone" => nil,
          "state" => "open", "state_reason" => nil,
          "created_at" => "2026-12-01T00:00:00Z",
          "updated_at" => "2026-12-01T00:00:00Z",
          "in_flight" => []
        }
      end
      snapshot = fixture(SNAPSHOT)
      snapshot["issues"] = issues
      snapshot_path = write_json(dir, "oversize-snapshot.json", snapshot)

      constraints = (1..60).map do |index|
        prefix = "constraint-"
        suffix = "-" + index.to_s
        prefix + ("x" * (4_096 - prefix.bytesize - suffix.bytesize)) + suffix
      end
      request = base_request(
        "excluded_sources" => [],
        "max_candidates" => 32,
        "task_constraints" => constraints
      )
      sidecar = File.join(dir, "oversize.json")
      stdout, stderr, status = run_selector(
        request_bytes(request), snapshot: snapshot_path, sidecar: sidecar
      )
      doc = assert_wire(stdout, stderr, status, "error",
                        code: "member_limit", request_id: "req-001")
      refute doc.key?("candidates")
      assert_operator stdout.bytesize, :<, 1_024
      refute File.exist?(sidecar)
    end
  end

  # #51 / INV-005: a selected issue with no display_number has no usable
  # Taisan identity, so the whole invocation fails closed with one bounded
  # failure response and zero partial candidates or sidecar evidence.
  def test_issue_51_missing_display_number_rejects_whole_invocation
    # Both an early failing candidate and a later failing candidate (with an
    # earlier valid candidate) must reject the whole invocation without
    # emitting partial candidates or sidecar evidence.
    [0, 1].each do |broken_index|
      Dir.mktmpdir("dan-selector-no-number") do |dir|
        snapshot = fixture(SNAPSHOT)
        snapshot["issues"][broken_index]["display_number"] = nil
        snapshot_path = write_json(dir, "no-number-snapshot.json", snapshot)
        sidecar = File.join(dir, "record.json")
        request = base_request
        # The fixture request excludes issue 12; clear it so both issues are
        # selected when the later issue is the broken one.
        request["excluded_sources"] = [] if broken_index == 1

        stdout, stderr, status = run_selector(
          request_bytes(request), snapshot: snapshot_path, sidecar: sidecar
        )
        doc = assert_wire(stdout, stderr, status, "error",
                          code: "internal_error", request_id: "req-001")
        refute doc.key?("candidates")
        assert_equal Dan::Taisan::Wire::FAILURE_MESSAGES["internal_error"],
                     doc["error"]["message"]
        refute File.exist?(sidecar)
      end
    end
  end

  # #51 / INV-006: a schema-valid Taisan exclusion naming the emitted
  # decimal issue identity blocks the matching snapshot issue by scoped
  # identity even when display_number is null; legacy node_id identity
  # exclusions, non-null display_number exclusions and mixed duplicate
  # forms all block, and the sidecar record keeps Dan's internal identity.
  def test_issue_51_decimal_excluded_source_blocks_without_display_number
    issue2_exclusion = base_request["excluded_sources"].first
    decimal_identity = {
      "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
      "issue" => "11",
      "display_number" => nil
    }

    [nil, 11].each do |number|
      Dir.mktmpdir("dan-selector-decimal-exclusion") do |dir|
        sidecar = File.join(dir, "record.json")
        request = base_request
        request["excluded_sources"] = [
          decimal_identity.merge("display_number" => number),
          issue2_exclusion
        ]
        stdout, stderr, status = run_selector(
          request_bytes(request), sidecar: sidecar
        )
        doc = assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
        assert_equal fixture(EMPTY), doc
        assert_empty doc["candidates"]

        record_doc = JSON.parse(File.read(sidecar))
        record = Dan::Domain::Loader.record(record_doc)
        assert_equal ["I_kwDO_issue1", "I_kwDO_issue2"],
                     record.exclusions.map { |ref| ref.identity.issue }.sort
        issue1 = record.evaluations.find do |entry|
          entry.issue.identity.issue == "I_kwDO_issue1"
        end
        assert_equal :blocked, issue1.availability.result
        assert_includes issue1.availability.reasons, "caller_excluded_identity"
        assert_includes issue1.availability.reasons, "caller_excluded_display_number" if number == 11
      end
    end

    # Both the wire decimal identity and the internal opaque identity in one
    # request resolve to the same internal identity and still succeed.
    duplicate_forms = base_request
    duplicate_forms["excluded_sources"] = [
      decimal_identity,
      {
        "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
        "issue" => "I_kwDO_issue1",
        "display_number" => nil
      },
      issue2_exclusion
    ]
    stdout, stderr, status = run_selector(request_bytes(duplicate_forms))
    assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
    assert_equal fixture(EMPTY), JSON.parse(stdout)

    # Conflicting non-null display_number metadata for the same resolved
    # internal identity is rejected fail-closed instead of dropping one
    # number match.
    conflicting = base_request
    conflicting["excluded_sources"] = [
      decimal_identity.merge("display_number" => 11),
      {
        "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
        "issue" => "I_kwDO_issue1",
        "display_number" => 12
      },
      issue2_exclusion
    ]
    stdout, stderr, status = run_selector(request_bytes(conflicting))
    doc = assert_wire(stdout, stderr, status, "error",
                      code: "invalid_request", request_id: "req-001")
    refute doc.key?("candidates")

    # A decimal exclusion that names no observed issue's Taisan identity is
    # retained verbatim and never blocks an unrelated issue.
    other_decimal = base_request
    other_decimal["excluded_sources"] = [
      decimal_identity.merge("issue" => "99"),
      issue2_exclusion
    ]
    stdout, stderr, status = run_selector(request_bytes(other_decimal))
    doc = assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
    assert_equal fixture(SUCCESS), doc
  end

  # INV-009: unreadable/malformed source or policy never leaks paths,
  # exception text, source content or secrets; fixed bounded messages only.
  def test_failure_responses_are_redacted_and_schema_valid
    Dir.mktmpdir("dan-selector-redaction") do |dir|
      missing_snapshot = File.join(dir, "secret-missing-snapshot.json")
      stdout, stderr, status = run_selector(request_bytes, snapshot: missing_snapshot)
      doc = assert_wire(stdout, stderr, status, "error",
                        code: "source_unavailable", request_id: "req-001")
      assert_equal "Required source facts could not be collected.", doc["error"]["message"]
      refute_includes stdout, "secret-missing-snapshot"
      refute_includes stderr, "secret-missing-snapshot"

      malformed = File.join(dir, "malformed-snapshot.json")
      File.write(malformed, '{"SECRET_VALUE":')
      stdout, stderr, status = run_selector(request_bytes, snapshot: malformed)
      doc = assert_wire(stdout, stderr, status, "error",
                        code: "source_unavailable", request_id: "req-001")
      refute_includes stdout + stderr, "SECRET_VALUE"
      refute_includes stdout + stderr, malformed

      wrong_scope = fixture(SNAPSHOT)
      wrong_scope["scope"] = [{ "host" => "github.com", "repository" => "other-repo" }]
      wrong_scope["issues"] = []
      wrong_scope_path = write_json(dir, "wrong-scope.json", wrong_scope)
      assert_wire(*run_selector(request_bytes, snapshot: wrong_scope_path), "error",
                  code: "source_unavailable", request_id: "req-001")

      missing_policy = File.join(dir, "secret-missing-policy.json")
      stdout, stderr, status = run_selector(request_bytes, policy: missing_policy)
      doc = assert_wire(stdout, stderr, status, "error",
                        code: "invalid_request", request_id: "req-001")
      assert_equal "The selector request or its policy revision is invalid.", doc["error"]["message"]
      refute_includes stdout + stderr, "secret-missing-policy"
    end
  end

  # INV-010: concurrent invocations keep sidecar evidence atomic and
  # leave no temporary files behind.
  def test_concurrent_invocations_keep_sidecar_evidence_intact
    Dir.mktmpdir("dan-selector-concurrent") do |dir|
      sidecars = [File.join(dir, "a.json"), File.join(dir, "b.json")]
      results = sidecars.map do |sidecar|
        Thread.new { run_selector(request_bytes, sidecar: sidecar) }
      end.map(&:value)

      digests = results.each_with_index.map do |(stdout, stderr, status), index|
        assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
        record_doc = JSON.parse(File.read(sidecars[index]))
        record = Dan::Domain::Loader.record(record_doc)
        assert_equal record.digest, record_doc["digest"]
        record.digest
      end
      assert_equal 1, digests.uniq.length
      assert_empty Dir.children(dir).reject { |name| %w[a.json b.json].include?(name) }
    end
  end

  # Argv grammar failures are transport/config errors (exit 64, empty
  # stdout), not wire failure responses.
  def test_argv_errors_exit_64_without_wire_output
    cases = [
      [],
      ["--policy", POLICY],
      ["--snapshot", SNAPSHOT],
      ["--policy", POLICY, "--snapshot", SNAPSHOT, "--unknown", "x"],
      ["--policy", POLICY, "--policy", POLICY, "--snapshot", SNAPSHOT],
      ["--policy", POLICY, "--snapshot", SNAPSHOT, "positional"],
      ["--policy", POLICY, "--snapshot", SNAPSHOT, "--sidecar", SNAPSHOT]
    ]
    cases.each do |argv|
      stdout, stderr, status = run_selector(request_bytes, argv: argv)
      assert_equal 64, status.exitstatus, "argv #{argv.inspect} must exit 64"
      assert_equal "", stdout
      assert_equal "dan-selector: invalid arguments\n", stderr
    end

    Dir.mktmpdir("dan-selector-hardlink") do |dir|
      link = File.join(dir, "snapshot-hardlink.json")
      File.link(SNAPSHOT, link)
      stdout, stderr, status = run_selector(
        request_bytes,
        argv: ["--policy", POLICY, "--snapshot", SNAPSHOT, "--sidecar", link]
      )
      assert_equal 64, status.exitstatus
      assert_equal "", stdout
      assert_equal "dan-selector: invalid arguments\n", stderr
    end
  end

  # INV-015: a separate-token value beginning with `--` is a missing
  # value, never a swallowed option or path that reaches wire output;
  # inline `--name=value` remains available for such paths.
  def test_separate_option_value_does_not_swallow_following_option
    cases = [
      ["--policy", "--snapshot", "--snapshot", SNAPSHOT],
      ["--policy", POLICY, "--snapshot", "--sidecar", SNAPSHOT]
    ]
    cases.each do |argv|
      stdout, stderr, status = run_selector(request_bytes, argv: argv)
      assert_equal 64, status.exitstatus, "argv #{argv.inspect} must exit 64"
      assert_equal "", stdout
      assert_equal "dan-selector: invalid arguments\n", stderr
    end

    assert_raises(ArgumentError) do
      Dan::Adapters::TaisanSelector.parse_argv(
        ["--policy", POLICY, "--snapshot", SNAPSHOT, "--sidecar", "--unknown"]
      )
    end

    options = Dan::Adapters::TaisanSelector.parse_argv(
      ["--policy=#{POLICY}", "--snapshot=#{SNAPSHOT}"]
    )
    assert_equal POLICY, options.policy
    assert_equal SNAPSHOT, options.snapshot
    stdout, stderr, status = run_selector(
      request_bytes, argv: ["--policy=#{POLICY}", "--snapshot=#{SNAPSHOT}"]
    )
    assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
  end

  # INV-011: a stdout write/flush transport failure exits 74 with one
  # fixed bounded ASCII stderr diagnostic and never a wire response.
  def test_stdout_transport_failure_emits_fixed_stderr_diagnostic
    request = base_request
    clock = FixedClock.new(
      wall_ms: request["deadline_unix_ms"] - 60_000, monotonic: 0.0
    )
    argv = ["--policy", POLICY, "--snapshot", SNAPSHOT]
    %i[write flush].each do |failure|
      stdout = FailingStdout.new(failure)
      stderr = StringIO.new
      status = Dan::Adapters::TaisanSelector.run(
        argv: argv,
        stdin: ByteInput.new(request_bytes(request)),
        stdout: stdout,
        stderr: stderr,
        clock: clock
      )
      assert_equal 74, status, "stdout #{failure} failure must exit 74"
      assert_equal "dan-selector: response write failed\n", stderr.string
      assert_operator stderr.string.bytesize, :<=, Dan::Taisan::Selector::MAX_STDERR_BYTES
      assert_equal "", stdout.written if failure == :write
    end
  end

  # INV-012: deadline expiry during policy read/resolve is reported as
  # deadline_exceeded even when the same stage also observes an invalid
  # registry, parse failure or unresolved revision.
  def test_policy_stage_deadline_expiry_precedes_policy_failures
    request = base_request("policy_revision" => 8)
    deadline = request["deadline_unix_ms"]
    resolution_clock = AdvanceOnReadClock.new(deadline - 450, 100)
    options = Dan::Adapters::TaisanSelector::Options.new(
      policy: POLICY, snapshot: SNAPSHOT, sidecar: nil
    )
    text = Dan::Adapters::TaisanSelector.handle(
      request_bytes: request_bytes(request), options: options, clock: resolution_clock
    )
    parsed = JSON.parse(text)
    assert_equal "error", parsed["status"]
    assert_equal "deadline_exceeded", parsed["error"]["code"]
    assert_equal "req-001", parsed["request_id"]

    Dir.mktmpdir("dan-selector-policy-clock") do |dir|
      malformed = File.join(dir, "malformed-policy.json")
      File.write(malformed, "{bad")
      parse_clock = AdvanceOnReadClock.new(deadline - 350, 100)
      parse_options = Dan::Adapters::TaisanSelector::Options.new(
        policy: malformed, snapshot: SNAPSHOT, sidecar: nil
      )
      parse_text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: parse_options,
        clock: parse_clock
      )
      parse_doc = JSON.parse(parse_text)
      assert_equal "error", parse_doc["status"]
      assert_equal "deadline_exceeded", parse_doc["error"]["code"]
      assert_equal "req-001", parse_doc["request_id"]
    end
  end

  # INV-013: a deadline that expires after the sidecar install still
  # yields deadline_exceeded and leaves no success sidecar or temp file.
  def test_deadline_expiry_after_sidecar_install_removes_sidecar
    Dir.mktmpdir("dan-selector-sidecar-deadline") do |dir|
      sidecar = File.join(dir, "record.json")
      request = base_request
      clock = SidecarAwareClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000,
        sidecar_path: sidecar,
        before_expiry: 0.0,
        after_expiry: 6.0
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "error", parsed["status"]
      assert_equal "deadline_exceeded", parsed["error"]["code"]
      assert_equal "req-001", parsed["request_id"]
      refute File.exist?(sidecar)
      assert_empty Dir.children(dir)
    end
  end

  # INV-016: the full pinned Taisan excluded_sources bound (up to 4096)
  # is accepted and retained in the selection record instead of being
  # rejected by the record schema's former 1024-item cap.
  def test_protocol_exclusion_bound_up_to_4096_is_accepted
    [1025, 4096].each do |count|
      Dir.mktmpdir("dan-selector-exclusions") do |dir|
        sidecar = File.join(dir, "record.json")
        request = base_request("deadline_unix_ms" => now_ms + 280_000)
        request["excluded_sources"] = (1..count).map do |index|
          {
            "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
            "issue" => "I_excluded_" + index.to_s,
            "display_number" => nil
          }
        end
        stdout, stderr, status = run_selector(request_bytes(request), sidecar: sidecar)
        assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
        record_doc = JSON.parse(File.read(sidecar))
        assert_equal count, record_doc["exclusions"].length
      end
    end

    Dir.mktmpdir("dan-selector-exclusions-over") do |dir|
      request = base_request("deadline_unix_ms" => now_ms + 280_000)
      request["excluded_sources"] = (1..4097).map do |index|
        {
          "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
          "issue" => "I_excluded_" + index.to_s,
          "display_number" => nil
        }
      end
      assert_wire(*run_selector(request_bytes(request)), "error",
                  code: "invalid_request", request_id: "req-001")
    end
  end

  # INV-017: reaching the monotonic deadline takes precedence over every
  # other failure code on the same stage (selection schema error, response
  # member limit, sidecar write failure). Each subcase first establishes
  # the non-deadline failure baseline with a non-expiring clock, then
  # shows the same input reports deadline_exceeded when the clock expires
  # in that failure path.
  def test_deadline_expiry_precedes_later_stage_failures
    Dir.mktmpdir("dan-selector-deadline-precedence") do |dir|
      request = base_request

      # Service.run raises Schema::Error because the effective policy
      # exceeds the record's 16 KiB boundedJson bound; the clock expires
      # in the rescue path, which must report deadline_exceeded.
      registry = fixture(POLICY)
      rules = (1..64).map do |index|
        {
          "type" => "builtin/required_section", "version" => 1,
          "params" => { "section" => ("s" * 1_000) + index.to_s },
          "when" => nil
        }
      end
      registry["config"]["repository_policy"]["readiness"] = {
        "rules" => rules, "allow_empty" => false
      }
      oversized_policy = write_json(dir, "oversized-effective-policy.json", registry)
      service_options = Dan::Adapters::TaisanSelector::Options.new(
        policy: oversized_policy, snapshot: SNAPSHOT, sidecar: nil
      )
      baseline_clock = ExpireOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, expire_on_call: 9_999
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: service_options,
        clock: baseline_clock
      )
      assert_equal "invalid_request", JSON.parse(text)["error"]["code"]
      service_clock = ExpireOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, expire_on_call: 9
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: service_options,
        clock: service_clock
      )
      assert_equal "deadline_exceeded", JSON.parse(text)["error"]["code"]
      assert_equal 9, service_clock.calls, "deadline must expire in the Service.run rescue check"

      # Response bytes exceed 4,194,304; the clock expires in the member
      # limit failure path, which must report deadline_exceeded.
      snapshot_path, oversize_request = oversize_inputs(dir)
      # Reuse the test's request deadline so the fake wall clock keeps the
      # derived monotonic deadline at exactly 5 s regardless of elapsed time.
      oversize_request["deadline_unix_ms"] = request["deadline_unix_ms"]
      response_options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: snapshot_path, sidecar: nil
      )
      baseline_clock = ExpireOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, expire_on_call: 9_999
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(oversize_request), options: response_options,
        clock: baseline_clock
      )
      assert_equal "member_limit", JSON.parse(text)["error"]["code"]
      response_clock = ExpireOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, expire_on_call: 11
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(oversize_request), options: response_options,
        clock: response_clock
      )
      assert_equal "deadline_exceeded", JSON.parse(text)["error"]["code"]
      assert_equal 11, response_clock.calls, "deadline must expire in the member_limit failure check"

      # Sidecar write fails (missing parent directory); the clock expires
      # in that failure path, which must report deadline_exceeded.
      missing = File.join(dir, "missing", "record.json")
      sidecar_options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: missing
      )
      baseline_clock = ExpireOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, expire_on_call: 9_999
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: sidecar_options,
        clock: baseline_clock
      )
      assert_equal "internal_error", JSON.parse(text)["error"]["code"]
      sidecar_clock = ExpireOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, expire_on_call: 13
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: sidecar_options,
        clock: sidecar_clock
      )
      assert_equal "deadline_exceeded", JSON.parse(text)["error"]["code"]
      assert_equal 13, sidecar_clock.calls, "deadline must expire in the sidecar write failure check"
      refute File.exist?(missing)
    end
  end

  # INV-013, INV-018: an unexpected (non-IO) exception after sidecar install
  # still rolls back under the sidecar lock, leaving no success sidecar and
  # preserving pre-existing evidence (or removing only the new file).
  def test_sidecar_rollback_handles_unexpected_post_install_clock_error
    Dir.mktmpdir("dan-selector-sidecar-clock-error-prior") do |dir|
      sidecar = File.join(dir, "record.json")
      File.write(sidecar, "prior evidence\n")
      request = base_request
      clock = RaiseAfterContentChangeClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000,
        sidecar_path: sidecar,
        prior_content: "prior evidence\n"
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "error", parsed["status"]
      assert_equal "internal_error", parsed["error"]["code"]
      assert_equal "prior evidence\n", File.read(sidecar)
      assert_equal ["record.json"], Dir.children(dir)
    end

    Dir.mktmpdir("dan-selector-sidecar-clock-error-empty") do |dir|
      sidecar = File.join(dir, "record.json")
      request = base_request
      clock = RaiseAfterContentChangeClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000,
        sidecar_path: sidecar,
        prior_content: nil
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "error", parsed["status"]
      assert_equal "internal_error", parsed["error"]["code"]
      refute File.exist?(sidecar)
      assert_empty Dir.children(dir)
    end
  end

  # INV-018: post-install deadline rollback never unlinks another
  # invocation's sidecar or pre-existing evidence by path name; it only
  # rolls back the inode this invocation installed.
  def test_deadline_sidecar_rollback_preserves_other_and_prior_evidence
    Dir.mktmpdir("dan-selector-sidecar-other") do |dir|
      sidecar = File.join(dir, "record.json")
      request = base_request
      clock = ReplaceAfterInstallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000,
        sidecar_path: sidecar,
        replacement: "other invocation sidecar\n"
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "deadline_exceeded", parsed["error"]["code"]
      assert_equal "other invocation sidecar\n", File.read(sidecar)
      assert_equal ["record.json"], Dir.children(dir)
    end

    Dir.mktmpdir("dan-selector-sidecar-prior") do |dir|
      sidecar = File.join(dir, "record.json")
      File.write(sidecar, "prior evidence\n")
      request = base_request
      clock = ExpireAfterContentChangeClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000,
        sidecar_path: sidecar,
        prior_content: "prior evidence\n"
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "deadline_exceeded", parsed["error"]["code"]
      assert_equal "prior evidence\n", File.read(sidecar)
      assert_equal ["record.json"], Dir.children(dir)
    end

    Dir.mktmpdir("dan-selector-sidecar-other-prior") do |dir|
      sidecar = File.join(dir, "record.json")
      File.write(sidecar, "prior evidence\n")
      request = base_request
      clock = ReplaceAfterContentChangeClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000,
        sidecar_path: sidecar,
        prior_content: "prior evidence\n",
        replacement: "other invocation sidecar\n"
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "deadline_exceeded", parsed["error"]["code"]
      assert_equal "other invocation sidecar\n", File.read(sidecar)
      names = Dir.children(dir)
      backup_name = names.find { |name| name.start_with?(".record.json.bak.") }
      refute_nil backup_name, "replaced destination must not discard prior evidence backup"
      assert_equal "prior evidence\n", File.read(File.join(dir, backup_name))
      assert_equal ["record.json", backup_name].sort, names.sort
    end
  end

  # INV-010, INV-018: two concurrent invocations sharing the same
  # caller-provided sidecar path serialize install/rollback and leave one
  # complete record with no temp or backup files behind.
  def test_concurrent_invocations_on_shared_sidecar_path_leave_intact_evidence
    Dir.mktmpdir("dan-selector-shared-sidecar") do |dir|
      sidecar = File.join(dir, "record.json")
      results = 2.times.map do
        Thread.new { run_selector(request_bytes, sidecar: sidecar) }
      end.map(&:value)

      results.each do |(stdout, stderr, status)|
        assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
      end
      raw = File.read(sidecar)
      assert_equal 1, raw.count("\n")
      record_doc = JSON.parse(raw)
      record = Dan::Domain::Loader.record(record_doc)
      assert_equal record.digest, record_doc["digest"]
      assert_equal ["record.json"], Dir.children(dir)
    end
  end

  # INV-018: when rollback cannot restore/unlink because of an IO error,
  # the backup hardlink is preserved as the only recoverable copy of
  # prior evidence instead of being discarded.
  def test_sidecar_rollback_preserves_backup_when_restore_fails
    Dir.mktmpdir("dan-selector-sidecar-rollback-fail") do |dir|
      begin
        sidecar = File.join(dir, "record.json")
        File.write(sidecar, "prior evidence\n")
        request = base_request
        clock = LockDirectoryAfterContentChangeClock.new(
          wall_ms: request["deadline_unix_ms"] - 5_000,
          sidecar_path: sidecar,
          prior_content: "prior evidence\n",
          dir: dir
        )
        options = Dan::Adapters::TaisanSelector::Options.new(
          policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
        )
        text = Dan::Adapters::TaisanSelector.handle(
          request_bytes: request_bytes(request), options: options, clock: clock
        )
        parsed = JSON.parse(text)
        assert_equal "deadline_exceeded", parsed["error"]["code"]
        names = Dir.children(dir)
        backup_name = names.find { |name| name.start_with?(".record.json.bak.") }
        refute_nil backup_name, "rollback IO failure must preserve the backup copy"
        assert_equal "prior evidence\n", File.read(File.join(dir, backup_name))
        refute_equal "prior evidence\n", File.read(sidecar)
        assert_equal ["record.json", backup_name].sort, names.sort
      ensure
        File.chmod(0o755, dir)
      end
    end
  end

  # INV-013: when a post-install rollback fails with an IO error and there
  # was no prior evidence, the installed sidecar necessarily remains; the
  # invocation still reports the failure and documents the leftover.
  def test_sidecar_rollback_failure_without_prior_evidence_leaves_installed_sidecar
    Dir.mktmpdir("dan-selector-sidecar-rollback-leftover") do |dir|
      begin
        sidecar = File.join(dir, "record.json")
        request = base_request
        clock = LockDirectoryAfterContentChangeClock.new(
          wall_ms: request["deadline_unix_ms"] - 5_000,
          sidecar_path: sidecar,
          prior_content: nil,
          dir: dir
        )
        options = Dan::Adapters::TaisanSelector::Options.new(
          policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
        )
        text = Dan::Adapters::TaisanSelector.handle(
          request_bytes: request_bytes(request), options: options, clock: clock
        )
        parsed = JSON.parse(text)
        assert_equal "deadline_exceeded", parsed["error"]["code"]
        assert File.exist?(sidecar), "unremovable installed sidecar remains on rollback IO failure"
        assert_equal ["record.json"], Dir.children(dir)
      ensure
        File.chmod(0o755, dir)
      end
    end
  end

  # INV-004: waiting for the sidecar directory lock is bounded by the
  # invocation deadline; an expired wait returns deadline_exceeded without
  # installing the sidecar.
  def test_sidecar_lock_wait_is_bounded_by_deadline
    Dir.mktmpdir("dan-selector-sidecar-lock-wait") do |dir|
      sidecar = File.join(dir, "record.json")
      holder = File.open(dir, File::RDONLY)
      begin
        assert holder.flock(File::LOCK_EX | File::LOCK_NB)
        request = base_request
        clock = ExpireOnCallClock.new(
          wall_ms: request["deadline_unix_ms"] - 5_000, expire_on_call: 13
        )
        options = Dan::Adapters::TaisanSelector::Options.new(
          policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
        )
        text = Dan::Adapters::TaisanSelector.handle(
          request_bytes: request_bytes(request), options: options, clock: clock
        )
        parsed = JSON.parse(text)
        assert_equal "deadline_exceeded", parsed["error"]["code"]
        assert_equal 13, clock.calls, "deadline must expire while waiting for the sidecar lock"
        refute File.exist?(sidecar)
        assert_empty Dir.children(dir)
      ensure
        holder.flock(File::LOCK_UN) rescue nil
        holder.close rescue nil
      end
    end
  end

  # INV-019: the success path performs a final deadline check after the
  # sidecar install lock is released; expiry there rolls the install back
  # (restoring prior evidence or removing the installed sidecar) and
  # returns deadline_exceeded instead of success.
  def test_sidecar_final_deadline_check_after_lock_release_rolls_back
    Dir.mktmpdir("dan-selector-sidecar-final-check-prior") do |dir|
      sidecar = File.join(dir, "record.json")
      File.write(sidecar, "prior evidence\n")
      request = base_request
      clock = ExpireOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, expire_on_call: 15
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "error", parsed["status"]
      assert_equal "deadline_exceeded", parsed["error"]["code"]
      assert_equal 15, clock.calls,
                   "deadline must expire at the final post-install check"
      assert_equal "prior evidence\n", File.read(sidecar)
      assert_equal ["record.json"], Dir.children(dir)
    end

    Dir.mktmpdir("dan-selector-sidecar-final-check-empty") do |dir|
      sidecar = File.join(dir, "record.json")
      request = base_request
      clock = ExpireOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, expire_on_call: 15
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "deadline_exceeded", parsed["error"]["code"]
      assert_equal 15, clock.calls,
                   "deadline must expire at the final post-install check"
      refute File.exist?(sidecar)
      assert_empty Dir.children(dir)
    end
  end

  # INV-020: waiting for the sidecar directory lock sleeps only for the
  # remaining deadline budget, never a fixed poll interval past it.
  def test_sidecar_lock_wait_sleep_is_clamped_to_remaining_budget
    Dir.mktmpdir("dan-selector-sidecar-lock-clamp") do |dir|
      sidecar = File.join(dir, "record.json")
      holder = File.open(dir, File::RDONLY)
      selector = Dan::Adapters::TaisanSelector
      sleeps = []
      selector.define_singleton_method(:sleep) do |seconds|
        sleeps << seconds
        0
      end
      begin
        assert holder.flock(File::LOCK_EX | File::LOCK_NB)
        request = base_request
        # Calls 1-12 are the pre-sidecar deadline checks; call 13 leaves
        # 3 ms of budget and call 14 observes the exhausted budget.
        clock = SequenceClock.new(
          wall_ms: request["deadline_unix_ms"] - 5_000,
          values: [0.0] * 12 + [4.997, 5.001]
        )
        options = Dan::Adapters::TaisanSelector::Options.new(
          policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
        )
        text = selector.handle(
          request_bytes: request_bytes(request), options: options, clock: clock
        )
        parsed = JSON.parse(text)
        assert_equal "deadline_exceeded", parsed["error"]["code"]
        assert_equal 1, sleeps.length
        assert_in_delta 0.003, sleeps.first, 0.0005
        assert_operator sleeps.first, :<, selector::SIDECAR_LOCK_POLL_SECONDS
        refute File.exist?(sidecar)
        assert_empty Dir.children(dir)
      ensure
        selector.singleton_class.send(:remove_method, :sleep)
        holder.flock(File::LOCK_UN) rescue nil
        holder.close rescue nil
      end
    end
  end

  # INV-021: a non-regular, non-symlink sidecar destination fails closed
  # as internal_error before install and is left untouched.
  def test_sidecar_special_file_destination_fails_closed_without_destroying_it
    request = base_request
    clock = FixedClock.new(
      wall_ms: request["deadline_unix_ms"] - 5_000, monotonic: 0.0
    )

    Dir.mktmpdir("dan-selector-sidecar-fifo") do |dir|
      fifo = File.join(dir, "fifo.json")
      File.mkfifo(fifo)
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: fifo
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      assert_equal "internal_error", JSON.parse(text)["error"]["code"]
      assert_equal "fifo", File.lstat(fifo).ftype, "FIFO destination must be left untouched"
      assert_equal ["fifo.json"], Dir.children(dir)
    end

    Dir.mktmpdir("ds", "/tmp") do |dir|
      socket_path = File.join(dir, "socket.json")
      server = UNIXServer.new(socket_path)
      begin
        options = Dan::Adapters::TaisanSelector::Options.new(
          policy: POLICY, snapshot: SNAPSHOT, sidecar: socket_path
        )
        text = Dan::Adapters::TaisanSelector.handle(
          request_bytes: request_bytes(request), options: options, clock: clock
        )
        assert_equal "internal_error", JSON.parse(text)["error"]["code"]
        assert_equal "socket", File.lstat(socket_path).ftype,
                     "socket destination must be left untouched"
        assert_equal ["socket.json"], Dir.children(dir)
      ensure
        server.close rescue nil
      end
    end

    Dir.mktmpdir("dan-selector-sidecar-dir") do |dir|
      destination = File.join(dir, "dir.json")
      Dir.mkdir(destination)
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: destination
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      assert_equal "internal_error", JSON.parse(text)["error"]["code"]
      assert File.directory?(destination), "directory destination must be left untouched"
      assert_equal ["dir.json"], Dir.children(dir)
    end
  end

  # INV-022: a prior-evidence backup cleanup failure after install does
  # not report success; the install is rolled back and prior evidence is
  # restored.
  def test_sidecar_backup_cleanup_failure_does_not_report_success
    Dir.mktmpdir("dan-selector-sidecar-cleanup") do |dir|
      sidecar = File.join(dir, "record.json")
      File.write(sidecar, "prior evidence\n")
      request = base_request
      original_unlink = File.method(:unlink)
      File.singleton_class.send(:remove_method, :unlink)
      failures = 0
      File.define_singleton_method(:unlink) do |path|
        if path.to_s.include?(".bak.")
          failures += 1
          raise Errno::EACCES, path
        end
        original_unlink.call(path)
      end
      begin
        options = Dan::Adapters::TaisanSelector::Options.new(
          policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
        )
        text = Dan::Adapters::TaisanSelector.handle(
          request_bytes: request_bytes(request), options: options,
          clock: FixedClock.new(wall_ms: request["deadline_unix_ms"] - 5_000, monotonic: 0.0)
        )
      ensure
        File.singleton_class.send(:remove_method, :unlink)
        File.define_singleton_method(:unlink, original_unlink)
      end
      parsed = JSON.parse(text)
      assert_equal "error", parsed["status"]
      assert_equal "internal_error", parsed["error"]["code"]
      assert_equal 1, failures
      assert_equal "prior evidence\n", File.read(sidecar)
      assert_equal ["record.json"], Dir.children(dir)
    end
  end

  # INV-018, INV-020: a post-install rollback whose advisory lock is held
  # elsewhere gives up after a bounded rollback wait instead of hanging,
  # returns the failure response and preserves the prior-evidence backup.
  def test_sidecar_rollback_lock_contention_is_bounded
    Dir.mktmpdir("dan-selector-sidecar-rollback-lock") do |dir|
      sidecar = File.join(dir, "record.json")
      File.write(sidecar, "prior evidence\n")
      request = base_request
      clock = HoldLockAtFinalCheckClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000,
        expire_on_call: 15,
        dir: dir
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        text = Dan::Adapters::TaisanSelector.handle(
          request_bytes: request_bytes(request), options: options, clock: clock
        )
      ensure
        clock.release
      end
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      parsed = JSON.parse(text)
      assert_equal "deadline_exceeded", parsed["error"]["code"]
      assert_equal 15, clock.calls
      assert_operator elapsed, :<, 2.0,
                      "rollback lock wait must be bounded, not blocking"
      names = Dir.children(dir)
      backup_name = names.find { |name| name.start_with?(".record.json.bak.") }
      refute_nil backup_name, "lock contention must preserve the prior-evidence backup"
      assert_equal "prior evidence\n", File.read(File.join(dir, backup_name))
      assert_equal ["record.json", backup_name].sort, names.sort
    end
  end

  # INV-013, INV-019: an unexpected (non-IO) exception in the final
  # post-install deadline check still rolls back the installed sidecar and
  # preserves prior evidence.
  def test_sidecar_final_check_clock_failure_rolls_back_installed_sidecar
    Dir.mktmpdir("dan-selector-sidecar-final-clock-prior") do |dir|
      sidecar = File.join(dir, "record.json")
      File.write(sidecar, "prior evidence\n")
      request = base_request
      clock = RaiseOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, raise_on_call: 15
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "error", parsed["status"]
      assert_equal "internal_error", parsed["error"]["code"]
      assert_equal "prior evidence\n", File.read(sidecar)
      assert_equal ["record.json"], Dir.children(dir)
    end

    Dir.mktmpdir("dan-selector-sidecar-final-clock-empty") do |dir|
      sidecar = File.join(dir, "record.json")
      request = base_request
      clock = RaiseOnCallClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000, raise_on_call: 15
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "internal_error", parsed["error"]["code"]
      refute File.exist?(sidecar)
      assert_empty Dir.children(dir)
    end
  end

  # INV-024: non-regular policy/snapshot paths (FIFO, symlink to FIFO,
  # directory) fail closed without blocking before any deadline check,
  # while symlinks to regular files remain valid inputs.
  def test_special_file_policy_and_snapshot_inputs_fail_without_blocking
    Dir.mktmpdir("dan-selector-special-input") do |dir|
      policy_fifo = File.join(dir, "policy.fifo")
      snapshot_fifo = File.join(dir, "snapshot.fifo")
      File.mkfifo(policy_fifo)
      File.mkfifo(snapshot_fifo)
      policy_link = File.join(dir, "policy-link.fifo")
      snapshot_link = File.join(dir, "snapshot-link.fifo")
      File.symlink(policy_fifo, policy_link)
      File.symlink(snapshot_fifo, snapshot_link)

      cases = [
        [["--policy", policy_fifo, "--snapshot", SNAPSHOT], "invalid_request"],
        [["--policy", policy_link, "--snapshot", SNAPSHOT], "invalid_request"],
        [["--policy", POLICY, "--snapshot", snapshot_fifo], "source_unavailable"],
        [["--policy", POLICY, "--snapshot", snapshot_link], "source_unavailable"],
        [["--policy", POLICY, "--snapshot", dir], "source_unavailable"]
      ]
      cases.each do |argv, code|
        stdout, stderr, status = run_selector_with_timeout(
          request_bytes, argv: argv, timeout: 10
        )
        assert_wire(stdout, stderr, status, "error", code: code, request_id: "req-001")
      end

      policy_link_ok = File.join(dir, "policy-link.json")
      snapshot_link_ok = File.join(dir, "snapshot-link.json")
      File.symlink(POLICY, policy_link_ok)
      File.symlink(SNAPSHOT, snapshot_link_ok)
      stdout, stderr, status = run_selector(
        request_bytes, policy: policy_link_ok, snapshot: snapshot_link_ok
      )
      assert_wire(stdout, stderr, status, "ok", request_id: "req-001")
    end
  end

  # INV-025: a valid sidecar basename near the 255-byte NAME_MAX still
  # installs, cleans up backups and rolls back on deadline expiry because
  # sibling temp/backup names truncate the destination basename prefix.
  def test_sidecar_temp_and_backup_names_fit_near_name_max_basename
    Dir.mktmpdir("dan-selector-sidecar-name-max") do |dir|
      long_name = "a" * 250 + ".json"
      assert_equal 255, long_name.bytesize
      sidecar = File.join(dir, long_name)
      File.write(sidecar, "prior evidence\n")
      request = base_request
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options,
        clock: FixedClock.new(wall_ms: request["deadline_unix_ms"] - 5_000, monotonic: 0.0)
      )
      parsed = JSON.parse(text)
      assert_equal "ok", parsed["status"]
      assert_equal [long_name], Dir.children(dir)
      record_doc = JSON.parse(File.read(sidecar))
      assert_equal "dan.selection-record/v1", record_doc["schema"]
    end

    Dir.mktmpdir("dan-selector-sidecar-name-max-rollback") do |dir|
      long_name = "b" * 250 + ".json"
      sidecar = File.join(dir, long_name)
      File.write(sidecar, "prior evidence\n")
      request = base_request
      clock = ExpireAfterContentChangeClock.new(
        wall_ms: request["deadline_unix_ms"] - 5_000,
        sidecar_path: sidecar,
        prior_content: "prior evidence\n"
      )
      options = Dan::Adapters::TaisanSelector::Options.new(
        policy: POLICY, snapshot: SNAPSHOT, sidecar: sidecar
      )
      text = Dan::Adapters::TaisanSelector.handle(
        request_bytes: request_bytes(request), options: options, clock: clock
      )
      parsed = JSON.parse(text)
      assert_equal "deadline_exceeded", parsed["error"]["code"]
      assert_equal "prior evidence\n", File.read(sidecar)
      assert_equal [long_name], Dir.children(dir)
    end
  end

  def oversize_inputs(dir)
    issues = (1..18).map do |index|
      issue_id = "I_oversize_" + index.to_s
      title = "Oversize candidate " + index.to_s
      body = "body"
      {
        "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
        "issue" => issue_id,
        "display_number" => index,
        "revision" => "rev-" + index.to_s,
        "content_digest" => Dan::Taisan::Wire.issue_content_digest(title, body),
        "title" => title, "body" => body, "labels" => [], "milestone" => nil,
        "state" => "open", "state_reason" => nil,
        "created_at" => "2026-12-01T00:00:00Z",
        "updated_at" => "2026-12-01T00:00:00Z",
        "in_flight" => []
      }
    end
    snapshot = fixture(SNAPSHOT)
    snapshot["issues"] = issues
    snapshot_path = write_json(dir, "oversize-snapshot.json", snapshot)
    constraints = (1..60).map do |index|
      prefix = "constraint-"
      suffix = "-" + index.to_s
      prefix + ("x" * (4_096 - prefix.bytesize - suffix.bytesize)) + suffix
    end
    request = base_request(
      "excluded_sources" => [],
      "max_candidates" => 32,
      "task_constraints" => constraints
    )
    [snapshot_path, request]
  end

  class RaiseOnCallClock
    attr_reader :calls

    def initialize(wall_ms:, raise_on_call:)
      @wall_ms = wall_ms
      @raise_on_call = raise_on_call
      @calls = 0
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      @calls += 1
      raise "injected clock failure" if @calls >= @raise_on_call

      0.0
    end
  end

  class HoldLockAtFinalCheckClock
    attr_reader :calls

    def initialize(wall_ms:, expire_on_call:, dir:)
      @wall_ms = wall_ms
      @expire_on_call = expire_on_call
      @dir = dir
      @calls = 0
      @holder = nil
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      @calls += 1
      return 0.0 if @calls < @expire_on_call

      if @holder.nil?
        @holder = File.open(@dir, File::RDONLY)
        @holder.flock(File::LOCK_EX | File::LOCK_NB)
      end
      10.0
    end

    def release
      return if @holder.nil?

      begin
        @holder.flock(File::LOCK_UN)
      rescue IOError, SystemCallError
        nil
      end
      begin
        @holder.close unless @holder.closed?
      rescue IOError, SystemCallError
        nil
      end
    end
  end

  class SequenceClock
    attr_reader :calls

    def initialize(wall_ms:, values:)
      @wall_ms = wall_ms
      @values = values
      @calls = 0
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      value = @values[@calls] || @values.last
      @calls += 1
      value
    end
  end

  class FixedClock
    def initialize(wall_ms:, monotonic:)
      @wall_ms = wall_ms
      @monotonic = monotonic
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      @monotonic
    end
  end

  class SidecarAwareClock
    def initialize(wall_ms:, sidecar_path:, before_expiry:, after_expiry:)
      @wall_ms = wall_ms
      @sidecar_path = sidecar_path
      @before_expiry = before_expiry
      @after_expiry = after_expiry
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      File.exist?(@sidecar_path) ? @after_expiry : @before_expiry
    end
  end

  class ByteInput
    def initialize(bytes)
      @bytes = bytes.b
    end

    def binmode
      self
    end

    def read(_limit = nil)
      data = @bytes
      @bytes = "".b
      data
    end
  end

  class FailingStdout
    attr_reader :written

    def initialize(failure)
      @failure = failure
      @written = +""
    end

    def write(data)
      raise IOError, "broken pipe" if @failure == :write

      @written << data
      data.bytesize
    end

    def flush
      raise IOError, "broken pipe" if @failure == :flush

      self
    end
  end

  class AdvanceOnReadClock
    def initialize(wall_ms, step_ms)
      @wall_ms = wall_ms
      @step_ms = step_ms
      @monotonic_ms = 0
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      @monotonic_ms += @step_ms
      @monotonic_ms / 1000.0
    end
  end

  class ExpireOnCallClock
    attr_reader :calls

    def initialize(wall_ms:, expire_on_call:)
      @wall_ms = wall_ms
      @expire_on_call = expire_on_call
      @calls = 0
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      @calls += 1
      @calls >= @expire_on_call ? 10.0 : 0.0
    end
  end

  class ReplaceAfterInstallClock
    def initialize(wall_ms:, sidecar_path:, replacement:)
      @wall_ms = wall_ms
      @sidecar_path = sidecar_path
      @replacement = replacement
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      return 0.0 unless File.exist?(@sidecar_path)

      replacement = @sidecar_path + ".other"
      File.write(replacement, @replacement)
      File.rename(replacement, @sidecar_path)
      10.0
    end
  end

  class ExpireAfterContentChangeClock
    def initialize(wall_ms:, sidecar_path:, prior_content:)
      @wall_ms = wall_ms
      @sidecar_path = sidecar_path
      @prior_content = prior_content
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      return 0.0 unless File.exist?(@sidecar_path)
      return 0.0 if File.read(@sidecar_path) == @prior_content

      10.0
    end
  end

  class ReplaceAfterContentChangeClock
    def initialize(wall_ms:, sidecar_path:, prior_content:, replacement:)
      @wall_ms = wall_ms
      @sidecar_path = sidecar_path
      @prior_content = prior_content
      @replacement = replacement
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      return 0.0 unless File.exist?(@sidecar_path)
      return 0.0 if !@prior_content.nil? && File.read(@sidecar_path) == @prior_content

      replacement = @sidecar_path + ".other"
      File.write(replacement, @replacement)
      File.rename(replacement, @sidecar_path)
      10.0
    end
  end

  class LockDirectoryAfterContentChangeClock
    def initialize(wall_ms:, sidecar_path:, prior_content:, dir:)
      @wall_ms = wall_ms
      @sidecar_path = sidecar_path
      @prior_content = prior_content
      @dir = dir
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      return 0.0 unless File.exist?(@sidecar_path)
      return 0.0 if File.read(@sidecar_path) == @prior_content

      File.chmod(0o555, @dir)
      10.0
    end
  end

  class RaiseAfterContentChangeClock
    def initialize(wall_ms:, sidecar_path:, prior_content:)
      @wall_ms = wall_ms
      @sidecar_path = sidecar_path
      @prior_content = prior_content
    end

    def wall_ms
      @wall_ms
    end

    def monotonic
      return 0.0 unless File.exist?(@sidecar_path)
      return 0.0 if !@prior_content.nil? && File.read(@sidecar_path) == @prior_content

      raise "injected clock failure"
    end
  end
end
