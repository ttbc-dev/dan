# Result: M5 optional ruby-mcp consumer adapter and interoperability (issue #22)

Status: **PASS on every executed CRuby leg; native Spinel compilation
COMPILE-FAIL; Linux x86-64 local legs NOT RUN.** The issue's Verification
section marks official-SDK interop and CRuby/pinned-Spinel artifact-bound
clean-runtime smoke on both target platforms as optional and not a v0.1 release
blocker. No native artifact was produced; no artifact-bound clean-runtime PASS
is claimed. Mandatory v0.1 CLI/Taisan surfaces remain unchanged and all existing
tests pass.

Issue: #22 — M5: Add optional ruby-mcp consumer adapter and cross-runtime
interoperability. Contract: [docs/mcp-v1.md](../mcp-v1.md), pin
[docs/pins/ruby-mcp.json](../pins/ruby-mcp.json).

## External gate verified before implementation

Verified on GitHub on 2026-12-23 (read-only issue/milestone queries):

| Gate | Observed | Evidence |
| --- | --- | --- |
| ruby-mcp #31 (CRuby 3.4+/4.0.10 migration) | CLOSED, closed_at 2026-12-16T20:59:59Z | pin file `gate.ruby_migration_issue` |
| ruby-mcp M1 — Protocol Core (milestone #2) | 9 closed / 0 open issues | pin file `gate.m1_milestone` |
| ruby-mcp M2 — Stdio Tool Server (milestone #3) | 9 closed / 0 open issues | pin file `gate.m2_milestone` |
| ruby-mcp M2-H gate #47 | CLOSED, closed_at 2026-12-21T20:16:35Z | pin file `gate.m2_gate_issue` |
| Pinned ruby-mcp source | commit `aa67105321418a8180ac6aa0b7017a6b92cb3c18` (`RubyMCP::VERSION == "0.0.0"`) | `docs/pins/ruby-mcp.json` |

The API consumed was inspected from that exact commit:
`RubyMCP::Server.new(server_info:, instructions:)`, `#register(declaration,
handler)`, `#seal`, `#serve_stdio(input:, output:)`, handler `#call(arguments)`,
protocol revision `2025-11-25`, tool-name alphabet `[A-Za-z0-9_.-]` (1–128),
and the bounded JSON Schema subset documented in ruby-mcp
`docs/protocol-core.md` §8. ruby-mcp has no released gem at this commit and its
public API stays provisional until ruby-mcp M4 (#68); Dan pins the commit, loads
it from the checkout's `lib` directory, and does not vendor or copy the M0 echo
slice. No `lib/dan` file requires ruby-mcp; only `exe/dan-mcp` does.

## Reproduction

- Date: 2026-12-23.
- Local host: macOS arm64 (`Darwin 25.6.0 arm64`, macOS 26.7.1), 8 GB RAM.
- Dan source: worktree branch `issue-22-agent` at `ffc2ce6` plus this PR's
  commits through `f2e97e9` (the working tree adds the round-4 fix: adapter
  `repositories` presence check, regression tests, contract/results docs and
  refreshed evidence logs). All recorded evidence legs (full suites,
  no-ruby-mcp leg, syntax check, SDK smoke, clean-runtime session, Spinel
  compile attempts) were re-generated with that fix applied on top of
  `f2e97e9`; see the shadow review follow-up sections.
- ruby-mcp pin: `aa67105321418a8180ac6aa0b7017a6b92cb3c18`; local checkout
  extracted read-only from git to `$HOME/.local/src/ruby-mcp-aa67105` (lib
  supplied as `RUBY_MCP_LIB=$HOME/.local/src/ruby-mcp-aa67105/lib`).
- Official Ruby SDK reference client pin:
  `modelcontextprotocol/ruby-sdk` `87cb94cc67996bfe15186984e58a128848b20f11`
  (`mcp` 1.13.1, harness-only) at `$HOME/.local/src/ruby-sdk`,
  with harness gem `json_schemer` 2.5.0.
- CRuby toolchains (from `toolchain.json`):
  `ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM [arm64-darwin25]` and
  `ruby 3.4.13 (2026-11-19 revision 48857d6f2e) +PRISM [arm64-darwin25]`;
  oracle = 4.0.10 with `--enable-frozen-string-literal`.
- Spinel binaries tested for the optional native compile:
  - Dan toolchain pin `2026.11.29` / `355f03cb`:
    `$HOME/.local/spinel-2026.11.29/bin/spinel`, version
    `spinel 2026.11.29 (355f03cb) [apple clang 21.0.0 (cc)]`,
    sha256 `884c46a6787b59e5c56ce474105773bf9169c79e0113cf3ce01afb1c2a4fcb0c`.
  - ruby-mcp M2 pin `22e95820`:
    `$HOME/.local/spinel-master-22e95820/bin/spinel`, version
    `spinel unreleased (22e95820) [apple clang 21.0.0 (cc)]`,
    sha256 `0be86c3ac1f719f941fcbafe3465c2a911301c72084d62d2755140d13c9490fa`.

Exact commands:

```sh
R4=$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby
R34=$HOME/.local/share/mise/installs/ruby/3.4.13/bin/ruby
MCPLIB=$HOME/.local/src/ruby-mcp-aa67105/lib
SDKLIB=$HOME/.local/src/ruby-sdk/lib

# Required CRuby 4.0.10 / 3.4.13 full suites (syntax + tests) with pinned ruby-mcp
RUBY_MCP_LIB=$MCPLIB $R4 -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'
RUBY_MCP_LIB=$MCPLIB $R34 -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'

# Separate semantic oracle leg
RUBYOPT=--enable-frozen-string-literal RUBY_MCP_LIB=$MCPLIB $R4 -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'

# Optional MCP integration without the library available (CI-style skip)
$R4 -Ilib -Itest -e 'require "test_mcp_adapter"; require "test_mcp_stdio"'

# Official SDK real-client smoke
$R4  -I $SDKLIB experiments/mcp/sdk_client_smoke.rb --ruby-mcp-lib $MCPLIB
$R34 -I $SDKLIB experiments/mcp/sdk_client_smoke.rb --ruby-mcp-lib $MCPLIB

# Clean-runtime CRuby smoke (no RubyGems, inherited env cleared, fixture session)
env -i RUBYLIB=$MCPLIB GITHUB_TOKEN=DAN_SECRET_MARKER \
  $R4 --disable-gems exe/dan-mcp < test/fixtures/mcp/session.jsonl

# Optional native compile attempts
$HOME/.local/spinel-2026.11.29/bin/spinel exe/dan-mcp -I lib -I $MCPLIB \
  -o .tmp/mcp/dan-mcp-355f03cb
$HOME/.local/spinel-master-22e95820/bin/spinel exe/dan-mcp -I lib -I $MCPLIB \
  -o .tmp/mcp/dan-mcp-22e95820
```

## Observations

| Check | Expected | Actual | Result | Evidence |
| --- | --- | --- | --- | --- |
| Syntax check all shipped Ruby files | all `ruby -c` clean | all clean | PASS | [syntax-check.log](2026-12-23-mcp-consumer/syntax-check.log) |
| Full suite on CRuby 4.0.10 with pinned ruby-mcp | 0 failures/errors | 587 runs, 9361 assertions, 0 failures, 0 errors | PASS | [cruby-4.0.10-full-tests.log](2026-12-23-mcp-consumer/cruby-4.0.10-full-tests.log) |
| Full suite on CRuby 3.4.13 with pinned ruby-mcp | 0 failures/errors | 587 runs, 9361 assertions, 0 failures, 0 errors | PASS | [cruby-3.4.13-full-tests.log](2026-12-23-mcp-consumer/cruby-3.4.13-full-tests.log) |
| Full suite on CRuby 4.0.10 frozen-string-literal oracle | 0 failures/errors | 587 runs, 9361 assertions, 0 failures, 0 errors | PASS | [cruby-4.0.10-frozen-oracle-full-tests.log](2026-12-23-mcp-consumer/cruby-4.0.10-frozen-oracle-full-tests.log) |
| MCP adapter + stdio tests without ruby-mcp on load path | pure adapter tests pass; stdio integration skips | 18 runs, 227 assertions, 0 failures, 4 skips | PASS (integration NOT RUN) | [tests-without-ruby-mcp-lib.log](2026-12-23-mcp-consumer/tests-without-ruby-mcp-lib.log) |
| MCP stdio lifecycle/list/call/errors, fixture session, unknown tool/method, duplicate init, malformed JSON, ping, clean EOF | 2025-11-25, clean stdout only, exit 0, stderr empty | all assertions pass in `test/test_mcp_stdio.rb` (4 tests) as part of the 4.0.10/3.4.13/oracle suites | PASS | tests in suite logs |
| Non-UTF-8 process default external encoding (`RUBYOPT=-EUS-ASCII` and `LANG=C/LC_ALL=C`) with non-ASCII snapshot/config | full JSON-RPC record delivered, stdout valid UTF-8 JSON, exit 0, stderr empty | all assertions pass in `test/test_mcp_stdio.rb::test_stdio_non_utf8_external_encoding_delivers_full_record`; `exe/dan-mcp` configures stdout UTF-8 before serving | PASS | tests in suite logs |
| Official SDK client interop, CRuby 4.0.10 | initialize/list/call/explain/validate/error/secret-redaction checks all true, SDK pin match | all true; `status: PASS` | PASS | [sdk-smoke-cruby-4.0.10.json](2026-12-23-mcp-consumer/sdk-smoke-cruby-4.0.10.json) |
| Official SDK client interop, CRuby 3.4.13 | same checks | all true; `status: PASS` | PASS | [sdk-smoke-cruby-3.4.13.json](2026-12-23-mcp-consumer/sdk-smoke-cruby-3.4.13.json) |
| Clean-runtime CRuby 4.0.10 (`env -i`, `--disable-gems`) running fixture session | 6 valid JSON-RPC lines, stderr empty, no secret marker | 6 JSON lines valid, stderr 0 bytes, secret marker hits 0, exit 0 | PASS | [clean-runtime-cruby-4.0.10.jsonl](2026-12-23-mcp-consumer/clean-runtime-cruby-4.0.10.jsonl), [stderr](2026-12-23-mcp-consumer/clean-runtime-cruby-4.0.10.stderr) |
| Native compile with pinned Spinel `355f03cb` (Dan pin) | artifact + native smoke | COMPILE-FAIL, 81 refusals (ruby-mcp M2 `equal?`/`instance_method` calls unsupported on this older pin, plus Dan `Psych.parse_stream` and `RuleHost` collaborator calls) | COMPILE-FAIL | [spinel-355f03cb-compile.log](2026-12-23-mcp-consumer/spinel-355f03cb-compile.log) |
| Native compile with pinned Spinel `22e95820` (ruby-mcp M2 pin) | artifact + native smoke | COMPILE-FAIL, 2 refusals in existing Dan core (`lib/dan/policy/data_source.rb:45` `Psych.parse_stream`, `lib/dan/adapters/rule_host.rb:350` `Process.spawn` via injected collaborator) | COMPILE-FAIL | [spinel-22e95820-compile.log](2026-12-23-mcp-consumer/spinel-22e95820-compile.log) |
| Linux x86-64 local CRuby/native legs | clean-runtime smoke on both targets | not executed on this macOS host | NOT RUN | — |
| Native artifact-bound clean-runtime smoke on macOS arm64 and Linux x86-64 | SHA256-bound artifact serving fixture session | no artifact produced by the compile attempts above | NOT RUN | — |

No native artifact hash is reported because neither compile produced a binary.
The two refusals on `22e95820` are in Dan's existing YAML/rule-host native IO
paths, not in `lib/dan/adapters/mcp.rb`; full native compilation is gated by
M4 #20. This optional result is recorded honestly and is not promoted to PASS.

## Contract/behavior coverage summary

- **Tools:** exactly `dan.select`, `dan.explain`, `dan.validate_config` are
  advertised and registered through `RubyMCP::Server#register`; input schemas
  stay inside the ruby-mcp bounded subset.
- **Same Core:** `dan.select` reuses frozen `CLI::Options`, config/snapshot/
  repo-map loaders, scope checks and `Selection::Service`; its record digest
  equals an equivalent `Selection::Service.run` with the same derived
  `snapshot_ref`/`retain_snapshot: false`. `dan.explain` snapshot mode returns
  the same selection digest as `dan.select` for the same invocation.
- **Redaction:** default `dan.select` has `snapshot.payload: null` and a non-null
  `snapshot.ref`; `include_snapshot: true` is the only opt-in retaining the raw
  payload. `validate_config` never echoes config contents; MCP error violations
  expose only schema-vocabulary paths and stable codes with loader/schema
  detail omitted, so invalid configuration cannot echo config values. Marker
  credentials supplied via `GITHUB_TOKEN`/`GH_TOKEN` never appear in results or
  errors.
- **Fail-closed errors:** schema-invalid arguments are rejected by ruby-mcp
  before handler invocation as in-band `isError` with no handler side effect;
  an explicit empty `repositories` array is rejected by `minItems: 1` and by the
  adapter boundary instead of widening scope, and an explicit null or
  non-array/non-string `repositories` value is also rejected fail-closed at the
  adapter boundary; unknown tools return JSON-RPC
  `-32602`; unknown methods `-32601`; duplicate initialize `-32600`; malformed
  JSON `-32700`; invalid config/snapshot/record, conflicting explain modes,
  duplicate repositories and unsupported extensions return `dan.mcp-error/v1`
  with the frozen CLI code/exit code; unexpected internal failures are
  sanitized to `internal_error` (exit 70) with no exception detail leaking.
- **Independence:** `require "dan"` loads no ruby-mcp feature and does not load
  `Dan::Adapters::MCP`; CLI works with `--disable-gems` and no ruby-mcp on load
  path; `exe/dan-mcp` without ruby-mcp exits 1 with empty stdout and a stderr
  message naming the optional dependency. All existing CLI/Taisan/selection
  tests pass on both CRuby series and the oracle leg.
- **Public docs/fixtures:** [docs/mcp-v1.md](../mcp-v1.md),
  [test/fixtures/mcp/session.jsonl](../../test/fixtures/mcp/session.jsonl),
  [test/test_mcp_adapter.rb](../../test/test_mcp_adapter.rb),
  [test/test_mcp_stdio.rb](../../test/test_mcp_stdio.rb) and
  [experiments/mcp/sdk_client_smoke.rb](../../experiments/mcp/sdk_client_smoke.rb).

## Independent manifest review follow-up

`pi` packet-only manifest review at head `13bc060` returned two findings; both
were closed with regression coverage before PR creation:

- **FIND-001 (medium, output encoding defense asymmetry):** the reviewer asked
  for an explicit non-UTF-8 external-encoding stdio test and/or stdout encoding
  configuration in `exe/dan-mcp`. Confirmed the failure scenario did not
  reproduce on CRuby 3.4.13/4.0.10 (`$stdout.write` delivered valid UTF-8 bytes
  for non-ASCII records under `-EUS-ASCII` and `LANG=C`), then added the
  requested defense-in-depth `Dan::CLI.configure_output_stream($stdout)` before
  `serve_stdio` and the regression test
  `test_stdio_non_utf8_external_encoding_delivers_full_record` (non-ASCII
  snapshot/config under both encodings). Re-ran the full suites at head
  `13bc060`: 579 runs, 9209 assertions, 0 failures/errors/skips on CRuby 4.0.10,
  3.4.13 and the 4.0.10 frozen oracle.
- **FIND-002 (low, packaging reference integrity):** `docs/mcp-v1.md` links the
  machine-readable pin `docs/pins/ruby-mcp.json`, so `dan.gemspec` now ships
  `docs/pins/*.json`; `test_pin_record_matches_adapter_contract` asserts the
  gemspec includes it.
- **要文脈 resolved:** pinned ruby-mcp `Transport::Stdio#write_message` writes
  the validated UTF-8 message bytes to the output stream and `Server#serve_stdio`
  returns Integer 0 on clean EOF / 1 on fatal I/O (recorded in the pin file);
  CI does not set `RUBY_MCP_LIB`, so MCP stdio integration skips there by design;
  `Selection::Service.run`'s `retain_snapshot:` already exists on `origin/main`
  and was not changed in this PR.

## Shadow review follow-up

Shadow review verdict `938e20f244ac` on head `6650a2708ca9` returned four
findings; all four were closed with regression coverage:

- **FIND-003 (bug, SDK smoke exception swallow):** the inner
  `rescue StandardError` around the unknown-tool call swallowed
  `Timeout::Error` and transport failures. It now rescues only
  `MCP::Client::ServerError` with code `-32602` (or an in-band `isError`), and
  timeout/transport errors reach the outer failure handling. Regression test:
  `test_sdk_smoke_unknown_tool_does_not_swallow_timeout_or_transport_errors`;
  real SDK smoke re-run PASS on CRuby 4.0.10 and 3.4.13.
- **FIND-004 (security, empty repositories scope widening):**
  `repositories` now declares `minItems: 1` for both tools and
  `append_repositories_option` rejects an explicit empty array fail-closed
  (`invalid_repo`, exit 64), closing the unrestricted-scope path and the
  record-mode conflict bypass. Regression tests:
  `test_repositories_empty_array_is_rejected_fail_closed` and stdio schema
  calls 22/23.
- **FIND-005 (security, invalid-config echo):** MCP error violations no longer
  copy loader/schema detail or non-schema path segments (rule type/id,
  duplicate/unknown keys, profile names), so `validate_config` and `select`
  error responses cannot echo configuration content. Regression test:
  `test_invalid_config_error_does_not_echo_config_values`.
- **FIND-006 (other, silent stdio skips):** `RUBY_MCP_LIB` set to a directory
  without `ruby_mcp.rb` now fails explicitly instead of skipping; only
  unset/empty skips. Regression test:
  `test_stdio_integration_rejects_invalid_ruby_mcp_lib_env`.

At head `1d30875a8bcb` the full suites passed with 583 runs, 9278 assertions, 0
failures/errors/skips on CRuby 4.0.10, CRuby 3.4.13 and the 4.0.10 frozen-string
oracle; without `RUBY_MCP_LIB` the adapter+stdio tests ran 14 tests (10 pass, 4
explicit stdio skips) with 149 assertions and 0 failures.

## Shadow review follow-up (round 2)

Shadow review verdict `1883901dfbdb` on head `1d30875a8bcb` returned two
security findings; both were closed with regression coverage in `f4a4dd6`:

- **FIND-007 (security, malformed repositories fail-open):**
  `append_repositories_option` silently returned for any non-Array
  `repositories` value, so a direct `MCP.invoke`/`ToolHandler#call` call
  bypassing ruby-mcp schema validation ran selection with the unrestricted
  snapshot scope. Non-Array values and non-String elements now raise
  `UsageError(:invalid_repo)` (exit 64); docs/mcp-v1.md records the rule.
  Regression test: `test_repositories_malformed_types_fail_closed`.
- **FIND-008 (security, error envelope echo):** `error_document` sanitized
  `detail` only for `invalid_config` and never `message`, while
  `check_protocol!` embedded the document-supplied schema value in both.
  `check_protocol!` now keeps the value only in the machine-readable `detail`
  (frozen CLI contract unchanged), and MCP `detail` is sanitized to bounded
  scalars for every error code; docs/mcp-v1.md states the bounded-scalar rule.
  Regression tests: `test_protocol_errors_do_not_echo_file_content`,
  `test_selection_input_errors_do_not_echo_config_values`, and the message
  no-echo assertions in `test_incompatible_protocol_is_distinct`.

After those fixes, at head `f4a4dd6`, the full suites passed with 586 runs,
9342 assertions, 0 failures/errors/skips on CRuby 4.0.10, CRuby 3.4.13 and the
4.0.10 frozen-string oracle; without `RUBY_MCP_LIB` the adapter+stdio tests ran
17 tests (13 pass, 4 explicit stdio skips) with 208 assertions and 0 failures.
All recorded evidence legs were re-generated at head `f4a4dd6`: the three
full-suite logs and the no-ruby-mcp log were re-recorded with the counts above;
the syntax check, SDK smoke on both CRuby legs and clean-runtime fixture session
reproduced byte-identical outputs; the two Spinel compile attempts still fail
with 81 (`355f03cb`; mostly ruby-mcp M2 / Spinel builtin refusals plus Dan
`Psych`/`RuleHost` refusals) and 2 (`22e95820`; both in existing Dan core
paths) refusals. Earlier-head counts above are kept as historical records; the
corresponding log files were replaced at head `f4a4dd6`, and then refreshed
again for the round-4 fix below.

Round-3 shadow verdict `33c0baa93029` on head `f4a4dd6` found the recorded
evidence stale after round 2 added three adapter tests (14/149 vs 17/208 for
the no-ruby-mcp leg; 583/9278 vs 586/9342 for the full suites). That docs-only
refresh re-recorded the logs at `f4a4dd6` and landed as `f2e97e9`.

## Shadow review follow-up (round 4)

Shadow review verdict `d3064558ef3e` on head `f2e97e9c24f4` found the round-2
FIND-007 closure incomplete: `append_repositories_option` returned on
`values.nil?`, so an explicit `repositories: nil` key was silently treated as
omitted and a direct `MCP.invoke`/`ToolHandler#call` bypassing ruby-mcp
inputSchema validation ran selection/explain with the unrestricted snapshot
scope instead of raising `invalid_repo`.

- **FIND-009 (security, explicit null repositories fail-open):**
  `append_repositories_option` now distinguishes an absent key
  (`args.key?("repositories")`) from a present key with `nil`/null; absence
  remains the only unrestricted-scope representation, while explicit null,
  empty array, non-array and non-string elements all raise
  `UsageError(:invalid_repo)` (exit 64). `docs/mcp-v1.md` records explicit null
  in the fail-closed list. Regression tests:
  `test_repositories_malformed_types_fail_closed` (explicit null iteration) and
  `test_repositories_explicit_null_fails_closed_on_all_entry_points`
  (`ToolHandler#call` and `dan.explain` record mode).

With the round-4 fix applied on top of `f2e97e9`, all recorded evidence legs
were re-generated: full suites 587 runs, 9361 assertions, 0 failures/errors/skips
on CRuby 4.0.10, CRuby 3.4.13 and the 4.0.10 frozen-string oracle; without
`RUBY_MCP_LIB` the adapter+stdio tests run 18 tests (14 pass, 4 explicit stdio
skips) with 227 assertions and 0 failures; syntax check, SDK smoke on both CRuby
legs, clean-runtime fixture session and the `22e95820` Spinel compile log
reproduced byte-identical outputs; the `355f03cb` Spinel compile still fails
with 81 refusals (only non-deterministic internal node ids differ). Earlier-head
counts above are kept as historical records; the corresponding log files were
replaced for this round.
