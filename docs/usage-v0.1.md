# Dan v0.1.1 native distribution usage

This guide covers the native distribution archives
`dan-v0.1.1-macos-arm64.tar.gz` and `dan-v0.1.1-linux-x86_64.tar.gz`.
The Ruby gem (`dan-0.1.1.gem`) has the same CLI; its contract is in
`docs/cli-v1.md`.

## Contents

Each archive extracts to a single `dan-v0.1.1-<target>/` directory:

- `dan`, `dan-selector`: native executables (no Ruby runtime required);
- `schemas/`: the six frozen `dan.*.v1` JSON schemas;
- `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/`: project
  licenses and third-party notices;
- `README.md`, `USAGE.md`: overview and this guide;
- `docs/cli-v1.md`, `docs/taisan-selector-v1.md`,
  `docs/native-artifacts-v1.md`, `docs/licensing.md`: CLI, selector protocol,
  runtime/platform and licensing contracts;
- `docs/dan.config.example.yaml`: example configuration;
- `PROVENANCE.json`: source revision, compiler pin and SHA256 of every
  packaged file.

## Install and run

```sh
mkdir -p /tmp/dan && tar -xzf dan-v0.1.1-macos-arm64.tar.gz -C /tmp/dan
/tmp/dan/dan-v0.1.1-macos-arm64/dan version
/tmp/dan/dan-v0.1.1-macos-arm64/dan help
/tmp/dan/dan-v0.1.1-macos-arm64/dan validate-config --config /path/to/config.yaml
```

Selector protocol:

```sh
dan-selector --policy POLICY.json --snapshot SNAPSHOT.json \
  [--sidecar RECORD.json] < request.json
```

`Dan::Schema.schema_root` resolves the complete sibling `schemas/` directory
beside the executable first. No source checkout or working-directory layout
is used; a partial or unreadable schema directory fails closed.

## Runtime requirements

The native binaries are AOT-distributed and dynamically linked (not
statically linked). They need no Ruby runtime and do not link CRuby,
libruby, gems or MCP libraries.

| Target | Required system libraries |
| --- | --- |
| `macos-arm64` | `/usr/lib/libSystem.B.dylib`, `/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib`, `/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib` |
| `linux-x86_64` | `/lib/x86_64-linux-gnu/libc.so.6`, `/lib/x86_64-linux-gnu/libm.so.6`, `/lib/x86_64-linux-gnu/libssl.so.3`, `/lib/x86_64-linux-gnu/libcrypto.so.3`, `/lib64/ld-linux-x86-64.so.2` |

macOS arm64 requires Homebrew `openssl@3`; Linux x86-64 requires Ubuntu
24.04 glibc plus the system OpenSSL 3 pair. No other dynamic library is
supported.

## Other distribution forms

- Ruby gem: CRuby 3.4.x, 4.0.x or 4.1.x, no runtime gem dependencies. `aot_mcp` is
  optional; `dan` and `dan-selector` work without it, and `dan-mcp` exits
  with an explicit optional-dependency message when it is absent.
- Read-only GitHub observation is a library adapter
  (`Dan::Adapters::GitHub::Source`), not a `dan` CLI subcommand in v0.1.

## License

Original Dan code and documentation are licensed under **MIT OR
Apache-2.0** (either license at your option), Copyright (c) 2026 TTBC. See
`LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md` and `licenses/` in
the archive, and `docs/licensing.md`.
