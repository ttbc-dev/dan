# Result: M4 — Native artifacts and clean-runtime parity (issue #20)

Status: **PASS on every executed required leg** for the pinned Spinel
`2026.11.29` / `355f03cb` on macOS arm64 and Linux x86-64. Both native
artifacts (`dan`, `dan-selector`) and the clean-runtime GitHub/custom-rule
drivers pass every controlled scenario under `env -i` on a clean runtime with
no Ruby on PATH; the CRuby legs invoke the pinned absolute Ruby. All 67
canonical files per leg (22 stdout + 22 stderr + 22 rc + `github-smoke.json`:
21 scenarios plus the selector-sidecar copy and `github-smoke`) are
byte-identical across CRuby 3.4.13, CRuby 4.0.10, the flagged 4.0.10
frozen-string oracle and both native targets. Live read-only GitHub HTTPS/TLS observation succeeds on all
five legs with the same semantic snapshot digest and no credential leak.

Issue: #20 — M4: Build native artifacts and verify full runtime parity on both
targets. Contract: [technical-spec §3, §7.1, §12](../technical-spec-v0.1.md),
[docs/native-artifacts-v1.md](../native-artifacts-v1.md),
pin/evidence [docs/pins/native-artifacts.json](../pins/native-artifacts.json)
and this directory. Optional MCP native artifact and other targets remain
NOT RUN (see bottom).

## Reproduction

- Date: 2026-12-26 (UTC). Source tree: git HEAD `db5ea5e9b074ab734902216231056f9cf2212483` (base `origin/main`
  `e0e1bd1222c62df51a1f0a9d3b4d41f1c772f8ce`) with `source_dirty=0` (clean committed source tree at capture; the following
  evidence commit changes only docs/evidence).
  Source provenance is bound by the per-file manifest
  [`source-manifest.txt`](2026-12-26-native-artifacts/source-manifest.txt)
  (`source-manifest.sha256` digest `f7dd2c72447386a7970cc2b85bcdaa6cb33c8ef259f251906b979d5b9378ea76`), recorded by every target build
  and matrix leg and recomputable from the committed tree. Artifact SHA256
  binds the exact executed binaries; source manifest + artifact hashes
  establish source-to-binary provenance. The manifest digest is the authoritative source binding and is recomputed from
  the current/merged tree by tests; the following evidence commit only updates
  docs/evidence and preserves it (any later compiled-source change requires
  rebuild and evidence regeneration).
- macOS host: macOS 26.7.1 (25G241), Darwin 25.6.0 arm64, Apple arm64.
- Linux host: `taisan-vps`, Ubuntu 24.04.5 LTS x86-64, Linux
  `6.8.0-147-generic`, glibc 2.39 (Ubuntu 2.39-0ubuntu8.13), gcc 13.3.0.
- Spinel pin (repository `toolchain.json`): tag `2026.11.29`, commit
  `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`. `build_artifacts.sh` computes
  the compiler binary SHA256 and compares it with `toolchain.json`
  `spinel.binary_sha256` for the host target, writing `spinel-sha256.txt`; the
  native legs re-check the packaged hash against the same toolchain pin.
  - macOS arm64: `$HOME/.local/spinel-2026.11.29/bin/spinel`, version
    `spinel 2026.11.29 (355f03cb) [apple clang 21.0.0 (cc)]`, sha256
    `884c46a6787b59e5c56ce474105773bf9169c79e0113cf3ce01afb1c2a4fcb0c`.
  - Linux x86-64: `~/.local/spinel-2026.11.29/bin/spinel`, version
    `spinel 2026.11.29 (355f03cb) [gcc 13.3.0 (cc)]`, sha256
    `388ae403cb4ad6f5cc13682ee3baa84300e5815e4c49ec4af7711bb93a8b5f6c`.
- CRuby matrix (macOS arm64, mise installs): 3.4.13 (`runtime-sha256`
  `bcedd026a0c18154594ee23237d94aa1d824fb8d02b97a5026ce0f73009dc3cb`),
  4.0.10 (`57f8da07c3d3dfb7600411c0dd4793c8287a1f700b3343fcdf27200425eeccb1`),
  oracle = 4.0.10 + `--enable-frozen-string-literal`. Full suites also used the
  pinned ruby-mcp library at `$HOME/.local/src/ruby-mcp-aa67105/lib`.
- Controlled inputs: `test/fixtures/selection/{backlog,config}.json`,
  `test/fixtures/taisan/{policy-revision,snapshot,request}.json` (with the
  request deadline set inside the protocol's 300 s bound at run time),
  `docs/dan.config.example.yaml`, invalid fixtures `yaml-alias`, `dup-yaml-key`,
  `yaml-unsafe-tag`, `dup-json-key`, `yaml-multi-doc`, `yaml-tagged-scalar`,
  `yaml-surrogate`, `yaml-nested-mapping`, and executable custom-rule fixtures
  staged at the identical absolute path `/tmp/dan-native-matrix/rules/*` on
  every leg. Clean native runs used `env -i`, `cwd=/` (recorded in `leg.txt`)
  and no Ruby on PATH.

Exact commands (run from the Dan checkout root on macOS, and from the rsynced
checkout `/tmp/dan-issue-20-src` on Linux):

```sh
# Build pinned-Spinel artifacts + packaged schemas + compile logs + source manifest
experiments/native-artifacts/build_artifacts.sh \
  --spinel "$HOME/.local/spinel-2026.11.29/bin/spinel" \
  --outdir /tmp/dan-native-macos

# Required CRuby matrix + oracle parity legs (live read-only GitHub smoke too)
for leg in cruby3413 cruby40 oracle; do
  case "$leg" in
    cruby3413) R="$HOME/.local/share/mise/installs/ruby/3.4.13/bin/ruby" ;;
    *) R="$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby" ;;
  esac
  gh auth token | experiments/native-artifacts/run_matrix.sh --leg "$leg" \
    --outdir "/tmp/dan-matrix-out/$leg" --ruby "$R" --github
done

# Native macOS arm64 clean-runtime leg
gh auth token | experiments/native-artifacts/run_matrix.sh \
  --leg native-macos-arm64 \
  --outdir /tmp/dan-matrix-out/native-macos-arm64 \
  --native-dir /tmp/dan-native-macos --github

# Native Linux x86-64 clean-runtime leg: sync the same source tree (no .git),
# build and run with the Linux pinned Spinel; explicit provenance env supplies
# the HEAD/dirty state that the synced copy cannot read from git.
rsync -a --delete --exclude .git --exclude .tmp ./ taisan-vps:/tmp/dan-issue-20-src/
ssh taisan-vps 'cd /tmp/dan-issue-20-src && \
  SOURCE_COMMIT=db5ea5e9b074ab734902216231056f9cf2212483 SOURCE_DIRTY=0 \
  experiments/native-artifacts/build_artifacts.sh \
    --spinel /root/.local/spinel-2026.11.29/bin/spinel \
    --outdir /tmp/dan-native-linux'
gh auth token | ssh taisan-vps \
  'cd /tmp/dan-issue-20-src && SOURCE_COMMIT=db5ea5e9b074ab734902216231056f9cf2212483 SOURCE_DIRTY=0 \
   experiments/native-artifacts/run_matrix.sh --leg native-linux-x86_64 \
     --outdir /tmp/dan-matrix-out/native-linux-x86_64 \
     --native-dir /tmp/dan-native-linux --github'

# Byte-for-byte canonical parity across all five legs
experiments/native-artifacts/compare_legs.sh /tmp/dan-matrix-out \
  cruby40 cruby3413 oracle native-macos-arm64 native-linux-x86_64

# Required syntax + full suites (CRuby 3.4.13, 4.0.10 and oracle) with the
# pinned ruby-mcp library; captured logs are cruby-*-full-tests.log and
# syntax-check.log.
```

## Packaging and dynamic-library policy

Native artifacts are AOT-distributed, **not statically linked**. Each target
bundle contains `dan`, `dan-selector`, `github-smoke`, the compiled executable
custom-rule fixtures under `rules/`, and the frozen `schemas/` directory beside
the executables. `Dan::Schema.schema_root` resolves an executable-sibling
complete `schemas/` first (then a repository-layout fallback), never the cwd;
a partial schema directory is ignored. `build_artifacts.sh` copies the frozen
schema set; the matrix byte-compares every packaged schema with the repository
schema and records the per-file SHA256 hashes in `schema-sha256.txt` (bound in
the evidence pin). Executable-sibling schema usage is guaranteed by
`Dan::Schema.schema_root` candidate order (a complete sibling first), the
matrix requiring a complete sibling set that is byte-identical to the
repository schemas, and unit tests covering PATH/symlink/fallback resolution;
native legs run from `cwd=/` (no cwd dependence). No source checkout and no
Ruby runtime are needed on the clean runtime.

Approved outer host dependencies (explicitly documented, not vendored):

- **macOS arm64**: system `/usr/lib/libSystem.B.dylib` and Homebrew
  `openssl@3` `/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib` +
  `libcrypto.3.dylib` for HTTPS/TLS. The system libSystem-only policy is
  deliberately widened to the recorded OpenSSL 3 pair; a host without
  Homebrew `openssl@3` cannot run the HTTPS-capable artifact. Custom-rule
  fixture binaries link only libSystem.
- **Linux x86-64**: Ubuntu 24.04 glibc `libc.so.6`, `libm.so.6`,
  `/lib64/ld-linux-x86-64.so.2`, plus system OpenSSL 3 `libssl.so.3` +
  `libcrypto.so.3` for HTTPS/TLS. Custom-rule fixture binaries link only
  libc/libm/ld-linux.

No artifact links CRuby, libruby, gems, or a hidden in-process Ruby runtime.
Exact `otool -L` / `ldd` output is in
[`macos-arm64/dylib-manifest.txt`](2026-12-26-native-artifacts/macos-arm64/dylib-manifest.txt)
and
[`linux-x86_64/ldd-manifest.txt`](2026-12-26-native-artifacts/linux-x86_64/ldd-manifest.txt).

### Artifact SHA256 (exact executed binaries)

macOS arm64 (macOS 26.7.1 arm64, Spinel 2026.11.29 / 355f03cb):

| Artifact | SHA256 |
| --- | --- |
| `dan` | `eab8e7c246f006e0e9980948a83b7ecc7bb250fe8e767e9c754ef27b9e3c78d0` |
| `dan-selector` | `6a163f45040bbd4683370a88b16548a5d61e2ad9a68bd6ccd874f3124d86d639` |
| `github-smoke` | `584986ed29bc3220db3b381f0be4c5274e189feaf4764814e0d81c66d00bc793` |
| `rules/echo_rule` | `655d8762117f3cd5c6ae6f36fd9982f6cc94e84f725b59c1dbb4fe858e54b4f6` |
| `rules/crash_rule` | `b17b075a23c6d151a21181cafd0b4cef8e7ab89c77ec163237ace6985af5401b` |
| `rules/malformed_rule` | `a13f156e688472b861f6edbb7c4e45df92a5712d416b5d366e5c6c0c331c1657` |
| `rules/hang_rule` | `a5192664c736505aaacd11e3ead7eaafaacaef5dbc6c34a9f5727110de8986e2` |
| `rules/stubborn_rule` | `037abd5ebab3e017fe2d20a85fa765f974b9f1f6615c671e0f6d44fad9a67cbd` |

Linux x86-64 (Ubuntu 24.04.5 x86-64, Spinel 2026.11.29 / 355f03cb):

| Artifact | SHA256 |
| --- | --- |
| `dan` | `352e3c8c081fd70cecb2141c59066778b222e35393121840f4022a4b4332cbcf` |
| `dan-selector` | `6ca231354cd6a515ac2a9bdf475884fd0164981b57db7d49a6e0176d9d132619` |
| `github-smoke` | `17fb049e1a15c1344368999f62f48434ed1215cca16eb9b90ef322f3dc0d01a2` |
| `rules/echo_rule` | `e1aa1f0666aa9088fbc674f8b9a8a5b47ea71b7906755c3b8e0657671bf153a6` |
| `rules/crash_rule` | `28d9c8baeea7a5e3d8219ef6be93e1be1bb1dc52d1c95acd1d0a577d20265019` |
| `rules/malformed_rule` | `e9ca7c66cb36cb3a69e3456bca51a74e9db358ab8fb75f28043b87ea27d07a53` |
| `rules/hang_rule` | `eb40fdbd722b948e2300b2ca585e1ad9fe40bae1448981b050b583dfba8a8de1` |
| `rules/stubborn_rule` | `afd9c3665bdb6b30d2476a15f275e766feac16a8926b0c8c2e1af27284303bd7` |

## Observed results

Each leg records its runtime/version/hash, OS/arch, artifact SHA256, command,
logs and review state in `legs` of the evidence pin; the 67 canonical files
per leg (22 stdout + 22 stderr + 22 rc + `github-smoke.json`: 21 scenarios
plus the selector-sidecar copy and `github-smoke`) are byte-identical across
all five legs (`parity.txt`).

| Check | Expected | Actual | Result | Evidence |
| --- | --- | --- | --- | --- |
| Pinned-Spinel compile, macOS arm64 | `dan`, `dan-selector`, `github-smoke`, 5 rule fixtures compile with 355f03cb | all 8 compiled, schemas packaged, artifact hashes recorded | PASS | [`macos-arm64/compile-logs/`](2026-12-26-native-artifacts/macos-arm64/compile-logs), [`artifact-sha256.txt`](2026-12-26-native-artifacts/macos-arm64/artifact-sha256.txt) |
| Pinned-Spinel compile, Linux x86-64 | same 8 artifacts compile with 355f03cb | all 8 compiled, schemas packaged, artifact hashes recorded | PASS | [`linux-x86_64/compile-logs/`](2026-12-26-native-artifacts/linux-x86_64/compile-logs), [`artifact-sha256.txt`](2026-12-26-native-artifacts/linux-x86_64/artifact-sha256.txt) |
| YAML safe config + JSON validation (`validate-config`) | exit 0, canonical output; 8 invalid fixtures (alias, duplicate YAML key, unsafe tag, duplicate JSON key, multi-document, invalid tagged scalar, surrogate escape, nested plain mapping) each fail 65 with validated diagnostic envelope | identical stdout/stderr/rc across all 5 legs; all 8 invalid fixtures exit 65 with expected violation code | PASS | `validate-{config,invalid-alias,dup-yaml-key,unsafe-tag,dup-json-key,multi-doc,tagged-scalar,surrogate,nested-mapping}.*` in every leg dir |
| CLI selection/explain/replay | exit 0, canonical record/replay/explain; replay recomputes retained record | byte-identical across CRuby 3.4.13/4.0.10/oracle/macOS native/Linux native | PASS | `select.stdout`, `explain.stdout`, `replay.stdout` in every leg dir |
| Custom rules: working echo + slow/crashed/malformed/stubborn | echo selected non-empty candidates with custom/echo PASS; crash exit 3, malformed output, hang 150 ms limit, stubborn TERM-ignoring 100 ms limit all fail closed to UNKNOWN/no candidate with bounded cleanup | byte-identical records across all 5 legs; echo validated as PASS with candidates; each failure scenario selected zero candidates and readiness UNKNOWN; elapsed <= 10 s bound | PASS | `custom-{echo,crash,malformed,hang,stubborn}.stdout` in every leg dir |
| Taisan selector binary wire + sidecar | valid ok response with candidates + mode-0600 sidecar; invalid policy revision (invalid_request) and expired/out-of-bound deadlines (deadline_exceeded / invalid_request) rejected with no sidecar | mode checked pre-copy; JSON status/error code and sidecar absence validated; byte-identical response, sidecar and failure responses across all 5 legs | PASS | `selector.stdout`, `selector-sidecar.stdout`, `selector-invalid-policy.stdout`, `selector-expired-deadline.stdout`, `selector-deadline-beyond-bound.stdout` + `.rc`/`.stderr` in every leg dir |
| Clean-runtime execution (native legs) | `env -i`, no Ruby on PATH, recorded `cwd=/`, packaged sibling schemas byte-identical to repository schemas | all commands pass from `cwd=/` (no cwd dependence); complete sibling schemas byte-verified and hashed in `schema-sha256.txt`; PATH/symlink/fallback schema resolution covered by unit tests; no Ruby dependency | PASS | `native-macos-arm64/leg.txt`, `native-linux-x86_64/leg.txt`, `macos-arm64/schema-sha256.txt`, `linux-x86_64/schema-sha256.txt`, `test/test_cli.rb` |
| Dynamic library policy | only approved system + OpenSSL 3 dependencies; custom-rule fixtures only libSystem / libc-libm-ld; no CRuby/libruby | manifests checked per artifact class against allowed libraries on both targets, both in the harness (fail-closed) and by tests | PASS | target `dylib-manifest.txt` / `ldd-manifest.txt` |
| Live GitHub HTTPS/TLS read-only smoke | complete non-empty schema-valid snapshot; same semantic digest; token not leaked | issue count 26, dependency count 35, coverage complete, schema valid, token_leaked=false, semantic digest `eaf6b464050e91a49ba4a6c985f1d7b325153d80bc64cf738bca27c14af5b997` identical on all 5 legs; harness independently scans all recorded outputs for the credential | PASS | `github-smoke.json` in every leg dir, `leg.txt` (`PASS github-smoke-token-scan`) |
| Byte parity matrix (CRuby 3.4.13 / 4.0.10 / oracle / macOS native / Linux native) | every canonical file identical across legs (file set + bytes) | all 67 files per leg (22 stdout + 22 stderr + 22 rc + `github-smoke.json`) × 5 legs match: 268 MATCH / 0 DIFF; `compare_legs.sh` exit 0 | PASS | [`parity.txt`](2026-12-26-native-artifacts/parity.txt), leg dirs |
| Full suite CRuby 4.0.10 + pinned ruby-mcp | 0 failures/errors | 696 runs, 11496 assertions | PASS | [`cruby-4.0.10-full-tests.log`](2026-12-26-native-artifacts/cruby-4.0.10-full-tests.log) |
| Full suite CRuby 3.4.13 + pinned ruby-mcp | 0 failures/errors | 696 runs, 11496 assertions | PASS | [`cruby-3.4.13-full-tests.log`](2026-12-26-native-artifacts/cruby-3.4.13-full-tests.log) |
| Full suite CRuby 4.0.10 frozen-string oracle + pinned ruby-mcp | 0 failures/errors | 696 runs, 11496 assertions | PASS | [`cruby-4.0.10-frozen-oracle-full-tests.log`](2026-12-26-native-artifacts/cruby-4.0.10-frozen-oracle-full-tests.log) |
| Syntax check all shipped Ruby files | every `ruby -c` clean | all 118 shipped Ruby files (lib/exe/test/experiments) + Rakefile/Gemfile/gemspec clean (121 `ruby -c` checks) | PASS | [`syntax-check.log`](2026-12-26-native-artifacts/syntax-check.log) |

The clean-runtime native legs also prove fail-closed retention of the
frozen contracts: duplicate YAML keys/aliases/unsafe tags/duplicate JSON keys,
multi-document streams, invalid tagged scalars, surrogate escapes and nested
plain mapping indicators fail through the pure-Ruby strict parser; custom-rule
failure/UNKNOWN never selects candidates; selector policy mismatch and invalid
deadlines emit only validated failure responses; no token appears in any
output. Block-scalar chomp/folding and parser strict-subset behavior are
covered by unit tests, and [docs/adapter-boundary-notes.md](../adapter-boundary-notes.md)
records intentional deviations from full Psych. Every target build and matrix
leg records the same source commit, dirty marker and source manifest digest
(`f7dd2c72447386a7970cc2b85bcdaa6cb33c8ef259f251906b979d5b9378ea76`), binding
both compiled inputs and test/CI sources to the exact tree.

## Review state

- Independent manifest/self-review: `/pr-review-v2` quick at head `318796db`
  (1 independent reviewer; 8 verified findings) completed; findings were
  addressed in `0040561`/`db5ea5e` (block container tags and property block scalars,
  comment-line/quote/continuation fixes, harness dynamic-library allowlist,
  token-scan exit codes, process-leak checks, compiler binary hash binding,
  docs/tests) and artifacts were rebuilt + evidence regenerated in the
  following evidence commit. Earlier rounds at `ed231807` (23 findings,
  addressed in `46bbac1`), `9c2c420e` (19 findings, addressed in
  `a699b85`/`632413c`), `a284af66` (26 findings, addressed in `2ed9787`) and
  `04501eb3` (29 findings, addressed in `30b1906`/`a8dc973`) are posted on
  PR #49.
- Automated PR review and CI status are tracked in the pull request after this
  evidence capture; unrun checks are NOT RUN, never PASS. CI runs the CRuby
  syntax + unit suites (3 jobs); native Spinel builds and clean-runtime matrix
  legs are manual pinned-host evidence reproduced by the commands above.
- Evidence freshness: the matrix legs and full-suite logs above were
  regenerated from the clean source tree recorded by `source-manifest.txt`
  (`f7dd2c72447386a7970cc2b85bcdaa6cb33c8ef259f251906b979d5b9378ea76`, `db5ea5e9b074ab734902216231056f9cf2212483` with `source_dirty=0`); artifact hashes and source
  fields in `docs/pins/native-artifacts.json` match every executed leg.

## NOT RUN

- Optional MCP native artifact (`exe/dan-mcp` with pinned ruby-mcp): NOT RUN.
  ruby-mcp's M2 consumer API surface is refused by the pinned Spinel
  `355f03cb` (recorded in
  [2026-12-23-mcp-consumer.md](2026-12-23-mcp-consumer.md)); MCP is optional
  for v0.1 and is not claimed as a native PASS here.
- Taisan launcher/admission E2E rerun: NOT RUN for this issue. Actual Taisan
  integration is recorded in
  [2026-12-24-taisan-selector-integration.md](2026-12-24-taisan-selector-integration.md);
  this issue re-runs the compiled Dan selector binary clean-runtime wire and
  sidecar paths only.
- Windows, Linux arm64, macOS x86-64 or any target beyond the two technical
  spec §3 initial targets: NOT RUN.
- Optional `TAISAN_BIN` integration tests in the full suites skip explicitly
  (7 skips in each recorded full-suite log; no `taisan` binary in that run).
