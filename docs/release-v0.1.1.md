# Dan v0.1.1 — Release checklist and verification plan

Status: **PUBLISHED and post-publication verified (2026-12-30 UTC).**
Tag `v0.1.1` and GitHub Release `v0.1.1` are published; all approved artifacts
were re-downloaded and verified; publication approval was recorded on #97.
This document is the v0.1.1 release checklist and evidence index. The published
v0.1.0 record in [docs/release-v0.1.md](release-v0.1.md), the v0.1.0
distribution record in [docs/distribution-v0.1.md](distribution-v0.1.md),
v0.1.0 pins and all v0.1.0 results/release notes are historical and remain
unchanged.

Release notes: [docs/release-notes-v0.1.1.md](release-notes-v0.1.1.md).
Distribution procedure and verification matrix:
[docs/distribution-v0.1.1.md](distribution-v0.1.1.md).
Final candidate verification results:
[docs/results/2026-12-30-v0.1.1-release-candidate.md](results/2026-12-30-v0.1.1-release-candidate.md).
CRuby 4.1 migration evidence:
[docs/results/2026-12-30-ruby-4.1-verification.md](results/2026-12-30-ruby-4.1-verification.md).
First GitHub-hosted advisory upstream-compatibility observation:
[docs/results/2026-12-30-upstream-compatibility-first-hosted.md](results/2026-12-30-upstream-compatibility-first-hosted.md).
Publication and post-publication verification report:
[docs/results/2026-12-30-v0.1.1-publication.md](results/2026-12-30-v0.1.1-publication.md).

## Release identity and policy

| Item | Value |
| --- | --- |
| Version | `0.1.1` (`lib/dan/version.rb`, `dan.gemspec`) |
| Tag target | Annotated tag `v0.1.1` on the evidence-only `main` commit after the packaged source commit (created only after publication approval) |
| Packaged source commit | `a5b6aa8016a58e1c76aa9739ea3f85903d03f5c1` (PR #96 merge; tree `84a2c0c88cbc0a44affc979f638366458b0716dc`) |
| License | `MIT OR Apache-2.0` |
| Distribution | GitHub Release (no RubyGems.org publication) |
| Supported CRuby | `3.4.x` / `4.0.x` / `4.1.x` |
| Verified CRuby pins | `3.4.13`, `4.0.10`, `4.1.0`; oracle `4.1.0` + `--enable-frozen-string-literal` |
| Gem requirement | `>= 3.4, < 4.2`, no runtime gem dependencies |
| Native targets | `macos-arm64`, `linux-x86_64` |
| Spinel pin | tag `2026.11.29`, commit `355f03cb3c2b2fa2ce345dce8986419a0e8b815d` |
| ruby-mcp pin | committed pin `aa67105321418a8180ac6aa0b7017a6b92cb3c18` (unchanged) |
| Base before preparation | `main` at `99914f240716fad1d51bf98b2306167dd659f040` (PR #94 merge) |

## Release scope

Merged scope included in v0.1.1:

- CRuby 4.1 support, primary development runtime and oracle migration, stable
  oracle required-check name (#72 / PR #79).
- `actions/checkout` pinned to reviewed v7.0.1 for Node.js 24 (#76 / PR #80).
- Advisory Spinel upstream master/stable compatibility workflow (#78 / PR #89).
- First GitHub-hosted advisory verification and `ruby/setup-ruby` pin
  correction (#90 / PR #94).
- v0.1.1 version, documentation, release checklist and release-tool
  parameterization in the release preparation PR (#96).

Unchanged product contracts: CLI grammar, `dan.*/v1` schemas, selection
semantics, Taisan Selector Protocol v1 and the optional MCP contract.

Out of scope / non-blocking: advisory Spinel upstream master/stable results,
#91–#93 verification infrastructure, #82–#88 Taisan integration, #95 release
automation, optional native MCP artifact, live Taisan launcher/admission E2E
rerun and RubyGems.org publication.

## Release preparation checklist

- [x] `Dan::VERSION` updated to `0.1.1`; gemspec version derives from it.
- [x] Gem allowlist includes `docs/release-notes-v0.1.1.md` and continues to
  exclude tests, experiments, internal results/pins and release working docs.
- [x] Native distribution contents unchanged: `dan`, `dan-selector`, frozen
  `schemas/`, license/notice files, `licenses/`, README, usage/contract docs,
  example config and `PROVENANCE.json`; verification-only artifacts excluded.
- [x] README release status and installation instructions updated for v0.1.1,
  with an explicit statement that publication awaits maintainer approval.
- [x] `docs/release-notes-v0.1.1.md` finalized for publication review.
- [x] Release tooling parameterized by version: native archive builder reads
  `lib/dan/version.rb`; distribution smoke derives the version from the
  package filename and selects `docs/pins/distribution-v<version>.json`;
  gem GitHub smoke activates the installed `dan` gem without a hardcoded
  version.
- [x] v0.1.0 pins, release notes, publication evidence, native/distribution
  evidence and release assets were not modified.
- [x] Release preparation PR #96 (`4e29f6be29474bcdfd2c789bfc1ce85e93199693`)
  opened with all four required CI jobs PASS (PR run `52744228854`) and
  merged by the maintainer at `a5b6aa8016a58e1c76aa9739ea3f85903d03f5c1`.
- [x] Release preparation PR reviewed and merged by the maintainer.

## Mandatory final candidate verification (after preparation PR merge)

Status values are `PENDING`, `PASS`, `FAIL` or `NOT RUN`; skipped/partial
checks are never reported as PASS. Execute from a clean checkout of the merged
`main` commit and record logs in a separate verification directory, with
artifacts in `$HOME/releases/dan-v0.1.1/`.

### Build and distribution

- [x] PASS — Clean checkout of merged `main` at
  `a5b6aa8016a58e1c76aa9739ea3f85903d03f5c1` (tree
  `84a2c0c88cbc0a44affc979f638366458b0716dc`, `source_dirty=0`, source
  manifest `268a8cc898507f1ade058b8fa66fc495c88c7ec2a8873c3a286109ce1ba40aae`)
  with toolchain pins unchanged.
- [x] PASS — Built `dan-0.1.1.gem`; metadata, executables, required Ruby
  bounds (`>= 3.4, < 4.2`), no runtime gem dependencies, package
  contents/licensing and allowlist verified.
- [x] PASS — Built `dan-v0.1.1-macos-arm64.tar.gz` and
  `dan-v0.1.1-linux-x86_64.tar.gz` from the fixed Spinel pin on the respective
  targets; `PROVENANCE.json`, clean source manifest, package allowlist, fixed
  compile path and dynamic-library dependencies verified.
- [x] PASS — Generated live read-only GitHub observation pins in the separate
  verification directory (not inside the build checkout) and passed them
  explicitly with `--expected-github-pin` to every smoke run; schema validity,
  completeness, coverage, read-only behavior and absence of token leakage
  verified. The initial 49-issue observation changed to 50 issues after
  maintainer follow-up issue #98 was created; the final pin records 50
  issues / 36 dependencies / digest
  `d45a38f5aabc6587c6e1f77434f66da5dd198635d4c40c612d9c155dec91091b`.
- [x] PASS — Evidence-only commit following the packaged source commit records
  the pin/results and touches only non-shipped files; distributed files are
  byte-identical between the packaged source commit and the tag-target
  evidence commit (verified in the final candidate record).
- [x] PASS — Generated and verified `SHA256SUMS`; all four files stored in
  `$HOME/releases/dan-v0.1.1/`.

### CRuby regression

- [x] PASS — Full regression suite (`bundle exec rake check`) PASS on CRuby
  `3.4.13`, `4.0.10`, `4.1.0` and `4.1.0` frozen-string-literal oracle
  (752 runs / 13487 assertions / 0 failures / 0 errors each, with pinned
  public `ruby-mcp` `aa67105321418a8180ac6aa0b7017a6b92cb3c18` via
  `RUBY_MCP_LIB`). Seven optional Taisan integration tests skipped without
  `TAISAN_BIN`; recorded as NOT RUN, not PASS.

### Gem distribution smoke (each of CRuby 3.4.13, 4.0.10, 4.1.0)

- [x] PASS — Clean install and smoke PASS (56 checks each): version/help,
  configuration validation, selection/explain/replay, custom rules, GitHub
  observation, Taisan selector contract, gem metadata/Ruby version bounds,
  package contents/licensing.

### Native distribution smoke (macos-arm64 and linux-x86_64)

- [x] PASS — Clean build from fixed Spinel pin and smoke PASS: `dan`/
  `dan-selector` operations, no Ruby runtime dependence, CRuby/native
  canonical parity, dynamic-library dependencies, package allowlist, source
  provenance and SHA256 verification. macOS arm64: 44 checks; Linux x86-64:
  45 checks. The Linux smoke's GitHub observation exceeded the harness's
  fixed 60s per-command timeout because of remote network latency (~82s); the
  final Linux run loaded the unchanged smoke script with only the in-memory
  command timeout raised to 240s (no assertions changed, clean checkout
  confirmed, `source_dirty=0`).

### Security and integrity

- [x] PASS — Credential/secret scan of artifacts and verification logs: 0
  hits, no leaked token.
- [x] PASS — No internal verification driver, compiled custom-rule fixture,
  build log or evidence file in user artifacts; package allowlists verified
  for gem and both native archives.
- [x] PASS — Public CI and repository security settings unchanged; required
  checks match `test (CRuby 3.4.13)`, `test (CRuby 4.0.10)`,
  `test (CRuby 4.1.0)` and `oracle (frozen-string-literal)`.
- [x] PASS — v0.1.0 tag (`29b85433f6fe02d31e79cad857d96f393b1336ff`, commit
  `a8d4771cf8009a14f457cb25b460e17d4bebf000`), GitHub Release assets, pins and
  historical evidence unchanged.

### Candidate record

| Item | Value |
| --- | --- |
| Final source commit (packaged) | `a5b6aa8016a58e1c76aa9739ea3f85903d03f5c1` (PR #96 merge on `main`) |
| Final source tree | `84a2c0c88cbc0a44affc979f638366458b0716dc` |
| Source manifest SHA256 | `268a8cc898507f1ade058b8fa66fc495c88c7ec2a8873c3a286109ce1ba40aae` |
| Tag target commit | `d993e5393d245e506b0c2178b265512c65586085` (tree `d5d66b663f0ed1f5811fcd77ba4d94d70d6aaa57`; evidence-only commit; distributed files byte-identical to packaged source; annotated tag object `ddf4ee88601bb2c876a677221ec142c5c41c6163`) |
| CI run URL (all jobs) | PR #96 run `52744228854` PASS; post-merge `main` run `52744906820` PASS; evidence commit `d993e53` run `52761134105` PASS (`https://github.com/ttbc-dev/dan/actions/runs/52761134105`) |
| `dan-0.1.1.gem` size/SHA256 | `253440` bytes / `9b0d486b2ccf12810c891097f006c716c3920453de5f4f82819b088b11347542` |
| `dan-v0.1.1-macos-arm64.tar.gz` size/SHA256 | `5103781` bytes / `627e48bf9bf42f2e854e03dd0404905d401066054930d2c099073972ea3ae005` |
| `dan-v0.1.1-linux-x86_64.tar.gz` size/SHA256 | `5400887` bytes / `6b25b27338983aa4e52865bb3b77becc1bdb31b8256f09cebc40fdae3f9389e6` |
| `SHA256SUMS` size/SHA256 | `273` bytes / `3ced5507c5c5773a1ad3450600a83ed84ca14c0712a46294c01ab44862c3d646` |
| Artifact directory | `$HOME/releases/dan-v0.1.1/` |
| Verification evidence directory | `$HOME/releases/dan-v0.1.1-verification/` (committed summary: `docs/results/2026-12-30-v0.1.1-release-candidate/`) |
| Verification result | **PASS** (all mandatory pre-publication checks and post-publication verification) |
| Publication approval | Maintainer GO / APPROVED recorded on #97 (comment `8231082335`); Linux 60s→240s harness timeout condition accepted |
| Published release | https://github.com/ttbc-dev/dan/releases/tag/v0.1.1 — published `2026-12-30T18:46:16Z`, stable, non-draft, latest |
| Post-publication verification | **PASS** — all 4 assets re-downloaded and SHA256/API-digest verified; gem/native smoke and `dan --version` = `dan 0.1.1` verified |

## Publication record

Publication approval was recorded by the maintainer on #97
(`GO / APPROVED for publication`, comment `8231082335`) for the exact candidate
bytes listed above. No artifact was rebuilt, replaced or altered, and the
approved tag target `d993e5393d245e506b0c2178b265512c65586085` was used.

- Annotated tag `v0.1.1` (tag object `ddf4ee88601bb2c876a677221ec142c5c41c6163`)
  created and pushed at `d993e53`.
- GitHub Release `v0.1.1` published stable/latest with exactly the four
  approved assets and the release notes; all four assets match the approved
  SHA256 values and GitHub API digests.
- Post-publication verification PASS: re-download verification, `dan --version`
  = `dan 0.1.1`, all five published-artifact smoke legs, README/release notes/
  links/license checks, and v0.1.0 immutability.
- Full report: [docs/results/2026-12-30-v0.1.1-publication.md](results/2026-12-30-v0.1.1-publication.md).
- RubyGems.org publication was not performed (out of scope).

## Evidence and NOT RUN log

- Historical v0.1.0 evidence and pins are unchanged.
- CRuby 4.1 verification evidence from #72 is preserved in
  [docs/results/2026-12-30-ruby-4.1-verification.md](results/2026-12-30-ruby-4.1-verification.md).
- Release preparation verification results:
  [docs/results/2026-12-30-v0.1.1-release-preparation.md](results/2026-12-30-v0.1.1-release-preparation.md).
- Final candidate verification results and publication approval package:
  [docs/results/2026-12-30-v0.1.1-release-candidate.md](results/2026-12-30-v0.1.1-release-candidate.md).
- Observation pin: [docs/pins/distribution-v0.1.1.json](pins/distribution-v0.1.1.json)
  (verification-only copy generated outside the clean build checkout).
- Publication verification results:
  [docs/results/2026-12-30-v0.1.1-publication.md](results/2026-12-30-v0.1.1-publication.md)
  and committed evidence summary under
  `docs/results/2026-12-30-v0.1.1-publication/`.
- Completed: v0.1.1 annotated tag, GitHub Release, asset upload and
  post-publication verification.
- NOT RUN (out of scope): RubyGems.org publication.
- NOT RUN and non-blocking: optional native MCP artifact, other native
  targets, live Taisan launcher/admission E2E rerun, advisory upstream
  compatibility results as a release gate, #91–#93, #82–#88, #95.
