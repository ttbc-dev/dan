# frozen_string_literal: true

require_relative "test_helper"
require "digest"
require "json"

class TestLicensing < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  FORBIDDEN_GEM_PREFIXES = %w[test/ experiments/ .github/ docs/results/ docs/pins/ docs/examples/].freeze
  FORBIDDEN_GEM_FILES = %w[
    docs/spinel-upstream-tracker.md Gemfile dan.gemspec Rakefile
  ].freeze
  GENERIC_INTERNAL_RELEASE_DOC = %r{\Adocs/(?:release|distribution)-v[0-9][^/]*\.md\z}

  def forbidden_gem_file?(rel)
    FORBIDDEN_GEM_PREFIXES.any? { |prefix| rel.start_with?(prefix) } ||
      FORBIDDEN_GEM_FILES.include?(rel) ||
      GENERIC_INTERNAL_RELEASE_DOC.match?(rel)
  end

  def read(rel)
    File.read(File.join(ROOT, rel))
  end

  def sha256(rel)
    Digest::SHA256.file(File.join(ROOT, rel)).hexdigest
  end

  def spec
    @spec ||= Dir.chdir(ROOT) { Gem::Specification.load("dan.gemspec") }
  end

  def test_project_dual_license_texts_and_references
    assert_equal "dca28a81932125e1cba031e716e84385aa4b8184cb25b646140432def392f8df",
                 sha256("LICENSE-MIT")
    assert_equal "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30",
                 sha256("LICENSE-APACHE")
    assert_includes read("LICENSE-MIT"), "Copyright (c) 2026 TTBC"
    assert_includes read("LICENSE-APACHE"), "Apache License"
    assert_includes read("LICENSE-APACHE"), "Version 2.0, January 2004"
    refute File.exist?(File.join(ROOT, "LICENSE")), "stale MIT-only LICENSE exists"

    %w[README.md NOTICE THIRD_PARTY.md docs/licensing.md assets/LICENSE.md].each do |doc|
      text = read(doc)
      assert_match(/MIT OR Apache-2\.0|MIT or Apache-2\.0/, text, "#{doc} must state dual licensing")
    end
    assert_includes read("README.md"), "LICENSE-MIT"
    assert_includes read("README.md"), "LICENSE-APACHE"
    assert_includes read("README.md"), "https://github.com/ttbc-dev/dan/blob/main/assets/LICENSE.md"
    assert_includes read("assets/LICENSE.md"), "not covered by the project's MIT or Apache-2.0"
  end

  def test_gemspec_declares_dual_license_and_deliberate_allowlist
    assert_equal ["MIT", "Apache-2.0"], spec.licenses
    assert_equal "MIT OR Apache-2.0", spec.metadata["license_expression"]

    required = %w[
      LICENSE-MIT LICENSE-APACHE NOTICE THIRD_PARTY.md docs/licensing.md
      README.md toolchain.json schemas/taisan.selector-protocol.v1.schema.json
      licenses/spinel-MIT.txt licenses/mruby-MIT.txt
      licenses/ruby-json-COPYING.txt licenses/ruby-json-BSDL.txt licenses/ruby-json-LEGAL.txt
      licenses/taisan-MIT.txt licenses/taisan-Apache-2.0.txt
      docs/release-notes-v0.1.0.md docs/release-notes-v0.1.1.md
      docs/release-notes-v0.1.2.md
    ]
    required.each { |rel| assert_includes spec.files, rel, "gem missing #{rel}" }

    forbidden = spec.files.select { |rel| forbidden_gem_file?(rel) }
    assert_empty forbidden, "internal files leaked into gem allowlist: #{forbidden.inspect}"
  end

  def test_gem_allowlist_rejects_internal_release_working_docs_for_any_version
    %w[
      docs/release-v0.1.md docs/distribution-v0.1.md
      docs/release-v0.1.1.md docs/distribution-v0.1.1.md
      docs/release-v0.1.2.md docs/distribution-v0.1.2.md
      docs/release-v0.2.0.md docs/distribution-v9.9.9.md
      docs/spinel-upstream-tracker.md Gemfile dan.gemspec Rakefile
    ].each do |rel|
      assert forbidden_gem_file?(rel), "expected internal file to be forbidden: #{rel}"
    end
    %w[
      docs/release-notes-v0.1.0.md docs/release-notes-v0.1.1.md
      docs/release-notes-v0.1.2.md
      docs/release-notes-v0.2.0.md docs/cli-v1.md docs/usage-v0.1.md
    ].each do |rel|
      refute forbidden_gem_file?(rel), "user-facing file wrongly forbidden: #{rel}"
    end
    assert_includes spec.files, "docs/release-notes-v0.1.1.md"
    assert_includes spec.files, "docs/release-notes-v0.1.2.md"
    refute_includes spec.files, "docs/release-v0.1.1.md"
    refute_includes spec.files, "docs/distribution-v0.1.1.md"
    refute_includes spec.files, "docs/release-v0.1.2.md"
    refute_includes spec.files, "docs/distribution-v0.1.2.md"
  end

  def test_taisan_schema_origin_pin_and_license_attribution
    schema = "schemas/taisan.selector-protocol.v1.schema.json"
    assert_equal "aaffbbb820f338ee0faff9bfebeeba10ee4057fd14da595febec33996919415f",
                 sha256(schema)
    pin = JSON.parse(read("docs/pins/taisan-selector-protocol.json"))
    assert_equal "482ce118eccfb17b48d9b8c754fac2d00c8468f0", pin.dig("source", "commit")
    assert_equal "aaffbbb820f338ee0faff9bfebeeba10ee4057fd14da595febec33996919415f",
                 pin.dig("source", "files", "docs/selector-protocol.schema.json", "sha256")
    assert_equal schema, pin.dig("source", "files", "docs/selector-protocol.schema.json", "vendored_as")
    assert_equal "MIT OR Apache-2.0", pin.dig("source", "license", "expression")
    assert_equal "Copyright (c) 2026 Shimpei Takamatsu", pin.dig("source", "license", "copyright")
    assert_nil pin.dig("source", "license", "schema_specific_exception")

    assert_equal "962d7374ba0ccb3fdb7d69b52e1c9712fb4c83f11acc204a42fdb96f5cccbb11",
                 sha256("licenses/taisan-MIT.txt")
    assert_equal "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30",
                 sha256("licenses/taisan-Apache-2.0.txt")

    notice = read("NOTICE")
    third = read("THIRD_PARTY.md")
    [notice, third].each do |text|
      assert_includes text, "482ce118eccfb17b48d9b8c754fac2d00c8468f0"
      assert_includes text, "Shimpei Takamatsu"
      assert_includes text, "taisan.selector-protocol.v1.schema.json"
    end
  end

  def test_third_party_notices_cover_embedded_and_external_components
    notice = read("NOTICE")
    assert_includes notice, "355f03cb3c2b2fa2ce345dce8986419a0e8b815d"
    assert_includes notice, "Yukihiro Matsumoto"
    assert_includes notice, "mruby developers"
    assert_includes notice, "OpenSSL 3"
    assert_includes notice, "not copied into"
    assert_includes notice, "assets/dan-hero.png"
    assert_includes notice, "assets/LICENSE.md"

    expected = {
      "licenses/spinel-MIT.txt" => "a5584a3689ec35004d1f33c8bc13d0495c36541bb42acae922532c3841b59f86",
      "licenses/mruby-MIT.txt" => "07dc3c033f3f0ee600f76ac52211a04cbb67e722f8da44767687e86151586170",
      "licenses/ruby-json-COPYING.txt" => "f5eb1b2956d5f7a67b2e5722a3749bc2fe86f9c580f2e3f5a08519cf073b5864",
      "licenses/ruby-json-BSDL.txt" => "36a9a6e7347214bbba599a412617204e65bff065dcbe5c46f5cb454c80de9eb0",
      "licenses/ruby-json-LEGAL.txt" => "e888ee7fedf28a18fa722ab3fb698c4fe722b92fcbfe3d21fb338446c8edfcc7"
    }
    expected.each do |rel, digest|
      assert_equal digest, sha256(rel), rel
    end
  end

  def test_native_distribution_and_smoke_include_legal_files_and_licensing_doc
    builder = read("experiments/release/build_native_distribution.sh")
    smoke = read("experiments/release/smoke_distribution.py")
    %w[LICENSE-MIT LICENSE-APACHE NOTICE THIRD_PARTY.md docs/licensing.md].each do |name|
      assert_includes builder, name, "native archive builder misses #{name}"
    end
    assert_includes builder, 'licenses/*'
    %w[
      licenses/spinel-MIT.txt licenses/mruby-MIT.txt
      licenses/ruby-json-COPYING.txt licenses/ruby-json-BSDL.txt licenses/ruby-json-LEGAL.txt
      licenses/taisan-MIT.txt licenses/taisan-Apache-2.0.txt docs/licensing.md
    ].each do |name|
      assert_includes smoke, name, "distribution smoke check misses #{name}"
    end
  end
end
