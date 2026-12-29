# Spinel Upstream Tracker — pinned-compiler workarounds and revert conditions

Status: **Tracking snapshot as of 2026-12-24**, for Spinel pinned in
[toolchain.json](../toolchain.json): tag `2026.11.29`, commit
`355f03cb3c2b2fa2ce345dce8986419a0e8b815d`.

Continuous advisory compatibility verification against Spinel upstream
master and stable releases is documented in
[upstream-compatibility.md](upstream-compatibility.md); it never changes the
committed pin tracked here.

This document is the single Dan-owned tracker for upstream Spinel
(`matz/spinel`) issues and PRs that motivated or relate to the
pinned-Spinel workarounds introduced by PR #49
(`Build Spinel native artifacts and verify runtime parity on both targets (#20)`,
head `04501eb3`, branch `issue-20-agent`). It records:

- the upstream item and its classification as of 2026-12-24,
- the exact Dan workaround location, and
- the revert condition plus the Dan tests that guard the revert.

It is a point-in-time snapshot. The **Upstream status** column is expected to
be updated when upstream changes or when the Dan pin moves; do not treat
"not filed as of 2026-12-24" as permanent.

## Source notes

- Derived from the 2026-12-24 Spinel upstream investigation: contribution
  stock list, issue inventory, reproduction investigation and workaround
  audit (D-01..D-13, I-01..I-03, C01..C07).
- `D-xx` and `I-xx` IDs here are the stock-list IDs. They are **not** the
  Dan technical-spec decision IDs (`D-01`..`D-10` in
  [technical-spec-v0.1.md](technical-spec-v0.1.md)).
- The audit IDs map into the stock list as follows: `D-07` = C02,
  `D-08` = C01, `D-09` = C03, `D-10` = C04, `D-12` = C06, `D-13` = C07.
  C05 is listed under "Already fixed / not upstream" below.
- Line numbers in the Dan workaround column refer to PR #49 head
  `04501eb3` unless noted; re-check them after PR #49 is merged or rebased.
- No upstream PR/Issue number is recorded unless it was verified. Items
  marked "not filed" had no filed tracker entry confirmed as of 2026-12-24.

## Upstream item inventory

Classification legend:

- **clear fix (PR)** — change and regression test are clear; normal PR.
- **design discussion (Issue or Draft PR)** — spec question, design decision,
  root cause not isolated, or feature request; Issue or Draft PR.

| ID | Symptom / upstream issue | Classification | Upstream status (2026-12-24) | Dan workaround (PR #49 head `04501eb3`) | Revert condition and guarding Dan tests |
| --- | --- | --- | --- | --- | --- |
| D-01 | `&.` safe navigation on a boxed/poly receiver calling a blockless-Enumerator name (`filter`, `priority` family, `map`, `select`, …) returns an Enumerator or mis-infers instead of dispatching the real method. Reproduced as `elsif profile&.filter` returning `#<Enumerator: ...>`; also reproduced at issue #21 runtime as an open-ended profile with `filter: null` resolving origin `profile` instead of `default` on the native artifact (CRuby resolved `default`). | clear fix (PR) | not filed as of 2026-12-24 | `lib/dan/selection/service.rb:496-501`: explicit nil branches (`profile_filter = profile_entry.nil? ? nil : profile_entry.filter`, `profile_priority = ...`). `lib/dan/policy/resolver.rb:52-57` (added by issue #21): explicit nil branches `profile_filter = profile.nil? ? nil : profile.filter`, `profile_priority = profile.nil? ? nil : profile.priority`. | When an upstream release includes the D-01 fix, restore `profile_entry&.filter` / `profile_entry&.priority` and resolver `profile&.filter` / `profile&.priority`. Guard: `test/test_selection_service.rb` (`test_replay_rejects_inconsistent_policy_origins`, `test_replay_with_profile_filter_and_priority`, `test_open_ended_profile_defaults`), `test/test_policy_resolver.rb` (`test_named_profile_supplies_filter_and_priority`, `test_profile_with_null_fields_falls_back_to_default`), native artifact open-ended-profile record parity via `experiments/release/verify_release.rb --native-run DIR`. |
| D-02 | On `22e95820`, `x&.priority` on a `Data` with nil `priority` infers `TY_INT` and returns `0` instead of `nil`; `355f03cb` is correct. Separate from D-01. | clear fix (PR) | not filed as of 2026-12-24 | No dedicated workaround on the current `355f03cb` pin. The explicit `profile_priority` branch in `lib/dan/selection/service.rb:499` and `lib/dan/policy/resolver.rb:56-57` (issue #21) also avoid `&.priority` at those sites. | Do not bump the pin across this regression without its upstream fix (or verified absence). Guard: `test/test_selection_service.rb` (`test_replay_with_profile_filter_and_priority`), `test/test_policy_resolver.rb` (`test_named_profile_supplies_filter_and_priority`, `test_profile_with_null_fields_falls_back_to_default`). |
| D-03 | Lambda block-pass on an empty untyped Array: `key = ->(b) { ... }; [].sort_by(&key)` raises `NoMethodError` (compile succeeds, generated code raises unconditionally). Non-empty typed arrays and `&:sym` work. | design discussion (Issue or Draft PR) | not filed as of 2026-12-24 | `lib/dan/selection/record.rb:439-447`: explicit `sort do \|a, b\| ... end` comparators for `recorded` and `expected` instead of `sort_by(&key)`. | When an upstream release fixes empty untyped Array block-pass lowering, restore the lambda + `sort_by(&key)`. Guard: `test/test_selection_record.rb` (`test_rejects_dependency_blockers_inconsistent_with_edges` — includes empty blockers, `test_duplicate_edges_dedupe_expected_blockers`, `test_rejects_resolved_dependency_with_known_blockers`). |
| D-04 | `Integer(EXPR \|\| "default")` C codegen passes `sp_String*` to `const char*`; split into two statements compiles. | clear fix (PR) | not filed as of 2026-12-24 | None in Dan code. Dan's `Integer(...)` call sites (`lib/dan/policy/data_source.rb:185,215,427`, `lib/dan/cli/options.rb:237,248`, `lib/dan/adapters/snapshot_file.rb:170`) do not use the inline `\|\|` form. | No Dan revert. Track only so a future pin bump does not reintroduce the shape. Guard: full suite including `test/test_policy_data_source.rb` and `test/test_cli.rb`. |
| D-05 | Spinel `psych` raises `Encoding::CompatibilityError` for invalid UTF-8 input (CRuby raises `Psych::SyntaxError`), and binary strings pass through without error. | clear fix (PR) | not filed as of 2026-12-24 | Subsumed by the Dan YAML parser replacement: `lib/dan/policy/data_source.rb:41-47` (`YamlParser#parse`), tests updated at `test/test_policy_data_source.rb:262` (`test_yaml_parse_failure_covers_encoding_errors`). | When upstream fixes invalid UTF-8 classification and Dan restores the Psych path (see I-01), the old `rescue Psych::Exception, EncodingError` can fall back to `Psych::Exception` only after verification. Guard: `test/test_policy_data_source.rb` (`test_yaml_parse_failure_covers_encoding_errors`, `test_malformed_inputs_raise_schema_error`, `test_empty_yaml_document_is_nil`). |
| D-06 | Indirect `Process.spawn` / `kill` / `waitpid2` / `clock_gettime` through a collaborator parameter (e.g. `@process.spawn`) is a compile refusal; direct `Process.spawn` works. `22e95820` fixed three of four, `spawn` remains. | design discussion (Issue or Draft PR) | not filed as of 2026-12-24 | `lib/dan/adapters/rule_host.rb:24-37` adds `RuleHost::SystemProcess` wrapping `Process`; `:69` changes the default to `process: nil`; `:94` sets `@process = process || SystemProcess.new`. | When upstream statically resolves the `Process` collaborator pattern (all four methods), restore `process: Process` and remove `SystemProcess`. Guard: `test/test_custom_rule_host.rb` (full suite, especially `test_working_user_defined_rule_through_engine`, `test_process_group_cleanup`, `test_deadline_nesting_and_timeout`, injected-process cases). Also update the code-shape audit in `test/test_bootstrap.rb` (`ADAPTER_DEF_SIGNATURES`, `ADAPTER_CANONICAL_CALLS`, `ADAPTER_FORBIDDEN_PATTERNS`) in the same revert commit. |
| D-07 | C02: bound `Integer.instance_method(:to_s).bind(bignum).call` returns a 64-bit truncated value (`10**30` → `"12885033008"`) or raises `RangeError: bignum too big to convert into 'long'` on `22e95820`; `Integer#==` bound likewise. | design discussion (Issue or Draft PR) | not filed as of 2026-12-24 | None in Dan code; Dan has no bound `Integer` method calls. Related avoidance lives in ruby-mcp. | No Dan revert. Re-check on pin bump. Guard: full suite; `test/test_priority.rb` and selection record tests cover integer handling only incidentally. |
| D-08 | C01: class-object singleton `self.==` override is ignored; `Outcome == String` returns identity `false` instead of calling the override. `98d39ab5` has changes around class-value comparison (`4a1b840a`); latest behavior was not executed. | design discussion (Issue or Draft PR) | not filed as of 2026-12-24 | None in Dan code. | No Dan revert. Confirm whether class-value identity comparison is the intended spec before treating as a bug. Guard: full suite. |
| D-09 | C03: `U = C.instance_method(:m); U.bind(C.new).call(3)` fails to compile (`CallNode bind` with `ConstantReadNode` receiver); inline or method-local forms work. | clear fix (PR) | not filed as of 2026-12-24 | None in Dan code (Dan does not hold UnboundMethod values). | No Dan revert. Re-check on pin bump. Guard: full suite. |
| D-10 | C04: `Module.instance_method(:ancestors)` capture succeeds on `22e95820` but `.bind(H)` / `.bind_call(H)` fails to compile; `IO.instance_method(:close)` works. Same family as D-09. | clear fix (PR) | not filed as of 2026-12-24 | None in Dan code. | No Dan revert. Re-check on pin bump. Guard: full suite. |
| D-11 | String literal `equal?`: `eq2("x", "x")` returns `true` in Spinel but `false` in CRuby (`"x".dup` pair is `false`); literal interning vs object identity. | design discussion (Issue or Draft PR) | not filed as of 2026-12-24 | None in Dan code; Dan `equal?` uses compare sentinel objects (`UNSET`, booleans), not distinct string literals. | No Dan revert. Upstream must confirm intended literal-interning semantics. Guard: full suite. |
| D-12 | C06: `spin test` seeds every `**/*.rbs` under the repo root, so vendored RBS under `build/dist` (duplicate `BigDecimal#%`) breaks test builds. `98d39ab5` still has the glob; only emitted-RBS exclusion was added. | clear fix (PR) | not filed as of 2026-12-24 | None in Dan code; Dan's native artifact harness invokes the pinned `spinel` binary directly rather than `spin test`. | No Dan revert; toolchain-only item. Re-check before adopting `spin test` in CI. Guard: N/A in Dan. |
| D-13 | C07: `analyze_program` does not terminate on the full official MCP SDK graph (old-pin records: 78 CPU-min / 1800 s kill); no minimal repro; many `autoload` fixes landed in December. | design discussion (Issue or Draft PR) | not filed as of 2026-12-24 | None in Dan code (MCP is optional and not claimed native under this pin). | No Dan revert. Needs minimal repro before any upstream report. Guard: N/A. |
| I-01 | `Psych.parse_stream` / `Psych.parse` / node and event APIs are absent from Spinel's bundled pure-Ruby psych subset (`docs/limitations.md:132`); `safe_load` / `load` work. | design discussion (Issue or Draft PR) | not filed as of 2026-12-24 | `lib/dan/policy/data_source.rb:4,41-47` now calls the Dan-owned strict YAML subset parser `lib/dan/policy/yaml_parser.rb` (introduced by PR #49) instead of `Psych.parse_stream` AST walking. | When upstream ships `Psych.parse_stream` + node/event API and Spinel resolves them, restore the AST-based `data_source.rb` from before PR #49 and remove `yaml_parser.rb` plus `require_relative "yaml_parser"`. Guard: `test/test_policy_data_source.rb` full suite (including removing/updating `test_yaml_source_does_not_depend_on_psych_node_api`), `test/test_policy_loader.rb`, and config validation tests in `test/test_cli_selection.rb`. |
| I-02 | Date/Time YAML support: `355f03cb` raises `NotImplementedError` for permitted `Date`/`Time`; `22e95820` adds limited support. | design discussion (Issue or Draft PR) | not filed as of 2026-12-24 | None in Dan code. Dan config treats date-looking scalars as strings/disallowed; strictness is Dan-owned (see [adapter-boundary-notes.md](adapter-boundary-notes.md)). | No Dan revert; Dan does not permit dates in `dan.config/v1`. Guard: `test/test_policy_data_source.rb` scalar/tag suite if upstream behavior changes. |
| I-03 | OpenSSL package unconditionally links `libssl` + `libcrypto` via `ffi_lib "ssl"`/`"crypto"`; no crypto-only or static-link option. | design discussion (Issue or Draft PR) | not filed as of 2026-12-24 | Not a code workaround: dynamic-library policy admits the OpenSSL 3 pair (`libssl.3` + `libcrypto.3` on macOS, `libssl.so.3` + `libcrypto.so.3` on Linux). Recorded in [adapter-boundary-notes.md](adapter-boundary-notes.md) and the PR #49 native artifact contract/evidence. | If upstream adds crypto-only or static linking, update the artifact dynamic-library policy and build script and recapture parity evidence. Guard: `test/test_native_artifact_evidence.rb` (PR #49) and `test/test_github_http.rb` TLS cases. |

### Other PR #49 native-compilability adjustment (no upstream ID)

PR #49 commit `47724f7` also changed
`lib/dan/taisan/selector.rb:206-208` from
`(resolved.values + conflicts).freeze` to accumulating into `combined` with
`conflicts.each { |ref| combined << ref }` before `combined.freeze`, with
commit message "Keep Taisan exclusion conflict aggregation
native-compilable". No minimal upstream repro or upstream ID was recorded as
of 2026-12-24. Do not revert it speculatively; if a future pin compiles the
original expression, or a minimal repro is filed, add an upstream row and
revert with `test/test_taisan_selector.rb`
(`test_issue_51_decimal_excluded_source_blocks_without_display_number` and
exclusion conflict/round-trip cases) as the guard.

### Notes on workaround scope in PR #49

PR #49's earlier revision `25a4856` replaced additional `&.` sites in
`lib/dan/domain/issue.rb`, `lib/dan/domain/loader.rb`,
`lib/dan/policy/loader.rb`, `lib/dan/policy/resolver.rb` and
`lib/dan/selection/service.rb:213`, plus `record.rb:117,275`. The current
PR #49 head `04501eb3` retains standard `&.` at those sites; only the
workaround sites listed in the table above are revert candidates. If a
future native build fails at one of the standard-`&.` sites, record it as an
additional D-01 occurrence rather than treating it as already reverted.
Issue #21 found such an occurrence at `lib/dan/policy/resolver.rb` at
runtime on the `355f03cb` native artifact (open-ended profile with
`filter: null` resolved origin `profile` instead of `default`), replaced
both resolver safe-navigation calls with explicit nil branches and rebuilt
the native artifacts/evidence.

## Design-discussion-pending

These items are not clear fixes yet; do not open a normal PR or revert a
workaround for them until upstream agrees on the behavior.

| ID | Why it is pending | What upstream resolution is needed |
| --- | --- | --- |
| D-03 | Lowering bug involves design judgment for empty untyped Array block-pass dispatch (`codegen_call_array.c` / `codegen_call.c` area). | Maintainer agrees on the expected lowering and regression test. |
| D-06 | Static resolution of a `Process` module supplied as a collaborator/default parameter is an analyzer design choice; `22e95820` fixed three methods but not `spawn`. | Upstream decides how module collaborators are resolved (or fixes `spawn` consistently). |
| D-07 | Root cause not isolated between typed/boxed integer dispatch and the builtin UnboundMethod wrapper. | Upstream reproduces and identifies the Bignum path. |
| D-08 | Class-value `==` identity comparison may be an intended spec (`test/class_value_equal_boxed.rb`); `98d39ab5` has related changes not yet executed. | Upstream confirms whether singleton `==` overrides on class objects are in the contract. |
| D-11 | Whether string-literal interning makes `equal?` true is a semantics question. | Upstream confirms intended literal identity semantics (or fixes it). |
| D-13 | No minimal repro; full SDK graph non-termination is not actionable as a PR yet. | A small repro or profiling result identifies the analyzer loop. |
| I-01 | Feature request for `Psych.parse_stream` / node and event APIs. | Upstream decides whether to provide the Psych API surface in Spinel's bundled psych. |
| I-02 | Feature request for Date/Time support in psych safe_load; `22e95820` added a limited subset. | Upstream decides the supported subset and error taxonomy. |
| I-03 | Packaging/policy request for crypto-only or static OpenSSL linkage. | Upstream decides whether to split `ssl`/`crypto` linkage or provide a static option. |

## Already fixed / not upstream

### Fixed upstream — report not needed

| Item | Status / evidence | Dan follow-up |
| --- | --- | --- |
| R01 `Set#select` dispatch defect | Fixed by `matz/spinel` PR #15024, merge commit `22e95820` (2026-12-13); not in pinned `355f03cb`. | No upstream report. Keep avoiding the dispatch shape on `355f03cb` until pin bump; pin bump saves evidence. |
| Builtin `instance_method` capture (`IO.instance_method(:close)`, etc.) | Commit `59ee46c3f9` (2026-12-05) plus related commits, present in `22e95820` / `98d39ab5`. PR #13077 metadata is `closed` with no merge commit; do not cite it as the merged PR. | No upstream report. |
| `BasicObject#equal?` / `Module#instance_method` unsupported warnings | Resolved in `22e95820` by the builtin capture work (exact commit not isolated in the shallow checkout). | No upstream report. |
| `unsupported condition (non-bool)` chain (`YieldNode`, `hash_key?`, `string_equals?`, …) | Consequence of the unsupported `instance_method` / `equal?` APIs above; resolved in `22e95820`. | No upstream report. |
| `Module#const_missing` dispatch | Merges PR #16999 (`28e80643`), `efafaa14`, PR #18245 (`7053af69` / `b732e007`); in `98d39ab5` only (not `22e95820`). | Source/test confirmed, runtime not executed; do not report again. |
| `Monitor.new.class` returned `Thread::Mutex` | Commit `836f49b6` (2026-12-16); in `98d39ab5` only. | Source/test confirmed, runtime not executed. |
| `Process.spawn(..., close_others: ...)` | Commit `96bf90e2` (2026-12-22), merge `4999cd83` (PR #17556); in `98d39ab5` only. | Source/test confirmed, runtime not executed. |
| F06 `Hash` variant inference | Documented as fixed in `98d39ab5`; runtime not executed. | Re-verify before removing any `Hash.new` avoidance in ruby-mcp. |
| C05 old-pin workaround remnants (`module_function` kwargs via variable receiver, `String#<<` alias loss, `rescue <variable>` / variable-class checks) | Recorded on old pin `112bae85c`; near-shape reproductions matched CRuby on `355f03cb` and `22e95820`. | No upstream report unless original context reproduces; cleanup belongs to spike, not Dan. |

### Not upstream bugs — CRuby-identical, spec or environment

| Item | Why not upstream | Dan handling |
| --- | --- | --- |
| TERM before child `trap` registers | Same behavior on CRuby (30/30 in the investigation); startup timing race, not a Spinel compiler defect. | App-level READY/ARMED handshake or explicit early-TERM acceptance; see [adapter-boundary-notes.md](adapter-boundary-notes.md). |
| OpenSSL 3 dynamic linkage | Current package behavior; improvement request is tracked as I-03. | Explicit dynamic-library policy with OpenSSL 3 pair. |
| `unsetenv_others` child environment OS injection (`__CF_USER_TEXT_ENCODING` on macOS CRuby) | Environment/OS behavior, not a Spinel defect. | Allowlist asserts "no unexpected keys", tolerating documented OS injection. |
| `toolchain.json` source repository | Project metadata/provenance issue, not an upstream compiler bug. | Corrected in [toolchain.json](../toolchain.json) (#54) to `https://github.com/matz/spinel`, the upstream the pinned commit is fetched and built from; recorded in [adapter-boundary-notes.md](adapter-boundary-notes.md). Guard: `test/test_toolchain_manifest.rb` (`test_spinel_pin_is_independent_of_ruby_pins`, `test_docs_record_the_corrected_spinel_source_repository`). |
| Linux host distro Ruby 3.2.3 | Environment; native legs do not need CRuby, and the CRuby matrix runs in CI. | No change. |
| Spinel psych subset semantics (duplicate key last-wins, multi-document handling, bare date `DisallowedClass`) | Matches CRuby psych in the observed shapes and is documented as a subset parser; strictness (duplicate rejection, single document, unsafe tags) is Dan's validator ownership. | Dan validator/parser owns strictness; extensions are I-01 / I-02. |
| `Hash#compare_by_identity` restrictions, singleton methods on Array / per-object method tables, `autoload` compile-time semantics, `Hash#inspect` Ruby 3.4 spacing, `Ractor` absence / `Regexp::NOENCODING` | Documented language/subset limitations or Ruby-version display differences, not defects. | Avoid in Dan code; no upstream report. |

## Update procedure when an upstream release lands

1. **Record the upstream change.** Note the release tag, commit SHA and the
   item ID(s) resolved in the **Upstream status** column with the date. If
   an upstream item is rejected or changes design, record that instead and
   keep the workaround.
2. **Bump the pin with parity evidence.** Confirm the candidate first in the
   advisory [upstream compatibility lane](upstream-compatibility.md) (both
   native targets, deterministic parity, full distribution/release regression
   checks, maintainer review). Update the Spinel tag/commit and
   source revision in [toolchain.json](../toolchain.json) only in that reviewed
   promotion change. Compiler upgrades
   require their own cross-runtime regression evidence (technical-spec §3):
   rebuild the pinned artifacts and rerun the native parity matrix on both
   targets (`macos-arm64`, `linux-x86_64`) using the PR #49 harness, and
   update `docs/pins/native-artifacts.json` and the corresponding
   `docs/results/` evidence. Do not claim "verified" without recorded
   evidence.
3. **Revert only the matching workaround.** Restore the standard Ruby API
   named in the row's Dan workaround / revert condition (for example
   `profile_entry&.filter`, `sort_by(&key)`, `process: Process`, or the
   Psych AST parser). For D-01, revert only sites introduced by the
   workaround; leave unrelated standard `&.` alone.
4. **Run the guarding tests.** Run the row's guard tests and then the full
   suite with `bundle exec rake`. For D-06 also update the code-shape
   audit in `test/test_bootstrap.rb`; for I-01 update/remove
   `test_yaml_source_does_not_depend_on_psych_node_api` as part of the
   revert.
5. **Update this tracker.** Set the row's upstream status and note the
   revert commit. Re-check line numbers if PR #49 has been merged or
   rebased. Keep this document in English and keep the snapshot date
   current.
