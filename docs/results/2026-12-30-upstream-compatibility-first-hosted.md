# Result: first GitHub-hosted runs of the upstream compatibility workflow (issue #90)

Status: **classified FAIL on the first main runs (root cause fixed and
regression-tested), then PASS for the stable advisory lane on both supported
targets.** The first real GitHub-hosted executions of
`.github/workflows/upstream-compatibility.yml` exposed a pinned `setup-ruby`
SHA in the advisory workflow that resolved `ruby-version: 4.1.0` to
`4.1.0-preview2`. After aligning it with the required CI pin, run `52701972895`
passed `linux-x86_64` and `macos-arm64` for Spinel stable `2026.12.22.1`.

Issue: #90 — Verify first GitHub-hosted execution of upstream-compatibility
workflow.
Workflow: [.github/workflows/upstream-compatibility.yml](../../.github/workflows/upstream-compatibility.yml)
(merged in #89 at `8edf0e9`).
State: [docs/pins/upstream-compatibility.json](../pins/upstream-compatibility.json).
No committed pin, release artifact, tag or v0.1.1 content was changed.

## Observed hosted runs (main `8edf0e9`, first execution)

| Run | Trigger | Discovery | Dedup | Platform jobs | Optional MCP |
| --- | --- | --- | --- | --- | --- |
| [52697653503](https://github.com/ttbc-dev/dan/actions/runs/52697653503) | `track=stable`, `upstream_ref=main` (invalid branch ref) | FAIL exit 2 (`usage error: invalid upstream_ref: expected upstream dated release tag (YYYY.MM.DD[.N])`) | not evaluated | **skipped** (not run) | PASS |
| [52697645586](https://github.com/ttbc-dev/dan/actions/runs/52697645586) | `track=master` | `master` resolved to `d13fe3235815a2ea585feebd794f19e32cbbbef2` | not-applicable (`VERIFY`) | both FAIL at `run-cruby` (exit 69) | PASS |
| [52697823288](https://github.com/ttbc-dev/dan/actions/runs/52697823288) | `track=stable` (latest release) | tag `2026.12.22.1`, commit `955e161b4b8b7ddd0b366c81505caae6a6588631`, published `2026-12-23T00:51:52Z` | `missing` => `VERIFY-NO-EVIDENCE` (both targets) | both FAIL at `run-cruby` (exit 69) | PASS |

Observed platform outcomes from the retained artifacts:

- `52697645586` master: `macos-arm64` FAIL (outcome finished
  `2026-12-30T07:09:04Z`, compiler binary SHA256
  `c6e6847fd51c75be51042115997e5ae3ada747ed1bea7eff6e651fedafddf047`) and
  `linux-x86_64` FAIL (finished `2026-12-30T07:18:50Z`, compiler binary SHA256
  `f73bacd4a3c3e6dfd845fdb13cdcbf2d9e1c42470e3faf82eba41dfdbb109c18`).
- `52697823288` stable: `macos-arm64` FAIL (finished
  `2026-12-30T06:59:23Z`, compiler binary SHA256
  `4206446033d1caa1a9602e779055b850a5cbf138e609cdad7a3b993225211773`) and
  `linux-x86_64` FAIL (finished `2026-12-30T06:59:04Z`, compiler binary SHA256
  `dce14296e48f7cfbf1bf7f38948b4cac3d02a5474e48138056a1f694e040f6db`).
- Both failures: `failure.json` `class=dan-or-tooling-defect`,
  `cause=cruby-contract-or-oracle-failure`, `stage=run-cruby`, `exit_code=69`,
  `counts_as_new_pass=false`. Every `run-cruby.log` contained:

  ```text
  unpinned ruby for oracle: 'ruby 4.1.0preview2 (2026-12-08 master 30054fe83a) +PRISM [...] RUBYOPT=--enable-frozen-string-literal' (expected ruby 4.1.0)
  ```

## Root cause and fix

`.github/workflows/upstream-compatibility.yml` pinned
`ruby/setup-ruby@d04e0ade5751d863a3a446549819cebffb0a6973` (`# v1`, commit
`Add ruby-4.1.0-preview2`, 2026-12-08). That action build predates the
`ruby/ruby-builder` `ruby-4.1.0` release (2026-12-25), so `ruby-version: 4.1.0`
resolved to `4.1.0-preview2`. The lane's oracle guard correctly rejected the
unpinned runtime before running the CRuby/native legs.

Required CI (`.github/workflows/ci.yml`) already pins
`ruby/setup-ruby@34b365e1e32b15356c6b9ac5c747c8bcfc9ffd5b` (`# v1.353.0`,
2026-12-26), which resolves `4.1.0` to
`ruby 4.1.0 (2026-12-25 revision 149c31e378)`. Commit
`28534d0602285aa6ed21b18f57ea18fcf2bca63b` bumps both `setup-ruby` steps in
the advisory workflow (platform and optional MCP jobs) to the same SHA and adds
`test_setup_ruby_pin_matches_required_ci_pin` to prevent future drift.

## Post-fix hosted verification (branch `issue-90-agent`, commit `28534d0`)

| Run | Trigger | Discovery | Dedup | `linux-x86_64` | `macos-arm64` | Optional MCP |
| --- | --- | --- | --- | --- | --- | --- |
| [52701972895](https://github.com/ttbc-dev/dan/actions/runs/52701972895) | `track=stable` | tag `2026.12.22.1`, commit `955e161b4b8b7ddd0b366c81505caae6a6588631` | `missing` => `VERIFY-NO-EVIDENCE` | **PASS** (`2026-12-30T07:35:06Z`) | **PASS** (`2026-12-30T07:58:15Z`, after queued-job cancellation and rerun) | PASS |
| [52701981465](https://github.com/ttbc-dev/dan/actions/runs/52701981465) | `track=master` | `master` resolved to `d13fe3235815a2ea585feebd794f19e32cbbbef2` | not-applicable (`VERIFY`) | **PASS** (`2026-12-30T07:51:37Z`) | cancelled while queued; rerun had not completed when this record was written | PASS |

Stable PASS details (`52701972895`, Dan commit `28534d0`, tree
`a40f807fe17d29359d7b89fb6e885e7962cc197a`, toolchain SHA256
`b2694a5c0dbcc9ecff23adb11e3e80a41bf62f18ea058e00b71e9aabf5af5729`):

- Compiler version `spinel unreleased (955e161b)`; binary SHA256
  `dce14296e48f7cfbf1bf7f38948b4cac3d02a5474e48138056a1f694e040f6db`
  (linux-x86_64, gcc 13.3.0) and
  `4206446033d1caa1a9602e779055b850a5cbf138e609cdad7a3b993225211773`
  (macos-arm64, Apple clang 17.0.0). Dependencies `prism_version=1.9.0`,
  `rbs_version=4.0.1`.
- Both targets recorded `oracle=4.1.0 --enable-frozen-string-literal`,
  `oracle_ruby_version=ruby 4.1.0 (2026-12-25 revision 149c31e378)`,
  `supported_cruby_matrix=["3.4.13","4.0.10","4.1.0"]`,
  `result=PASS`, `counts_as_new_pass=true`, `native_mcp=NOT RUN`, and notes
  that CRuby oracle and native artifacts passed clean-runtime parity.
- `macos-arm64 (stable)` was cancelled while queued on attempt 1 (no runner
  assigned); `gh run rerun 52701972895 --failed` completed it PASS. The same
  queue cancellation affected the branch master `macos-arm64` job and both
  main-run queues; it is independent of the workflow logic.

The two retained PASS tuples are recorded in
[docs/pins/upstream-compatibility.json](../pins/upstream-compatibility.json).
Master remains `PARTIAL` in state: only `linux-x86_64` PASS is retained at the
time of writing (`master` HEAD `d13fe3235815a2ea585feebd794f19e32cbbbef2`,
compiler binary SHA256
`f73bacd4a3c3e6dfd845fdb13cdcbf2d9e1c42470e3faf82eba41dfdbb109c18`,
`prism_version=1.9.0`, `rbs_version=4.3.0`). No full-lane PASS or continuous
compatibility is claimed for the master lane, and no pin promotion is
performed.

## Dedup and evidence-state checks

- Live `missing` => `VERIFY-NO-EVIDENCE` observed in `52697823288` and
  `52701972895`; `counts_as_new_pass` is `false` at dedup time until the lane
  outcome is written.
- The fresh exact PASS tuple recorded in the updated state (Dan commit
  `28534d0`) evaluates locally to `action=skip`, `state=current`,
  `display_state=SKIPPED-CURRENT-EVIDENCE`, `counts_as_new_pass=false` for both
  targets; `--now` beyond 14 days yields `VERIFY-STALE`; `--force` yields
  `FORCED-RERUN`. This skip only applies when that exact tuple is re-run: after
  merge, main commits have a different `dan_commit`/`dan_tree`, so stable runs
  conservatively verify until reviewed evidence for the new tuple exists.
- `test_dedup_skips_only_fresh_exact_pass_tuple_and_marks_stale` covers
  fresh/stale/forced/manual/master/tuple-field changes, `last_failed`, missing
  state file, malformed timestamps, malformed tuples and future timestamps
  (all non-fresh/malformed cases require verification, never skip).
- A skipped run is never recorded as a new PASS.

## Artifact inspection

Downloaded and inspected artifacts from runs `52697653503`, `52697645586`,
`52697823288`, `52701972895`, and `52701981465` (494 files, largest file
26,526 bytes, total about 727 KiB):

- **Bounds/retention**: every log is bounded to 128 KiB by `sanitize-log`;
  evidence directories are bounded per file and total; all upload steps use
  `retention-days: 14`. Discovery-failure artifact
  `upstream-compat-discovery-failure-52697653503-1` contains `status.txt`
  (`result=FAIL`, `failure_class=upstream-discovery-failure`,
  `fallback_to_pinned=false`) and the bounded sanitized
  `discovery-error.log`.
- **Sanitization**: scanning all downloaded files for GitHub token patterns,
  `github_pat_*`, authorization headers and token/secret assignments found
  zero matches. The workflow uses read-only permissions, no `secrets.*`, and
  passes the ephemeral `github.token` on stdin only.
- **Provenance metadata**: `metadata.json`, `outcome.json`, `discovery.json`,
  `dedup.json`, `spinel-build-info.json` and `legs/` outputs contain Dan
  commit/tree, toolchain SHA256, upstream/compiler source SHA and tag,
  compiler version and binary SHA256, `built_at`, `prism_version`,
  `rbs_version`, C compiler, build-host/oracle Ruby versions, supported CRuby
  matrix and oracle, OS/architecture/uname, started/recorded/finished
  timestamps, run URL, and `native_mcp: NOT RUN`.
- **Job summaries**: each platform job summary renders the outcome block with
  `Native MCP: NOT RUN`; failed lanes include the failure class and summary.

## Surface boundaries (reported separately)

- **Native MCP**: `NOT RUN` in every outcome, metadata and summary.
- **Optional MCP (CRuby)**: PASS in every run against the committed
  `ruby-mcp` pin `aa67105321418a8180ac6aa0b7017a6b92cb3c18`; this is not
  native Spinel proof.
- **Taisan**: live launcher/admission is **NOT RUN**; only the deterministic
  local fixture contract inside the CRuby/native parity legs is exercised.

## Verification

- Hosted runs: `52697653503`, `52697645586`, `52697823288` (first main runs),
  `52701972895` (stable PASS), `52701981465` (master `linux-x86_64` PASS).
- Local checks: `test/test_upstream_compatibility.rb` (14 runs, 553 assertions,
  0 failures), full suite `rake test` (746 runs, 13302 assertions, 0 failures,
  0 errors, 7 optional Taisan skips) and the `dedup` CLI evaluations above.
