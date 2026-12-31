# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "yaml"
require "open3"
require "tmpdir"
require "fileutils"
require "digest"

# INV-001..INV-012: upstream Spinel compatibility advisory lane.
class TestUpstreamCompatibility < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  WORKFLOW = File.join(ROOT, ".github/workflows/upstream-compatibility.yml")
  HELPER = File.join(ROOT, "experiments/upstream-compat/upstream_compat.py")
  BUILD_SPINEL = File.join(ROOT, "experiments/upstream-compat/build_spinel.sh")
  RUN_LANE = File.join(ROOT, "experiments/upstream-compat/run_lane.sh")
  RUN_MCP_LANE = File.join(ROOT, "experiments/upstream-compat/run_mcp_lane.sh")
  STATE = File.join(ROOT, "docs/pins/upstream-compatibility.json")
  DOCS = File.join(ROOT, "docs/upstream-compatibility.md")
  FIXTURES = File.join(ROOT, "test/fixtures/upstream-compat")

  def workflow
    @workflow ||= YAML.load_file(WORKFLOW)
  end

  def triggers
    workflow["on"] || workflow[true]
  end

  def jobs
    workflow.fetch("jobs")
  end

  def run_steps
    jobs.values.flat_map { |job| job.fetch("steps", []) }.select { |step| step["run"] }
  end

  def workflow_text
    @workflow_text ||= File.read(WORKFLOW)
  end

  def run_helper(*args, env: {})
    Open3.capture3(env, "python3", HELPER, *args)
  end

  def test_workflow_is_scheduled_manual_only_with_bounded_concurrency
    assert_equal %w[schedule workflow_dispatch], triggers.keys.sort
    crons = triggers.fetch("schedule").map { |entry| entry.fetch("cron") }
    assert_equal 2, crons.uniq.length, "schedules must be staggered distinct crons"
    assert_includes crons, "23 5 * * *"
    assert_includes crons, "47 6 * * 1"
    dispatch = triggers.fetch("workflow_dispatch").fetch("inputs")
    assert_equal %w[master stable], dispatch.fetch("track").fetch("options")
    assert_equal false, dispatch.fetch("force").fetch("default")
    assert_equal "", dispatch.fetch("dan_ref").fetch("default")
    assert_equal "", dispatch.fetch("upstream_ref").fetch("default")

    concurrency = workflow.fetch("concurrency")
    assert_equal false, concurrency.fetch("cancel-in-progress")
    assert_includes concurrency.fetch("group"), "upstream-spinel-"
    assert_includes concurrency.fetch("group"), "stable"
    assert_includes concurrency.fetch("group"), "master"

    jobs.each do |name, job|
      timeout = job.fetch("timeout-minutes")
      assert_kind_of Integer, timeout, name
      assert_operator timeout, :>, 0, name
      assert_operator timeout, :<=, 90, name
    end
    platform = jobs.fetch("platform")
    assert_equal %w[macos-15 ubuntu-24.04],
                 platform.dig("strategy", "matrix", "include").map { |e| e.fetch("runner") }.sort
    assert_equal %w[linux-x86_64 macos-arm64],
                 platform.dig("strategy", "matrix", "include").map { |e| e.fetch("target") }.sort
    lane = File.read(RUN_LANE)
    assert_includes lane, 'sys=$(uname -s); mach=$(uname -m)'
    assert_includes lane, "[ \"$sys\" = Darwin ] && [ \"$mach\" = arm64 ]"
    assert_includes lane, "[ \"$sys\" = Linux ] && [ \"$mach\" = x86_64 ]"
    assert_includes lane, "VERSION_ID=\"24\\.04\""
    assert_includes lane, "libssl.3.dylib"
    assert_includes lane, "libssl.so.3"
  end

  def test_setup_ruby_pin_matches_required_ci_pin
    ci_path = File.join(ROOT, ".github/workflows/ci.yml")
    advisory_refs = workflow_text.scan(%r{ruby/setup-ruby@([^\s#]+)}).flatten
    ci_refs = File.read(ci_path).scan(%r{ruby/setup-ruby@([^\s#]+)}).flatten
    refute_empty advisory_refs, "advisory workflow must set up CRuby"
    refute_empty ci_refs, "required CI workflow must set up CRuby"
    refs = (advisory_refs + ci_refs).uniq
    assert_equal 1, refs.length,
                 "setup-ruby must be pinned to the same reviewed SHA as required CI: #{refs.inspect}"
    refs.each { |ref| assert_match(/\A[0-9a-f]{40}\z/, ref) }
  end

  def test_resolve_master_and_stable_to_single_full_sha_without_fallback
    now = "2026-12-30T00:00:00Z"
    out, err, st = run_helper("resolve", "--track", "master",
                              "--fixture", File.join(FIXTURES, "resolve-master.json"), "--now", now)
    assert st.success?, err
    master = JSON.parse(out)
    assert_equal "dan.upstream-compatibility-discovery/v1", master.fetch("schema")
    assert_equal "1111111111111111111111111111111111111111", master.fetch("upstream_sha")
    assert_nil master.fetch("upstream_tag")
    assert_equal "master", master.fetch("source_kind")
    assert_equal false, master.fetch("fallback_to_committed_pin")
    assert_equal now, master.fetch("resolved_at")

    out, err, st = run_helper("resolve", "--track", "stable",
                              "--fixture", File.join(FIXTURES, "resolve-stable.json"), "--now", now)
    assert st.success?, err
    stable = JSON.parse(out)
    assert_equal "2222222222222222222222222222222222222222", stable.fetch("upstream_sha")
    assert_equal "2026.12.22.1", stable.fetch("upstream_tag")
    assert_equal "stable-release", stable.fetch("source_kind")
    assert_equal "2026-12-23T00:51:52Z", stable.fetch("release_published_at")

    # Draft/prerelease releases are rejected, as is a discovery HTTP failure.
    out, err, st = run_helper("resolve", "--track", "stable",
                              "--fixture", File.join(FIXTURES, "resolve-stable-draft.json"), "--now", now)
    assert_equal 20, st.exitstatus
    assert_equal "", out
    assert_match(/discovery failed/, err)

    pinned = JSON.parse(File.read(File.join(ROOT, "toolchain.json"))).dig("spinel", "commit")
    out, err, st = run_helper("resolve", "--track", "master",
                              "--fixture", File.join(FIXTURES, "resolve-master-failure.json"), "--now", now)
    assert_equal 20, st.exitstatus
    assert_equal "", out
    refute_includes err, pinned, "discovery failure must not fall back to committed pin"
    refute_includes err, "355f03cb", "discovery failure must not mention pinned compiler as fallback"

    # Manual explicit full SHA or tag; branches/floating refs rejected.
    fixture = File.join(FIXTURES, "resolve-stable.json")
    explicit_sha = "2222222222222222222222222222222222222222"
    out, err, st = run_helper("resolve", "--track", "master", "--upstream-ref", explicit_sha,
                              "--fixture", fixture, "--now", now)
    assert st.success?, err
    manual = JSON.parse(out)
    assert_equal explicit_sha, manual.fetch("upstream_sha")
    assert_equal "manual-sha", manual.fetch("source_kind")

    out, err, st = run_helper("resolve", "--track", "master", "--upstream-ref", "master",
                              "--fixture", fixture, "--now", now)
    assert_equal 2, st.exitstatus, "floating branch ref must be rejected"
    assert_equal "", out

    out, err, st = run_helper("resolve", "--track", "master", "--upstream-ref", "develop",
                              "--fixture", fixture, "--now", now)
    assert_equal 2, st.exitstatus, "non-tag branch-like ref must be rejected"
    assert_equal "", out
    _o, _e, st = run_helper("validate-ref", "--kind", "upstream", "--value", "develop")
    assert_equal 2, st.exitstatus

    out, err, st = run_helper("resolve", "--track", "master", "--upstream-ref", "2026.12.22.1",
                              "--fixture", fixture, "--now", now)
    assert st.success?, err
    manual_tag = JSON.parse(out)
    assert_equal "2222222222222222222222222222222222222222", manual_tag.fetch("upstream_sha")
    assert_equal "manual-tag", manual_tag.fetch("source_kind")

    _o, _e, st = run_helper("validate-ref", "--kind", "spinel-sha", "--value", "abc123")
    assert_equal 2, st.exitstatus
    _o, err, st = run_helper("validate-ref", "--kind", "upstream", "--value", "main; rm -rf /")
    assert_equal 2, st.exitstatus
    assert_match(/usage error/, err)

    # Discovery runs once in `discover` and the platform jobs consume the
    # resolved SHA output; no platform job resolves upstream itself.
    discover_steps = jobs.fetch("discover").fetch("steps").select { |s| s["run"] }
    discover_text = discover_steps.map { |s| s["run"] }.join("\n")
    assert_equal 1, discover_text.scan("upstream_compat.py resolve").length
    platform_steps = jobs.fetch("platform").fetch("steps").map { |s| s["run"] }.compact.join("\n")
    assert_includes workflow_text, "UPSTREAM_SHA: ${{ needs.discover.outputs.upstream_sha }}"
    refute_includes platform_steps, "upstream_compat.py resolve"
    assert_includes workflow_text, "never falls back"
  end

  def dedup_args(overrides = {})
    args = {
      "--state" => File.join(FIXTURES, "dedup-state.json"),
      "--track" => "stable",
      "--upstream-sha" => "4444444444444444444444444444444444444444",
      "--dan-commit" => "a" * 40,
      "--dan-tree" => "b" * 40,
      "--toolchain-sha" => "c" * 64,
      "--ruby-matrix" => "3.4.13,4.0.10",
      "--oracle" => "4.0.10 --enable-frozen-string-literal",
      "--targets" => "macos-arm64,linux-x86_64",
      "--now" => "2026-12-30T00:00:00Z",
      "--max-age-days" => "14"
    }.merge(overrides)
    args.flat_map { |key, value| value == true ? [key] : [key, value.to_s] }
  end

  def dedup(overrides = {})
    out, err, st = run_helper("dedup", *dedup_args(overrides))
    assert st.success?, err
    JSON.parse(out)
  end

  def test_dedup_skips_only_fresh_exact_pass_tuple_and_marks_stale
    fresh = dedup
    mac = fresh.dig("targets", "macos-arm64")
    assert_equal "skip", mac.fetch("action")
    assert_equal "current", mac.fetch("state")
    assert_equal "SKIPPED-CURRENT-EVIDENCE", mac.fetch("display_state")
    assert_equal false, mac.fetch("counts_as_new_pass")
    assert_equal "2026-12-29T12:00:00Z", mac.fetch("last_verified_at")
    assert_equal "4444444444444444444444444444444444444444", mac.fetch("last_verified_sha")
    assert_equal "https://github.com/ttbc-dev/dan/actions/runs/12345", mac.fetch("last_verified_run_url")
    linux = fresh.dig("targets", "linux-x86_64")
    assert_equal "verify", linux.fetch("action")
    assert_equal "last_failed", linux.fetch("state")
    assert_equal "VERIFY-LAST-ATTEMPT-FAILED", linux.fetch("display_state")

    stale = dedup("--now" => "2027-01-15T00:00:00Z")
    mac_stale = stale.dig("targets", "macos-arm64")
    assert_equal "verify", mac_stale.fetch("action")
    assert_equal "stale", mac_stale.fetch("state")
    assert_equal "VERIFY-STALE", mac_stale.fetch("display_state")
    assert_equal "2026-12-29T12:00:00Z", mac_stale.fetch("last_verified_at")

    forced = dedup("--force" => true)
    assert_equal "verify", forced.dig("targets", "macos-arm64").fetch("action")
    assert_equal "forced", forced.dig("targets", "macos-arm64").fetch("state")

    manual = dedup("--manual-ref" => true)
    assert_equal "manual", manual.dig("targets", "macos-arm64").fetch("state")

    master = dedup("--track" => "master")
    assert_equal "verify", master.dig("targets", "macos-arm64").fetch("action")
    assert_equal "not-applicable", master.dig("targets", "macos-arm64").fetch("state")

    [["--dan-commit", "d" * 40], ["--dan-tree", "e" * 40],
     ["--toolchain-sha", "f" * 64], ["--ruby-matrix", "3.4.13,4.0.10,4.1.0"],
     ["--oracle", "4.1.0 --enable-frozen-string-literal"],
     ["--upstream-sha", "9" * 40]].each do |flag, value|
      changed = dedup(flag => value)
      assert_equal "verify", changed.dig("targets", "macos-arm64").fetch("action"),
                   "changed #{flag} must not match tuple"
      assert_equal "missing", changed.dig("targets", "macos-arm64").fetch("state")
    end

    missing_state = dedup("--state" => "/tmp/dan-missing-upstream-state.json")
    assert_equal "verify", missing_state.dig("targets", "macos-arm64").fetch("action")
    assert_equal "missing", missing_state.dig("targets", "macos-arm64").fetch("state")

    # Malformed evidence entries must never be treated as fresh PASS evidence.
    Dir.mktmpdir("dan-upstream-state", "/tmp") do |dir|
      path = File.join(dir, "state.json")
      base = JSON.parse(File.read(File.join(FIXTURES, "dedup-state.json")))
      malformed_time = JSON.parse(JSON.generate(base))
      malformed_time["evidence"][0]["verified_at"] = "not-a-timestamp"
      File.write(path, JSON.generate(malformed_time))
      result = dedup("--state" => path).dig("targets", "macos-arm64")
      assert_equal "verify", result.fetch("action")
      assert_equal "missing", result.fetch("state")

      malformed_tuple = JSON.parse(JSON.generate(base))
      malformed_tuple["evidence"][0]["tuple"].delete("oracle")
      File.write(path, JSON.generate(malformed_tuple))
      result = dedup("--state" => path).dig("targets", "macos-arm64")
      assert_equal "verify", result.fetch("action")
      assert_equal "missing", result.fetch("state")

      future = JSON.parse(JSON.generate(base))
      future["evidence"][0]["verified_at"] = "2027-01-01T00:00:00Z"
      File.write(path, JSON.generate(future))
      result = dedup("--state" => path).dig("targets", "macos-arm64")
      assert_equal "verify", result.fetch("action")
      assert_equal "future_timestamp", result.fetch("state")
    end
  end

  def build_repo_fixture(dir)
    repo = File.join(dir, "repo")
    %w[lib exe schemas test/fixtures/custom_rules experiments/native-artifacts .github/workflows docs].each do |rel|
      FileUtils.mkdir_p(File.join(repo, rel))
    end
    File.write(File.join(repo, "lib/base.rb"), "class Base; end\n")
    File.write(File.join(repo, "exe/dan"), "#!/usr/bin/env ruby\n")
    File.write(File.join(repo, "exe/dan-selector"), "#!/usr/bin/env ruby\n")
    FileUtils.cp_r(File.join(ROOT, "schemas/."), File.join(repo, "schemas"))
    %w[selection taisan config].each do |fixture_dir|
      FileUtils.cp_r(File.join(ROOT, "test/fixtures", fixture_dir),
                     File.join(repo, "test/fixtures"))
    end
    %w[echo_rule crash_rule malformed_rule hang_rule stubborn_rule].each do |rule|
      File.write(File.join(repo, "test/fixtures/custom_rules/#{rule}.rb"), "puts 1\n")
    end
    FileUtils.cp(File.join(ROOT, "experiments/native-artifacts/source_provenance.sh"),
                 File.join(repo, "experiments/native-artifacts/source_provenance.sh"))
    File.write(File.join(repo, ".github/workflows/ci.yml"), "name: CI\n")
    %w[Rakefile Gemfile dan.gemspec].each do |name|
      File.write(File.join(repo, name), "# #{name}\n")
    end
    FileUtils.cp(File.join(ROOT, "docs/dan.config.example.yaml"),
                 File.join(repo, "docs/dan.config.example.yaml"))
    File.write(File.join(repo, "toolchain.json"), File.read(File.join(ROOT, "toolchain.json")))
    repo
  end

  def test_experimental_compiler_override_is_explicit_and_pinned_checks_stay_strict
    toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
    assert_equal "2026.11.29", toolchain.dig("spinel", "tag")
    assert_equal "355f03cb3c2b2fa2ce345dce8986419a0e8b815d", toolchain.dig("spinel", "commit")

    build_script = File.join(ROOT, "experiments/native-artifacts/build_artifacts.sh")
    run_script = File.join(ROOT, "experiments/native-artifacts/run_matrix.sh")
    Dir.mktmpdir("dan-up", "/tmp") do |dir|
      repo = build_repo_fixture(dir)
      fake = File.join(dir, "fake-spinel")
      File.write(fake, <<~SH)
        #!/bin/sh
        if [ "${1:-}" = "--version" ]; then
          echo "spinel unreleased (abc1234) [fake clang 1.0 (cc)]"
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
      commit = "abc1234" + "d" * 33
      env = { "SOURCE_COMMIT" => "c" * 40, "SOURCE_DIRTY" => "0" }

      _o, err, st = Open3.capture3(env, build_script, "--spinel", fake,
                                   "--outdir", File.join(dir, "bad-arg"), "--repo", repo,
                                   "--experimental-compiler-commit", "not-a-sha")
      assert_equal 64, st.exitstatus, err
      refute Dir.exist?(File.join(dir, "bad-arg"))

      _o, err, st = Open3.capture3(env, build_script, "--spinel", fake,
                                   "--outdir", File.join(dir, "pinned-strict"), "--repo", repo)
      assert_equal 69, st.exitstatus, "without explicit override the pinned check must stay strict: #{err}"

      _o, err, st = Open3.capture3(env, build_script, "--spinel", fake,
                                   "--outdir", File.join(dir, "wrong-commit"), "--repo", repo,
                                   "--experimental-compiler-commit", "9" * 40)
      assert_equal 69, st.exitstatus, "experimental short revision mismatch must fail: #{err}"

      out_dir = File.join(dir, "experimental")
      _o, err, st = Open3.capture3(env, build_script, "--spinel", fake,
                                   "--outdir", out_dir, "--repo", repo,
                                   "--experimental-compiler-commit", commit)
      assert st.success?, err
      assert_equal commit, File.read(File.join(out_dir, "spinel-source-commit.txt")).strip
      assert_match(/\A[0-9a-f]{64}\z/, File.read(File.join(out_dir, "spinel-sha256.txt")).strip)
      assert_includes File.read(File.join(out_dir, "spinel.txt")), "spinel unreleased (abc1234)"

      # run_matrix explicit override validations: only native mode, full 40hex,
      # and the artifact compiler metadata must match the requested commit.
      _o, err, st = Open3.capture3(run_script, "--leg", "oracle", "--ruby", "/bin/true",
                                   "--github", "--stage", File.join(dir, "s1"),
                                   "--outdir", File.join(dir, "o1"),
                                   "--experimental-compiler-commit", commit)
      assert_equal 64, st.exitstatus, "experimental override on CRuby leg must fail: #{err}"
      _o, err, st = Open3.capture3(run_script, "--leg", "native-macos-arm64",
                                   "--native-dir", out_dir, "--github",
                                   "--stage", File.join(dir, "s2"), "--outdir", File.join(dir, "o2"),
                                   "--experimental-compiler-commit", "short")
      assert_equal 64, st.exitstatus, err

      native = File.join(dir, "native-bundle")
      FileUtils.mkdir_p(File.join(native, "rules"))
      FileUtils.mkdir_p(File.join(native, "schemas"))
      Dir[File.join(ROOT, "schemas/*.json")].each { |src| FileUtils.cp(src, File.join(native, "schemas")) }
      %w[dan dan-selector github-smoke].each do |name|
        path = File.join(native, name)
        File.write(path, "#!/bin/sh\nexit 0\n")
        File.chmod(0o755, path)
      end
      %w[echo_rule crash_rule malformed_rule hang_rule stubborn_rule].each do |rule|
        path = File.join(native, "rules", rule)
        File.write(path, "#!/bin/sh\nexit 0\n")
        File.chmod(0o755, path)
      end
      File.write(File.join(native, "spinel-sha256.txt"), "a" * 64 + "\n")
      File.write(File.join(native, "spinel.txt"), "spinel unreleased (abc1234) [fake]\n")
      File.write(File.join(native, "spinel-source-commit.txt"), "9" * 40 + "\n")
      _o, err, st = Open3.capture3(run_script, "--leg", "native-macos-arm64",
                                   "--native-dir", native, "--repo", repo, "--github",
                                   "--stage", File.join(dir, "s3"), "--outdir", File.join(dir, "o3"),
                                   "--experimental-compiler-commit", commit,
                                   stdin_data: "token\n")
      assert_equal 69, st.exitstatus, "experimental metadata mismatch must fail: #{err}"
      assert_match(/source commit mismatch|metadata/, err)
    end
  end

  def test_build_spinel_rejects_unsafe_inputs_before_fetch
    Dir.mktmpdir("dan-spinel-build", "/tmp") do |dir|
      _o, err, st = Open3.capture3(BUILD_SPINEL, "--sha", "not-a-sha",
                                   "--outdir", File.join(dir, "out"))
      assert_equal 64, st.exitstatus, err
      FileUtils.mkdir_p(File.join(dir, "existing"))
      _o, err, st = Open3.capture3(BUILD_SPINEL, "--sha", "a" * 40,
                                   "--outdir", File.join(dir, "existing"))
      assert_equal 64, st.exitstatus, err
      _o, err, st = Open3.capture3(BUILD_SPINEL, "--sha", "a" * 40,
                                   "--outdir", "/tmp/dan-up-relative/../bad")
      assert_equal 64, st.exitstatus, err
    end
  end

  def test_workflow_reuses_native_tooling_and_records_required_metadata
    source_run = jobs.fetch("source").fetch("steps").map { |s| s["run"] }.compact.join("\n")
    assert_includes source_run, "toolchain.json"
    assert_includes source_run, 'ruby["compatibility_matrix"]'
    assert_includes source_run, 'ruby["oracle"]'
    assert_includes source_run, 'dan-src rev-parse HEAD'
    assert_includes source_run, "dan-src rev-parse 'HEAD^{tree}'"

    platform_run = jobs.fetch("platform").fetch("steps").map { |s| s["run"] }.compact.join("\n")
    assert_includes platform_run, "run_lane.sh"
    assert_includes platform_run, "toolbox"
    assert_includes platform_run, "dan-src"
    lane = File.read(RUN_LANE)
    assert_includes lane, "build_spinel.sh"
    assert_includes lane, 'build_artifacts.sh'
    assert_includes lane, "--experimental-compiler-commit"
    assert_includes lane, "--leg oracle"
    assert_includes lane, "--leg \"native-$TARGET\""
    assert_includes lane, "compare_legs.sh"
    assert_includes lane, "verify_release.rb"
    assert_includes lane, "verify_release.rb"
    assert_includes lane, "metadata.json"
    metadata_block = lane[/python3 - "\$REPO" "\$EVIDENCE_DIR\/metadata\.json".*?\nPY\n/m]
    refute_nil metadata_block, "metadata writer missing"
    %w[dan_commit dan_tree compiler_source_sha upstream_sha compiler_source_sha
       prism_version rbs_version build_host_ruby oracle_ruby_version c_compiler os_arch started_at].each do |field|
      next if %w[prism_version rbs_version].include?(field)
      assert_includes lane, field, "metadata field missing: #{field}"
    end
    assert_includes File.read(BUILD_SPINEL), "PRISM_VERSION"
    assert_includes File.read(BUILD_SPINEL), "RBS_VERSION"
    assert_includes File.read(BUILD_SPINEL), "cc --version"
    assert_includes File.read(BUILD_SPINEL), "built_at"

    ci = YAML.load_file(File.join(ROOT, ".github/workflows/ci.yml"))
    assert_equal %w[oracle test], ci.fetch("jobs").keys.sort,
                 "existing pinned CI jobs must stay unchanged by the advisory lane"
    assert_equal false, ci.fetch("jobs").key?("upstream-compatibility")
  end

  def test_optional_mcp_is_separate_surface_and_native_mcp_stays_not_run
    mcp_job = jobs.fetch("mcp")
    assert_equal ["source"], mcp_job.fetch("needs")
    assert_equal "ubuntu-24.04", mcp_job.fetch("runs-on")
    assert_includes mcp_job.fetch("if").to_s, "mcp_pin_available"
    assert jobs.fetch("source").fetch("outputs").key?("mcp_pin_available"),
           "source job must expose mcp_pin_available output"
    assert_includes workflow_text, "docs/pins/aot-mcp.json"
    source_run = jobs.fetch("source").fetch("steps").map { |s| s["run"] }.compact.join("\n")
    assert_includes source_run, "if [ -f dan-src/docs/pins/aot-mcp.json ]"
    assert_includes source_run, "mcp_pin_available=true"
    assert_includes source_run, "mcp_pin_available=false"
    source_checkout = jobs.fetch("source").fetch("steps").find do |step|
      step["uses"].to_s.start_with?("actions/checkout@") && step.dig("with", "path") == "dan-src"
    end
    refute_nil source_checkout, "source job must check out Dan source into dan-src for the pin check"
    source_steps = jobs.fetch("source").fetch("steps")
    resolve_step = source_steps.find { |step| step["id"] == "resolve" }
    refute_nil resolve_step
    assert_operator source_steps.index(source_checkout), :<, source_steps.index(resolve_step),
                    "dan-src checkout must precede the resolve step that checks the pin"
    mcp_run = mcp_job.fetch("steps").map { |s| s["run"] }.compact.join("\n")
    assert_includes mcp_run, "run_mcp_lane.sh"
    assert_includes mcp_run, "--dan-commit"
    assert_includes mcp_run, "--dan-tree"
    refute_includes workflow_text, "build_artifacts.sh.*dan-mcp"
    script = File.read(RUN_MCP_LANE)
    assert_includes script, "docs/pins/aot-mcp.json"
    assert_includes script, "https://github.com/ttbc-dev/aot_mcp"
    assert_includes script, 'fetch --depth=1 --no-tags origin "$AOT_MCP_PIN"'
    assert_includes script, "lib/aot_mcp.rb"
    assert_includes script, "AOT_MCP_LIB"
    assert_includes workflow_text, "docs/pins/aot-mcp.json"
    refute_includes script, "ruby_mcp"
    assert_includes script, "test/test_mcp_adapter.rb"
    assert_includes script, "test/test_mcp_stdio.rb"
    assert_includes script, "native MCP is NOT RUN"
    assert_includes script, "DAN_SECRET_MARKER_clean_runtime"
    assert_includes File.read(ROOT + "/experiments/native-artifacts/build_artifacts.sh"), "dan-selector"
    refute_includes File.read(ROOT + "/experiments/native-artifacts/build_artifacts.sh"), "dan-mcp"
    native_pin = JSON.parse(File.read(File.join(ROOT, "docs/pins/native-artifacts.json")))
    not_run = native_pin.fetch("not_run").find { |item| item.fetch("item").include?("MCP") }
    refute_nil not_run
    assert_equal "NOT RUN", not_run.fetch("result")
    docs = File.read(DOCS)
    assert_includes docs, "Native MCP remains **NOT RUN**"
    refute_match(/native MCP.*PASS/i, docs.gsub(/never claim PASS|not claim PASS/i, ""))
  end

  def test_optional_mcp_evidence_outcome_is_bound_to_migrated_tree
    evidence = File.join(ROOT, "docs/results/2026-12-31-aot-mcp-migration")
    outcome = JSON.parse(File.read(File.join(evidence, "outcome.json")))
    metadata = JSON.parse(File.read(File.join(evidence, "metadata.json")))
    pin = JSON.parse(File.read(File.join(ROOT, "docs/pins/aot-mcp.json")))
    result_doc = File.read(File.join(ROOT, "docs/results/2026-12-31-aot-mcp-migration.md"))

    expected_commit = "e1a197bbbcdf7fb2038992f2f4257dcfabeeed35"
    expected_tree = "25dc57adcb790cd767352ed048b3126b459394f0"
    product_blobs = {
      "exe/dan-mcp" => "d71575ba3f0f354fea46cbfa6d8266e1d1c850e6",
      "lib/dan/adapters/mcp.rb" => "f331f14b729516b741af1f18d87bb440c6636bb5",
      "experiments/upstream-compat/run_mcp_lane.sh" => "36c5456ae85373263abcf628bbc366999f5dc73e",
      ".github/workflows/upstream-compatibility.yml" => "7c012f92c00da5b3923479e77916a1d9a7433224"
    }

    assert_equal "dan.upstream-compat-outcome/v1", outcome.fetch("schema")
    assert_equal "PASS", outcome.fetch("result")
    assert_equal [true, false], [outcome.fetch("counts_as_new_pass"), metadata.key?("counts_as_new_pass")]
    assert_equal "optional-mcp", outcome.fetch("track")
    assert_equal "cruby-stdio", outcome.fetch("target")
    assert_equal "NOT RUN", outcome.fetch("native_mcp")
    assert_equal pin.fetch("commit"), outcome.fetch("upstream_sha")
    assert_equal pin.fetch("commit"), metadata.fetch("aot_mcp_pin")
    assert_equal "NOT RUN", metadata.fetch("native_mcp")
    assert_equal expected_commit, outcome.fetch("dan_commit")
    assert_equal expected_tree, outcome.fetch("dan_tree")
    assert_equal expected_commit, metadata.fetch("dan_commit")
    assert_equal expected_tree, metadata.fetch("dan_tree")
    assert_includes result_doc, expected_commit
    assert_includes result_doc, expected_tree
    assert_includes File.read(File.join(evidence, "mcp-lane.log")),
                    "PASS optional-mcp-cruby #{pin.fetch('commit')}"

    blob = lambda do |relpath|
      content = File.binread(File.join(ROOT, relpath))
      Digest::SHA1.hexdigest("blob #{content.bytesize}\0#{content}")
    end
    product_blobs.each do |relpath, expected_oid|
      assert_equal expected_oid, blob.call(relpath),
                   "#{relpath} drifted from the evidence-bound migrated source"
    end
  end

  def test_gem_smoke_and_full_suite_evidence_disclose_source_binding
    evidence = File.join(ROOT, "docs/results/2026-12-31-aot-mcp-migration")
    result_doc = File.read(File.join(ROOT, "docs/results/2026-12-31-aot-mcp-migration.md"))
    gem_log = File.read(File.join(evidence, "gem-smoke-4.1.0.log"))
    match = gem_log.match(/^source_commit=([0-9a-f]{40})$/)
    refute_nil match, "gem smoke log must record source_commit"
    gem_commit = match[1]
    assert_equal "96613effa6121e89a7cc4f5378505252b68f7474", gem_commit
    assert_includes result_doc, gem_commit
    assert_includes result_doc, "bound to the migrated commit"

    gem_smoke_blobs = {
      "exe/dan-mcp" => "d71575ba3f0f354fea46cbfa6d8266e1d1c850e6",
      "lib/dan/adapters/mcp.rb" => "f331f14b729516b741af1f18d87bb440c6636bb5",
    }
    gem_smoke_blobs.each do |relpath, expected_oid|
      content = File.binread(File.join(ROOT, relpath))
      assert_equal expected_oid, Digest::SHA1.hexdigest("blob #{content.bytesize}\0#{content}"),
                   "#{relpath} drifted from gem smoke source_commit 96613ef"
    end
    # dan.gemspec is version-specific release metadata legitimately extended
    # by release preparation (release-notes allowlist entry). The historical
    # gem smoke evidence remains bound to commit 96613ef (blob 11b2d5ab...);
    # the current gemspec must still ship the optional-MCP entry point and
    # adapter verified by that evidence.
    spec = Dir.chdir(ROOT) { Gem::Specification.load("dan.gemspec") }
    assert_equal %w[dan dan-mcp dan-selector], spec.executables.sort
    assert_includes spec.files, "exe/dan-mcp"
    assert_includes spec.files, "lib/dan/adapters/mcp.rb"
    assert_includes spec.files, "docs/mcp-v1.md"
    # smoke_distribution.py is release tooling legitimately extended by later
    # release-automation work (#95). The historical gem smoke evidence remains
    # bound to commit 96613ef (blob 8392aea...); the current tool must retain
    # the migrated optional-MCP contract exercised by that evidence.
    smoke_tool = File.read(File.join(ROOT, "experiments/release/smoke_distribution.py"))
    assert_includes smoke_tool, 'begin; require "aot_mcp"; exit 1; rescue LoadError; end; '
    assert_includes smoke_tool, 'b"optional dependency aot_mcp is not available"'
    assert_includes smoke_tool, 'b"ruby_mcp" not in r["stderr"]'
    assert_includes smoke_tool, "unrelated ruby_mcp not imported"


    syntax_log = File.read(File.join(evidence, "syntax.log"))
    assert_includes syntax_log,
                    "$ python3 -m py_compile experiments/release/smoke_distribution.py experiments/upstream-compat/upstream_compat.py"
    assert_includes syntax_log, "exit=0 output_bytes=0"
    assert_includes syntax_log,
                    "$ bash -n experiments/upstream-compat/run_mcp_lane.sh\nexit=0 output_bytes=0"
    assert_includes result_doc, "[syntax.log](2026-12-31-aot-mcp-migration/syntax.log)"
    refute_includes result_doc, "command output recorded in this result; no generated file committed"

    summaries = %w[full-3.4.13.log full-4.0.10.log full-4.1.0.log full-4.1.0-oracle.log].map do |name|
      log = File.read(File.join(evidence, name))
      assert_includes log, "AOT_MCP_LIB_SET=true", name
      assert_includes log, "skipped_status_lines:", name
      refute_includes log.lines.grep(/ = S$/).join, "TestMcpStdio", name
      match = log.match(/(\d+) runs, (\d+) assertions, 0 failures, 0 errors, 7 skips/)
      refute_nil match, "missing suite summary in #{name}"
      "#{match[1]} runs, #{match[2]} assertions"
    end
    assert_equal 1, summaries.uniq.length, "full-suite logs must agree on run/assertion counts"
    assert_equal [summaries.first], result_doc.gsub(/\s+/, " ").scan(/756 runs, \d+ assertions/).uniq
    assert !result_doc.include?("13606 assertions"), "stale assertion count remains in result doc"
    assert_includes result_doc, "three added provenance-guard/evidence tests"
  end

  def test_optional_mcp_lane_refuses_dirty_or_mismatched_source_checkout
    Dir.mktmpdir("dan-lane-provenance", "/tmp") do |dir|
      repo = File.join(dir, "repo")
      FileUtils.mkdir_p(repo)
      File.write(File.join(repo, "a.txt"), "a\n")
      _o, err, st = Open3.capture3("git", "-C", repo, "init", "-q")
      assert st.success?, err
      _o, err, st = Open3.capture3("git", "-C", repo, "add", "-A")
      assert st.success?, err
      _o, err, st = Open3.capture3("git", "-C", repo, "-c", "user.name=t",
                                   "-c", "user.email=t@example.invalid",
                                   "commit", "-q", "-m", "init")
      assert st.success?, err
      commit = Open3.capture3("git", "-C", repo, "rev-parse", "HEAD").first.strip
      tree = Open3.capture3("git", "-C", repo, "rev-parse", "HEAD^{tree}").first.strip

      mcp_args = lambda do |evidence, dan_commit, dan_tree|
        [RUN_MCP_LANE, "--toolbox", ROOT, "--repo", repo, "--ruby", "/bin/true",
         "--evidence-dir", evidence, "--dan-commit", dan_commit, "--dan-tree", dan_tree,
         "--ruby-matrix", "4.1.0", "--oracle", "4.1.0 --enable-frozen-string-literal"]
      end
      [["mcp", mcp_args]].each do |prefix, builder|
        [
          ["wrong commit", "f" * 40, tree, /dan-commit does not match/],
          ["wrong tree", commit, "e" * 40, /dan-tree does not match/]
        ].each_with_index do |(label, dan_commit, dan_tree, pattern), index|
          evidence = File.join(dir, "ev-#{prefix}-#{index}")
          args = builder.call(evidence, dan_commit, dan_tree)
          _out, stderr, status = Open3.capture3(*args)
          assert_equal 64, status.exitstatus, "#{label}: #{stderr}"
          assert_match pattern, stderr
          refute Dir.exist?(evidence), "#{label} must fail before writing evidence"
        end

        File.write(File.join(repo, "a.txt"), "dirty\n")
        evidence = File.join(dir, "ev-#{prefix}-dirty")
        args = builder.call(evidence, commit, tree)
        _out, stderr, status = Open3.capture3(*args)
        assert_equal 64, status.exitstatus, "dirty tree: #{stderr}"
        assert_match(/worktree must be clean/, stderr)
        refute Dir.exist?(evidence), "dirty tree must fail before writing evidence"
        File.write(File.join(repo, "a.txt"), "a\n")

        File.write(File.join(repo, "untracked.txt"), "untracked\n")
        evidence = File.join(dir, "ev-#{prefix}-untracked")
        args = builder.call(evidence, commit, tree)
        _out, stderr, status = Open3.capture3(*args)
        assert_equal 64, status.exitstatus, "untracked file: #{stderr}"
        assert_match(/worktree must be clean/, stderr)
        refute Dir.exist?(evidence), "untracked file must fail before writing evidence"
        FileUtils.rm(File.join(repo, "untracked.txt"))
      end
    end
  end

  def test_taisan_evidence_boundary_is_preserved_in_docs_and_workflow
    docs = File.read(DOCS)
    assert_includes docs, "deterministic local"
    assert_includes docs, "live launcher/admission"
    assert_includes docs, "NOT RUN"
    refute_includes workflow_text, "TAISAN_BIN"
    refute_includes workflow_text, "taisan-vps"
    assert_includes File.read(File.join(ROOT, "experiments/native-artifacts/run_matrix.sh")), "test/fixtures"
  end

  def test_failure_classification_and_log_sanitization_are_bounded
    Dir.mktmpdir("dan-up-log", "/tmp") do |dir|
      log = File.join(dir, "raw.log")
      File.write(log, "COMPILE-FAIL exe/dan\n")
      out, err, st = run_helper("classify", "--stage", "build-dan", "--exit-code", "1", "--log", log)
      assert st.success?, err
      doc = JSON.parse(out)
      assert_equal "upstream-compiler-or-dependency-regression", doc.fetch("class")
      assert_equal true, doc.fetch("pinned_baseline_required")
      assert_equal false, doc.fetch("automatic_upstream_comment")

      File.write(log, "contract mismatch\n")
      out, _err, st = run_helper("classify", "--stage", "run-cruby", "--exit-code", "1", "--log", log)
      assert st.success?
      assert_equal "dan-or-tooling-defect", JSON.parse(out).fetch("class")

      File.write(log, "curl: (6) Could not resolve host: rubygems.org\n")
      out, _err, st = run_helper("classify", "--stage", "build-spinel", "--exit-code", "21", "--log", log)
      assert st.success?
      assert_equal "runner-capacity-network-timeout", JSON.parse(out).fetch("class")

      out, _err, st = run_helper("classify", "--stage", "run-cruby", "--exit-code", "124",
                                 "--timed-out", "--log", log)
      assert st.success?
      assert_equal "runner-capacity-network-timeout", JSON.parse(out).fetch("class")

      out, _err, st = run_helper("classify", "--stage", "discovery", "--exit-code", "20")
      assert st.success?
      discovery = JSON.parse(out)
      assert_equal "upstream-discovery-failure", discovery.fetch("class")
      assert_equal false, discovery.fetch("pinned_baseline_required")

      File.write(log, "contract mismatch\n")
      out, _err, st = run_helper("classify", "--stage", "compare", "--exit-code", "1", "--log", log)
      assert st.success?
      assert_equal "upstream-compiler-or-dependency-regression", JSON.parse(out).fetch("class")

      File.write(log, "Connection reset by peer\n")
      out, _err, st = run_helper("classify", "--stage", "compare", "--exit-code", "1", "--log", log)
      assert st.success?
      assert_equal "runner-capacity-network-timeout", JSON.parse(out).fetch("class")

      out, _err, st = run_helper("classify", "--stage", "run-native", "--exit-code", "124",
                                 "--timed-out", "--log", log)
      assert st.success?
      assert_equal "runner-capacity-network-timeout", JSON.parse(out).fetch("class")

      File.write(log, "curl: (6) Could not resolve host: api.github.com\n")
      out, _err, st = run_helper("classify", "--stage", "run-cruby", "--exit-code", "1", "--log", log)
      assert st.success?
      assert_equal "runner-capacity-network-timeout", JSON.parse(out).fetch("class")

      File.write(log, "FAIL select: rc=1 expected=0\n")
      out, _err, st = run_helper("classify", "--stage", "run-native", "--exit-code", "1", "--log", log)
      assert st.success?
      assert_equal "upstream-compiler-or-dependency-regression", JSON.parse(out).fetch("class")

      out, _err, st = run_helper("classify", "--stage", "mcp-cruby", "--exit-code", "1", "--log", log)
      assert st.success?
      mcp_failure = JSON.parse(out)
      assert_equal "dan-or-tooling-defect", mcp_failure.fetch("class")
      assert_includes mcp_failure.fetch("summary"), "aot_mcp pin"
      refute_includes mcp_failure.fetch("summary"), "ruby-mcp pin"

      secret = "ghp_SECRETMARKER1234567890"
      raw = File.join(dir, "secret.log")
      outpath = File.join(dir, "sanitized.log")
      File.write(raw, "Authorization: Bearer #{secret}\nGITHUB_TOKEN=#{secret}\n" +
                      ("line with token #{secret} and noise\n" * 500))
      _o, err, st = run_helper("sanitize-log", "--input", raw, "--output", outpath,
                               "--max-bytes", "1024", env: { "GITHUB_TOKEN" => secret })
      assert st.success?, err
      sanitized = File.read(outpath)
      refute_includes sanitized, secret
      refute_includes sanitized, "SECRETMARKER"
      assert_includes sanitized, "[REDACTED]"
      assert_operator sanitized.bytesize, :<=, 1024
      assert_match(/truncated/, sanitized)
    end
  end

  def test_workflow_is_read_only_secure_and_sha_pinned
    perms = workflow.fetch("permissions")
    assert_equal %w[contents issues pull-requests], perms.keys.sort
    assert perms.values.all? { |value| value == "read" }, "all permissions must be read-only"
    refute_match(/\bwrite\b/, workflow_text.lines.grep(/permissions:|contents:|issues:|pull-requests:/).join)
    refute_includes workflow_text, "secrets."
    refute_includes workflow_text, "environment:"
    refute_includes workflow_text, "deploy"
    uses = run_steps.empty? ? [] : workflow["jobs"].values.flat_map { |j| j.fetch("steps", []) }.filter_map { |s| s["uses"] }
    refute_empty uses
    uses.each do |use|
      assert_match(/@[0-9a-f]{40}\z/, use, "action must be pinned to full commit SHA: #{use}")
    end
    run_steps.each do |step|
      refute_includes step.fetch("run"), "${{", "untrusted expression interpolation in run block"
    end
    scripts = [BUILD_SPINEL, RUN_LANE, RUN_MCP_LANE].map { |path| File.read(path) }.join("\n")
    [workflow_text, scripts].each do |text|
      refute_match(/\bgit\s+push\b/, text)
      refute_match(/\bgh\s+(pr|release|api\s+--method\s+POST)\b/, text)
      refute_match(/\bgit\s+commit\b/, text)
      refute_match(/--method\s+POST/i, text)
    end
    refute_match(/secrets\./, scripts)
    assert_includes workflow_text, "GITHUB_TOKEN: ${{ github.token }}"
    discover_run = jobs.fetch("discover").fetch("steps").find { |st| st["id"] == "resolve" }
    assert_equal "${{ github.token }}", discover_run.fetch("env").fetch("GITHUB_TOKEN")
    assert_includes File.read(HELPER), "Authorization"
    refute_includes File.read(HELPER), "print(token"
    assert_equal false, triggers.key?("push")
    assert_equal false, triggers.key?("pull_request")
    assert_includes File.read(HELPER), "method=\"GET\""
  end

  def test_outcomes_keep_skipped_and_not_run_distinct_from_pass
    Dir.mktmpdir("dan-up-outcome", "/tmp") do |dir|
      discovery = File.join(FIXTURES, "resolve-stable.json")
      shas = {
        "track" => "stable",
        "target" => "macos-arm64",
        "upstream_sha" => "4444444444444444444444444444444444444444",
        "dan_commit" => "a" * 40,
        "dan_tree" => "b" * 40,
        "ruby_matrix" => "3.4.13,4.0.10",
        "oracle" => "4.0.10 --enable-frozen-string-literal",
        "started_at" => "2026-12-30T00:00:00Z",
        "finished_at" => "2026-12-30T00:01:00Z"
      }
      dedup_out, _e, st = run_helper("dedup", *dedup_args)
      assert st.success?
      dedup_file = File.join(dir, "dedup.json")
      File.write(dedup_file, dedup_out)
      skipped_file = File.join(dir, "skipped.json")
      common = shas.flat_map { |k, v| ["--" + k.tr("_", "-"), v] }
      out, err, st = run_helper("outcome", "--output", skipped_file, "--result", "SKIPPED",
                                "--status-label", "SKIPPED-CURRENT-EVIDENCE",
                                "--dedup-json", dedup_file, *common)
      assert st.success?, err
      skipped = JSON.parse(File.read(skipped_file))
      assert_equal "SKIPPED", skipped.fetch("result")
      assert_equal false, skipped.fetch("counts_as_new_pass")
      assert_equal "NOT RUN", skipped.fetch("native_mcp")
      assert_equal "2026-12-29T12:00:00Z", skipped.fetch("last_verified_at")
      assert_equal "4444444444444444444444444444444444444444", skipped.fetch("last_verified_sha")

      pass_file = File.join(dir, "pass.json")
      metadata = File.join(dir, "metadata.json")
      File.write(metadata, JSON.generate({
        "compiler_source_sha" => "4444444444444444444444444444444444444444",
        "compiler" => {
          "commit" => "4444444444444444444444444444444444444444",
          "binary_sha256" => "b" * 64,
          "sha256" => "b" * 64,
          "version_output" => "spinel unreleased (44444444) [cc]"
        }
      }))
      _o, err, st = run_helper("outcome", "--output", pass_file, "--result", "PASS",
                               "--counts-as-new-pass", "--metadata", metadata,
                               "--compiler-sha", "4444444444444444444444444444444444444444",
                               *common)
      assert st.success?, err
      passed = JSON.parse(File.read(pass_file))
      assert_equal true, passed.fetch("counts_as_new_pass")
      assert_equal "4444444444444444444444444444444444444444", passed.fetch("compiler_sha")
      assert_equal "b" * 64, passed.fetch("compiler_binary_sha256")
      assert_equal "spinel unreleased (44444444) [cc]", passed.fetch("compiler_version")

      _o, err, st = run_helper("outcome", "--output", File.join(dir, "pass-no-count.json"),
                               "--result", "PASS", *common)
      assert_equal 2, st.exitstatus

      failure = File.join(dir, "failure.json")
      File.write(failure, JSON.generate({
        "stage" => "build-dan",
        "class" => "upstream-compiler-or-dependency-regression",
        "cause" => "dan-native-compile-failure",
        "summary" => "compile failed",
        "pinned_baseline_required" => true
      }))
      fail_file = File.join(dir, "fail.json")
      _o, err, st = run_helper("outcome", "--output", fail_file, "--result", "FAIL",
                               "--status-label", "FAIL", *common, "--failure-json", failure)
      assert st.success?, err
      failed = JSON.parse(File.read(fail_file))
      assert_equal "FAIL", failed.fetch("result")
      assert_equal false, failed.fetch("counts_as_new_pass")
      assert_equal "upstream-compiler-or-dependency-regression", failed.fetch("failure_class")

      rendered, err, st = run_helper("render-outcome", "--input", pass_file)
      assert st.success?, err
      assert_includes rendered, "Native MCP**: `NOT RUN`"
      assert_includes rendered, "Compiler source SHA**: `4444444444444444444444444444444444444444`"
      assert_includes rendered, "Compiler binary SHA256**: `#{"b" * 64}`"

    end

    upload_steps = jobs.values.flat_map { |j| j.fetch("steps", []) }
                     .select { |s| s["uses"].to_s.include?("upload-artifact") }
    refute_empty upload_steps
    upload_steps.each do |step|
      assert_equal 14, step.fetch("with").fetch("retention-days")
    end
  end

  def test_docs_describe_schedule_surfaces_repro_retention_and_gap_policy
    docs = File.read(DOCS)
    [
      "23 5 * * *", "47 6 * * 1", "workflow_dispatch",
      "macos-arm64", "linux-x86_64", "OpenSSL 3",
      "build_spinel.sh", "build_artifacts.sh", "run_matrix.sh",
      "compare_legs.sh", "verify_release.rb",
      "older than 14 days", "retained 14 days", "bounded",
      "last known verified", "Last known verified upstream revision",
      "no continuous compatibility guarantee during unverified gaps",
      "skipped", "NOT RUN", "failure classification", "upstream issue",
      "aot_mcp#105", "read-only", "SHA-pinned actions", "ephemeral"
    ].each do |phrase|
      assert_includes docs.downcase, phrase.downcase, "docs missing: #{phrase}"
    end
  end

  def test_pin_promotion_is_manual_and_separated_in_docs_and_state
    docs = File.read(DOCS)
    ["PASS", "maintainer review", "full native distribution", "separate"].each do |phrase|
      assert_includes docs, phrase
    end
    assert_includes docs, "no automatic merges, tags, releases or publication"
    assert_includes docs, "compiler-pin changes separate from aot_mcp"
    assert_includes docs, "CRuby"
    refute_match(/auto[- ]merge\s*:/i, workflow_text)

    state = JSON.parse(File.read(STATE))
    assert_equal "dan.upstream-compatibility-state/v1", state.fetch("schema")
    assert_equal "read-only-consumed-by-advisory-workflow", state.fetch("mode")
    toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
    known = state.fetch("last_known_verified")
    assert_equal toolchain.dig("spinel", "tag"), known.fetch("spinel_tag")
    assert_equal toolchain.dig("spinel", "commit"), known.fetch("spinel_commit")
    assert_equal "PARTIAL", state.dig("upstream_master", "result")
    assert_equal "PASS", state.dig("upstream_stable", "result")
    assert_equal "2026.12.22.1", state.dig("upstream_stable", "last_verified_tag")
    assert_equal "955e161b4b8b7ddd0b366c81505caae6a6588631",
                 state.dig("upstream_stable", "last_verified_sha")
    evidence = state.fetch("evidence")
    assert_equal 2, evidence.length
    assert_equal %w[linux-x86_64 macos-arm64], evidence.map { |e| e.dig("tuple", "target") }.sort
    evidence.each do |entry|
      assert_equal "PASS", entry.fetch("result")
      tuple = entry.fetch("tuple")
      assert_equal "955e161b4b8b7ddd0b366c81505caae6a6588631", tuple.fetch("upstream_sha")
      assert_equal "2026.12.22.1", tuple.fetch("upstream_tag")
      assert_equal "28534d0602285aa6ed21b18f57ea18fcf2bca63b", tuple.fetch("dan_commit")
      assert_equal "a40f807fe17d29359d7b89fb6e885e7962cc197a", tuple.fetch("dan_tree")
      assert_equal "b2694a5c0dbcc9ecff23adb11e3e80a41bf62f18ea058e00b71e9aabf5af5729",
                   tuple.fetch("toolchain_sha256")
      assert_equal %w[3.4.13 4.0.10 4.1.0], tuple.fetch("ruby_matrix").sort
      assert_equal "4.1.0 --enable-frozen-string-literal", tuple.fetch("oracle")
      assert_equal "https://github.com/ttbc-dev/dan/actions/runs/52701972895",
                   entry.fetch("run_url")
      assert_match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/, entry.fetch("verified_at"))
    end
    result_doc = File.read(File.join(ROOT, "docs/results/2026-12-30-upstream-compatibility-first-hosted.md"))
    ["52697653503", "52697645586", "52697823288", "52701972895", "52701981465",
     "upstream-discovery-failure", "fallback_to_pinned=false", "NOT RUN",
     "SKIPPED-CURRENT-EVIDENCE"].each do |expected|
      assert_includes result_doc, expected
    end
    refute_includes workflow_text, "upstream-compatibility.json\""
    refute_includes workflow_text, "git add"
    assert_includes File.read(HELPER), "fallback_to_committed_pin\": False"
  end
end
