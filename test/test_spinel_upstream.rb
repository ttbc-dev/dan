# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "yaml"
require "time"
require "tmpdir"
require "fileutils"
require "open3"
require "digest"

class TestSpinelUpstream < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  WORKFLOW_PATH = File.join(ROOT, ".github/workflows/spinel-upstream.yml")
  DOC_PATH = File.join(ROOT, "docs/upstream-compatibility.md")
  UPSTREAM_DIR = File.join(ROOT, "experiments/spinel-upstream")

  def setup
    $LOAD_PATH.unshift(UPSTREAM_DIR) unless $LOAD_PATH.include?(UPSTREAM_DIR)
    require "resolve"
    require "ledger"
    require "classify"
    require "sanitize"
    require "summarize"
  end

  def workflow
    @workflow ||= YAML.load_file(WORKFLOW_PATH)
  end

  def triggers
    workflow[true] || workflow["on"]
  end

  def toolchain
    @toolchain ||= JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
  end

  class FakeApi
    def initialize(map)
      @map = map
    end

    def get(path)
      @map.fetch(path)
    end
  end

  def fake_api
    master_sha = "a" * 40
    master_tree = "b" * 40
    stable_sha = "c" * 40
    stable_tree = "d" * 40
    dan_sha = "e" * 40
    dan_tree = "f" * 40
    FakeApi.new(
      "repos/matz/spinel/commits/master" => {
        "sha" => master_sha,
        "commit" => { "tree" => { "sha" => master_tree }, "committer" => { "date" => "2026-12-30T00:00:00Z" } }
      },
      "repos/matz/spinel/releases?per_page=50" => [
        { "draft" => false, "prerelease" => true, "tag_name" => "2027.01.01-pre" },
        { "draft" => true, "prerelease" => false, "tag_name" => "draft-tag" },
        { "draft" => false, "prerelease" => false, "tag_name" => "2026.12.22.1",
          "published_at" => "2026-12-23T00:51:52Z", "html_url" => "https://example.invalid/release" }
      ],
      "repos/matz/spinel/commits/2026.12.22.1" => {
        "sha" => stable_sha,
        "commit" => { "tree" => { "sha" => stable_tree } }
      },
      "repos/matz/spinel/commits/2026.11.29" => {
        "sha" => "1" * 40,
        "commit" => { "tree" => { "sha" => "2" * 40 } }
      },
      "repos/ttbc-dev/dan/commits/main" => {
        "sha" => dan_sha,
        "commit" => { "tree" => { "sha" => dan_tree } }
      },
      "repos/ttbc-dev/dan/releases?per_page=50" => [
        { "draft" => false, "prerelease" => true, "tag_name" => "v0.1.1-rc1" },
        { "draft" => false, "prerelease" => false, "tag_name" => "v0.1.0",
          "published_at" => "2026-12-29T19:10:10Z", "html_url" => "https://example.invalid/dan" }
      ],
      "repos/ttbc-dev/dan/commits/v0.1.0" => {
        "sha" => "3" * 40,
        "commit" => { "tree" => { "sha" => "4" * 40 } }
      }
    )
  end

  def resolution_for(track: "master", api: fake_api)
    DanSpinelUpstream.resolve(
      track: track, event: "schedule", upstream_ref: "", dan_ref: "main",
      api: api, toolchain: toolchain, now: Time.iso8601("2026-12-30T00:00:00Z")
    )
  end

  def build_tuple(resolution, platform: "linux-x86_64", deps: { "prism" => { "version" => "1.9.0", "tree" => "abc" } })
    DanSpinelUpstream::Tuple.build(
      resolution: resolution,
      platform: platform,
      deps: { "dependencies" => deps },
      runner: {
        "runner_label" => "ubuntu-24.04", "system" => "Linux", "machine" => "x86_64",
        "c_compiler" => "gcc 13.3.0", "ruby_version" => "ruby 4.0.10"
      },
      toolchain: toolchain,
      tooling: {
        "commit" => "5" * 40, "tree_sha" => "6" * 40,
        "workflow_sha256" => "7" * 40, "harness_sha256" => "8" * 40
      }
    )
  end

  def evidence_entry(tuple, status:, finished_at:, verification_state: "verified", failure_class: nil)
    {
      "schema" => DanSpinelUpstream::EVIDENCE_SCHEMA,
      "status" => status,
      "verification_state" => verification_state,
      "failure_class" => failure_class,
      "failed_phase" => failure_class ? "native_run" : nil,
      "tuple_key" => DanSpinelUpstream::Tuple.key(tuple),
      "tuple" => tuple,
      "track" => tuple["track"],
      "platform" => tuple["platform"],
      "finished_at" => finished_at,
      "spinel" => { "commit" => tuple.dig("spinel_source", "commit"), "ref_name" => tuple.dig("spinel_source", "release_tag") || "master", "tree_sha" => tuple.dig("spinel_source", "tree_sha") },
      "dan" => { "commit" => tuple.dig("dan_source", "commit"), "tree_sha" => tuple.dig("dan_source", "tree_sha") },
      "run_id" => "run-1",
      "artifact_name" => "artifact-1"
    }
  end

  def test_workflow_schedule_manual_read_only_standard_runners_and_pinned_actions
    trig = triggers
    assert_equal 2, trig.fetch("schedule").size
    assert_equal ["17 4 * * *", "43 5 * * 1"], trig.fetch("schedule").map { |entry| entry.fetch("cron") }.sort
    dispatch = trig.fetch("workflow_dispatch").fetch("inputs")
    %w[track upstream_ref dan_ref force confirm_pinned_baseline].each { |name| assert dispatch.key?(name), name }
    refute trig.key?("pull_request")
    refute trig.key?("push")

    assert_equal({ "contents" => "read", "actions" => "read" }, workflow.fetch("permissions"))
    text = File.read(WORKFLOW_PATH)
    refute_match(/secrets\./, text)
    refute_match(/permissions:\s*\n\s*contents:\s*write/, text)
    assert_includes workflow.fetch("concurrency").fetch("group"), "spinel-upstream-"
    assert_equal false, workflow.fetch("concurrency").fetch("cancel-in-progress")

    jobs = workflow.fetch("jobs")
    %w[discover native cruby-legs mcp taisan compare report pinned-baseline].each do |job|
      assert jobs.key?(job), "missing job #{job}"
      assert_operator jobs.fetch(job).fetch("timeout-minutes").to_i, :>, 0, "#{job} timeout"
    end
    assert_equal "ubuntu-24.04", jobs.dig("discover", "runs-on")
    native_matrix = jobs.dig("native", "strategy", "matrix", "include")
    assert_equal %w[linux-x86_64 macos-arm64], native_matrix.map { |entry| entry["target"] }.sort
    assert_equal({ "linux-x86_64" => ["ubuntu-24.04", "Linux", "x86_64"], "macos-arm64" => ["macos-15", "Darwin", "arm64"] },
                 native_matrix.to_h { |entry| [entry["target"], [entry["os"], entry["system"], entry["machine"]]] })

    uses = text.scan(/^\s*-?\s*uses:\s*(\S+)/).flatten
    refute_empty uses
    uses.each do |action|
      assert_match(/@[0-9a-f]{40}\z/, action, "action must be SHA pinned: #{action}")
    end
    actions = uses.map { |action| action.split("@").first }.uniq.sort
    assert_equal %w[actions/checkout actions/download-artifact actions/upload-artifact ruby/setup-ruby], actions
    assert_operator text.scan(/retention-days:\s*30/).size, :>=, 8
    assert_includes text, "--experimental-compiler"
    assert_includes text, "--offline"
    assert_includes text, "latest-release"
    assert_includes text, "confirm_pinned_baseline"
    assert_includes jobs.fetch("report").fetch("needs"), "pinned-baseline"
    lane_runs = jobs.fetch("native").fetch("steps").filter_map { |st| st["run"] }.join("\n") +
                jobs.fetch("cruby-legs").fetch("steps").filter_map { |st| st["run"] }.join("\n")
    refute_match(/--leg-dir\s+"\$\{RUNNER_TEMP\}/, lane_runs)
    refute_match(/--workdir\s+"\$\{RUNNER_TEMP\}/, lane_runs)
    refute_match(/--outdir\s+"\$\{RUNNER_TEMP\}/, lane_runs)
    refute_match(/\} > compare\.log/, text)
    assert_includes text, "compare-evidence/compare.log"
    assert_includes text, "sanitize.rb"
    jobs.each do |name, job|
      next unless %w[discover native cruby-legs mcp taisan compare report pinned-baseline].include?(name)
      steps = job.fetch("steps", []).map { |st| st["run"].to_s }.join("\n")
      assert_includes steps, "uname -s", "#{name} must verify actual runner OS"
      assert_includes steps, "uname -m", "#{name} must verify actual runner architecture"
    end
    assert_equal 90, jobs.dig("native", "timeout-minutes")
    assert_equal 90, jobs.dig("pinned-baseline", "timeout-minutes")
  end

  def test_resolve_master_stable_explicit_and_failure_modes
    master = resolution_for(track: "master")
    assert_equal "master", master.dig("spinel", "kind")
    assert_equal "a" * 40, master.dig("spinel", "commit")
    assert_equal "b" * 40, master.dig("spinel", "tree_sha")
    assert_equal "e" * 40, master.dig("dan", "commit")
    matrix = toolchain.dig("ruby", "compatibility_matrix").map { |entry| entry.fetch("version") }
    oracle = toolchain.dig("ruby", "oracle", "version")
    expected_legs = matrix.map { |version| { "name" => "cruby-#{version}", "kind" => "cruby", "version" => version, "frozen" => false } }
    expected_legs << { "name" => "oracle-#{oracle}", "kind" => "oracle", "version" => oracle, "frozen" => true }
    assert_equal expected_legs, master.dig("ruby", "legs")

    stable = resolution_for(track: "stable")
    assert_equal "stable-release", stable.dig("spinel", "kind")
    assert_equal "2026.12.22.1", stable.dig("spinel", "release_tag")
    assert_equal "c" * 40, stable.dig("spinel", "commit")
    assert_equal "d" * 40, stable.dig("spinel", "tree_sha")
    assert_equal "https://example.invalid/release", stable.dig("spinel", "html_url")

    explicit = DanSpinelUpstream.resolve(
      track: "stable", event: "workflow_dispatch", upstream_ref: "2026.11.29",
      dan_ref: "main", api: fake_api, toolchain: toolchain,
      now: Time.iso8601("2026-12-30T00:00:00Z")
    )
    assert_equal "explicit-ref", explicit.dig("spinel", "kind")
    assert_equal "1" * 40, explicit.dig("spinel", "commit")

    probe = DanSpinelUpstream.resolve(
      track: "master", event: "workflow_dispatch", upstream_ref: "2026.11.29",
      dan_ref: "latest-release", api: fake_api, toolchain: toolchain,
      now: Time.iso8601("2026-12-30T00:00:00Z")
    )
    assert_equal "latest-published-release", probe.dig("dan", "source")
    assert_equal "v0.1.0", probe.dig("dan", "release_tag")
    assert_equal "3" * 40, probe.dig("dan", "commit")

    error = assert_raises(DanSpinelUpstream::ResolutionError) do
      DanSpinelUpstream.resolve(
        track: "master", event: "workflow_dispatch", upstream_ref: "bad ref; rm -rf /",
        dan_ref: "main", api: fake_api, toolchain: toolchain
      )
    end
    assert_equal "invalid_input", error.failure_class

    error = assert_raises(DanSpinelUpstream::ResolutionError) do
      DanSpinelUpstream.resolve(
        track: "master", event: "schedule", upstream_ref: "",
        dan_ref: "latest-release", api: fake_api, toolchain: toolchain
      )
    end
    assert_equal "invalid_input", error.failure_class

    error = assert_raises(DanSpinelUpstream::ResolutionError) do
      DanSpinelUpstream.resolve(
        track: "master", event: "workflow_dispatch", upstream_ref: "",
        dan_ref: "latest-release", api: fake_api, toolchain: toolchain
      )
    end
    assert_equal "invalid_input", error.failure_class

    bad_tag_api = FakeApi.new(
      "repos/matz/spinel/releases?per_page=50" => [
        { "draft" => false, "prerelease" => false, "tag_name" => "evil;$(touch /tmp/should-not-exist)" }
      ]
    )
    bad_tag_error = assert_raises(DanSpinelUpstream::ResolutionError) do
      DanSpinelUpstream.resolve(
        track: "stable", event: "schedule", upstream_ref: "", dan_ref: "main",
        api: bad_tag_api, toolchain: toolchain
      )
    end
    assert_equal "invalid_input", bad_tag_error.failure_class
    refute File.exist?("/tmp/should-not-exist")

    bad_dan_tag_api = FakeApi.new(
      "repos/ttbc-dev/dan/releases?per_page=50" => [
        { "draft" => false, "prerelease" => false, "tag_name" => "bad\nref" }
      ],
      "repos/matz/spinel/commits/2026.11.29" => {
        "sha" => "1" * 40, "commit" => { "tree" => { "sha" => "2" * 40 } }
      }
    )
    bad_dan_error = assert_raises(DanSpinelUpstream::ResolutionError) do
      DanSpinelUpstream.resolve(
        track: "master", event: "workflow_dispatch", upstream_ref: "2026.11.29",
        dan_ref: "latest-release", api: bad_dan_tag_api, toolchain: toolchain
      )
    end
    assert_equal "invalid_input", bad_dan_error.failure_class

    failed = DanSpinelUpstream.failed_document(
      track: "master", event: "schedule", upstream_ref: "", dan_ref: "main",
      error: DanSpinelUpstream::ResolutionError.new("API down"), now: Time.iso8601("2026-12-30T00:00:00Z")
    )
    assert_equal "failed", failed["status"]
    assert_equal "infrastructure_discovery", failed["failure_class"]
    assert_equal false, failed["fallback_to_pinned"]
    refute failed.key?("spinel")

    Dir.mktmpdir("dan-upstream-outs", "/tmp") do |dir|
      out = File.join(dir, "outputs")
      DanSpinelUpstream.write_outputs!(out, master)
      content = File.read(out)
      assert_includes content, "spinel_sha=#{'a' * 40}"
      assert_includes content, "ruby_legs_json="
      assert_includes content, "track=master"
    end
  end

  def test_tuple_key_and_dedupe_states
    resolution = resolution_for(track: "stable")
    tuple = build_tuple(resolution)
    key = DanSpinelUpstream::Tuple.key(tuple)
    assert_match(/\A[0-9a-f]{64}\z/, key)
    assert_equal key, DanSpinelUpstream::Tuple.key(JSON.parse(JSON.generate(tuple)))
    changed = build_tuple(resolution, deps: { "prism" => { "version" => "1.9.1", "tree" => "abc" } })
    refute_equal key, DanSpinelUpstream::Tuple.key(changed)
    refute_equal key, DanSpinelUpstream::Tuple.key(build_tuple(resolution, platform: "macos-arm64"))

    now = Time.iso8601("2026-12-30T00:00:00Z")
    decision = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [], now: now)
    assert_equal "run", decision["decision"]
    assert_equal "none", decision["prior_state"]
    assert_equal "no_prior_evidence", decision["reason"]

    fresh = evidence_entry(tuple, status: "PASS", finished_at: "2026-12-29T00:00:00Z")
    decision = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [fresh], now: now, max_age_days: 14)
    assert_equal "skip_current", decision["decision"]
    assert_equal "current", decision["prior_state"]
    assert_equal "fresh_exact_tuple_evidence", decision["reason"]
    assert_equal "2026-12-29T00:00:00Z", decision.dig("last_verified", "at")

    stale = evidence_entry(tuple, status: "PASS", finished_at: "2026-12-01T00:00:00Z")
    decision = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [stale], now: now, max_age_days: 14)
    assert_equal "run", decision["decision"]
    assert_equal "stale", decision["prior_state"]
    assert_equal true, decision["stale"]
    assert_equal "evidence_stale", decision["reason"]

    forced = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [fresh], now: now, force: true)
    assert_equal "run", forced["decision"]
    assert_equal "forced", forced["reason"]

    failed = evidence_entry(tuple, status: "FAIL", verification_state: "failed",
                            finished_at: "2026-12-29T12:00:00Z", failure_class: "compiler_regression")
    decision = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [fresh, failed], now: now)
    assert_equal "run", decision["decision"]
    assert_equal "failed", decision["prior_state"]
    assert_equal "prior_verification_failed", decision["reason"]
    assert_equal "compiler_regression", decision.dig("recent_failure", "failure_class")

    skipped = evidence_entry(tuple, status: "SKIPPED_CURRENT", verification_state: "skipped",
                             finished_at: "2026-12-29T13:00:00Z")
    decision = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [skipped], now: now)
    assert_equal "run", decision["decision"]
    assert_equal "skipped_only", decision["prior_state"]
    assert_equal "no_verified_evidence_only_skipped", decision["reason"]

    decision = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [], now: now, ledger_status: "unavailable")
    assert_equal "ledger_unavailable", decision["reason"]
    assert_equal "run", decision["decision"]

    partial = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [fresh], now: now, ledger_status: "partial")
    assert_equal "run", partial["decision"], "partial ledger must never skip even with a fresh matching PASS"
    assert_equal "ledger_partial", partial["reason"]

    unavailable = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [fresh], now: now, ledger_status: "unavailable")
    assert_equal "run", unavailable["decision"], "unavailable ledger must never skip"
    assert_equal "ledger_unavailable", unavailable["reason"]

    future = evidence_entry(tuple, status: "PASS", finished_at: "2027-01-01T00:00:00Z")
    decision = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [future], now: now)
    assert_equal "run", decision["decision"], "future-dated prior PASS evidence must be ignored"
    assert_equal "none", decision["prior_state"]

    tampered = fresh.merge("tuple_key" => "0" * 64)
    decision = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [tampered], now: now)
    assert_equal "run", decision["decision"], "mismatched tuple_key evidence must be ignored"
    assert_equal "none", decision["prior_state"]

    malformed = fresh.merge("spinel" => "not-a-hash")
    decision = DanSpinelUpstream::Ledger.decide(tuple: tuple, entries: [malformed], now: now)
    assert_equal "run", decision["decision"], "malformed nested evidence must be ignored"
    assert_equal "none", decision["prior_state"]

    Dir.mktmpdir("dan-ledger-dir", "/tmp") do |dir|
      File.write(File.join(dir, "valid.json"), JSON.generate(fresh))
      File.write(File.join(dir, "bad.json"), "{not json")
      File.write(File.join(dir, "other.json"), JSON.generate({ "schema" => "other" }))
      File.write(File.join(dir, "tampered.json"), JSON.generate(tampered))
      File.write(File.join(dir, "future.json"), JSON.generate(future))
      entries = DanSpinelUpstream::Ledger.load_entries(dir, now: now)
      assert_equal 1, entries.size
      assert_equal key, entries.first["tuple_key"]
    end
  end

  def test_failure_classification_categories
    classify = lambda do |phase, **kwargs|
      DanSpinelUpstream::Classification.classify(phase: phase, **kwargs)["failure_class"]
    end
    assert_equal "invalid_input", classify.call("invalid_input")
    assert_equal "infrastructure_discovery", classify.call("discovery")
    assert_equal "runner_capacity_network_timeout", classify.call("spinel_build", exit_code: 124)
    assert_equal "runner_capacity_network_timeout", classify.call("spinel_fetch_deps", log_text: "Could not resolve host: github.com")
    assert_equal "runner_capacity_network_timeout", classify.call("spinel_fetch_deps", log_text: "fatal: unable to access 'https://github.com/matz/spinel.git/': Failed to connect to github.com port 443: Connection refused")
    assert_equal "runner_capacity_network_timeout", classify.call("native_run", log_text: "curl: (28) Operation timed out")
    assert_equal "runner_capacity_network_timeout", classify.call("native_run", log_text: "unapproved dynamic library: libssl")
    assert_equal "upstream_compiler_dependency_regression", classify.call("spinel_build", log_text: "make: *** [all] Error 2")
    assert_equal "compiler_regression", classify.call("compile_artifacts", log_text: "COMPILE-FAIL exe/dan")
    assert_equal "runtime_regression", classify.call("native_run", exit_code: 1)
    assert_equal "runtime_regression", classify.call("native_run", exit_code: 1, log_text: "segmentation fault")
    assert_equal "runtime_regression", classify.call("native_quickstart", exit_code: 1, log_text: "illegal instruction")
    assert_equal "dan_or_tooling_defect", classify.call("cruby_run", exit_code: 1, log_text: "1 runs, 1 failures")
    assert_equal "dan_or_tooling_defect", classify.call("parity_compare")
    assert_equal "dan_or_tooling_defect", classify.call("mcp")
    assert_equal "unclassified", classify.call("mystery_phase")
  end

  def test_sanitizer_redacts_and_bounds_logs
    token = "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
    secret = "super_secret_value_123456"
    text = "line #{token} and #{secret} and Bearer abc.def Authorization: token x\n" + ("x" * 5000)
    clean = DanSpinelUpstream::Sanitizer.sanitize_text(text, secrets: [secret], max_bytes: 1024)
    refute_includes clean, token
    refute_includes clean, secret
    refute_includes clean, "abcd"
    assert_operator clean.bytesize, :<=, 1024
    assert_includes clean, "truncated"
    assert_includes clean, "[REDACTED]"

    Dir.mktmpdir("dan-sanitize", "/tmp") do |dir|
      input = File.join(dir, "in")
      output = File.join(dir, "out")
      FileUtils.mkdir_p(File.join(input, "nested"))
      File.write(File.join(input, "nested", "log.txt"), "token #{token}\n")
      report = DanSpinelUpstream::Sanitizer.sanitize_dir(input, output, max_bytes: 4096, secrets: [secret])
      assert_equal 1, report.fetch("files").size
      assert_includes File.read(File.join(output, "nested", "log.txt")), "[REDACTED]"
      refute_includes File.read(File.join(output, "nested", "log.txt")), token
    end
  end

  def test_report_distinguishes_states_and_boundaries
    resolution = resolution_for(track: "stable")
    tuple = build_tuple(resolution)
    pass = evidence_entry(tuple, status: "PASS", finished_at: "2026-12-29T00:00:00Z")
    failed = evidence_entry(tuple, status: "FAIL", verification_state: "failed",
                            finished_at: "2026-12-29T12:00:00Z", failure_class: "runtime_regression")
    skipped = evidence_entry(tuple.merge("track" => "master"), status: "SKIPPED_CURRENT",
                             verification_state: "skipped", finished_at: "2026-12-29T13:00:00Z")
    skipped["tuple_key"] = DanSpinelUpstream::Tuple.key(tuple.merge("track" => "master"))
    skipped["decision"] = { "prior_state" => "current", "stale" => false }
    pass["decision"] = { "prior_state" => "stale", "stale" => true }
    surface = {
      "schema" => DanSpinelUpstream::SURFACE_SCHEMA,
      "surface" => "optional_mcp", "mode" => "cruby", "status" => "PASS",
      "failure_class" => nil, "details" => "CRuby surface; native MCP NOT RUN"
    }
    markdown = DanSpinelUpstream::Report.render(
      evidence_docs: [pass, failed, skipped, surface], resolution: resolution,
      prior_entries: [], generated_at: Time.iso8601("2026-12-30T00:00:00Z")
    )
    assert_includes markdown, "SKIPPED_CURRENT (not a new PASS)"
    assert_includes markdown, "PASS (stale prior re-verified)"
    assert_includes markdown, "runtime_regression"
    assert_includes markdown, "Optional native MCP artifact: **NOT RUN**"
    assert_includes markdown, "Live Taisan launcher/admission integration: **NOT RUN**"
    assert_includes markdown, "Live GitHub observation: **NOT RUN**"
    assert_includes markdown, "no continuous compatibility guarantee"
    assert_includes markdown, "Upstream stable:"
  end

  def test_report_resolution_failure_and_no_verified_state
    failed_resolution = DanSpinelUpstream.failed_document(
      track: "master", event: "schedule", upstream_ref: "", dan_ref: "main",
      error: DanSpinelUpstream::ResolutionError.new("API down"), now: Time.iso8601("2026-12-30T00:00:00Z")
    )
    markdown = DanSpinelUpstream::Report.render(
      evidence_docs: [], resolution: failed_resolution, prior_entries: [],
      generated_at: Time.iso8601("2026-12-30T00:00:00Z")
    )
    assert_includes markdown, "FAILED"
    assert_includes markdown, "infrastructure_discovery"
    assert_includes markdown, "Fallback to committed pin: `NO`"
    assert_includes markdown, "NOT YET VERIFIED IN THIS LANE"
    assert_includes markdown, "no continuous compatibility guarantee"
  end

  def test_build_artifacts_experimental_override_is_explicit_only
    Dir.mktmpdir("dan-upstream-build", "/tmp") do |dir|
      fake = File.join(dir, "experimental-spinel")
      File.write(fake, <<~SH)
        #!/bin/sh
        if [ "${1:-}" = "--version" ]; then
          echo "spinel unreleased (deadbeef) [fake clang 1.0 (cc)]"
          exit 0
        fi
        out=""
        prev=""
        for arg in "$@"; do
          if [ "$prev" = "-o" ]; then out=$arg; fi
          prev=$arg
        done
        [ -n "$out" ] || exit 1
        printf '#!/bin/sh\\nexit 0\\n' > "$out"
        chmod +x "$out"
        exit 0
      SH
      File.chmod(0o755, fake)
      repo = File.join(dir, "repo")
      FileUtils.mkdir_p(repo)
      %w[lib exe schemas test experiments .github].each do |name|
        src = File.join(ROOT, name)
        FileUtils.cp_r(src, File.join(repo, name)) if File.exist?(src)
      end
      %w[Rakefile Gemfile dan.gemspec toolchain.json].each do |name|
        FileUtils.cp(File.join(ROOT, name), File.join(repo, name))
      end
      FileUtils.mkdir_p(File.join(repo, "docs"))
      FileUtils.cp(File.join(ROOT, "docs/dan.config.example.yaml"), File.join(repo, "docs/dan.config.example.yaml"))
      _o, err, st = Open3.capture3("git", "-C", repo, "init", "-q")
      assert st.success?, err
      _o, err, st = Open3.capture3("git", "-C", repo, "add", "-A")
      assert st.success?, err
      _o, err, st = Open3.capture3(
        "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
        "commit", "-q", "-m", "base"
      )
      assert st.success?, err
      script = File.join(ROOT, "experiments/native-artifacts/build_artifacts.sh")
      out_strict = File.join(dir, "strict")
      _o, err, st = Open3.capture3(
        { "SOURCE_COMMIT" => nil, "SOURCE_DIRTY" => nil },
        script, "--spinel", fake, "--outdir", out_strict, "--repo", repo
      )
      assert_equal 69, st.exitstatus, "experimental compiler must still fail the strict default: #{err}"

      out = File.join(dir, "experimental")
      _o, err, st = Open3.capture3(
        { "SOURCE_COMMIT" => nil, "SOURCE_DIRTY" => nil },
        script, "--spinel", fake, "--outdir", out, "--repo", repo, "--experimental-compiler"
      )
      assert st.success?, err
      meta = JSON.parse(File.read(File.join(out, "experimental-compiler.json")))
      assert_equal "dan.experimental-compiler/v1", meta.fetch("schema")
      assert_equal true, meta.fetch("experimental")
      assert_equal Digest::SHA256.file(fake).hexdigest, meta.fetch("binary_sha256")
      assert_equal "spinel unreleased (deadbeef) [fake clang 1.0 (cc)]", meta.fetch("version")
      assert_equal "dan.toolchain/v1", JSON.parse(File.read(File.join(repo, "toolchain.json"))).fetch("schema")
    end
  end

  def test_run_matrix_rejects_offline_and_github_together
    script = File.join(ROOT, "experiments/native-artifacts/run_matrix.sh")
    _o, err, st = Open3.capture3(
      script, "--leg", "cruby40", "--ruby", "/bin/true",
      "--stage", "/tmp/dan-upstream-stage-test", "--outdir", "/tmp/dan-upstream-out-test",
      "--github", "--offline"
    )
    assert_equal 64, st.exitstatus, err
    assert_match(/choose either --github or --offline/, err)
  end

  def test_shared_stage_sanitized_evidence_and_quickstart_rc_capture
    native = File.read(File.join(UPSTREAM_DIR, "run_native.sh"))
    cruby = File.read(File.join(UPSTREAM_DIR, "run_cruby_leg.sh"))
    assert_includes native, '--stage "/tmp/dan-native-matrix"'
    assert_includes cruby, '--stage "/tmp/dan-native-matrix"'
    refute_includes native, "dan-upstream-matrix-$TARGET"
    refute_includes cruby, "dan-upstream-cruby-$LEG"
    assert_includes cruby, "sanitize.rb"
    assert_includes cruby, "--signal test_failure=true"
    %w[verify_mcp.sh verify_taisan.sh].each do |name|
      script = File.read(File.join(UPSTREAM_DIR, name))
      assert_includes script, "sanitize.rb"
      assert_includes script, "RAW_DIR"
      refute_match(/run_bounded "\$OUTDIR\//, script)
    end
    run_native = File.read(File.join(UPSTREAM_DIR, "run_native.sh"))
    assert_includes run_native, 'DAN_SPINEL_BUILD_TIMEOUT_SECONDS:-1800'
    assert_includes run_native, 'DAN_SPINEL_FETCH_TIMEOUT_SECONDS:-600'
    assert_operator run_native.index("ledger.rb\" tooling-identity"), :>, run_native.index("fetch_spinel.sh")
    sanitize = File.read(File.join(UPSTREAM_DIR, "sanitize.rb"))
    assert_includes sanitize, "dan.spinel-upstream-evidence/v1"
    quick = File.read(File.join(UPSTREAM_DIR, "native_quickstart.sh"))
    assert_includes quick, "local rc=0"
    assert_includes quick, "<<'PY' || rc=$?"
    quickstart = File.join(UPSTREAM_DIR, "native_quickstart.sh")
    Dir.mktmpdir("dan-quickstart-rc", "/tmp") do |dir|
      native_dir = File.join(dir, "native")
      outdir = File.join(dir, "out")
      FileUtils.mkdir_p(File.join(native_dir, "schemas"))
      fake = File.join(native_dir, "dan")
      File.write(fake, <<~SH)
        #!/bin/sh
        if [ "${1:-}" = "version" ]; then
          echo "version failed" >&2
          exit 2
        fi
        if [ "${1:-}" = "help" ]; then
          echo "Usage: dan"
        fi
        exit 0
      SH
      File.chmod(0o755, fake)
      _o, err, st = Open3.capture3(
        { "DAN_CMD_TIMEOUT_SECONDS" => "5" },
        quickstart, "--native-dir", native_dir, "--repo", ROOT, "--outdir", outdir
      )
      assert_equal 1, st.exitstatus, "quickstart should fail after recording all scenarios: #{err}"
      assert_equal "2", File.read(File.join(outdir, "version.rc")).strip,
                   "quickstart must preserve the failing command's actual exit code"
      quick_log = File.read(File.join(outdir, "quickstart.txt"))
      assert_includes quick_log, "FAIL quickstart-version: rc=2 expected=0"
      assert_includes quick_log, "exit=1"
      assert File.file?(File.join(outdir, "quickstart-meta.txt")),
             "quickstart must still write metadata after a failing scenario"
    end
  end

  def test_fetch_ledger_paginates_artifacts
    Dir.mktmpdir("dan-ledger-pages", "/tmp") do |dir|
      bin = File.join(dir, "bin")
      out = File.join(dir, "out")
      zip = File.join(dir, "artifact.zip")
      FileUtils.mkdir_p(bin)
      sys_out, st = Open3.capture2(
        "python3", "-c",
        'import sys, zipfile; z=zipfile.ZipFile(sys.argv[1],"w"); z.writestr("evidence.json","{}"); z.close()',
        zip
      )
      assert st.success?, sys_out
      fake_gh = File.join(bin, "gh")
      File.write(fake_gh, <<~PY)
        #!/usr/bin/env python3
        import datetime, json, os, sys
        arg = " ".join(sys.argv[1:])
        now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        if "actions/artifacts?" in arg:
          if "&page=1" in arg:
            arts = [
              {"id": i, "name": "unrelated-master-artifact-%d" % i,
               "created_at": now, "expired": False}
              for i in range(1, 101)
            ]
            print(json.dumps({"total_count": 101, "artifacts": arts}))
          elif "&page=2" in arg:
            print(json.dumps({"total_count": 101, "artifacts": [
              {"id": 777, "name": "spinel-upstream-evidence-stable-macos-arm64-777",
               "created_at": now, "expired": False}
            ]}))
          else:
            sys.exit(1)
        elif "actions/artifacts/777/zip" in arg:
          sys.stdout.buffer.write(open(os.environ["FAKE_ZIP"], "rb").read())
        else:
          sys.exit(1)
      PY
      File.chmod(0o755, fake_gh)
      env = { "PATH" => bin + ":" + ENV.fetch("PATH", ""), "FAKE_ZIP" => zip }
      _o, err, st = Open3.capture3(
        env, File.join(UPSTREAM_DIR, "fetch_ledger.sh"),
        "--repo", "ttbc-dev/dan", "--out", out, "--max-age-days", "30"
      )
      assert st.success?, err
      status = JSON.parse(File.read(File.join(out, "ledger-status.json")))
      assert_equal "ok", status.fetch("status")
      assert_equal 1, status.fetch("downloaded"), "page-2 artifact must be discovered and downloaded"
      assert_equal 1, status.fetch("artifacts_listed")
      assert Dir.glob(File.join(out, "*777*")).any?, "downloaded artifact directory missing"
    end
  end

  def test_docs_cover_schedule_security_triage_promotion_and_boundaries
    doc = File.read(DOC_PATH)
    ["schedule", "workflow_dispatch", "17 4 * * *", "43 5 * * 1"].each do |needle|
      assert_includes doc, needle
    end
    ["No fallback", "fallback_to_pinned", "manual pin promotion", "bisect",
     "minimal repro", "upstream comments", "NOT RUN", "NOT YET VERIFIED",
     "30 days", "256 KiB", "read-only", "no automatic", "latest-release",
     "SKIPPED_CURRENT", "stale", "failed", "ruby-mcp#105",
     "OpenSSL", "no continuous compatibility guarantee"].each do |needle|
      assert_includes doc.downcase, needle.downcase, "docs/upstream-compatibility.md missing #{needle.inspect}"
    end
    assert_includes doc, "docs/results/2026-12-26-native-artifacts.md"
    assert_includes doc, "CRuby 3.4.13, 4.0.10, 4.1.0 and the flagged 4.1.0"
    assert_includes doc, "cruby-4.1.0"
    assert_includes doc, "oracle-4.1.0"
    assert_includes doc, "each native target 90 min"
    assert_includes doc, "pinned baseline confirmation 90 min"
  end
end
