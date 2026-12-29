# Native Artifacts v1 — pinned Spinel, packaging and clean-runtime policy

Status: **Frozen for v0.1 by issue #20**. This document records the native
artifact contract for the initial targets (`macos-arm64`, `linux-x86_64`),
the approved outer host dependencies, dynamic-library policy and the
clean-runtime verification matrix. The machine-readable evidence/hash record
is [docs/pins/native-artifacts.json](pins/native-artifacts.json) and the
executed v0.1.0 results are in
[docs/results/2026-12-26-native-artifacts.md](results/2026-12-26-native-artifacts.md).
Ruby 4.1 migration evidence is in
[docs/results/2026-12-30-ruby-4.1-verification.md](results/2026-12-30-ruby-4.1-verification.md)
and [docs/pins/ruby-4.1-verification.json](pins/ruby-4.1-verification.json).
Source pins live in [toolchain.json](../toolchain.json).

## Toolchain pin

- Compiler: Spinel tag `2026.11.29`, commit
  `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`.
- Runtime contract: one explicit Ruby Core source, CRuby 3.4.x/4.0.x/4.1.x
  compatibility matrix (`3.4.13`, `4.0.10`, `4.1.0`) and the flagged 4.1.0
  frozen-string-literal oracle (v0.1.0 historically used 4.0.10 as oracle and
  its pinned Spinel artifacts remain unchanged). No runtime engine branches or
  metaprogramming.
- Compiler upgrades require their own cross-runtime regression evidence; do
  not silently move this pin. The advisory upstream compatibility lane
  ([upstream-compatibility.md](upstream-compatibility.md)) uses the explicit
  `--experimental-compiler` / `--offline` harness options to test uncommitted
  upstream SHAs without modifying this pin or the strict default behavior.

## Artifacts

Each target bundle contains the mandatory executables, the verification
driver and compiled executable custom-rule fixtures:

```text
dan
dan-selector
github-smoke              verification-only clean-runtime GitHub smoke
schemas/                  frozen dan.*.v1 JSON schemas (sibling layout)
rules/echo_rule
rules/crash_rule
rules/malformed_rule
rules/hang_rule
rules/stubborn_rule
```

`experiments/native-artifacts/build_artifacts.sh` builds the bundle with one
pinned Spinel binary and copies the complete schema set beside the
executables. The user-facing distribution archives built by
`experiments/release/build_native_distribution.sh` also include
`LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/**`
and `docs/licensing.md`; the verification-only harness bundle above is not a
user archive. The compiled binaries embed Spinel and mruby-derived runtime
code; required notices are in `NOTICE`, `THIRD_PARTY.md` and `licenses/`.
OpenSSL 3 is an external host dynamic dependency, not bundled. `Dan::Schema.schema_root` resolves the executable-sibling
`schemas/` first (checking for the complete frozen set), then a repository
fallback; it never resolves schemas through the current working directory,
and a partial directory is ignored. Artifacts are AOT-distributed and
dynamically linked, not statically linked.

## Approved outer host dependencies and dynamic-library policy

No artifact links CRuby, libruby, gems, an in-process LLM, or RubyMCP.
The only non-system dependency admitted is OpenSSL 3 for HTTPS/TLS:

| Target | Approved libraries | Policy |
| --- | --- | --- |
| `macos-arm64` | `/usr/lib/libSystem.B.dylib`, `/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib`, `/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib` | System libSystem plus the explicit Homebrew OpenSSL 3 pair; a host without Homebrew `openssl@3` cannot run HTTPS-capable artifacts. Custom-rule fixtures link only libSystem. |
| `linux-x86_64` | `libc.so.6`, `libm.so.6`, `/lib64/ld-linux-x86-64.so.2`, `libssl.so.3`, `libcrypto.so.3` | Ubuntu 24.04 glibc plus system OpenSSL 3 pair; custom-rule fixtures link only libc/libm/ld-linux. |

`otool -L` / `ldd` output is recorded per target beside the artifacts in
`docs/results/2026-12-26-native-artifacts/`. Any new dynamic library requires
an explicit policy update and evidence.

## Clean-runtime verification contract

The verification matrix (`experiments/native-artifacts/run_matrix.sh`) runs
the same controlled fixtures through:

- CRuby 3.4.13, CRuby 4.0.10, CRuby 4.1.0 and CRuby 4.1.0 with
  `RUBYOPT=--enable-frozen-string-literal`; and
- the native macOS arm64 and Linux x86-64 artifacts under `env -i` with no
  Ruby on PATH and an unrelated working directory.

Every leg exercises YAML/JSON safe-config validation (including an invalid
alias rejection), CLI select/explain/replay, a working external custom rule
and slow/crashed/malformed/stubborn custom-rule failures (UNKNOWN never
becomes PASS, bounded cleanup), Taisan selector response/sidecar bytes,
invalid policy rejection and a sanitized live GitHub HTTPS/TLS read-only
observation. The unchanged Spinel pin `2026.11.29` / `355f03cb` is verified
against CRuby 3.4.13/4.0.10/4.1.0 and the 4.1.0 oracle in the issue #72
evidence. Canonical stdout bytes are compared across all legs; artifact
SHA256, compiler/Ruby pins, OS/arch, commands, logs and review state are bound
in the evidence pin. `NOT RUN` legs are never recorded as PASS.

The optional MCP native artifact is **NOT RUN** under this pin: the pinned
ruby-mcp API surface is refused by Spinel `355f03cb` and MCP is optional for
v0.1 (see [docs/results/2026-12-23-mcp-consumer.md](results/2026-12-23-mcp-consumer.md)).
Cross-compilation, Windows and other architectures are out of scope.

## Reproduce

See
[experiments/native-artifacts/README.md](../experiments/native-artifacts/README.md)
and the exact commands in
[docs/results/2026-12-26-native-artifacts.md](results/2026-12-26-native-artifacts.md).
