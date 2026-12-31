# Continuous upstream Spinel compatibility (advisory)

Status: **advisory verification infrastructure (issue #78), aligned with the
aot_mcp#105 three-track model**. The committed Spinel pin remains the
authoritative required gate. This workflow never changes `toolchain.json`,
never promotes upstream bytes, and never publishes, tags or merges anything.

## Last known verified upstream revision

As of 2026-12-30 the last verified native compiler revision is the committed
release pin recorded in [toolchain.json](../toolchain.json) and
[docs/pins/upstream-compatibility.json](pins/upstream-compatibility.json):

- Spinel tag `2026.11.29`, commit
  `355f03cb3c2b2fa2ce345dce8986419a0e8b815d` (Dan v0.1.0 native evidence in
  [docs/pins/native-artifacts.json](pins/native-artifacts.json) and
  [docs/results/2026-12-26-native-artifacts.md](results/2026-12-26-native-artifacts.md)).
- Upstream master advisory lane: **PARTIAL** — the first hosted runs exposed
  a stale `setup-ruby` pin in the advisory workflow (fixed and regression
  tested); the post-fix branch run verified `linux-x86_64` PASS for master
  `d13fe3235815a2ea585feebd794f19e32cbbbef2`, while `macos-arm64` was cancelled
  while queued and its rerun had not completed when recorded. No full-lane
  PASS is claimed yet.
- Upstream stable-release advisory lane: **PASS** for Spinel tag
  `2026.12.22.1`, commit `955e161b4b8b7ddd0b366c81505caae6a6588631` on both
  `macos-arm64` and `linux-x86_64` in run `52701972895` (advisory evidence
  from branch commit `28534d0`; not a pin promotion).
- First hosted observations, root cause, artifact inspection and dedup checks:
  [docs/results/2026-12-30-upstream-compatibility-first-hosted.md](results/2026-12-30-upstream-compatibility-first-hosted.md).

There is **no continuous compatibility guarantee during unverified gaps**.
A missing scheduled run, a failed run, a skipped run or a stale evidence entry
means the latest upstream revision is unverified, not compatible. The pinned
required CI/release gates remain the contract for shipped artifacts.

## Verification tracks and surfaces

| Track | Dan source | Spinel compiler | Cadence / gate | Evidence meaning |
| --- | --- | --- | --- | --- |
| Pinned (existing, unchanged) | main / release candidate | committed pin in `toolchain.json` | required CI + release gates | authoritative shipped contract |
| Upstream master | `main` (or manual `dan_ref`) | latest `matz/spinel` `master` resolved once to full commit SHA | daily schedule + manual, advisory | early warning; never a pin change |
| Upstream stable release | `main` (or manual `dan_ref`) | latest non-draft/non-prerelease `matz/spinel` release tag resolved once to full commit SHA | weekly discovery + manual; deduped by exact tuple; advisory | released-upstream baseline |
| Manual probe | explicit published Dan tag (`dan_ref`) | explicit upstream tag or full SHA (`upstream_ref`) | authorized `workflow_dispatch` | checks shipped source independently of development main |
| Optional MCP (separate) | selected Dan source | CRuby + committed `aot_mcp` pin | separate job on CRuby only | optional MCP stdio contract; not native Spinel proof |
| Native MCP | selected Dan source | upstream Spinel | **NOT RUN** | v0.1.0 records native MCP NOT RUN; do not claim PASS |
| Taisan integration boundary | selected Dan source | local selector contract only | deterministic fixtures inside native/CRuby parity legs | live launcher/admission remains a separate manual record |

Supported native targets stay `macos-arm64` and `linux-x86_64`. The native
build/clean-runtime baseline is macOS arm64 with Homebrew `openssl@3`, and
Ubuntu 24.04 x86-64 with glibc plus system OpenSSL 3. The CRuby matrix and
oracle are read from the tested Dan source's `toolchain.json`
(`compatibility_matrix`, `oracle`), so the lane follows issue #72's final
matrix without hardcoding old/new versions. The existing required CI matrix in
`.github/workflows/ci.yml` is not changed or weakened.

## Schedule and triggers

Workflow: `.github/workflows/upstream-compatibility.yml`.

- Daily upstream master: `cron: '23 5 * * *'` (05:23 UTC).
- Weekly stable discovery: `cron: '47 6 * * 1'` (Mondays 06:47 UTC),
  staggered from the master lane.
- Manual: `workflow_dispatch` is the only other trigger. Inputs are safe
  validated: `track` (`master` or `stable`), `dan_ref` (published tag or full
  commit; default is the triggering commit), `upstream_ref` (explicit tag or
  full SHA only; branches/floating refs rejected), and `force` (stable forced
  re-verification).
- No `push`, `pull_request` or untrusted trigger runs moving upstream source.
- Concurrency group is per track with `cancel-in-progress: false`; job/step
  timeouts are bounded (10 min discovery/source, 75 min platform job with 60
  min lane timeout, 25 min optional MCP).

Example manual probe of the latest published Dan tag against an explicit
upstream tag/SHA:

```sh
gh workflow run upstream-compatibility.yml \
  -f dan_ref=v0.1.0 -f track=stable -f upstream_ref=2026.12.22.1
# or an explicit full commit SHA:
gh workflow run upstream-compatibility.yml \
  -f dan_ref=v0.1.0 -f track=master \
  -f upstream_ref=355f03cb3c2b2fa2ce345dce8986419a0e8b815d
```

## Resolution, metadata and no fallback

The `discover` job resolves upstream **once** per run to one immutable full
40-hex commit (master HEAD, stable non-draft/non-prerelease latest release tag,
or the validated manual ref) and passes that SHA to both platform jobs. Jobs
check out that exact SHA; no platform job checks floating refs or re-resolves.
If discovery fails (HTTP/network/invalid response/draft release/invalid ref),
the job fails with `upstream-discovery-failure`; it **never falls back to the
committed pin** and platform jobs do not run.

Recorded per run: Dan commit and tree, compiler source SHA (and upstream tag
when applicable), compiler version/binary SHA256, Spinel build dependency
versions (`prism_version`, `rbs_version` fetched by upstream `make deps`),
build-host and oracle Ruby versions, supported CRuby matrix, C compiler,
runner OS/architecture, and timestamps. These are in `metadata.json`,
`discovery.json`, `spinel-build-info.json` and `outcome.json` artifacts.

## Reusing Dan native tooling and the experimental override

The platform lane reuses `experiments/upstream-compat/build_spinel.sh` (fetch
the exact SHA, `make deps`, `make`, `make install`),
`experiments/native-artifacts/build_artifacts.sh` (compile `dan`,
`dan-selector`, verification-only `github-smoke` and executable custom-rule
fixtures; copy frozen sibling `schemas/`), `experiments/native-artifacts/run_matrix.sh`
(CRuby oracle leg and native clean-runtime leg under `env -i` with no Ruby on
`PATH`; the oracle leg checks the exact oracle version from the tested Dan
source's committed `toolchain.json`), `experiments/native-artifacts/compare_legs.sh`
(byte parity across legs), and `experiments/release/verify_release.rb
--native-run` (documented clean-start/quickstart example parity). Deterministic
fixtures come from
`test/fixtures/selection/`, `test/fixtures/taisan/`, invalid config fixtures,
custom-rule fixtures and `docs/examples/`.

`build_artifacts.sh` and `run_matrix.sh` accept only an explicit
`--experimental-compiler-commit FULL40HEX` override. The override requires a
40-hex commit whose built compiler `--version` short revision matches, records
`spinel-source-commit.txt`, and skips only the committed-pin binary-hash
equality comparison. Without the flag the existing pinned checks are
unchanged and strict. Committed pins are never edited by the workflow.

The lane exercises every supported native executable (`dan`, `dan-selector`)
plus verification-only drivers, and compares CRuby vs native outcomes for
configuration validation (including negative controls), selection, ordering,
readiness/configuration, JSON records, exit status, custom-rule failure
handling, Taisan selector wire/sidecar and clean-runtime behavior. No live
service secrets or production mutation is used. The read-only GitHub
observation in `run_matrix.sh` uses only the workflow's ephemeral
`github.token` with read-only permissions, passed on stdin and never logged.

## Stable-release dedup and evidence states

`dedup` considers stable evidence entries in
[docs/pins/upstream-compatibility.json](pins/upstream-compatibility.json)
whose tuple exactly matches:

- compiler source commit SHA (`upstream_sha`),
- Dan commit and tree,
- target (`macos-arm64` / `linux-x86_64`),
- dependency tuple (`toolchain_sha256`, sorted CRuby `ruby_matrix`, `oracle`).

A target is **SKIPPED (current evidence)** only when the latest exact tuple
entry is `PASS`, at most 14 days old (`--max-age-days 14`), and the run is not
forced/manual. A skipped target reports `status_label:
SKIPPED-CURRENT-EVIDENCE`, `counts_as_new_pass: false`, and the last verified
timestamp/SHA; it is **not** a new PASS. Missing evidence (`missing`), stale
evidence (`stale`, older than 14 days), latest non-PASS (`last_failed`),
forced rerun (`forced`), manual ref (`manual`) and invalid timestamps all
require verification. Draft/prerelease releases are rejected. Stable state is
updated only by reviewed maintainer PRs after inspecting retained artifacts;
the workflow has no write permission. Forced rerun:

```sh
gh workflow run upstream-compatibility.yml -f track=stable -f force=true
```

The state file keeps `last_known_verified` (currently the pinned release
evidence) and lane summaries; entries with `result: PASS` and exact tuple may
be added by a maintainer when preserving the matching run artifact.

## Failure classification and triage

Every failed lane writes `failure.json` and `outcome.json` with one of:

1. `upstream-compiler-or-dependency-regression` — upstream source fails to
   build, Dan fails to compile with the upstream compiler, or native runtime /
   CRuby-native parity / quickstart differs. Confirm against the pinned
   baseline before reporting upstream.
2. `dan-or-tooling-defect` — CRuby oracle/contract failure, harness/tooling
   failure, or optional MCP CRuby contract failure with the committed pin.
3. `runner-capacity-network-timeout` — runner architecture/OS mismatch,
   dependency provisioning, network/DNS/API, disk/capacity, or timeout
   (including job/step timeout).
4. `upstream-discovery-failure` — upstream metadata could not be resolved
   (distinct infrastructure/setup failure; no pin fallback).

Notification uses the repository's normal GitHub Actions run failure
visibility; no external alert or automatic upstream comment is sent. Triage:

1. Open the run's `outcome.json`, `failure.json`, `metadata.json` and bounded
   logs from the retained artifact and job summary; confirm the class.
2. Confirm against the pinned baseline (`toolchain.json` pin) using the
   existing required CI and locally:
   `experiments/native-artifacts/build_artifacts.sh --spinel <pinned-spinel> ...`,
   `run_matrix.sh --leg oracle ...`, `run_matrix.sh --leg native-<target> ...`,
   `compare_legs.sh ...`. Never relax a test to make upstream pass.
3. Bisect between the pinned SHA and the failing upstream SHA with bounded
   manual probes (`-f upstream_ref=<sha>`) or local `build_spinel.sh --sha
   <sha>` builds until the first failing revision is identified.
4. Build a minimal reproducible case with exact Spinel SHA, CC, OS/arch,
   build-host/oracle Ruby, expected vs actual output and bounded logs. File or
   link an upstream issue/PR manually through maintainer review; do not post
   automatically and do not add speculative workarounds to Dan.
5. Coordinate findings with aot_mcp#105 where the compiler/runtime behavior
   overlaps, while keeping Dan's native CLI/selector and optional MCP contracts
   as separate surfaces.

## Optional MCP and Taisan evidence boundaries

- Optional MCP is verified in a separate CRuby job against Dan's committed
  `aot_mcp` pin read from the tested source's `docs/pins/aot-mcp.json`
  (currently `3298425be4127a0bd43b8f968291064de041306c`; the historical
  pre-rename `docs/pins/ruby-mcp.json` pin remains for v0.1.0/v0.1.1 evidence).
  Published pre-rename tags without `docs/pins/aot-mcp.json` skip this job
  (the source job reports `mcp_pin_available=false`) and keep their historical
  MCP evidence unchanged.
  It runs `test/test_mcp_adapter.rb`, `test/test_mcp_stdio.rb` and the fixture
  session clean-runtime check. Standalone aot_mcp results are never treated as proof
  of Dan integration. Native MCP remains **NOT RUN** (v0.1.0 records the native
  MCP artifact NOT RUN); this lane does not add native MCP verification or
  silently change the published support contract.
- Taisan boundary: the native lane exercises only the deterministic local
  consumer/selection/wire/sidecar contract via `test/fixtures/taisan/` inside
  `run_matrix.sh`. Live Taisan launcher/admission, external Taisan binaries,
  scheduler/dispatch and production services are separate manual evidence and
  are **NOT RUN** here; unsupported target coverage is not claimed.

## Evidence retention and security

- Each platform and optional MCP job uploads a bounded evidence artifact
  (`upstream-compat-<track>-<sha>-<target>` / `upstream-compat-mcp-<dan-sha>`)
  retained 14 days. Logs are sanitized and truncated (128 KiB per log; bounded
  directory collection) with credential/token patterns redacted; raw logs never
  leave the runner. No tokens or secrets are printed.
- Runs use GitHub-hosted ephemeral runners (`macos-15`, `ubuntu-24.04`),
  read-only permissions (`contents: read`, `issues: read`,
  `pull-requests: read`), no `secrets.*`, no environment secrets, no
  deployment/release tokens, SHA-pinned actions, and safe-validated inputs.
  Upstream source and generated artifacts are untrusted: they are built in
  temporary directories, never uploaded as trusted release artifacts, never
  cached into release pipelines and never promoted.
- The workflow has no repository write permission, no `git push`/commit and no
  release/publication step.

## Manual pin promotion (maintainer-only)

Upstream master/stable results are candidates, never trusted pins. Promotion
is manual and requires:

1. **PASS on both supported targets** (`macos-arm64` and `linux-x86_64`) for
   the candidate compiler SHA against the intended Dan source.
2. **Applicable full native distribution/release regression checks** PASS
   (pinned native artifact build/parity matrix, clean-runtime distribution
   smoke, documented release verification) using reviewed fixed pins and the
   existing release authorization contract.
3. **Maintainer review** of retained evidence and the change.
4. A separate reviewed PR updating `toolchain.json` (and required evidence
   pins/results) — **no automatic merges, tags, releases or publication**.

Keep compiler-pin changes separate from aot_mcp dependency-pin updates and
from CRuby runtime migrations (for example #72) wherever possible; each has
independent regression evidence. This workflow never writes the pin.

## Reproducibility commands

```sh
# Resolve upstream once locally to a full SHA (no token needed for public API
# when unauthenticated limits permit; GITHUB_TOKEN is optional)
python3 experiments/upstream-compat/upstream_compat.py resolve \
  --track master --repository matz/spinel

# Evaluate stable tuple dedup against committed state
python3 experiments/upstream-compat/upstream_compat.py dedup \
  --state docs/pins/upstream-compatibility.json --track stable \
  --upstream-sha <40hex> --dan-commit <40hex> --dan-tree <40hex> \
  --toolchain-sha <sha256 of toolchain.json> --ruby-matrix 3.4.13,4.0.10,4.1.0 \
  --oracle "4.1.0 --enable-frozen-string-literal"

# Build one upstream compiler from source (exact SHA; network required)
experiments/upstream-compat/build_spinel.sh --sha <40hex> \
  --outdir /tmp/dan-upstream-spinel

# Build Dan artifacts with the explicit experimental compiler override
experiments/native-artifacts/build_artifacts.sh \
  --spinel /tmp/dan-upstream-spinel/compiler/bin/spinel \
  --outdir /tmp/dan-native-upstream --repo "$PWD" \
  --experimental-compiler-commit <40hex>

# Run CRuby oracle + native clean-runtime legs and compare bytes
gh auth token | experiments/native-artifacts/run_matrix.sh \
  --leg oracle --outdir /tmp/dan-out/oracle --ruby <ruby-path> --github
gh auth token | experiments/native-artifacts/run_matrix.sh \
  --leg native-macos-arm64 --outdir /tmp/dan-out/native-macos-arm64 \
  --native-dir /tmp/dan-native-upstream \
  --experimental-compiler-commit <40hex> --github
experiments/native-artifacts/compare_legs.sh \
  /tmp/dan-out oracle native-macos-arm64

# Documented clean-start example parity (quickstart)
ruby experiments/release/verify_release.rb --ruby <ruby-path> \
  --native-run /tmp/dan-native-upstream

# Bounded sanitized log evidence and failure classification helpers
python3 experiments/upstream-compat/upstream_compat.py sanitize-log \
  --input raw.log --output clean.log --max-bytes 131072
python3 experiments/upstream-compat/upstream_compat.py classify \
  --stage build-dan --exit-code 1 --log clean.log
```

See [docs/native-artifacts-v1.md](native-artifacts-v1.md) and
[experiments/native-artifacts/README.md](../experiments/native-artifacts/README.md)
for native artifact and clean-runtime contracts. This advisory workflow does
not reopen v0.1.0, change released assets, or expand Dan's public feature
scope.
