# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"
require "digest"

TEST_DIR = File.dirname(File.realpath(__FILE__))
ROOT = File.expand_path("..", TEST_DIR)
require File.join(ROOT, "experiments/github-api/native_dependency_smoke_support")

# Shadow review verdicts on PR #65 (issue #62 live GitHub native dependency
# verification): contract/document consistency, reproducible request evidence,
# exit-code contract, mixed nil/String edge signature ordering, request path
# sanitization and repository argument validation. This regular test file is
# discovered by Rake/CI and covered by the source provenance manifest alongside
# its experiments/github-api helper and smoke script.
class TestNativeDependencySmoke < Minitest::Test
  SCRIPT = File.join(ROOT, "experiments/github-api/native_dependency_smoke.rb")
  OBSERVATION_DOC = File.join(ROOT, "docs/github-observation-v1.md")
  RESULT_DOC = File.join(ROOT, "docs/results/2026-12-28-native-dependency-live-verification.md")

  class FakeTransport
    attr_reader :calls

    def initialize
      @calls = []
    end

    def get(url:, headers:)
      @calls << [:get, url, headers]
      :get_response
    end

    def post_json(url:, headers:, body:)
      @calls << [:post, url, headers, body]
      :post_response
    end
  end

  # FIND-001 / INV-001: compare whitespace-normalized contract text so harmless
  # re-wrapping does not break or mask the section-boundary invariant.
  def test_observation_contract_limitations_section_excludes_verified_scratch_results
    doc = File.read(OBSERVATION_DOC)
    section = doc[/^Unsupported \/ not observed live in the authorized scope:\n(.*?)(?=\n## )/m, 1]
    refute_nil section, "limitation section must exist"
    normalized_section = section.gsub(/\s+/, " ")
    normalized_doc = doc.gsub(/\s+/, " ")
    refute_match(
      /`blocked_by`\/`blocking` item array was (?:observed|verified) live on 2026-12-28/,
      normalized_section,
      "scratch-repository live verification must not be listed under the authorized-scope limitations"
    )
    assert_includes normalized_section, "Native dependency list pagination above one item"
    assert_includes normalized_doc, "Live verification outside the original authorized scope"
  end

  # FIND-002 / INV-002: verify the documented CLI fixtures parse to the
  # expected configuration/repo-map instead of asserting prose line wrapping.
  def test_result_doc_documents_cli_fixtures_and_script_records_requests
    doc = File.read(RESULT_DOC)
    config_text = doc[/`\/tmp\/issue62-config\.json`[^\n]*\n\s*```json\n(.*?)\n```/m, 1]
    repo_map_text = doc[/`\/tmp\/issue62-repo-map\.json`[^\n]*\n\s*```json\n(.*?)\n```/m, 1]
    refute_nil config_text, "documented CLI config JSON block must exist"
    refute_nil repo_map_text, "documented CLI repo-map JSON block must exist"

    config = JSON.parse(config_text)
    assert_equal "dan.config/v1", config["schema"]
    policy = config["repository_policy"]
    assert_equal true, policy.dig("readiness", "allow_empty")
    assert_equal ["completed"], policy.dig("dependencies", "completed_state_reasons")
    assert_equal ["github_native", "markdown_section"],
                 policy.dig("dependencies", "strategies").map { |s| s["type"] }
    assert_equal ["open"], policy.dig("availability", "selectable_states")

    repo_map = JSON.parse(repo_map_text)
    assert_equal(
      {"host" => "github.com", "repository" => "R_kgDOWk2BsA"},
      repo_map["ttbc-dev/dan-native-dep-verify-62"]
    )
    normalized_doc = doc.gsub(/\s+/, " ")
    assert_includes normalized_doc, "rerun against the archived scratch repositories"
    assert_includes normalized_doc, "original 2026-12-28 verification run"
  end

  # FIND-016 / INV-002: the run summary builder must expose the recorded
  # transport request counts under "requests" for both ok and failed runs.
  def test_run_record_exposes_recording_transport_requests
    inner = FakeTransport.new
    transport = NativeDependencySmoke::RecordingTransport.new(inner)
    transport.get(url: "https://api.github.com/repos/acme/widgets/issues/1", headers: {})
    transport.get(url: "https://api.github.com/repos/acme/widgets/issues/2", headers: {})
    record = NativeDependencySmoke.run_record(
      status: "ok", transport: transport, fields: {"observed_at" => "t", "selection" => nil}
    )
    assert_equal "ok", record["status"]
    assert_equal "t", record["observed_at"]
    assert_equal(
      {"total" => 2, "by_target" => {"acme/widgets" => 2}},
      record["requests"]
    )
  end

  # FIND-003 / INV-003
  def test_selection_failure_exit_status_contract
    expected_incomplete = {"failure" => {"reason_code" => "incomplete_observation"}}
    refute NativeDependencySmoke.unexpected_selection_failure?(
      "both_absent_unknown", expected_incomplete
    )
    assert NativeDependencySmoke.unexpected_selection_failure?(
      "both_absent_unknown", {"failure" => nil}
    )
    assert NativeDependencySmoke.unexpected_selection_failure?(
      "both_absent_unknown", {"failure" => {"reason_code" => "invalid_config"}}
    )
    assert NativeDependencySmoke.unexpected_selection_failure?("native_only", expected_incomplete)
    refute NativeDependencySmoke.unexpected_selection_failure?("native_only", {"failure" => nil})
    refute NativeDependencySmoke.unexpected_selection_failure?(
      "both_absent_unknown", {"failure" => {"reason_code" => :incomplete_observation}}
    )
  end

  def test_script_wires_recording_transport_requests_and_exit_status
    code = File.readlines(SCRIPT).reject { |line| line.lstrip.start_with?("#") }.join
    assert_match(/RecordingTransport\.new\(Dan::Adapters::GitHub::Http\.new\)/, code)
    assert_match(/NativeDependencySmoke\.run_record\(/, code)
    assert_match(/NativeDependencySmoke\.failure_summary\(/, code)
    assert_match(/all_ok = false if NativeDependencySmoke\.unexpected_selection_failure\?\(/, code)
    assert_match(/exit\(all_ok \? 0 : 1\)/, code)
  end

  def test_snapshot_fail_closed_gate_is_folded_into_exit_status
    assert NativeDependencySmoke.snapshot_ok?(schema_valid: true, token_leaked: false)
    refute NativeDependencySmoke.snapshot_ok?(schema_valid: false, token_leaked: false)
    refute NativeDependencySmoke.snapshot_ok?(schema_valid: true, token_leaked: true)
    refute NativeDependencySmoke.snapshot_ok?(schema_valid: false, token_leaked: true)
    code = File.readlines(SCRIPT).reject { |line| line.lstrip.start_with?("#") }.join
    assert_match(
      /all_ok = false unless NativeDependencySmoke\.snapshot_ok\?\(/,
      code
    )
  end

  def test_failure_summary_redacts_token_and_reports_leak_flag
    token = "ghp_secret_marker_456"
    summary = NativeDependencySmoke.failure_summary(
      failure_code: "source_unavailable",
      detail: "transport failed with Bearer #{token} and #{token}",
      token: token,
      requests: {"total" => 2, "by_target" => {"acme/widgets" => 2}}
    )
    assert_equal "failed", summary["status"]
    assert_equal "source_unavailable", summary["failure_code"]
    assert summary["token_leaked"]
    refute_includes summary["detail"], token
    assert_includes summary["detail"], "[REDACTED]"
    assert_equal 2, summary.dig("requests", "total")

    clean = NativeDependencySmoke.failure_summary(
      failure_code: "source_unavailable", detail: "not found", token: token,
      requests: {"total" => 0, "by_target" => {}}
    )
    refute clean["token_leaked"]
    assert_equal "not found", clean["detail"]
  end

  def test_consistency_result_is_folded_into_exit_status
    good = {
      "resolved_edges_equal_ignoring_origin" => true,
      "all_edges_equal_ignoring_origin" => true
    }
    assert NativeDependencySmoke.consistency_ok?(good)
    # all-edges disagreement alone is diagnostic, see the documented fixture
    # test below; resolved-edge disagreement must fail the run.
    assert NativeDependencySmoke.consistency_ok?(
      good.merge("all_edges_equal_ignoring_origin" => false)
    )
    refute NativeDependencySmoke.consistency_ok?(
      {"resolved_edges_equal_ignoring_origin" => false}
    )
    refute NativeDependencySmoke.consistency_ok?(
      {"resolved_edges_equal_ignoring_origin" => false,
       "all_edges_equal_ignoring_origin" => false}
    )
    assert NativeDependencySmoke.consistency_ok?({})
    code = File.readlines(SCRIPT).reject { |line| line.lstrip.start_with?("#") }.join
    assert_match(
      /all_ok = false unless NativeDependencySmoke\.consistency_ok\?\(consistency\)/,
      code
    )
  end

  def test_consistency_gating_matches_documented_out_of_scope_fixture
    # Documented scratch fixture: #2 -> #1 resolved in both strategies, while
    # native-only also observes #3 -> external unresolved out-of-scope edge
    # and markdown absent: empty emits no edge for #3.
    native_edges = [
      {"origin" => "github_native", "source_issue" => "I2",
       "target_issue" => "I1", "target_ref" => nil},
      {"origin" => "github_native", "source_issue" => "I3",
       "target_issue" => nil,
       "target_ref" => "ttbc-dev/dan-native-dep-verify-62-external#1"}
    ]
    markdown_edges = [
      {"origin" => "markdown_section:Dependencies", "source_issue" => "I2",
       "target_issue" => "I1", "target_ref" => nil}
    ]
    native_resolved = native_edges.reject { |edge| edge["target_issue"].nil? }
    markdown_resolved = markdown_edges.reject { |edge| edge["target_issue"].nil? }
    consistency = {
      "resolved_edges_equal_ignoring_origin" =>
        NativeDependencySmoke.signatures_equal?(
          native_resolved, markdown_resolved, include_origin: false
        ),
      "all_edges_equal_ignoring_origin" =>
        NativeDependencySmoke.signatures_equal?(
          native_edges, markdown_edges, include_origin: false
        )
    }
    assert_equal true, consistency["resolved_edges_equal_ignoring_origin"]
    assert_equal false, consistency["all_edges_equal_ignoring_origin"]
    assert NativeDependencySmoke.consistency_ok?(consistency)

    mismatched = consistency.merge("resolved_edges_equal_ignoring_origin" => false)
    refute NativeDependencySmoke.consistency_ok?(mismatched)
  end

  # FIND-004 / INV-004
  def test_consistency_comparison_orders_mixed_nil_and_string_targets
    native_edges = [
      {"origin" => "github_native", "source_issue" => "I_source",
       "target_issue" => "I_resolved", "target_ref" => nil},
      {"origin" => "github_native", "source_issue" => "I_source",
       "target_issue" => nil, "target_ref" => "other/repo#1"}
    ]
    markdown_edges = [
      {"origin" => "markdown_section:Dependencies", "source_issue" => "I_source",
       "target_issue" => nil, "target_ref" => "other/repo#1"},
      {"origin" => "markdown_section:Dependencies", "source_issue" => "I_source",
       "target_issue" => "I_resolved", "target_ref" => nil}
    ]
    signatures = native_edges.map do |edge|
      NativeDependencySmoke.edge_signature(edge, include_origin: false)
    end
    assert_equal 2, NativeDependencySmoke.sorted_signatures(signatures).length
    assert NativeDependencySmoke.signatures_equal?(native_edges, markdown_edges, include_origin: false)
    refute NativeDependencySmoke.signatures_equal?(native_edges, markdown_edges, include_origin: true)
  end

  # FIND-002 / INV-005
  def test_recording_transport_summary_is_sanitized
    inner = FakeTransport.new
    transport = NativeDependencySmoke::RecordingTransport.new(inner)
    transport.get(
      url: "https://api.github.com/repos/acme/widgets/issues/1?per_page=1&token=secret-marker",
      headers: {"Authorization" => "Bearer secret-marker"}
    )
    transport.get(
      url: "https://secret-marker@api.github.com/repos/acme/widgets/issues/2",
      headers: {"Authorization" => "Bearer secret-marker"}
    )
    transport.post_json(
      url: "https://api.github.com/graphql",
      headers: {"Authorization" => "Bearer secret-marker"},
      body: "{\"query\":\"secret-marker body\"}"
    )
    transport.get(
      url: "https://api.github.com/repos/ttbc-dev/dan-native-dep-verify-62-external/issues/1",
      headers: {}
    )
    transport.get(url: "https://api.github.com", headers: {})

    assert_equal(
      "/",
      NativeDependencySmoke.sanitize_request_path(
        "https://api.github.com?next=/repos/acme/widgets&token=secret-marker"
      )
    )
    assert_equal(
      "/",
      NativeDependencySmoke.sanitize_request_path(
        "https://api.github.com#fragment/repos/acme/widgets?token=secret-marker"
      )
    )
    assert_equal(
      "/repos/acme/widgets/issues/1",
      NativeDependencySmoke.sanitize_request_path(
        "https://api.github.com/repos/acme/widgets/issues/1?token=secret-marker"
      )
    )

    assert_equal(
      [
        "/repos/acme/widgets/issues/1",
        "/repos/acme/widgets/issues/2",
        "/graphql",
        "/repos/ttbc-dev/dan-native-dep-verify-62-external/issues/1",
        "/"
      ],
      transport.paths
    )
    joined_paths = transport.paths.join("\n")
    refute_includes joined_paths, "?"
    refute_includes joined_paths, "token"
    refute_includes joined_paths, "secret-marker"

    summary = transport.summary
    assert_equal 5, summary["total"]
    assert_equal(
      {
        "(other)" => 1,
        "acme/widgets" => 2,
        "graphql" => 1,
        "ttbc-dev/dan-native-dep-verify-62-external" => 1
      },
      summary["by_target"]
    )
    encoded = JSON.generate(summary)
    refute_includes encoded, "secret-marker"
    refute_includes encoded, "Authorization"
    refute_includes encoded, "query"
    refute_includes encoded, "per_page"
    assert_equal 5, inner.calls.length
  end

  def test_regression_suite_is_discoverable_by_rake_and_provenance_paths_cover_it
    test_file = File.join(TEST_DIR, "test_native_dependency_smoke.rb")
    assert File.file?(test_file) && !File.symlink?(test_file), "regular test file required for provenance"
    script = File.join(ROOT, "experiments/native-artifacts/source_provenance.sh")
    out, err, status = Open3.capture3(
      "bash", "-c", '. "$1"; source_manifest_paths "$2"', "_", script, ROOT
    )
    assert status.success?, "source_manifest_paths failed: #{err}"
    paths = out.lines.map(&:strip)
    assert_includes paths, "test/test_native_dependency_smoke.rb"
    assert_includes paths, "experiments/github-api/native_dependency_smoke_support.rb"
    assert_includes paths, "experiments/github-api/native_dependency_smoke.rb"
  end

  def test_observation_contract_scopes_mutations_to_original_probes_and_scratch_setup
    normalized = File.read(OBSERVATION_DOC).gsub(/\s+/, " ")
    assert_includes normalized, "original 2026-12-21 authorized-scope verification was a GET"
    assert_includes normalized, "dedicated private scratch repositories outside the authorized scope"
    assert_includes normalized, "Dan's own API calls remained read-only"
  end

  def test_release_pin_records_issue_62_not_run_items_and_current_native_pin_hash
    pin = JSON.parse(File.read(File.join(ROOT, "docs/pins/release-v0.1.0.json")))
    items = pin.fetch("not_run").map { |entry| entry.fetch("item") }
    assert items.any? { |item| item.include?("closed issue with unknown/null closure reason") && item.include?("#62") }
    assert items.any? { |item| item.include?("Native dependency list pagination above one item") }
    assert items.any? { |item| item.include?("multi-repository authorized scope") }
    assert items.any? { |item| item.include?("secondary native read") }
    pin["not_run"].each do |entry|
      assert_equal "NOT RUN", entry.fetch("result")
      refute_empty entry.fetch("reason").strip
    end
    native_pin = File.join(ROOT, "docs/pins/native-artifacts.json")
    assert_equal Digest::SHA256.file(native_pin).hexdigest,
                 pin.dig("native_artifacts", "pin_sha256")
  end

  def test_repository_validation_rejects_dot_segments_with_usage_exit
    ["../repo", "owner/..", "./repo", "owner/.", "#{'a' * 101}/#{'b' * 100}"].each do |invalid|
      _out, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, invalid)
      assert_equal 64, status.exitstatus, "#{invalid}: #{err}"
      assert_includes err, "usage: native_dependency_smoke.rb"
    end
  end
end
