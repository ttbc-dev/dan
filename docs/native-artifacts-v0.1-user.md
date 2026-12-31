# Native artifacts v1 — runtime contract for the v0.1.1 archive

This file is included in the Dan v0.1.1 native distribution archives. It
describes the runtime and dynamic-library contract for the executables you
received.

## Packaged layout

```text
dan
dan-selector
schemas/                  frozen dan.*.v1 JSON schemas (sibling layout)
LICENSE-MIT
LICENSE-APACHE
NOTICE
THIRD_PARTY.md
licenses/                 third-party license texts and notices
README.md
USAGE.md
docs/cli-v1.md
docs/taisan-selector-v1.md
docs/native-artifacts-v1.md
docs/licensing.md
docs/dan.config.example.yaml
PROVENANCE.json
```

`dan` and `dan-selector` are AOT-distributed, dynamically linked native
executables. The archive contains no verification-only tooling, compiled
test fixtures, build logs or evidence files. The embedded Spinel and
mruby-derived runtime notices are in `NOTICE`, `THIRD_PARTY.md` and
`licenses/`; OpenSSL 3 is an external host dynamic dependency, not bundled.

`Dan::Schema.schema_root` resolves the complete sibling `schemas/` directory
beside the executable first (checking for the complete frozen set), then a
compile-time source fallback. It never resolves schemas through the current
working directory, and a partial directory is ignored.

## Approved dynamic libraries

No artifact links CRuby, libruby, gems, an in-process LLM or MCP libraries.
The only non-system dependency admitted is OpenSSL 3 for HTTPS/TLS. Only the
exact paths below are approved; any other dynamic library is unsupported.

| Target | Approved library paths |
| --- | --- |
| `macos-arm64` | `/usr/lib/libSystem.B.dylib`, `/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib`, `/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib` |
| `linux-x86_64` | `/lib/x86_64-linux-gnu/libc.so.6`, `/lib/x86_64-linux-gnu/libm.so.6`, `/lib/x86_64-linux-gnu/libssl.so.3`, `/lib/x86_64-linux-gnu/libcrypto.so.3`, `/lib64/ld-linux-x86-64.so.2` |

A host without the OpenSSL 3 pair cannot run the HTTPS-capable artifacts.

## Provenance

`PROVENANCE.json` records the source commit, clean-source marker, source
manifest digest, pinned compiler version/hash, and the SHA256 of every
packaged file including both executables and the frozen schemas.

## Scope

v0.1.1 supports `macos-arm64` and `linux-x86_64` only. Other native targets
and the optional MCP native artifact are not part of this release.
