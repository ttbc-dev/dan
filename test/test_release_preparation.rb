# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
require "rbconfig"

# Release preparation invariants for v0.1.2: the version is bumped in one
# place, user-facing docs/packages refer to v0.1.2, historical v0.1.0/v0.1.1
# records stay unchanged, and the reusable release tooling derives the version
# and expected selection digest instead of hardcoding a prior release.
class TestReleasePreparation < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def read(rel)
    File.read(File.join(ROOT, rel))
  end

  def spec
    @spec ||= Dir.chdir(ROOT) { Gem::Specification.load("dan.gemspec") }
  end

  def test_version_comes_from_single_source_and_gem_allowlist_is_current
    assert_equal "0.1.2", Dan::VERSION
    assert_equal "0.1.2", spec.version.to_s
    assert_equal "dan", spec.name
    assert_equal [">= 3.4", "< 4.2"], spec.required_ruby_version.to_s.split(", ")
    assert_includes spec.files, "lib/dan/version.rb"
    assert_includes spec.files, "docs/release-notes-v0.1.2.md"
    assert_includes spec.files, "docs/release-notes-v0.1.1.md"
    assert_includes spec.files, "docs/release-notes-v0.1.0.md"
    assert_includes spec.files, "docs/usage-v0.1.md"
    assert_includes spec.files, "docs/native-artifacts-v0.1-user.md"
    %w[docs/release-v0.1.2.md docs/distribution-v0.1.2.md
       docs/release-v0.1.1.md docs/distribution-v0.1.1.md
       docs/release-v0.1.md docs/distribution-v0.1.md
       docs/release-notes-v0.1.2.md docs/release-notes-v0.1.1.md
       docs/release-notes-v0.1.0.md].each do |doc|
      assert File.file?(File.join(ROOT, doc)), "missing #{doc}"
    end
    # Historical v0.1.0/v0.1.1 notes stay in the gem; internal working docs
    # (current and historical) stay out.
    %w[docs/release-v0.1.2.md docs/distribution-v0.1.2.md
       docs/release-v0.1.1.md docs/distribution-v0.1.1.md
       docs/release-v0.1.md docs/distribution-v0.1.md].each do |doc|
      refute_includes spec.files, doc
    end
  end

  def test_public_docs_are_publication_state_neutral_and_installable
    readme = read("README.md")
    assert_includes readme, "Version `0.1.2`"
    assert_includes readme, "docs/release-notes-v0.1.2.md"
    assert_includes readme, "docs/release-notes-v0.1.1.md"
    assert_includes readme, "https://github.com/ttbc-dev/dan/releases/latest"
    assert_includes readme, "ARCHIVE=$(basename"
    assert_includes readme, "GEM_FILE=$(basename"
    assert_includes readme, 'gem install --local "$GEM_FILE"'
    refute_includes readme, "https://github.com/ttbc-dev/dan/releases/tag/v0.1.2"
    refute_includes readme, "https://github.com/ttbc-dev/dan/releases/tag/v0.1.1"
    assert_includes readme, "aot_mcp"
    assert_includes readme, "https://github.com/ttbc-dev/aot_mcp"

    assert_includes read("docs/usage-v0.1.md"), "dan-v0.1.2-macos-arm64.tar.gz"
    assert_includes read("docs/usage-v0.1.md"), "dan-v0.1.2-linux-x86_64.tar.gz"
    assert_includes read("docs/usage-v0.1.md"), "dan-0.1.2.gem"
    assert_includes read("docs/native-artifacts-v0.1-user.md"), "v0.1.2"

    notes = read("docs/release-notes-v0.1.2.md")
    %w[0.1.2 3.4.x 4.0.x 4.1.x 355f03cb3c2b2fa2ce345dce8986419a0e8b815d
       3298425be4127a0bd43b8f968291064de041306c NOT RUN
       User-facing\ changes Release\ engineering\ changes].each do |token|
      assert_includes notes, token, "release notes missing #{token}"
    end
    assert_includes notes, "Completed change verification"
    assert_includes notes, "Final release-candidate verification (recorded separately)"
    assert_includes notes, "does not claim"
    assert_includes notes, "GitHub Release"
    assert_includes notes, "RubyGems.org"
    assert_includes notes, "approval_digest"
    assert_includes notes, "https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.2.md"
    assert_includes notes, "https://github.com/ttbc-dev/dan/blob/main/docs/distribution-v0.1.2.md"
    refute_includes notes, "(release-v0.1.2.md)"
    refute_includes notes, "(distribution-v0.1.2.md)"
    refute_match(/v0\.1\.2 (?:is|has been) (?:published|released)/i, notes)

    # Shipped user-facing docs must not carry release-workflow state that goes
    # stale after publication.
    shipped_docs = %w[
      README.md docs/release-notes-v0.1.2.md docs/release-notes-v0.1.1.md
      docs/release-notes-v0.1.0.md docs/usage-v0.1.md
      docs/native-artifacts-v0.1-user.md docs/compatibility-policy.md
    ]
    pending_pattern = /awaiting (?:maintainer )?(?:publication )?approval|
      not tagged or released|prepared for v0\.1\.2|prepared — unreleased|
      publication pending maintainer|publication is awaiting/i
    shipped_docs.each do |rel|
      refute_match pending_pattern, read(rel), "#{rel} contains release-state wording"
    end

    checklist = read("docs/release-v0.1.2.md")
    assert_includes checklist, "dan-0.1.2.gem"
    assert_includes checklist, "v0.1.2"
    assert_includes checklist, "publication approval"
    assert_includes checklist, "--expected-github-pin"
    assert_includes checklist, "EXPECTED_DIGESTS"
    assert_includes checklist, "approval_digest"
    assert_includes checklist, "release-candidate.yml"
    assert_includes checklist, "environment named `release`"
    assert_includes checklist, "not yet configured"

    distribution = read("docs/distribution-v0.1.2.md")
    assert_includes distribution, "release-candidate.yml"
    assert_includes distribution, "approval_digest"
    assert_includes distribution, "--expected-github-pin"
    assert_includes distribution, "dan-v0.1.2-macos-arm64.tar.gz"
    assert_includes distribution, "dan-v0.1.2-linux-x86_64.tar.gz"

    workflow_docs = read("docs/release-candidate.md")
    assert_includes workflow_docs, "approval_digest"
    assert_includes workflow_docs, "authorize-release"
    assert_includes workflow_docs, "EXPECTED_DIGESTS"
  end

  def test_distribution_smoke_allowlist_rejects_internal_docs_for_future_versions
    smoke = File.join(ROOT, "experiments/release/smoke_distribution.py")
    program = <<~'PY'
      import importlib.util, json, sys
      spec = importlib.util.spec_from_file_location("smoke_distribution", sys.argv[1])
      mod = importlib.util.module_from_spec(spec)
      spec.loader.exec_module(mod)
      cases = [
          "docs/release-v0.1.0.md", "docs/distribution-v0.1.0.md",
          "docs/release-v0.1.1.md", "docs/distribution-v0.1.1.md",
          "docs/release-v0.1.2.md", "docs/distribution-v0.1.2.md",
          "docs/release-v0.2.0.md", "docs/distribution-v9.9.9.md",
          "docs/spinel-upstream-tracker.md", "Gemfile", "dan.gemspec",
          "Rakefile", "github-smoke", "rules/echo_rule",
          "test/test_release_preparation.rb",
          "docs/results/2026-12-30-ruby-4.1-verification.md",
          "docs/release-notes-v0.1.1.md", "docs/release-notes-v0.1.2.md",
          "docs/release-notes-v0.2.0.md",
          "docs/cli-v1.md", "docs/usage-v0.1.md", "README.md",
      ]
      print(json.dumps({c: mod.forbidden_gem_content(c) for c in cases}))
    PY
    out, err, status = Open3.capture3("python3", "-B", "-c", program, smoke)
    assert status.success?, "smoke allowlist probe failed: #{err}"
    result = JSON.parse(out)
    %w[
      docs/release-v0.1.0.md docs/distribution-v0.1.0.md
      docs/release-v0.1.1.md docs/distribution-v0.1.1.md
      docs/release-v0.1.2.md docs/distribution-v0.1.2.md
      docs/release-v0.2.0.md docs/distribution-v9.9.9.md
      docs/spinel-upstream-tracker.md Gemfile dan.gemspec Rakefile
      github-smoke rules/echo_rule test/test_release_preparation.rb
      docs/results/2026-12-30-ruby-4.1-verification.md
    ].each do |rel|
      assert_equal true, result.fetch(rel), "smoke must forbid #{rel}"
    end
    %w[
      docs/release-notes-v0.1.1.md docs/release-notes-v0.1.2.md
      docs/release-notes-v0.2.0.md docs/cli-v1.md docs/usage-v0.1.md
      README.md
    ].each do |rel|
      assert_equal false, result.fetch(rel), "smoke must allow #{rel}"
    end
  end

  def test_release_tooling_derives_version_and_expected_digest_matches_current_selection
    builder = read("experiments/release/build_native_distribution.sh")
    assert_includes builder, "lib/dan/version.rb"
    assert_includes builder, 'SRC_STAGE=/tmp/dan-release-src-v$VERSION'
    assert_includes builder, 'PKG_NAME="dan-v$VERSION-$TARGET"'
    refute_includes builder, "dan-v0.1.0-"
    refute_includes builder, '/tmp/dan-release-src-v0.1.0'

    smoke = read("experiments/release/smoke_distribution.py")
    assert_includes smoke, "package_version_from_path"
    assert_includes smoke, 'docs/pins/distribution-v%s.json'
    assert_includes smoke, "forbidden_gem_content"
    assert_includes smoke, "GENERIC_INTERNAL_RELEASE_DOC_RE"
    assert_includes smoke, "custom_rule_smoke"
    refute_includes smoke, "dan-v0.1.0-"
    refute_includes smoke, 'dan "= 0.1.0"'
    refute_includes smoke, "b\"dan 0.1.0\\n\""

    program = <<~'PY'
      import importlib.util, json, sys
      spec = importlib.util.spec_from_file_location("smoke_distribution", sys.argv[1])
      mod = importlib.util.module_from_spec(spec)
      spec.loader.exec_module(mod)
      print(json.dumps(mod.EXPECTED_DIGESTS, sort_keys=True))
    PY
    out, err, status = Open3.capture3(
      "python3", "-B", "-c", program,
      File.join(ROOT, "experiments/release/smoke_distribution.py")
    )
    assert status.success?, "expected digest probe failed: #{err}"
    digests = JSON.parse(out)
    assert_equal "fdb9504de90a8cfb7768db38c90302c17273f795431dabd9a502883fc9d4142c",
                 digests.fetch("0.1.0")
    assert_equal "c2422cb4a2113f7578eb1846eea082091693abb97cfd7fd8f9f0ec33f870ca83",
                 digests.fetch("0.1.1")

    select_out, select_err, select_status = Open3.capture3(
      RbConfig.ruby, File.join(ROOT, "exe/dan"), "select",
      "--snapshot", File.join(ROOT, "docs/examples/selection/backlog.json"),
      "--config", File.join(ROOT, "docs/examples/selection/config.yaml"),
      "--profile", "open-ended"
    )
    assert select_status.success?, select_err
    record = JSON.parse(select_out)
    assert_equal Dan::VERSION, record.dig("selector", "core_version")
    assert_equal digests.fetch(Dan::VERSION), record.fetch("digest"),
                 "EXPECTED_DIGESTS must match the canonical selection record for the current version"

    github_smoke = read("experiments/release/gem_github_smoke.rb")
    assert_includes github_smoke, 'gem "dan"'
    refute_match(/gem "dan", "= \d/, github_smoke)
  end

  def test_v0_1_0_and_v0_1_1_pins_and_release_notes_remain_present
    pin = JSON.parse(read("docs/pins/release-v0.1.0.json"))
    assert_equal "0.1.0", pin.fetch("version")
    assert_equal "dan.release-evidence/v1", pin.fetch("schema")
    assert_includes read("docs/release-notes-v0.1.0.md"), "Dan v0.1.0 release notes"
    assert_includes read("docs/release-notes-v0.1.1.md"), "Dan v0.1.1 release notes"
    assert File.file?(File.join(ROOT, "docs/pins/distribution-v0.1.0.json"))
    assert File.file?(File.join(ROOT, "docs/pins/toolchain-v0.1.0.json"))
    v011_pin = JSON.parse(read("docs/pins/distribution-v0.1.1.json"))
    assert_equal "d45a38f5aabc6587c6e1f77434f66da5dd198635d4c40c612d9c155dec91091b",
                 v011_pin.dig("github_smoke", "legs", "leg0", "summary", "digest")
    assert_includes read("docs/release-v0.1.1.md"), "PUBLISHED"
    assert_includes read("docs/release-v0.1.1.md"), "dan-0.1.1.gem"
  end

  def test_optional_mcp_current_docs_reflect_official_release_without_pin_change
    pin = JSON.parse(read("docs/pins/aot-mcp.json"))
    assert_equal "3298425be4127a0bd43b8f968291064de041306c", pin.fetch("commit")
    assert_equal "0.1.1", pin.fetch("version")
    publication = pin.fetch("official_publication_verification")
    assert_equal "v0.1.1", publication.dig("github_release", "tag")
    assert_equal pin.fetch("commit"), publication.dig("github_release", "tag_commit")
    assert_equal true, publication.dig("github_release", "matches_pinned_commit")
    assert_equal "aot_mcp", publication.dig("rubygems_org", "gem")
    assert_equal "0.1.1", publication.dig("rubygems_org", "version")
    assert_equal true, publication.dig("rubygems_org", "published")
    assert_includes pin.fetch("distribution"), "GitHub Release"
    assert_includes pin.fetch("distribution"), "RubyGems.org"
    assert_includes pin.fetch("distribution"), "recorded separately"

    mcp = read("docs/mcp-v1.md")
    assert_includes mcp, "GitHub Release"
    assert_includes mcp, "RubyGems.org"
    refute_includes mcp, "unpublished candidate"
    assert_includes read("docs/compatibility-policy.md"), "RubyGems.org"
    assert_includes read("THIRD_PARTY.md"), "Optional external library"
  end
end
