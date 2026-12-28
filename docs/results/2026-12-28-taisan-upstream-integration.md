# Result: Taisan end-to-end integration against reproducible upstream revisions (issue #59)

Status: **PASS on every executed integration leg against GitHub-verifiable
Taisan revisions `482ce118` (the formal protocol pin) and current main
`3d32c17c`**: `482ce118` ran on CRuby 4.0.10, CRuby 3.4.13, the
frozen-string oracle and the released native `dan-selector` artifact (macOS
arm64, SHA256
`90c196c4d4d838f39cd77195dbd5b3da858d387f72d9799c496a831c0d17671d`, matching
`docs/pins/native-artifacts.json`), while `3d32c17c` ran on CRuby 4.0.10 and
the released native `dan-selector` artifact, launched by Taisan in each
case.
The protocol pin stays at `482ce118` because both Taisan revisions carry
byte-identical protocol documents and schema (and current main passes the
same live integration scenarios). Linux x86-64 native launcher integration is
NOT RUN; all production Taisan services and Work Stores were untouched.

Issue: #59 — Verify end-to-end taisan integration against a reproducible
upstream revision. Contract:
[docs/taisan-selector-v1.md](../taisan-selector-v1.md),
[docs/taisan-wire-mapping-v1.md](../taisan-wire-mapping-v1.md), protocol pin
[docs/pins/taisan-selector-protocol.json](../pins/taisan-selector-protocol.json).
Executed evidence logs and environment:
[`2026-12-28-taisan-upstream-integration/`](2026-12-28-taisan-upstream-integration/).

## Reproduction

- Date: 2026-12-28 (UTC).
- Host: macOS 26.7.1 (25G241), Darwin 25.6.0 arm64, Apple arm64.
- Dan source: `issue-59-agent` branch from `origin/main`
  `1ed57235ba8cfc96e1311b319fc1bdecd3dd00d9`; the tested tree is that base
  plus this evidence commit's test/docs changes only (`lib/`, `exe/`,
  `schemas/` unchanged).
- Taisan revisions (both present in `ttbc-dev/taisan` on GitHub, fetched by
  exact commit and checked out in detached worktrees):
  - formal protocol pin: `482ce118eccfb17b48d9b8c754fac2d00c8468f0`
    (`Merge pull request #861 from ttbc-dev/issue-860-agent`,
    2026-12-23T22:49:52Z);
  - current main at capture: `3d32c17c0597cb793b62feb6ad00cbbe90bdee83`
    (`Merge pull request #898 from ttbc-dev/issue-892-agent`,
    2026-12-27T23:58:03Z).
- Taisan binaries rebuilt from those exact commits with the repository's
  pinned lockfile (`cargo 1.99.1 (5f94df478 2026-08-27)`,
  `rustc 1.99.1 (58cf8f9c3 2026-10-13)`):
  - `taisan-482ce118`: SHA256
    `cb46a0904ca9a18d8c374b0d33a1a2a15bec8b0a2fa2c1347c23f19983eade7b`;
  - `taisan-3d32c17c`: SHA256
    `498f400ab9347547cad6665c397fb5817f1dfeb9f40b228f6222f9502f4fb29e`.
- Native `dan-selector` (macOS arm64): compiled with pinned Spinel
  `2026.11.29` / `355f03cb` (`spinel` binary SHA256
  `884c46a6787b59e5c56ce474105773bf9169c79e0113cf3ce01afb1c2a4fcb0c`) using
  the same `compile_one` invocation and frozen sibling `schemas/` layout as
  `experiments/native-artifacts/build_artifacts.sh`, from a clean checkout of
  the unchanged compiled inputs at the same path as the issue #21 release
  build (`/Users/shin/.herdr/worktrees/dan/issue-21-agent`; source manifest
  digest `37206a0a7ce5bc4623f84f8d977a2c9b81906ec83ecf5cf774db6cf55a64c787`).
  Reproduced binary SHA256
  `90c196c4d4d838f39cd77195dbd5b3da858d387f72d9799c496a831c0d17671d` matches
  the recorded release pin exactly.
- CRuby matrix: `ruby 4.0.10 (2026-11-19 revision a704b7cd95) +PRISM
  [arm64-darwin25]`, `ruby 3.4.13 (2026-11-19 revision 48857d6f2e) +PRISM
  [arm64-darwin25]`, oracle = 4.0.10 + `RUBYOPT=--enable-frozen-string-literal`.
- Controlled inputs: `test/fixtures/taisan/{snapshot,policy-revision,request}.json`;
  every Taisan database/config/state/sidecar lived in a fresh temporary
  directory. No production Taisan install, service or Work Store was read or
  written.
- Exact toolchain/environment: environment.txt in the evidence directory;
  protocol comparison: protocol-pin-compat.txt.

Exact commands (run from the Dan checkout root):

```sh
# Obtain and build the two GitHub-verifiable Taisan revisions
git -C /tmp/taisan fetch origin \
  482ce118eccfb17b48d9b8c754fac2d00c8468f0 --depth=1
git -C /tmp/taisan worktree add --detach \
  /tmp/taisan-verify-482ce118 482ce118eccfb17b48d9b8c754fac2d00c8468f0
git -C /tmp/taisan fetch origin \
  3d32c17c0597cb793b62feb6ad00cbbe90bdee83 --depth=1
git -C /tmp/taisan worktree add --detach \
  /tmp/taisan-verify-3d32c17c 3d32c17c0597cb793b62feb6ad00cbbe90bdee83

cd /tmp/taisan-verify-482ce118
CARGO_TARGET_DIR=/tmp/taisan-issue59-target \
  cargo build --locked -p workloop-cli --bin taisan
cp /tmp/taisan-issue59-target/debug/taisan \
  /tmp/taisan-issue59-bin/taisan-482ce118

cd /tmp/taisan-verify-3d32c17c
CARGO_TARGET_DIR=/tmp/taisan-issue59-target-3d \
  cargo build --locked -p workloop-cli --bin taisan
cp /tmp/taisan-issue59-target-3d/debug/taisan \
  /tmp/taisan-issue59-bin/taisan-3d32c17c

# Verify protocol pin compatibility (docs + schema hashes)
git -C /tmp/taisan-verify-482ce118 show HEAD:docs/selector-protocol.md | shasum -a 256
git -C /tmp/taisan-verify-482ce118 show HEAD:docs/selector-protocol.schema.json | shasum -a 256
git -C /tmp/taisan-verify-3d32c17c show HEAD:docs/selector-protocol.md | shasum -a 256
git -C /tmp/taisan-verify-3d32c17c show HEAD:docs/selector-protocol.schema.json | shasum -a 256

# Build the released native dan-selector (same compile_one argv as build_artifacts.sh)
/Users/shin/.local/spinel-2026.11.29/bin/spinel \
  /Users/shin/.herdr/worktrees/dan/issue-21-agent/exe/dan-selector \
  -I/Users/shin/.herdr/worktrees/dan/issue-21-agent/lib \
  -o /tmp/dan-issue59-native-macos/dan-selector
mkdir -p /tmp/dan-issue59-native-macos/schemas
cp schemas/*.json /tmp/dan-issue59-native-macos/schemas/
shasum -a 256 /tmp/dan-issue59-native-macos/dan-selector

# Integration legs (TAISAN_BIN built from the exact revision; default CRuby selector)
TAISAN_BIN=/tmp/taisan-issue59-bin/taisan-482ce118 \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby \
  -Ilib -Itest test/test_taisan_integration.rb -v
TAISAN_BIN=/tmp/taisan-issue59-bin/taisan-482ce118 \
  $HOME/.local/share/mise/installs/ruby/3.4.13/bin/ruby \
  -Ilib -Itest test/test_taisan_integration.rb -v
TAISAN_BIN=/tmp/taisan-issue59-bin/taisan-482ce118 \
  RUBYOPT=--enable-frozen-string-literal \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby \
  -Ilib -Itest test/test_taisan_integration.rb -v
TAISAN_BIN=/tmp/taisan-issue59-bin/taisan-3d32c17c \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby \
  -Ilib -Itest test/test_taisan_integration.rb -v

# Integration legs with the released native dan-selector artifact
TAISAN_BIN=/tmp/taisan-issue59-bin/taisan-482ce118 \
  DAN_SELECTOR_BIN=/tmp/dan-issue59-native-macos/dan-selector \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby \
  -Ilib -Itest test/test_taisan_integration.rb -v
TAISAN_BIN=/tmp/taisan-issue59-bin/taisan-3d32c17c \
  DAN_SELECTOR_BIN=/tmp/dan-issue59-native-macos/dan-selector \
  $HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby \
  -Ilib -Itest test/test_taisan_integration.rb -v

# Full suites and syntax check after the test/docs updates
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
/Users/shin/.local/share/mise/installs/ruby/4.0.10/bin/ruby -S rake syntax
```

## Protocol compatibility and pin decision

`482ce118` is obtainable from GitHub (`gh api
repos/ttbc-dev/taisan/commits/482ce118eccfb17b48d9b8c754fac2d00c8468f0`)
and matches the configured pin. Current Taisan main `3d32c17c` is 166 commits
ahead and carries the same protocol document and schema byte-for-byte:

| File | `482ce118` | `3d32c17c` (current main) | Dan vendored/pin |
| --- | --- | --- | --- |
| `docs/selector-protocol.md` | `22f1f924a98539fa87afc3b2031ef4321d37c690659042ed8bdad2706e4d1aa2` | identical | `22f1f924…` in pin |
| `docs/selector-protocol.schema.json` | `aaffbbb820f338ee0faff9bfebeeba10ee4057fd14da595febec33996919415f` | identical | vendored byte-identically |

Because both revisions are protocol-identical and both pass every live
scenario, **no protocol pin change is needed or made**; the pin remains
`482ce118` and `docs/pins/taisan-selector-protocol.json`'s commit/files are
unchanged. The historical `docs/results/2026-12-24-taisan-selector-integration.md`
(`f09179d1`, upstream-unverifiable) remains as history; this run supplies the
reproducible upstream evidence.

## Integration test update for upstream launcher semantics

Running the 482ce118 binary exposed that the old ownership-race assertion
(expected `rejected`/`ineligible` with a persisted `command_id`) reflected the
local-only `f09179d1` behavior, not the pinned protocol. Taisan
`docs/selector-protocol.md` (pinned at 482ce118) specifies that a live
issue-claim conflict over a newly acquired source is a transient condition
refusal: the decision is not persisted, the candidate is
`capacity_deferred` with `status_reason` `ineligible`, no `command_id` and no
new Work. The test now asserts that upstream behavior. The test also accepts
`DAN_SELECTOR_BIN` to invoke a built native selector executable instead of
`RbConfig.ruby exe/dan-selector`; default CRuby behavior is unchanged.

`test/test_taisan_integration.rb` is part of the issue #20 source-manifest
input set. Its issue #59 update is test-only: captured compiled inputs
(`lib/`, `exe/`, `schemas/`), artifact hashes and the pinned Spinel version
are unchanged. The historical native-artifact evidence
(`source-manifest.txt`/`.sha256`, target/leg copies, leg logs and
`docs/pins/native-artifacts.json`) is therefore left bound to the actual
built tree at `6ee8e13` (`37206a0a7ce5bc4623f84f8d977a2c9b81906ec83ecf5cf774db6cf55a64c787`,
with the then-current test source digest `e7581e04...`); it was not
post-hoc rewritten to a later tree digest that did not exist at the declared
`source_commit`/`source_dirty=0`. The provenance test validates the
committed manifest against the git tree at the recorded source commit. The
native `dan-selector` binary rebuilt for this run is byte-identical (SHA256
`90c196c4d4d838f39cd77195dbd5b3da858d387f72d9799c496a831c0d17671d`) to the
recorded release artifact.

## Observed results

| Check | Expected | Actual | Result | Evidence |
| --- | --- | --- | --- | --- |
| Reproducible Taisan revision | GitHub-verifiable commit matching protocol pin | `482ce118` found on GitHub and built; current main `3d32c17c` built too | PASS | environment.txt, protocol-pin-compat.txt |
| Protocol compatibility with current main | current main docs/schema compatible with Dan pin | both docs and schema SHA256 identical to pin and vendored schema; no mismatch blocker | PASS | protocol-pin-compat.txt |
| Normal candidate selection + source/task/order mapping | 2 accepted singleton candidates in rank order with golden proposal keys, task fields and specs | exactly `a49da6…`, `4fc32c…` accepted, intents/constraints/argv/sources matched | PASS | integration logs (`test_valid_intake_maps_sources_tasks_order_and_sidecar`) |
| Dedup on re-observation with changed revision | owned sources excluded by launcher; zero new Work and no duplicate specs; sidecar retains changed snapshot + exclusions | zero candidates, Work count stayed 2, original spec preserved, exclusions both owned issues, snapshot `rev-2001` | PASS | integration logs (same test) |
| Sidecar correlation | mode 0600 canonical single-line `dan.selection-record/v1`, verified digest, candidates/exclusions and `intake-req-…` request id correlated | all matched on both intakes | PASS | integration logs (same test) |
| Malformed selector response | one bounded failed run (`malformed_response`), zero Work | `state=failed`, `detail_code=malformed_response`, zero Work | PASS | integration logs (`test_malformed_response_admits_zero_work`) |
| Wrong proposal key response | whole-response `contract_proposal_key` failure, zero Work | matched, zero Work | PASS | integration logs (`test_wrong_proposal_key_response_admits_zero_work`) |
| Launcher monotonic timeout | terminate selector process group near 1 s, `exchange_deadline`, zero Work, child pid gone | ~1.1–1.2 s, `exchange_deadline`, both pids ESRCH, zero Work | PASS | integration logs (`test_launcher_monotonic_timeout_admits_zero_work`) |
| Dan failure responses through launcher | policy mismatch `adapter_invalid_request`; incomplete coverage `adapter_source_unavailable`; zero Work each | both mapped as expected, zero Work | PASS | integration logs (`test_dan_failure_responses_admit_zero_work`) |
| Expired deadline wire response | exit 0, empty stderr, one canonical line, `deadline_exceeded`, safe request id | matched (`req-001`) | PASS | integration logs (`test_expired_deadline_is_bounded_wire_rejection`) |
| Ownership race while validation in flight | earlier inner claim wins; outer candidates transiently deferred, no persisted command, no new Work | both outer candidates `capacity_deferred` / `ineligible`, `command_id=nil`, only 2 inner Works/specs | PASS | integration logs (`test_ownership_race_rejects_candidates_with_zero_new_work`) |
| CRuby 4.0.10 @ `482ce118` | 7 runs, 0 failures/errors/skips | 7 runs, 133 assertions, 0 failures, 0 errors, 0 skips | PASS | [integration-upstream-482ce118-cruby-4.0.10.log](2026-12-28-taisan-upstream-integration/integration-upstream-482ce118-cruby-4.0.10.log) |
| CRuby 3.4.13 @ `482ce118` | same | 7 runs, 133 assertions, 0 failures, 0 errors, 0 skips | PASS | [integration-upstream-482ce118-cruby-3.4.13.log](2026-12-28-taisan-upstream-integration/integration-upstream-482ce118-cruby-3.4.13.log) |
| Oracle 4.0.10 frozen @ `482ce118` | same | 7 runs, 133 assertions, 0 failures, 0 errors, 0 skips | PASS | [integration-upstream-482ce118-cruby-4.0.10-frozen-oracle.log](2026-12-28-taisan-upstream-integration/integration-upstream-482ce118-cruby-4.0.10-frozen-oracle.log) |
| CRuby 4.0.10 @ current main `3d32c17c` | same | 7 runs, 133 assertions, 0 failures, 0 errors, 0 skips | PASS | [integration-upstream-3d32c17c-cruby-4.0.10.log](2026-12-28-taisan-upstream-integration/integration-upstream-3d32c17c-cruby-4.0.10.log) |
| Native `dan-selector` (released macOS hash) @ `482ce118` | same scenarios with native selector executable | 7 runs, 133 assertions, 0 failures, 0 errors, 0 skips | PASS | [native-dan-selector-90c196-integration-upstream-482ce118.log](2026-12-28-taisan-upstream-integration/native-dan-selector-90c196-integration-upstream-482ce118.log) |
| Native `dan-selector` (released macOS hash) @ `3d32c17c` | same | 7 runs, 133 assertions, 0 failures, 0 errors, 0 skips | PASS | [native-dan-selector-90c196-integration-upstream-3d32c17c.log](2026-12-28-taisan-upstream-integration/native-dan-selector-90c196-integration-upstream-3d32c17c.log) |
| Full suite CRuby 4.0.10 + pinned ruby-mcp | 0 failures/errors | 700 runs, 11582 assertions, 0 failures, 0 errors, 7 skips (optional Taisan integration without `TAISAN_BIN`) | PASS | [full-suite-cruby-4.0.10.log](2026-12-28-taisan-upstream-integration/full-suite-cruby-4.0.10.log) |
| Full suite CRuby 3.4.13 + pinned ruby-mcp | 0 failures/errors | 700 runs, 11582 assertions, 0 failures, 0 errors, 7 skips | PASS | [full-suite-cruby-3.4.13.log](2026-12-28-taisan-upstream-integration/full-suite-cruby-3.4.13.log) |
| Full suite CRuby 4.0.10 frozen oracle + pinned ruby-mcp | 0 failures/errors | 700 runs, 11582 assertions, 0 failures, 0 errors, 7 skips | PASS | [full-suite-cruby-4.0.10-frozen-oracle.log](2026-12-28-taisan-upstream-integration/full-suite-cruby-4.0.10-frozen-oracle.log) |
| Syntax check (`rake syntax` scope) | all files clean | Syntax OK; exit 0 | PASS | [syntax-check.log](2026-12-28-taisan-upstream-integration/syntax-check.log) |

All seven scenarios covered normal selection, dedup/re-observation, sidecar
correlation, malformed/wrong-key/failure responses, launcher monotonic
timeout, expired-deadline wire rejection and the ownership race on every
executed leg.

## NOT RUN

- **Linux x86-64 native `dan-selector` launcher integration**: NOT RUN — the
  pinned Linux artifact hash remains bound in `docs/pins/native-artifacts.json`
  and its wire/sidecar bytes were verified in issue #20, but this issue's live
  Taisan launcher run used the reproduced macOS arm64 released artifact hash
  only.
- **CI execution of the optional Taisan integration leg**: `taisan` is not
  installed in CI, so `test/test_taisan_integration.rb` still skips explicitly
  when `TAISAN_BIN` is unset; the executed evidence above is manual pinned
  evidence.
- **Scheduler/run-loop dispatch and Worker execution of admitted Work**: not
  exercised; intake verified admission and queued Work only.
- **Live GitHub source-read through the selector**: controlled snapshot
  fixture used; GitHub observation is verified separately in
  [docs/results/2026-12-22-github-source-smoke.md](2026-12-22-github-source-smoke.md).
- **Production Taisan / existing Work Store**: intentionally untouched (no
  reads or writes).
