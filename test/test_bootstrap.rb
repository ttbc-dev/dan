# frozen_string_literal: true

require_relative "test_helper"

class TestBootstrap < Minitest::Test
  FORBIDDEN_REQUIRES = %w[
    net/http net/https openssl socket
    mcp ruby-mcp
  ].freeze

  FORBIDDEN_PATTERNS = [
    /\beval\b/,
    /\bmodule_eval\b|\bclass_eval\b|\binstance_eval\b/,
    /\bmodule_exec\b|\bclass_exec\b|\binstance_exec\b/,
    /\bbinding\b/,
    /\b__send__\b|\bpublic_send\b|\bsend\b/,
    /\bENV\b|\benv\b/,
    /\bsystem\b|\bspawn\b|\bfork\b|\bexec\b|\bload\b|IO\.popen|\bOpen3\b|`[^`\n]*`|%x\W/,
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

  def test_forbidden_patterns_catch_evasion_forms
    evasions = [
      'eval "raise 1"',
      "eval('1')",
      "eval 1",
      "Kernel.eval(code)",
      "send(:eval, '1')",
      "public_send(:eval)",
      "__send__(:eval, '1')",
      "binding.eval('1')",
      "instance_eval { '1' }",
      "class_eval(code)",
      "module_eval(code)",
      "instance_exec { '1' }",
      "class_exec { '1' }",
      "define_method(:x) { '1' }",
      "method_missing(:foo)",
      "obj.inspect",
      "RUBY_ENGINE",
      "RUBY_VERSION",
      "ENV['GH_TOKEN']",
      "env.fetch('X')",
      "system('ls')",
      "`id`",
      "%x[id]",
      "%x(id)",
      "%x{ls}",
      "%x<ls>",
      "%x|ls|",
      "%x'ls'",
      "IO.popen('ls')",
      "Open3.capture3('ls')",
      "spawn('ls')",
      "fork { 'x' }",
      "exec('ls')",
      "load 'evil.rb'"
    ]
    evasions.each do |src|
      assert FORBIDDEN_PATTERNS.any? { |p| src.match?(p) },
             "evasion form not caught by FORBIDDEN_PATTERNS: #{src}"
    end
  end

  def test_forbidden_patterns_do_not_catch_safe_forms
    safe = [
      "executor.run",
      "envelope.seal",
      "reload(path)",
      "send_email(to)",
      "fork_lift.drive",
      "payload.deliver",
      "env_prefix",
      "loadable",
      "systemd",
      "bindings_count",
      "evaluated"
    ]
    safe.each do |src|
      assert FORBIDDEN_PATTERNS.none? { |p| src.match?(p) },
             "safe form wrongly flagged by FORBIDDEN_PATTERNS: #{src}"
    end
  end

  def test_license_file_is_shipped_and_referenced
    root = File.expand_path("..", __dir__)
    license = File.join(root, "LICENSE")
    assert File.file?(license), "LICENSE file missing at repo root"
    assert_includes File.read(File.join(root, "dan.gemspec")), "LICENSE",
                    "LICENSE not shipped via spec.files"
    assert_includes File.read(File.join(root, "README.md")), "LICENSE",
                    "README does not reference the LICENSE file"
  end

  def test_every_lib_file_declares_frozen_string_literal
    missing = lib_files.reject do |file|
      File.foreach(file).first(3).any? { |l| l.include?("frozen_string_literal: true") }
    end
    assert_empty missing, missing.join("\n")
  end
end
