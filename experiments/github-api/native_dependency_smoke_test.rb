# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"

EXPERIMENT_DIR = File.dirname(File.realpath(__FILE__))
require File.join(EXPERIMENT_DIR, "native_dependency_smoke_support")

# Shadow review verdicts on PR #65 (issue #62 live GitHub native dependency
# verification): contract/document consistency, reproducible request evidence,
# exit-code contract, mixed nil/String edge signature ordering, request path
# sanitization and repository argument validation. The implementation lives
# under experiments/github-api (outside the pinned native-artifact source
# manifest); test/test_native_dependency_smoke.rb is a symlink so Rake/CI's
# test/test_*.rb glob discovers it while find -type f skips the symlink and
# preserves the frozen source manifest.
class TestNativeDependencySmoke < Minitest::Test
  ROOT = File.expand_path("../..", EXPERIMENT_DIR)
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

  # FIND-001 / INV-001
  def test_observation_contract_limitations_section_excludes_verified_scratch_results
    doc = File.read(OBSERVATION_DOC)
    section = doc[/^Unsupported \/ not observed live in the authorized scope:\n(.*?)(?=\n## )/m, 1]
    refute_nil section, "limitation section must exist"
    refute_match(
      /`blocked_by`\/`blocking` item array was (?:observed|verified) live on\n\s+2026-12-28/,
      section,
      "scratch-repository live verification must not be listed under the authorized-scope limitations"
    )
    assert_match(/Native dependency list pagination above one item/, section)
    assert_match(/Live verification outside the original authorized scope/, doc)
  end

  # FIND-002 / INV-002
  def test_result_doc_documents_cli_fixtures_and_script_records_requests
    script = File.read(SCRIPT)
    assert_includes script, "require_relative \"native_dependency_smoke_support\""
    assert_includes script, "NativeDependencySmoke::RecordingTransport.new(Dan::Adapters::GitHub::Http.new)"
    assert_includes script, "\"requests\" => transport.summary"

    doc = File.read(RESULT_DOC)
    assert_includes doc, "/tmp/issue62-config.json"
    assert_includes doc, "\"schema\": \"dan.config/v1\""
    assert_includes doc, "\"allow_empty\": true"
    assert_includes doc, "\"completed_state_reasons\": [\"completed\"]"
    assert_includes doc, "/tmp/issue62-repo-map.json"
    assert_includes doc, "\"repository\": \"R_kgDOWk2BsA\""
    assert_includes doc, "`requests` summary"
    assert_includes doc, "rerun against the archived scratch repositories"
    assert_includes doc, "original 2026-12-28 verification run"
  end

  # FIND-003 / INV-003
  def test_selection_failure_exit_status_contract
    expected_incomplete = {"failure" => {"reason_code" => "incomplete_observation"}}
    refute NativeDependencySmoke.unexpected_selection_failure?(
      "both_absent_unknown", expected_incomplete
    )
    assert NativeDependencySmoke.unexpected_selection_failure?("native_only", expected_incomplete)
    assert NativeDependencySmoke.unexpected_selection_failure?(
      "both_absent_unknown", {"failure" => {"reason_code" => "invalid_config"}}
    )
    refute NativeDependencySmoke.unexpected_selection_failure?("native_only", {"failure" => nil})

    script = File.read(SCRIPT)
    assert_includes script, "1 = an observation or\n# unexpected selection failed"
    assert_includes script, "all_ok = false if NativeDependencySmoke.unexpected_selection_failure?"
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

  def test_regression_suite_is_discoverable_by_rake_and_preserves_source_manifest
    link = File.join(ROOT, "test/test_native_dependency_smoke.rb")
    assert File.symlink?(link), "test glob must discover the experiment regression test"
    assert_equal File.realpath(__FILE__), File.realpath(link)
  end

  def test_repository_validation_rejects_dot_segments_with_usage_exit
    ["../repo", "owner/..", "./repo", "owner/.", "#{'a' * 101}/#{'b' * 100}"].each do |invalid|
      _out, err, status = Open3.capture3(RbConfig.ruby, SCRIPT, invalid)
      assert_equal 64, status.exitstatus, "#{invalid}: #{err}"
      assert_includes err, "usage: native_dependency_smoke.rb"
    end
  end
end
