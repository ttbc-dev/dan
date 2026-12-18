# frozen_string_literal: true

require_relative "test_helper"

class TestBootstrap < Minitest::Test
  FORBIDDEN_REQUIRES = %w[
    net/http net/https openssl socket
    mcp ruby-mcp
  ].freeze

  FORBIDDEN_PATTERNS = [
    /\beval\s*\(/,
    /\bmodule_eval\b|\bclass_eval\b|\binstance_eval\b/,
    /\bmethod_missing\b|\brespond_to_missing\?\b/,
    /\bdefine_method\b/,
    /\bconst_missing\b/,
    /\bRUBY_ENGINE\b/,
    /\bRUBY_VERSION\b/,
    /\.inspect\b/
  ].freeze

  def lib_files
    Dir[File.expand_path("../lib/**/*.rb", __dir__)]
  end

  def test_module_skeleton_exists
    %i[Domain Policy Readiness Dependency Availability Priority Selection Adapters CLI].each do |mod|
      assert Dan.const_defined?(mod), "Dan::#{mod} is not defined"
    end
  end

  def test_core_loads_without_network_credentials_or_mcp
    forbidden = $LOADED_FEATURES.grep(/(^|\/)(#{FORBIDDEN_REQUIRES.map { |r| Regexp.escape(r) }.join("|")})(\.rb|\.so|\.bundle)?$/)
    assert_empty forbidden, "forbidden features loaded: #{forbidden.join(", ")}"
  end

  def test_core_has_no_runtime_branches_or_metaprogramming
    offenses = []
    lib_files.each do |file|
      File.foreach(file).with_index(1) do |line, lineno|
        next if line.lstrip.start_with?("#")

        FORBIDDEN_PATTERNS.each do |pattern|
          offenses << "#{file}:#{lineno}: #{line.strip}" if line.match?(pattern)
        end
      end
    end
    assert_empty offenses, offenses.join("\n")
  end

  def test_every_lib_file_declares_frozen_string_literal
    missing = lib_files.reject do |file|
      File.foreach(file).first(3).any? { |l| l.include?("frozen_string_literal: true") }
    end
    assert_empty missing, missing.join("\n")
  end
end
