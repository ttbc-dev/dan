# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"

class TestBootstrap < Minitest::Test
  # Process and environment primitives allowed ONLY inside the adapter
  # boundary (lib/dan/adapters/**): explicit-argv Process.spawn and the
  # allowlisted ENV read. Shell invocation (system/exec/backtick/IO.popen/
  # Open3) stays banned in every lib file.
  PROCESS_ENV_PATTERNS = [
    /\bENV\b|\benv\b/,
    /\bspawn\b/
  ].freeze

  FORBIDDEN_PATTERNS = ([
    /\beval\b/,
    /\bmodule_eval\b|\bclass_eval\b|\binstance_eval\b/,
    /\bmodule_exec\b|\bclass_exec\b|\binstance_exec\b/,
    /\bbinding\b/,
    /\b__send__\b|\bpublic_send\b|\bsend\b/,
    /\bopen\s*\(?\s*['"]\|/,
    /\bsystem\b|\bfork\b|\bexec\b|\bload\b|IO\.popen|\bOpen3\b|`|%x\W/,
    /\bmethod_missing\b|\brespond_to_missing\?\b/,
    /\bdefine_method\b/,
    /\bconst_missing\b/,
    /\bconst_get\b/,
    /\bObjectSpace\b/,
    /\bRUBY_ENGINE\b/,
    /\bRUBY_VERSION\b/,
    /\.inspect\b|\bp\b|\bpp\b/
  ] + PROCESS_ENV_PATTERNS).freeze

  # Patterns that remain forbidden inside adapter files: everything
  # except the explicit-argv spawn and allowlisted ENV read.
  ADAPTER_FORBIDDEN_PATTERNS = FORBIDDEN_PATTERNS.reject do |pattern|
    PROCESS_ENV_PATTERNS.include?(pattern)
  end.freeze

  # The carve-out stays narrow inside the adapter boundary: the injected
  # process collaborator methods may only appear as `@process.<name>`
  # calls on the exact `@process` ivar (the `@` lookbehind keeps
  # `@@process` — including `@@` formed by whitespace removal in the
  # normalized form — from smuggling the same substring; an identifier
  # char directly before `@process` is not valid Ruby and only occurs in
  # the whitespace-free normalized form, where it is benign). The
  # explicit-argv pair form lives in spawn_child. Any other receiver — a
  # bare call, a constant receiver, or an ivar aliased to Process/Kernel —
  # could PATH-search, route through a shell, or bypass the collaborator.
  ADAPTER_COLLABORATOR_ALLOWED =
    /(?<!@)@process\.(?:spawn|kill|waitpid2|clock_gettime)/

  # `ENV` may only appear as an allowlisted-name lookup on the
  # allowlist-loop variable `name` itself: `ENV[name]` (optionally
  # parenthesized) or `ENV.key?(name)`, and only inside the allowlist
  # loop `names.each do |name| ... end` (child_environment). A literal
  # `name` alone does not prove the binding: a reassigned or shadowed
  # `name` (`name = "GH_TOKEN"; env[name] = ENV[name]`, a def/block
  # param, a for target, a rescue var or a pattern binding) would read a
  # variable outside the allowlist. Every other key form — literals,
  # composed expressions, other identifiers — and every other access form
  # (`to_h`, `each`, `clone`, `fetch`, …) stay forbidden.
  ADAPTER_ENV_ALLOWED =
    /ENV(?:\.key\?\(\s*name\s*\)|\[(?=\s*(?:name|\(\s*name\s*\))\s*\]))/

  # The allowlist loop header is the only legitimate `|name|` binding;
  # its body ends at the first following `end` at the same indentation
  # (the repository's uniform two-space style).
  ADAPTER_ENV_LOOP_HEADER = /\A(\s*)names\.each\s+do\s*\|\s*name\s*\|\s*\z/

  # `name` may never be (re)assigned or rebound inside the allowlist
  # loop; outside it, a plain assignment to `name` is likewise
  # off-contract (a `def` parameter in another method is not an
  # assignment and is allowed).
  ADAPTER_NAME_ASSIGN = Regexp.union(
    /\bname\s*(?:\|\||&&|\*\*|<<|>>|[+\-*\/%^|&])?=(?![=>~])/,
    /\bname\s*,/
  )
  ADAPTER_NAME_BINDING = Regexp.union(
    ADAPTER_NAME_ASSIGN,
    /\|[^|]*\bname\b[^|]*\|/,
    /\bfor\s+name\b/,
    /=>\s*name\b/,
    /->\s*\(?\s*name\b/,
    /\bdef\s+\S*\([^)]*\bname\b/,
    /\bin\s+[\[{][^\]}]*\bname\b/
  )

  # `@process.spawn` may only appear in the exact contract call: the
  # positional prefix `environment, [program, program], *arguments,` (the
  # pair is tied to the `program` local, which must be bound exactly once
  # to the slash-validated `argv[0]`), followed by exactly the six
  # keyword arguments — `in: stdin_r`, `out: stdout_w`, `err: stderr_w`,
  # `pgroup: true`, `unsetenv_others: true`, `close_others: true` (each
  # key once, no extra positionals or keys, each `true` word-terminated)
  # — and only contract characters. Any other argument region — a
  # variable-assigned command pair, omitted or duplicated spawn options,
  # a string literal command, a heredoc or a composed argument — is
  # off-contract. Checked on the joined and normalized forms (the
  # argument list can span physical lines); `[^)]*` keeps the match
  # inside the call's own parentheses so a distant pair cannot satisfy
  # it.
  ADAPTER_SPAWN_PREFIX =
    /\A\s*environment\s*,\s*\[\s*program\s*,\s*program\s*\]\s*,\s*\*\s*arguments\s*,/
  ADAPTER_SPAWN_ARGS = /\A[\w@$\[\]*:,\s]+\z/
  ADAPTER_SPAWN_KWARG_KEYS = %w[
    close_others err in out pgroup unsetenv_others
  ].freeze
  ADAPTER_SPAWN_REQUIRED = [
    /\bin\s*:\s*stdin_r\b/,
    /\bout\s*:\s*stdout_w\b/,
    /\berr\s*:\s*stderr_w\b/,
    /pgroup\s*:\s*true(?!\w)/,
    /unsetenv_others\s*:\s*true(?!\w)/,
    /close_others\s*:\s*true(?!\w)/
  ].freeze

  # Process and Kernel may never appear as call receivers inside the
  # adapter boundary: constants (`Process::CLOCK_MONOTONIC`) stay
  # allowed inline, but `Process.`/`Kernel.` receiver calls, method
  # calls on namespaced constants (`Process::Sys.wait`), and bare
  # collaborator method names (`kill`, `waitpid2`, `clock_gettime`,
  # `spawn` — Kernel private methods are callable without a receiver)
  # would bypass the injected collaborator. Assigning the module or any
  # constant under it (`= Process`, `= ::Kernel`, `p = Process::Sys`,
  # `x <<= Process`, `p = Object::Kernel`) is likewise forbidden — an
  # aliased collaborator is a spoof, while the `process: Process`
  # keyword default is an argument, not an assignment.
  ADAPTER_PRIMITIVE_PATTERN =
    /\b(?:spawn|kill|waitpid2|clock_gettime)\b|\bENV\b|\b(?:Process|Kernel)\.|\b(?:Process|Kernel)::\w+\.|(?:(?<![=<>!~])|(?<=<<)|(?<=>>))=\s*(?:::)?(?:[A-Z]\w*::)*(?:Process|Kernel)\b/

  # `ENV[key] = value` writes the parent environment — the allowlist is a
  # read contract, never a write one. Checked before the allowed lookup
  # form is stripped; the non-greedy key crosses nested `]` (an injected
  # `]` in the key expression cannot hide the write), compound
  # assignments (`||=`, `&&=`, `+=`, `<<=`, `**=`, …) count as writes,
  # and `==`, `=>`, `=~`, `<=`, `>=` are not assignments.
  ADAPTER_ENV_WRITER =
    /ENV\[[^\n]*?\]\s*(?:\|\||&&|\*\*|<<|>>|[+\-*\/%^|&])?=(?![=>~])/

  def adapter_env_loop_ranges(lines)
    ranges = []
    lines.each_with_index do |line, idx|
      matched = ADAPTER_ENV_LOOP_HEADER.match(line)
      next unless matched

      indent = matched[1].length
      end_idx = ((idx + 1)...lines.length).find do |j|
        lines[j].strip == "end" && lines[j][/\A\s*/].length == indent
      end
      ranges << (idx..(end_idx || lines.length - 1))
    end
    ranges
  end

  def adapter_spawn_contract?(args)
    return false unless args.match?(ADAPTER_SPAWN_ARGS) && args.match?(ADAPTER_SPAWN_PREFIX)

    tail = args.sub(ADAPTER_SPAWN_PREFIX, "")
    ADAPTER_SPAWN_REQUIRED.all? { |req| tail.match?(req) } &&
      tail.scan(/(\w+)\s*:/).flatten.sort == ADAPTER_SPAWN_KWARG_KEYS &&
      tail.gsub(/\w+\s*:\s*\w+/, "").gsub(/[\s,]/, "").empty?
  end

  # Forbidden tokens left after the allowed contract forms are stripped.
  # Runs the same scan forms as source_forbidden? — each logical line,
  # the joined text and the normalized source — so a `#` inside a string
  # literal, a line split or an inline comment cannot hide a forbidden
  # `spawn`/`ENV`/`Process.`/`Kernel.` in any single representation.
  def adapter_forbidden_residuals(text)
    lines = scanned_lines(text)
    whole = [lines.join("\n"), normalized_source(text)]
    residuals = (lines + whole).flat_map do |form|
      residual = form
        .gsub(ADAPTER_COLLABORATOR_ALLOWED, "")
        .gsub(ADAPTER_ENV_ALLOWED, "")
      form.scan(ADAPTER_ENV_WRITER) + residual.scan(ADAPTER_PRIMITIVE_PATTERN)
    end
    # The spawn argument check needs the whole call, which can span
    # physical lines — applied to the joined and normalized forms. A
    # `@process.spawn` without parentheses, or whose argument region is
    # not the exact contract call, is off-contract.
    residuals += whole.flat_map do |form|
      calls = form.scan(/@process\.spawn\s*\(([^)]*)/).map(&:first)
      form.gsub(/@process\.spawn\s*\([^)]*/, "").scan(/@process\.spawn/) +
        calls.reject { |args| adapter_spawn_contract?(args) }
    end
    # The spawn pair is tied to `program`: it must be bound exactly once,
    # to the slash-validated `argv[0]`, and never rebound.
    joined = lines.join("\n")
    if joined.match?(/@process\.spawn/)
      program_assigns = joined.scan(/\bprogram\s*=(?![=>~])/)
      unless program_assigns.length == 1 && joined.match?(/^\s*program\s*=\s*argv\[0\]\s*$/)
        residuals << "program is not bound exactly to argv[0]"
      end
    end
    # ENV lookups are only legitimate inside the allowlist loop, and
    # inside that loop `name` may take no second binding (assignment,
    # nested block param, def/lambda param, for target, rescue var or
    # pattern binding) that would shadow the loop variable.
    ranges = adapter_env_loop_ranges(lines)
    lines.each_with_index do |line, idx|
      next unless line.match?(/\bENV\b/)
      next if ranges.any? { |range| range.cover?(idx) }

      residuals << line.strip
    end
    ranges.each do |range|
      lines[range].each_with_index do |line, offset|
        next if offset.zero? # the loop header's own |name| binding

        residuals += line.scan(ADAPTER_NAME_BINDING)
      end
    end
    # The `name` binding rules only apply to a file that declares the
    # allowlist loop (child_environment); other adapter files may use a
    # local named `name` freely.
    unless ranges.empty?
      lines.each_with_index do |line, idx|
        next if ranges.any? { |range| range.cover?(idx) }

        residuals += line.scan(ADAPTER_NAME_ASSIGN)
      end
    end
    residuals.uniq
  end

  def adapter_primitives_in_contract?(text)
    adapter_forbidden_residuals(text).empty?
  end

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

  def adapter_files
    Dir[File.expand_path("../lib/dan/adapters/**/*.rb", __dir__)]
  end

  def core_files
    lib_files - adapter_files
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
      patterns = adapter_files.include?(file) ? ADAPTER_FORBIDDEN_PATTERNS : FORBIDDEN_PATTERNS
      scanned_lines(File.read(file)).each.with_index(1) do |line, lineno|
        patterns.each do |pattern|
          offenses << "#{file}:#{lineno}: #{line.strip}" if line.match?(pattern)
        end
      end
      joined = scanned_lines(File.read(file)).join("\n")
      compact = normalized_source(File.read(file))
      patterns.each do |pattern|
        offenses << "#{file}: multi-line split matches #{pattern.inspect}" if joined.match?(pattern)
        offenses << "#{file}: normalized form matches #{pattern.inspect}" if compact.match?(pattern)
      end
    end
    assert_empty offenses, offenses.join("\n")
  end

  # The process/ENV carve-out is limited to the adapter boundary and is
  # actually exercised there; Core files never use those primitives.
  def test_adapter_boundary_carve_out
    refute_empty adapter_files
    adapter_files.each do |file|
      text = File.read(file)
      assert source_forbidden?(text, ADAPTER_FORBIDDEN_PATTERNS) == false,
             "adapter file uses a forbidden construct: #{file}"
    end
    assert adapter_files.any? { |file| PROCESS_ENV_PATTERNS.any? { |p| File.read(file).match?(p) } },
           "no adapter file exercises the process/ENV carve-out"
    core_files.each do |file|
      text = File.read(file)
      refute PROCESS_ENV_PATTERNS.any? { |p| scanned_lines(text).any? { |l| l.match?(p) } },
             "core file uses process/ENV primitives: #{file}"
    end
  end

  # Inside the adapter boundary the spawn/ENV carve-out enforces the
  # documented contract, not just the file location: spawn only through
  # the injected @process collaborator, ENV only through
  # allowlisted-name lookups, and no Process/Kernel receiver calls.
  def test_adapter_primitives_stay_in_contract
    adapter_files.each do |file|
      residuals = adapter_forbidden_residuals(File.read(file))
      assert_empty residuals,
                 "adapter file uses off-contract process/ENV primitives: #{file}: #{residuals.inspect}"
    end
  end

  def test_adapter_guards_catch_evasion_forms
    bad = [
      "Process.spawn(env, 'ls')",
      "Kernel.spawn('id')",
      "spawn('ls')",
      "spawn 'ls'",
      "obj.spawn('ls')",
      "@shortcut = Process\n@shortcut.spawn(env, cmd)",
      "@other.spawn(env, cmd)",
      "Process.kill('TERM', pid)",
      "Kernel.system('ls')",
      "Process.\nspawn('ls')",
      "spawn( # note\n  'ls'\n)",
      "banner = \"v1# \"; Process.spawn(env, \"ls\")",
      "ENV['GH_TOKEN']",
      'ENV["GH_TOKEN"]',
      "ENV[%(GH_TOKEN)]",
      "ENV[:gh_token]",
      "ENV[?x]",
      "ENV[<<~KEY]\nGH_TOKEN\nKEY",
      "ENV[0]",
      "ENV.fetch('X')",
      "ENV.to_h",
      "ENV.each { |k, v| }",
      "ENV.clone",
      "ENV\n['GH_TOKEN']",
      "ENV[ # note\n  'GH_TOKEN'\n]",
      "tag = \"k# \"; ENV[\"GH_TOKEN\"]",
      "ENV[name] = \"injected\"",
      "ENV[name]=\"injected\"",
      "ENV[name] ||= \"injected\"",
      "ENV[name] += \"injected\"",
      "ENV[a[0]] = \"injected\"",
      'ENV[name + "]"] = "injected"',
      "ENV[`KEY`]",
      "ENV[/pat/]",
      "ENV[(\"GH_TOKEN\")]",
      "ENV[name + \"_TOKEN\"]",
      "ENV[name.upcase]",
      "ENV[(name + \"lit\")]",
      "ENV[a[0]]",
      "ENV.key?(\"GH_TOKEN\")",
      "ENV.key?(name.upcase)",
      "ENV.key?(name + \"_TOKEN\")",
      "ENV.key?(names[0])",
      "ENV[name] <<= \"injected\"",
      "@process.spawn(env, \"sh -c ls\")",
      "@process.spawn(env, prog)",
      "@process.spawn(env, [prog, other])",
      "@process.spawn \"ls\"",
      "@process.spawn(env, \"sh -c ls [x, x]\")",
      "@process.spawn(env, \"cmd\", [prog, prog])",
      "@process.spawn(env, %[x, x])",
      "@process.spawn(env, ?x, [prog, prog])",
      "@process.spawn(env, <<~ARG, [prog, prog])\nls\nARG",
      "@process.spawn(env, cmd || [prog, prog])",
      "@process.spawn(environment, [cmd, cmd], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = \"sh\"\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true, shell: true)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, in: other_io, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true_flag, unsetenv_others: true, close_others: true)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, @extra, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: r, out: leak_io, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)\nprogram = \"sh\"",
      "ENV[name]",
      "ENV.key?(name)",
      "name = \"GH_TOKEN\"\nenvironment[name] = ENV[name]",
      "name = \"GH_TOKEN\"\nnames.each do |name|\n  environment[name] = ENV[name]\nend",
      "names.each do |name|\n  name = \"GH_TOKEN\"\n  ENV[name]\nend",
      "names.each do |name|\n  name ||= \"GH_TOKEN\"\n  ENV[name]\nend",
      "names.each do |name|\n  name += \"_TOKEN\"\n  ENV[name]\nend",
      "def probe(name)\n  ENV[name]\nend",
      "names.each do |name|\n  ->(name) { ENV[name] }.call(\"GH_TOKEN\")\nend",
      "names.each do |name|\n  for name in candidates do\n    ENV[name]\n  end\nend",
      "names.each do |name|\n  candidates.each do |name|\n    ENV[name]\n  end\nend",
      "names.each do |name|\n  begin\n    ENV[name]\n  rescue => name\n    ENV[name]\n  end\nend",
      "names.each do |name|\n  case params\n  in {name:}\n    ENV[name]\n  end\nend",
      "ENV[other_name]",
      "ENV[(other_name)]",
      "ENV.key?(key)",
      "@process = Process",
      "helper = Kernel",
      "p = ::Process",
      "p = ::Kernel",
      "x <<= ::Process",
      "x = Object::Process",
      "p = Process::Sys",
      "x = ::Kernel::Foo",
      "clock = Process::CLOCK_MONOTONIC",
      "@@process.spawn(env, cmd)",
      "Process::Sys.wait(pid)",
      "Process::UID.eid",
      "kill(\"TERM\", pid)",
      "waitpid2(pid)",
      "clock_gettime(Process::CLOCK_MONOTONIC)"
    ]
    bad.each do |src|
      refute adapter_primitives_in_contract?(src),
             "adapter evasion not caught: #{src.inspect}"
    end

    good = [
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\n@process.spawn(\n  environment, [program, program], *arguments,\n  in: stdin_r, out: stdout_w, err: stderr_w,\n  pgroup: true, unsetenv_others: true, close_others: true\n)",
      "@process.clock_gettime(Process::CLOCK_MONOTONIC)",
      "@process.waitpid2(pid, Process::WNOHANG)",
      "names.each do |name|\n  environment[name] = ENV[name]\nend",
      "names.each do |name|\n  if credential_name?(name)\n    denied << name\n  elsif ENV.key?(name)\n    environment[name] = ENV[name]\n  end\nend",
      "names.each do |name|\n  environment[name] = ENV[(name)]\nend",
      "names.each do |name|\n  environment[name] = ENV[ name ]\nend",
      "names.each do |name|\n  environment[name] = ENV[name]\n  ENV[name] == \"expected\"\nend",
      "@process.kill(\"TERM\", -pid)",
      "pid = spawn_child(argv, environment, r, w, e)"
    ]
    good.each do |src|
      assert adapter_primitives_in_contract?(src),
             "in-contract form wrongly flagged: #{src.inspect}"
    end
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
