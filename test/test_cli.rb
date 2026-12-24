# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"
require "timeout"
require "json"
require "tmpdir"
require "fileutils"

class TestCli < Minitest::Test
  EXE = File.expand_path("../exe/dan", __dir__)

  def run_cli(*argv)
    Open3.capture3(RbConfig.ruby, EXE, *argv)
  end

  def test_version_prints_version_and_exits_zero
    stdout, _stderr, status = run_cli("version")
    assert_equal 0, status.exitstatus
    assert_equal "dan #{Dan::VERSION}", stdout.strip
  end

  def test_help_exits_zero_and_lists_commands
    stdout, _stderr, status = run_cli("help")
    assert_equal 0, status.exitstatus
    %w[select explain replay validate-config version help].each do |cmd|
      assert_includes stdout, cmd
    end
  end

  def test_unknown_command_exits_nonzero
    stdout, stderr, status = run_cli("bogus")
    refute_equal 0, status.exitstatus
    assert_equal "", stdout
    assert_includes stderr, "unknown command"
    doc = JSON.parse(stderr)
    assert_equal "dan.cli-diagnostic/v1", doc["schema"]
    assert_equal Dan::CLI::EXIT_USAGE, doc["exit_code"]
    assert_equal "unknown_command", doc["error"]["code"]
  end

  def test_no_args_exits_nonzero_with_usage
    stdout, stderr, status = run_cli
    refute_equal 0, status.exitstatus
    assert_equal "", stdout
    assert_includes stderr, "Usage: dan"
    doc = JSON.parse(stderr)
    assert_equal "dan.cli-diagnostic/v1", doc["schema"]
    assert_equal Dan::CLI::EXIT_USAGE, doc["exit_code"]
    assert_equal "usage", doc["error"]["code"]
  end

  def test_machine_commands_require_arguments
    %w[select explain replay].each do |cmd|
      stdout, stderr, status = run_cli(cmd)
      assert_equal Dan::CLI::EXIT_USAGE, status.exitstatus, "#{cmd} without arguments must be a usage error"
      assert_equal "", stdout
      assert_includes stderr, "dan.cli-diagnostic/v1"
    end
  end

  FIXTURES = File.expand_path("fixtures/config", __dir__)
  EXAMPLE = File.expand_path("../docs/dan.config.example.yaml", __dir__)

  def test_validate_config_accepts_valid_json
    stdout, _stderr, status = run_cli("validate-config", File.join(FIXTURES, "valid-full.json"))
    assert_equal 0, status.exitstatus
    assert_includes stdout, "valid dan.config/v1"
  end

  def test_validate_config_accepts_example_yaml
    stdout, _stderr, status = run_cli("validate-config", EXAMPLE)
    assert_equal 0, status.exitstatus
    assert_includes stdout, "valid dan.config/v1"
  end

  def test_validate_config_rejects_invalid_and_names_violations
    _stdout, stderr, status = run_cli(
      "validate-config", File.join(FIXTURES, "invalid", "empty-rules.json")
    )
    assert_equal Dan::CLI::EXIT_CONFIG, status.exitstatus
    assert_includes stderr, "not a valid dan.config/v1"
    assert_includes stderr, "allow_empty"
  end

  def test_validate_config_rejects_unsafe_yaml
    _stdout, stderr, status = run_cli(
      "validate-config", File.join(FIXTURES, "invalid", "yaml-alias.yaml")
    )
    assert_equal Dan::CLI::EXIT_CONFIG, status.exitstatus
    assert_includes stderr, "alias"
  end

  def test_validate_config_rejects_non_finite_params
    _stdout, stderr, status = run_cli(
      "validate-config", File.join(FIXTURES, "invalid", "non-finite-params.json")
    )
    assert_equal Dan::CLI::EXIT_CONFIG, status.exitstatus
    assert_includes stderr, "not a valid dan.config/v1"
    assert_includes stderr, "non-finite number"
  end

  def test_validate_config_bounds_oversize_json_source
    Dir.mktmpdir("dan-cli-config") do |dir|
      over = File.join(dir, "over.json")
      File.write(over, " " * (Dan::Policy::DataSource::MAX_SOURCE_BYTES + 1))
      stdout, stderr, status = run_cli("validate-config", over)
      assert_equal Dan::CLI::EXIT_CONFIG, status.exitstatus
      assert_equal "", stdout
      doc = JSON.parse(stderr)
      assert_equal "dan.cli-diagnostic/v1", doc["schema"]
      assert_equal "invalid_config", doc["error"]["code"]
    end
  end

  def test_validate_config_bounds_source_reads
    skip "requires /dev/zero" unless File.readable?("/dev/zero")

    stdout = stderr = status = nil
    Open3.popen3(RbConfig.ruby, EXE, "validate-config", "/dev/zero") do |_in, out, err, thr|
      begin
        Timeout.timeout(15) do
          stdout = out.read
          stderr = err.read
          status = thr.value
        end
      rescue Timeout::Error
        Process.kill("KILL", thr.pid)
        thr.value
        flunk "validate-config read the config path without the byte bound"
      end
    end
    assert_equal Dan::CLI::EXIT_USAGE, status.exitstatus
    assert_includes stderr, "unsupported extension"
  end

  def test_validate_config_usage_errors
    _stdout, stderr, status = run_cli("validate-config")
    assert_equal Dan::CLI::EXIT_USAGE, status.exitstatus
    assert_includes stderr, "Usage"

    _stdout, stderr, status = run_cli("validate-config", "/nonexistent/file.json")
    assert_equal Dan::CLI::EXIT_USAGE, status.exitstatus
    assert_includes stderr, "cannot read"
  end

  def test_validate_config_accepts_option_form_and_rejects_conflict
    stdout, _stderr, status = run_cli(
      "validate-config", "--config", File.join(FIXTURES, "valid-full.json")
    )
    assert_equal 0, status.exitstatus
    assert_includes stdout, "valid dan.config/v1"

    _stdout, stderr, status = run_cli(
      "validate-config", "--config", File.join(FIXTURES, "valid-full.json"),
      File.join(FIXTURES, "valid-minimal.json")
    )
    assert_equal Dan::CLI::EXIT_USAGE, status.exitstatus
    assert_includes stderr, "conflicting_options"
  end

  # INV-004: a packaged artifact resolves schemas from its sibling directory
  # independent of cwd; a partial directory is ignored in favor of the
  # complete repository fallback.
  def test_schema_root_resolves_sibling_packaged_schemas
    repo_schemas = File.expand_path("../schemas", __dir__)
    Dir.mktmpdir("dan-schema-stage") do |dir|
      stage = File.join(dir, "stage")
      schemas = File.join(stage, "schemas")
      FileUtils.mkdir_p(schemas)
      Dir[File.join(repo_schemas, "*.json")].each do |src|
        FileUtils.cp(src, File.join(schemas, File.basename(src)))
      end
      assert_equal schemas,
                   Dan::Schema.schema_root(
                     program_name: File.join(stage, "dan"),
                     source_dir: File.join(dir, "missing", "lib", "dan")
                   )

      partial = File.join(dir, "partial")
      partial_schemas = File.join(partial, "schemas")
      FileUtils.mkdir_p(partial_schemas)
      FileUtils.cp(File.join(repo_schemas, "dan.config.v1.schema.json"), partial_schemas)
      assert_equal repo_schemas,
                   Dan::Schema.schema_root(
                     program_name: File.join(partial, "dan"),
                     source_dir: File.expand_path("../lib/dan", __dir__)
                   )
    end
  end

  # Bare program names (`-e`, PATH-style `dan`) must never expand into
  # cwd-relative schema candidates, even when the cwd contains a complete
  # attacker-supplied schemas/ set.
  def test_schema_root_ignores_bare_program_name
    repo_schemas = File.expand_path("../schemas", __dir__)
    source_dir = File.expand_path("../lib/dan", __dir__)
    Dir.mktmpdir("dan-schema-cwd") do |dir|
      schemas = File.join(dir, "schemas")
      FileUtils.mkdir_p(schemas)
      Dir[File.join(repo_schemas, "*.json")].each do |src|
        FileUtils.cp(src, File.join(schemas, File.basename(src)))
      end
      Dir.chdir(dir) do
        assert_equal repo_schemas, Dan::Schema.schema_root(program_name: "-e", source_dir: source_dir)
        assert_equal repo_schemas, Dan::Schema.schema_root(program_name: "dan", source_dir: source_dir)
      end
    end
  end

  # Review M05: packaged sibling schemas resolve for PATH-invoked bare names
  # and symlinked executables, without using the process cwd.
  def test_schema_root_resolves_path_bare_and_symlink_sibling
    repo_schemas = File.expand_path("../schemas", __dir__)
    source_dir = File.join(Dir.mktmpdir("dan-schema-missing"), "lib", "dan")
    Dir.mktmpdir("dan-schema-path") do |dir|
      bundle = File.join(dir, "bundle")
      schemas = File.join(bundle, "schemas")
      bin = File.join(dir, "bin")
      FileUtils.mkdir_p(schemas)
      FileUtils.mkdir_p(bin)
      Dir[File.join(repo_schemas, "*.json")].each do |src|
        FileUtils.cp(src, File.join(schemas, File.basename(src)))
      end
      exe = File.join(bundle, "dan")
      File.write(exe, "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, exe)
      link = File.join(bin, "dan")
      File.symlink(exe, link)

      canonical_schemas = File.realpath(schemas)
      assert_equal canonical_schemas, Dan::Schema.schema_root(program_name: link, source_dir: source_dir)

      assert_equal canonical_schemas,
                   Dan::Schema.schema_root(program_name: "dan", source_dir: source_dir, search_path: bin)
      Dan::Schema.configure_executable(program_name: "dan", search_path: bin)
      begin
        assert_equal canonical_schemas, Dan::Schema.schema_root(source_dir: source_dir)
      ensure
        Dan::Schema.configure_executable(program_name: nil, search_path: nil)
      end
    end
  end
end
