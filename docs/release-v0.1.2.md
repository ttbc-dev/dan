# Dan v0.1.2 — Release checklist and verification plan

Status: **release preparation in progress — final v0.1.2 candidate not yet
built and no v0.1.2 tag or release exists.** This document is the v0.1.2
non-shipped release checklist and evidence index for the automated
release-candidate workflow introduced by #100 and hardened by #101. The
published v0.1.1 record in [docs/release-v0.1.1.md](release-v0.1.1.md), the
v0.1.1 distribution record in [docs/distribution-v0.1.1.md](distribution-v0.1.1.md),
the published v0.1.0 records, pins and all historical results/release notes
remain unchanged.

Release notes: [docs/release-notes-v0.1.2.md](release-notes-v0.1.2.md).
Distribution procedure: [docs/distribution-v0.1.2.md](distribution-v0.1.2.md).
Automated release-candidate workflow, authorization and recovery:
[docs/release-candidate.md](release-candidate.md).

## Release identity and policy

| Item | Value |
| --- | --- |
| Version | `0.1.2` (`lib/dan/version.rb`, `dan.gemspec`) |
| Tag | `v0.1.2` must not be created before maintainer publication approval and authorized `release-draft` |
| Release source commit | final merged `main` commit after this preparation PR (TBD) |
| Preparation base | `main` at `252164bd53df5c52651b0cd7f9430facbb7cecf7` (PR #101 merge) |
| License | `MIT OR Apache-2.0` |
| Distribution | GitHub Release assets (no RubyGems.org publication) |
| Supported CRuby | `3.4.x` / `4.0.x` / `4.1.x` |
| Verified CRuby pins | `3.4.13`, `4.0.10`, `4.1.0`; oracle `4.1.0` + `--enable-frozen-string-literal` |
| Gem requirement | `>= 3.4, < 4.2`, no runtime gem dependencies |
| Native targets | `macos-arm64`, `linux-x86_64` |
| Spinel pin | tag `2026.11.29`, commit `355f03cb3c2b2fa2ce345dce8986419a0e8b815d` (unchanged) |
| Optional MCP pin | `aot_mcp` commit `3298425be4127a0bd43b8f968291064de041306c` (upstream v0.1.1, unchanged) |
| Release workflow | `.github/workflows/release-candidate.yml` (manual dispatch, dry-run default) |

## Release scope

Merged scope included in preparation for v0.1.2:

- #99 optional MCP consumer migration from historical `ruby-mcp` names to
  `aot_mcp` v0.1.1 (pin, URLs, optional compatibility lane), pinned commit
  unchanged and matching upstream tag `v0.1.1`.
- #100 verified release-candidate workflow with byte-bound draft release gate
  and exact authorization.
- #101 release smoke credential-isolation hardening and post-publication
  operator procedure corrections.
- v0.1.2 version, documentation, release checklist, distribution procedure and
  release-tool `EXPECTED_DIGESTS` preparation.

Unchanged product contracts: CLI grammar, frozen `dan.*/v1` schemas, selection
semantics, Taisan Selector Protocol v1, optional MCP contract and CRuby
compatibility bounds. The Spinel compiler pin is not updated.

Out of scope / non-blocking: RubyGems.org publication, new product features,
optional native MCP artifact expansion, new native targets, live Taisan
launcher/admission E2E rerun, Spinel pin update, unnecessary `aot_mcp` pin
update, changes to existing releases/historical evidence and further release
automation refactoring.

## Release preparation checklist

- [x] Phase A verified merged main `252164b`, required main CI four jobs PASS,
  branch-protection required checks matching CI, no open release blocker, no
  existing `v0.1.2` tag/release and unchanged v0.1.0/v0.1.1 tags/releases/assets.
- [x] `aot_mcp` pin commit matches upstream official tag `v0.1.1`; repository
  URL, require path and namespace are consistent; current docs record the
  separate GitHub Release and RubyGems.org publication status; historical
  evidence is unchanged; pin was not changed.
- [ ] Maintainer action before `release-draft`: configure the repository
  GitHub Actions environment named `release` with deployment branches
  restricted to `main` and at least one required reviewer (the environment was
  not yet configured during Phase A; no repository security setting was
  weakened or changed by this preparation).
- [x] `Dan::VERSION` updated to `0.1.2`; gemspec version derives from it;
  gem allowlist includes `docs/release-notes-v0.1.2.md` and excludes tests,
  experiments, internal results/pins and release/distribution working docs.
- [x] README, release notes, usage guide and native user contract updated for
  v0.1.2 while keeping the frozen product contracts and historical docs
  unchanged.
- [x] `docs/release-notes-v0.1.2.md` separates user-facing changes from
  release-engineering changes, does not claim unpublished v0.1.2 is published
  and does not claim final candidate verification as PASS.
- [x] Release tooling version configuration reviewed:
  `smoke_distribution.py` `EXPECTED_DIGESTS` adds the v0.1.2 digest derived
  from the canonical clean-start selection record with the existing semantics;
  explicit `--expected-github-pin` verification pin semantics remain
  unchanged; v0.1.0/v0.1.1 expected digests and distribution pins are
  unchanged.
- [x] #101 documentation clarifications recorded: non-target subprocesses do
  not inherit credential-bearing stdin; explicit credential-free staged
  fixture stdin (selector request) is allowed; the same-shell trusted
  provenance helper is inside the credential-isolation trust boundary; the
  mechanism is not a sandbox for arbitrary untrusted code.
- [x] Release preparation regression tests cover version/packaging/licensing,
  docs and release-state neutrality, `EXPECTED_DIGESTS` derivation, `aot_mcp`
  publication records and credential-isolation documentation scope.
- [ ] Release preparation PR reviewed and merged by the maintainer with all
  four required CI jobs PASS.
- [ ] Strict dry-run PASS, approval package reviewed and verified.
- [ ] Maintainer byte-bound approval recorded with exact
  `authorize-release <tag> <source_commit> <approval_digest>`.
- [ ] Authorized `release-draft` run PASS in protected `release` environment
  (annotated tag and draft release only).
- [ ] Maintainer pre-publication verification and separate manual final
  publication.

## Mandatory final candidate verification (after preparation PR merge)

Status values are `PENDING`, `PASS`, `FAIL` or `NOT RUN`; skipped/partial
checks are never reported as PASS. The strict dry-run produces the exact four
artifacts and approval package from a clean checkout of the merged `main`
commit.

### Build and distribution

- [ ] PENDING — Strict dry-run dispatched from `ref=main` with
  `version=0.1.2`, `tag=v0.1.2`, exact merged main 40-hex `source_commit`,
  `mode=dry-run`, `candidate_override=false`; source commit equals the
  dispatched workflow commit and the checkout is clean with committed
  toolchain/Spinel pin.
- [ ] PENDING — Exactly four candidate artifacts staged:
  `dan-0.1.2.gem`, `dan-v0.1.2-macos-arm64.tar.gz`,
  `dan-v0.1.2-linux-x86_64.tar.gz`, `SHA256SUMS`.
- [ ] PENDING — Gem metadata, executables, required Ruby bounds, no runtime
  gem dependencies, package contents/licensing and allowlist verified.
- [ ] PENDING — Native archives built with the committed Spinel pin; package
  allowlist, fixed compile path, dynamic-library dependencies and
  `PROVENANCE.json` verified; verification-only artifacts excluded.
- [ ] PENDING — Approval package records exact source commit/tree, staging run
  and attempt, artifact IDs/retention, sizes, SHA256 values, provenance,
  verification results, NOT RUN boundaries and `approval_digest`;
  `verify-staging --require-publication-eligible` PASS.

### CRuby regression

- [ ] PENDING — Full `bundle exec rake check` PASS on CRuby `3.4.13`,
  `4.0.10`, `4.1.0` and the `4.1.0` frozen-string-literal oracle.

### Gem distribution smoke (each of CRuby 3.4.13, 4.0.10, 4.1.0)

- [ ] PENDING — Clean-install gem smoke PASS: version/help, configuration
  validation, selection/explain/replay, custom rules, GitHub read-only
  observation, Taisan selector contract, gem metadata/Ruby bounds, package
  contents/licensing and optional `aot_mcp` dependency boundary.

### Native distribution smoke (macos-arm64 and linux-x86_64)

- [ ] PENDING — Clean-runtime native smoke PASS on both targets: `dan`/
  `dan-selector`, no Ruby runtime dependence, CRuby/native canonical parity,
  dynamic-library dependencies, package allowlist, source provenance, SHA256
  verification and token scan.

### Security and integrity

- [ ] PENDING — Credential/token scan of artifacts and verification logs:
  zero hits and no leaked token; credential-isolation behavior verified.
- [ ] PENDING — No internal verification driver, compiled custom-rule fixture,
  build log or evidence file in user artifacts.
- [ ] PENDING — Public CI required checks match `test (CRuby 3.4.13)`,
  `test (CRuby 4.0.10)`, `test (CRuby 4.1.0)` and
  `oracle (frozen-string-literal)`, and repository security settings were not
  weakened.
- [ ] PENDING — v0.1.0 and v0.1.1 tags, GitHub Release assets, pins and
  historical evidence unchanged.

## Automated release-candidate procedure

The authoritative procedure and operator commands are in
[docs/release-candidate.md](release-candidate.md). For v0.1.2 after this
preparation PR merges:

1. Dispatch a strict dry-run from `main` with `version=0.1.2`, `tag=v0.1.2`,
   the exact merged main source commit and `candidate_override=false`.
2. Verify the staged approval package, all four artifact sizes/SHA256 values,
   provenance and mandatory verification results; record it durably and update
   the release tracking Issue.
3. Record maintainer publication approval as the exact authorization string
   `authorize-release v0.1.2 <source_commit> <approval_digest>`.
4. After the protected `release` environment is configured, dispatch
   `mode=release-draft` with the staging run ID/artifact name and exact
   authorization. The workflow creates only an annotated tag and a draft
   release; it never performs final publication.
5. Maintainer verifies the draft with `verify-release --expect draft` and
   finalizes publication manually. Post-publication verification is recorded
   separately.

Workflow failures must be classified as product regression, release-tooling
defect, runner/infrastructure failure, live GitHub drift or runner-specific
limitation. Assertions must not be deleted, fail-closed behavior must not be
relaxed, and `candidate_override`, permission expansion, approval-gate bypass,
manual artifact replacement or arbitrary digest updates are forbidden.

## Evidence and NOT RUN log

- Historical v0.1.0/v0.1.1 release notes, pins, results and artifacts are
  unchanged.
- Optional MCP migration evidence:
  [docs/results/2026-12-31-aot-mcp-migration.md](results/2026-12-31-aot-mcp-migration.md).
- Release preparation verification results are recorded on the preparation PR
  and required CI run; no final candidate artifact is generated by the
  preparation PR.
- NOT RUN (out of scope): RubyGems.org publication.
- NOT RUN and non-blocking: optional native MCP artifact, other native targets,
  live Taisan launcher/admission E2E rerun, advisory upstream compatibility
  lane as a release gate.
