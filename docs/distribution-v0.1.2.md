# Dan v0.1.2 distribution packaging and verification

Status: **PUBLISHED and post-publication verified (2026-12-31 UTC).** This
document is the v0.1.2 distribution procedure for the automated
release-candidate workflow. The strict dry-run (run `52915263090`) and
authorized release-draft run (`52917807881`) completed; see the publication
report [docs/results/2026-12-31-v0.1.2-publication.md](results/2026-12-31-v0.1.2-publication.md).
The published v0.1.1 procedure and evidence in
[docs/distribution-v0.1.1.md](distribution-v0.1.1.md) and all v0.1.0 records
remain historical and are not rewritten. Release checklist:
[docs/release-v0.1.2.md](release-v0.1.2.md). Release notes:
[docs/release-notes-v0.1.2.md](release-notes-v0.1.2.md). Automated workflow
and operator commands: [docs/release-candidate.md](release-candidate.md).

No tag, GitHub Release, asset upload, RubyGems publication or repository
visibility/security-setting change is performed by this procedure before
explicit maintainer approval of the exact candidate bytes.

## Distribution artifacts

| Artifact | Form | Contents |
| --- | --- | --- |
| GitHub source | repository tree at the approved `v0.1.2` tag | committed tree; GitHub-generated source archive created when the release is published |
| `dan-0.1.2.gem` | RubyGems package built from `dan.gemspec` | deliberate allowlist: `lib/**/*.rb`, `exe/*`, `schemas/**/*.json`, user-facing docs including v0.1.2 release notes, `README.md`, `toolchain.json`, `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/**/*`; excludes tests, experiments, internal results/pins and release working docs |
| `dan-v0.1.2-macos-arm64.tar.gz` | user-facing native distribution for macOS arm64 | `dan`, `dan-selector`, `schemas/`, `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/`, `README.md`, `USAGE.md`, `docs/`, `PROVENANCE.json` |
| `dan-v0.1.2-linux-x86_64.tar.gz` | user-facing native distribution for Linux x86-64 | same layout as macOS arm64 |
| `SHA256SUMS` | checksums of the built distribution files | `dan-0.1.2.gem`, `dan-v0.1.2-macos-arm64.tar.gz`, `dan-v0.1.2-linux-x86_64.tar.gz` |

Native archives are built from the committed Spinel pin in `toolchain.json`
(tag `2026.11.29`, commit `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`). They
are AOT-distributed and dynamically linked, not statically linked; they need
no Ruby runtime and do not link CRuby, libruby, gems or MCP libraries.

## Automated candidate build and verification

The v0.1.2 release candidate is produced by
`.github/workflows/release-candidate.yml` (introduced in #100 and hardened in
#101) as a manually dispatched strict dry-run from `main`; see
[docs/release-candidate.md](release-candidate.md) for exact operator commands,
authorization and recovery.

The dry-run job set performs:

- preflight validation of exact version `0.1.2`, tag `v0.1.2`, full 40-hex
  source commit matching the dispatched commit, clean checkout, committed
  `toolchain.json` and Spinel pin, main ancestry and absence of an existing
  tag or release;
- gem build (`dan-0.1.2.gem`) and metadata/allowlist checks;
- native build and verification for `macos-arm64` and `linux-x86_64` from the
  committed Spinel pin;
- CRuby regression (`bundle exec rake check`) for every version in
  `toolchain.json` (`3.4.13`, `4.0.10`, `4.1.0`) plus the
  frozen-string-literal oracle;
- clean-install gem smoke for each supported CRuby leg, including optional
  `aot_mcp` dependency-boundary checks;
- clean-runtime native smoke on both targets and CRuby/native canonical
  parity;
- stage of exactly the four artifacts plus `approval-package.json` and the
  bounded sanitized verification evidence artifact.

Version-dependent release tooling stays parameterized:

- `experiments/release/build_native_distribution.sh` reads `VERSION` from
  `lib/dan/version.rb` and uses it for the staging path, archive root and
  `PROVENANCE.json` version.
- `experiments/release/smoke_distribution.py` derives `<version>` from the
  package filename, verifies version output/metadata/provenance and looks up
  the version's expected selection-record digest in `EXPECTED_DIGESTS`
  (`0.1.2` was derived from the canonical clean-start selection record with
  the existing semantics; historical entries are unchanged), and accepts a
  verification-only observation pin through `--expected-github-pin` (its
  in-repo fallback is `docs/pins/distribution-v<version>.json`).
- `experiments/release/gem_github_smoke.rb` activates the installed `dan` gem
  without a hardcoded version.

The version-parameterized manual commands in
[docs/distribution-v0.1.1.md](distribution-v0.1.1.md) remain a local
verification fallback; the automated strict dry-run is the release-candidate
path for v0.1.2. Never create `docs/pins/distribution-v0.1.2.json` inside a
build checkout before building; the final candidate observation pin is
recorded separately.

## Security and integrity

- Scan verification logs and package outputs for credentials/tokens; the
  observation credential is accepted only on stdin and only the designated
  observation driver and trusted token scanner receive it. The isolation is a
  credential-propagation control, not a sandbox for arbitrary untrusted code.
- Confirm user archives contain only the documented allowlist (no
  `github-smoke`, `rules/`, compile logs, evidence or internal scripts).
- Confirm public CI required checks still match `test (CRuby 3.4.13)`,
  `test (CRuby 4.0.10)`, `test (CRuby 4.1.0)` and
  `oracle (frozen-string-literal)`, and repository security settings were not
  weakened.
- Confirm v0.1.0 and v0.1.1 tags, release assets, pins, results and release
  notes are unchanged.

## Publication approval package and gate

After all mandatory checks pass, verify the staged approval package with
`release_candidate.py verify-staging --require-publication-eligible`, record
the exact artifact sizes/SHA256 values, provenance and verification results
durably, and update the release tracking Issue. Maintainer approval is bound
to exact bytes with:

```sh
AUTH="authorize-release v0.1.2 <40-hex-source-commit> <approval_digest>"
```

Only the authorized `release-draft` job (in the protected `release`
environment) creates the annotated `v0.1.2` tag and a **draft** GitHub Release
containing exactly the four approved files. It never performs final
publication; final publication is a separate manual maintainer step after
pre-publication `verify-release --expect draft` passes. The protected `release`
environment must be configured by the maintainer with deployment branches
restricted to `main` and at least one required reviewer before `release-draft`.

## Status of verification and NOT RUN

- Completed: strict dry-run, byte-bound publication approval, authorized
  annotated tag + draft release, final publication and post-publication
  verification (see publication report and checklist).
- NOT RUN (out of scope): RubyGems.org publication.
- Optional native MCP artifact, other native targets, live Taisan
  launcher/admission E2E rerun, optional `TAISAN_BIN` tests and advisory
  upstream checks as release gates: NOT RUN / non-blocking.
