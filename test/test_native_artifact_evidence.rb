# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "digest"
require "open3"
require "tmpdir"
require "fileutils"

# INV-004/INV-005/INV-006/INV-007: the recorded native artifact release
# evidence binds exact hashes, pins, OS/arch, commands, logs and honest
# review/NOT RUN states to every executed leg.
class TestNativeArtifactEvidence < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  PIN_PATH = File.join(ROOT, "docs/pins/native-artifacts.json")
  RESULTS_PATH = File.join(ROOT, "docs/results/2026-12-26-native-artifacts.md")
  EVIDENCE_ROOT = File.join(ROOT, "docs/results/2026-12-26-native-artifacts")

  def pin
    @pin ||= JSON.parse(File.read(PIN_PATH))
  end

  def manifest_lines(relpath)
    path = File.join(ROOT, relpath)
    assert File.file?(path), "missing evidence file: #{relpath}"
    File.readlines(path, chomp: true).reject(&:empty?)
  end

  def test_github_smoke_redacts_token_in_failure_detail
    require File.expand_path("../experiments/native-artifacts/github_smoke_support.rb", __dir__)
    token = "ghp_secret_marker_123"
    detail = "transport failed with Authorization: Bearer #{token} and #{token}"
    safe = NativeArtifactSmoke.sanitize_failure_detail(detail, token)
    refute_includes safe, token
    assert_includes safe, "[REDACTED]"
    assert_equal "", NativeArtifactSmoke.sanitize_failure_detail(nil, token)
  end

  def test_run_matrix_rejects_unsafe_stage_and_outdir
    script = File.expand_path("../experiments/native-artifacts/run_matrix.sh", __dir__)
    [
      ["--stage", "", "--outdir", "/tmp/dan-test-out"],
      ["--stage", "/", "--outdir", "/tmp/dan-test-out"],
      ["--stage", "/tmp/dan-test-stage", "--outdir", ""],
      ["--stage", "/tmp/dan-test-stage", "--outdir", "/"],
      ["--stage", "/tmp/dan-test-stage/..", "--outdir", "/tmp/dan-test-out"],
      ["--stage", "/tmp/./dan-test-stage", "--outdir", "/tmp/dan-test-out"],
      ["--stage", "/tmp/dan-test-stage/./sub", "--outdir", "/tmp/dan-test-out"],
      ["--stage", "/tmp/dan-test-stage", "--outdir", "/tmp/dan-test-out/./sub"]
    ].each do |extra_args|
      _out, err, status = Open3.capture3(
        script, "--leg", "cruby40", "--ruby", "/bin/true", "--github", *extra_args
      )
      assert_equal 64, status.exitstatus, "expected 64 for #{extra_args.inspect}: #{err}"
      assert_match(/(?:usage:|--(?:stage|outdir) must (?:be|not))/, err,
                   "path validation must reject #{extra_args.inspect}: #{err}")
    end
  end

  # Shadow review M02/M25/M26: symlinked ancestors, repository overlap,
  # unknown legs, mode mismatch and a missing --github are rejected.
  def test_run_matrix_rejects_symlink_ancestor_repo_overlap_and_invalid_leg
    script = File.expand_path("../experiments/native-artifacts/run_matrix.sh", __dir__)
    Dir.mktmpdir("dan-matrix-args", "/tmp") do |dir|
      real = File.join(dir, "real")
      FileUtils.mkdir_p(real)
      File.symlink(real, File.join(dir, "link"))
      outdir = File.join(dir, "out")

      _o, err, st = Open3.capture3(
        script, "--leg", "cruby40", "--ruby", "/bin/true", "--github",
        "--stage", File.join(dir, "link", "stage"), "--outdir", outdir
      )
      assert_equal 64, st.exitstatus, "symlink ancestor must fail: #{err}"

      repo = File.join(dir, "repo")
      FileUtils.mkdir_p(File.join(repo, "experiments/native-artifacts"))
      FileUtils.cp(
        File.expand_path("../experiments/native-artifacts/source_provenance.sh", __dir__),
        File.join(repo, "experiments/native-artifacts/source_provenance.sh")
      )
      _o, err, st = Open3.capture3(
        script, "--leg", "cruby40", "--ruby", "/bin/true", "--github",
        "--repo", repo, "--stage", dir, "--outdir", outdir
      )
      assert_equal 64, st.exitstatus, "stage containing the repo must fail: #{err}"

      stage = File.join(dir, "stage")
      _o, err, st = Open3.capture3(
        script, "--leg", "unknown-leg", "--ruby", "/bin/true", "--github",
        "--stage", stage, "--outdir", outdir
      )
      assert_equal 64, st.exitstatus, "unknown leg must fail: #{err}"

      _o, err, st = Open3.capture3(
        script, "--leg", "native-macos-arm64", "--ruby", "/bin/true", "--github",
        "--stage", stage, "--outdir", outdir
      )
      assert_equal 64, st.exitstatus, "leg/mode mismatch must fail: #{err}"

      _o, err, st = Open3.capture3(
        script, "--leg", "cruby40", "--ruby", "/bin/true",
        "--stage", stage, "--outdir", outdir
      )
      assert_equal 64, st.exitstatus, "missing --github must fail: #{err}"
    end
  end

  # Shadow review M02: build_artifacts rejects symlinked output paths too.
  def test_build_artifacts_rejects_symlink_outdir
    script = File.expand_path("../experiments/native-artifacts/build_artifacts.sh", __dir__)
    Dir.mktmpdir("dan-build-symlink", "/tmp") do |dir|
      real = File.join(dir, "real")
      FileUtils.mkdir_p(real)
      link = File.join(dir, "link")
      File.symlink(real, link)
      _o, err, st = Open3.capture3(script, "--spinel", "/bin/true", "--outdir", link)
      assert_equal 64, st.exitstatus, "symlink outdir must fail: #{err}"
      _o, err, st = Open3.capture3(script, "--spinel", "/bin/true", "--outdir", File.join(link, "out"))
      assert_equal 64, st.exitstatus, "symlink ancestor outdir must fail: #{err}"
    end
  end

  # Shadow review M03/M29: native legs require the complete packaged
  # schemas/ set and every contracted artifact (including github-smoke).
  def test_run_matrix_requires_native_schemas_and_all_artifacts
    script = File.expand_path("../experiments/native-artifacts/run_matrix.sh", __dir__)
    Dir.mktmpdir("dan-native-bundle", "/tmp") do |dir|
      native = File.join(dir, "native")
      FileUtils.mkdir_p(File.join(native, "rules"))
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
      toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
      File.write(File.join(native, "spinel-sha256.txt"),
                 toolchain.dig("spinel", "binary_sha256", "macos-arm64") + "\n")
      outdir = File.join(dir, "out")
      stage = File.join(dir, "stage")
      run = lambda do
        Open3.capture3(
          script, "--leg", "native-macos-arm64", "--native-dir", native,
          "--repo", ROOT, "--stage", stage, "--outdir", outdir, "--github",
          stdin_data: "token\n"
        )
      end
      _o, err, st = run.call
      assert_equal 69, st.exitstatus, "missing schemas/ must fail: #{err}"

      FileUtils.mkdir_p(File.join(native, "schemas"))
      Dir[File.join(ROOT, "schemas", "*.json")].each do |src|
        FileUtils.cp(src, File.join(native, "schemas"))
      end
      FileUtils.rm(File.join(native, "schemas", File.basename(Dir[File.join(ROOT, "schemas", "*.json")].first)))
      _o, err, st = run.call
      assert_equal 69, st.exitstatus, "partial schemas/ must fail: #{err}"

      Dir[File.join(ROOT, "schemas", "*.json")].each do |src|
        FileUtils.cp(src, File.join(native, "schemas"))
      end
      FileUtils.rm(File.join(native, "github-smoke"))
      _o, err, st = run.call
      assert_equal 69, st.exitstatus, "missing github-smoke artifact must fail: #{err}"
    end
  end

  # Shadow review M01: a non-git tree under an ancestor git work tree is
  # not treated as git-managed provenance.
  def test_source_provenance_requires_exact_git_toplevel
    Dir.mktmpdir("dan-prov-ancestor", "/tmp") do |dir|
      outer = File.join(dir, "outer")
      inner = File.join(outer, "synced")
      %w[lib exe schemas test/fixtures test experiments/native-artifacts docs .github/workflows].each do |d|
        FileUtils.mkdir_p(File.join(inner, d))
      end
      File.write(File.join(inner, "lib/base.rb"), "class Base; end\n")
      File.write(File.join(inner, "exe/dan"), "#!/usr/bin/env ruby\n")
      File.write(File.join(inner, "schemas/x.json"), "{}\n")
      File.write(File.join(inner, "test/fixtures/f.json"), "{}\n")
      File.write(File.join(inner, "test/test_one.rb"), "# test\n")
      File.write(File.join(inner, "experiments/native-artifacts/helper.sh"), "#!/bin/sh\n")
      File.write(File.join(inner, "docs/dan.config.example.yaml"), "schema: dan.config/v1\n")
      File.write(File.join(inner, "toolchain.json"), "{}\n")
      File.write(File.join(inner, "Rakefile"), "# rakefile\n")
      File.write(File.join(inner, "Gemfile"), "# gemfile\n")
      File.write(File.join(inner, "dan.gemspec"), "# gemspec\n")
      File.write(File.join(inner, ".github/workflows/ci.yml"), "name: CI\n")
      _o, err, st = Open3.capture3("git", "-C", outer, "init", "-q")
      assert st.success?, err
      _o, err, st = Open3.capture3("git", "-C", outer, "add", "-A")
      assert st.success?, err
      _o, err, st = Open3.capture3(
        "git", "-C", outer, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
        "commit", "-q", "-m", "base"
      )
      assert st.success?, err

      run = lambda do |env, out|
        Open3.capture3(
          env, "bash", "-c", 'set -e; . "$1"; write_source_provenance "$2" "$3"',
          "_", source_provenance_script, inner, File.join(dir, out)
        )
      end
      _o, _e, st = run.call({ "SOURCE_COMMIT" => nil, "SOURCE_DIRTY" => nil }, "implicit")
      refute st.success?, "non-git subtree under an ancestor work tree must not record the outer repo"

      _o, err, st = run.call({ "SOURCE_COMMIT" => "b" * 40, "SOURCE_DIRTY" => "0" }, "explicit")
      assert st.success?, err
      assert_equal "b" * 40, File.read(File.join(dir, "explicit/source-commit.txt")).strip
    end
  end

  # Shadow review M04/M27: the manifest has unique entries and a digest
  # failure in the hashing tool aborts instead of recording a partial manifest.
  def test_source_manifest_unique_and_hashing_failure_aborts
    Dir.mktmpdir("dan-prov-manifest", "/tmp") do |dir|
      repo = File.join(dir, "repo")
      %w[lib exe schemas test/fixtures test experiments/native-artifacts docs .github/workflows].each do |d|
        FileUtils.mkdir_p(File.join(repo, d))
      end
      File.write(File.join(repo, "lib/base.rb"), "class Base; end\n")
      File.write(File.join(repo, "exe/dan"), "#!/usr/bin/env ruby\n")
      File.write(File.join(repo, "schemas/x.json"), "{}\n")
      File.write(File.join(repo, "test/fixtures/helper.rb"), "# fixture ruby\n")
      File.write(File.join(repo, "test/test_one.rb"), "# test\n")
      File.write(File.join(repo, "experiments/native-artifacts/helper.sh"), "#!/bin/sh\n")
      File.write(File.join(repo, "docs/dan.config.example.yaml"), "schema: dan.config/v1\n")
      File.write(File.join(repo, "toolchain.json"), "{}\n")
      File.write(File.join(repo, "Rakefile"), "# rakefile\n")
      File.write(File.join(repo, "Gemfile"), "# gemfile\n")
      File.write(File.join(repo, "dan.gemspec"), "# gemspec\n")
      File.write(File.join(repo, ".github/workflows/ci.yml"), "name: CI\n")
      # This minimal tree omits experiments/github-api; source_manifest_paths
      # must skip that optional directory cleanly even under build_artifacts'
      # set -euo pipefail shell.
      out_lines, err, st = Open3.capture3(
        "bash", "-c", 'set -euo pipefail; . "$1"; source_manifest_paths "$2"',
        "_", source_provenance_script, repo
      )
      assert st.success?, err
      refute_match(/find: .*experiments\/github-api/, err)
      refute_includes err, "experiments/github-api"
      entries = out_lines.lines(chomp: true)
      assert_equal entries.uniq, entries, "manifest paths must be unique"
      assert_equal 1, entries.grep(%r{\Atest/fixtures/helper\.rb\z}).length,
                   "fixture ruby file must appear once"

      fakebin = File.join(dir, "bin")
      FileUtils.mkdir_p(fakebin)
      %w[sha256sum shasum].each do |tool|
        path = File.join(fakebin, tool)
        File.write(path, "#!/bin/sh\nexit 1\n")
        File.chmod(0o755, path)
      end
      out = File.join(dir, "out")
      env = {
        "PATH" => "#{fakebin}:#{ENV.fetch('PATH', '')}",
        "SOURCE_COMMIT" => "c" * 40, "SOURCE_DIRTY" => "0"
      }
      _o, _e, st = Open3.capture3(
        env, "bash", "-c", 'set -e; . "$1"; write_source_provenance "$2" "$3"',
        "_", source_provenance_script, repo, out
      )
      refute st.success?, "hashing failure must abort provenance"
      refute File.file?(File.join(out, "source-manifest.sha256")),
             "digest must not be recorded on hashing failure"
    end
  end

  def test_compare_legs_fails_when_base_missing_or_empty
    script = File.expand_path("../experiments/native-artifacts/compare_legs.sh", __dir__)
    Dir.mktmpdir("dan-compare") do |dir|
      _out, err, status = Open3.capture3(script, dir, "missing-base", "other")
      refute status.success?, "missing base must fail: #{err}"
      FileUtils.mkdir_p(File.join(dir, "empty-base"))
      FileUtils.mkdir_p(File.join(dir, "other"))
      _out, err, status = Open3.capture3(script, dir, "empty-base", "other")
      refute status.success?, "empty base must fail: #{err}"
    end
  end

  def test_compare_legs_detects_stderr_rc_and_file_set_differences
    script = File.expand_path("../experiments/native-artifacts/compare_legs.sh", __dir__)
    Dir.mktmpdir("dan-compare-diff") do |dir|
      %w[base other].each do |leg|
        d = File.join(dir, leg)
        FileUtils.mkdir_p(d)
        File.write(File.join(d, "a.stdout"), "{}\n")
        File.write(File.join(d, "a.stderr"), "diag\n")
        File.write(File.join(d, "a.rc"), "65\n")
        File.write(File.join(d, "github-smoke.json"), "{}\n")
      end
      _out, err, status = Open3.capture3(script, dir, "base", "other")
      assert status.success?, err

      File.write(File.join(dir, "other/a.stderr"), "changed\n")
      _out, _err, status = Open3.capture3(script, dir, "base", "other")
      refute status.success?, "stderr difference must fail"

      File.write(File.join(dir, "other/a.stderr"), "diag\n")
      File.write(File.join(dir, "other/extra.stdout"), "extra\n")
      _out, _err, status = Open3.capture3(script, dir, "base", "other")
      refute status.success?, "extra leg file must fail"
    end
  end

  def test_native_artifact_evidence_records_hash_pins_and_honest_status
    assert_equal "dan.native-artifacts-evidence/v1", pin.fetch("schema")
    assert_equal 20, pin.fetch("issue")
    assert File.file?(RESULTS_PATH), "results document missing"

    toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
    historical_toolchain = File.join(ROOT, "docs/pins/toolchain-v0.1.0.json")
    assert_equal toolchain.dig("spinel", "tag"), pin.dig("pins", "spinel", "tag")
    assert_equal toolchain.dig("spinel", "commit"), pin.dig("pins", "spinel", "commit")
    assert_equal Digest::SHA256.file(historical_toolchain).hexdigest,
                 pin.dig("toolchain_manifest", "sha256")
    assert_equal toolchain.dig("spinel", "status"), "verified"
    assert_match(/\A[0-9a-f]{40}\z/, pin.fetch("source_commit"))

    expected_artifacts = %w[dan dan-selector github-smoke rules/echo_rule rules/crash_rule
                            rules/malformed_rule rules/hang_rule rules/stubborn_rule].sort
    targets = pin.fetch("targets")
    assert_equal %w[linux-x86_64 macos-arm64], targets.keys.sort
    targets.each do |target, entry|
      assert_equal expected_artifacts, entry.fetch("artifacts").keys.sort, target
      lines = manifest_lines(entry.fetch("artifact_manifest"))
      entry.fetch("artifacts").each do |name, sha|
        assert_match(/\A[0-9a-f]{64}\z/, sha, "#{target}/#{name}")
        line = lines.find do |l|
          path = l.split(/\s+/).last
          path == name || path.end_with?("/#{name}")
        end
        refute_nil line, "#{target}/#{name} missing from artifact manifest"
        assert_equal sha, line.split(/\s+/).first, "#{target}/#{name} hash mismatch"
      end
      assert_equal lines.sort, manifest_lines(entry.fetch("leg_artifact_manifest")).sort,
                   "#{target} leg manifest must bind the same artifact set"
      lib_manifest = manifest_lines(entry.fetch("dynamic_library_manifest"))
      refute_empty lib_manifest
      entry.fetch("dynamic_libraries").each do |lib|
        assert lib_manifest.any? { |l| l.include?(lib) }, "missing dynamic library #{lib} in #{target}"
      end
      refute_empty entry.fetch("dynamic_library_policy").strip
      refute_empty entry.fetch("packaging").strip
    end

    legs = pin.fetch("legs")
    assert_equal %w[cruby3413 cruby40 native-linux-x86_64 native-macos-arm64 oracle],
                 legs.map { |l| l.fetch("name") }.sort
    legs.each do |leg|
      assert_equal "PASS", leg.fetch("result"), leg.fetch("name")
      refute_empty leg.fetch("command").strip
      refute_empty leg.fetch("os_arch").strip
      refute_empty leg.fetch("runtime").strip
      refute_empty leg.fetch("review_state").strip
      log_path = File.join(ROOT, leg.fetch("log"))
      assert File.file?(log_path), "missing leg log: #{leg["log"]}"
      log = File.read(log_path)
      assert_includes log, "exit=0", "leg log does not record PASS exit: #{leg['name']}"
      if leg.fetch("kind") == "native"
        target = targets.fetch(leg.fetch("target"))
        assert_equal target.fetch("artifacts"), leg.fetch("artifact_sha256")
        lines = manifest_lines(leg.fetch("artifact_sha256_file"))
        leg.fetch("artifact_sha256").each do |name, sha|
          assert(lines.any? { |l| l.start_with?(sha) && (l.end_with?(" #{name}") || l.end_with?("/#{name}")) },
                 "leg #{leg['name']} does not bind #{name}=#{sha}")
        end
        assert leg.fetch("command").include?("--native-dir")
        assert log.include?("mode=native")
      else
        assert_match(/\A[0-9a-f]{64}\z/, leg.fetch("runtime_sha256"))
        line = manifest_lines(leg.fetch("runtime_sha256_file")).first
        assert_equal leg.fetch("runtime_sha256"), line.split(/\s+/).first
        assert log.include?("mode=cruby")
      end
    end

    not_run = pin.fetch("not_run")
    refute_empty not_run
    not_run.each do |item|
      assert_equal "NOT RUN", item.fetch("result")
      refute_empty item.fetch("reason").strip
    end
  end

  # v0.1.0's historical toolchain manifest is preserved (never rewritten when
  # Ruby support policy changes on main). Its recorded SHA256 in the issue #20
  # pin and the v0.1.0 release pin must match the committed historical snapshot
  # and, when the recorded source commit is present, the blob at that commit.
  def test_historical_toolchain_manifest_hash_matches_v0_1_0_pin
    historical_path = File.join(ROOT, "docs/pins/toolchain-v0.1.0.json")
    assert File.file?(historical_path), "missing historical toolchain snapshot"
    historical = JSON.parse(File.read(historical_path))
    assert_equal "dan.toolchain/v1", historical.fetch("schema")
    assert_equal "4.0.10", historical.dig("ruby", "development", "version")
    assert_equal "4.0.10", historical.dig("ruby", "oracle", "version")
    assert_equal %w[3.4.13 4.0.10],
                 historical.dig("ruby", "compatibility_matrix").map { |e| e.fetch("version") }
    assert_equal pin.dig("toolchain_manifest", "sha256"),
                 Digest::SHA256.file(historical_path).hexdigest

    recorded_commit = pin.fetch("source_commit")
    if system("git", "-C", ROOT, "cat-file", "-e", "#{recorded_commit}^{commit}",
              out: File::NULL, err: File::NULL)
      blob, err, status = Open3.capture3("git", "-C", ROOT, "show", "#{recorded_commit}:toolchain.json")
      assert status.success?, "git show toolchain.json failed: #{err}"
      assert_equal blob, File.read(historical_path),
                   "historical toolchain snapshot differs from the recorded source commit"
    end

    release_pin = JSON.parse(File.read(File.join(ROOT, "docs/pins/release-v0.1.0.json")))
    assert_equal Digest::SHA256.file(historical_path).hexdigest,
                 release_pin.dig("toolchain", "sha256"),
                 "v0.1.0 release pin toolchain hash must bind the historical manifest"

    current = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
    assert_equal historical.fetch("spinel"), current.fetch("spinel"),
                 "Spinel pin changed while migrating CRuby support"
    assert_equal "3.4", current.dig("ruby", "minimum_series")
    assert_includes current.dig("ruby", "compatibility_matrix").map { |e| e.fetch("version") }, "4.1.0"
  end

  def source_provenance_script
    File.join(ROOT, "experiments/native-artifacts/source_provenance.sh")
  end

  def computed_provenance(dir, repo = ROOT,
                          env: { "SOURCE_COMMIT" => nil, "SOURCE_DIRTY" => nil },
                          script: source_provenance_script)
    _out, err, status = Open3.capture3(
      env,
      "bash", "-c",
      'set -e; . "$1"; write_source_provenance "$2" "$3"',
      "_", script, repo, dir
    )
    assert status.success?, "provenance helper failed: #{err}"
    {
      manifest: File.read(File.join(dir, "source-manifest.txt")),
      digest: File.read(File.join(dir, "source-manifest.sha256")).strip,
      commit: File.read(File.join(dir, "source-commit.txt")).strip,
      dirty: File.read(File.join(dir, "source-dirty.txt")).strip
    }
  end

  # Shadow review FIND (data): committed native-artifact provenance must bind
  # the exact tree at the recorded source_commit/source_dirty capture. A later
  # test-only change must not rewrite the historical manifest/digest/logs to a
  # current tree that never existed at the declared commit.
  def test_evidence_source_provenance_matches_recorded_source_tree
    assert_match(/\A[0-9a-f]{40}\z/, pin.fetch("source_commit"))
    assert_includes [0, 1], pin.fetch("source_dirty")

    manifest_rel = pin.dig("source_manifest", "path")
    digest_rel = pin.dig("source_manifest", "sha256_file")
    commit_rel = pin.dig("source_manifest", "commit_file")
    dirty_rel = pin.dig("source_manifest", "dirty_file")
    committed_manifest = File.read(File.join(ROOT, manifest_rel))
    committed_digest = File.read(File.join(ROOT, digest_rel)).strip
    assert_equal Digest::SHA256.hexdigest(committed_manifest), committed_digest
    assert_equal committed_digest, pin.dig("source_manifest", "sha256")
    assert_equal pin.fetch("source_commit"), File.read(File.join(ROOT, commit_rel)).strip
    assert_equal pin.fetch("source_dirty").to_s, File.read(File.join(ROOT, dirty_rel)).strip

    recorded_commit = pin.fetch("source_commit")
    assert_match(/\A[0-9a-f]{40}\z/, recorded_commit)
    # Shallow CI checkouts contain only the checked-out head commit, so the
    # recorded commit object may be absent. When present, verify the committed
    # manifest equals the source tree exported from that exact commit.
    object_present = system(
      "git", "-C", ROOT, "cat-file", "-e", "#{recorded_commit}^{commit}",
      out: File::NULL, err: File::NULL
    )
    if object_present
      ancestor = system(
        "git", "-C", ROOT, "merge-base", "--is-ancestor", recorded_commit, "HEAD",
        out: File::NULL, err: File::NULL
      )
      head = Open3.capture3("git", "-C", ROOT, "rev-parse", "HEAD").first.strip
      assert(ancestor || recorded_commit == head,
             "recorded source_commit must be HEAD or an ancestor of HEAD")

      Dir.mktmpdir("dan-recorded-tree", "/tmp") do |dir|
        tree = File.join(dir, "tree")
        FileUtils.mkdir_p(tree)
        _out, err, status = Open3.capture3(
          "bash", "-c", 'git -C "$1" archive "$2" | tar -x -C "$3"',
          "_", ROOT, recorded_commit, tree
        )
        assert status.success?, "git archive of recorded source_commit failed: #{err}"
        computed = computed_provenance(
          File.join(dir, "computed"), tree,
          env: {
            "SOURCE_COMMIT" => recorded_commit,
            "SOURCE_DIRTY" => pin.fetch("source_dirty").to_s
          },
          script: File.join(tree, "experiments/native-artifacts/source_provenance.sh")
        )
        assert_equal committed_manifest, computed[:manifest],
                     "committed manifest must match the tree at source_commit"
        assert_equal committed_digest, computed[:digest]
        assert_equal recorded_commit, computed[:commit]
        assert_equal pin.fetch("source_dirty").to_s, computed[:dirty]
      end
    else
      # Without the recorded commit object, at least bind a clean capture to
      # the current tree when it names HEAD.
      Dir.mktmpdir("dan-provenance", "/tmp") do |dir|
        current = computed_provenance(dir)
        if recorded_commit == current[:commit] && pin.fetch("source_dirty").to_s == current[:dirty]
          assert_equal committed_manifest, current[:manifest]
        end
      end
    end

    targets = pin.fetch("targets")
    targets.each do |target, entry|
      assert_equal pin.fetch("source_commit"), entry.fetch("source_commit"), target
      assert_equal pin.fetch("source_dirty"), entry.fetch("source_dirty"), target
      assert_equal committed_digest, entry.fetch("source_manifest_sha256"), target
      recorded_dir = File.dirname(entry.fetch("artifact_manifest"))
      assert_equal committed_digest,
                   File.read(File.join(ROOT, recorded_dir, "source-manifest.sha256")).strip,
                   target
      assert_equal committed_manifest,
                   File.read(File.join(ROOT, recorded_dir, "source-manifest.txt")),
                   target
    end

    pin.fetch("legs").each do |leg|
      log_rel = leg.fetch("log")
      log = File.read(File.join(ROOT, log_rel))
      assert_includes log, "source_commit=#{pin.fetch('source_commit')}", leg.fetch("name")
      assert_includes log, "source_dirty=#{pin.fetch('source_dirty')}", leg.fetch("name")
      assert_includes log, "source_manifest_sha256=#{committed_digest}", leg.fetch("name")
      refute_includes log, "source_manifest_note",
                      "#{leg.fetch('name')}: run_matrix.sh never emits source_manifest_note"
      assert_equal pin.fetch("source_commit"), leg.fetch("source_commit"), leg.fetch("name")
      assert_equal pin.fetch("source_dirty"), leg.fetch("source_dirty"), leg.fetch("name")
      assert_equal committed_digest, leg.fetch("source_manifest_sha256"), leg.fetch("name")
      recorded_dir = File.dirname(log_rel)
      assert_equal committed_digest,
                   File.read(File.join(ROOT, recorded_dir, "source-manifest.sha256")).strip,
                   leg.fetch("name")
      assert_equal committed_manifest,
                   File.read(File.join(ROOT, recorded_dir, "source-manifest.txt")),
                   leg.fetch("name")
    end
  end

  # Shadow review FIND (data/docs): documented native-artifact provenance must
  # cite the historical manifest digest bound to the recorded tree and must
  # not reintroduce a refreshed current-tree digest (test/experiment-only
  # changes in issues #59/#62 postdate the capture without rewriting it).
  def test_release_evidence_docs_cite_historical_manifest_digest
    historical = pin.dig("source_manifest", "sha256")
    [
      RESULTS_PATH,
      File.join(ROOT, "docs/results/2026-12-26-v0.1-release-evidence.md"),
      File.join(ROOT, "docs/release-v0.1.md")
    ].each do |path|
      doc = File.read(path)
      assert_includes doc, historical, "#{path}: missing historical manifest digest"
      refute_includes doc, "703aa96d", "#{path}: stale refreshed current-tree digest"
      refute_includes doc, "08b2a894", "#{path}: stale intermediate manifest digest"
    end
    refute_includes File.read(RESULTS_PATH), "refreshed only the top-level",
                    "historical manifest must not be described as refreshed"
  end

  # Build harness must write commit, dirty marker and content manifest and
  # refuse destructive output paths (empty/root/outside /tmp).
  def test_build_artifacts_records_provenance_and_rejects_unsafe_outdir
    script = File.expand_path("../experiments/native-artifacts/build_artifacts.sh", __dir__)
    _out, _err, status = Open3.capture3(script, "--spinel", "/bin/true", "--outdir", "/")
    assert_equal 64, status.exitstatus

    Dir.mktmpdir("dan-build-provenance", "/tmp") do |dir|
      fake = File.join(dir, "fake-spinel")
      File.write(fake, <<~SH)
        #!/bin/sh
        if [ "${1:-}" = "--version" ]; then
          echo "spinel 2026.11.29 (355f03cb) [fake clang 1.0 (cc)]"
          exit 0
        fi
        out=""
        prev=""
        for arg in "$@"; do
          if [ "$prev" = "-o" ]; then out=$arg; fi
          prev=$arg
        done
        [ -n "$out" ] || exit 1
        printf '#!/bin/sh\nexit 0\n' > "$out"
        chmod +x "$out"
        exit 0
      SH
      File.chmod(0o755, fake)

      repo = File.join(dir, "repo")
      FileUtils.mkdir_p(repo)
      %w[lib exe schemas test experiments .github].each do |d|
        src = File.join(ROOT, d)
        next unless File.exist?(src)
        FileUtils.cp_r(src, File.join(repo, d))
      end
      %w[Rakefile Gemfile dan.gemspec].each do |f|
        FileUtils.cp(File.join(ROOT, f), File.join(repo, f))
      end
      FileUtils.mkdir_p(File.join(repo, "docs"))
      FileUtils.cp(File.join(ROOT, "docs/dan.config.example.yaml"),
                   File.join(repo, "docs/dan.config.example.yaml"))
      toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
      fake_sha = Digest::SHA256.file(fake).hexdigest
      toolchain["spinel"]["binary_sha256"] = {
        "macos-arm64" => fake_sha, "linux-x86_64" => fake_sha
      }
      File.write(File.join(repo, "toolchain.json"),
                 JSON.pretty_generate(toolchain) + "\n")
      _o, err, st = Open3.capture3("git", "-C", repo, "init", "-q")
      assert st.success?, err
      _o, err, st = Open3.capture3("git", "-C", repo, "add", "-A")
      assert st.success?, err
      _o, err, st = Open3.capture3(
        "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
        "commit", "-q", "-m", "base"
      )
      assert st.success?, err

      out_dir = File.join(dir, "out")
      _out, err, status = Open3.capture3(
        { "SOURCE_COMMIT" => nil, "SOURCE_DIRTY" => nil },
        script, "--spinel", fake, "--outdir", out_dir, "--repo", repo
      )
      assert status.success?, "build harness failed: #{err}"
      expected = computed_provenance(File.join(dir, "expected"), repo)
      assert_equal expected[:commit], File.read(File.join(out_dir, "source-commit.txt")).strip
      assert_equal expected[:dirty], File.read(File.join(out_dir, "source-dirty.txt")).strip
      assert_equal expected[:manifest], File.read(File.join(out_dir, "source-manifest.txt"))
      assert_equal expected[:digest], File.read(File.join(out_dir, "source-manifest.sha256")).strip
      assert_equal fake_sha, File.read(File.join(out_dir, "spinel-sha256.txt")).strip

      unpinned = File.join(dir, "unpinned-spinel")
      File.write(unpinned, File.read(fake) + "# extra\n")
      File.chmod(0o755, unpinned)
      _out, err, status = Open3.capture3(
        script, "--spinel", unpinned, "--outdir", File.join(dir, "unpinned-out"), "--repo", repo
      )
      assert_equal 69, status.exitstatus, "unpinned spinel binary must fail: #{err}"

      wrong = File.join(dir, "wrong-spinel")
      File.write(wrong, "#!/bin/sh\necho 'spinel 2026.01.01 (deadbeef) wrong'\n")
      File.chmod(0o755, wrong)
      _out, err, status = Open3.capture3(
        script, "--spinel", wrong, "--outdir", File.join(dir, "wrong-out"), "--repo", repo
      )
      assert_equal 69, status.exitstatus, "wrong spinel version must fail: #{err}"

      trailing = File.join(dir, "trailing-spinel")
      File.write(trailing, "#!/bin/sh\necho 'spinel 2026.11.29 (355f03cb) fake'\n")
      File.chmod(0o755, trailing)
      _out, err, status = Open3.capture3(
        script, "--spinel", trailing, "--outdir", File.join(dir, "trailing-out"), "--repo", repo
      )
      assert_equal 69, status.exitstatus, "trailing spinel version text must fail: #{err}"
    end
  end

  # Prior review FIND-009: dynamic manifests must reject unapproved or
  # Ruby/gem-linked libraries, not merely look for approved ones.
  def test_native_artifacts_link_only_approved_libraries
    pin.fetch("targets").each do |target, entry|
      approved = entry.fetch("dynamic_libraries")
      rule_approved = approved.reject { |lib| lib.include?("libssl") || lib.include?("libcrypto") }
      current = nil
      seen = {}
      dependency_lines = 0
      manifest_lines(entry.fetch("dynamic_library_manifest")).each do |line|
        if line.start_with?("== ")
          current = line.sub(/\A== /, "")
          seen[current] = true
          next
        end
        next if line.include?("linux-vdso.so.1")

        allowed = current.to_s.start_with?("rules/") ? rule_approved : approved
        dependency_lines += 1
        assert(allowed.any? { |lib| line.include?(lib) },
               "#{target}/#{current}: unapproved dynamic library #{line.inspect}")
        refute_match(/ruby|gem/i, line,
                     "#{target}/#{current}: Ruby/gem library must not be linked")
      end
      assert_operator dependency_lines, :>, 0, "#{target}: no dependency lines checked"
      %w[dan dan-selector github-smoke rules/echo_rule rules/crash_rule
         rules/malformed_rule rules/hang_rule rules/stubborn_rule].each do |artifact|
        assert seen[artifact], "#{target}: missing dynamic-library block for #{artifact}"
      end
    end
  end

  # Prior review FIND-009: parity evidence must cover every canonical file
  # on every leg with zero diffs and a complete comparison count.
  def test_parity_evidence_covers_all_legs_and_files
    legs = pin.fetch("legs")
    refute_empty legs
    base_dir = File.dirname(File.join(ROOT, legs.first.fetch("log")))
    glob = ->(dir) do
      Dir[File.join(dir, "*.stdout")] + Dir[File.join(dir, "*.stderr")] +
        Dir[File.join(dir, "*.rc")] + Dir[File.join(dir, "github-smoke.json")]
    end
    base_files = glob.call(base_dir).map { |p| File.basename(p) }.sort
    refute_empty base_files
    legs.each do |leg|
      dir = File.dirname(File.join(ROOT, leg.fetch("log")))
      files = glob.call(dir).map { |p| File.basename(p) }.sort
      assert_equal base_files, files, "leg #{leg.fetch('name')} canonical file set differs"
    end
    lines = manifest_lines(pin.dig("parity", "comparison_log"))
    matches = lines.select { |l| l.start_with?("MATCH ") }
    diffs = lines.select { |l| l.start_with?("DIFF ") }
    assert_empty diffs
    expected = base_files.length * (legs.length - 1)
    assert_equal expected, matches.length
    assert_equal base_files.length, pin.dig("parity", "canonical_files_per_leg")
    assert_includes lines, "compared_files=#{base_files.length} comparisons=#{expected}"
  end

  # Prior review FIND-009: recorded full-suite counts must match the logs.
  def test_full_suite_logs_match_recorded_counts
    suites = pin.fetch("full_suites")
    refute_empty suites
    suites.each do |suite|
      log = File.read(File.join(ROOT, suite.fetch("log")))
      match = log.match(/(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips/)
      refute_nil match, "missing result summary in #{suite.fetch('log')}"
      assert_equal suite.fetch("runs"), match[1].to_i
      assert_equal suite.fetch("assertions"), match[2].to_i
      assert_equal suite.fetch("failures"), match[3].to_i
      assert_equal suite.fetch("errors"), match[4].to_i
      assert_equal suite.fetch("skips"), match[5].to_i
      assert_equal "PASS", suite.fetch("result")
    end
  end

  # Final review FIND-003: untracked manifest input files must count as dirty;
  # a clean tracked tree cannot claim dirty=0 while manifest includes untracked files.
  def test_source_provenance_marks_untracked_inputs_dirty
    Dir.mktmpdir("dan-prov-untracked", "/tmp") do |dir|
      repo = File.join(dir, "repo")
      %w[lib exe schemas test/fixtures test experiments/native-artifacts docs .github/workflows].each do |d|
        FileUtils.mkdir_p(File.join(repo, d))
      end
      File.write(File.join(repo, "lib/base.rb"), "class Base; end\n")
      File.write(File.join(repo, "exe/dan"), "#!/usr/bin/env ruby\n")
      File.write(File.join(repo, "schemas/x.json"), "{}\n")
      File.write(File.join(repo, "test/fixtures/f.json"), "{}\n")
      File.write(File.join(repo, "test/test_one.rb"), "# test\n")
      File.write(File.join(repo, "experiments/native-artifacts/helper.sh"), "#!/bin/sh\n")
      File.write(File.join(repo, "docs/dan.config.example.yaml"), "schema: dan.config/v1\n")
      File.write(File.join(repo, "toolchain.json"), "{}\n")
      File.write(File.join(repo, "Rakefile"), "# rakefile\n")
      File.write(File.join(repo, "Gemfile"), "# gemfile\n")
      File.write(File.join(repo, "dan.gemspec"), "# gemspec\n")
      File.write(File.join(repo, ".github/workflows/ci.yml"), "name: CI\n")
      _o, err, st = Open3.capture3("git", "-C", repo, "init", "-q")
      assert st.success?, err
      _o, err, st = Open3.capture3("git", "-C", repo, "add", "-A")
      assert st.success?, err
      _o, err, st = Open3.capture3(
        "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid",
        "commit", "-q", "-m", "base"
      )
      assert st.success?, err

      out1 = File.join(dir, "out1")
      _o, err, st = Open3.capture3(
        { "SOURCE_COMMIT" => nil, "SOURCE_DIRTY" => nil },
        "bash", "-c", 'set -e; . "$1"; write_source_provenance "$2" "$3"',
        "_", source_provenance_script, repo, out1
      )
      assert st.success?, err
      assert_equal "0", File.read(File.join(out1, "source-dirty.txt")).strip

      File.write(File.join(repo, "lib/untracked.rb"), "class Untracked; end\n")
      out2 = File.join(dir, "out2")
      _o, err, st = Open3.capture3(
        { "SOURCE_COMMIT" => nil, "SOURCE_DIRTY" => nil },
        "bash", "-c", 'set -e; . "$1"; write_source_provenance "$2" "$3"',
        "_", source_provenance_script, repo, out2
      )
      assert st.success?, err
      assert_equal "1", File.read(File.join(out2, "source-dirty.txt")).strip
      assert_includes File.read(File.join(out2, "source-manifest.txt")), "  lib/untracked.rb"
    end
  end

  # Review M04: provenance rejects invalid overrides and non-git trees without
  # explicit validated commit/dirty values.
  def test_source_provenance_rejects_invalid_env_or_missing_non_git_provenance
    Dir.mktmpdir("dan-prov-nogit", "/tmp") do |dir|
      repo = File.join(dir, "repo")
      %w[lib exe schemas test/fixtures test experiments/native-artifacts docs .github/workflows].each do |d|
        FileUtils.mkdir_p(File.join(repo, d))
      end
      File.write(File.join(repo, "lib/base.rb"), "class Base; end\n")
      File.write(File.join(repo, "exe/dan"), "#!/usr/bin/env ruby\n")
      File.write(File.join(repo, "schemas/x.json"), "{}\n")
      File.write(File.join(repo, "test/fixtures/f.json"), "{}\n")
      File.write(File.join(repo, "test/test_one.rb"), "# test\n")
      File.write(File.join(repo, "experiments/native-artifacts/helper.sh"), "#!/bin/sh\n")
      File.write(File.join(repo, "docs/dan.config.example.yaml"), "schema: dan.config/v1\n")
      File.write(File.join(repo, "toolchain.json"), "{}\n")
      File.write(File.join(repo, "Rakefile"), "# rakefile\n")
      File.write(File.join(repo, "Gemfile"), "# gemfile\n")
      File.write(File.join(repo, "dan.gemspec"), "# gemspec\n")
      File.write(File.join(repo, ".github/workflows/ci.yml"), "name: CI\n")

      run = lambda do |env, out|
        Open3.capture3(
          env, "bash", "-c", 'set -e; . "$1"; write_source_provenance "$2" "$3"',
          "_", source_provenance_script, repo, File.join(dir, out)
        )
      end
      _o, _e, st = run.call({ "SOURCE_COMMIT" => nil, "SOURCE_DIRTY" => nil }, "missing")
      refute st.success?, "non-git without overrides must fail"

      _o, _e, st = run.call({ "SOURCE_COMMIT" => "xyz", "SOURCE_DIRTY" => "0" }, "badcommit")
      refute st.success?, "malformed SOURCE_COMMIT must fail"

      _o, _e, st = run.call({ "SOURCE_COMMIT" => "a" * 40, "SOURCE_DIRTY" => "2" }, "baddirty")
      refute st.success?, "invalid SOURCE_DIRTY must fail"

      _o, err, st = run.call({ "SOURCE_COMMIT" => "a" * 40, "SOURCE_DIRTY" => "0" }, "valid")
      assert st.success?, err
      assert_equal "0", File.read(File.join(dir, "valid/source-dirty.txt")).strip
    end
  end

  # Shadow review n04: /tmp and /private/tmp aliases of the same directory are
  # rejected as --stage == --outdir.
  def test_run_matrix_rejects_aliased_stage_and_outdir
    skip unless File.directory?("/private/tmp")
    script = File.expand_path("../experiments/native-artifacts/run_matrix.sh", __dir__)
    Dir.mktmpdir("dan-alias", "/tmp") do |dir|
      alias_dir = dir.sub(/\A\/tmp/, "/private/tmp")
      skip unless File.directory?(alias_dir)
      _out, err, status = Open3.capture3(
        script, "--leg", "cruby40", "--ruby", "/bin/true", "--github",
        "--stage", dir, "--outdir", alias_dir
      )
      assert_equal 64, status.exitstatus, "aliased stage/outdir must fail: #{err}"
      assert_match(/must differ/, err)
    end
  end

  # Shadow review M20/M21: packaged native schema bytes are compared with the
  # repository schemas and their hashes are bound in the evidence.
  def test_target_schema_hashes_match_repository_schemas
    repo_schemas = Dir[File.join(ROOT, "schemas", "*.json")].to_h do |path|
      [File.basename(path), Digest::SHA256.file(path).hexdigest]
    end
    pin.fetch("targets").each do |target, entry|
      assert_equal repo_schemas, entry.fetch("schemas"), target
      path = File.join(ROOT, entry.fetch("schema_sha256_file"))
      assert File.file?(path), "missing schema hash manifest: #{path}"
      lines = manifest_lines(entry.fetch("schema_sha256_file"))
      repo_schemas.each do |name, sha|
        assert(lines.any? { |l| l == "#{sha}  schemas/#{name}" },
               "#{target}: missing schema hash for #{name}")
      end
    end
  end

  # Shadow review m03/n02/m11/R1-07: leg logs record the independent content,
  # credential-scan and process-cleanup checks added to the harness.
  def test_leg_logs_record_content_and_token_scan_checks
    pin.fetch("legs").each do |leg|
      log = File.read(File.join(ROOT, leg.fetch("log")))
      assert_includes log, "PASS validate-config-content", leg.fetch("name")
      assert_includes log, "PASS select/explain/replay-content", leg.fetch("name")
      assert_includes log, "PASS github-smoke-token-scan", leg.fetch("name")
      %w[echo crash malformed hang stubborn].each do |rule|
        assert_includes log, "PASS custom-#{rule}-no-leak", leg.fetch("name")
      end
    end
    oracle = pin.fetch("legs").find { |l| l["name"] == "oracle" }
    assert_includes File.read(File.join(ROOT, oracle.fetch("log"))), "oracle_frozen_literal=verified"
  end

  # Shadow review R1-08: the compiler binary hash is computed at build time,
  # bound in the toolchain pin, and recorded with each target's evidence.
  def test_target_compiler_hashes_match_toolchain_and_pin
    toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
    pin.fetch("targets").each do |target, entry|
      expected = toolchain.dig("spinel", "binary_sha256", target)
      assert_match(/\A[0-9a-f]{64}\z/, expected, target)
      assert_equal expected, pin.dig("pins", "spinel", "binary_sha256", target), target
      path = File.join(ROOT, entry.fetch("spinel_sha256_file"))
      assert File.file?(path), "missing compiler hash file: #{path}"
      assert_equal expected, File.read(path).strip, target
    end
  end
end
