# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"

# Release preparation invariants for v0.1.1: the version is bumped in one
# place, user-facing docs/packages refer to v0.1.1, and the reusable release
# tooling derives the version instead of hardcoding a prior release.
class TestReleasePreparation < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  def read(rel)
    File.read(File.join(ROOT, rel))
  end

  def spec
    @spec ||= Dir.chdir(ROOT) { Gem::Specification.load("dan.gemspec") }
  end

  def test_version_comes_from_single_source_and_gem_allowlist_is_current
    assert_equal "0.1.1", Dan::VERSION
    assert_equal "0.1.1", spec.version.to_s
    assert_equal "dan", spec.name
    assert_equal [">= 3.4", "< 4.2"], spec.required_ruby_version.to_s.split(", ")
    assert_includes spec.files, "lib/dan/version.rb"
    assert_includes spec.files, "docs/release-notes-v0.1.1.md"
    assert_includes spec.files, "docs/usage-v0.1.md"
    assert_includes spec.files, "docs/native-artifacts-v0.1-user.md"
    %w[docs/release-v0.1.1.md docs/distribution-v0.1.1.md
       docs/release-notes-v0.1.0.md].each do |doc|
      assert File.file?(File.join(ROOT, doc)), "missing #{doc}"
    end
    # v0.1.0 release notes stay in the gem; internal working docs stay out.
    assert_includes spec.files, "docs/release-notes-v0.1.0.md"
    %w[docs/release-v0.1.1.md docs/distribution-v0.1.1.md
       docs/release-v0.1.md docs/distribution-v0.1.md].each do |doc|
      refute_includes spec.files, doc
    end
  end

  def test_public_docs_are_publication_state_neutral_and_installable
    readme = read("README.md")
    assert_includes readme, "Version `0.1.1`"
    assert_includes readme, "docs/release-notes-v0.1.1.md"
    assert_includes readme, "https://github.com/ttbc-dev/dan/releases/latest"
    assert_includes readme, "ARCHIVE=$(basename"
    assert_includes readme, "GEM_FILE=$(basename"
    assert_includes readme, 'gem install --local "$GEM_FILE"'
    refute_includes readme, "https://github.com/ttbc-dev/dan/releases/tag/v0.1.1"

    assert_includes read("docs/usage-v0.1.md"), "dan-v0.1.1-macos-arm64.tar.gz"
    assert_includes read("docs/usage-v0.1.md"), "dan-v0.1.1-linux-x86_64.tar.gz"
    assert_includes read("docs/usage-v0.1.md"), "dan-0.1.1.gem"
    assert_includes read("docs/native-artifacts-v0.1-user.md"), "v0.1.1"

    notes = read("docs/release-notes-v0.1.1.md")
    %w[0.1.1 3.4.x 4.0.x 4.1.x 355f03cb3c2b2fa2ce345dce8986419a0e8b815d
       NOT RUN].each do |token|
      assert_includes notes, token
    end
    assert_includes notes, "Completed change verification"
    assert_includes notes, "Final release-candidate verification (recorded separately)"
    assert_includes notes, "does not claim"
    assert_includes notes, "https://github.com/ttbc-dev/dan/blob/main/docs/release-v0.1.1.md"
    assert_includes notes, "https://github.com/ttbc-dev/dan/blob/main/docs/distribution-v0.1.1.md"
    refute_includes notes, "(release-v0.1.1.md)"
    refute_includes notes, "(distribution-v0.1.1.md)"

    # Shipped user-facing docs must not carry release-workflow state that goes
    # stale after publication.
    shipped_docs = %w[
      README.md docs/release-notes-v0.1.1.md docs/release-notes-v0.1.0.md
      docs/usage-v0.1.md docs/native-artifacts-v0.1-user.md
      docs/compatibility-policy.md
    ]
    pending_pattern = /awaiting (?:maintainer )?(?:publication )?approval|
      not tagged or released|prepared for v0\.1\.1|prepared — unreleased|
      publication pending maintainer|publication is awaiting/i
    shipped_docs.each do |rel|
      refute_match pending_pattern, read(rel), "#{rel} contains release-state wording"
    end

    checklist = read("docs/release-v0.1.1.md")
    assert_includes checklist, "dan-0.1.1.gem"
    assert_includes checklist, "v0.1.1"
    assert_includes checklist, "publication approval"
    assert_includes checklist, "--expected-github-pin"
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
          "docs/release-v0.2.0.md", "docs/distribution-v9.9.9.md",
          "docs/spinel-upstream-tracker.md", "Gemfile", "dan.gemspec",
          "Rakefile", "github-smoke", "rules/echo_rule",
          "test/test_release_preparation.rb",
          "docs/results/2026-12-30-ruby-4.1-verification.md",
          "docs/release-notes-v0.1.1.md", "docs/release-notes-v0.2.0.md",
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
      docs/release-v0.2.0.md docs/distribution-v9.9.9.md
      docs/spinel-upstream-tracker.md Gemfile dan.gemspec Rakefile
      github-smoke rules/echo_rule test/test_release_preparation.rb
      docs/results/2026-12-30-ruby-4.1-verification.md
    ].each do |rel|
      assert_equal true, result.fetch(rel), "smoke must forbid #{rel}"
    end
    %w[
      docs/release-notes-v0.1.1.md docs/release-notes-v0.2.0.md
      docs/cli-v1.md docs/usage-v0.1.md README.md
    ].each do |rel|
      assert_equal false, result.fetch(rel), "smoke must allow #{rel}"
    end
  end

  def test_release_tooling_derives_version_instead_of_v0_1_0_hardcoding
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

    github_smoke = read("experiments/release/gem_github_smoke.rb")
    assert_includes github_smoke, 'gem "dan"'
    refute_match(/gem "dan", "= \d/, github_smoke)
  end

  def test_v0_1_0_pins_and_release_notes_remain_present
    pin = JSON.parse(read("docs/pins/release-v0.1.0.json"))
    assert_equal "0.1.0", pin.fetch("version")
    assert_equal "dan.release-evidence/v1", pin.fetch("schema")
    assert_includes read("docs/release-notes-v0.1.0.md"), "Dan v0.1.0 release notes"
    assert File.file?(File.join(ROOT, "docs/pins/distribution-v0.1.0.json"))
    assert File.file?(File.join(ROOT, "docs/pins/toolchain-v0.1.0.json"))
  end
end
