# Experiment result: M0 — Dan-specific native API capability matrix

Status: **PASS on macOS arm64 and Linux x86-64** for every probed
capability under the pinned Spinel (2026.11.29 / 355f03cb): YAML safe-data
parsing, HTTPS/TLS + auth failure, canonical JSON + SHA256 byte parity,
file IO, explicit-argv spawn with cleared-environment allowlist, bounded
pipes, monotonic deadlines, and process-group cleanup.

Issue: #5 — M0: Validate Dan-specific native APIs and choose adapter
boundaries. Decisions this feeds: D-01 (single Ruby Core under Spinel),
D-03 (external-process custom rules), D-04 (safe YAML config).

## Reproduction

- Date, host (macOS leg): 2026-12-18/19, macOS arm64 (Darwin 25.6.0), 8 GB RAM.
- Host (Linux leg): `taisan-vps` (Ubuntu 24.04.5 LTS, x86-64, 8 vCPU, 24 GB).
  The pinned toolchain was built from the same source checkout used for the
  macOS install (`~/.local/src/spinel-2026.11.29`, `git describe` =
  `2026.11.29`) with Ubuntu's `ruby 3.2.3` driving codegen, `make -j8 &&
  make install PREFIX=$HOME/.local/spinel-2026.11.29`; built binary:
  `spinel 2026.11.29 (355f03cb) [gcc 13.3.0 (cc)]`, sha256
  `388ae403…8b5f6c` ([toolchain-sha256.txt](2026-12-19-native-api-probe/spinel-linux-x86_64/toolchain-sha256.txt),
  [toolchain-build.log](2026-12-19-native-api-probe/spinel-linux-x86_64/toolchain-build.log)
  — abridged excerpt; the full build log was not preserved).
- Toolchain pins: repo `toolchain.json` — Spinel tag `2026.11.29` → commit
  `355f03cb3c2b2fa2ce345dce8986419a0e8b815d` at
  `$HOME/.local/spinel-2026.11.29`. `spinel --version` output is captured in
  each leg's `leg.txt`. The ambient PATH `spinel` (b3719ce6) was never used.
- Probe sources + driver: [experiments/native-api/](../../experiments/native-api/).
  Exact commands (identical per leg):

```sh
experiments/native-api/run_probes.sh --leg cruby34 --outdir docs/results/2026-12-19-native-api-probe
experiments/native-api/run_probes.sh --leg cruby40 --outdir docs/results/2026-12-19-native-api-probe
experiments/native-api/run_probes.sh --leg oracle  --outdir docs/results/2026-12-19-native-api-probe
experiments/native-api/run_probes.sh --leg spinel  --outdir docs/results/2026-12-19-native-api-probe
# linux leg: same tree rsynced, --leg spinel only (native parity leg)
```

- Run legs: `cruby34` = CRuby 3.4.13 (mise), `cruby40` = CRuby 4.0.10 (mise,
  development runtime), `oracle` = CRuby 4.0.10 with
  `RUBYOPT=--enable-frozen-string-literal` (semantic oracle per
  toolchain.json), `spinel` = pinned-compiler native binaries.
- Evidence freshness: p01, p05 and p08 were modified after the first
  capture (review fixes: expected rejection classes, non-destructive shell
  payload in a private tmpdir, verified group kill and liveness). Their
  run logs, spinel compile logs and artifact hashes were re-generated on
  2026-12-19 on all five legs from the current probe sources; every other
  probe's logs are from the original runs.
- Input provenance: all inputs are authored synthetic fixtures (YAML vectors,
  JSON vectors, a dan.rule/v1-shaped request). Network checks hit real public
  endpoints: `api.github.com` (200 anonymous, 401 on an intentionally invalid
  token — no real credential anywhere) and `expired.badssl.com` /
  `self-signed.badssl.com` (certificate-failure injection).

## Observations — per-capability matrix

Legs: `34` = CRuby 3.4.13, `40` = CRuby 4.0.10, `ora` = 4.0.10 oracle,
`S-mac` = Spinel native macOS arm64, `S-lin` = Spinel native Linux x86-64.

| Capability (probe) | 34 | 40 | ora | S-mac | S-lin | Evidence |
| --- | --- | --- | --- | --- | --- | --- |
| YAML safe-data parse (p01) | PASS | PASS | PASS | PASS | PASS | [logs](2026-12-19-native-api-probe/) |
| Canonical JSON + SHA256 (p02) | PASS | PASS | PASS | PASS | PASS | identical digests on all five legs |
| HTTPS/TLS + auth (p03) | PASS | PASS | PASS | PASS | PASS | real endpoints on both OSes |
| File IO (p04) | PASS | PASS | PASS | PASS | PASS | |
| Explicit-argv spawn + env allowlist (p05) | PASS | PASS | PASS | PASS | PASS | secret marker absent in child |
| Bounded pipes, dan.rule/v1 shape (p06) | PASS | PASS | PASS | PASS | PASS | oversize/malformed/EOF/exit/deadline all fail closed |
| Monotonic deadline, TERM→KILL (p07) | PASS | PASS | PASS | PASS | PASS | kill escalation reaps TERM-ignoring child on both OSes |
| Process-group cleanup (p08) | PASS | PASS | PASS | PASS | PASS | grandchild reaped, ESRCH-verified |

### Divergences observed (CRuby ↔ Spinel, both honest statuses)

| Check | CRuby | Spinel native | Impact for Dan |
| --- | --- | --- | --- |
| invalid UTF-8 YAML | `Psych::SyntaxError` | `Encoding::CompatibilityError` | error taxonomy differs — classify "parse failure", not a specific class |
| child env after `unsetenv_others` | adds `__CF_USER_TEXT_ENCODING` (macOS) | no OS-injected vars | env allowlist is bounded either way; OS-injected keys must be tolerated, never treated as leaked secrets |

### Blocked/limited API surfaces found

| Surface | Observation | Consequence |
| --- | --- | --- |
| `Integer(ARGV[0] || "…")` (inline `\|\|`-inside-call) | COMPILE-FAIL on pin 355f03cb (`sp_String*` passed where `const char*` expected); two-step form compiles | code-shape constraint, not a blocked API — documented for adapter authors |
| `trap("TERM","IGNORE")` before sleep | compiles and is honored (verified); a TERM delivered during child startup can predate trap registration — the ARMED handshake removed the flake | deadline enforcement must handshake or tolerate early-TERM death; both handled |
| HTTPS artifact linkage | `p03_https_tls` links `/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib` + `libcrypto.3.dylib` on macOS ([dylib-manifest](2026-12-19-native-api-probe/spinel-darwin-arm64/dylib-manifest.txt)) and `libssl.so.3` + `libcrypto.so.3` on Linux ([ldd-manifest](2026-12-19-native-api-probe/spinel-linux-x86_64/ldd-manifest.txt)); every non-OpenSSL probe links only `libSystem.B.dylib` / libc+libm+ld | TLS pulls an OpenSSL dylib dependency on both OSes — dynamic-library policy must explicitly admit the libssl/libcrypto pair or the HTTPS capability moves to a host adapter |

### Artifact hashes (spinel legs)

- macOS arm64: [artifact-sha256.txt](2026-12-19-native-api-probe/spinel-darwin-arm64/artifact-sha256.txt)
- Linux x86-64: [artifact-sha256.txt](2026-12-19-native-api-probe/spinel-linux-x86_64/artifact-sha256.txt)

— one SHA256 per compiled probe/tool binary. Compile logs per probe are in
the same directory (`*.compile.log`).

## Compatibility and maintenance cost

- **YAML**: Spinel `psych` is a pure-Ruby subset parser, not libyaml. All
  Dan-required safe-load semantics verified (aliases off by default,
  `!ruby/*` tags rejected, symbol scalars rejected, invalid UTF-8 rejected,
  `safe_load_file` works). Recorded behaviors the **config validator must
  own** because the parser will not enforce them: duplicate keys are
  last-wins silently; multi-document input raises under CRuby and must be
  rejected by Dan's schema step regardless of parser; `2026-01-15` bare date
  scalars raise `DisallowedClass` unless `Date` is permitted — keep them
  unpermitted and document that Dan config uses strings.
- **HTTPS**: `net` package is HTTP/1.1 only, no proxy, no redirect
  following, no connection pooling beyond a session. That covers read-only
  GitHub GETs with explicit pagination; anything more is out of scope for
  v0.1. TLS verification is real against the OS trust store.
- **Subprocess**: `spawn` with `unsetenv_others: true`, `pgroup: true`,
  pipes, `IO.select`-driven bounded reads, `CLOCK_MONOTONIC` deadlines and
  group kill all work natively — the dan.rule/v1 external-process design is
  **viable under the pin**; no outer host adapter is required on
  correctness grounds.
- **Pinned-defect constraint**: probes avoid the R01 `Set#select` dispatch
  shape (defect present on 355f03cb, fixed upstream at 22e95820 — outside
  this issue's pin). Any future Dan code must keep avoiding it until a
  reviewed pin bump.

## Bounded conclusion

Proven on macOS arm64 and Linux x86-64 under the pinned Spinel: every
capability Dan's v0.1 adapters need exists and matches CRuby semantics on
all probed vectors — including the hostile cases (oversize output,
malformed JSON, early EOF, nonzero exit, deadline expiry, orphaned
grandchildren, bad certificates, invalid tokens, YAML object
construction). Canonical digests are byte-identical across all five legs.
Remaining unverified: real GitHub API pagination semantics (tracked by
#13) and Taisan wire mapping (#17/#18). Adapter-boundary decisions are
recorded in [docs/adapter-boundary-notes.md](../adapter-boundary-notes.md).

Statuses: PASS / FAIL / COMPILE-FAIL / TIMEOUT / NOT RUN — every cited
artifact resolves to a git-tracked file.
