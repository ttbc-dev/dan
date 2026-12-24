# Result: M4 — Native artifacts and clean-runtime parity (issue #20)

Status: **PASS on every executed required leg** for the pinned Spinel
`2026.11.29` / `355f03cb` on macOS arm64 and Linux x86-64. Both native
artifacts (`dan`, `dan-selector`) and the clean-runtime GitHub/custom-rule
drivers pass every controlled scenario under `env -i` on a clean runtime with
no Ruby on PATH; all 18 canonical output files are byte-identical across
CRuby 3.4.13, CRuby 4.0.10, the flagged 4.0.10 frozen-string oracle and both
native targets. Live read-only GitHub HTTPS/TLS observation succeeds on all
five legs with the same semantic snapshot digest and no credential leak.

Issue: #20 — M4: Build native artifacts and verify full runtime parity on both
targets. Contract: [technical-spec §3, §7.1, §12](../technical-spec-v0.1.md),
[docs/native-artifacts-v1.md](../native-artifacts-v1.md),
pin/evidence [docs/pins/native-artifacts.json](../pins/native-artifacts.json)
and this directory. Optional MCP native artifact and other targets remain
NOT RUN (see bottom).

## Reproduction

- Date: 2026-12-24 (UTC). Source tree: git HEAD `47724f7a8b0a87a886faf5db6d5363f24da189dc` (base `origin/main`
  `c4e71edd9c57544af49ed480594e4d75ce8d9d61`) with `source_dirty=0` (clean committed source tree at capture; the following
  evidence commit changes only docs/evidence).
  Source provenance is bound by the per-file manifest
  [`source-manifest.txt`](2026-12-24-native-artifacts/source-manifest.txt)
  (`source-manifest.sha256` digest `cc5deb66b15f7bd6cdb0f0f94ffec6ec24d7e3ab39cdceb800f7a17a6b87d201`), recorded by every target build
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
  `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`.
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
  `docs/dan.config.example.yaml`, `test/fixtures/config/invalid/yaml-alias.yaml`,
  and executable custom-rule fixtures staged at the identical absolute path
  `/tmp/dan-native-matrix/rules/*` on every leg. Clean native runs used
  `env -i` from an unrelated working directory with no Ruby on PATH.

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
  SOURCE_COMMIT=47724f7a8b0a87a886faf5db6d5363f24da189dc SOURCE_DIRTY=1 \
  experiments/native-artifacts/build_artifacts.sh \
    --spinel /root/.local/spinel-2026.11.29/bin/spinel \
    --outdir /tmp/dan-native-linux'
gh auth token | ssh taisan-vps \
  'cd /tmp/dan-issue-20-src && SOURCE_COMMIT=47724f7a8b0a87a886faf5db6d5363f24da189dc SOURCE_DIRTY=1 \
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
schema set; no source checkout and no Ruby runtime are needed on the clean
runtime.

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
[`macos-arm64/dylib-manifest.txt`](2026-12-24-native-artifacts/macos-arm64/dylib-manifest.txt)
and
[`linux-x86_64/ldd-manifest.txt`](2026-12-24-native-artifacts/linux-x86_64/ldd-manifest.txt).

### Artifact SHA256 (exact executed binaries)

macOS arm64 (macOS 26.7.1 arm64, Spinel 2026.11.29 / 355f03cb):

| Artifact | SHA256 |
| --- | --- |
| `dan` | `e2425690aa3c24d6e140dc469871e9913688a8090986f17d8028f33a01772d8f` |
| `dan-selector` | `835909a7e864b1cf121f04d5ef7acd773858f940cd4267ed1ae792b42c2fda90` |
| `github-smoke` | `a628e50ef37bf9caec5a1dc9b462f88fef4d44d988dd7916a00d89aa44423486` |
| `rules/echo_rule` | `655d8762117f3cd5c6ae6f36fd9982f6cc94e84f725b59c1dbb4fe858e54b4f6` |
| `rules/crash_rule` | `b17b075a23c6d151a21181cafd0b4cef8e7ab89c77ec163237ace6985af5401b` |
| `rules/malformed_rule` | `a13f156e688472b861f6edbb7c4e45df92a5712d416b5d366e5c6c0c331c1657` |
| `rules/hang_rule` | `a5192664c736505aaacd11e3ead7eaafaacaef5dbc6c34a9f5727110de8986e2` |
| `rules/stubborn_rule` | `037abd5ebab3e017fe2d20a85fa765f974b9f1f6615c671e0f6d44fad9a67cbd` |

Linux x86-64 (Ubuntu 24.04.5 x86-64, Spinel 2026.11.29 / 355f03cb):

| Artifact | SHA256 |
| --- | --- |
| `dan` | `59d714d3fdd72211e149afc945e1f0ddecb90768a749ac74454a8dece69507e0` |
| `dan-selector` | `91540d6ae0a034fdf35383e11ff27d4c97b892c8507eaa1f37a153082eee5a40` |
| `github-smoke` | `8bd1c625925d87d7e399b609b2525fc1ede4be936e67d7289b7653700cea297a` |
| `rules/echo_rule` | `895425a55eedc2dbcae35a38aa29ebc7aec91b1bb2e0ee73538a6f3371eb2ffc` |
| `rules/crash_rule` | `18fa50dffd8f72cc985713ad4fe83be702baefe99613b76a1fc0cc74e216f957` |
| `rules/malformed_rule` | `2fa6a63f0a16a5195eda0bd91f107af39f0b2af66bce593e9fde37067a022390` |
| `rules/hang_rule` | `79f6c126947f7e8932d45055dd3518a58dc9c2732dbb563b10d4a27a7bcc1857` |
| `rules/stubborn_rule` | `9e499ef58e5af07e4a0190a3394e50d29fc86239cf4386e79f65deebac5f3e59` |

## Observed results

Each leg records its runtime/version/hash, OS/arch, artifact SHA256, command,
logs and review state in `legs` of the evidence pin; every `*.stdout`
canonical file below is byte-identical across all five legs (18 files per
leg, `parity.txt`).

| Check | Expected | Actual | Result | Evidence |
| --- | --- | --- | --- | --- |
| Pinned-Spinel compile, macOS arm64 | `dan`, `dan-selector`, `github-smoke`, 5 rule fixtures compile with 355f03cb | all 8 compiled, schemas packaged, artifact hashes recorded | PASS | [`macos-arm64/compile-logs/`](2026-12-24-native-artifacts/macos-arm64/compile-logs), [`artifact-sha256.txt`](2026-12-24-native-artifacts/macos-arm64/artifact-sha256.txt) |
| Pinned-Spinel compile, Linux x86-64 | same 8 artifacts compile with 355f03cb | all 8 compiled, schemas packaged, artifact hashes recorded | PASS | [`linux-x86_64/compile-logs/`](2026-12-24-native-artifacts/linux-x86_64/compile-logs), [`artifact-sha256.txt`](2026-12-24-native-artifacts/linux-x86_64/artifact-sha256.txt) |
| YAML safe config + JSON validation (`validate-config`) | exit 0, canonical output; invalid alias, duplicate YAML key, unsafe tag and duplicate JSON key each fail 65 with diagnostic | identical bytes across all 5 legs; all four invalid fixtures exit 65 | PASS | `validate-config.stdout`, `validate-invalid-alias.stdout`, `validate-dup-yaml-key.stdout`, `validate-unsafe-tag.stdout`, `validate-dup-json-key.stdout` in every leg dir |
| CLI selection/explain/replay | exit 0, canonical record/replay/explain; replay recomputes retained record | byte-identical across CRuby 3.4.13/4.0.10/oracle/macOS native/Linux native | PASS | `select.stdout`, `explain.stdout`, `replay.stdout` in every leg dir |
| Custom rules: working echo + slow/crashed/malformed/stubborn | echo PASS record; crash exit 3, malformed output, hang 150 ms limit, stubborn TERM-ignoring 100 ms limit all fail closed to UNKNOWN/no candidate with bounded cleanup | byte-identical records across all 5 legs; each failure scenario selected zero candidates and readiness UNKNOWN; elapsed <= 10 s bound | PASS | `custom-{echo,crash,malformed,hang,stubborn}.stdout` in every leg dir |
| Taisan selector binary wire + sidecar | valid response + mode-0600 sidecar; invalid policy revision and expired/out-of-bound deadlines rejected fail-closed | byte-identical response, sidecar and failure responses across all 5 legs | PASS | `selector.stdout`, `selector-sidecar.stdout`, `selector-invalid-policy.stdout`, `selector-expired-deadline.stdout`, `selector-deadline-beyond-bound.stdout` in every leg dir |
| Clean-runtime execution (native legs) | `env -i`, no Ruby on PATH, unrelated cwd, packaged sibling schemas | all commands pass; schemas resolve from executable sibling; no Ruby dependency | PASS | `native-macos-arm64/leg.txt`, `native-linux-x86_64/leg.txt` |
| Dynamic library policy | only approved system + OpenSSL 3 dependencies; no CRuby/libruby | manifests match documented policy on both targets | PASS | target `dylib-manifest.txt` / `ldd-manifest.txt` |
| Live GitHub HTTPS/TLS read-only smoke | complete schema-valid snapshot; same semantic digest; token not leaked | issue count 25, dependency count 35, coverage complete, schema valid, token_leaked=false, semantic digest `87e7eee7c1de293f03dd15bb50709d33cf7d486505f77f729a67bcdd97a4d9b4` identical on all 5 legs | PASS | `github-smoke.json` in every leg dir |
| Byte parity matrix (CRuby 3.4.13 / 4.0.10 / oracle / macOS native / Linux native) | every canonical file identical across legs | all 18 files × 5 legs match; `compare_legs.sh` exit 0 | PASS | [`parity.txt`](2026-12-24-native-artifacts/parity.txt), leg dirs |
| Full suite CRuby 4.0.10 + pinned ruby-mcp | 0 failures/errors | 662 runs, 11222 assertions | PASS | [`cruby-4.0.10-full-tests.log`](2026-12-24-native-artifacts/cruby-4.0.10-full-tests.log) |
| Full suite CRuby 3.4.13 + pinned ruby-mcp | 0 failures/errors | 662 runs, 11222 assertions | PASS | [`cruby-3.4.13-full-tests.log`](2026-12-24-native-artifacts/cruby-3.4.13-full-tests.log) |
| Full suite CRuby 4.0.10 frozen-string oracle + pinned ruby-mcp | 0 failures/errors | 662 runs, 11222 assertions | PASS | [`cruby-4.0.10-frozen-oracle-full-tests.log`](2026-12-24-native-artifacts/cruby-4.0.10-frozen-oracle-full-tests.log) |
| Syntax check all shipped Ruby files | every `ruby -c` clean | all 104 shipped Ruby files + Rakefile/Gemfile/gemspec clean | PASS | [`syntax-check.log`](2026-12-24-native-artifacts/syntax-check.log) |

The clean-runtime native legs also prove fail-closed retention of the
frozen contracts: duplicate YAML keys/aliases/unsafe tags/duplicate JSON keys
still fail through the pure-Ruby parser; custom-rule failure/UNKNOWN never
selects candidates; selector policy mismatch and invalid deadlines emit only
validated failure responses; no token appears in any output. Every target
build and matrix leg also records the same source commit, dirty marker and
source manifest digest (`cc5deb66b15f7bd6cdb0f0f94ffec6ec24d7e3ab39cdceb800f7a17a6b87d201`), binding the evidence to the exact source
tree.

## Review state

- Pre-PR independent manifest review: **PENDING (to be recorded before PR creation)** (recorded in the PR).
- Automated PR review and CI status are tracked in the pull request after this
  evidence capture; unrun checks are NOT RUN, never PASS.
- Evidence freshness: the matrix legs and full-suite logs above were
  regenerated from the clean source tree recorded by `source-manifest.txt`
  (`cc5deb66b15f7bd6cdb0f0f94ffec6ec24d7e3ab39cdceb800f7a17a6b87d201`, `47724f7a8b0a87a886faf5db6d5363f24da189dc` with `source_dirty=0`); artifact hashes and source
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
