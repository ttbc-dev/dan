# frozen_string_literal: true

require_relative "test_helper"
require "json"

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

  def test_public_docs_describe_v0_1_1_and_preserve_publication_gate
    readme = read("README.md")
    assert_includes readme, "Version `0.1.1`"
    assert_includes readme, "docs/release-notes-v0.1.1.md"
    assert_includes readme, "dan-v0.1.1-macos-arm64.tar.gz"
    assert_includes readme, "dan-v0.1.1-linux-x86_64.tar.gz"
    assert_includes readme, "dan-0.1.1.gem"
    assert_includes readme, "not tagged or released yet"
    assert_includes read("docs/usage-v0.1.md"), "dan-v0.1.1-macos-arm64.tar.gz"
    assert_includes read("docs/usage-v0.1.md"), "dan-0.1.1.gem"
    assert_includes read("docs/native-artifacts-v0.1-user.md"), "v0.1.1"
    notes = read("docs/release-notes-v0.1.1.md")
    %w[0.1.1 3.4.x 4.0.x 4.1.x 355f03cb3c2b2fa2ce345dce8986419a0e8b815d
       NOT RUN].each do |token|
      assert_includes notes, token
    end
    assert_includes notes, "not tagged or released"
    checklist = read("docs/release-v0.1.1.md")
    assert_includes checklist, "dan-0.1.1.gem"
    assert_includes checklist, "v0.1.1"
    assert_includes checklist, "publication approval"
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
