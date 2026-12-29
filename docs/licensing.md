# Licensing

Status: **updated by issue #69 (2026-12-29)** to align Dan with the TTBC
licensing convention and record the pre-publication audit resolution.

## Project license

Original Dan code and documentation are licensed under **MIT OR
Apache-2.0** (dual licensing; either license at the user's option).

- Copyright notice: `Copyright (c) 2026 TTBC`.
- License texts: [LICENSE-MIT](../LICENSE-MIT) and
  [LICENSE-APACHE](../LICENSE-APACHE).
- RubyGems metadata: `spec.licenses = ["MIT", "Apache-2.0"]` in
  `dan.gemspec`; both SPDX identifiers are reported in the built gem
  metadata.
- Contributions are inbound under the same dual license.
- The TTBC/taisan convention is `LICENSE-MIT` + `LICENSE-APACHE`; the
  unmodified Apache License 2.0 text retains its standard appendix
  placeholder and is not TTBC-authored text.

The hero illustration `assets/dan-hero.png` is separately licensed and
excluded from the project license; see [assets/LICENSE.md](../assets/LICENSE.md).

## Vendored Taisan selector schema

`schemas/taisan.selector-protocol.v1.schema.json` is a byte-identical copy
of `docs/selector-protocol.schema.json` from public
[`ttbc-dev/taisan`](https://github.com/ttbc-dev/taisan) at commit
`482ce118eccfb17b48d9b8c754fac2d00c8468f0` (`SHA256
aaffbbb820f338ee0faff9bfebeeba10ee4057fd14da595febec33996919415f`).

- Taisan's README and `Cargo.toml` declare the project license as
  **MIT OR Apache-2.0**; no per-file or schema-specific license exception
  was found at the pinned revision.
- Copyright holder per upstream `LICENSE-MIT`: `Copyright (c) 2026 Shimpei
  Takamatsu`.
- The upstream license texts are reproduced under
  [`licenses/taisan-MIT.txt`](../licenses/taisan-MIT.txt) and
  [`licenses/taisan-Apache-2.0.txt`](../licenses/taisan-Apache-2.0.txt).
- Origin, pin and license metadata are recorded in
  [docs/pins/taisan-selector-protocol.json](pins/taisan-selector-protocol.json).
  The schema bytes were not changed by the licensing work.

## Embedded native binary components (M-05)

The pinned Spinel toolchain (`2026.11.29`, commit
`355f03cb3c2b2fa2ce345dce8986419a0e8b815d`) compiles Dan's Ruby source into
AOT native executables. Read-only inspection of the pinned Spinel source
tree (`~/.local/src/spinel-2026.11.29`, commit `355f03cb`) and an actual
built macOS artifact (`/tmp/dan-native-macos/dan-selector`, built from source
commit `6ee8e137be64b2836f9115d2176576c476077dcc`) confirmed embedded runtime
code:

- `nm` shows Spinel runtime symbols (`_sp_gc_*`, `_sp_alloc_*`,
  `_sp_bigint_*`, `_sp_json_*`, `_re_mrb`, `_mrb_utf8_scan.lead`, etc.);
  `lib/libspinel_rt.a` contains `re_compile.o`, `re_exec.o`, `re_utf8.o`,
  `unicase.o`, `sp_bigint.o`, `sp_dtoa.o` and the other Spinel runtime
  objects; `packages/json/sp_json.o` is linked because Dan requires `json`.
- `otool -L` on the macOS binary lists only `/usr/lib/libSystem.B.dylib`
  and the host OpenSSL 3 pair (`libssl.3.dylib`, `libcrypto.3.dylib`).
  OpenSSL is an external dynamic dependency and is not bundled; it is not
  redistributed by Dan.
- Required notices: Spinel MIT (`licenses/spinel-MIT.txt`), mruby MIT for
  the mruby-regexp/bigint/dtoa/unicode-table portions
  (`licenses/mruby-MIT.txt`), and Spinel's bundled json package (Spinel MIT;
  ruby/json license texts under `licenses/ruby-json-*.txt` retained for
  completeness because the implementation follows ruby/json 2.18.0 behavior
  and layout). See [NOTICE](../NOTICE) and [THIRD_PARTY.md](../THIRD_PARTY.md).

Build-only dependencies (Spinel compiler with libprism/RBS, CRuby, RubyGems,
minitest, rake) are not embedded or redistributed.

## Package layout

The source tree includes both project license texts, `NOTICE`,
`THIRD_PARTY.md`, `licenses/**` and all reproducibility evidence.

The user-facing gem uses a deliberate allowlist in `dan.gemspec`:

- runtime code: `lib/**/*.rb`, `exe/*`, `schemas/**/*.json`;
- legal/notice files: `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`,
  `THIRD_PARTY.md`, `licenses/**/*`;
- user-facing documentation: `README.md`, `docs/licensing.md` and the
  runtime contract/usage/spec documents listed in `dan.gemspec`;
- `toolchain.json`.

Internal audit reports, result/evidence files (`docs/results/**`), internal
pin records including `docs/pins/**`, release/packaging working procedures
(`docs/release-v0.1.md`, `docs/distribution-v0.1.md`),
`docs/spinel-upstream-tracker.md`, `docs/examples/**`, tests, experiments
and CI files are excluded from the gem. They remain in the source tree for
reproducibility.

Both user native archives (`macos-arm64`, `linux-x86_64`) contain the same
project license texts, `NOTICE`, `THIRD_PARTY.md` and `licenses/**` in
addition to the executables, frozen `schemas/`, `README.md`, `USAGE.md`,
runtime contracts, example config and `PROVENANCE.json`.

## Verification and limits

- `test/test_licensing.rb` verifies source-tree legal files, license
  metadata, pin attribution, schema SHA256 and gem allowlist/exclusions.
- `experiments/release/smoke_distribution.py` verifies the built gem and
  both native archives contain the required legal/notice files and metadata.
- No license condition requires changing the frozen schema bytes.
- Repository publication, tag/release creation and any history rewrite remain
  separate maintainer-approved actions; see the audit addendum
  [docs/results/2026-12-29-pre-publication-audit-addendum.md](results/2026-12-29-pre-publication-audit-addendum.md).
