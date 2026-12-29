# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "yaml"

class TestToolchainManifest < Minitest::Test
  MANIFEST_PATH = File.expand_path("../toolchain.json", __dir__)
  CI_PATH = File.expand_path("../.github/workflows/ci.yml", __dir__)
  RUBY_VERSION_PATH = File.expand_path("../.ruby-version", __dir__)

  def manifest
    @manifest ||= JSON.parse(File.read(MANIFEST_PATH))
  end

  def test_manifest_is_machine_readable_and_versioned
    assert_equal "dan.toolchain/v1", manifest.fetch("schema")
  end

  def test_ruby_pins_record_development_oracle_and_matrix
    ruby = manifest.fetch("ruby")
    assert_equal "CRuby", ruby.fetch("engine")
    assert_equal "3.4", ruby.fetch("minimum_series")
    assert_equal "4.1.0", ruby.dig("development", "version")
    assert_equal "4.1.0", ruby.dig("oracle", "version")
    assert_includes ruby.dig("oracle", "flags"), "--enable-frozen-string-literal"

    matrix = ruby.fetch("compatibility_matrix").map { |e| e.fetch("version") }
    assert_equal %w[3.4.13 4.0.10 4.1.0], matrix.sort
    assert(matrix.any? { |v| v.start_with?("3.4.") }, "matrix lacks a 3.4.x entry")
    assert(matrix.any? { |v| v.start_with?("4.0.") }, "matrix lacks a 4.0.x entry")
    assert(matrix.any? { |v| v.start_with?("4.1.") }, "matrix lacks a 4.1.x entry")
  end

  def test_spinel_pin_is_independent_of_ruby_pins
    spinel = manifest.fetch("spinel")
    assert_equal "2026.11.29", spinel.fetch("tag")
    assert_equal "355f03cb3c2b2fa2ce345dce8986419a0e8b815d", spinel.fetch("commit")
    assert_equal spinel.fetch("commit"), spinel.dig("source", "revision")
    assert_equal "https://github.com/matz/spinel", spinel.dig("source", "repository")
    assert_equal %w[linux-x86_64 macos-arm64], spinel.fetch("binary_sha256").keys.sort
    spinel.fetch("binary_sha256").each do |target, sha|
      assert_match(/\A[0-9a-f]{64}\z/, sha, target)
    end
    assert_equal ["linux-x86_64", "macos-arm64"], spinel.fetch("targets").sort
    assert_equal "verified", spinel.fetch("status"),
                 "issue #20 must record verified native support with its evidence pin"
    pin = File.expand_path("../#{spinel.dig("verification", "pin")}", __dir__)
    results = File.expand_path("../#{spinel.dig("verification", "results")}", __dir__)
    assert File.file?(pin), "native artifact evidence pin missing: #{pin}"
    assert File.file?(results), "native artifact results document missing: #{results}"
  end

  def test_docs_record_the_corrected_spinel_source_repository
    repository = manifest.dig("spinel", "source", "repository")
    docs_dir = File.expand_path("../docs", __dir__)

    %w[adapter-boundary-notes.md spinel-upstream-tracker.md].each do |name|
      doc = File.read(File.join(docs_dir, name))
      assert_includes doc, repository, "docs/#{name} does not record #{repository}"
    end

    tracker = File.read(File.join(docs_dir, "spinel-upstream-tracker.md"))
    row = tracker.lines.find { |line| line.include?("`toolchain.json` source repository") }
    refute_nil row, "upstream tracker lacks the toolchain source repository row"
    refute_includes row, "for the manifest owner",
                    "upstream tracker still describes the source repository as unresolved"
  end

  def test_ci_matrix_matches_toolchain_manifest
    ci = YAML.load_file(CI_PATH)

    matrix = ci.dig("jobs", "test", "strategy", "matrix", "ruby").map(&:to_s)
    expected = manifest.dig("ruby", "compatibility_matrix").map { |e| e.fetch("version") }
    assert_equal expected.sort, matrix.sort,
                 "CI test matrix and toolchain.json compatibility_matrix diverged"
  end

  def test_ci_oracle_leg_matches_toolchain_manifest
    ci = YAML.load_file(CI_PATH)
    name = ci.dig("jobs", "oracle", "name")
    assert_equal "oracle (frozen-string-literal)", name,
                 "oracle check name must stay stable across Ruby version updates"
    refute_match(/CRuby|\d+\.\d+/, name,
                 "oracle check name must not embed a Ruby version")

    oracle_version = ci.dig("jobs", "oracle", "steps")
                       .find { |s| s.dig("with", "ruby-version") }
                       .dig("with", "ruby-version")
    assert_equal manifest.dig("ruby", "oracle", "version"), oracle_version.to_s
    assert_equal "4.1.0", oracle_version.to_s
    assert(ci.dig("jobs", "oracle", "steps").any? { |s| s["run"] == "ruby --version" },
           "oracle job must print the runtime version in the CI log")

    rubyopt = ci.dig("jobs", "oracle", "steps")
                .find { |s| s.dig("env", "RUBYOPT") }
                .dig("env", "RUBYOPT")
    manifest.dig("ruby", "oracle", "flags").each do |flag|
      assert_includes rubyopt, flag
    end
  end

  def test_ruby_version_file_matches_development_pin
    assert_equal manifest.dig("ruby", "development", "version"),
                 File.read(RUBY_VERSION_PATH).strip
  end

  def test_required_ruby_version_accepts_supported_matrix
    spec = Dir.chdir(File.expand_path("..", __dir__)) { Gem::Specification.load("dan.gemspec") }
    requirement = spec.required_ruby_version
    matrix = manifest.dig("ruby", "compatibility_matrix").map { |e| e.fetch("version") }
    matrix.each do |version|
      assert requirement.satisfied_by?(Gem::Version.new(version)),
             "required_ruby_version rejects matrix version #{version}"
    end
    assert requirement.satisfied_by?(Gem::Version.new("3.4.0")),
           "required_ruby_version rejects minimum series 3.4"
    assert requirement.satisfied_by?(Gem::Version.new("4.1.99")),
           "required_ruby_version rejects a later 4.1 patch"
    ["3.3.9", "4.2.0"].each do |version|
      refute requirement.satisfied_by?(Gem::Version.new(version)),
             "required_ruby_version accepts unsupported #{version}"
    end
  end

  def test_ci_respects_runner_policy_and_avoids_native_jobs
    ci = YAML.load_file(CI_PATH)
    assert_equal %w[oracle test], ci.fetch("jobs").keys.sort,
                 "CI must keep only lightweight CRuby test + oracle jobs"
    ci.fetch("jobs").each do |name, job|
      runner = job.fetch("runs-on")
      assert_includes runner, "github.event.repository.private", name
      assert_includes runner, "blacksmith-4vcpu-ubuntu-2404", name
      assert_includes runner, "ubuntu-latest", name
      refute_includes runner, "spinel", name
    end
    assert_equal ["3.4.13", "4.0.10", "4.1.0"],
                 ci.dig("jobs", "test", "strategy", "matrix", "ruby")
    assert_equal "4.1.0",
                 ci.dig("jobs", "oracle", "steps")
                   .find { |step| step.dig("with", "ruby-version") }
                   .dig("with", "ruby-version")
  end

  def test_no_4_0_only_syntax_markers_in_lib
    # Prism parses on every supported Ruby; the syntax gate is `rake syntax` run
    # under each matrix entry (3.4.13, 4.0.10, 4.1.0). Here we assert the shipped
    # files parse under the current interpreter, so the suite itself proves
    # compatibility and guards against introducing 4.1-only syntax.
    Dir[File.expand_path("../lib/**/*.rb", __dir__)].each do |file|
      assert RubyVM::InstructionSequence.compile_file(file), "#{file} failed to compile"
    end
  end
end
