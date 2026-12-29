# Continuous Spinel upstream compatibility verification

Status: **maintenance infrastructure (issue #78), advisory only**. The
committed Spinel pin in [toolchain.json](../toolchain.json) remains the only
verified baseline for releases; upstream results never replace it, modify it,
or authorize a release. This lane detects upcoming Spinel regressions early
and collects evidence for controlled pin promotion. Coordinate compiler
findings with [ruby-mcp#105](https://github.com/ttbc-dev/ruby-mcp/issues/105)
where the same upstream change is involved.

`docs/upstream-compatibility.md` is the operating document for
`.github/workflows/spinel-upstream.yml` and
[experiments/spinel-upstream/](../experiments/spinel-upstream/README.md).

## Verification tracks

| Track | Dan source | Spinel compiler | Cadence / trigger | Gate |
| --- | --- | --- | --- | --- |
| Pinned (existing) | `main` / release candidate | exact committed pin in `toolchain.json` | existing required CI and release checks, unchanged | mandatory |
| Upstream master | resolved Dan `main` commit | latest `matz/spinel` `master` resolved once to a full 40-hex SHA | daily schedule (`17 4 * * *` UTC) + `workflow_dispatch` | advisory |
| Upstream stable release | resolved Dan `main` commit | latest non-draft/non-prerelease `matz/spinel` release tag resolved to a full 40-hex SHA | weekly schedule (`43 5 * * 1` UTC, Monday) + `workflow_dispatch` | advisory; exact-tuple dedupe |
| Manual published-tag probe | latest published non-draft/non-prerelease Dan tag (`dan_ref=latest-release`) | explicitly selected upstream SHA/tag (`upstream_ref`) | authorized `workflow_dispatch` only | advisory |

The daily/weekly workflow is scheduled and manually dispatchable only. It has
no `push` or `pull_request` trigger. A manual dispatch accepts:

- `track`: `master` or `stable`;
- `upstream_ref`: optional safe upstream tag/branch or full commit SHA; a full
  SHA is verified to resolve exactly; **required** for `dan_ref=latest-release`;
- `dan_ref`: Dan source ref/SHA (default `main`) or `latest-release` to probe
  the latest published Dan tag against the selected upstream revision;
- `force`: force stable re-verification even when fresh exact-tuple evidence
  exists;
- `confirm_pinned_baseline`: also run the pinned-source baseline confirmation
  job.

Inputs are validated against a strict character set; unsafe refs and invalid
combinations (for example `latest-release` without `upstream_ref`, or outside
`workflow_dispatch`) fail as `invalid_input` before any checkout or build.

The workflow uses one concurrency group per track with
`cancel-in-progress: false`, so duplicate scheduled/manual runs do not overlap;
a second run waits and never builds concurrently against the same lane.

## Runners, targets and isolation

- Standard GitHub-hosted `ubuntu-24.04` (Linux x86-64) and `macos-15`
  (macOS arm64) runners only. Every job asserts the actual `uname -s` / `-m`
  against the documented target (`Linux`/`x86_64`, `Darwin`/`arm64`) instead of
  trusting the runner label.
- Targets match Dan's documented native distribution ABI baseline:
  `linux-x86_64` (Ubuntu 24.04 glibc + system OpenSSL 3) and `macos-arm64`
  (system libSystem + Homebrew `openssl@3` pair). The existing matrix dynamic
  library allowlist still enforces the exact approved libraries; a missing
  host OpenSSL pair is a runner/host-dependency failure, never a PASS.
- Scheduled/authorized manual triggers only; ephemeral hosted runners;
  explicit read-only permissions (`contents: read`, `actions: read`); no
  repository/environment secrets, no deployment/release credentials and no
  write token. The automatic read-only `github.token` is used only for GitHub
  API discovery and bounded prior-artifact lookup; checkouts set
  `persist-credentials: false`.
- All actions are pinned to full commit SHAs. Upstream source and generated
  artifacts are treated as untrusted input: they are built in scratch
  directories, get explicit experimental provenance, and are uploaded only to
  this workflow's evidence artifacts. They are never written to release
  caches, committed, merged, tagged, published, or promoted to a release.
- The deterministic lane runs entirely offline: no live GitHub observation,
  no live Taisan launcher and no production mutation. `--offline` records the
  live GitHub check as **NOT RUN** instead of claiming a live-service PASS.
- Job timeouts: discovery 15 min, each native target 50 min, CRuby legs 20 min,
  MCP 20 min, Taisan 20 min, comparison 15 min, report 15 min, pinned
  baseline confirmation 50 min. Internal commands are additionally bounded
  (`run_bounded` / command timeouts) and all child-process waits are bounded in
  the existing matrix harness.

## Resolution and recorded provenance

The `discover` job resolves both revisions once per run; downstream platform
jobs check out only the resolved immutable full commit SHAs.

- Upstream `master` resolves `repos/matz/spinel/commits/master`; stable
  discovery lists releases and takes the newest non-draft/non-prerelease entry,
  then resolves its tag to a full commit. Manual `upstream_ref` resolves a full
  SHA exactly or a safe tag/branch to its full SHA.
- Dan `main`/explicit ref resolves to a full commit; `latest-release`
  resolves the latest published non-draft/non-prerelease Dan release tag to its
  full commit.
- The resolution artifact records: track, requested inputs, event,
  resolution timestamp, Dan repository/source/ref/release tag/commit/tree SHA,
  Spinel repository/kind/ref/release tag/released at/HTML URL/commit/tree SHA,
  and the supported CRuby contract (development version, compatibility matrix,
  oracle version/flags, leg names).
- Discovery failures write a failed resolution document with
  `failure_class: infrastructure_discovery` (or `invalid_input`) and
  `fallback_to_pinned: false`, exit non-zero, and skip all build/verification
  jobs. **There is no fallback to the committed pin on discovery failure.**
- Each native evidence document records: Dan commit/tree, Spinel
  commit/tree/tag/kind, compiler `--version`, compiler binary SHA256, exact
  dependency versions/vendor tree digests (`prism`, `rbs`, Spinel
  Makefile/common.mk hashes), build-host C compiler, OS/arch/runner label, OS
  version, build-host Ruby path/version/hash, oracle Ruby version/flags, CRuby
  matrix, OpenSSL CLI, tooling commit/tree and harness hashes, timestamps,
  tuple key and artifact/run identifiers.

## Reuse of Dan's native harness and the experimental compiler override

The upstream lane reuses the pinned native build and deterministic fixture
harness:

- `experiments/native-artifacts/build_artifacts.sh --experimental-compiler`
  compiles `exe/dan`, `exe/dan-selector`, the clean-runtime `github-smoke`
  driver and executable custom-rule fixtures with the upstream compiler,
  copies the complete frozen `schemas/` beside them, and writes
  `experimental-compiler.json`. The flag skips only the committed pin
  version/hash comparison and is rejected by default; committed pins in
  `toolchain.json` are never modified or relaxed.
- `experiments/native-artifacts/run_matrix.sh --offline` runs the same
  deterministic scenarios as the pinned matrix: safe config validation and
  invalid-config negative controls, CLI `select`/`explain`/`replay`, custom
  rule working and crashed/malformed/hung/stubborn failure controls (UNKNOWN
  never promotes), Taisan selector wire response/sidecar bytes, invalid-policy
  and expired/over-bound deadline negative controls, packaged schema parity,
  dynamic-library allowlist and source provenance. `--experimental-compiler`
  accepts the explicit experimental compiler metadata and checks that its
  target/hash match the recorded compiler hash.
- Native legs execute the compiled binaries under `env -i`, `cwd=/`, with no
  Ruby on PATH. A separate clean-runtime quickstart check exercises `dan
  version`, `help`, `validate-config`, `select` with sidecar, `replay`,
  `explain` and records the host OpenSSL/system-library availability.
- The CRuby matrix is derived from `toolchain.json` in the tooling checkout
  (currently CRuby 3.4.13, 4.0.10 and the flagged 4.0.10 frozen-string-literal
  oracle), so it stays aligned with #72 when that migration lands. Each CRuby
  leg runs the same `run_matrix.sh --offline` fixtures. The final `compare` job
  runs `compare_legs.sh` across every CRuby leg and both native targets and
  requires byte-identical canonical stdout/stderr/exit-status files.

## Separate surfaces and evidence boundaries

- **Optional MCP** (`exe/dan-mcp`): verified in a separate job under CRuby
  against Dan's committed `docs/pins/ruby-mcp.json` commit (fetched by full
  SHA, verified against the pin) using `test/test_mcp_adapter.rb`,
  `test/test_mcp_stdio.rb` and a clean-runtime fixture stdio session. Native
  MCP is **NOT RUN** and remains outside the v0.1 support contract; a CRuby
  MCP PASS is never recorded as native proof. No native MCP compilation is
  attempted unless explicitly designed as a labelled experimental probe in a
  separate change.
- **Taisan**: deterministic local wire/selector/consumer contracts
  (`test/test_taisan_wire.rb`, `test/test_taisan_selector.rb`) run under CRuby;
  `test/test_taisan_integration.rb` skips without `TAISAN_BIN` and is recorded
  as **NOT RUN**. Live launcher/admission and Linux x86-64 native live launcher
  integration are **NOT RUN** in this lane. Native `dan-selector` wire/sidecar
  determinism is exercised in the native matrix and compared separately; it
  does not claim unsupported live-target coverage.
- **Live GitHub observation**: **NOT RUN** in the offline deterministic lane
  (no live service credentials). Existing pinned evidence remains authoritative
  for live GitHub observation.

## Stable-release dedupe and states

For the stable track (and manual stable runs), each platform job computes a
canonical tuple key over:

- track; Spinel commit/tree/kind/release tag;
- Dan commit/tree;
- platform; runner label/system/machine; C compiler; build-host Ruby;
- oracle Ruby version/flags and CRuby compatibility matrix;
- dependency versions and vendor tree digests (`prism`, `rbs`, Makefile and
  common.mk hashes);
- tooling commit/tree, workflow file hash and harness manifest digest.

Before compiling, the job checks prior stable evidence artifacts fetched from
the last 30 days (`fetch_ledger.sh`, bounded to the 20 newest matching
artifacts; an unavailable or partial ledger is recorded and causes a normal
full run, never a skip). Decisions are explicitly distinct:

| State / decision | Meaning | Behaviour |
| --- | --- | --- |
| `PASS` / `verified` | A new full verification passed on this run | Recorded as fresh verified evidence |
| `SKIPPED_CURRENT` | Exact tuple already has fresh PASS evidence within `DAN_UPSTREAM_EVIDENCE_MAX_AGE_DAYS` (14 days) | Job succeeds without building; **not** presented as a new PASS |
| `stale` | Matching PASS evidence exists but is older than the freshness bound | Full re-verification runs; previous timestamp/SHA is retained in the decision |
| `failed` | Latest matching prior evidence is FAIL | Full re-verification runs; previous failure class/phase is surfaced |
| `forced` | Manual `force=true` | Full re-verification runs regardless of freshness |
| `none`/`skipped_only` | No verified prior PASS (skipped entries never count) | Full re-verification runs |

The job/run summary shows the last verified timestamp/SHA and run/artifact
reference, and reports stale/failed/skipped states separately. `SKIPPED_CURRENT`
for both native platforms does not turn the overall stable lane into a new
PASS; CRuby/surface jobs may still run and are displayed as their own scopes.

## Failure classification, sanitization and triage

Failures are classified by `experiments/spinel-upstream/classify.rb` into:

| Failure class | Typical phases / signals |
| --- | --- |
| `invalid_input` | rejected dispatch inputs / unsafe refs |
| `infrastructure_discovery` | GitHub API failure, missing release/tag, ambiguous lookup |
| `runner_capacity_network_timeout` | runner arch mismatch, runner/host dependency missing (e.g. OpenSSL), timeout (exit 124), network/DNS/TLS/rate-limit/5xx, disk/OOM |
| `upstream_compiler_dependency_regression` | Spinel fetch/dependency (`make deps`) or compiler build (`make -j1`) failure |
| `compiler_regression` | `COMPILE-FAIL` compiling Dan sources/artifacts |
| `runtime_regression` | compiled native artifact fails a deterministic contract or quickstart scenario |
| `dan_or_tooling_defect` | parity mismatch, MCP/Taisan surface failure, harness/evidence/provenance defect |
| `unclassified` | unmatched failure (manual triage required) |

Evidence logs are bounded (256 KiB per file, head/tail preserved with a
truncation marker) and sanitized by `sanitize.rb` (known token values and
credential-shaped patterns redacted) before upload; raw logs remain only in
the ephemeral runner workspace. Evidence artifacts are retained for 30 days.
No automatic upstream comments, PRs or speculative workarounds are created.

Triage procedure:

1. Read the run summary (`spinel-upstream-report-<run-id>` artifact and job
   summary). Note the failure class, phase, upstream tag/SHA, Dan commit and
   sanitized log.
2. **Confirm against the known-good pinned baseline.** The
   `pinned-baseline` job runs automatically after a native or parity failure
   (and can be requested with `confirm_pinned_baseline=true` or manually):
   it builds the exact committed `toolchain.json` source commit with the same
   harness/fixtures and writes `spinel-upstream-baseline-<target>-<run-id>`.
   - Pinned baseline PASS + upstream FAIL => upstream compiler/runtime
     regression candidate.
   - Pinned baseline FAIL too => Dan source/fixture/tooling defect or a
     runner/host-dependency problem; fix that first.
3. For an upstream regression, bisect `matz/spinel` between the last known
   verified upstream SHA and the failing SHA (or the pinned SHA and failing
   SHA) using the same `fetch_spinel.sh`, `build_spinel.sh`,
   `build_artifacts.sh --experimental-compiler` and offline `run_matrix.sh`
   commands. Record the first failing full SHA and the passing neighbour.
4. Reduce to a minimal repro: exact compiler SHA/version/hash, host OS/arch/C
   compiler, the smallest Dan source or Ruby snippet, expected (CRuby) vs
   actual (Spinel) output, and the compile/runtime log.
5. Check upstream issues/PRs and coordinate with ruby-mcp#105 before filing;
   file or propose an upstream issue with the minimal repro. Do not post
   automatically from CI and do not add speculative workarounds or pin changes
   in this lane. Record findings in
   [docs/spinel-upstream-tracker.md](spinel-upstream-tracker.md) when a
   workaround/revert condition is identified.

## Manual pin promotion

Upstream master/release results are candidates, never automatic pins. Pin
promotion is a separate reviewed change:

1. Confirm the candidate upstream SHA is immutable and record its tag (if any),
   commit/tree SHA, compiler binary SHA256 per target and dependency versions.
2. Both supported native targets (`macos-arm64`, `linux-x86_64`) must pass the
   offline deterministic matrix, clean-runtime quickstart, dynamic-library
   policy and CRuby/native canonical parity in this lane.
3. Run the full native distribution/release regression checks from
   [docs/distribution-v0.1.md](distribution-v0.1.md) and
   [docs/release-v0.1.md](release-v0.1.md) (build archives, clean-runtime smoke
   tests, schema/provenance checks) and record the evidence.
4. Update `toolchain.json` and the relevant pin/evidence docs in a reviewed PR
   with maintainer review. Keep compiler-pin updates separate from
   `ruby-mcp` dependency-pin updates and CRuby migration (#72) where possible.
5. Never auto-merge, create tags/releases or publish artifacts from this
   workflow. Revert any matching workaround only when the revert condition in
   `docs/spinel-upstream-tracker.md` is satisfied; never relax required checks
   to make an upstream run pass.

## Reproducibility commands

Run from the repository root with `GH_TOKEN` (read-only) available for
discovery and `ruby`/`python3` on PATH:

```sh
# Resolve one run's revisions (immutable full SHAs)
ruby experiments/spinel-upstream/resolve.rb \
  --track master --event workflow_dispatch \
  --dan-ref main --toolchain toolchain.json \
  --out /tmp/dan-upstream-resolution.json

# Reproduce one native target against that resolution
bash experiments/spinel-upstream/run_native.sh \
  --tooling . --repo . --target macos-arm64 \
  --resolution /tmp/dan-upstream-resolution.json \
  --evidence-dir /tmp/dan-upstream-evidence \
  --leg-dir /tmp/dan-upstream-leg \
  --run-id local --artifact-name local-macos-arm64 \
  --track master --runner-label local-macos-arm64 \
  --max-age-days 14

# Reproduce one CRuby parity leg
bash experiments/spinel-upstream/run_cruby_leg.sh \
  --tooling . --repo . --ruby "$(command -v ruby)" \
  --leg cruby-4.0.10 --outdir /tmp/dan-cruby-leg \
  --evidence-dir /tmp/dan-cruby-evidence --track master --run-id local

# Compare canonical outputs across legs
bash experiments/spinel-upstream/collect_legs.sh \
  --artifacts /tmp/legs-downloaded --out /tmp/legs-out \
  --expected cruby-3.4.13,cruby-4.0.10,oracle-4.0.10,native-macos-arm64,native-linux-x86_64
bash experiments/native-artifacts/compare_legs.sh /tmp/legs-out \
  cruby-4.0.10 cruby-3.4.13 oracle-4.0.10 native-macos-arm64 native-linux-x86_64

# Separate MCP CRuby surface and Taisan local contracts
bash experiments/spinel-upstream/verify_mcp.sh \
  --repo . --ruby "$(command -v ruby)" \
  --workdir /tmp/dan-mcp-work --outdir /tmp/dan-mcp-evidence
bash experiments/spinel-upstream/verify_taisan.sh \
  --repo . --ruby "$(command -v ruby)" --outdir /tmp/dan-taisan-evidence

# Render the report from evidence directories
ruby experiments/spinel-upstream/summarize.rb \
  --evidence-dir /tmp/dan-upstream-evidence \
  --resolution /tmp/dan-upstream-resolution.json \
  --out /tmp/dan-upstream-summary.md
```

Manual published-tag probe: dispatch `workflow_dispatch` with
`dan_ref=latest-release`, an explicit safe `upstream_ref` (full SHA or tag) and
the desired track (`master`/`stable`). The workflow resolves the latest
published Dan tag and the upstream ref once, checks them out by full SHA, and
never substitutes the committed pin. A local equivalent is to resolve
`dan_ref=latest-release` with `resolve.rb` and run `run_native.sh` against the
resulting resolution.

## Evidence retention, notification and last known verified revision

- GitHub Actions artifacts: retention 30 days
  (`spinel-upstream-evidence-*`, `spinel-upstream-surface-*`,
  `spinel-upstream-baseline-*`, `spinel-upstream-report-*`,
  `spinel-upstream-resolution`).
- Failure notification is GitHub's normal failed-workflow notification; the
  job summary and report artifact state the failure class, phase and whether
  the pinned baseline was run. No secrets or external notification channels are
  configured.
- The report artifact/job summary is the operational record of the last
  verified upstream revision per track/platform. It explicitly prints
  **NOT YET VERIFIED IN THIS LANE** when no verified evidence exists and states
  that no continuous compatibility guarantee is claimed during unverified
  gaps. The committed known-good baseline remains
  `toolchain.json` (`spinel.tag` / `spinel.commit`).

### Last known verified upstream revision (this document)

| Scope | Last known verified revision | Evidence |
| --- | --- | --- |
| Pinned baseline | `2026.11.29` (`355f03cb3c2b2fa2ce345dce8986419a0e8b815d`) | [docs/results/2026-12-26-native-artifacts.md](results/2026-12-26-native-artifacts.md) (existing mandatory pin evidence) |
| Upstream `master` | **NOT YET VERIFIED IN THIS LANE** | Use the latest successful `spinel-upstream-report-<run-id>` artifact/job summary after the infrastructure run; do not infer verification from this document |
| Upstream stable release | **NOT YET VERIFIED IN THIS LANE** | Latest observed upstream release at issue creation was `2026.12.22.1`, but it is **not** claimed verified by this lane until a successful evidence artifact exists |

This table is updated by maintainers/reviewed docs changes, not by automatic
workflow writes (the lane is read-only). Absence of a recent evidence artifact
means the surface is **stale/unverified**, never PASS.
