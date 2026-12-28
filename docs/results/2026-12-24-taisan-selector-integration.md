# Result: M3 — Taisan launcher and admission integration (issue #19)

> Historical issue #19 record. This run remains **upstream-unverifiable**
> because it used the local-only Taisan commit `f09179d1`; it is retained
> unchanged as history. Issue #59 re-verified the same launcher/admission
> scenarios against GitHub-verifiable Taisan `482ce118` on CRuby 4.0.10,
> CRuby 3.4.13, the frozen oracle and the released native macOS
> `dan-selector`, and against current main `3d32c17c` on CRuby 4.0.10 and
> the released native macOS `dan-selector`: see
> [2026-12-28-taisan-upstream-integration.md](2026-12-28-taisan-upstream-integration.md).

Status: **PASS on every executed integration scenario and every required
locale/test leg; the optional integration leg is NOT RUN in CI because no
`taisan` binary is installed there.** The launcher scenarios use an actual
`taisan` binary built from a local-only Taisan commit `f09179d1`; that commit
is absent from ttbc-dev/taisan on GitHub, so this live integration evidence is
**upstream-unverifiable** and covers only the local source/binary identified
under Reproduction, not the configured upstream pin. The expired-deadline
scenario invokes the actual Dan executable directly without the launcher. The
actual Dan
selector executable (`exe/dan-selector`) is launched through Taisan for the
valid mapping/re-observation, Dan failure-response and ownership-race
scenarios. The malformed-response, wrong-proposal-key and
launcher-monotonic-timeout scenarios substitute small adversarial Ruby
selector stubs so the real launcher's rejection paths are exercised without
the Dan executable.

Issue: #19 — M3: Verify actual Taisan launcher and admission integration.
Contract: [docs/taisan-selector-v1.md](../taisan-selector-v1.md),
[docs/taisan-wire-mapping-v1.md](../taisan-wire-mapping-v1.md), protocol pin
[docs/pins/taisan-selector-protocol.json](../pins/taisan-selector-protocol.json).

## Reproduction

- Date: 2026-12-24 (UTC).
- Host: macOS 26.7.1 (25G241), Darwin 25.6.0 arm64, Apple arm64.
- Taisan source: local-only commit `f09179d12465934d607729697f9f887f993aa52b`,
  built in a detached worktree at `/tmp/taisan-verify-f09179d1` with the
  repository's pinned lockfile. This commit exists only in a local Taisan
  mirror and is not present in ttbc-dev/taisan on GitHub (`gh api
  repos/ttbc-dev/taisan/commits/f09179d1` returns 422), so this evidence is
  upstream-unverifiable.
- Taisan binary: `/tmp/taisan-verify-f09179d1/target/debug/taisan`, SHA-256
  `a4fe4cc6177b543dadd50312bcd5dc5258106ad50027c8303732de81294e087b` (the
  actual binary that produced the integration logs).
- Rust toolchain: `cargo 1.99.1 (5f94df478 2026-08-27)`,
  `rustc 1.99.1 (58cf8f9c3 2026-10-13)`.
- Dan source: branch `issue-51-agent`, base `origin/main`
  `040fcf1860a2d9d2cc020c377e81cf69fa4c206d`, code commit
  `d85b32a1d7d933e8b40bb106f9a527673e55f5e1`; the tested tree is the
  evidence commit carrying this record, which adds the review-fix changes
  (integration race-test identity update and conflicting-exclusion
  fail-closed handling) to `d85b32a1d7d933e8b40bb106f9a527673e55f5e1`.
  Reproduction from that commit runs the recorded integration leg
  unchanged.
- CRuby toolchains: `ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM
  [arm64-darwin25]` and `ruby 3.4.13 (2026-11-19 revision 48857d6f2e) +PRISM
  [arm64-darwin25]`. Oracle adds `--enable-frozen-string-literal`.
- Full-suite MCP leg: pinned ruby-mcp library at
  `$HOME/.local/src/ruby-mcp-aa67105/lib` (`aa67105321418a8180ac6aa0b7017a6b92cb3c18`).
- Controlled inputs: `test/fixtures/taisan/snapshot.json`,
  `policy-revision.json`, and `request.json`; every Taisan store and sidecar
  lived in a fresh temporary directory, so no unrelated Work or production
  store was touched.

Exact commands (run from the Dan checkout root; full toolchain record:
[`2026-12-24-taisan-selector-integration/toolchain.txt`](2026-12-24-taisan-selector-integration/toolchain.txt)):

```sh
# Build the actual Taisan launcher from the local-only f09179d1 commit used
# by the recorded integration run (not the pinned 482ce118 upstream commit)
# in a temporary detached worktree without changing the Dan checkout cwd.
(
  cd /tmp/taisan-verify-f09179d1
  cargo build --locked -p workloop-cli --bin taisan
  shasum -a 256 target/debug/taisan
)

# Actual Taisan launcher/admission integration leg
TAISAN_BIN=/tmp/taisan-verify-f09179d1/target/debug/taisan \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby \
  -Ilib -Itest test/test_taisan_integration.rb -v
TAISAN_BIN=/tmp/taisan-verify-f09179d1/target/debug/taisan \
  $HOME/.local/share/mise/installs/ruby/3.4.13/bin/ruby \
  -Ilib -Itest test/test_taisan_integration.rb -v

# Required suites (syntax + full tests on both matrix series + oracle)
$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/rake syntax
RUBY_MCP_LIB=$HOME/.local/src/ruby-mcp-aa67105/lib \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'
RUBY_MCP_LIB=$HOME/.local/src/ruby-mcp-aa67105/lib \
  $HOME/.local/share/mise/installs/ruby/3.4.13/bin/ruby -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'
RUBY_MCP_LIB=$HOME/.local/src/ruby-mcp-aa67105/lib \
  RUBYOPT=--enable-frozen-string-literal \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'
```

## Observed results

| Check | Expected | Actual | Result | Evidence |
| --- | --- | --- | --- | --- |
| Valid intake: two singleton candidates map to expected source/task in preserved order | 2 accepted candidates, ordinal 0/1, expected golden proposal keys; Work specs carry fixture source revision/digest, intent, constraints and verification argv | 2 accepted candidates (`a49da6…` then `4fc32c…`); recorded specs match the emitted Taisan source identities `11` (`rev-1001`) and `12` (`rev-1002`), intents/constraints/argv as mapped | PASS | [integration-cruby-4.0.10.log](2026-12-24-taisan-selector-integration/integration-cruby-4.0.10.log), [integration-cruby-3.4.13.log](2026-12-24-taisan-selector-integration/integration-cruby-3.4.13.log) |
| Evidence sidecar correlation | Mode 0600, one canonical line, schema `dan.selection-record/v1`, verified digest, candidate order and `intake-req-…` operational request id | All matched; record digest verified and candidates/exclusions correlated with the intake | PASS | integration logs |
| Re-observation after ownership claim (changed revision) | No duplicate Work; the changed `rev-2001` snapshot is actually presented to Dan, Taisan passes owned issues as exclusions and Dan returns valid empty selection | Run completed with zero candidates; second selector sidecar snapshot payload carries `rev-2001`; Work count stayed 2 and original `rev-1001` spec preserved; sidecar exclusions resolved to `I_kwDO_issue1`/`I_kwDO_issue2` matched both owned issues | PASS | integration logs |
| Malformed selector response `{not json` (adversarial Ruby stub under real Taisan launcher) | Zero Work, one bounded failed run | `state=failed`, `detail_code=malformed_response`, 0 candidates, 0 Work | PASS | integration logs |
| Schema-shaped response with wrong `proposal-v1` key (adversarial Ruby stub under real Taisan launcher) | Whole response rejected before any submit | `state=failed`, `detail_code=contract_proposal_key`, 0 Work | PASS | integration logs |
| Launcher monotonic timeout (1 s profile, adversarial sleep stub sleeps 30 s under real Taisan launcher) | Terminate process group near 1 s, bounded deadline detail, zero Work | Finished in ~1.0 s, `detail_code=exchange_deadline`, selector and spawned child pids gone (`ESRCH`), 0 Work | PASS | integration logs |
| Dan failure response: policy revision mismatch (actual Dan executable) | Wire `invalid_request` mapped to bounded failed run, zero Work | `detail_code=adapter_invalid_request`, 0 Work | PASS | integration logs |
| Dan failure response: incomplete source coverage (actual Dan executable; consistent `complete: false` + `coverage.issues: incomplete` fixture) | SelectionService incomplete observation yields wire `source_unavailable`, mapped to bounded failed run, zero Work | `detail_code=adapter_source_unavailable`, 0 Work | PASS | integration logs |
| Expired deadline on actual Dan executable (direct invocation) | Exit 0, schema-valid failure `deadline_exceeded`, echoed safe request id, empty stderr | Exit 0, one canonical JSON line, `deadline_exceeded`, `request_id=req-001`, empty stderr | PASS | integration logs (`test_expired_deadline_is_bounded_wire_rejection`) |
| Ownership race during selector execution (outer response from actual Dan executable) | Earlier inner claim wins; outer valid candidates rejected at admission, no duplicate Work | Both outer candidates `rejected`/`ineligible`; only the 2 inner-proposed Works exist, outer run completed | PASS | integration logs |
| Integration test skip behavior without `TAISAN_BIN` | Explicit skips, never PASS | Full suites: 629 runs, 10465 assertions, 0 failures, 0 errors, 7 skips (all 7 are the optional integration tests) | PASS (integration NOT RUN in CI) | full-suite logs |
| Full suite CRuby 4.0.10 | 0 failures/errors | 629 runs, 10465 assertions, 0 failures, 0 errors, 7 skips | PASS | [cruby-4.0.10-full-tests.log](2026-12-24-taisan-selector-integration/cruby-4.0.10-full-tests.log) |
| Full suite CRuby 3.4.13 | 0 failures/errors | 629 runs, 10465 assertions, 0 failures, 0 errors, 7 skips | PASS | [cruby-3.4.13-full-tests.log](2026-12-24-taisan-selector-integration/cruby-3.4.13-full-tests.log) |
| Oracle CRuby 4.0.10 frozen string literal | 0 failures/errors | 629 runs, 10465 assertions, 0 failures, 0 errors, 7 skips | PASS | [cruby-4.0.10-frozen-oracle-full-tests.log](2026-12-24-taisan-selector-integration/cruby-4.0.10-frozen-oracle-full-tests.log) |
| Syntax check all shipped Ruby files | all `ruby -c` clean | all clean | PASS | [syntax-check.log](2026-12-24-taisan-selector-integration/syntax-check.log) |

The ownership-race scenario runs an inner Taisan `propose` admission while
the outer selector invocation is in flight, then launches the real Dan
executable to return the response for the already-built outer request. The
outer launcher accepts the response structure and proposal keys, while
ordinary submit admission
rejects both candidates as `ineligible` because the issues are already
claimed. This is a bounded admission rejection, not malformed-output
acceptance and not a duplicate Work.

## NOT RUN

- Native/Spinel artifact build and clean-runtime parity: issue #20
  **NOT RUN**.
- Live GitHub source-read authentication/pagination through the selector:
  the integration run uses the controlled `dan.snapshot/v1` fixture; GitHub
  observation is verified separately in
  [docs/results/2026-12-22-github-source-smoke.md](2026-12-22-github-source-smoke.md).
- Scheduler/run-loop dispatch and Worker execution of admitted Work: the
  recorded intakes verified admission and queued Work only, no worker was
  launched.
- CI execution of the optional integration leg: `taisan` is not available
  in CI, so `test/test_taisan_integration.rb` skips explicitly (7 skips in
  the recorded full suites).

## Pin refresh (issue #50)

The earlier `f09179d1` pin was a local-only commit in a Taisan mirror,
not a commit published to ttbc-dev/taisan (`gh api
repos/ttbc-dev/taisan/commits/f09179d1` returns 422). The live integration
evidence above was produced from the local binary built at that commit
(`/tmp/taisan-verify-f09179d1/target/debug/taisan`, SHA-256
`a4fe4cc6177b543dadd50312bcd5dc5258106ad50027c8303732de81294e087b`, recorded
in
[`2026-12-24-taisan-selector-integration/toolchain.txt`](2026-12-24-taisan-selector-integration/toolchain.txt));
it is therefore marked **upstream-unverifiable** and is not attributed as
verified against an upstream Taisan commit. On 2026-12-24 the selector
protocol pin was refreshed to real upstream Taisan main
`482ce118eccfb17b48d9b8c754fac2d00c8468f0`, which defines the optional
`additional_verification_argv` (#855) and `verification_writable_paths`
(#672) request/task members and their mandatory echo rule:

- `docs/selector-protocol.md` sha256
  `22f1f924a98539fa87afc3b2031ef4321d37c690659042ed8bdad2706e4d1aa2`
- `docs/selector-protocol.schema.json` sha256
  `aaffbbb820f338ee0faff9bfebeeba10ee4057fd14da595febec33996919415f`,
  vendored byte-identically as
  `schemas/taisan.selector-protocol.v1.schema.json`

`lib/dan/taisan/wire.rb` now accepts the two optional request members,
enforces Taisan's byte/cross-field/grammar rules fail-closed, echoes them
verbatim into `task` only when declared non-empty, and includes them in the
`proposal-v1` payload only when non-empty (mirroring Taisan
`semantic_payload`). Requests without the optional members keep the exact
previous response bytes and proposal keys. New golden fixtures
`test/fixtures/taisan/request-optional.json` and
`success-response-optional.json` pin the optional-member key
`175e060222e3178a4e8710b7d760e155f80da62e4043017f2d6150b5f87318aa`.

Verification commands (run from the Dan checkout root on this branch):

```sh
# Required syntax and full suites on both matrix series
$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/rake syntax
RUBY_MCP_LIB=$HOME/.local/src/ruby-mcp-aa67105/lib \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'
RUBY_MCP_LIB=$HOME/.local/src/ruby-mcp-aa67105/lib \
  $HOME/.local/share/mise/installs/ruby/3.4.13/bin/ruby -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'

# Oracle CRuby 4.0.10 with frozen string literals
RUBY_MCP_LIB=$HOME/.local/src/ruby-mcp-aa67105/lib \
  RUBYOPT=--enable-frozen-string-literal \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby -Ilib -Itest \
  -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'
```

Observed results:

| Check | Expected | Actual | Result |
| --- | --- | --- | --- |
| Syntax check all shipped Ruby files | all `ruby -c` clean | all clean | PASS |
| Full suite CRuby 4.0.10 | 0 failures/errors | 633 runs, 10505 assertions, 0 failures, 0 errors, 7 skips | PASS |
| Full suite CRuby 3.4.13 | 0 failures/errors | 633 runs, 10505 assertions, 0 failures, 0 errors, 7 skips | PASS |
| Oracle CRuby 4.0.10 frozen string literal | 0 failures/errors | 633 runs, 10505 assertions, 0 failures, 0 errors, 7 skips | PASS |
| Optional-members wire/selector tests | golden optional fixture, echo, key vectors, byte bounds, grammar, validation-order precedence, bounded errors | all pass | PASS (inside full suites) |

The 7 skips remain the optional live `test/test_taisan_integration.rb` leg
(`TAISAN_BIN` unset). That live launcher/admission integration was not re-run
against `482ce118`; the earlier integration evidence remains
upstream-unverifiable because it came from the local-only `f09179d1`
commit/binary identified under Reproduction.
