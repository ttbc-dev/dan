# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"

class TestBootstrap < Minitest::Test
  FORBIDDEN_PATTERNS = [
    /\beval\b/,
    /\bmodule_eval\b|\bclass_eval\b|\binstance_eval\b/,
    /\bmodule_exec\b|\bclass_exec\b|\binstance_exec\b/,
    /\bbinding\b/,
    /\b__send__\b|\bpublic_send\b|\bsend\b/,
    /\bENV\b|\benv\b/,
    /\bopen\s*\(?\s*['"]\|/,
    /\bsystem\b|\bspawn\b|\bfork\b|\bexec\b|\bload\b|IO\.popen|\bOpen3\b|`|%x\W/,
    /\bmethod_missing\b|\brespond_to_missing\?\b/,
    /\bdefine_method\b/,
    /\bconst_missing\b/,
    /\bconst_get\b/,
    /\bObjectSpace\b/,
    /\bRUBY_ENGINE\b/,
    /\bRUBY_VERSION\b/,
    /\.inspect\b|\bp\b|\bpp\b/
  ].freeze

  # Constructs banned outside the CLI boundary (lib/dan/cli.rb): Core performs
  # no output and builds no display strings, so every implicit/explicit
  # object-to-string serialization path — console IO, interpolation, casts,
  # printf-family — is confined to the rendering layer.
  NON_CLI_PATTERNS = [
    /\bputs\b|\bprint(?:f)?\b|\bwarn\b|\bgets\b|\breadline\b/,
    /\bSTD(?:OUT|ERR|IN)\b|\$std(?:out|err|in)\b/,
    /\#\{/,
    /\.to_s\b|\.to_str\b|\bString\s*\(|\bformat\b|\bsprintf\b/
  ].freeze

  def lib_files
    Dir[File.expand_path("../lib/**/*.rb", __dir__)]
  end

  # Collapse Ruby line-continuation points so a call split across physical
  # lines (`obj.\nmethod`, `obj\n.method`, `foo \<newline> .method`) still
  # scans as one logical line.
  def logical_lines(text)
    text.gsub(/\.\s*\n\s*/, ".").gsub(/\n\s*\./, ".").gsub(/\\\n\s*/, " ").lines
  end

  def test_module_skeleton_exists
    %i[Domain Policy Readiness Dependency Availability Priority Selection Adapters CLI].each do |mod|
      assert Dan.const_defined?(mod), "Dan::#{mod} is not defined"
    end
  end

  def test_core_loads_without_network_credentials_or_mcp
    lib = File.expand_path("../lib", __dir__)
    script = <<~RUBY
      lib = #{lib.dump}
      before = $LOADED_FEATURES.dup
      $LOAD_PATH.unshift lib
      require "dan"
      foreign = ($LOADED_FEATURES - before).reject { |f| f.start_with?(lib + "/") }
      foreign.each { |f| warn "external feature loaded by require 'dan': \#{f}" }
      exit(foreign.empty? ? 0 : 1)
    RUBY
    _out, err, status = Open3.capture3(RbConfig.ruby, "-e", script)
    assert status.success?,
           "require 'dan' pulled in external features (network/credentials/MCP must be absent):\n#{err}"
  end

  # Every shipped file must load on its own: a file that references another
  # dan module require_relative's it instead of relying on require order in
  # dan.rb (which would make `require "dan/readiness"` alone raise NameError).
  def test_every_lib_file_is_independently_requireable
    lib = File.expand_path("../lib", __dir__)
    failures = lib_files.filter_map do |file|
      feature = file.delete_prefix("#{lib}/").delete_suffix(".rb")
      _out, err, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", "require #{feature.dump}")
      "#{feature}: #{err}" unless status.success?
    end
    assert_empty failures, failures.join("\n")
  end

  # INV-022: require "dan/selection" must also resolve the constants
  # record.rb dereferences at call time (Domain, Schema, Availability) —
  # a latent NameError on decode is a missing require, not a feature.
  def test_selection_module_resolves_its_dependencies
    lib = File.expand_path("../lib", __dir__)
    script = <<~RUBY
      $LOAD_PATH.unshift #{lib.dump}
      require "dan/selection"
      missing = %i[Domain Schema Availability].reject { |c| Dan.const_defined?(c) }
      missing += %i[Loader Results Coverage].reject { |c| Dan::Domain.const_defined?(c) }
      missing += %i[CanonicalJson Error Violation].reject { |c| Dan::Schema.const_defined?(c) }
      missing << :"Availability.exclusion_match" unless Dan::Availability.respond_to?(:exclusion_match)
      exit(missing.empty? ? 0 : 1)
    RUBY
    _out, err, status = Open3.capture3(RbConfig.ruby, "-e", script)
    assert status.success?, "require 'dan/selection' left dependencies unresolved:\n#{err}"
  end

  # Comment-stripped logical lines of a source text, shared by the guard
  # tests and the evasion meta-tests.
  def scanned_lines(text)
    logical_lines(text).reject { |l| l.lstrip.start_with?("#") }
  end

  # Whitespace-free, comment-free normalization of `text`: inline comments
  # (`#` not immediately after a quote) are stripped and all whitespace is
  # removed, so dot-space splits (`x. inspect`, `IO .popen`) and
  # comment-injected call sites (`open( # note\n "|ls")`) reduce to the
  # compact form the patterns are written for.
  def normalized_source(text)
    scanned_lines(text)
      .map { |line| line.sub(/(?<!['"])#.*/, "") }
      .join
      .gsub(/\s+/, "")
  end

  # True when `text` contains a forbidden construct: patterns run over each
  # logical line, over the newline-joined text, and over the fully
  # normalized form, so calls split across brackets/newlines/whitespace or
  # hidden behind inline comments cannot evade `\s*` gaps.
  def source_forbidden?(text, patterns = FORBIDDEN_PATTERNS)
    lines = scanned_lines(text)
    joined = lines.join("\n")
    compact = normalized_source(text)
    lines.any? { |line| patterns.any? { |p| line.match?(p) } } ||
      patterns.any? { |p| joined.match?(p) } ||
      patterns.any? { |p| compact.match?(p) }
  end

  def test_core_has_no_runtime_branches_or_metaprogramming
    offenses = []
    lib_files.each do |file|
      scanned_lines(File.read(file)).each.with_index(1) do |line, lineno|
        FORBIDDEN_PATTERNS.each do |pattern|
          offenses << "#{file}:#{lineno}: #{line.strip}" if line.match?(pattern)
        end
      end
      joined = scanned_lines(File.read(file)).join("\n")
      compact = normalized_source(File.read(file))
      FORBIDDEN_PATTERNS.each do |pattern|
        offenses << "#{file}: multi-line split matches #{pattern.inspect}" if joined.match?(pattern)
        offenses << "#{file}: normalized form matches #{pattern.inspect}" if compact.match?(pattern)
      end
    end
    assert_empty offenses, offenses.join("\n")
  end

  def test_console_io_and_serialization_are_confined_to_the_cli_file
    cli = File.expand_path("../lib/dan/cli.rb", __dir__)
    offenders = lib_files.reject { |f| f == cli }.select do |file|
      source_forbidden?(File.read(file), NON_CLI_PATTERNS)
    end
    assert_empty offenders, offenders.join("\n")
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
      "load 'evil.rb'",
      "open('|ls')",
      "open \"|ls|\"",
      "Kernel.open('|ls')",
      "Object.const_get(\"EN\" + \"V\")[\"GH_TOKEN\"]",
      "ObjectSpace.each_object { |o| o.to_h }",
      "p hash",
      "pp result"
    ]
    evasions.each do |src|
      assert source_forbidden?(src),
             "evasion form not caught by FORBIDDEN_PATTERNS: #{src}"
    end
  end

  def test_logical_line_normalization_catches_split_evasion
    splits = [
      "obj.\ninspect",
      "IO.\npopen('ls')",
      "foo \\\n  .inspect",
      "item.\nsend(:eval, '1')",
      "IO\n  .popen('ls')",
      "`ls\nid`",
      "open(\n  \"|ls\"\n)",
      "system(\n  'id'\n)",
      "obj. inspect",
      "x . inspect",
      "IO. popen('ls')",
      "IO .popen('ls')",
      "open( # note\n  \"|ls\"\n)",
      "eval # note\n  (1)"
    ]
    splits.each do |src|
      assert source_forbidden?(src), "line-split evasion not caught: #{src.inspect}"
    end
  end

  def test_non_cli_patterns_catch_output_and_serialization_forms
    outputs = [
      "puts hash",
      "warn msg",
      "print obj",
      "STDOUT.puts obj",
      "$stderr.puts obj",
      "gets",
      "readline",
      '"total: #{hash}"',
      "hash.to_s",
      "obj.to_str",
      "String(hash)",
      'format("%s", hash)',
      "sprintf('%s', hash)"
    ]
    outputs.each do |src|
      assert source_forbidden?(src, NON_CLI_PATTERNS),
             "output/serialization form not caught by NON_CLI_PATTERNS: #{src}"
    end
  end

  def test_non_cli_patterns_do_not_catch_safe_forms
    safe = [
      "printer_name",
      "warnings_count",
      "format_string",
      "reformatted",
      "to_s_count",
      "x.to_s_value",
      "Stringified",
      "sprintf_like"
    ]
    safe.each do |src|
      assert NON_CLI_PATTERNS.none? { |p| src.match?(p) },
             "safe form wrongly flagged by NON_CLI_PATTERNS: #{src}"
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
      "evaluated",
      "open(file)",
      "File.open(path)"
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

  def test_docs_referenced_by_readme_and_cli_are_shipped_in_gem
    root = File.expand_path("..", __dir__)
    spec = Dir.chdir(root) { Gem::Specification.load("dan.gemspec") }
    doc = "docs/technical-spec-v0.1.md"
    assert File.file?(File.join(root, doc)), "#{doc} missing from repo"
    assert_includes File.read(File.join(root, "README.md")), doc,
                    "README does not reference #{doc}"
    assert_includes spec.files, doc,
                    "#{doc} is referenced by README/CLI but omitted from spec.files"
  end

  def test_internal_review_artifacts_are_not_tracked
    root = File.expand_path("..", __dir__)
    tracked = Dir.chdir(root) do
      `git ls-files -- .review-target.md 2>/dev/null`.lines.map(&:strip) -
        `git ls-files -d -- .review-target.md 2>/dev/null`.lines.map(&:strip)
    end
    assert_empty tracked, ".review-target.md is tracked in the repository"
    ignored = Dir.chdir(root) { system("git", "check-ignore", "-q", "--no-index", ".review-target.md") }
    unless ignored
      ignored = File.readlines(File.join(root, ".gitignore"), chomp: true)
        .reject { |l| l.lstrip.start_with?("#") }
        .any? { |l| l.strip.match?(%r{(?:^|/)\.?review-target\.md$}) }
    end
    assert ignored, ".review-target.md is not covered by .gitignore"
  end

  def test_every_lib_file_declares_frozen_string_literal
    missing = lib_files.reject do |file|
      File.foreach(file).first(3).any? { |l| l.include?("frozen_string_literal: true") }
    end
    assert_empty missing, missing.join("\n")
  end
end
