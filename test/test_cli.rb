# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"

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
    _stdout, stderr, status = run_cli("bogus")
    refute_equal 0, status.exitstatus
    assert_includes stderr, "unknown command"
  end

  def test_no_args_exits_nonzero_with_usage
    _stdout, stderr, status = run_cli
    refute_equal 0, status.exitstatus
    assert_includes stderr, "Usage: dan"
  end

  def test_planned_commands_fail_closed_not_implemented
    %w[select explain replay validate-config].each do |cmd|
      _stdout, stderr, status = run_cli(cmd)
      assert_equal Dan::CLI::EXIT_NOT_IMPLEMENTED, status.exitstatus, "#{cmd} must exit EXIT_NOT_IMPLEMENTED"
      assert_includes stderr, "not implemented"
    end
  end
end
