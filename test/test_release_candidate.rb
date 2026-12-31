# frozen_string_literal: true

require_relative "test_helper"
require "digest"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "yaml"
require "zlib"
require "rubygems/package"

# INV-001..INV-011: automated verified release candidate workflow and
# byte-bound maintainer-gated draft release control.
class TestReleaseCandidate < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SCRIPT = File.join(ROOT, "experiments/release/release_candidate.py")
  WORKFLOW = File.join(ROOT, ".github/workflows/release-candidate.yml")
  VERSION = "0.2.0"
  TAG = "v0.2.0"
  NOW = "2026-01-02T00:00:00Z"

  def run_script(*args, env: {}, cwd: ROOT)
    Open3.capture3(env, "python3", SCRIPT, *args, chdir: cwd)
  end

  def sha256_text(text)
    Digest::SHA256.hexdigest(text)
  end

  def sha256_file(path)
    Digest::SHA256.file(path).hexdigest
  end

  def workflow
    @workflow ||= YAML.load_file(WORKFLOW)
  end

  def triggers
    workflow["on"] || workflow[true]
  end

  def workflow_text
    @workflow_text ||= File.read(WORKFLOW)
  end

  def write_tar_gz(path, entries)
    Zlib::GzipWriter.open(path) do |gz|
      Gem::Package::TarWriter.new(gz) do |tar|
        entries.each do |name, data|
          tar.add_file_simple(name, 0o644, data.bytesize) { |io| io.write(data) }
        end
      end
    end
  end

  def git(repo, *args)
    out, err, st = Open3.capture3("git", "-C", repo, *args)
    assert st.success?, "git #{args.join(' ')} failed: #{err}"
    out.strip
  end

  def create_repo(dir, version: VERSION)
    repo = File.join(dir, "repo")
    FileUtils.mkdir_p(File.join(repo, "lib/dan"))
    FileUtils.mkdir_p(File.join(repo, "docs"))
    FileUtils.mkdir_p(File.join(repo, "schemas"))
    File.write(File.join(repo, "lib/dan/version.rb"),
               "module Dan\n  VERSION = \"#{version}\"\nend\n")
    File.write(File.join(repo, "lib/dan.rb"), "require_relative \"dan/version\"\n")
    File.write(File.join(repo, "exe-dan-placeholder"), "")
    File.write(File.join(repo, "docs/release-notes-v#{version}.md"),
               "# Dan v#{version} release notes\n\nTest release notes.\n")
    File.write(File.join(repo, "dan.gemspec"),
               "require_relative \"lib/dan/version\"\n" \
               "Gem::Specification.new { |s| s.name = 'dan'; s.version = Dan::VERSION }\n")
    FileUtils.cp(File.join(ROOT, "toolchain.json"), File.join(repo, "toolchain.json"))
    git(repo, "init", "-q")
    git(repo, "symbolic-ref", "HEAD", "refs/heads/main")
    git(repo, "config", "user.name", "tester")
    git(repo, "config", "user.email", "tester@example.invalid")
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", "initial")
    commit = git(repo, "rev-parse", "HEAD")
    tree = git(repo, "rev-parse", "HEAD^{tree}")
    toolchain = JSON.parse(File.read(File.join(repo, "toolchain.json")))
    [repo, commit, tree, toolchain]
  end

  def write_state(path, doc = {})
    File.write(path, JSON.pretty_generate(doc) + "\n")
    path
  end

  def read_state(path)
    JSON.parse(File.read(path))
  end

  def validate(repo, version: VERSION, tag: TAG, commit:, ref: "refs/heads/main",
               event: "workflow_dispatch", github_sha: nil, mode: "dry-run",
               state:, candidate_override: false, staging_run_id: nil,
               staging_artifact_name: nil, now: NOW)
    args = ["validate", "--repo", repo, "--version", version, "--tag", tag,
            "--source-commit", commit, "--mode", mode, "--ref", ref,
            "--event-name", event, "--github-sha", github_sha || commit,
            "--repository", "ttbc-dev/dan", "--api-state", state, "--now", now]
    args << "--candidate-override" if candidate_override
    args += ["--staging-run-id", staging_run_id, "--staging-artifact-name", staging_artifact_name] if staging_run_id
    run_script(*args)
  end

  def stage_fixture(dir, repo:, commit:, tree:, toolchain:, version: VERSION,
                    candidate_override: false, evidence_secret: "ghp_secret_marker_12345678",
                    artifact_list_json: false)
    inputs = File.join(dir, "inputs")
    keys = ["gem-build", "native-macos-arm64", "native-linux-x86_64"] +
           toolchain.dig("ruby", "compatibility_matrix").map { |e| "cruby-#{e.fetch('version')}" } +
           ["oracle-#{toolchain.dig('ruby', 'oracle', 'version')}"]
    keys.each { |k| FileUtils.mkdir_p(File.join(inputs, k, "evidence/logs")) }
    gem_name = "dan-#{version}.gem"
    gem_path = File.join(inputs, "gem-build", gem_name)
    File.binwrite(gem_path, "fake-gem-bytes-#{version}\n")
    gem_sha = sha256_file(gem_path)
    gem_contents = ["lib/dan.rb", "lib/dan/version.rb", "docs/release-notes-v#{version}.md"]
    write_json_file(File.join(inputs, "gem-build", "build-record.json"), {
      "schema" => "dan.release-build-record/v1", "kind" => "gem",
      "version" => version, "source_commit" => commit, "source_tree" => tree,
      "run_id" => "123", "run_attempt" => "1",
      "toolchain_sha256" => sha256_file(File.join(repo, "toolchain.json")),
      "spinel_pin" => { "tag" => toolchain.dig("spinel", "tag"),
                        "commit" => toolchain.dig("spinel", "commit") },
      "artifact" => { "name" => gem_name, "size" => File.size(gem_path), "sha256" => gem_sha },
      "gem_metadata" => {
        "version" => version, "runtime_dependencies" => [],
        "contents" => gem_contents, "name" => "dan",
        "executables" => ["dan", "dan-mcp", "dan-selector"],
        "licenses" => ["Apache-2.0", "MIT"]
      }
    })
    native_shas = {}
    %w[macos-arm64 linux-x86_64].each do |target|
      name = "dan-v#{version}-#{target}.tar.gz"
      path = File.join(inputs, "native-#{target}", name)
      root = "dan-v#{version}-#{target}"
      prov = {
        "schema" => "dan.distribution-provenance/v1",
        "version" => version, "target" => target,
        "source_commit" => commit, "source_dirty" => 0,
        "spinel" => {
          "tag" => toolchain.dig("spinel", "tag"),
          "commit" => toolchain.dig("spinel", "commit"),
          "binary_sha256" => toolchain.dig("spinel", "binary_sha256", target),
          "version" => "spinel #{toolchain.dig('spinel', 'tag')} (#{toolchain.dig('spinel', 'commit')[0, 8]}) [test]"
        }
      }
      write_tar_gz(path, { "#{root}/PROVENANCE.json" => JSON.generate(prov) })
      native_shas[target] = sha256_file(path)
      write_json_file(File.join(inputs, "native-#{target}", "build-record.json"), {
        "schema" => "dan.release-build-record/v1", "kind" => "native",
        "target" => target, "version" => version,
        "source_commit" => commit, "source_tree" => tree,
        "run_id" => "123", "run_attempt" => "1",
        "toolchain_sha256" => sha256_file(File.join(repo, "toolchain.json")),
        "spinel_pin" => { "tag" => toolchain.dig("spinel", "tag"),
                          "commit" => toolchain.dig("spinel", "commit") },
        "artifact" => { "name" => name, "size" => File.size(path), "sha256" => native_shas[target] },
        "package_provenance" => {
          "schema" => "dan.distribution-provenance/v1",
          "spinel" => prov["spinel"],
          "source_manifest_sha256" => "c" * 64
        }
      })
      write_json_file(File.join(inputs, "native-#{target}", "verification-smoke.json"), {
        "schema" => "dan.release-verification-record/v1", "kind" => "native-smoke",
        "leg" => "native-#{target}", "target" => target, "version" => version,
        "source_commit" => commit, "result" => "PASS",
        "package_sha256" => native_shas[target],
        "checks_passed" => 44, "checks_failed" => 0
      })
      write_json_file(File.join(inputs, "native-#{target}", "verification-parity.json"), {
        "schema" => "dan.release-verification-record/v1", "kind" => "native-parity",
        "leg" => "parity-#{target}", "target" => target, "version" => version,
        "source_commit" => commit, "result" => "PASS",
        "diffs" => 0, "compared_files" => 60, "comparisons" => 60
      })
    end
    matrix = toolchain.dig("ruby", "compatibility_matrix").map { |e| e.fetch("version") }
    matrix.each do |ruby_version|
      base = File.join(inputs, "cruby-#{ruby_version}")
      write_json_file(File.join(base, "verification-regression.json"), {
        "schema" => "dan.release-verification-record/v1", "kind" => "cruby-regression",
        "leg" => "cruby-#{ruby_version}", "version" => version,
        "source_commit" => commit, "result" => "PASS",
        "runtime_version" => ruby_version, "oracle" => false, "rubyopt" => "",
        "runs" => 750, "assertions" => 13000, "failures" => 0, "errors" => 0, "skips" => 7
      })
      write_json_file(File.join(base, "verification-gem-smoke.json"), {
        "schema" => "dan.release-verification-record/v1", "kind" => "gem-smoke",
        "leg" => "gem-#{ruby_version}", "version" => version,
        "source_commit" => commit, "result" => "PASS",
        "runtime_version" => ruby_version,
        "package_sha256" => gem_sha, "checks_passed" => 56, "checks_failed" => 0
      })
      File.write(File.join(base, "evidence/logs/regression.log"),
                 "PASS all\nAuthorization: Bearer #{evidence_secret}\n#{evidence_secret}\n")
    end
    oracle_version = toolchain.dig("ruby", "oracle", "version")
    oracle_flags = toolchain.dig("ruby", "oracle", "flags").join(" ")
    oracle_base = File.join(inputs, "oracle-#{oracle_version}")
    write_json_file(File.join(oracle_base, "verification-regression.json"), {
      "schema" => "dan.release-verification-record/v1", "kind" => "cruby-regression",
      "leg" => "oracle-#{oracle_version}", "version" => version,
      "source_commit" => commit, "result" => "PASS",
      "runtime_version" => oracle_version, "oracle" => true,
      "rubyopt" => oracle_flags,
      "runs" => 750, "assertions" => 13000, "failures" => 0, "errors" => 0, "skips" => 7
    })
    File.write(File.join(oracle_base, "evidence/logs/oracle.log"), "PASS oracle\n")
    staging = File.join(dir, "staging")
    evidence = File.join(dir, "evidence-out")
    args = ["stage", "--repo", repo, "--version", version, "--tag", "v#{version}",
            "--source-commit", commit, "--inputs-dir", inputs,
            "--staging-out", staging, "--evidence-out", evidence,
            "--run-id", "123", "--run-attempt", "1",
            "--run-url", "https://github.com/ttbc-dev/dan/actions/runs/123",
            "--ref", "refs/heads/main", "--event-name", "workflow_dispatch",
            "--github-sha", commit, "--now", NOW]
    args << "--candidate-override" if candidate_override
    if artifact_list_json
      list_path = File.join(dir, "artifact-list.json")
      write_json_file(list_path, {
        "artifacts" => keys.each_with_index.map do |key, idx|
          { "id" => 100 + idx, "name" => "release-input-#{key}-123-1",
            "expired" => false }
        end
      })
      args += ["--artifact-list-json", list_path]
    else
      keys.each_with_index { |key, idx| args += ["--artifact-id", "#{key}=#{100 + idx}"] }
    end
    out, err, st = run_script(*args, env: { "GH_TOKEN" => evidence_secret })
    [st, out, err, staging, evidence, inputs]
  end

  def write_json_file(path, doc)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, JSON.pretty_generate(doc) + "\n")
  end

  def assert_refused(out, err, status, pattern = nil)
    refute status.success?, "expected refusal, stdout=#{out}"
    assert_match(pattern, err) if pattern
  end

  # INV-001 / INV-006: input, ref, conflict and staging-run refusals.
  def test_validate_rejects_invalid_inputs_refs_conflicts_and_non_main_release_source
    Dir.mktmpdir("dan-release-validate", "/tmp") do |dir|
      repo, commit, _tree, _toolchain = create_repo(dir)
      state = write_state(File.join(dir, "state.json"), {})

      out, err, st = validate(repo, commit: commit, state: state)
      assert st.success?, "valid dry-run failed: #{out} #{err}"
      doc = JSON.parse(out)
      assert_equal true, doc.fetch("valid")
      assert_equal true, doc.fetch("publication_eligible")
      assert_equal commit, doc.fetch("source_commit")

      out, err, st = validate(repo, version: "0.2", tag: "v0.2", commit: commit, state: state)
      assert_refused(out, err, st, /invalid version/)
      out, err, st = validate(repo, tag: "v0.2.1", commit: commit, state: state)
      assert_refused(out, err, st, /tag/)
      out, err, st = validate(repo, commit: "a" * 40, state: state)
      assert_refused(out, err, st, /source_commit|does not match/)
      out, err, st = validate(repo, version: "0.3.0", tag: "v0.3.0", commit: commit, state: state)
      assert_refused(out, err, st, /does not match source version/)

      out, err, st = validate(repo, commit: commit, state: state, ref: "refs/tags/v0.2.0")
      assert_refused(out, err, st, /untrusted ref/)
      out, err, st = validate(repo, commit: commit, state: state, event: "push")
      assert_refused(out, err, st, /workflow_dispatch/)
      out, err, st = validate(repo, commit: commit, state: state, github_sha: "b" * 40)
      assert_refused(out, err, st, /dispatched commit/)

      # Dirty source tree refusal.
      File.write(File.join(repo, "dirty.txt"), "untracked\n")
      out, err, st = validate(repo, commit: commit, state: state)
      assert_refused(out, err, st, /not clean/)
      FileUtils.rm(File.join(repo, "dirty.txt"))

      # Existing tag/release conflicts are refused for clean dry-run, but
      # candidate_override allows infrastructure validation and marks it
      # publication-ineligible.
      tag_sha = Digest::SHA1.hexdigest("tag object")
      conflict_state = write_state(File.join(dir, "conflict.json"), {
        "refs" => { "refs/tags/#{TAG}" => { "object" => { "type" => "tag", "sha" => tag_sha } } },
        "tags" => { tag_sha => { "tag" => TAG, "object" => { "type" => "commit", "sha" => commit } } },
        "releases" => [{ "id" => 1, "tag_name" => TAG, "draft" => true }]
      })
      out, err, st = validate(repo, commit: commit, state: conflict_state)
      assert_refused(out, err, st, /already exists/)
      out, err, st = validate(repo, commit: commit, state: conflict_state, candidate_override: true)
      assert st.success?, "candidate override should stage-only pass: #{err}"
      doc = JSON.parse(out)
      assert_equal false, doc.fetch("publication_eligible")
      assert_includes doc.fetch("warnings"), "existing-tag-allowed-only-for-candidate-override"
      out, err, st = validate(repo, commit: commit, state: conflict_state,
                              candidate_override: true, ref: "refs/heads/feature")
      assert st.success?, "candidate override on repository branch should pass: #{err}"
      assert_equal "refs/heads/feature", JSON.parse(out).fetch("ref")
      out, err, st = validate(repo, commit: commit, state: conflict_state,
                              ref: "refs/heads/feature")
      assert_refused(out, err, st, /refs\/heads\/main/)

      # Non-main ancestry refusal.
      git(repo, "checkout", "-q", "--orphan", "other")
      File.write(File.join(repo, "other.txt"), "orphan\n")
      git(repo, "add", "-A")
      git(repo, "commit", "-q", "-m", "orphan")
      orphan = git(repo, "rev-parse", "HEAD")
      out, err, st = validate(repo, commit: orphan, state: state)
      assert_refused(out, err, st, /not an ancestor/)

      # Release-draft refuses candidate_override / non-main ref.
      out, err, st = validate(repo, commit: commit, state: state, mode: "release-draft",
                              candidate_override: true)
      assert_refused(out, err, st, /candidate_override/)
      out, err, st = validate(repo, commit: commit, state: state, mode: "release-draft",
                              ref: "refs/heads/feature")
      assert_refused(out, err, st, /refs\/heads\/main/)
    end
  end

  # INV-002: workflow separation and pinned read-only build/verify jobs.
  def test_workflow_separates_read_only_build_verify_from_authorized_draft_release
    assert_equal ["workflow_dispatch"], triggers.keys
    inputs = triggers.fetch("workflow_dispatch").fetch("inputs")
    assert_equal "dry-run", inputs.dig("mode", "default")
    assert_equal %w[dry-run release-draft], inputs.dig("mode", "options")
    assert_equal false, inputs.dig("candidate_override", "default")
    refute_match(/^  (?:push|pull_request|schedule):/m, workflow_text)
    assert_equal "read", workflow.fetch("permissions").fetch("contents")
    assert_equal false, workflow.fetch("concurrency").fetch("cancel-in-progress")

    jobs = workflow.fetch("jobs")
    %w[build-gem build-native verify-cruby verify-oracle stage].each do |name|
      job = jobs.fetch(name)
      perms = job.fetch("permissions")
      assert_equal "read", perms.fetch("contents"), name
      refute perms.key?("write"), "#{name} must not have write permissions"
      assert_kind_of Integer, job.fetch("timeout-minutes")
      assert_operator job.fetch("timeout-minutes"), :<=, 90
    end
    preflight = jobs.fetch("preflight")
    assert_equal "read", preflight.dig("permissions", "contents")
    assert_equal "read", preflight.dig("permissions", "actions")
    refute preflight.fetch("permissions").key?("write")
    assert_includes jobs.fetch("verify-cruby").dig("strategy", "matrix", "ruby"),
                    "fromJSON(needs.preflight.outputs.ruby_matrix_json)"
    assert_equal "read", jobs.dig("build-native", "permissions", "issues")
    assert_equal "read", jobs.dig("build-native", "permissions", "pull-requests")
    assert_equal "read", jobs.dig("verify-cruby", "permissions", "issues")
    assert_equal "read", jobs.dig("verify-cruby", "permissions", "pull-requests")
    assert_equal "read", jobs.dig("verify-cruby", "permissions", "actions")
    assert_includes workflow_text, "id: gem_artifact"
    assert_includes workflow_text, "release-input-gem-build-%s-"
    assert_equal "${{ needs.preflight.outputs.ruby_development }}",
                 jobs.dig("build-gem", "steps", 1, "with", "ruby-version")
    assert_equal "${{ needs.preflight.outputs.ruby_development }}",
                 jobs.dig("build-native", "steps", 2, "with", "ruby-version")
    assert_equal "${{ needs.preflight.outputs.oracle_version }}",
                 jobs.dig("verify-oracle", "steps", 1, "with", "ruby-version")
    assert_includes workflow_text, "--artifact-root-dir"
    assert_includes workflow_text, "path: ${{ runner.temp }}/downloaded-artifacts"
    refute_includes workflow_text, "merge-multiple: true"
    docs = File.read(File.join(ROOT, "docs/release-candidate.md"))
    assert_includes docs, 'GH_TOKEN="$(gh auth token)"'
    assert_includes docs, "EXPECTED_DIGESTS"
    assert_includes docs, "never shipped in user archives"
    assert_includes docs, "RUN_ATTEMPT"
    assert_equal 2, workflow_text.scan("--allow-live-observation-pin").length
    draft = jobs.fetch("release-draft")
    assert_equal "release", draft.fetch("environment")
    assert_equal "write", draft.dig("permissions", "contents")
    assert_includes draft.fetch("if"), "inputs.mode == 'release-draft'"
    assert_equal ["preflight"], Array(jobs.fetch("staging-check").fetch("needs"))
    assert_includes jobs.fetch("staging-check").fetch("if"), "release-draft"

    uses_refs = workflow_text.scan(/uses:\s*([^\s#]+)/).flatten
    refute_empty uses_refs
    uses_refs.each do |used|
      assert_match(%r{\A[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+@[0-9a-f]{40}\z}, used,
                   "action not pinned to full SHA: #{used}")
    end
    refute_includes workflow_text, "secrets."
    refute_includes workflow_text, "gh release edit"
    refute_includes workflow_text, "--draft=false"
    assert_operator workflow_text.scan("persist-credentials: false").length, :>=, 8
    assert_includes workflow_text, "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"
    assert_includes workflow_text, "ruby/setup-ruby@34b365e1e32b15356c6b9ac5c747c8bcfc9ffd5b"
    ci = File.read(File.join(ROOT, ".github/workflows/ci.yml"))
    setup_refs = workflow_text.scan(%r{ruby/setup-ruby@([^\s#]+)}).flatten +
                 ci.scan(%r{ruby/setup-ruby@([^\s#]+)}).flatten
    assert_equal 1, setup_refs.uniq.length, "setup-ruby pin must match required CI"

    native = jobs.fetch("build-native")
    matrix = native.dig("strategy", "matrix", "include")
    assert_equal %w[linux-x86_64 macos-arm64], matrix.map { |e| e.fetch("target") }.sort
    assert_equal %w[macos-15 ubuntu-24.04], matrix.map { |e| e.fetch("runner") }.sort
    assert_includes workflow_text, "--mask-ruby"
    assert_includes workflow_text, 'if [ "$TARGET" = "macos-arm64" ]; then SMOKE_ARGS+=(--mask-ruby); fi'
    assert_includes workflow_text, "--allow-rebuilt-compiler"
    assert_includes workflow_text, "--compiler-build-info"
    assert_includes workflow_text, "--tag \"$SPINEL_TAG\""
    assert_includes workflow_text, "spinel-build"
    assert_includes workflow_text, "release-staging-${{ github.run_id }}-${{ github.run_attempt }}"
    assert_includes workflow_text, "release-verification-evidence-${{ github.run_id }}-${{ github.run_attempt }}"
    assert_includes workflow_text, "retention-days: 14"
    # Trusted toolbox checkouts are separate from caller-supplied source data.
    checkout_step = lambda do |job_name, path|
      jobs.fetch(job_name).fetch("steps").find do |step|
        step["uses"].to_s.start_with?("actions/checkout@") && step.dig("with", "path") == path
      end
    end
    %w[preflight stage staging-check release-draft].each do |job|
      box = checkout_step.call(job, "toolbox")
      refute_nil box, "#{job} must check out trusted toolbox"
      assert_equal "${{ github.sha }}", box.dig("with", "ref"), job
      assert_equal false, box.dig("with", "persist-credentials"), job
    end
    source_refs = {
      "preflight" => "${{ inputs.source_commit }}",
      "stage" => "${{ needs.preflight.outputs.source_commit }}",
      "release-draft" => "${{ needs.preflight.outputs.source_commit }}"
    }
    source_refs.each do |job, expected_ref|
      src = checkout_step.call(job, "source")
      refute_nil src, "#{job} must check out source under test separately"
      assert_equal expected_ref, src.dig("with", "ref"), job
      assert_equal false, src.dig("with", "persist-credentials"), job
    end
    assert_nil checkout_step.call("staging-check", "source")
    %w[preflight stage staging-check release-draft].each do |job|
      jobs.fetch(job).fetch("steps").each do |step|
        run = step["run"].to_s
        next if run.empty?
        refute_match(%r{(?<!toolbox/)experiments/release/release_candidate\.py}, run,
                     "#{job} must run release_candidate.py from toolbox only")
      end
    end
    preflight_run = jobs.fetch("preflight").fetch("steps").find { |s| s["id"] == "validate" }["run"]
    assert_includes preflight_run, "toolbox/experiments/release/release_candidate.py validate"
    assert_includes preflight_run, "--repo source"
    assert_includes preflight_run, "git -C source fetch"
    stage_run = jobs.fetch("stage").fetch("steps").find { |s| s["run"].to_s.include?("release_candidate.py stage") }["run"]
    assert_includes stage_run, "toolbox/experiments/release/release_candidate.py stage"
    assert_includes stage_run, "--repo source"
    verify_run = jobs.fetch("staging-check").fetch("steps").find { |s| s["run"].to_s.include?("verify-staging") }["run"]
    assert_includes verify_run, "toolbox/experiments/release/release_candidate.py verify-staging"
    publish_run = jobs.fetch("release-draft").fetch("steps").find { |s| s["run"].to_s.include?("publish-draft") }["run"]
    assert_includes publish_run, "toolbox/experiments/release/release_candidate.py publish-draft"
    assert_includes publish_run, "--repo source"
    verify_release_run = jobs.fetch("release-draft").fetch("steps").find { |s| s["run"].to_s.include?("verify-release") }["run"]
    assert_includes verify_release_run, "toolbox/experiments/release/release_candidate.py verify-release"
    assert_includes verify_release_run, "--repo source"
    docs_boundary = File.read(File.join(ROOT, "docs/release-candidate.md"))
    assert_match(%r{never executes release/publish\s+control code from\s+`source_commit`},
                 docs_boundary)
    assert_includes workflow_text, "releases/assets/$asset_id"
    refute_includes workflow_text, 'gh release download "$TAG"'
    assert_operator workflow_text.scan("unset GH_TOKEN GITHUB_TOKEN").length, :>=, 3
    assert_includes workflow_text, 'TOKEN="$GH_TOKEN"'
    assert_includes File.read(File.join(ROOT, "experiments/native-artifacts/run_matrix.sh")),
                    "unset GITHUB_TOKEN GH_TOKEN"
    assert_equal 2, workflow_text.scan(
      'GH_TOKEN="$TOKEN" python3 experiments/upstream-compat/upstream_compat.py sanitize-log'
    ).length
    assert_includes File.read(File.join(ROOT, "experiments/release/smoke_distribution.py")),
                    'os.environ.pop(name, None)'
    docs_text = File.read(File.join(ROOT, "docs/release-candidate.md"))
    assert_includes docs_text, "unset `GH_TOKEN`/`GITHUB_TOKEN`"
    ["issues: read", "pull-requests: read", "actions: read"].each do |token|
      assert_includes docs_text, token
    end
  end

  # INV-003 / INV-004 / INV-008 / INV-010: staging, verification matrix,
  # boundaries, evidence sanitation and tamper/refusal paths.
  def test_stage_and_verify_staging_reject_incomplete_mismatched_or_failed_inputs
    Dir.mktmpdir("dan-release-stage", "/tmp") do |dir|
      repo, commit, tree, toolchain = create_repo(dir)
      st, out, err, staging, evidence, inputs = stage_fixture(
        dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain)
      assert st.success?, "stage failed: #{out} #{err}"
      result = JSON.parse(out)
      assert_equal true, result.fetch("publication_eligible")
      pkg = JSON.parse(File.read(File.join(staging, "approval-package.json")))
      assert_equal pkg.fetch("approval_digest"), result.fetch("approval_digest")
      assert_equal ["SHA256SUMS", "dan-0.2.0.gem", "dan-v0.2.0-linux-x86_64.tar.gz",
                      "dan-v0.2.0-macos-arm64.tar.gz"].sort,
                   Dir.children(File.join(staging, "dist")).sort
      assert_equal ["approval-package.json", "dist"], Dir.children(staging).sort
      boundaries = pkg.dig("verification", "boundaries")
      %w[optional_cruby_mcp native_mcp live_taisan rubygems_org].each do |surface|
        assert_equal "NOT RUN", boundaries.fetch(surface).fetch("status")
        assert_equal false, boundaries.fetch(surface).fetch("status") == "PASS"
      end
      expected_cruby = toolchain.dig("ruby", "compatibility_matrix")
                             .map { |e| "cruby-#{e.fetch('version')}" } +
                       ["oracle-#{toolchain.dig('ruby', 'oracle', 'version')}"]
      assert_equal expected_cruby.sort,
                   pkg.dig("verification", "cruby_regression").map { |e| e.fetch("leg") }.sort
      # Separate sanitized evidence redacts the token and stays bounded.
      evidence_file = File.join(evidence, "cruby-3.4.13/logs/regression.log")
      assert File.file?(evidence_file)
      evidence_text = File.read(evidence_file)
      refute_includes evidence_text, "ghp_secret_marker_12345678"
      assert_includes evidence_text, "[REDACTED]"
      index_sha = sha256_file(File.join(evidence, "evidence-index.json"))
      assert_equal index_sha, pkg.dig("verification", "evidence", "index_sha256")
      refute File.exist?(File.join(staging, "evidence"))

      auth = "authorize-release #{TAG} #{commit} #{pkg.fetch('approval_digest')}"
      out, err, st = run_script("verify-staging", "--staging", staging,
                                "--version", VERSION, "--tag", TAG,
                                "--source-commit", commit,
                                "--require-publication-eligible",
                                "--authorization", auth)
      assert st.success?, "verify-staging failed: #{out} #{err}"
      empty_cwd = File.join(dir, "empty-cwd")
      FileUtils.mkdir_p(empty_cwd)
      out, err, st = run_script("verify-staging", "--staging", staging,
                                "--version", VERSION, "--tag", TAG,
                                "--source-commit", commit,
                                "--require-publication-eligible",
                                "--authorization", auth, cwd: empty_cwd)
      assert st.success?, "verify-staging must not depend on cwd git repo: #{out} #{err}"
      out, err, st = run_script("verify-staging", "--staging", staging,
                                "--version", VERSION, "--tag", TAG,
                                "--source-commit", commit, "--authorization", "wrong")
      assert_refused(out, err, st, /authorization mismatch/)

      # Tampering a staged artifact is refused by verify-staging.
      tampered = File.join(dir, "tampered")
      FileUtils.cp_r(staging, tampered)
      File.open(File.join(tampered, "dist/dan-0.2.0.gem"), "ab") { |f| f.write("x") }
      out, err, st = run_script("verify-staging", "--staging", tampered,
                                "--version", VERSION, "--tag", TAG,
                                "--source-commit", commit)
      assert_refused(out, err, st, /size mismatch|sha mismatch/)

      # Wrong source commit/tag refused.
      out, err, st = run_script("verify-staging", "--staging", staging,
                                "--version", VERSION, "--tag", TAG,
                                "--source-commit", "b" * 40)
      assert_refused(out, err, st, /source_commit mismatch/)

      # Missing verification record refused.
      missing = File.join(dir, "missing")
      FileUtils.cp_r(inputs, missing)
      FileUtils.rm(File.join(missing, "cruby-3.4.13/verification-gem-smoke.json"))
      # Run stage directly on the copied inputs.
      out, err, st = run_script("stage", "--repo", repo, "--version", VERSION,
                                "--tag", TAG, "--source-commit", commit,
                                "--inputs-dir", missing,
                                "--staging-out", File.join(dir, "s2"),
                                "--evidence-out", File.join(dir, "e2"),
                                "--run-id", "123", "--run-attempt", "1",
                                "--run-url", "https://example.invalid/run",
                                "--ref", "refs/heads/main",
                                "--event-name", "workflow_dispatch",
                                "--github-sha", commit, "--now", NOW,
                                "--artifact-id", "gem-build=1",
                                "--artifact-id", "native-macos-arm64=2",
                                "--artifact-id", "native-linux-x86_64=3",
                                "--artifact-id", "cruby-3.4.13=4",
                                "--artifact-id", "cruby-4.0.10=5",
                                "--artifact-id", "cruby-4.1.0=6",
                                "--artifact-id", "oracle-4.1.0=7")
      assert_refused(out, err, st, /missing|No such file/)

      # Failed verification record refused.
      failed = File.join(dir, "failed")
      FileUtils.cp_r(inputs, failed)
      rec_path = File.join(failed, "native-macos-arm64/verification-parity.json")
      rec = JSON.parse(File.read(rec_path))
      rec["result"] = "FAIL"
      write_json_file(rec_path, rec)
      out, err, st = run_script("stage", "--repo", repo, "--version", VERSION,
                                "--tag", TAG, "--source-commit", commit,
                                "--inputs-dir", failed,
                                "--staging-out", File.join(dir, "s3"),
                                "--evidence-out", File.join(dir, "e3"),
                                "--run-id", "123", "--run-attempt", "1",
                                "--run-url", "https://example.invalid/run",
                                "--ref", "refs/heads/main",
                                "--event-name", "workflow_dispatch",
                                "--github-sha", commit, "--now", NOW,
                                "--artifact-id", "gem-build=1",
                                "--artifact-id", "native-macos-arm64=2",
                                "--artifact-id", "native-linux-x86_64=3",
                                "--artifact-id", "cruby-3.4.13=4",
                                "--artifact-id", "cruby-4.0.10=5",
                                "--artifact-id", "cruby-4.1.0=6",
                                "--artifact-id", "oracle-4.1.0=7")
      assert_refused(out, err, st, /native parity failed/)

      # Build record from a different run attempt is refused.
      wrong_run = File.join(dir, "wrong-run")
      FileUtils.cp_r(inputs, wrong_run)
      rec_path = File.join(wrong_run, "gem-build/build-record.json")
      rec = JSON.parse(File.read(rec_path))
      rec["run_attempt"] = "2"
      write_json_file(rec_path, rec)
      out, err, st = run_script("stage", "--repo", repo, "--version", VERSION,
                                "--tag", TAG, "--source-commit", commit,
                                "--inputs-dir", wrong_run,
                                "--staging-out", File.join(dir, "s-wrong-run"),
                                "--evidence-out", File.join(dir, "e-wrong-run"),
                                "--run-id", "123", "--run-attempt", "1",
                                "--run-url", "https://example.invalid/run",
                                "--ref", "refs/heads/main",
                                "--event-name", "workflow_dispatch",
                                "--github-sha", commit, "--now", NOW,
                                "--artifact-id", "gem-build=1",
                                "--artifact-id", "native-macos-arm64=2",
                                "--artifact-id", "native-linux-x86_64=3",
                                "--artifact-id", "cruby-3.4.13=4",
                                "--artifact-id", "cruby-4.0.10=5",
                                "--artifact-id", "cruby-4.1.0=6",
                                "--artifact-id", "oracle-4.1.0=7")
      assert_refused(out, err, st, /run id\/attempt mismatch/)

      # Verification-only executable in a user archive refused.
      bad_inputs = File.join(dir, "bad-inputs")
      FileUtils.cp_r(inputs, bad_inputs)
      archive = File.join(bad_inputs, "native-linux-x86_64/dan-v#{VERSION}-linux-x86_64.tar.gz")
      root = "dan-v#{VERSION}-linux-x86_64"
      write_tar_gz(archive, {
        "#{root}/PROVENANCE.json" => "{}",
        "#{root}/github-smoke" => "#!/bin/sh\nexit 0\n"
      })
      build = JSON.parse(File.read(File.join(bad_inputs, "native-linux-x86_64/build-record.json")))
      build["artifact"]["sha256"] = sha256_file(archive)
      build["artifact"]["size"] = File.size(archive)
      write_json_file(File.join(bad_inputs, "native-linux-x86_64/build-record.json"), build)
      out, err, st = run_script("stage", "--repo", repo, "--version", VERSION,
                                "--tag", TAG, "--source-commit", commit,
                                "--inputs-dir", bad_inputs,
                                "--staging-out", File.join(dir, "s4"),
                                "--evidence-out", File.join(dir, "e4"),
                                "--run-id", "123", "--run-attempt", "1",
                                "--run-url", "https://example.invalid/run",
                                "--ref", "refs/heads/main",
                                "--event-name", "workflow_dispatch",
                                "--github-sha", commit, "--now", NOW,
                                "--artifact-id", "gem-build=1",
                                "--artifact-id", "native-macos-arm64=2",
                                "--artifact-id", "native-linux-x86_64=3",
                                "--artifact-id", "cruby-3.4.13=4",
                                "--artifact-id", "cruby-4.0.10=5",
                                "--artifact-id", "cruby-4.1.0=6",
                                "--artifact-id", "oracle-4.1.0=7")
      assert_refused(out, err, st, /verification-only/)

      # Archive path traversal is refused even when prefixed with the root.
      traversal_inputs = File.join(dir, "traversal-inputs")
      FileUtils.cp_r(inputs, traversal_inputs)
      tarchive = File.join(traversal_inputs, "native-linux-x86_64",
                            "dan-v#{VERSION}-linux-x86_64.tar.gz")
      root = "dan-v#{VERSION}-linux-x86_64"
      write_tar_gz(tarchive, {
        "#{root}/PROVENANCE.json" => "{}",
        "#{root}/../evil" => "bad"
      })
      tbuild = JSON.parse(File.read(File.join(traversal_inputs, "native-linux-x86_64/build-record.json")))
      tbuild["artifact"]["sha256"] = sha256_file(tarchive)
      tbuild["artifact"]["size"] = File.size(tarchive)
      write_json_file(File.join(traversal_inputs, "native-linux-x86_64/build-record.json"), tbuild)
      out, err, st = run_script("stage", "--repo", repo, "--version", VERSION,
                                "--tag", TAG, "--source-commit", commit,
                                "--inputs-dir", traversal_inputs,
                                "--staging-out", File.join(dir, "s5"),
                                "--evidence-out", File.join(dir, "e5"),
                                "--run-id", "123", "--run-attempt", "1",
                                "--run-url", "https://example.invalid/run",
                                "--ref", "refs/heads/main",
                                "--event-name", "workflow_dispatch",
                                "--github-sha", commit, "--now", NOW,
                                "--artifact-id", "gem-build=1",
                                "--artifact-id", "native-macos-arm64=2",
                                "--artifact-id", "native-linux-x86_64=3",
                                "--artifact-id", "cruby-3.4.13=4",
                                "--artifact-id", "cruby-4.0.10=5",
                                "--artifact-id", "cruby-4.1.0=6",
                                "--artifact-id", "oracle-4.1.0=7")
      assert_refused(out, err, st, /unsafe path segment/)
    end
  end

  # INV-008 / INV-010: full CRuby matrix, NOT RUN boundaries and artifact-list
  # staging input provenance.
  def test_stage_requires_full_matrix_and_preserves_not_run_boundaries
    Dir.mktmpdir("dan-release-matrix", "/tmp") do |dir|
      repo, commit, tree, toolchain = create_repo(dir)
      st, out, err, staging, evidence, = stage_fixture(
        dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain,
        artifact_list_json: true)
      assert st.success?, "stage failed: #{out} #{err}"
      pkg = JSON.parse(File.read(File.join(staging, "approval-package.json")))
      matrix = toolchain.dig("ruby", "compatibility_matrix").map { |e| e.fetch("version") }
      assert_equal matrix.sort,
                   pkg.dig("verification", "gem_smoke").map { |e| e.fetch("runtime_version") }.sort
      expected_legs = matrix.map { |v| "cruby-#{v}" } +
                      ["oracle-#{toolchain.dig('ruby', 'oracle', 'version')}"]
      assert_equal expected_legs.sort,
                   pkg.dig("verification", "cruby_regression").map { |e| e.fetch("leg") }.sort
      %w[optional_cruby_mcp native_mcp live_taisan rubygems_org].each do |surface|
        assert_equal "NOT RUN",
                     pkg.dig("verification", "boundaries", surface, "status")
      end
      input_ids = pkg.dig("staging", "input_artifacts")
      expected_keys = ["gem-build", "native-macos-arm64", "native-linux-x86_64"] +
                      matrix.map { |v| "cruby-#{v}" } +
                      ["oracle-#{toolchain.dig('ruby', 'oracle', 'version')}"]
      assert_equal expected_keys.sort, input_ids.keys.sort
      assert input_ids.values.all? { |v| v.to_s.match?(/\A\d+\z/) }
      assert File.file?(File.join(evidence, "evidence-index.json"))
    end
  end

  def test_stage_selects_highest_attempt_artifacts_without_mixing_keys
    Dir.mktmpdir("dan-release-mixed-attempts", "/tmp") do |dir|
      repo, commit, tree, toolchain = create_repo(dir)
      st, _out, err, _staging, _evidence, inputs = stage_fixture(
        dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain)
      assert st.success?, err
      keys = ["gem-build", "native-macos-arm64", "native-linux-x86_64"] +
             toolchain.dig("ruby", "compatibility_matrix").map { |e| "cruby-#{e.fetch('version')}" } +
             ["oracle-#{toolchain.dig('ruby', 'oracle', 'version')}"]
      downloads = File.join(dir, "downloads")
      artifacts = []
      keys.each_with_index do |key, idx|
        attempt = key == "native-macos-arm64" ? 3 : 1
        name = "release-input-#{key}-123-#{attempt}"
        dest = File.join(downloads, name, key)
        FileUtils.mkdir_p(File.dirname(dest))
        FileUtils.cp_r(File.join(inputs, key), dest)
        if key == "native-macos-arm64"
          rec_path = File.join(dest, "build-record.json")
          rec = JSON.parse(File.read(rec_path))
          rec["run_attempt"] = "3"
          write_json_file(rec_path, rec)
        end
        artifacts << { "id" => 500 + idx, "name" => name, "expired" => false }
      end
      # An expired higher attempt is ignored in favour of the non-expired one.
      artifacts << { "id" => 600, "name" => "release-input-gem-build-123-2",
                     "expired" => true }
      list_path = File.join(dir, "artifacts.json")
      write_json_file(list_path, { "artifacts" => artifacts })
      staging = File.join(dir, "staging-mixed")
      evidence = File.join(dir, "evidence-mixed")
      out, err, st = run_script("stage", "--repo", repo, "--version", VERSION,
                                "--tag", TAG, "--source-commit", commit,
                                "--artifact-root-dir", downloads,
                                "--artifact-list-json", list_path,
                                "--staging-out", staging,
                                "--evidence-out", evidence,
                                "--run-id", "123", "--run-attempt", "3",
                                "--run-url", "https://example.invalid/run",
                                "--ref", "refs/heads/main",
                                "--event-name", "workflow_dispatch",
                                "--github-sha", commit, "--now", NOW)
      assert st.success?, "mixed attempt staging failed: #{out} #{err}"
      pkg = JSON.parse(File.read(File.join(staging, "approval-package.json")))
      details = pkg.dig("staging", "input_artifact_details")
      assert_equal 3, details.fetch("native-macos-arm64").fetch("attempt")
      assert_equal 1, details.fetch("gem-build").fetch("attempt")
      assert_equal "release-input-native-macos-arm64-123-3",
                   details.fetch("native-macos-arm64").fetch("name")
    end
  end

  def test_stage_sanitizes_and_bounds_separate_evidence_and_redacts_secrets
    Dir.mktmpdir("dan-release-evidence", "/tmp") do |dir|
      repo, commit, tree, toolchain = create_repo(dir)
      secret = "ghp_secret_marker_abcdefgh123456"
      st, _out, err, staging, evidence, = stage_fixture(
        dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain,
        evidence_secret: secret)
      assert st.success?, err
      refute_includes Dir[File.join(evidence, "**/*")].select { |p| File.file?(p) }
        .map { |p| File.read(p) }.join("\n"), secret
      assert_includes File.read(File.join(evidence, "cruby-3.4.13/logs/regression.log")),
                      "[REDACTED]"
      refute File.exist?(File.join(staging, "evidence"))
      pkg = JSON.parse(File.read(File.join(staging, "approval-package.json")))
      assert_equal sha256_file(File.join(evidence, "evidence-index.json")),
                   pkg.dig("verification", "evidence", "index_sha256")
    end
  end

  def test_approval_digest_binds_exact_bytes_and_detects_staging_tamper
    Dir.mktmpdir("dan-release-digest", "/tmp") do |dir|
      repo, commit, tree, toolchain = create_repo(dir)
      st, out, err, staging, _evidence, = stage_fixture(
        dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain)
      assert st.success?, err
      pkg = JSON.parse(File.read(File.join(staging, "approval-package.json")))
      digest = pkg.fetch("approval_digest")
      refute_equal sha256_text(VERSION), digest
      refute_equal sha256_text(TAG), digest
      # Editing the approval package without recomputing/reauthorizing the
      # digest is refused by verify-staging.
      tampered_pkg = File.join(dir, "tampered-package")
      FileUtils.cp_r(staging, tampered_pkg)
      pkg_path = File.join(tampered_pkg, "approval-package.json")
      pkg2 = JSON.parse(File.read(pkg_path))
      pkg2["artifacts"]["dan-#{VERSION}.gem"]["sha256"] = "0" * 64
      write_json_file(pkg_path, pkg2)
      out, err, st = run_script("verify-staging", "--staging", tampered_pkg,
                                "--version", VERSION, "--tag", TAG,
                                "--source-commit", commit)
      assert_refused(out, err, st, /approval package digest mismatch|artifact sha invalid/)
      # Recomputing the digest over the changed package also cannot match the
      # stored authorization digest.
      digest_program = <<~'PY'
        import importlib.util, json, sys
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location("rc", sys.argv[1])
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        doc = json.load(open(sys.argv[2], encoding="utf-8"))
        print(mod.compute_approval_digest(doc))
      PY
      out, err, st = Open3.capture3("python3", "-B", "-c", digest_program, SCRIPT, pkg_path)
      assert st.success?, err
      refute_equal digest, out.strip

      # Candidate override is staged but never publication eligible.
      override_dir = File.join(dir, "override")
      st, _out, _err, override_staging, = stage_fixture(
        override_dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain,
        candidate_override: true)
      assert st.success?
      opkg = JSON.parse(File.read(File.join(override_staging, "approval-package.json")))
      assert_equal false, opkg.fetch("publication_eligible")
      assert_includes opkg.fetch("eligibility_reasons"), "candidate-override-dry-run"
      out, err, st = run_script("verify-staging", "--staging", override_staging,
                                "--version", VERSION, "--tag", TAG,
                                "--source-commit", commit,
                                "--require-publication-eligible")
      assert_refused(out, err, st, /not publication eligible/)
    end
  end

  def test_release_draft_rejects_stale_missing_or_untrusted_staging_run
    Dir.mktmpdir("dan-release-staging-run", "/tmp") do |dir|
      repo, commit, _tree, _toolchain = create_repo(dir)
      state_path = File.join(dir, "state.json")
      base_run = {
        "id" => 55,
        "path" => ".github/workflows/release-candidate.yml",
        "event" => "workflow_dispatch",
        "status" => "completed",
        "conclusion" => "success",
        "head_sha" => commit,
        "head_branch" => "main",
        "created_at" => "2026-01-01T00:00:00Z",
        "updated_at" => "2026-01-01T00:30:00Z"
      }
      base_artifact = {
        "id" => 777,
        "run_id" => 55,
        "name" => "release-staging-55-1",
        "expired" => false,
        "size_in_bytes" => 12345,
        "created_at" => "2026-01-01T00:30:00Z"
      }
      write_state(state_path, { "runs" => { "55" => base_run },
                                "artifacts" => [base_artifact] })
      out, err, st = validate(repo, commit: commit, state: state_path,
                              mode: "release-draft", staging_run_id: "55",
                              staging_artifact_name: "release-staging-55-1")
      assert st.success?, "valid release-draft preflight failed: #{out} #{err}"
      validated = JSON.parse(out)
      assert_equal true, validated.fetch("valid")
      assert_equal 12345, validated.dig("staging_run", "artifact_size")

      bad_cases = [
        [{ "conclusion" => "failure" }, /successful/],
        [{ "event" => "push" }, /workflow_dispatch/],
        [{ "path" => ".github/workflows/other.yml" }, /release-candidate/],
        [{ "head_branch" => "feature" }, /from main/],
        [{ "head_sha" => "b" * 40 }, /head_sha/],
        [{ "created_at" => "2025-12-01T00:00:00Z" }, /stale/],
      ]
      bad_cases.each do |changes, pattern|
        run = base_run.merge(changes)
        write_state(state_path, { "runs" => { "55" => run },
                                  "artifacts" => [base_artifact] })
        out, err, st = validate(repo, commit: commit, state: state_path,
                                mode: "release-draft", staging_run_id: "55",
                                staging_artifact_name: "release-staging-55-1")
        assert_refused(out, err, st, pattern)
      end
      write_state(state_path, { "runs" => { "55" => base_run },
                                "artifacts" => [base_artifact.merge("expired" => true)] })
      out, err, st = validate(repo, commit: commit, state: state_path,
                              mode: "release-draft", staging_run_id: "55",
                              staging_artifact_name: "release-staging-55-1")
      assert_refused(out, err, st, /expired/)
      write_state(state_path, { "runs" => { "55" => base_run }, "artifacts" => [] })
      out, err, st = validate(repo, commit: commit, state: state_path,
                              mode: "release-draft", staging_run_id: "55",
                              staging_artifact_name: "release-staging-55-1")
      assert_refused(out, err, st, /not found/)
    end
  end

  # INV-005 / INV-007: exact authorization, idempotent recovery and conflicts.
  def test_publish_draft_requires_exact_byte_bound_authorization
    Dir.mktmpdir("dan-release-auth", "/tmp") do |dir|
      repo, commit, tree, toolchain = create_repo(dir)
      st, _out, err, staging, = stage_fixture(
        dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain)
      assert st.success?, err
      pkg = JSON.parse(File.read(File.join(staging, "approval-package.json")))
      state = write_state(File.join(dir, "state.json"), {})
      auth = "authorize-release #{TAG} #{commit} #{pkg.fetch('approval_digest')}"
      base = ["publish-draft", "--staging", staging, "--repo", repo,
              "--version", VERSION, "--tag", TAG, "--source-commit", commit,
              "--staging-run-id", "123", "--staging-artifact-name", "release-staging-123-1",
              "--repository", "ttbc-dev/dan", "--api-state", state, "--execute"]

      [
        [[], /authorization mismatch/],
        [["--authorization", "authorize-release #{TAG} #{commit} #{'0' * 64}"], /authorization mismatch/],
        [["--authorization", "authorize-release v0.2.0 #{commit} dry-run-only"], /authorization mismatch/],
        [["--authorization", "authorize-release #{TAG} #{'a' * 40} #{pkg.fetch('approval_digest')}"], /authorization mismatch/],
      ].each do |extra, pattern|
        out, err, status = run_script(*(base + extra))
        assert_refused(out, err, status, pattern)
        assert_empty read_state(state).fetch("releases", [])
      end

      # A package from candidate override is never publishable even with a
      # syntactically exact authorization digest.
      override_dir = File.join(dir, "override")
      st, _o, err, override_staging, = stage_fixture(
        override_dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain,
        candidate_override: true)
      assert st.success?, err
      opkg = JSON.parse(File.read(File.join(override_staging, "approval-package.json")))
      oa = "authorize-release #{TAG} #{commit} #{opkg.fetch('approval_digest')}"
      out, err, status = run_script("publish-draft", "--staging", override_staging,
                                    "--repo", repo, "--version", VERSION, "--tag", TAG,
                                    "--source-commit", commit,
                                    "--staging-run-id", "123",
                                    "--staging-artifact-name", "release-staging-123-1",
                                    "--repository", "ttbc-dev/dan",
                                    "--api-state", state, "--execute",
                                    "--authorization", oa)
      assert_refused(out, err, status, /not publication eligible/)

      # Changed source after approval refused.
      dirty_repo = File.join(dir, "repo2")
      FileUtils.cp_r(repo, dirty_repo)
      File.write(File.join(dirty_repo, "docs/release-notes-v#{VERSION}.md"), "changed\n")
      git(dirty_repo, "add", "-A")
      git(dirty_repo, "commit", "-q", "-m", "changed")
      out, err, status = run_script("publish-draft", "--staging", staging,
                                    "--repo", dirty_repo, "--version", VERSION, "--tag", TAG,
                                    "--source-commit", commit,
                                    "--staging-run-id", "123",
                                    "--staging-artifact-name", "release-staging-123-1",
                                    "--repository", "ttbc-dev/dan",
                                    "--api-state", state, "--execute",
                                    "--authorization", auth)
      assert_refused(out, err, status, /does not match requested source_commit/)

      # Exact authorization succeeds and creates annotated tag + draft only.
      out, err, status = run_script(*(base + ["--authorization", auth]))
      assert status.success?, "publish draft failed: #{out} #{err}"
      result = JSON.parse(out)
      assert_equal "PASS", result.fetch("result")
      assert_equal true, result.fetch("release_draft")
      assert_equal false, result.fetch("final_published")
      state_doc = read_state(state)
      assert_equal 1, state_doc.fetch("tags").length
      ref = state_doc.dig("refs", "refs/tags/#{TAG}")
      assert_equal "tag", ref.dig("object", "type")
      tag_obj = state_doc.dig("tags", ref.dig("object", "sha"))
      assert_equal commit, tag_obj.dig("object", "sha")
      release = state_doc.fetch("releases").first
      assert_equal true, release.fetch("draft")
      assert_equal TAG, release.fetch("tag_name")
      assert_equal "Dan #{TAG}", release.fetch("name")
      assert_equal File.read(File.join(repo, "docs/release-notes-v#{VERSION}.md")),
                   release.fetch("body")
      assets = state_doc.fetch("assets").map { |a| a.fetch("name") }.sort
      assert_equal %w[SHA256SUMS dan-0.2.0.gem dan-v0.2.0-linux-x86_64.tar.gz
                      dan-v0.2.0-macos-arm64.tar.gz].sort, assets
      state_doc.fetch("assets").each do |asset|
        path = File.join(staging, "dist", asset["name"])
        assert_equal sha256_file(path), asset["digest"].sub("sha256:", "")
      end
    end
  end

  def test_publish_draft_idempotent_recovery_and_conflict_refusals
    Dir.mktmpdir("dan-release-recovery", "/tmp") do |dir|
      repo, commit, tree, toolchain = create_repo(dir)
      st, _out, err, staging, = stage_fixture(
        dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain)
      assert st.success?, err
      pkg = JSON.parse(File.read(File.join(staging, "approval-package.json")))
      state = write_state(File.join(dir, "state.json"), {})
      auth = "authorize-release #{TAG} #{commit} #{pkg.fetch('approval_digest')}"
      base = ["publish-draft", "--staging", staging, "--repo", repo,
              "--version", VERSION, "--tag", TAG, "--source-commit", commit,
              "--staging-run-id", "123", "--staging-artifact-name", "release-staging-123-1",
              "--repository", "ttbc-dev/dan", "--api-state", state, "--execute",
              "--authorization", auth]

      out, err, status = run_script(*base)
      assert status.success?, err
      first = read_state(state)
      tag_sha = first.dig("refs", "refs/tags/#{TAG}", "object", "sha")
      first.fetch("releases").first.fetch("id")
      asset_ids = first.fetch("assets").map { |a| [a["name"], a["id"]] }.to_h

      # Exact rerun is idempotent: tag reused, draft resumed, no duplicate.
      out, err, status = run_script(*base)
      assert status.success?, "idempotent rerun failed: #{out} #{err}"
      rerun = JSON.parse(out)
      assert_equal "reused", rerun.fetch("tag_action")
      assert_equal "resumed", rerun.fetch("release_action")
      second = read_state(state)
      assert_equal tag_sha, second.dig("refs", "refs/tags/#{TAG}", "object", "sha")
      assert_equal 1, second.fetch("tags").length
      assert_equal 1, second.fetch("releases").length
      assert_equal asset_ids, second.fetch("assets").map { |a| [a["name"], a["id"]] }.to_h

      # Partial draft failure recovery: missing assets are uploaded, existing
      # matching bytes are never overwritten.
      partial = read_state(state)
      partial["assets"] = partial["assets"].reject { |a| a["name"] == "dan-0.2.0.gem" }
      write_state(state, partial)
      out, err, status = run_script(*base)
      assert status.success?, "partial resume failed: #{out} #{err}"
      resumed = read_state(state)
      assert_equal 4, resumed.fetch("assets").length
      resumed_assets = resumed.fetch("assets").map { |a| [a["name"], a["id"]] }.to_h
      # Surviving asset ids/bytes unchanged; only missing asset got a new id.
      %w[SHA256SUMS dan-v0.2.0-linux-x86_64.tar.gz dan-v0.2.0-macos-arm64.tar.gz].each do |name|
        assert_equal asset_ids[name], resumed_assets[name]
      end
      refute_equal asset_ids["dan-0.2.0.gem"], resumed_assets["dan-0.2.0.gem"]

      # Mismatched existing draft asset bytes/size fail closed without overwrite.
      valid_state = read_state(state)
      corrupt = JSON.parse(JSON.generate(valid_state))
      corrupt["assets"].find { |a| a["name"] == "SHA256SUMS" }["size"] += 1
      write_state(state, corrupt)
      before = read_state(state)
      out, err, status = run_script(*base)
      assert_refused(out, err, status, /existing draft asset size mismatch/)
      assert_equal JSON.generate(before), JSON.generate(read_state(state))

      # Missing GitHub asset digest is not treated as a match.
      no_digest = JSON.parse(JSON.generate(valid_state))
      no_digest["assets"].find { |a| a["name"] == "SHA256SUMS" }["digest"] = nil
      write_state(state, no_digest)
      out, err, status = run_script(*base)
      assert_refused(out, err, status, /existing draft asset digest mismatch/)

      # Existing published (non-draft) release refuses to overwrite.
      published = JSON.parse(JSON.generate(valid_state))
      published["releases"].first["draft"] = false
      write_state(state, published)
      out, err, status = run_script(*base)
      assert_refused(out, err, status, /published release/)

      # Existing lightweight tag or wrong-target annotated tag refused.
      fresh = write_state(File.join(dir, "light.json"), {
        "refs" => { "refs/tags/#{TAG}" => { "object" => { "type" => "commit", "sha" => commit } } }
      })
      args = base.dup
      args[args.index("--api-state") + 1] = fresh
      out, err, status = run_script(*args)
      assert_refused(out, err, status, /lightweight/)

      bad_sha = Digest::SHA1.hexdigest("bad tag")
      wrong = write_state(File.join(dir, "wrong.json"), {
        "refs" => { "refs/tags/#{TAG}" => { "object" => { "type" => "tag", "sha" => bad_sha } } },
        "tags" => { bad_sha => { "tag" => TAG,
                                 "object" => { "type" => "commit", "sha" => "b" * 40 } } }
      })
      args = base.dup
      args[args.index("--api-state") + 1] = wrong
      out, err, status = run_script(*args)
      assert_refused(out, err, status, /points at/)

      # Published release with missing tag must fail before creating a tag.
      orphan_pub = write_state(File.join(dir, "orphan-pub.json"), {
        "releases" => [{ "id" => 9, "tag_name" => TAG, "draft" => false,
                         "name" => "Dan #{TAG}", "body" => "" }]
      })
      args = base.dup
      args[args.index("--api-state") + 1] = orphan_pub
      out, err, status = run_script(*args)
      assert_refused(out, err, status, /published release/)
      assert_empty read_state(orphan_pub).fetch("refs", {})
      assert_empty read_state(orphan_pub).fetch("tags", {})

      # Orphan draft with missing tag refuses without creating a tag.
      orphan_draft = write_state(File.join(dir, "orphan-draft.json"), {
        "releases" => [{ "id" => 9, "tag_name" => TAG, "draft" => true,
                         "name" => "Dan #{TAG}",
                         "body" => File.read(File.join(repo, "docs/release-notes-v#{VERSION}.md")) }]
      })
      args = base.dup
      args[args.index("--api-state") + 1] = orphan_draft
      out, err, status = run_script(*args)
      assert_refused(out, err, status, /no matching annotated tag/)
      assert_empty read_state(orphan_draft).fetch("refs", {})
      assert_empty read_state(orphan_draft).fetch("tags", {})
    end
  end

  # INV-011: pre/post publication verification.
  def test_verify_release_checks_annotated_tag_notes_assets_and_checksums
    Dir.mktmpdir("dan-release-verify", "/tmp") do |dir|
      repo, commit, tree, toolchain = create_repo(dir)
      st, _out, err, staging, = stage_fixture(
        dir, repo: repo, commit: commit, tree: tree, toolchain: toolchain)
      assert st.success?, err
      pkg = JSON.parse(File.read(File.join(staging, "approval-package.json")))
      state = write_state(File.join(dir, "state.json"), {})
      auth = "authorize-release #{TAG} #{commit} #{pkg.fetch('approval_digest')}"
      out, err, status = run_script(
        "publish-draft", "--staging", staging, "--repo", repo,
        "--version", VERSION, "--tag", TAG, "--source-commit", commit,
        "--staging-run-id", "123", "--staging-artifact-name", "release-staging-123-1",
        "--repository", "ttbc-dev/dan", "--api-state", state, "--execute",
        "--authorization", auth)
      assert status.success?, err

      downloads = File.join(dir, "downloads")
      FileUtils.mkdir_p(downloads)
      Dir[File.join(staging, "dist/*")].each { |path| FileUtils.cp(path, downloads) }
      verify = ["verify-release", "--approval-package", File.join(staging, "approval-package.json"),
                "--version", VERSION, "--tag", TAG, "--source-commit", commit,
                "--repo", repo, "--repository", "ttbc-dev/dan",
                "--api-state", state, "--download-dir", downloads]

      out, err, status = run_script(*(verify + ["--expect", "draft"]))
      assert status.success?, "verify-release draft failed: #{out} #{err}"
      result = JSON.parse(out)
      assert_equal "PASS", result.fetch("result")
      assert_equal "draft", result.fetch("release_state")
      assert_equal 4, result.fetch("assets_verified").length

      out, err, status = run_script(*(verify + ["--expect", "published"]))
      assert_refused(out, err, status, /draft state mismatch/)

      # Published release verification passes when API state is published.
      pub_state = read_state(state)
      pub_state["releases"].first["draft"] = false
      write_state(state, pub_state)
      out, err, status = run_script(*(verify + ["--expect", "published"]))
      assert status.success?, "verify-release published failed: #{out} #{err}"

      # Downloaded byte mismatch refused.
      bad_dl = File.join(dir, "bad-downloads")
      FileUtils.cp_r(downloads, bad_dl)
      File.open(File.join(bad_dl, "dan-#{VERSION}.gem"), "ab") { |f| f.write("x") }
      args = verify.dup
      args[args.index("--download-dir") + 1] = bad_dl
      out, err, status = run_script(*(args + ["--expect", "published"]))
      assert_refused(out, err, status, /downloaded file size mismatch|downloaded file sha mismatch/)

      # Missing / extra downloaded files refused.
      missing_dl = File.join(dir, "missing-downloads")
      FileUtils.mkdir_p(missing_dl)
      Dir[File.join(downloads, "*")].reject { |p| p.end_with?("SHA256SUMS") }.each do |path|
        FileUtils.cp(path, missing_dl)
      end
      args = verify.dup
      args[args.index("--download-dir") + 1] = missing_dl
      out, err, status = run_script(*(args + ["--expect", "published"]))
      assert_refused(out, err, status, /downloaded asset files differ/)
      FileUtils.cp(File.join(downloads, "SHA256SUMS"), missing_dl)
      File.write(File.join(missing_dl, "extra.txt"), "x\n")
      out, err, status = run_script(*(args + ["--expect", "published"]))
      assert_refused(out, err, status, /downloaded asset files differ/)

      # Release asset metadata without a digest is refused even if the
      # downloaded bytes match.
      no_digest_state = read_state(state)
      no_digest_state["assets"].find { |a| a["name"] == "SHA256SUMS" }["digest"] = nil
      no_digest_path = write_state(File.join(dir, "no-digest.json"), no_digest_state)
      args = verify.dup
      args[args.index("--api-state") + 1] = no_digest_path
      out, err, status = run_script(*(args + ["--expect", "published"]))
      assert_refused(out, err, status, /release asset digest mismatch/)

      # Release notes/body changed refused.
      tampered_state = read_state(state)
      tampered_state["releases"].first["body"] += " tampered"
      tampered_path = write_state(File.join(dir, "tampered-body.json"), tampered_state)
      args = verify.dup
      args[args.index("--api-state") + 1] = tampered_path
      out, err, status = run_script(*(args + ["--expect", "published"]))
      assert_refused(out, err, status, /release notes body hash mismatch/)

      # Wrong tag target refused.
      wrong_state = read_state(state)
      wrong_state["tags"].values.first["object"]["sha"] = "b" * 40
      wrong_path = write_state(File.join(dir, "wrong-tag.json"), wrong_state)
      args = verify.dup
      args[args.index("--api-state") + 1] = wrong_path
      out, err, status = run_script(*(args + ["--expect", "published"]))
      assert_refused(out, err, status, /annotated tag target mismatch/)
    end
  end

  # INV-009: compiler build info validation and tooling flag contract.
  def test_compiler_build_info_is_validated_and_pinned_to_toolchain_source
    toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
    spinel = toolchain.fetch("spinel")
    good = {
      "schema" => "dan.upstream-compat-spinel-build/v1",
      "requested_sha" => spinel["commit"], "commit" => spinel["commit"],
      "binary_sha256" => "a" * 64,
      "version_output" => "spinel #{spinel['tag']} (#{spinel['commit'][0, 8]}) [test clang]"
    }
    program = <<~'PY'
      import importlib.util, json, sys
      sys.dont_write_bytecode = True
      spec = importlib.util.spec_from_file_location("rc", sys.argv[1])
      mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
      toolchain = json.load(open(sys.argv[2], encoding="utf-8"))
      good = json.load(open(sys.argv[3], encoding="utf-8"))
      results = {}
      actual_sha = good["binary_sha256"]
      def check(name, doc):
          try:
              mod.validate_compiler_build_info(doc, toolchain, actual_sha)
              results[name] = "PASS"
          except mod.Refusal:
              results[name] = "REFUSED"
      check("good", good)
      for name, mutate in (
          ("wrong_commit", lambda d: d.update(commit="b" * 40)),
          ("wrong_requested", lambda d: d.update(requested_sha="b" * 40)),
          ("wrong_binary", lambda d: d.update(binary_sha256="b" * 64)),
          ("wrong_version", lambda d: d.update(version_output="spinel other")),
          ("wrong_tag", lambda d: d.update(version_output="spinel 1999.01.01 (355f03cb)")),
      ):
          doc = json.loads(json.dumps(good)); mutate(doc); check(name, doc)
      print(json.dumps(results, sort_keys=True))
    PY
    Dir.mktmpdir("dan-compiler-info", "/tmp") do |dir|
      good_path = File.join(dir, "good.json")
      File.write(good_path, JSON.generate(good))
      out, err, st = Open3.capture3("python3", "-B", "-c", program, SCRIPT,
                                    File.join(ROOT, "toolchain.json"), good_path)
      assert st.success?, err
      result = JSON.parse(out)
      assert_equal "PASS", result.fetch("good")
      %w[wrong_commit wrong_requested wrong_binary wrong_version wrong_tag].each do |name|
        assert_equal "REFUSED", result.fetch(name), name
      end

      # Real API mode uses GitHub's tags/<tag> reference path without refs/.
      url_program = <<~'PY'
        import importlib.util, json, sys
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location("rc", sys.argv[1])
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        api = mod.GitHubAPI("o/r", token="x")
        seen = {}
        def fake(method, url, body=None, raw=False, headers=None, allowed_status=()):
            seen["method"] = method; seen["url"] = url
            return {"ref": "refs/tags/v1", "object": {"type": "tag", "sha": "a" * 40}}
        api._request = fake
        ref = api.get_ref("v1")
        print(json.dumps({"ref": ref["ref"], "url": seen["url"]}))
      PY
      out, err, st = Open3.capture3("python3", "-B", "-c", url_program, SCRIPT)
      assert st.success?, err
      url_result = JSON.parse(out)
      assert_equal "https://api.github.com/repos/o/r/git/ref/tags/v1",
                   url_result.fetch("url")

      release_program = <<~'PY'
        import importlib.util, json, sys
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location("rc", sys.argv[1])
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        api = mod.GitHubAPI("o/r", token="x")
        seen = []
        def fake(method, url, body=None, raw=False, headers=None, allowed_status=()):
            seen.append((method, url))
            if url.endswith("/releases?per_page=100&page=1"):
                return [{"id": 2, "tag_name": "v1", "draft": True}]
            return []
        api._request = fake
        release = api.get_release_by_tag("v1")
        print(json.dumps({"id": release["id"], "url": seen[0][1]}))
      PY
      out, err, st = Open3.capture3("python3", "-B", "-c", release_program, SCRIPT)
      assert st.success?, err
      release_result = JSON.parse(out)
      assert_equal 2, release_result.fetch("id")
      assert_equal "https://api.github.com/repos/o/r/releases?per_page=100&page=1",
                   release_result.fetch("url")

      run_matrix = File.join(ROOT, "experiments/native-artifacts/run_matrix.sh")
      rm_outdir = File.join(dir, "rm-out")
      rm_stage = File.join(dir, "rm-stage")
      _o, err, st = Open3.capture3(
        run_matrix, "--leg", "oracle", "--ruby", "/bin/true", "--github",
        "--repo", ROOT, "--stage", rm_stage, "--outdir", rm_outdir,
        "--compiler-build-info", good_path)
      assert_equal 64, st.exitstatus, err
      assert_includes err, "--compiler-build-info is only valid with --native-dir"
      assert_includes File.read(File.join(ROOT, "experiments/release/smoke_distribution.py")),
                      'bi.get("schema") == "dan.upstream-compat-spinel-build/v1"'

      # build_spinel --tag rejects unsafe tag input before fetching/building.
      spinel_builder = File.join(ROOT, "experiments/upstream-compat/build_spinel.sh")
      _o, err, st = Open3.capture3(spinel_builder, "--sha", "a" * 40,
                                   "--outdir", File.join(dir, "spinel-out"),
                                   "--tag", "../bad")
      assert_equal 64, st.exitstatus, err
      assert_includes err, "invalid --tag"

      # Build tooling rejects mutually exclusive flags and wrong build info
      # before touching the source build.
      builder = File.join(ROOT, "experiments/native-artifacts/build_artifacts.sh")
      _o, err, st = Open3.capture3(builder, "--spinel", "/bin/true",
                                   "--outdir", File.join(dir, "out"),
                                   "--repo", ROOT,
                                   "--compiler-build-info", good_path,
                                   "--experimental-compiler-commit", spinel["commit"])
      assert_equal 64, st.exitstatus, err
      _o, err, st = Open3.capture3(builder, "--spinel", "/bin/true",
                                   "--outdir", File.join(dir, "out2"),
                                   "--repo", ROOT,
                                   "--compiler-build-info", File.join(dir, "missing.json"))
      assert_equal 64, st.exitstatus, err
    end
  end

  # Shadow FIND-013 regression: smoke writes github-smoke.json and pin file.
  def test_smoke_github_summary_writes_observation_json_and_pin
    smoke = File.join(ROOT, "experiments/release/smoke_distribution.py")
    program = <<~'PY'
      import contextlib, importlib.util, io, json, os, sys, tempfile
      sys.dont_write_bytecode = True
      spec = importlib.util.spec_from_file_location("smoke_distribution", sys.argv[1])
      mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
      outdir = tempfile.mkdtemp(prefix="dan-smoke-summary-")
      h = mod.Harness(outdir)
      doc = {
          "status": "ok", "complete": True, "schema_valid": True,
          "token_leaked": False, "issues_count": 2, "dependencies_count": 1,
          "digest": "d" * 64,
          "coverage": {"issues": "complete", "dependencies": "complete",
                       "in_flight": "complete"}
      }
      bad_doc = dict(doc, token_leaked=True)
      def fake_run_capture(h, name, argv, env, expected=0, stdin_bytes=None, **kwargs):
          h.pass_(name + " (rc=0)")
          payload = bad_doc if name == "github-smoke-bad" else doc
          return {"name": name, "rc": 0, "stdout": json.dumps(payload).encode(), "stderr": b""}
      mod.run_capture = fake_run_capture
      pin_path = os.path.join(outdir, "observation-pin.json")
      with contextlib.redirect_stdout(io.StringIO()):
          returned = mod.validate_github_summary(
              h, outdir, "github-smoke", {}, ["gh"], b"token\n", None)
      pin_before_finalize = os.path.isfile(pin_path)
      with contextlib.redirect_stdout(io.StringIO()):
          mod.finalize_github_observation_pin(h, returned, None, pin_path)
      summary_path = os.path.join(outdir, "github-smoke.json")
      result = {
          "returned_ok": returned.get("status") == "ok",
          "pin_before_finalize": pin_before_finalize,
          "summary_exists": os.path.isfile(summary_path),
          "summary_matches": json.load(open(summary_path)) == doc if os.path.isfile(summary_path) else False,
          "pin_exists": os.path.isfile(pin_path),
          "pin_digest": json.load(open(pin_path))["github_smoke"]["legs"]["leg0"]["summary"]["digest"]
              if os.path.isfile(pin_path) else None,
          "pin_summary": (json.load(open(pin_path))["github_smoke"]["legs"]["leg0"]["summary"]
                          if os.path.isfile(pin_path) else None),
          "smoke_log": open(os.path.join(outdir, "smoke.txt")).read()
      }
      # Rejected summary must not write a pin or a PASS pin-recorded line.
      pin2 = os.path.join(outdir, "bad-pin.json")
      with contextlib.redirect_stdout(io.StringIO()):
          bad_returned = mod.validate_github_summary(
              h, outdir, "github-smoke-bad", {}, ["gh"], b"token\n", None)
          mod.finalize_github_observation_pin(h, bad_returned, None, pin2)
      bad_log = open(os.path.join(outdir, "smoke.txt")).read()
      result["bad_pin_exists"] = os.path.isfile(pin2)
      result["bad_has_fail"] = "FAIL github-smoke-bad-content" in bad_log
      result["pin_pass_count"] = bad_log.count("PASS github-observation-pin-recorded")
      # A later failing check (h.failed true) prevents finalizing the pin/PASS.
      outdir2 = tempfile.mkdtemp(prefix="dan-smoke-later-fail-")
      h2 = mod.Harness(outdir2)
      pin3 = os.path.join(outdir2, "later-pin.json")
      with contextlib.redirect_stdout(io.StringIO()):
          h2.fail("later-check", "failed after observation")
          mod.finalize_github_observation_pin(h2, returned, None, pin3)
      result["later_fail_pin_exists"] = os.path.isfile(pin3)
      result["later_fail_pass_count"] = open(os.path.join(outdir2, "smoke.txt")).read().count(
          "PASS github-observation-pin-recorded")
      # If a later check already failed, a missing pin_out must not mask the
      # original failure with a pin_out argument error.
      outdir3 = tempfile.mkdtemp(prefix="dan-smoke-later-fail-no-pin-")
      h3 = mod.Harness(outdir3)
      with contextlib.redirect_stdout(io.StringIO()):
          h3.fail("original-check", "boom")
      no_pin_error = None
      try:
          mod.finalize_github_observation_pin(h3, returned, None, None)
      except Exception as exc:
          no_pin_error = type(exc).__name__
      result["later_fail_no_pin_error"] = no_pin_error
      result["later_fail_no_pin_log"] = open(os.path.join(outdir3, "smoke.txt")).read()
      # Strict smoke provenance: matching binary pin with build provenance is
      # accepted even without --allow-rebuilt-compiler; rebuilt mismatches
      # require the flag and valid schema.
      toolchain = {"spinel": {
          "tag": "2026.11.29", "commit": "355f03cb3c2b2fa2ce345dce8986419a0e8b815d",
          "binary_sha256": {"macos-arm64": "a" * 64}
      }}
      spinel = toolchain["spinel"]
      expected_version = "spinel %s (%s)" % (spinel["tag"], spinel["commit"][:8])
      import hashlib
      def make_build(binary_sha):
          bi = {"schema": "dan.upstream-compat-spinel-build/v1",
                "requested_sha": spinel["commit"], "commit": spinel["commit"],
                "binary_sha256": binary_sha,
                "version_output": expected_version + " [test clang]"}
          canonical = json.dumps(bi, sort_keys=True, separators=(",", ":"),
                                 ensure_ascii=False).encode("utf-8")
          return {
            "source_pin_tag": spinel["tag"], "source_pin_commit": spinel["commit"],
            "built_from_pinned_source": True, "binary_sha256": binary_sha,
            "pin_binary_sha256": "a" * 64,
            "version_output": bi["version_output"],
            "build_info": bi,
            "build_info_sha256": hashlib.sha256(canonical).hexdigest(),
          }
      def prov(binary_sha, build_doc, allow):
          sp = {"tag": spinel["tag"], "commit": spinel["commit"],
                "binary_sha256": binary_sha, "version": expected_version + " [x]"}
          if build_doc is not None:
              sp["build"] = build_doc
          try:
              mod.validate_package_spinel_provenance(sp, spinel, "macos-arm64", allow)
              return "PASS"
          except mod.SmokeError:
              return "REFUSED"
      result["strict_pin_with_build"] = prov("a" * 64, make_build("a" * 64), False)
      rebuilt = make_build("b" * 64)
      result["strict_mismatch_no_flag"] = prov("b" * 64, rebuilt, False)
      result["rebuilt_valid_with_flag"] = prov("b" * 64, rebuilt, True)
      bad_schema = dict(rebuilt)
      bi_bad = json.loads(json.dumps(rebuilt["build_info"]))
      bi_bad["schema"] = "wrong"
      bad_canon = json.dumps(bi_bad, sort_keys=True, separators=(",", ":"),
                             ensure_ascii=False).encode("utf-8")
      bad_schema["build_info"] = bi_bad
      bad_schema["build_info_sha256"] = hashlib.sha256(bad_canon).hexdigest()
      result["rebuilt_bad_schema"] = prov("b" * 64, bad_schema, True)

      # Driver provenance identity accepts host-specific build metadata with
      # the same pinned source and pin hash, while rejecting pin mismatches.
      def make_sp(binary, build_binary=None, built_at="t1"):
          sp = {"tag": spinel["tag"], "commit": spinel["commit"],
                "binary_sha256": binary,
                "version": expected_version + " [host compiler]"}
          if build_binary is not None:
              bi = {"schema": "dan.upstream-compat-spinel-build/v1",
                    "requested_sha": spinel["commit"], "commit": spinel["commit"],
                    "binary_sha256": build_binary,
                    "version_output": expected_version + " [host compiler]",
                    "built_at": built_at}
              canon = json.dumps(bi, sort_keys=True, separators=(",", ":"),
                                 ensure_ascii=False).encode("utf-8")
              sp["build"] = {
                "source_pin_tag": spinel["tag"], "source_pin_commit": spinel["commit"],
                "built_from_pinned_source": True, "binary_sha256": build_binary,
                "pin_binary_sha256": "a" * 64,
                "version_output": bi["version_output"],
                "build_info": bi,
                "build_info_sha256": hashlib.sha256(canon).hexdigest(),
              }
          return sp
      def driver_identity(pkg, drv):
          try:
              mod.require_spinel_driver_identity(pkg, drv)
              return "PASS"
          except mod.SmokeError:
              return "REFUSED"
      result["driver_same_no_build"] = driver_identity(make_sp("a" * 64), make_sp("a" * 64))
      result["driver_hosted_vs_hosted_other_host"] = driver_identity(
          make_sp("b" * 64, "b" * 64, "t1"), make_sp("c" * 64, "c" * 64, "t2"))
      result["driver_hosted_vs_local_pin"] = driver_identity(
          make_sp("b" * 64, "b" * 64, "t1"), make_sp("a" * 64))
      result["driver_local_wrong_hash"] = driver_identity(
          make_sp("b" * 64, "b" * 64, "t1"), make_sp("c" * 64))
      bad_pin_drv = make_sp("c" * 64, "c" * 64, "t2")
      bad_pin_drv["build"]["pin_binary_sha256"] = "d" * 64
      result["driver_build_pin_mismatch"] = driver_identity(
          make_sp("b" * 64, "b" * 64, "t1"), bad_pin_drv)
      bad_commit_drv = make_sp("b" * 64, "b" * 64, "t1")
      bad_commit_drv["commit"] = "0" * 40
      result["driver_commit_mismatch"] = driver_identity(
          make_sp("b" * 64, "b" * 64, "t1"), bad_commit_drv)
      base_pkg = make_sp("b" * 64, "b" * 64, "t1")
      negatives = {}
      def mutated_driver(mutator):
          drv = json.loads(json.dumps(make_sp("c" * 64, "c" * 64, "t2")))
          mutator(drv)
          return driver_identity(base_pkg, drv)
      negatives["source_pin_tag"] = mutated_driver(
          lambda d: d["build"].update(source_pin_tag="wrong"))
      negatives["source_pin_commit"] = mutated_driver(
          lambda d: d["build"].update(source_pin_commit="0" * 40))
      negatives["built_from_pinned_source"] = mutated_driver(
          lambda d: d["build"].update(built_from_pinned_source=False))
      negatives["build_binary"] = mutated_driver(
          lambda d: d["build"].update(binary_sha256="d" * 64))
      negatives["pin_binary_format"] = mutated_driver(
          lambda d: d["build"].update(pin_binary_sha256="not-a-sha"))
      negatives["build_version"] = mutated_driver(
          lambda d: d["build"].update(version_output="spinel wrong"))
      negatives["build_info_schema"] = mutated_driver(
          lambda d: d["build"]["build_info"].update(schema="wrong"))
      negatives["build_info_requested"] = mutated_driver(
          lambda d: d["build"]["build_info"].update(requested_sha="0" * 40))
      negatives["build_info_commit"] = mutated_driver(
          lambda d: d["build"]["build_info"].update(commit="0" * 40))
      negatives["build_info_binary"] = mutated_driver(
          lambda d: d["build"]["build_info"].update(binary_sha256="d" * 64))
      negatives["build_info_version"] = mutated_driver(
          lambda d: d["build"]["build_info"].update(version_output="other"))
      negatives["version_format_trailing"] = mutated_driver(
          lambda d: (d.update(version="spinel 2026.11.29 (355f03cb) trailing"),
                     d["build"].update(version_output="spinel 2026.11.29 (355f03cb) trailing"),
                     d["build"]["build_info"].update(
                         version_output="spinel 2026.11.29 (355f03cb) trailing")))
      def bad_digest(d):
          d["build"]["build_info_sha256"] = "0" * 64
      negatives["build_info_digest"] = mutated_driver(bad_digest)
      negatives["no_build_binary"] = driver_identity(
          make_sp("b" * 64, None, "t1"), make_sp("c" * 64, None, "t2"))
      negatives["package_non_dict"] = driver_identity("not-a-dict", make_sp("a" * 64))
      negatives["driver_non_dict"] = driver_identity(make_sp("a" * 64), ["not-a-dict"])
      result["driver_negatives"] = negatives

      # Explicit pin resolution semantics.
      repo = tempfile.mkdtemp(prefix="dan-smoke-pin-repo-")
      pins = os.path.join(repo, "docs/pins")
      os.makedirs(pins)
      committed = os.path.join(pins, "distribution-v9.9.9.json")
      json.dump({"github_smoke": {"legs": {}}}, open(committed, "w"))
      def resolve(**kw):
          try:
              return {"value": mod.resolve_github_pin(repo, "9.9.9", kw.get("explicit"),
                                                      kw.get("pin_out"), kw.get("allow")), "error": None}
          except Exception as exc:
              return {"value": None, "error": str(exc)}
      result["pin_default_committed"] = resolve()["value"] == committed
      result["pin_out_blocked"] = resolve(pin_out="/tmp/x")["error"] is not None
      result["pin_out_allowed"] = resolve(pin_out="/tmp/x", allow=True)["value"] is None
      result["pin_both_blocked"] = resolve(explicit="/tmp/e", pin_out="/tmp/x")["error"] is not None
      result["pin_new_version_out"] = mod.resolve_github_pin(
          repo, "8.8.8", None, "/tmp/x", False) is None
      stale = os.path.join(repo, "stale-pin.json")
      open(stale, "w").write("{}\n")
      mod.prepare_github_observation_pin_path(stale)
      result["stale_pin_removed"] = not os.path.exists(stale)
      link = os.path.join(repo, "link-pin.json")
      os.symlink(stale, link)
      try:
          mod.prepare_github_observation_pin_path(link)
          result["symlink_pin_refused"] = False
      except mod.SmokeError:
          result["symlink_pin_refused"] = True
      print(json.dumps(result))
    PY
    out, err, st = Open3.capture3("python3", "-B", "-c", program, smoke)
    assert st.success?, err
    result = JSON.parse(out)
    assert_equal false, result.fetch("pin_before_finalize")
    assert_equal true, result.fetch("summary_exists")
    assert_equal true, result.fetch("summary_matches")
    assert_equal true, result.fetch("pin_exists")
    assert_equal "d" * 64, result.fetch("pin_digest")
    assert_equal %w[status complete schema_valid token_leaked issues_count
                    dependencies_count digest coverage].sort,
                 result.fetch("pin_summary").keys.sort
    assert_equal "ok", result.dig("pin_summary", "status")
    assert_equal true, result.dig("pin_summary", "complete")
    assert_equal "d" * 64, result.dig("pin_summary", "digest")
    assert_equal({ "issues" => "complete", "dependencies" => "complete",
                   "in_flight" => "complete" },
                 result.dig("pin_summary", "coverage"))
    assert_includes result.fetch("smoke_log"), "PASS github-observation-pin-recorded"
    assert_equal false, result.fetch("bad_pin_exists")
    assert_equal true, result.fetch("bad_has_fail")
    assert_equal 1, result.fetch("pin_pass_count")
    assert_equal false, result.fetch("later_fail_pin_exists")
    assert_equal 0, result.fetch("later_fail_pass_count")
    assert_nil result.fetch("later_fail_no_pin_error")
    assert_includes result.fetch("later_fail_no_pin_log"), "FAIL original-check"
    assert_equal true, result.fetch("pin_default_committed")
    assert_equal true, result.fetch("pin_out_blocked")
    assert_equal true, result.fetch("pin_out_allowed")
    assert_equal true, result.fetch("pin_both_blocked")
    assert_equal true, result.fetch("pin_new_version_out")
    assert_equal true, result.fetch("stale_pin_removed")
    assert_equal true, result.fetch("symlink_pin_refused")
    assert_equal "PASS", result.fetch("strict_pin_with_build")
    assert_equal "REFUSED", result.fetch("strict_mismatch_no_flag")
    assert_equal "PASS", result.fetch("rebuilt_valid_with_flag")
    assert_equal "REFUSED", result.fetch("rebuilt_bad_schema")
    assert_equal "PASS", result.fetch("driver_same_no_build")
    assert_equal "PASS", result.fetch("driver_hosted_vs_hosted_other_host")
    assert_equal "PASS", result.fetch("driver_hosted_vs_local_pin")
    assert_equal "REFUSED", result.fetch("driver_local_wrong_hash")
    assert_equal "REFUSED", result.fetch("driver_build_pin_mismatch")
    assert_equal "REFUSED", result.fetch("driver_commit_mismatch")
    result.fetch("driver_negatives").each do |name, outcome|
      assert_equal "REFUSED", outcome, "driver negative #{name} must refuse"
    end
  end

  # Shadow FIND-034 regression: strict smoke accepts a matching pin even when
  # pinned-source build provenance is present; rebuilt mismatches need the flag.
  def test_smoke_strict_mode_accepts_matching_pin_with_build_provenance
    smoke = File.join(ROOT, "experiments/release/smoke_distribution.py")
    program = <<~'PY'
      import hashlib, importlib.util, json, sys
      sys.dont_write_bytecode = True
      spec = importlib.util.spec_from_file_location("smoke_distribution", sys.argv[1])
      mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
      spinel = {"tag": "2026.11.29", "commit": "355f03cb3c2b2fa2ce345dce8986419a0e8b815d",
                "binary_sha256": {"macos-arm64": "a" * 64}}
      expected = "spinel 2026.11.29 (355f03cb)"
      def build_for(binary):
          bi = {"schema": "dan.upstream-compat-spinel-build/v1",
                "requested_sha": spinel["commit"], "commit": spinel["commit"],
                "binary_sha256": binary, "version_output": expected + " [test]"}
          canon = json.dumps(bi, sort_keys=True, separators=(",", ":"),
                             ensure_ascii=False).encode("utf-8")
          return {"source_pin_tag": spinel["tag"], "source_pin_commit": spinel["commit"],
                  "built_from_pinned_source": True, "binary_sha256": binary,
                  "pin_binary_sha256": "a" * 64, "version_output": bi["version_output"],
                  "build_info": bi, "build_info_sha256": hashlib.sha256(canon).hexdigest()}
      def outcome(binary, build_doc, allow):
          sp = {"tag": spinel["tag"], "commit": spinel["commit"],
                "binary_sha256": binary, "version": expected + " [x]"}
          if build_doc is not None:
              sp["build"] = build_doc
          try:
              mod.validate_package_spinel_provenance(sp, spinel, "macos-arm64", allow)
              return "PASS"
          except mod.SmokeError:
              return "REFUSED"
      out = {
        "strict_pin_no_build": outcome("a" * 64, None, False),
        "strict_pin_with_build": outcome("a" * 64, build_for("a" * 64), False),
        "strict_mismatch_without_flag": outcome("b" * 64, build_for("b" * 64), False),
        "rebuilt_with_flag": outcome("b" * 64, build_for("b" * 64), True),
        "rebuilt_missing_provenance": outcome("b" * 64, None, True),
      }
      bad = build_for("b" * 64)
      bad["build_info"] = dict(bad["build_info"], schema="wrong")
      canon = json.dumps(bad["build_info"], sort_keys=True, separators=(",", ":"),
                         ensure_ascii=False).encode("utf-8")
      bad["build_info_sha256"] = hashlib.sha256(canon).hexdigest()
      out["rebuilt_bad_schema"] = outcome("b" * 64, bad, True)
      print(json.dumps(out))
    PY
    out, err, st = Open3.capture3("python3", "-B", "-c", program, smoke)
    assert st.success?, err
    result = JSON.parse(out)
    assert_equal "PASS", result.fetch("strict_pin_no_build")
    assert_equal "PASS", result.fetch("strict_pin_with_build")
    assert_equal "REFUSED", result.fetch("strict_mismatch_without_flag")
    assert_equal "PASS", result.fetch("rebuilt_with_flag")
    assert_equal "REFUSED", result.fetch("rebuilt_missing_provenance")
    assert_equal "REFUSED", result.fetch("rebuilt_bad_schema")
  end

  # record-verification parsing refusals and success for logs/smoke/parity.
  def test_record_verification_parses_evidence_and_rejects_failures
    Dir.mktmpdir("dan-record-verify", "/tmp") do |dir|
      log = File.join(dir, "regression.log")
      File.write(log, "Syntax OK\n750 runs, 13000 assertions, 0 failures, 0 errors, 7 skips\n")
      out, err, st = run_script("record-verification", "--kind", "cruby-regression",
                                "--version", VERSION, "--source-commit", "a" * 40,
                                "--leg", "oracle-4.1.0", "--matrix", "3.4.13,4.0.10,4.1.0",
                                "--ruby-version", "4.1.0", "--oracle",
                                "--rubyopt=--enable-frozen-string-literal",
                                "--log", log, "--out", File.join(dir, "ok.json"))
      assert st.success?, err
      rec = JSON.parse(File.read(File.join(dir, "ok.json")))
      assert_equal 750, rec.fetch("runs")
      assert_equal true, rec.fetch("oracle")

      File.write(log, "750 runs, 13000 assertions, 1 failures, 0 errors, 7 skips\n")
      out, err, st = run_script("record-verification", "--kind", "cruby-regression",
                                "--version", VERSION, "--source-commit", "a" * 40,
                                "--leg", "cruby-3.4.13", "--matrix", "3.4.13,4.0.10,4.1.0",
                                "--ruby-version", "3.4.13",
                                "--log", log, "--out", File.join(dir, "bad.json"))
      assert_refused(out, err, st, /failures=1/)

      # Native parity parser requires complete coverage, leg/source metadata
      # and rejects mismatched legs.
      parity = File.join(dir, "parity")
      ["oracle", "native-macos-arm64"].each do |leg|
        leg_dir = File.join(parity, leg)
        FileUtils.mkdir_p(leg_dir)
        mode = leg == "oracle" ? "cruby" : "native"
        extra = leg == "oracle" ? "oracle_frozen_literal=verified\n" : ""
        File.write(File.join(leg_dir, "leg.txt"),
                   "leg=#{leg}\nmode=#{mode}\nsource_commit=#{'a' * 40}\nsource_dirty=0\n" +
                   extra + "PASS github-smoke-token-scan\nexit=0\n")
        File.write(File.join(leg_dir, "github-smoke.json"), JSON.generate({
          "status" => "ok", "complete" => true,
          "coverage" => { "issues" => "complete", "dependencies" => "complete",
                          "in_flight" => "complete" },
          "issues_count" => 5, "dependencies_count" => 1,
          "digest" => "d" * 64, "schema_valid" => true, "token_leaked" => false
        }))
      end
      comparison = File.join(dir, "comparison.log")
      File.write(comparison, "MATCH x\ncompared_files=10 comparisons=10\n")
      out, err, st = run_script("record-verification", "--kind", "native-parity",
                                "--version", VERSION, "--source-commit", "a" * 40,
                                "--target", "macos-arm64",
                                "--oracle-dir", File.join(parity, "oracle"),
                                "--native-dir", File.join(parity, "native-macos-arm64"),
                                "--comparison-log", comparison,
                                "--out", File.join(dir, "parity.json"))
      assert st.success?, "positive parity record failed: #{out} #{err}"
      prec = JSON.parse(File.read(File.join(dir, "parity.json")))
      assert_equal "PASS", prec.fetch("result")
      assert_equal "complete", prec.dig("legs", "oracle", "github_observation", "coverage", "issues")
      bad_parity = JSON.parse(File.read(File.join(parity, "oracle/github-smoke.json")))
      bad_parity["coverage"]["issues"] = "partial"
      File.write(File.join(parity, "oracle/github-smoke.json"), JSON.generate(bad_parity))
      out, err, st = run_script("record-verification", "--kind", "native-parity",
                                "--version", VERSION, "--source-commit", "a" * 40,
                                "--target", "macos-arm64",
                                "--oracle-dir", File.join(parity, "oracle"),
                                "--native-dir", File.join(parity, "native-macos-arm64"),
                                "--comparison-log", comparison,
                                "--out", File.join(dir, "parity-bad.json"))
      assert_refused(out, err, st, /coverage is not complete/)
      # Wrong source_commit in leg.txt refused.
      File.write(File.join(parity, "oracle/github-smoke.json"), JSON.generate({
        "status" => "ok", "complete" => true,
        "coverage" => { "issues" => "complete", "dependencies" => "complete",
                        "in_flight" => "complete" },
        "issues_count" => 5, "dependencies_count" => 1,
        "digest" => "d" * 64, "schema_valid" => true, "token_leaked" => false
      }))
      File.write(File.join(parity, "oracle/leg.txt"),
                 "leg=oracle\nmode=cruby\nsource_commit=#{'b' * 40}\nsource_dirty=0\n" +
                 "oracle_frozen_literal=verified\nPASS github-smoke-token-scan\nexit=0\n")
      out, err, st = run_script("record-verification", "--kind", "native-parity",
                                "--version", VERSION, "--source-commit", "a" * 40,
                                "--target", "macos-arm64",
                                "--oracle-dir", File.join(parity, "oracle"),
                                "--native-dir", File.join(parity, "native-macos-arm64"),
                                "--comparison-log", comparison,
                                "--out", File.join(dir, "parity-bad2.json"))
      assert_refused(out, err, st, /source_commit does not match/)

      # Smoke parser rejects FAIL line and missing required checks.
      smoke = File.join(dir, "smoke")
      FileUtils.mkdir_p(smoke)
      File.write(File.join(smoke, "smoke.txt"), "PASS source-clean\nexit=0\n")
      File.write(File.join(smoke, "package-sha256.txt"), "#{'a' * 64}  pkg\n")
      File.write(File.join(smoke, "summary.json"), JSON.generate({ "mode" => "gem", "package_sha256" => "a" * 64 }))
      File.write(File.join(smoke, "no-ruby.txt"), "PATH=/tmp\nmask_ruby=0\nmask_ruby_method=none\n")
      File.write(File.join(smoke, "github-smoke.json"), JSON.generate({
        "status" => "ok", "complete" => true,
        "coverage" => { "issues" => "complete", "dependencies" => "complete", "in_flight" => "complete" },
        "issues_count" => 10, "dependencies_count" => 2,
        "digest" => "d" * 64, "schema_valid" => true, "token_leaked" => false
      }))
      out, err, st = run_script("record-verification", "--kind", "gem-smoke",
                                "--version", VERSION, "--source-commit", "a" * 40,
                                "--runtime", "4.1.0", "--smoke-dir", smoke,
                                "--package-sha256", "a" * 64,
                                "--out", File.join(dir, "smoke.json"))
      assert_refused(out, err, st, /missing required PASS checks/)
      # Complete gem smoke PASS check set records successfully.
      File.write(File.join(smoke, "summary.json"), JSON.generate({
        "mode" => "gem", "package_sha256" => "a" * 64,
        "source_commit" => "a" * 40
      }))
      required = %w[
        source-clean schema-set-matches-source github-smoke-content
        github-smoke-token-scan select-content replay-byte-identity
        selector-content gem-install gem-contents gem-files-match-contents
        gem-inspect-contents-match gem-ruby-requirement-bounds
        gem-source-match schema-discovery installed-gem-dependencies-content
        optional-mcp-not-mandatory
      ]
      File.write(File.join(smoke, "smoke.txt"),
                 required.map { |name| "PASS #{name}" }.join("\n") + "\nexit=0\n")
      out, err, st = run_script("record-verification", "--kind", "gem-smoke",
                                "--version", VERSION, "--source-commit", "a" * 40,
                                "--runtime", "4.1.0", "--smoke-dir", smoke,
                                "--package-sha256", "a" * 64,
                                "--out", File.join(dir, "smoke-ok.json"))
      assert st.success?, "positive gem smoke record failed: #{out} #{err}"
      rec = JSON.parse(File.read(File.join(dir, "smoke-ok.json")))
      assert_equal "PASS", rec.fetch("result")
      assert_equal "gem-4.1.0", rec.fetch("leg")
      assert_equal "a" * 64, rec.fetch("package_sha256")
      File.write(File.join(smoke, "smoke.txt"), "FAIL x\nexit=0\n")
      out, err, st = run_script("record-verification", "--kind", "gem-smoke",
                                "--version", VERSION, "--source-commit", "a" * 40,
                                "--runtime", "4.1.0", "--smoke-dir", smoke,
                                "--package-sha256", "a" * 64,
                                "--out", File.join(dir, "smoke2.json"))
      assert_refused(out, err, st, /FAIL lines/)
    end
  end
end
