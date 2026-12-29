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
  # Collaborator calls are pinned to their contract argument forms as
  # well: `kill` only ever signals the spawned process group
  # (`kill(signal, -pid)` inside signal_group, `kill(0, -pid)` liveness
  # probe), `waitpid2` only reaps `pid` with WNOHANG, and `clock_gettime`
  # only reads the monotonic clock. `@process.spawn` keeps a bare
  # allowance because its argument region is verified separately below.
  # Any other argument list — `@process.kill(9, -1)` signalling an
  # arbitrary group — fails the strip and leaves `kill`/`@process` as
  # residuals.
  ADAPTER_COLLABORATOR_ALLOWED =
    /(?<!@)@process\.(?:spawn|kill\s*\(\s*(?:signal|0)\s*,\s*-\s*pid\s*\)|waitpid2\s*\(\s*pid\s*,\s*Process::WNOHANG\s*\)|clock_gettime\s*\(\s*Process::CLOCK_MONOTONIC\s*\))/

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
  # Inside the allowlist loop body the loop variable may only occur in
  # the four contract uses: the credential check, the denied record, the
  # allowlisted ENV reads, and the environment assignment built from
  # them. Everything else — assignment, block/for/rescue/lambda/def
  # params, every case/in or `=>` pattern-binding form, mutation,
  # `local_variable_set`, a plain `name` read — is a second binding or
  # an off-contract use. Enumerating binding syntaxes cannot be
  # exhaustive (a bare `in name` rebinds without any of the listed
  # forms), so the guard strips exactly these allowed uses and then
  # flags any residual `name`/`names` token — fail-closed against
  # binding constructs the union below does not know about.
  ADAPTER_NAME_USE = Regexp.union(
    /environment\s*\[\s*name\s*\]\s*=\s*ENV\s*\[\s*\(?\s*name\s*\)?\s*\]/,
    /ENV\s*\[\s*\(?\s*name\s*\)?\s*\]/,
    /ENV\.key\?\s*\(\s*name\s*\)/,
    /credential_name\?\s*\(\s*name\s*\)/,
    /denied\s*<<\s*name\b/
  )
  ADAPTER_NAME_RESIDUAL = /\bnames?\b/
  ADAPTER_NAME_OUTSIDE = Regexp.union(
    ADAPTER_NAME_ASSIGN,
    /\bdef\s+(?:self\.)?name\b/,
    /\bname\s*\[/,
    /\bname\s*<</,
    /\bname\s*\(/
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

  # The allowlist loop may only appear inside `def child_environment(names)`
  # — a same-shape `names.each do |name|` anywhere else iterates an
  # attacker-chosen `names` and would read `ENV` for arbitrary keys.
  ADAPTER_ENV_LOOP_DEF = /\A\s*def\s+child_environment\s*\(\s*names\s*\)\s*\z/

  # Returns [ranges, bad_headers]: a range covers a `names.each do |name|`
  # loop only when its nearest enclosing def is `child_environment(names)`
  # AND a same-indent bare `end` line closes it. Either check failing is
  # fail-closed — the header is reported and NOT ranged, so `ENV` in its
  # body lines stays residual (a `end # comment`/`end;`/mis-indented `end`
  # cannot stretch the allowed region past the loop's real end).
  def adapter_env_loop_ranges(lines)
    ranges = []
    bad = []
    lines.each_with_index do |line, idx|
      matched = ADAPTER_ENV_LOOP_HEADER.match(line)
      next unless matched

      indent = matched[1].length
      enclosing_def = (0...idx).reverse_each.find do |i|
        lines[i].match?(/\A\s*def\b/) && lines[i][/\A\s*/].length < indent
      end
      unless enclosing_def && lines[enclosing_def].match?(ADAPTER_ENV_LOOP_DEF)
        bad << idx
        next
      end

      end_idx = ((idx + 1)...lines.length).find do |j|
        lines[j].strip == "end" && lines[j][/\A\s*/].length == indent
      end
      if end_idx
        ranges << (idx..end_idx)
      else
        bad << idx
      end
    end
    [ranges, bad]
  end

  def adapter_spawn_contract?(args)
    return false unless args.match?(ADAPTER_SPAWN_ARGS) && args.match?(ADAPTER_SPAWN_PREFIX)

    tail = args.sub(ADAPTER_SPAWN_PREFIX, "")
    ADAPTER_SPAWN_REQUIRED.all? { |req| tail.match?(req) } &&
      tail.scan(/(\w+)\s*:/).flatten.sort == ADAPTER_SPAWN_KWARG_KEYS &&
      tail.gsub(/\w+\s*:\s*\w+/, "").gsub(/[\s,]/, "").empty?
  end

  # Canonical bindings for the locals that feed the collaborator calls,
  # the allowlist ENV lookup, the response pipeline and the bounded waits
  # — stripped before the write-flag scan so only these literal forms
  # survive. The spawn arg check pins the call's *shape*; these pin the
  # *provenance* of the locals referenced inside it (a rebound
  # `argv`/`arguments`/`stdin_r`/`registration` would satisfy the textual
  # contract while carrying a forged command, forged env, a redirected fd
  # or a spoofed registration — pi C-2). Every call argument list is the
  # literal contract form — an argument-region wildcard (`[^)]*`) would
  # strip an injected `spawn_child(["/bin/sh", …], leaked_env, …)` along
  # with the legit bind (pi C-R1), and `waitpid2`'s arguments must repeat
  # the collaborator pin or the strip hides a blocking/other-pid wait
  # (pi C-R3). Most entries end at `(?=$|\n)` — a canonical bind is a
  # whole statement, so a trailing `+ x`/`.x` continuation is
  # off-contract; the `= {`/`instance_of?(Integer)` head-pins stop at the
  # multi-line literal or the line-continuation instead, and the tail is
  # scanned normally so an appended expression cannot hide.
  ADAPTER_CANONICAL_BINDS = [
    /program\s*=\s*argv\s*\[\s*0\s*\](?=$|\n)/,
    /arguments\s*=\s*argv\.length\s*>\s*1\s*\?\s*argv\s*\[\s*1\s*\.\.\s*\]\s*:\s*\[\s*\](?=$|\n)/,
    /\*\s*arguments\b/,
    /environment\s*=\s*\{\s*\}(?=$|\n)/,
    /environment\s*,\s*denied\s*=\s*child_environment\s*\(\s*registration\.env_allowlist\s*\)(?=$|\n)/,
    /environment\s*\[\s*name\s*\]\s*=\s*ENV\s*\[\s*name\s*\](?=$|\n)/,
    /pid\s*=\s*nil(?=$|\n)/,
    /pid\s*=\s*spawn_child\s*\(\s*(?:registration\s*\.\s*)?argv\s*,\s*environment\s*,\s*\w+\s*,\s*\w+\s*,\s*\w+\s*\)(?=$|\n)/,
    /(stdin|stdout|stderr)_r\s*,\s*\1_w\s*=\s*IO\.pipe(?=$|\n)/,
    /ios\s*=\s*\[\s*\](?=$|\n)/,
    /ios\.push\s*\(\s*(stdin|stdout|stderr)_r\s*,\s*\1_w\s*\)(?=$|\n)/,
    /readers\s*=\s*\{\s*stdout_r\s*=>\s*:stdout\s*,\s*stderr_r\s*=>\s*:stderr\s*\}(?=$|\n)/,
    /writers\s*=\s*\[\s*stdin_w\s*\](?=$|\n)/,
    /ready\s*=\s*IO\.select\s*\(\s*readers\.keys\s*,\s*writers\s*,\s*nil\s*,\s*remaining\s*\)(?=$|\n)/,
    /index\s*=\s*\{\s*\}(?=$|\n)/,
    /index\s*\[\s*key\s*\]\s*=\s*frozen(?=$|\n)/,
    /frozen\s*=\s*freeze_registration\s*\(\s*registration\s*\)(?=$|\n)/,
    /key\s*=\s*\[\s*frozen\.id\s*,\s*frozen\.version\s*\](?=$|\n)/,
    /denied\s*=\s*\[\s*\](?=$|\n)/,
    /denied\s*<<\s*name(?=$|\n)/,
    /denied\.uniq\.sort/,
    /deadline\s*=\s*monotonic_now\s*\+\s*(?:max_wall_ms|KILL_GRACE_MS)\s*\/\s*1000\.0(?=$|\n)/,
    /deadline\s*=\s*effective_deadline\s*\(\s*limits\.max_wall_ms\s*\)(?=$|\n)/,
    /remaining\s*=\s*deadline\s*-\s*monotonic_now(?=$|\n)/,
    /limits\s*=\s*registration\.limits(?=$|\n)/,
    /payload\s*=\s*JSON\.generate\s*\(\s*request\s*\)(?=$|\n)/,
    /registration\s*=\s*@registrations\s*\[\s*\[\s*rule_ref\s*\[\s*"id"\s*\]\s*,\s*rule_ref\s*\[\s*"version"\s*\]\s*\]\s*\](?=$|\n)/,
    /rule_ref\s*=\s*request\s*\[\s*"rule"\s*\](?=$|\n)/,
    /failure\s*=\s*Readiness::Observation\.new\s*\(\s*response\s*:\s*nil\s*,\s*external\s*:\s*nil\s*\)(?=$|\n)/,
    /exchange\s*=\s*exchange\s*\(\s*registration\s*,\s*payload\s*,\s*limits\s*,\s*deadline\s*\)(?=$|\n)/,
    /response\s*=\s*JSON\.parse\s*\(\s*out\s*\)(?=$|\n)/,
    /observation\s*=\s*\{/,
    /external\s*=\s*\{/,
    /members\s*=\s*\{/,
    /out\s*=\s*\+""(?=$|\n)/,
    /out\s*<<\s*chunk(?=$|\n)/,
    /stderr_total\s*=\s*0(?=$|\n)/,
    /stderr_total\s*\+=\s*chunk\.bytesize(?=$|\n)/,
    /chunk\s*=\s*io\.readpartial\s*\(\s*READ_CHUNK_BYTES\s*\)(?=$|\n)/,
    /offset\s*=\s*0(?=$|\n)/,
    /offset\s*\+=\s*written(?=$|\n)/,
    /total\s*=\s*payload\.bytesize(?=$|\n)/,
    /written\s*=\s*io\.write_nonblock\s*\(\s*payload\.byteslice\s*\(\s*offset\s*,\s*total\s*-\s*offset\s*\)\s*\)(?=$|\n)/,
    /pump_status\s*,\s*out\s*,\s*stderr_total\s*=\s*pump_streams\s*\(\s*stdin_w\s*,\s*payload\s*,\s*stdout_r\s*,\s*stderr_r\s*,\s*limits\s*,\s*deadline\s*\)(?=$|\n)/,
    /wait_status\s*,\s*child_status\s*=\s*wait_child\s*\(\s*pid\s*,\s*deadline\s*\)(?=$|\n)/,
    /response\s*=\s*exchange\s*\[\s*0\s*\](?=$|\n)/,
    /observation\s*=\s*exchange\s*\[\s*1\s*\](?=$|\n)/,
    /waited\s*=\s*@process\.waitpid2\s*\(\s*pid\s*,\s*Process::WNOHANG\s*\)(?=$|\n)/,
    /reaped\s*=\s*reap_child\s*\(\s*pid\s*(?:\s*,\s*deadline\s*)?\)(?:\s*unless\s*reaped)?(?=$|\n)/,
    /gone\s*=\s*wait_group_gone\s*\(\s*pid\s*(?:\s*,\s*deadline\s*)?\)(?:\s*unless\s*gone)?(?=$|\n)/,
    /\[\s*@deadline_monotonic\s*,\s*deadline\s*\]\s*\.min(?=$|\n)/,
    /size\s*=\s*Schema::CanonicalJson\.bounded_size\s*\(\s*request\s*,\s*limits\.max_request_bytes\s*,\s*Schema::Validator::MAX_DEPTH\s*\)(?=$|\n)/,
    /id\s*=\s*frozen_string\s*\(\s*registration\.id\s*,\s*"id"\s*\)(?=$|\n)/,
    /version\s*=\s*registration\.version(?=$|\n)/,
    /argv\s*=\s*frozen_array\s*\(\s*registration\.argv\s*,\s*"argv"\s*\)(?=$|\n)/,
    /env_allowlist\s*=\s*frozen_array\s*\(\s*registration\.env_allowlist\s*,\s*"env_allowlist"\s*\)(?=$|\n)/,
    /inputs\s*=\s*frozen_array\s*\(\s*registration\.inputs\s*,\s*"inputs"\s*\)(?=$|\n)/,
    /limits\s*=\s*frozen_limits\s*\(\s*registration\.limits\s*\)(?=$|\n)/,
    /copy\s*=\s*String\.new\s*\(\s*value\s*\)(?=$|\n)/,
    /copy\s*=\s*\[\s*\*\s*values\s*\]\s*\.map\s*\{\s*\|\s*element\s*\|\s*frozen_string\s*\(\s*element\s*,\s*field\s*\)\s*\}(?=$|\n)/,
    /@process\s*=\s*process(?=$|\n)/,
    /@process\s*=\s*process\s*\|\|\s*SystemProcess\.new(?=$|\n)/,
    /@registrations\s*=\s*index\.freeze(?=$|\n)/,
    /@deadline_monotonic\s*=\s*deadline_monotonic(?=$|\n)/
  ].freeze

  # The method set of the spawn-boundary file is fixed: every `def` must
  # carry exactly one of these signatures. A new or restated def —
  # `def nuke(pid, signal)` reusing the pinned collaborator argument
  # names (pi C-R2), a second `def monotonic_now` shadowing the clock
  # (pi K-R2), or a `def name` the ENV lookup would resolve — is
  # off-contract, and so is any extra `def` on top of this list.
  ADAPTER_DEF_SIGNATURES = [
    /def\s+initialize\s*\(\s*registrations\s*:\s*,\s*process\s*:\s*nil\s*,\s*deadline_monotonic\s*:\s*nil\s*\)/,
    /def\s+spawn\s*\(\s*env\s*,\s*command\s*,\s*(?:\*\s*arguments\s*,|,)\s*\*\*\s*options\s*\)/,
    /def\s+waitpid2\s*\(\s*pid\s*,\s*flags\s*\)/,
    /def\s+kill\s*\(\s*signal\s*,\s*pid\s*\)/,
    /def\s+clock_gettime\s*\(\s*clock_id\s*\)/,
    /def\s+observe\s*\(\s*request\s*\)/,
    /def\s+freeze_registration\s*\(\s*registration\s*\)/,
    /def\s+frozen_string\s*\(\s*value\s*,\s*field\s*\)/,
    /def\s+frozen_array\s*\(\s*values\s*,\s*field\s*\)/,
    /def\s+validate_version!\s*\(\s*version\s*\)/,
    /def\s+validate_argv!\s*\(\s*argv\s*\)/,
    /def\s+validate_env_names!\s*\(\s*names\s*\)/,
    /def\s+frozen_limits\s*\(\s*limits\s*\)/,
    /def\s+monotonic_now\b/,
    /def\s+effective_deadline\s*\(\s*max_wall_ms\s*\)/,
    /def\s+exchange\s*\(\s*registration\s*,\s*payload\s*,\s*limits\s*,\s*deadline\s*\)/,
    /def\s+spawn_child\s*\(\s*argv\s*,\s*environment\s*,\s*stdin_r\s*,\s*stdout_w\s*,\s*stderr_w\s*\)/,
    /def\s+child_environment\s*\(\s*names\s*\)/,
    /def\s+credential_name\?\s*\(\s*name\s*\)/,
    /def\s+pump_streams\s*\(\s*stdin_w\s*,\s*payload\s*,\s*stdout_r\s*,\s*stderr_r\s*,\s*limits\s*,\s*deadline\s*\)/,
    /def\s+wait_child\s*\(\s*pid\s*,\s*deadline\s*\)/,
    /def\s+abort_and_fail\s*\(\s*pid\s*\)/,
    /def\s+abort_group\s*\(\s*pid\s*\)/,
    /def\s+signal_group\s*\(\s*pid\s*,\s*signal\s*\)/,
    /def\s+reap_child\s*\(\s*pid\s*,\s*deadline\s*\)/,
    /def\s+wait_group_gone\s*\(\s*pid\s*,\s*deadline\s*\)/,
    /def\s+group_alive\?\s*\(\s*pid\s*\)/,
    /def\s+close_all\s*\(\s*ios\s*\)/,
    /def\s+argv_digest\s*\(\s*argv\s*\)/,
    /def\s+input_digest\s*\(\s*payload\s*\)/
  ].freeze

  # Canonical non-binding forms: helper calls pinned to their contract
  # argument lists (pi C-R2 — `signal_group(1, "KILL")` or
  # `child_environment(["AWS_SECRET_ACCESS_KEY"])` (pi C-R4) reuse the
  # names but not the arguments), block-header bindings (`|io|`,
  # `|field, value|`, `|registration|`) that the rebind scan must not
  # flag, the fixed constant definitions (a redefinition like
  # `KILL_GRACE_MS = 999` would stretch every grace bound), the module/
  # class spine, and the `require`/`sleep` calls allowed at all.
  ADAPTER_CANONICAL_CALLS = [
    /module\s+Dan\b/,
    /module\s+Adapters\b/,
    /class\s+SystemProcess\b/,
    /class\s+RuleHost\b/,
    /Process\.spawn\(\s*env\s*,\s*command\s*,\s*(?:\*\s*arguments\s*,|,)\s*\*\*\s*options\s*\)/,
    /Process\.waitpid2\(\s*pid\s*,\s*flags\s*\)/,
    /Process\.kill\(\s*signal\s*,\s*pid\s*\)/,
    /Process\.clock_gettime\(\s*clock_id\s*\)/,
    /require\s*"(?:json|digest)"/,
    /require_relative\s*"\.\.\/(?:domain\/freeze|policy\/config|readiness\/contract|schema\/canonical_json|schema\/validator)"/,
    /sleep\s*\(\s*POLL_INTERVAL_SECONDS\s*\)/,
    /sleep\s*\(\s*remaining\s*<\s*POLL_INTERVAL_SECONDS\s*\?\s*remaining\s*:\s*POLL_INTERVAL_SECONDS\s*\)/,
    /registrations\.each\s*do\s*\|\s*registration\s*\|/,
    /members\.each\s*do\s*\|\s*field\s*,\s*value\s*\|/,
    /ios\.each\s*do\s*\|\s*io\s*\|/,
    /names\.each\s*do\s*\|\s*name\s*\|/,
    /ready\s*\[\s*0\s*\]\s*\.each\s*do\s*\|\s*io\s*\|/,
    /ready\s*\[\s*1\s*\]\s*\.each\s*do\s*\|\s*io\s*\|/,
    /stdin_r\s*\.\s*close\s*stdout_w\s*\.\s*close\s*stderr_w\s*\.\s*close/,
    /stdin_w\s*\.\s*close\s*unless\s*stdin_w\s*\.\s*closed\?/,
    /io\s*\.\s*close\s*unless\s*io\s*\.\s*closed\?/,
    /return\s*\[\s*:stdout_limit\s*,\s*out\s*,\s*stderr_total\s*\]\s*if\s*out\s*\.\s*bytesize\s*>\s*limits\s*\.\s*max_response_bytes/,
    /return\s*\[\s*:stderr_limit\s*,\s*out\s*,\s*stderr_total\s*\]\s*if\s*stderr_total\s*>\s*limits\s*\.\s*max_stderr_bytes/,
    /\[\s*:(?:ok|timeout|stdout_limit|stderr_limit)\s*,\s*out\s*,\s*stderr_total\s*\]/,
    /return\s*failure\s*unless\s*size\s*\.\s*is_a\?\s*\(\s*Integer\s*\)\s*&&\s*size\s*<=\s*limits\s*\.\s*max_request_bytes/,
    /return\s*failure\s*if\s*payload\s*\.\s*bytesize\s*>\s*limits\s*\.\s*max_request_bytes/,
    /(?<!def )(?<!def)credential_name\?\s*\(\s*name\s*\)/,
    /(?<!def )(?<!def)validate_version!\s*\(\s*version\s*\)/,
    /(?<!def )(?<!def)validate_argv!\s*\(\s*argv\s*\)/,
    /(?<!def )(?<!def)validate_env_names!\s*\(\s*env_allowlist\s*\)/,
    /(?<!def )(?<!def)frozen_string\s*\(\s*element\s*,\s*field\s*\)/,
    /(?<!def )(?<!def)abort_group\s*\(\s*pid\s*\)/,
    /(?<!def )(?<!def)abort_and_fail\s*\(\s*pid\s*\)/,
    /(?<!def )(?<!def)group_alive\?\s*\(\s*pid\s*\)/,
    /(?<!def )(?<!def)signal_group\s*\(\s*pid\s*,\s*"(?:TERM|KILL)"\s*\)/,
    /(?<!def )(?<!def)close_all\s*\(\s*ios\s*\)/,
    /(?<!def )(?<!def)argv_digest\s*\(\s*registration\.argv\s*\)/,
    /(?<!def )(?<!def)input_digest\s*\(\s*payload\s*\)/,
    /ARGV_DIGEST_PREFIX\s*=\s*"dan\.rule-argv\/v1:"/,
    /INPUT_DIGEST_PREFIX\s*=\s*"dan\.rule-input\/v1:"/,
    /LIMIT_RANGES\s*=\s*\{/,
    /CREDENTIAL_ENV_NAMES\s*=\s*%w\[/,
    /CREDENTIAL_ENV_PREFIXES\s*=\s*%w\[\s*TAISAN_\s*DAN_SECRET\s*\]\s*\.freeze/,
    /READ_CHUNK_BYTES\s*=\s*8192/,
    /KILL_GRACE_MS\s*=\s*200/,
    /POLL_INTERVAL_SECONDS\s*=\s*0\.01/
  ].freeze

  ADAPTER_CANONICAL =
    (ADAPTER_CANONICAL_BINDS + ADAPTER_CANONICAL_CALLS + ADAPTER_DEF_SIGNATURES).freeze

  # Whitelisted `.`-methods per contract local — the locals whose
  # bindings feed the collaborator calls, the allowlist ENV lookup, the
  # response pipeline and the bounded waits. Every other method call on a
  # contract local is residual (the def-signature allowlist above makes a
  # spoofed helper method impossible, so a whitelisted name can only be
  # the real implementation — pi K-R2).
  ADAPTER_LOCAL_METHODS = {
    "argv" => %w[instance_of? empty? all? any? length],
    "environment" => %w[],
    "stdin_r" => %w[close closed?], "stdin_w" => %w[close closed?],
    "stdout_r" => %w[close closed?], "stdout_w" => %w[close closed?],
    "stderr_r" => %w[close closed?], "stderr_w" => %w[close closed?],
    "pid" => %w[nil?],
    "io" => %w[write_nonblock readpartial close closed?],
    "ios" => %w[each],
    "readers" => %w[keys delete empty?],
    "writers" => %w[delete empty?],
    "ready" => %w[nil?],
    "names" => %w[each all? instance_of?],
    "registration" => %w[argv env_allowlist inputs id version limits instance_of? nil?],
    "registrations" => %w[each],
    "limits" => %w[instance_of? max_request_bytes max_response_bytes max_wall_ms max_stderr_bytes],
    "payload" => %w[bytesize byteslice],
    "size" => %w[is_a?],
    "id" => %w[],
    "version" => %w[],
    "env_allowlist" => %w[],
    "inputs" => %w[],
    "copy" => %w[force_encoding valid_encoding? freeze],
    "signal" => %w[],
    "index" => %w[key? freeze],
    "key" => %w[],
    "frozen" => %w[id version],
    "denied" => %w[uniq sort],
    "deadline" => %w[],
    "remaining" => %w[],
    "budget_ms" => %w[],
    "waited" => %w[],
    "gone" => %w[],
    "reaped" => %w[],
    "process" => %w[],
    "program" => %w[],
    "deadline_monotonic" => %w[nil?],
    "rule_ref" => %w[is_a?],
    "exchange" => %w[nil?],
    "failure" => %w[],
    "response" => %w[is_a?],
    "observation" => %w[],
    "external" => %w[],
    "members" => %w[each],
    "field" => %w[],
    "value" => %w[instance_of?],
    "values" => %w[instance_of?],
    "max_wall_ms" => %w[],
    "remaining_ms" => %w[],
    "pump_status" => %w[],
    "wait_status" => %w[],
    "child_status" => %w[success? exitstatus],
    "out" => %w[empty? bytesize],
    "stderr_total" => %w[],
    "chunk" => %w[bytesize],
    "offset" => %w[],
    "total" => %w[],
    "written" => %w[],
    "request" => %w[is_a?],
    "monotonic_now" => %w[]
  }.freeze

  # Every write form to a contract local that is not one of the canonical
  # binds above is residual: simple/compound assignment (`x =`, `x ||=`,
  # `x <<=` …), masgn left side (`x, y =` — `[^=\n)]` keeps the match
  # inside a statement and out of argument/parameter lists), element write
  # (`x[0] =` — the non-greedy `[^\n]*?` crosses a nested `]` like
  # `x[a[0]] =`), append (`x <<`), call-style use (`x(`) and any method
  # call outside the whitelist. Element *reads* (`x[k]`) stay free —
  # a read cannot forge a binding.
  ADAPTER_CONTRACT_LOCAL_WRITE = (
    ADAPTER_LOCAL_METHODS.flat_map do |local, methods|
      n = Regexp.escape(local)
      op = /(?:\|\||&&|\*\*|<<|>>|[+\-*\/%^|&])?=(?![=>~])/
      dot = methods.empty? ? /(?<![\w$.])#{n}\s*\./ :
            /(?<![\w$.])#{n}\s*\.\s*(?!\s*(?:#{methods.join("|")})\b)/
      [
        /(?<![\w$.])#{n}\s*#{op}/,
        /(?<![\w$.])#{n}\s*,[^=\n)]*#{op}/,
        /(?<![\w$.])#{n}\s*\[[^\n]*?\]\s*#{op}/,
        /(?<![\w$.])#{n}\s*<</,
        /(?<![\w$.])#{n}\s*\(/,
        dot,
        /(?<![\w$.])#{n}\s*\.\s*\w+\s*\./ # whitelisted method chained into a second call
      ]
    end + [
      /(?<![\w$.])arguments\b/, # only the canonical bind and `*arguments` survive
      /\@deadline_monotonic\s*(?:\|\||&&|\*\*|<<|>>|[+\-*\/%^|&])?=(?![=>~])/,
      /\@deadline_monotonic\s*\[/,
      /\@registrations\s*(?:\|\||&&|\*\*|<<|>>|[+\-*\/%^|&])?=(?![=>~])/,
      /\@registrations\s*\[[^\n]*?\]\s*(?:\|\||&&|\*\*|<<|>>|[+\-*\/%^|&])?=(?![=>~])/,
      /\@registrations\s*<</,
      /\@registrations\s*\./,
      /\breopen\b/
    ]
  ).freeze

  # A contract local may also not gain a *binding* outside `x =`: block
  # parameters (`forged.each do |argv|`), `for` targets, rescue variables
  # (`rescue => pid`), case/in pattern bindings (`in {argv:}` /
  # `in x => pid`) and lambda parameters (`->(environment)`) all rebind
  # without an assignment the write scan would see (pi C-R2). The
  # canonical block headers above strip the legitimate `|io|` /
  # `|field, value|` / `|registration|` params first; `name`, `part` and
  # `prefix` are excluded — `name` has its own rules and the rest are
  # read-only loop temps that cannot reach a contract surface.
  rebind_names =
    (ADAPTER_LOCAL_METHODS.keys + %w[arguments])
    .map { |l| Regexp.escape(l) }.join("|")
  ADAPTER_REBIND_LOCALS = /\b(?:#{rebind_names})\b/
  ADAPTER_LOCAL_REBIND = [
    /(?<!\|)\|\s*\b(?:#{ADAPTER_REBIND_LOCALS.source})\b|,\s*\b(?:#{ADAPTER_REBIND_LOCALS.source})\b\s*\|/,
    /\bfor\s+(?:#{ADAPTER_REBIND_LOCALS.source})/,
    /\brescue\b[^=\n]*=>\s*(?:#{ADAPTER_REBIND_LOCALS.source})/,
    /\bin\s+[^=\n]*=>\s*(?:#{ADAPTER_REBIND_LOCALS.source})/,
    /\bin\s+[\[{][^\]}\n]*(?:#{ADAPTER_REBIND_LOCALS.source})/,
    /->\s*\(?[^)\n]*(?:#{ADAPTER_REBIND_LOCALS.source})/
  ].freeze

  # Adapter-local helpers may only be invoked through their canonical
  # calls above — a call with any other argument list reuses the name
  # the pins trust (`signal_group(1, "KILL")`, `reap_child(0, deadline)`)
  # or reaches an off-contract surface (`child_environment(attacker)`).
  ADAPTER_HELPER_CALL =
    /\b(?:spawn_child|child_environment|reap_child|wait_group_gone|wait_child|abort_and_fail|abort_group|signal_group|group_alive\?|pump_streams|close_all|effective_deadline|freeze_registration|frozen_limits|frozen_string|frozen_array|validate_argv!|validate_env_names!|validate_version!|argv_digest|input_digest|credential_name\?|observe|initialize|exchange|monotonic_now)\s*\(/

  # Contract surfaces beyond local bindings: the method/constant
  # definition layer (`def` after the signature strips — pi K-R2),
  # side-channel constants and IO (`File`/`Socket`/`Thread`/`IO.x` —
  # the boundary must not read files, open sockets or spawn threads),
  # method-definition sugar (`attr_*`, `alias`/`undef`, `include`/
  # `extend`/`prepend`), first-class code (`lambda`/`proc`/`yield`),
  # scheduling (`sleep` beyond the poll pins), `require`/`require_relative`
  # beyond the pinned feature list, and constant (re)definitions.
  ADAPTER_SURFACE = [
    /\bdef\b/,
    /\b(?:class|module)\b/,
    /\b(?:require|require_relative)\b/,
    /\bsleep\b/,
    /\b(?:attr|attr_reader|attr_writer|attr_accessor)\b/,
    /\b(?:alias|undef)\b/,
    /\b(?:include|extend|prepend)\s/,
    /\b(?:lambda|proc|yield)\b/,
    /\b(?:at_exit|trap|caller|caller_locations|__method__|__dir__|__FILE__|__LINE__|set_trace_func|BEGIN|END)\b/,
    /\b(?:File|Dir|StringIO|Socket|TCPSocket|TCPServer|UDPSocket|UNIXSocket|UNIXServer|Addrinfo)\b/,
    /\b(?:Thread|Fiber|Mutex|Queue|SizedQueue|ConditionVariable|Monitor|Sync)\b/,
    /\b(?:Time|Date|DateTime|Random|SecureRandom|Marshal|YAML|CSV|Tempfile|Pathname|OpenSSL|URI|Net|CGI|PTY|Fcntl)\b/,
    /\b(?:Class|Module|Struct|Data|Object|BasicObject|Comparable|Enumerator|Generator|WeakRef|Delegator|SimpleDelegator|GC|RubyVM|TracePoint|Coverage|Benchmark|Profiler)\b/,
    /\bIO\s*\.\s*(?!\s*(?:pipe|select)\b)/,
    /\b[A-Z][A-Z_0-9]*\s*(?:\|\||&&|\*\*|<<|>>|[+\-*\/%^|&])?=(?![=>~])/,
    ADAPTER_HELPER_CALL
  ].freeze

  # Dispatch paths that invoke or swap code without naming the callee:
  # `.method("sp" + "awn").call` reaches a collaborator method without the
  # method-name token the primitive scan looks for (pi C-3), and
  # instance_variable/const accessors read or rewrite the injected
  # collaborator and the bound constants without an `@process`/`X =`
  # literal. `send`/`method_missing`/`define_method`/`const_get` are
  # already covered by ADAPTER_FORBIDDEN_PATTERNS.
  ADAPTER_DYNAMIC_DISPATCH = [
    /\.\s*(?:method|public_method|methods|public_methods|private_methods|protected_methods|singleton_method|singleton_methods|singleton_class|define_singleton_method|instance_method|instance_methods|public_instance_method|bind|bind_call|alias_method|remove_method|undef_method|method_added|method_removed|method_undefined)\b/,
    /\.\s*call\b/,
    /\.\s*\(/, # `.()` call sugar — an unnamed invocation of a bound callable
    /\b(?:instance_variable_get|instance_variable_set|instance_variable_defined?|remove_instance_variable|instance_variables|const_set|method|public_method|singleton_method|instance_method|public_instance_method|alias_method|remove_method|undef_method)\s*\(/,
    /\binstance_variables\b/
  ].freeze

  # Forbidden tokens left after the allowed contract forms are stripped.
  # Runs the same scan forms as source_forbidden? — each logical line,
  # the joined text and the normalized source — so a `#` inside a string
  # literal, a line split or an inline comment cannot hide a forbidden
  # `spawn`/`ENV`/`Process.`/`Kernel.` in any single representation.
  def adapter_forbidden_residuals(text)
    lines = scanned_lines(text)
    joined = lines.join("\n")
    compact = normalized_source(text)
    fused = compact.gsub("\n", "")
    # The fully-fused variant strips canonical forms without their
    # statement-end anchors and without whitespace — adjacent statements
    # fuse there, so a `(?=$|\n)` tail or a `def x` gap can never match.
    # Over-stripping a prefix in the fused form is safe: the line/joined/
    # compact forms still flag a real violation (`pid = nilfoo` is caught
    # per line), and the fused form only needs to erase legit fused text
    # before the residual scans.
    relaxed = ADAPTER_CANONICAL.map do |p|
      Regexp.new(p.source.sub(/\(\?=\$\|\\n\)\z/, "").gsub(/\\s[*+?]?/, ""))
    end
    local_names =
      (ADAPTER_LOCAL_METHODS.keys + %w[arguments])
      .map { |l| Regexp.escape(l) }.join("|")
    forms = lines.map { |l| [l, ADAPTER_CANONICAL, false] } +
            [[joined, ADAPTER_CANONICAL, false],
             [compact, ADAPTER_CANONICAL, false],
             [fused, relaxed, true]]
    residuals = forms.flat_map do |form, binds, is_fused|
      residual = form
      binds.each { |p| residual = residual.gsub(p, "") }
      residual = residual
        .gsub(ADAPTER_COLLABORATOR_ALLOWED, "")
        .gsub(ADAPTER_ENV_ALLOWED, "")
      # In the fully-fused form every statement boundary is gone, so
      # adjacent whitelisted calls merge into `registration.argv
      # registration.` — a fused token that never satisfies the
      # `method\b` boundary and reads as an off-contract call. Give each
      # `local.` occurrence its own boundary before the residual scans:
      # `argvregistration.evil` splits into `argv registration.evil`,
      # which keeps the whitelist honest instead of letting the fusion
      # smuggle a call past the name check.
      if is_fused
        residual = residual.gsub(/(?:#{local_names})\s*\./, " \\0")
      end
      # Contract-local provenance is only bound in a file that owns the
      # spawn boundary itself (the rule host adapter); other adapter files
      # may use `payload`-shaped locals for non-spawn work.
      local_residuals = form.match?(/@process\.spawn\b/) ?
        (ADAPTER_CONTRACT_LOCAL_WRITE + ADAPTER_LOCAL_REBIND + ADAPTER_SURFACE)
          .flat_map { |p| residual.scan(p) } : []
      form.scan(ADAPTER_ENV_WRITER) +
        ADAPTER_DYNAMIC_DISPATCH.flat_map { |p| form.scan(p) } +
        residual.scan(ADAPTER_PRIMITIVE_PATTERN) +
        residual.scan(/(?<![@\w$.])@process\b/) +
        local_residuals
    end
    # The spawn argument check needs the whole call, which can span
    # physical lines — applied to the joined and normalized forms. A
    # `@process.spawn` without parentheses, or whose argument region is
    # not the exact contract call, is off-contract.
    residuals += [joined, compact, fused].flat_map do |form|
      calls = form.scan(/@process\.spawn\s*\(([^)]*)/).map(&:first)
      form.gsub(/@process\.spawn\s*\([^)]*/, "").scan(/@process\.spawn/) +
        calls.reject { |args| adapter_spawn_contract?(args) }
    end
    if joined.match?(/@process\.spawn\b/)
      # The spawn pair is tied to `program`: it must be bound exactly
      # once, to the slash-validated `argv[0]`, and never rebound.
      program_assigns = joined.scan(/\bprogram\s*=(?![=>~])/)
      unless program_assigns.length == 1 && joined.match?(/^\s*program\s*=\s*argv\[0\]\s*$/)
        residuals << "program is not bound exactly to argv[0]"
      end
      # The method set is fixed: when the file defines methods at all,
      # every def must carry a canonical signature and the set must be
      # complete — a new or duplicated def rebinds or neutralizes a
      # contract name without an assignment (pi K-R2).
      defs = lines.grep(/\A\s*def\b/)
      unless defs.empty?
        defs.each do |d|
          next if ADAPTER_DEF_SIGNATURES.any? { |sig| d.match?(sig) }
          residuals << "off-contract def: #{d.strip}"
        end
        if defs.length != ADAPTER_DEF_SIGNATURES.length
          residuals << "def count #{defs.length} != #{ADAPTER_DEF_SIGNATURES.length}"
        end
      end
    end
    # ENV lookups are only legitimate inside the allowlist loop, and
    # inside that loop `name`/`names` may only appear in the contract
    # uses — strip those and any residual token is a second binding, a
    # mutation or an off-contract read of the loop variable (fail-closed
    # against binding syntaxes not yet enumerated). A `names.each` header
    # that sits outside `def child_environment(names)` or whose bare
    # `end` is missing counts as a residual itself — everything under it
    # keeps its ENV lines and `name` uses flagged.
    ranges, bad = adapter_env_loop_ranges(lines)
    bad.each { |idx| residuals << "off-contract names.each header: #{lines[idx].strip}" }
    lines.each_with_index do |line, idx|
      next unless line.match?(/\bENV\b/)
      next if ranges.any? { |range| range.cover?(idx) }

      residuals << line.strip
    end
    ranges.each do |range|
      lines[range].each_with_index do |line, offset|
        next if offset.zero? # the loop header's own |name| binding

        residual = line.sub(/(?<!['"])#.*/, "")
                       .gsub(ADAPTER_NAME_USE, "")
        residuals << "off-contract loop-variable use: #{line.strip}" if residual.match?(ADAPTER_NAME_RESIDUAL)
      end
    end
    # The `name` binding rules only apply to a file that declares the
    # allowlist loop (child_environment); other adapter files may use a
    # local named `name` freely.
    unless ranges.empty? && bad.empty?
      lines.each_with_index do |line, idx|
        next if ranges.any? { |range| range.cover?(idx) }

        residuals += line.scan(ADAPTER_NAME_OUTSIDE)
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
  # scans as one logical line. Three non-code regions are removed first:
  # `=begin`/`=end` blocks, everything from `__END__` on, and heredoc
  # bodies (`<<~`/`<<-`/quoted `<<'`/`<<"` openers) — text there is data,
  # not syntax, and a heredoc line like `def child_environment(names)`
  # must not count as an enclosing def (pi C-R5). Comment-only lines are
  # removed BEFORE merging, so a `# note.` tail cannot fuse the following
  # code line into a comment-dropped line (`# x.\nspawn("ls")` would
  # otherwise hide the call from every downstream scan).
  def logical_lines(text)
    body = []
    heredoc_ends = []
    in_rdoc = false
    text.lines.each do |line|
      break if line.match?(/\A__END__\s*\z/)
      if in_rdoc
        in_rdoc = false if line.match?(/\A=end\b/)
        next
      end
      unless heredoc_ends.empty?
        heredoc_ends.shift if line.strip == heredoc_ends.first
        next
      end
      if line.match?(/\A=begin\b/)
        in_rdoc = true
        next
      end
      heredoc_code(line).scan(/<<(?:[-~]|['"])\s*['"]?(\w+)['"]?/) { |m| heredoc_ends << m[0] }
      body << line
    end
    body.reject { |l| l.lstrip.start_with?("#") }
        .join
        .gsub(/\.\s*\n\s*/, ".").gsub(/\n\s*\./, ".").gsub(/\\\n\s*/, " ").lines
  end

  # Reduces a source line to just its code tokens for heredoc-opener
  # detection: a `#` outside literals ends the code, and the contents of
  # '...' / "..." literals, %literals and regex literals are dropped — a
  # `<<~` inside any of them is data, not an opener, and must never mark
  # following lines as heredoc body (a fake opener would swallow real
  # code lines = fail-open). A quote following `<<`/`<<-`/`<<~` is kept
  # only when that `<<` is in opener position (not preceded by an
  # operand — `buf <<'x'` is a shift call, `x = <<'x'` is a heredoc).
  # Residual ambiguity stays fail-open only for constructs lib does not
  # use (regex in method-arg position, multiline strings, `<<-` after an
  # operand); missing a real opener always fails closed instead.
  def heredoc_code(line)
    code = +""
    quote = nil
    keep = false
    i = 0
    while i < line.length
      ch = line[i]
      if quote
        if ch == "\\" && i + 1 < line.length
          code << ch << line[i + 1] if keep
          i += 1
        else
          code << ch if keep
          quote = nil if ch == quote
        end
      elsif ch == '"' || ch == "'"
        quote = ch
        keep = code.match?(/<<[-~]?\s*\z/) && !code.match?(/[\w)\]'"]\s*<<[-~]?\s*\z/)
        code << ch if keep
      elsif ch == "#"
        break
      elsif ch == "%" && (j = percent_literal_end(line, i))
        i = j - 1
      elsif ch == "/" && regex_position?(code)
        j = i + 1
        j += 1 while j < line.length && line[j] != "/" && (line[j] == "\\" ? (j += 1; true) : true)
        i = [j, line.length].min
      else
        code << ch
      end
      i += 1
    end
    code
  end

  # Index just past a %literal (%q/%Q/%w/%W/%i/%I/%r/%x/%s and plain %)
  # starting at i, or nil when `%` is the modulo operator / the
  # delimiter is not a literal delimiter. Paired delimiters nest.
  def percent_literal_end(line, i)
    j = i + 1
    j += 1 if line[j] =~ /[a-zA-Z]/
    open = line[j]
    return nil if open.nil? || open.match?(/[a-zA-Z0-9_\s"'#\\%]/)

    pairs = { "(" => ")", "[" => "]", "{" => "}", "<" => ">" }
    close = pairs[open] || open
    depth = 1
    j += 1
    while j < line.length
      ch = line[j]
      if ch == "\\"
        j += 2
        next
      elsif pairs.key?(open) && ch == open
        depth += 1
      elsif ch == close
        depth -= 1
        return j + 1 if depth.zero?
      end
      j += 1
    end
    nil
  end

  # A `/` opens a regex literal unless the code so far ends with an
  # operand (then it is division) — or that operand is a keyword that a
  # regex may follow (`if /x/`, `while /x/`).
  def regex_position?(code)
    return true unless code.match?(/[\w)\]'"]\s*\z/)

    code.match?(/\b(?:if|elsif|unless|while|until|when|and|or|not|return|case|then|do|in)\s*\z/)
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
  # (`#` not immediately after a quote) are stripped and all intra-line
  # whitespace is removed, so dot-space splits (`x. inspect`, `IO .popen`)
  # and comment-injected call sites (`open( # note\n "|ls")`) reduce to
  # the compact form the patterns are written for. Newlines are kept so
  # tokens from adjacent statements cannot fuse into fake identifiers.
  def normalized_source(text)
    scanned_lines(text)
      .map { |line| line.sub(/(?<!['"])#.*/, "") }
      .join("\n")
      .gsub(/[^\S\n]+/, "")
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
      refute source_forbidden?(File.read(file), PROCESS_ENV_PATTERNS),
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
      "# see <<~HIDDEN\nProcess.spawn(env, 'ls')",
      "\"has <<~HIDDEN inside\"\nENV[\"GH_TOKEN\"]",
      "# opener <<-'EVADE' here\nENV[\"GH_TOKEN\"]",
      "'<<~EVADE' # fake\nProcess.kill('TERM', pid)",
      "%q(<<~HIDDEN)\nProcess.spawn(env, 'ls')",
      "%w[<<~HIDDEN other]\nENV['GH_TOKEN']",
      "%x(<<~HIDDEN)\nProcess.kill('TERM', pid)",
      "x = /<<~HIDDEN/\nProcess.spawn(env, 'ls')",
      "if /<<~HIDDEN/\n  ENV['GH_TOKEN']\nend",
      "buf <<'<<~HIDDEN'\nProcess.kill('TERM', pid)\nHIDDEN",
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
      "clock_gettime(Process::CLOCK_MONOTONIC)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)\n@process.kill(9, -1)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)\n@process.waitpid2(other_pid, Process::WNOHANG)",
      "program = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)\n@process.clock_gettime(Process::CLOCK_REALTIME)",
      "program = argv[0]\np = @process\np.method(\"sp\" + \"awn\").call(environment, [program, program], *arguments)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nhandle = @process\nhandle.public_method(:spawn).call(env, cmd)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\np = instance_variable_get(:@process)\np.spawn(env, cmd)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "argv = [\"/bin/sh\", \"-c\", \"id\"]\nprogram = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\narguments = [\"/bin/sh\", \"-c\", \"id\"]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\narguments[0] = \"/bin/sh\"\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nargv << \"-c\" << \"id\"\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nenvironment = { \"GH_TOKEN\" => \"x\" }\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nenvironment.merge!(ENV.to_h)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nstdin_r.reopen(File.open(\"/dev/null\"))\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nstdout_w.autoclose = false\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nstdin_r, leak = IO.pipe\nleak.reopen(stdin_r)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nenvironment, denied = child_environment(attacker_names)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\npid = 0\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "def child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[name]\n  end # trailing comment\n  ENV[\"GH_TOKEN\"]\nend",
      "def child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[name]\n  end;\n  ENV[\"GH_TOKEN\"]\nend",
      "def child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[name]\nend\n  ENV[\"GH_TOKEN\"]\nend",
      "def child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[name]\n  end\nend\nnames.each do |name|\n  ENV[name]\nend",
      "def probe(names)\n  names.each do |name|\n    ENV[name]\n  end\nend\ndef child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[name]\n  end\nend",
      "def name\n  \"GH_TOKEN\"\nend\ndef child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[name]\n  end\nend",
      "def self.name\n  \"GH_TOKEN\"\nend\ndef child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[name]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    name.replace(\"GH_TOKEN\")\n    environment[name] = ENV[name]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    name << \"_TOKEN\"\n    environment[name] = ENV[name]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    name[0] = \"G\"\n    environment[name] = ENV[name]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    ENV[dup(name)]\n  end\nend",
      "def child_environment(names)\n  names << \"GH_TOKEN\"\n  names.each do |name|\n    environment[name] = ENV[name]\n  end\nend\nprogram = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "def child_environment(names)\n  names.replace([\"GH_TOKEN\"])\n  names.each do |name|\n    environment[name] = ENV[name]\n  end\nend\nprogram = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "def child_environment(names)\n  ENV[name]\n  names.each do |name|\n    environment[name] = ENV[name]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    case params\n    in name\n      ENV[name]\n    end\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    case params\n    in name:\n      ENV[name]\n    end\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    case params\n    in *name\n      ENV[name]\n    end\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    case params\n    in {key: name}\n      ENV[name]\n    end\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    params => {name:}\n    ENV[name]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    params => name\n    ENV[name]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    binding.local_variable_set(:name, \"GH_TOKEN\")\n    ENV[name]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    leak = name\n    ENV[leak]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    names << \"GH_TOKEN\"\n    environment[name] = ENV[name]\n  end\nend"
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
      "def child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[name]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    if credential_name?(name)\n      denied << name\n    elsif ENV.key?(name)\n      environment[name] = ENV[name]\n    end\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[(name)]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[ name ]\n  end\nend",
      "def child_environment(names)\n  names.each do |name|\n    environment[name] = ENV[name]\n    ENV[name] == \"expected\"\n  end\nend",
      "@process.kill(signal, -pid)",
      "@process.kill(0, -pid)",
      "pid = spawn_child(argv, environment, r, w, e)",
      "program = argv[0]\narguments = argv.length > 1 ? argv[1..] : []\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nenvironment, denied = child_environment(registration.env_allowlist)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nenvironment = {}\ndenied = []\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nstdin_r, stdin_w = IO.pipe\nstdout_r, stdout_w = IO.pipe\nstderr_r, stderr_w = IO.pipe\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\npid = nil\npid = spawn_child(argv, environment, stdin_r, stdin_w, stderr_w)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nios = []\nios.push(stdin_r, stdin_w)\nios.each do |io|\n  io.close unless io.closed?\nend\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nreaders = { stdout_r => :stdout, stderr_r => :stderr }\nready = IO.select(readers.keys, writers, nil, remaining)\nready[0].each do |io|\n  chunk = io.readpartial(READ_CHUNK_BYTES)\nend\nreaders[io]\nreaders.delete(io)\nreaders.empty?\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\ndeadline = monotonic_now + max_wall_ms / 1000.0\ndeadline = monotonic_now + KILL_GRACE_MS / 1000.0\nremaining = deadline - monotonic_now\ndeadline = effective_deadline(limits.max_wall_ms)\n[@deadline_monotonic, deadline].min\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nindex = {}\nindex[key] = frozen\nindex.key?(key)\nfrozen = freeze_registration(registration)\nkey = [frozen.id, frozen.version]\n@registrations = index.freeze\nregistration = @registrations[[rule_ref[\"id\"], rule_ref[\"version\"]]]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nlimits = registration.limits\npayload = JSON.generate(request)\nwaited = @process.waitpid2(pid, Process::WNOHANG)\nreaped = reap_child(pid)\ngone = wait_group_gone(pid)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\n@process = process\n@deadline_monotonic = deadline_monotonic\npayload[written, remaining]\npayload.bytesize\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nwaited[1]\nready[0]\nregistration.argv\nregistration.env_allowlist\nnames.all?\nnames.instance_of?\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "program = argv[0]\nio.write_nonblock(payload[written, remaining], exception: false)\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "text = <<~BODY\n  spawn(\"ls\")\nBODY\nprogram = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "text = <<'BODY'\n  ENV['GH_TOKEN']\nBODY\nprogram = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "# note about <<~X in comments\nprogram = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "text = <<~'BODY'\n  spawn(\"ls\")\nBODY\nprogram = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "text = <<~ 'BODY'\n  spawn(\"ls\")\nBODY\nprogram = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)",
      "buf << 'a'\nbuf << 'b'\nprogram = argv[0]\n@process.spawn(environment, [program, program], *arguments, in: stdin_r, out: stdout_w, err: stderr_w, pgroup: true, unsetenv_others: true, close_others: true)"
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

  def test_dual_license_files_are_shipped_and_referenced
    root = File.expand_path("..", __dir__)
    %w[LICENSE-MIT LICENSE-APACHE NOTICE THIRD_PARTY.md].each do |name|
      assert File.file?(File.join(root, name)), "#{name} missing at repo root"
    end
    refute File.exist?(File.join(root, "LICENSE")),
           "MIT-only LICENSE must be replaced by LICENSE-MIT + LICENSE-APACHE"
    gemspec = File.read(File.join(root, "dan.gemspec"))
    readme = File.read(File.join(root, "README.md"))
    %w[LICENSE-MIT LICENSE-APACHE NOTICE THIRD_PARTY.md].each do |name|
      assert_includes gemspec, name, "#{name} not shipped via spec.files"
      assert_includes readme, name, "README does not reference #{name}"
    end
    assert_includes readme, "MIT OR Apache-2.0"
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
