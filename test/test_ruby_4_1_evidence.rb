# frozen_string_literal: true

require_relative "test_helper"
require "digest"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

# Evidence integrity for the CRuby 4.1 migration (issue #72).
class TestRuby41Evidence < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  PIN_PATH = File.join(ROOT, "docs/pins/ruby-4.1-verification.json")
  RESULTS_PATH = File.join(ROOT, "docs/results/2026-12-30-ruby-4.1-verification.md")
  EVIDENCE_ROOT = File.join(ROOT, "docs/results/2026-12-30-ruby-4.1-verification")

  def pin
    @pin ||= JSON.parse(File.read(PIN_PATH))
  end

  def manifest_lines(relpath)
    path = File.join(ROOT, relpath)
    assert File.file?(path), "missing evidence file: #{relpath}"
    File.readlines(path, chomp: true).reject(&:empty?)
  end

  def sha256_file(path)
    Digest::SHA256.file(path).hexdigest
  end

  def test_pin_binds_current_toolchain_and_unchanged_spinel_pin
    toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
    historical = JSON.parse(File.read(File.join(ROOT, "docs/pins/toolchain-v0.1.0.json")))
    assert_equal "dan.ruby-4.1-verification/v1", pin.fetch("schema")
    assert_equal 72, pin.fetch("issue")
    assert_equal "4f6a561d09a56e2027829c49a5792931e060a60e", pin.fetch("base_commit")
    assert_equal sha256_file(File.join(ROOT, "toolchain.json")),
                 pin.dig("toolchain_manifest", "sha256")
    assert_equal "4.1.0", pin.dig("toolchain_manifest", "development_ruby")
    assert_equal "4.1.0", pin.dig("toolchain_manifest", "oracle_ruby")
    assert_equal %w[3.4.13 4.0.10 4.1.0],
                 pin.dig("toolchain_manifest", "compatibility_matrix").sort
    assert_equal "3.4", pin.dig("toolchain_manifest", "minimum_series")
    assert_equal ">= 3.4, < 4.2", pin.dig("toolchain_manifest", "gemspec_requirement")

    assert_equal "2026.11.29", pin.dig("pins", "spinel", "tag")
    assert_equal "355f03cb3c2b2fa2ce345dce8986419a0e8b815d",
                 pin.dig("pins", "spinel", "commit")
    assert_equal historical.fetch("spinel"),
                 toolchain.fetch("spinel"),
                 "Spinel pin changed while migrating CRuby support"
    assert_equal toolchain.dig("spinel", "binary_sha256"),
                 pin.dig("pins", "spinel", "binary_sha256")

    matrix = toolchain.dig("ruby", "compatibility_matrix").map { |e| e.fetch("version") }
    assert_equal %w[3.4.13 4.0.10 4.1.0], matrix.sort
    assert_equal "4.1.0", toolchain.dig("ruby", "development", "version")
    assert_equal "4.1.0", toolchain.dig("ruby", "oracle", "version")
    assert_equal %w[3.4.13 4.0.10 4.1.0],
                 pin.dig("pins", "cruby", "compatibility_matrix").sort
    runtime_shas = pin.dig("pins", "cruby", "runtime_sha256")
    leg_by_version = { "3.4.13" => "cruby3413", "4.0.10" => "cruby40", "4.1.0" => "cruby41" }
    assert_equal leg_by_version.keys.sort, runtime_shas.keys.sort
    runtime_shas.each do |version, sha|
      assert_match(/\A[0-9a-f]{64}\z/, sha, version)
      leg = pin.fetch("legs").find { |l| l.fetch("name") == leg_by_version.fetch(version) }
      refute_nil leg, "runtime_sha256 version #{version} has no matching matrix leg"
      assert_equal sha, leg.fetch("runtime_sha256"), version
      assert_equal sha, manifest_lines(leg.fetch("runtime_sha256_file")).first.split(/\s+/).first, version
    end
  end

  def test_source_provenance_matches_recorded_commit_and_manifest
    manifest_rel = pin.dig("source_manifest", "path")
    committed_manifest = File.read(File.join(ROOT, manifest_rel))
    committed_digest = File.read(File.join(ROOT, pin.dig("source_manifest", "sha256_file"))).strip
    assert_equal Digest::SHA256.hexdigest(committed_manifest), committed_digest
    assert_equal pin.dig("source_manifest", "sha256"), committed_digest
    assert_equal pin.fetch("source_commit"),
                 File.read(File.join(ROOT, pin.dig("source_manifest", "commit_file"))).strip
    assert_equal pin.fetch("source_dirty").to_s,
                 File.read(File.join(ROOT, pin.dig("source_manifest", "dirty_file"))).strip
    assert_equal 0, pin.fetch("source_dirty")
    assert_match(/\A[0-9a-f]{40}\z/, pin.fetch("source_commit"))

    pin.fetch("legs").each do |leg|
      leg_dir = File.dirname(File.join(ROOT, leg.fetch("log")))
      log = File.read(File.join(ROOT, leg.fetch("log")))
      assert_includes log, "source_commit=#{pin.fetch('source_commit')}", leg.fetch("name")
      assert_includes log, "source_dirty=#{pin.fetch('source_dirty')}", leg.fetch("name")
      assert_includes log, "source_manifest_sha256=#{committed_digest}", leg.fetch("name")
      assert_equal committed_digest,
                   File.read(File.join(leg_dir, "source-manifest.sha256")).strip
      assert_equal committed_manifest, File.read(File.join(leg_dir, "source-manifest.txt"))
    end

    recorded_commit = pin.fetch("source_commit")
    return unless system("git", "-C", ROOT, "cat-file", "-e", "#{recorded_commit}^{commit}",
                         out: File::NULL, err: File::NULL)

    Dir.mktmpdir("dan-ruby-41-provenance", "/tmp") do |dir|
      tree = File.join(dir, "tree")
      FileUtils.mkdir_p(tree)
      _out, err, status = Open3.capture3(
        "bash", "-c", 'git -C "$1" archive "$2" | tar -x -C "$3"',
        "_", ROOT, recorded_commit, tree
      )
      assert status.success?, "git archive failed: #{err}"
      computed = File.join(dir, "computed")
      _out, err, status = Open3.capture3(
        { "SOURCE_COMMIT" => recorded_commit, "SOURCE_DIRTY" => "0" },
        "bash", "-c", 'set -e; . "$1"; write_source_provenance "$2" "$3"',
        "_", File.join(tree, "experiments/native-artifacts/source_provenance.sh"),
        tree, computed
      )
      assert status.success?, "provenance recomputation failed: #{err}"
      assert_equal committed_manifest, File.read(File.join(computed, "source-manifest.txt"))
      assert_equal committed_digest, File.read(File.join(computed, "source-manifest.sha256")).strip
    end
  end

  def test_native_parity_and_distribution_smoke_evidence
    legs = pin.fetch("legs")
    assert_equal %w[cruby3413 cruby40 cruby41 native-linux-x86_64 native-macos-arm64 oracle],
                 legs.map { |l| l.fetch("name") }.sort
    base_files = nil
    legs.each do |leg|
      assert_equal "PASS", leg.fetch("result"), leg.fetch("name")
      log = File.read(File.join(ROOT, leg.fetch("log")))
      assert_includes log, "exit=0", leg.fetch("name")
      assert_includes log, "PASS validate-config-content", leg.fetch("name")
      assert_includes log, "PASS select/explain/replay-content", leg.fetch("name")
      assert_includes log, "PASS github-smoke-token-scan", leg.fetch("name")
      %w[echo crash malformed hang stubborn].each do |rule|
        assert_includes log, "PASS custom-#{rule}-no-leak", leg.fetch("name")
      end
      %w[selector selector-invalid-policy selector-expired-deadline selector-deadline-beyond-bound].each do |name|
        assert_includes log, "PASS #{name} (", "#{leg.fetch('name')} missing #{name}"
      end
      dir = File.dirname(File.join(ROOT, leg.fetch("log")))
      files = (Dir[File.join(dir, "*.stdout")] + Dir[File.join(dir, "*.stderr")] +
               Dir[File.join(dir, "*.rc")] + Dir[File.join(dir, "github-smoke.json")])
              .map { |p| File.basename(p) }.sort
      base_files ||= files
      assert_equal base_files, files, "#{leg.fetch('name')} canonical file set differs"
      if leg.fetch("kind") == "cruby"
        runtime_sha = manifest_lines(leg.fetch("runtime_sha256_file")).first.split(/\s+/).first
        assert_equal leg.fetch("runtime_sha256"), runtime_sha, leg.fetch("name")
      else
        assert_equal pin.dig("targets", leg.fetch("target"), "artifacts"),
                     leg.fetch("artifact_sha256"), leg.fetch("name")
        assert_includes leg.fetch("command"), "--native-dir"
        assert_includes log, "mode=native"
      end
    end
    oracle = legs.find { |l| l["name"] == "oracle" }
    assert_includes File.read(File.join(ROOT, oracle.fetch("log"))),
                    "oracle_frozen_literal=verified"

    parity_lines = manifest_lines(pin.dig("parity", "comparison_log"))
    assert_empty parity_lines.select { |l| l.start_with?("DIFF ") }
    matches = parity_lines.select { |l| l.start_with?("MATCH ") }
    expected = base_files.length * (legs.length - 1)
    assert_equal expected, matches.length
    assert_equal base_files.length, pin.dig("parity", "canonical_files_per_leg")
    assert_includes parity_lines, "compared_files=#{base_files.length} comparisons=#{expected}"
    assert_equal 67, base_files.length
    assert_equal 335, expected

    repo_schemas = Dir[File.join(ROOT, "schemas", "*.json")].to_h do |path|
      [File.basename(path), sha256_file(path)]
    end
    pin.fetch("targets").each do |target, entry|
      assert_equal repo_schemas, entry.fetch("schemas"), target
      assert_equal pin.fetch("source_commit"), entry.fetch("source_commit"), target
      assert_equal pin.dig("pins", "spinel", "binary_sha256", target),
                   File.read(File.join(ROOT, entry.fetch("spinel_sha256_file"))).strip, target
      lib_manifest = manifest_lines(entry.fetch("dynamic_library_manifest"))
      entry.fetch("dynamic_libraries").each do |lib|
        assert lib_manifest.any? { |l| l.include?(lib) }, "#{target} missing #{lib}"
      end
      lib_manifest.each do |line|
        next if line.start_with?("== ") || line.include?("linux-vdso.so.1")

        refute_match(/ruby|gem/i, line, "#{target}: Ruby/gem library linked: #{line}")
      end
      assert_equal 8, manifest_lines(entry.fetch("artifact_manifest")).length, target
      compile_logs = File.join(ROOT, entry.fetch("compile_logs_dir"))
      assert File.directory?(compile_logs), "#{target} missing compile logs"
      refute_empty Dir[File.join(compile_logs, "*.compile.log")]
    end

    # Distance smoke: gem and native distribution logs.
    gem_smoke = pin.fetch("gem_smoke")
    assert_equal %w[3.4.13 4.0.10 4.1.0], gem_smoke.map { |e| e.fetch("runtime") }.sort
    gem_smoke.each do |entry|
      log = File.read(File.join(ROOT, entry.fetch("log")))
      assert_includes log, "exit=0", entry.fetch("runtime")
      refute_match(/^FAIL /, log)
      assert_includes log, "PASS source-clean"
      assert_includes log, "PASS gem-ruby-requirement-bounds"
      assert_includes log, "PASS optional-mcp-not-mandatory"
      assert_includes log, "PASS github-smoke-token-scan"
      assert_equal entry.fetch("package_sha256"),
                   File.read(File.join(ROOT, entry.fetch("evidence_dir"), "package-sha256.txt")).split.first
      assert_equal entry.fetch("package_sha256"),
                   pin.dig("distribution_archives", "dan-0.1.0.gem", "sha256")
    end
    native_smoke = pin.fetch("native_distribution_smoke")
    assert_equal %w[linux-x86_64 macos-arm64], native_smoke.map { |e| e.fetch("target") }.sort
    native_smoke.each do |entry|
      log = File.read(File.join(ROOT, entry.fetch("log")))
      assert_includes log, "exit=0", entry.fetch("target")
      refute_match(/^FAIL /, log)
      assert_includes log, "PASS no-ruby-on-path"
      assert_includes log, "PASS mask-ruby-absent"
      assert_includes log, "PASS package-contents"
      assert_includes log, "PASS runtime-dependencies"
      assert_includes log, "PASS github-smoke-token-scan"
      assert_equal entry.fetch("package_sha256"),
                   File.read(File.join(ROOT, entry.fetch("package_sha256_file"))).split.first
      assert_equal entry.fetch("package_sha256"),
                   pin.dig("distribution_archives", entry.fetch("package"), "sha256")
      assert_equal true, entry.fetch("mask_ruby")
      assert_equal entry.fetch("source_commit"), pin.fetch("source_commit")
      assert_equal entry.fetch("source_manifest_sha256"),
                   pin.dig("source_manifest", "sha256")
    end
  end

  def test_full_suites_and_oracle_evidence_match_logs
    suites = pin.fetch("full_suites")
    assert_equal 4, suites.length
    suites.each do |suite|
      log = File.read(File.join(ROOT, suite.fetch("log")))
      match = log.match(/(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips/)
      refute_nil match, "missing summary in #{suite['log']}"
      assert_equal suite.fetch("runs"), match[1].to_i, suite.fetch("log")
      assert_equal suite.fetch("assertions"), match[2].to_i, suite.fetch("log")
      assert_equal 0, suite.fetch("failures")
      assert_equal 0, suite.fetch("errors")
      assert_equal 7, suite.fetch("skips")
      assert_equal "PASS", suite.fetch("result")
      assert_includes suite.fetch("command"), "RUBY_MCP_LIB"
      assert_includes suite.fetch("command"), "bundle exec rake check"
    end
    frozen = suites.find { |s| s.fetch("runtime").include?("frozen-string-literal") }
    refute_nil frozen
    assert_includes frozen.fetch("command"), "RUBYOPT=--enable-frozen-string-literal"
    assert_includes frozen.fetch("log"), "frozen-oracle"
    assert_includes JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
      .dig("ruby", "oracle", "flags"), "--enable-frozen-string-literal"
    oracle = pin.fetch("legs").find { |l| l["name"] == "oracle" }
    assert_includes File.read(File.join(ROOT, oracle.fetch("log"))),
                    "oracle_frozen_literal=verified"
    syntax = pin.fetch("syntax_check")
    assert_equal "PASS", syntax.fetch("result")
    assert_includes File.read(File.join(ROOT, syntax.fetch("log"))), "Syntax OK"
  end

  def test_github_observation_and_mcp_evidence
    expected = pin.fetch("github_smoke").fetch("summary")
    assert_equal "ok", expected.fetch("status")
    assert_equal true, expected.fetch("complete")
    assert_equal({ "issues" => "complete", "dependencies" => "complete",
                   "in_flight" => "complete" }, expected.fetch("coverage"))
    assert_equal 36, expected.fetch("issues_count")
    assert_equal 36, expected.fetch("dependencies_count")
    assert_equal "58acb8d7bd95631ba03db930100782af1de0d801aa8cf66dd83384b1452ffc6b",
                 expected.fetch("digest")
    assert_equal true, expected.fetch("schema_valid")
    assert_equal false, expected.fetch("token_leaked")
    pin.fetch("github_smoke").fetch("legs").each do |name, entry|
      assert_equal expected, entry.fetch("summary"), name
      leg_summary = JSON.parse(File.read(File.join(EVIDENCE_ROOT, name, "github-smoke.json")))
      assert_equal expected, leg_summary, name
    end
    override = JSON.parse(File.read(File.join(ROOT,
      pin.dig("github_smoke", "expected_github_pin_override"))))
    assert_equal expected, override.dig("github_smoke", "legs", "leg0", "summary")

    mcp = pin.fetch("mcp_verification")
    mcp.fetch("logs").each do |runtime, relpath|
      log = File.read(File.join(ROOT, relpath))
      assert_includes log, "4 runs, 239 assertions, 0 failures, 0 errors, 0 skips", runtime
    end
    assert_equal "aa67105321418a8180ac6aa0b7017a6b92cb3c18",
                 pin.dig("pins", "ruby_mcp", "commit")
    assert_equal "aa67105321418a8180ac6aa0b7017a6b92cb3c18",
                 JSON.parse(File.read(File.join(ROOT, "docs/pins/ruby-mcp.json"))).fetch("commit")
    assert_equal true, pin.dig("pins", "ruby_mcp", "publicly_obtainable")
    assert_equal "open", pin.dig("pins", "ruby_mcp", "issue_103", "state")
    assert_equal "NOT RUN", pin.dig("mcp_verification", "native_artifact", "result")

    pin.fetch("native_api_probes").each do |leg, entry|
      assert_equal "PASS", entry.fetch("result"), leg
      summary = File.read(File.join(ROOT, entry.fetch("summary")))
      assert_includes summary, "exit=0", leg
      refute_match(/: FAIL /, summary, leg)
      assert_equal 8, summary.lines.grep(/: PASS /).length, leg
      leg_text = File.read(File.join(ROOT, entry.fetch("leg")))
      if leg == "cruby41" || leg == "oracle"
        assert_includes leg_text, "runtime=ruby 4.1.0", "#{leg} probe leg not run on CRuby 4.1.0"
      end
    end
  end

  def test_public_docs_and_upstream_review_evidence_are_consistent
    review = pin.fetch("upstream_review")
    assert_equal "https://www.ruby-lang.org/en/news/2026/12/25/ruby-4-1-0-released/",
                 review.fetch("release_url")
    assert_equal "2026-12-25", review.fetch("release_date")
    assert_equal "https://github.com/ruby/ruby/blob/v4.1.0/NEWS.md",
                 review.fetch("news_url")
    assert_includes review.fetch("runtime"), "ruby 4.1.0"
    assert_empty review.fetch("divergences")
    changes = review.fetch("changes_reviewed")
    refute_empty changes
    classes = %w[no-regression not-used test/tooling-only]
    changes.each do |entry|
      refute_empty entry.fetch("change").strip
      refute_empty entry.fetch("impact").strip
      assert_includes classes, entry.fetch("classification")
    end
    joined = changes.map { |e| e.fetch("change") }.join("\n")
    assert_includes joined, "Regexp"
    assert_includes joined, "Symbol#to_s"
    assert_includes joined, "net/http"
    assert_includes joined, "bundled gems"

    pin.fetch("public_docs").each do |relpath|
      assert File.file?(File.join(ROOT, relpath)), "missing public doc #{relpath}"
    end
    readme = File.read(File.join(ROOT, "README.md"))
    assert_includes readme, "3.4.x, 4.0.x or 4.1.x"
    assert_includes readme, "3.4.13"
    assert_includes readme, "4.1.0"
    assert_includes readme, "docs/release-notes-v0.1.1.md"
    refute_includes readme, "Ruby 4.1 support is deferred to v0.1.1"
    policy = File.read(File.join(ROOT, "docs/compatibility-policy.md"))
    assert_includes policy, "3.4.x"
    assert_includes policy, "4.1.x"
    assert_includes policy, ">= 3.4, < 4.2"
    spec = File.read(File.join(ROOT, "docs/technical-spec-v0.1.md"))
    assert_includes spec, "CRuby 4.1.0"
    assert_includes spec, "--enable-frozen-string-literal"
    native = File.read(File.join(ROOT, "docs/native-artifacts-v1.md"))
    assert_includes native, "CRuby 4.1.0"
    assert_includes native, "docs/results/2026-12-30-ruby-4.1-verification.md"
    mcp = File.read(File.join(ROOT, "docs/mcp-v1.md"))
    assert_includes mcp, "ruby-mcp\n#103"
    notes = File.read(File.join(ROOT, "docs/release-notes-v0.1.1.md"))
    refute_includes notes, "not tagged or released"
    assert_includes notes, "NOT RUN"
    results = File.read(RESULTS_PATH)
    assert_includes results, "PASS"
    assert_includes results, "FAIL"
    assert_includes results, "NOT RUN"
    assert_includes results, pin.fetch("source_commit")
    assert_includes results, "335 MATCH, 0 DIFF"
    assert_includes results, "ruby-mcp #103"
    assert_includes results, "v0.1.0"
  end
end
