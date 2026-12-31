# Third-party provenance and notices

This document records material copied into, vendored into, or embedded in
distributed Dan artifacts. Original Dan code and documentation are licensed
under **MIT OR Apache-2.0** (Copyright (c) 2026 TTBC); see
[LICENSE-MIT](LICENSE-MIT), [LICENSE-APACHE](LICENSE-APACHE) and
[NOTICE](NOTICE). Third-party components keep their own copyright and
license terms and are not dual-licensed under the project license.

Exact third-party license texts are shipped under [`licenses/`](licenses/)
and in the Ruby gem and both user native archives. Detailed licensing
decisions and verification are in [docs/licensing.md](docs/licensing.md).

## Vendored files

| Component | Upstream URL and revision | Local path | Original copyright / license | Notice text | Modifications |
| --- | --- | --- | --- | --- | --- |
| Taisan Stateless external Selector protocol schema v1 | `https://github.com/ttbc-dev/taisan` @ `482ce118eccfb17b48d9b8c754fac2d00c8468f0`, `docs/selector-protocol.schema.json` | `schemas/taisan.selector-protocol.v1.schema.json` | Copyright (c) 2026 Shimpei Takamatsu; MIT OR Apache-2.0 (project license at the pinned revision; no schema-specific exception found) | `licenses/taisan-MIT.txt`, `licenses/taisan-Apache-2.0.txt` | None; byte-identical vendored copy (SHA256 `aaffbbb820f338ee0faff9bfebeeba10ee4057fd14da595febec33996919415f`). Origin and pin are recorded in [docs/pins/taisan-selector-protocol.json](docs/pins/taisan-selector-protocol.json) and point to upstream public material. |

## Embedded in distributed native binaries (not copied into this repository)

Dan's native executables are compiled from Dan's Ruby source with the pinned
Spinel toolchain (tag `2026.11.29`, commit
`355f03cb3c2b2fa2ce345dce8986419a0e8b815d`). Inspection of the pinned Spinel
source tree and the built binaries (`nm` symbols such as `_sp_gc_*`,
`_sp_bigint_*`, `_sp_json_*`, `_re_mrb`, `_mrb_utf8_scan.lead` and
`libspinel_rt.a` object membership) confirms that the following runtime
components are statically compiled into the executables. They are not
separately linked dynamic libraries.

| Component | Upstream URL and revision | Embedded parts | Original copyright / license | Notice text | Modifications |
| --- | --- | --- | --- | --- | --- |
| Spinel runtime core and builtins | `https://github.com/matz/spinel` @ `355f03cb3c2b2fa2ce345dce8986419a0e8b815d` (tag `2026.11.29`) | `libspinel_rt.a` runtime objects (`sp_*.c`, GC/allocator/IO/proc/etc.) and builtins compiled into the generated C | Copyright (c) 2024- Yukihiro Matsumoto (matz@ruby.or.jp); MIT | `licenses/spinel-MIT.txt` | None to upstream runtime; Spinel build configuration applies. |
| mruby-derived runtime portions | `https://github.com/mruby/mruby` (carried in the pinned Spinel tree; no separate revision pin is recorded by Spinel `355f03cb`) | `lib/regexp/**` (mruby-regexp engine and Unicode tables; Spinel adaptation shim is Spinel-authored), `lib/sp_bigint.c`, `lib/sp_bigint.h`, `lib/mruby_shim.h`, `lib/sp_dtoa.c`, `lib/sp_dtoa.h` (mruby `fp_uscale`-derived), `lib/sp_unicase_map.inc` (Unicode table data) | Copyright (c) 2010- mruby developers; MIT | `licenses/mruby-MIT.txt` | Spinel-local adaptations/renames and shims as present in the pinned Spinel source; no Dan modifications. |
| Spinel bundled `json` package | `https://github.com/matz/spinel` @ `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`, `packages/json/**` | Spinel-authored binding `packages/json/json.rb` and C implementation `packages/json/sp_json.c` / `sp_json.h`, linked when Dan requires `json` | Copyright (c) 2024- Yukihiro Matsumoto (matz@ruby.or.jp); MIT | `licenses/spinel-MIT.txt`; `licenses/ruby-json-COPYING.txt`, `licenses/ruby-json-BSDL.txt`, `licenses/ruby-json-LEGAL.txt` | Spinel implementation follows ruby/json 2.18.0 parser/generator behavior and layout; no ruby/json source files are copied at this pin. The ruby/json notices are retained for completeness and attribution. |

## External and build-only dependencies (not embedded or redistributed)

| Dependency | Role | Redistribution status |
| --- | --- | --- |
| OpenSSL 3 (`libssl`, `libcrypto`) | External dynamic library required at runtime by the native executables for HTTPS/TLS; resolved from the host (`/opt/homebrew/opt/openssl@3` on macOS, system OpenSSL 3 on Ubuntu Linux) | Not bundled, copied or statically linked. The host installation's own license applies. |
| Spinel compiler (`bin/spinel`, with libprism and RBS) | Build-time compiler | Not embedded in or distributed with the gem or user native archives. |
| CRuby, RubyGems/Bundler, minitest, rake | Development/test toolchain | Not bundled; development dependencies only. |
| `aot_mcp` (renamed from `ruby-mcp`) | Optional external library (`https://github.com/ttbc-dev/aot_mcp`) for `exe/dan-mcp` when supplied on the Ruby load path | Not vendored, copied or bundled; no runtime gem dependency and no native MCP artifact in v0.1. |
| Taisan executable | External optional integration runtime for `dan-selector` | Not vendored, copied or bundled. |

## Separately licensed artwork

`assets/dan-hero.png` is excluded from the project's MIT OR Apache-2.0
licenses. Its usage terms are in [assets/LICENSE.md](assets/LICENSE.md).

## Verification

`test/test_licensing.rb` checks that both project license texts, the notice
and provenance files, all third-party license texts, and the vendored schema
attribution/pin are present in the source tree and in the gem file list.
`experiments/release/smoke_distribution.py` checks the same legal files in
the actual built gem and in both native archives.
