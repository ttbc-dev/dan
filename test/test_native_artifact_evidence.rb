# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "digest"
require "open3"
require "tmpdir"

# INV-004/INV-005/INV-006/INV-007: the recorded native artifact release
# evidence binds exact hashes, pins, OS/arch, commands, logs and honest
# review/NOT RUN states to every executed leg.
class TestNativeArtifactEvidence < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  PIN_PATH = File.join(ROOT, "docs/pins/native-artifacts.json")
  RESULTS_PATH = File.join(ROOT, "docs/results/2026-12-24-native-artifacts.md")
  EVIDENCE_ROOT = File.join(ROOT, "docs/results/2026-12-24-native-artifacts")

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
      ["--stage", "/tmp/dan-test-stage/..", "--outdir", "/tmp/dan-test-out"]
    ].each do |extra_args|
      _out, err, status = Open3.capture3(
        script, "--leg", "unsafe", "--ruby", "/bin/true", *extra_args
      )
      assert_equal 64, status.exitstatus, "expected 64 for #{extra_args.inspect}: #{err}"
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

  def test_native_artifact_evidence_records_hash_pins_and_honest_status
    assert_equal "dan.native-artifacts-evidence/v1", pin.fetch("schema")
    assert_equal 20, pin.fetch("issue")
    assert File.file?(RESULTS_PATH), "results document missing"

    toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
    assert_equal toolchain.dig("spinel", "tag"), pin.dig("pins", "spinel", "tag")
    assert_equal toolchain.dig("spinel", "commit"), pin.dig("pins", "spinel", "commit")
    assert_equal Digest::SHA256.file(File.join(ROOT, "toolchain.json")).hexdigest,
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
end
