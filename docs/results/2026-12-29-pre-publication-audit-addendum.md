# Result: pre-publication audit addendum (issue #69)

Status: **pre-publication audit gate CLEARED — PASS**. This addendum updates
the issue #61 audit ([2026-12-28 audit](2026-12-28-pre-publication-repository-audit.md))
and the release checklist after the issue #69 remediation work and the
2026-12-29 follow-up verification. Actual publication remains subject to
issue #70 Phase A/B and a separate explicit maintainer GO.

This report remains intentionally **redacted**: no token, secret, webhook
endpoint/secret value, personal email address, absolute local path or
internal host alias is reproduced here. Sensitive working material stays
outside the repository in a private local directory and is not tracked.

Date: 2026-12-29 (UTC). Initial remediation base: `origin/main` `d160bed`
(PR #65 merge, PR #71); follow-up base: `origin/main` `64477c9`.
No Dan repository visibility change, tag/release, publication, history
rewrite, secret rotation, branch deletion, webhook change or repository
security-setting change was performed. Dan remains private.

## Summary of resolution state

| ID | Classification | Status | Publication impact |
| --- | --- | --- | --- |
| B-01 | BLOCKER | **PASS — CLEARED** | Optional MCP upstream is public with release v0.1.0; pinned commit, issue #15 fixture content, gate issues/milestones and all referenced links verified publicly available. #62 private scratch-repository identifiers were removed from the current tree; residual historical synthetic identifiers are expressly accepted by the maintainer with no history rewrite. |
| B-02 | BLOCKER | **PASS — CLEARED** | Dual **MIT OR Apache-2.0** licensing, complete applicable third-party notices/license texts, schema origin/pin and package/native archive legal-file inclusion implemented and verified (PR #71). |
| M-01 | MAINTAINER DECISION | **ACCEPTED** | Maintainer accepted disclosure of non-sensitive historical local paths and internal host identifiers after confirming no credentials or confidential information; evidence/pins excluded from the gem. No rewrite. |
| M-02 | MAINTAINER DECISION | **ACCEPTED** | Maintainer accepted preserving existing Git history, personal commit-author email metadata and residual non-sensitive historical review/provenance metadata; no history rewrite. Operational branch/settings checks handed off to #70. |
| M-03 | MAINTAINER DECISION | **ACCEPTED POLICY — HANDED OFF TO #70** | Same TTBC/Hermes webhook and repository security policy as ruby-mcp; webhook remains active with configured secret and no endpoint/secret values exposed. Safe public-fork routing confirmation and post-public-visibility security/settings verification carried into #70; no mutation in #69. |
| M-04 | PACKAGE HYGIENE | **IMPLEMENTED / ACCEPTED** | Gem uses a deliberate user-facing allowlist excluding results/pins/internal release-evidence docs; source-tree reproducibility evidence retention accepted under M-01/M-02/M-06. |
| M-05 | MAINTAINER DECISION / VERIFICATION | **PASS — RESOLVED** | Native binaries confirmed to embed Spinel runtime and mruby-derived code; required Spinel/mruby notices and Spinel bundled-json attribution added to source, gem and native archive layout. OpenSSL 3 remains an external host dynamic dependency, not bundled. Spinel pin unchanged. |
| M-06 | MAINTAINER DECISION | **ACCEPTED** | Maintainer accepted publication of issue/PR-derived fixtures and issue/PR history after confirming absence of confidential material. |
| H-01 | HYGIENE | **OPEN** (unchanged) | Open-ended development dependencies; no lockfile. Not a publication blocker. |
| H-02 | HYGIENE | **OPEN** (unchanged, disclosed limitation) | Local-only Taisan commit references remain explicitly marked upstream-unverifiable/NOT RUN; public pinned schema remains byte-identical. |
| R-01 | RESOLVED | **PASS** | No real credentials/tokens/private keys in current tree/history; all scanner hits classified as false positives/placeholders. No revocation required. |
| R-02 | RESOLVED | **PASS** | No mandatory private-repository dependency in Core/CLI/selector/CI/package. |
| R-03 | RESOLVED | **PASS (inspected surfaces)** | Core/read-only boundaries and package exclusions verified; gem allowlist enforces exclusion of internal evidence/pins. |

## Maintainer decision record (issue #69, 2026-12-29)

The maintainer decision comment on issue #69 (2026-12-29T01:43:27Z)
approved the following disposition:

- **M-01:** accept disclosure of non-sensitive historical local paths and
  internal host identifiers after confirming they contain no credentials or
  other confidential information.
- **M-02:** preserve existing Git history and accept publication of personal
  commit-author email metadata; accept residual non-sensitive historical
  review/provenance metadata; do not rewrite history solely to remove it.
- **M-03:** apply the same TTBC/Hermes webhook and repository security policy
  as ruby-mcp; carry the approved public-visibility transition and
  post-publication security/settings verification into #70; never expose
  webhook endpoint/secret values; confirm safe public-fork routing before
  public visibility; no blanket approval of unrelated settings mutations.
- **M-06:** accept publication of issue/PR-derived fixtures and issue/PR
  history after confirming absence of confidential material.
- **B-01 (scratch repository references):** accept residual historical
  exposure of verified non-sensitive synthetic test-repository identifiers;
  remove unnecessary references from the current source tree; no history
  rewrite is needed for these identifiers alone.
- B-01 (optional MCP upstream) remained open until the upstream became public
  and the exact referenced commits, issues, fixture content and links were
  verified; that verification is recorded below. Actual publication remains
  subject to separate maintainer GO.

## B-01 — cross-repository disclosure (PASS — CLEARED)

### Optional MCP upstream public verification (PASS, 2026-12-29 UTC)

Read-only verification after `ttbc-dev/ruby-mcp` publication:

- Repository `https://github.com/ttbc-dev/ruby-mcp` is **public**
  (`visibility: public`) with default branch `main`; GitHub release/tag
  `v0.1.0` is published (`2026-12-29T12:21:16Z`; assets include source
  license/notice texts and the macOS arm64 / Linux x86-64 example archives).
- Pinned commit `aa67105321418a8180ac6aa0b7017a6b92cb3c18` exists publicly
  and is an ancestor of public `main` and tag `v0.1.0` (compare reports
  `main`/`v0.1.0` 131 commits ahead, 0 behind; commit reachable in public
  history, not a dangling/private-only object).
- Issue #15 (`https://github.com/ttbc-dev/ruby-mcp/issues/15`) is public,
  closed with `state_reason: not_planned`, `closed_at:
  2026-12-14T08:34:55Z`. Its public content matches
  `test/fixtures/github/rest-issue-not-planned.json` for number, title,
  state, state_reason, closed_at, created_at, updated_at, repository_url,
  node_id and id. The body matches verbatim except the expected fixture
  sanitization replacing an `external-owner/ruby` NEWS link with
  `ruby/ruby`; the linked public NEWS page resolves.
- Gate metadata in `docs/pins/ruby-mcp.json` matches public GitHub:
  issue #31 closed `2026-12-16T20:59:59Z`; issue #47 closed
  `2026-12-21T20:16:35Z`; milestones #2 (M1 — Protocol Core) and #3
  (M2 — Stdio Tool Server) are public with 9 closed / 0 open issues each.
  The pin now records this public-disclosure verification.
- All linked public references checked HTTP 200: repository root, issues
  #8, #15, #31 and #47, issue #8 comment `7785174045`, public docs
  `docs/roadmap.md`, `docs/results/2026-12-15-vertical-slice.md`,
  `docs/results/2026-12-15-cross-platform.md`,
  `docs/decisions/0004-runtime-compatibility-and-oracles.md`,
  `docs/results/2026-12-14-json-messages.md` and
  `experiments/spinel-compat/compat_hash_inspect.rb` at the pinned commit.
- Current-tree references in Dan (fixture, docs, pins, tests, probe,
  results) and reachable history references (issue/comment/doc links) all
  resolve to public upstream material. No unauthorized non-public material
  from the optional MCP upstream remains.

### Independent non-public material check (PASS)

Re-scanned the latest tracked tree, reachable Git history, all repository
issues (34) and pull requests (35), recent CI logs and read-only repository
settings/webhook metadata:

- The two temporary private scratch repositories created for #62 remain
  private and archived. Their names and opaque repository/issue identifiers
  were **removed from the current source tree** (redacted to placeholders in
  `docs/results/2026-12-28-native-dependency-live-verification.md`; synthetic
  neutral targets in `test/test_native_dependency_smoke.rb`). Reachable #62
  history retains the original synthetic identifiers; the maintainer
  expressly accepted that residual historical exposure as non-sensitive and
  required no history rewrite.
- No content from other known private TTBC repositories was found in the
  current tree, reachable history, issues/PRs or scanned CI logs. Historical
  references to nonexistent/dead repository names or local clone-directory
  names are local-path/history hygiene findings covered by accepted
  M-01/M-02.
- `gitleaks 8.30.1` found 21 current-tree and 22 history hits, all reviewed
  as false positives: candidate proposal keys/sha256-shaped selector fixtures
  and output, and token-like test/probe placeholders. A shape scan found only
  the documented AWS example key placeholder (`AKIAIOSFODNN7EXAMPLE`) in a
  test. No real credential, private key or token was found in the tree or
  history; issue/PR content contains no token/private-key shapes. No rotation
  required.
- Issue/PR content contains the accepted M-01 items (one PR comment with a
  local path and one PR body with an internal host alias) and public upstream
  references; no confidential material was found.

## B-02 — license alignment and third-party notices (PASS — CLEARED)

Implemented and verified in PR #71:

- Added project dual-license texts **MIT OR Apache-2.0**:
  `LICENSE-MIT` (`Copyright (c) 2026 TTBC`, SHA256
  `dca28a81932125e1cba031e716e84385aa4b8184cb25b646140432def392f8df`) and
  `LICENSE-APACHE` (standard Apache License 2.0 text, SHA256
  `cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30`).
  Removed the conflicting MIT-only root `LICENSE`.
- Updated `dan.gemspec` to `spec.licenses = ["MIT", "Apache-2.0"]` and
  `metadata["license_expression"] = "MIT OR Apache-2.0"`; updated README,
  release notes, usage guide, native contract, packaging/release docs and
  asset terms. Preserved the separately licensed hero artwork terms in
  `assets/LICENSE.md`.
- Vendored Taisan schema verified at exact pin `ttbc-dev/taisan`
  `482ce118eccfb17b48d9b8c754fac2d00c8468f0`: upstream README and Cargo.toml
  declare `MIT OR Apache-2.0`, `LICENSE-MIT` copyright is
  `Copyright (c) 2026 Shimpei Takamatsu`, and no schema-specific exception
  was found. Added `licenses/taisan-MIT.txt` and
  `licenses/taisan-Apache-2.0.txt` (exact upstream texts), documented origin,
  pin, copyright and attribution in `NOTICE`, `THIRD_PARTY.md`,
  `docs/licensing.md`, `docs/taisan-selector-v1.md` and
  `docs/pins/taisan-selector-protocol.json`. Frozen schema bytes unchanged
  (SHA256 `aaffbbb820f338ee0faff9bfebeeba10ee4057fd14da595febec33996919415f`).
- M-05 embedded-binary check: inspected pinned Spinel source tree
  (`355f03cb3c2b2fa2ce345dce8986419a0e8b815d`) and a built macOS artifact.
  `nm` shows Spinel runtime symbols (`_sp_gc_*`, `_sp_bigint_*`,
  `_sp_json_*`, `_re_mrb`, etc.), `libspinel_rt.a` carries regexp/bigint/dtoa
  runtime objects and the bundled `json` package is linked. Added exact
  `licenses/spinel-MIT.txt` (Spinel MIT, Copyright (c) 2024- Yukihiro
  Matsumoto), `licenses/mruby-MIT.txt` (mruby-derived portions, Copyright
  (c) 2010- mruby developers) and ruby/json license/notice texts under
  `licenses/ruby-json-*.txt` for the Spinel bundled `json` package
  (implementation follows ruby/json 2.18.0 behavior/layout; no ruby/json
  source files copied at this pin). `otool -L` confirms OpenSSL 3 is a host
  dynamic dependency, not bundled; notices distinguish it and build-only
  tools. Spinel pin retained unchanged.
- Package layouts updated:
  - Source tree carries `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`,
    `THIRD_PARTY.md`, `licenses/**` and `docs/licensing.md`.
  - Gem uses a deliberate allowlist and includes all legal/notice files plus
    user-facing docs (95 files in the rebuilt inspection gem; metadata
    `licenses = ["MIT", "Apache-2.0"]`).
  - Both native archive layouts (same builder for `macos-arm64` and
    `linux-x86_64`) copy `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`,
    `THIRD_PARTY.md`, `licenses/**`, `docs/licensing.md` in addition to the
    executables/schemas/docs; `experiments/release/smoke_distribution.py`
    checks the exact file set and source equality.

## M-01–M-06 — resolved decisions and package hygiene

### M-01 — local paths and internal host identifiers (ACCEPTED)

Re-scan found local absolute user/home paths in 48 tracked files, Linux root
paths in 18, internal host alias references in 7 files (values redacted) and
temporary scratch paths in #60 distribution evidence. The issue/PR scan also
found one affected PR comment (local path) and one affected PR body (internal
host alias). Confirmed no credentials, tokens, private keys or confidential
information are present in these occurrences. Maintainer accepted disclosure
of the non-sensitive identifiers; internal audit/report/evidence and pins are
excluded from the gem (M-04) and retained in the source tree. No history
rewrite.

### M-02 — history metadata and removed review artifact (ACCEPTED)

Re-scan: 343 commits carry a personal author email (local agent identities
and GitHub noreply committers also present); the removed `.review-target.md`
blob remains reachable in history; superseded evidence paths with local
paths remain reachable; 0 tags; remote branches include `main` plus stale
`issue-*-agent` branches. Maintainer accepted preserving existing Git history
and publication of this residual non-sensitive metadata; no history rewrite
or branch deletion was performed. Stale branch cleanup and post-publication
repository settings/security verification are handed off to #70.

### M-03 — webhook and security settings (ACCEPTED POLICY — HANDED OFF TO #70)

Read-only investigation of the active webhook: 1 active hook, events
`pull_request`, content type `json`, `insecure_ssl = "0"` (TLS verification
enabled), a secret is configured (value not inspected/exposed), destination
is an internal Hermes HTTPS receiver (URL/hostname and secret redacted).
Public-fork exposure: after public visibility, `pull_request` events from
fork PR activity can be delivered to that internal endpoint; the receiver
must verify HMAC/signatures, authenticate/authorize, bound rate/size and
follow the existing TTBC/Hermes policy. Maintainer accepted applying the same
TTBC/Hermes webhook and repository security policy as ruby-mcp and carrying
the approved public-visibility transition and post-publication
security/settings verification into #70, including confirming safe
public-fork routing before public visibility. No endpoint/secret value was
exposed and no webhook or repository security setting was mutated in #69.

Current repository settings observed read-only (no change): private;
`has_issues: true`; wiki/discussions false; `allow_forking: false`;
`delete_branch_on_merge: false`; 0 Actions secrets; 0 deploy keys; Actions
enabled, allowed all, `sha_pinning_required: false`; default workflow
permission already `read` (PASS). Branch protection/secret scanning/push
protection/Dependabot/Actions pinning enforcement and fork/merge/branch
cleanup decisions are handed off to #70 for the public transition.

### M-04 — gem content policy (IMPLEMENTED / ACCEPTED)

Deliberate allowlist in `dan.gemspec`: ships runtime code (`lib/**/*.rb`,
`exe/*`, `schemas/**/*.json`), legal/notice files, `README.md`,
`toolchain.json` and named user-facing contracts/usage/licensing docs.
Excludes `docs/results/**` (audit/reports/evidence), `docs/pins/**`
(internal pins), internal release/packaging working documents, tracker,
examples, tests, experiments and CI. Packaged README links to source-only
material use absolute repository URLs. Regression tests and smoke checks
enforce the allowlist and required legal files. Retaining reproducibility
evidence in the source tree for public disclosure is accepted under
M-01/M-02/M-06.

### M-05 — Spinel and third-party notices (PASS — RESOLVED)

Embedded composition verified and notices shipped as detailed under B-02
above. Spinel pin/functional scope unchanged. Final release artifacts still
require a separate clean rebuild/re-smoke in #70 after the final source
changes; no artifact was published by #69.

### M-06 — issue/PR-derived fixtures and issue/PR publication (ACCEPTED)

No new secret/token/confidential finding in fixtures or issue/PR content;
sanitized fixtures embed pre-publication issue/PR bodies from this repository
itself and the repository's issues/PRs become public with the repository.
The issue/PR scan found the accepted M-01 items and public upstream
references; no confidential material was found. Maintainer accepted
publication of issue/PR history and issue/PR-derived fixtures as-is. No
fixture or tracker content was rewritten.

## Verification performed (PASS / FAIL / NOT RUN)

| Check | Result | Detail |
| --- | --- | --- |
| Optional MCP upstream public verification (B-01) | **PASS** | `ttbc-dev/ruby-mcp` public with release/tag `v0.1.0`; pinned commit public and ancestor of `main`/`v0.1.0`; issue #15 fixture fields match public issue (body differs only by expected link sanitization); issues #31/#47 and milestones #2/#3 match pin; all referenced links HTTP 200. |
| Scratch identifiers removed from current source tree (B-01 independent) | **PASS** | Current tree contains no private scratch repository names or opaque repository/issue identifiers; redacted placeholders in the #62 results doc and neutral synthetic targets in the test; residual historical synthetic identifiers accepted by maintainer without rewrite. |
| Re-scan tree/history/issue/PR/CI/settings | **PASS** | 34 issues / 35 PRs and latest CI logs scanned; no real credentials/private-key/token/confidential material; gitleaks hits reviewed as false positives; issue/PR local-path/internal-host hits are accepted M-01 items; no unrelated private-repo content. |
| `bundle exec rake check` on CRuby 4.0.10 (follow-up) | **PASS** | syntax + full suite: 723 runs, 11756 assertions, 0 failures, 0 errors, 11 skips (optional MCP/Taisan integration legs skip without env binaries) |
| `bundle exec rake check` on CRuby 3.4.13 | **PASS** | PR #71 / CI matrix: 723 runs, 11748 assertions, 0 failures, 0 errors, 11 skips; follow-up matrix verified in CI |
| CRuby 4.0.10 frozen-string oracle `RUBYOPT=--enable-frozen-string-literal` | **PASS** | PR #71 / CI matrix: 723 runs, 11748 assertions, 0 failures, 0 errors, 11 skips; follow-up matrix verified in CI |
| License/package regression tests (`test/test_licensing.rb`, bootstrap/package checks) | **PASS** | included in the suite above: dual license texts, gem license metadata, allowlist exclusions, Taisan pin/schema SHA, third-party notice files and native builder/smoke legal-file coverage |
| Follow-up test/CI verification | **PASS** | redaction test update and issue #69 follow-up suite pass on CRuby 3.4.13, CRuby 4.0.10 and frozen oracle; CI checks recorded on the follow-up PR |
| `gem build dan.gemspec` + metadata/content inspection | **PASS** | built `dan-0.1.0.gem`; `licenses = ["MIT", "Apache-2.0"]`; `metadata.license_expression = "MIT OR Apache-2.0"`; 95 files; includes legal/notice/license files, excludes results/pins/internal docs |
| Gem clean-install smoke (`smoke_distribution.py --mode gem`) | **PARTIAL — package/license/install checks PASS; live GitHub leg FAIL** | source-clean, metadata/licenses, contents, source match (95 files), install, schema discovery, dependencies, CLI/selector/replay and token scan all PASS; the live GitHub observation driver returned `not_an_issue` because current repository issue #70 has a `Dependencies` section referencing merged PR numbers (correct fail-closed adapter behavior; #60 evidence pin is stale after #69/#70 were opened). No secret leak. |
| Native archive build/smoke with new legal layout (macOS arm64) | **PARTIAL — layout/build/provenance/runtime checks PASS; live GitHub leg FAIL** | archive built from the clean issue commit with pinned Spinel; archive contents include legal/notice/license files and `docs/licensing.md`, deterministic layout/modes, provenance/source match, fixed compile path, no developer path leak, approved dynamic libs only, schema tamper rejection and token scan all PASS; live GitHub leg failed with the same `not_an_issue` caused by current issue #70 content. |
| Native archive rebuild/smoke (Linux x86_64) | **NOT RUN** | builder and smoke expected layout updated identically for both targets; final Linux rebuild/smoke belongs to the separate clean release build in #70 (historical artifacts predate legal files). |
| PR #71 CI (run 52425908982 and later commits) | **PASS** | all three matrix jobs (CRuby 3.4.13, CRuby 4.0.10, frozen-string-literal oracle) PASS; logs scanned for local paths/internal hosts/private refs/token shapes: 0 hits; no artifacts present. |
| Repository visibility change / Dan tag / release / publication | **NOT RUN (by design)** | Dan remains private; no tag/release/artifact publication in #69; #70 Phase B requires separate maintainer GO. |
| History rewrite / evidence deletion / secret rotation | **NOT RUN (not approved/needed)** | Maintainer accepted preserving history and residual non-sensitive metadata; no mutation. |
| Webhook/security-setting mutation | **NOT RUN (no approval)** | Read-only metadata inspection only; operational checks handed off to #70. |
| Public GitHub-hosted runner execution | **NOT RUN** | workflow selector remains private→Blacksmith / public→GitHub-hosted; public execution to be verified in #70. |
| Live Taisan integration / optional MCP stdio legs in CI | **NOT RUN** (skipped by design) | require `TAISAN_BIN` / `RUBY_MCP_LIB`; existing evidence unchanged. |

## Operational handoff to #70

The following operational checks are explicitly handed off to issue #70
(no publication authority is granted by #69):

1. Confirm safe public-fork routing and Hermes receiver authorization/
   authentication for the active `pull_request` webhook under the same
   TTBC/Hermes policy as ruby-mcp before public visibility, without exposing
   endpoint/secret values.
2. Perform the post-public-visibility repository security/settings review
   (branch protection for `main`, secret scanning/push protection,
   Dependabot, restricted Actions/SHA-pinning enforcement, fork/merge and
   stale-branch cleanup decisions) and verify standard GitHub-hosted Actions
   execution.
3. Rebuild/freeze the final release candidate and distribution artifacts
   (including the Linux x86_64 native archive) from the final source
   revision, re-run both target smokes and CRuby gem smokes with current
   evidence (the pre-#69 evidence pin is stale after #69/#70), and record
   checksums/GO-NO-GO before any public visibility change or release
   publication.

## Final publication-readiness verdict

**PASS — pre-publication audit gate CLEARED.** All issue #61 blockers and
maintainer decisions are resolved as recorded above:

- **B-01 cleared:** optional MCP upstream is public with v0.1.0; referenced
  commits/issues/fixture/links verified public/authorized; current-tree
  scratch identifiers redacted; residual historical synthetic identifiers
  accepted with no rewrite; no remaining unauthorized non-public material.
- **B-02 cleared:** dual license and complete applicable third-party notices
  verified in source, gem and native archive layouts.
- **M-01–M-06 resolved:** M-01/M-02/M-06 accepted by the maintainer, M-03
  policy accepted and operational checks handed off to #70, M-04 implemented
  and accepted, M-05 resolved and verified.
- Package/license checks and CI pass; Linux native rebuild and release
  verification are tracked in #70.

Actual Dan publication, repository visibility change, tag/release creation
and production rollout remain subject to issue #70 Phase A/B and a separate
explicit maintainer GO.
