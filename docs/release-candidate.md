# Automated verified release candidates (issue #95)

Status: **manual dispatch only; dry-run default; draft release only with
exact byte-bound maintainer authorization; final publication is a separate
manual maintainer step.** This document covers the automated release-candidate
workflow and its operator commands, checklist, authorization and recovery
procedures. The historical v0.1.0/v0.1.1 release records, pins, evidence and
artifacts are unchanged; the manual release procedure remains supported.

Workflow: `.github/workflows/release-candidate.yml`
Control script: `experiments/release/release_candidate.py`
Reused tooling: `experiments/release/` (`build_native_distribution.sh`,
`smoke_distribution.py`, `gem_inspect.rb`), `experiments/native-artifacts/`
and `experiments/upstream-compat/build_spinel.sh`.

## Security and authority boundaries

- The workflow has **only** a `workflow_dispatch` trigger. It never runs on
  `push`, `pull_request` or `schedule`, and it never publishes on a PR branch
  artifact. Repository secrets are not used.
- Build and verification jobs are read-only: `build-gem` and `verify-oracle`
  use `contents: read`; `build-native` adds `issues: read` and
  `pull-requests: read` for live read-only observations; `verify-cruby` adds
  `issues: read`, `pull-requests: read` and `actions: read` (to resolve its
  gem-build artifact across rerun attempts); `preflight`, `stage` and
  `staging-check` add `actions: read` for run/artifact metadata. Only
  `release-draft` has `contents: write` (plus `actions: read`) and runs in the
  protected `release` environment. All actions are pinned to full commit SHAs,
  checkouts use `persist-credentials: false`, and repository secrets are never
  used.
- The ephemeral `github.token` is exposed as a step-scoped environment
  variable only to steps that call the GitHub API/`gh` or perform
  secret-redacting evidence sanitization (never at workflow/job scope and
  never as a repository secret). Steps that run code under test
  (`smoke_distribution.py` and `run_matrix.sh`) read the single-line live
  observation credential from **stdin** before sourcing helper scripts or
  launching any subprocess, keep it in a non-exported variable, and detach
  stdin from the credential channel so later children cannot read it.
  Non-target subprocesses do not inherit credential-bearing stdin: they use
  closed/`DEVNULL` stdin or an explicit credential-free staged fixture input
  (for example the Taisan selector request file staged for the smoke check).
  Explicit non-credential stdin input is permitted and never carries the
  observation credential. Only the explicitly invoked GitHub observation
  driver and the trusted post-observation output token scanner receive the
  credential via stdin (never in argv, environment variables, logs or
  evidence).
  The trusted provenance helper
  (`experiments/native-artifacts/source_provenance.sh`) is sourced and
  executed in the same shell after stdin has been detached, so it is inside
  the credential-isolation trust boundary rather than an untrusted child.
  This mechanism prevents accidental credential propagation to non-target
  subprocesses and recorded outputs; it is not a sandbox that isolates
  arbitrary untrusted code.
  At startup, both scripts unset `GH_TOKEN`/`GITHUB_TOKEN`. Token values are never
  printed or written to evidence; log sanitization receives the token value
  only in the sanitizer process environment and redacts it.
- `dry-run` defaults to strict release-candidate validation: exact version,
  `v<version>` tag, full 40-hex source commit matching the dispatched commit,
  clean source tree, committed `toolchain.json`/Spinel source pin, main
  ancestry and no existing tag or release.
- `candidate_override=true` is a dry-run-only infrastructure validation escape
  hatch for a pushed branch head with an existing tag/release. It still
  requires matching version/tag/commit, a clean tree and the committed pin,
  and the resulting approval package is explicitly marked
  `publication_eligible: false`. It can never be used by `release-draft`.
- Build and verification jobs never write tags, releases or assets. The only
  authoritative write job is `release-draft`, which runs in the protected
  `release` environment, requires `mode=release-draft` plus an exact
  authorization string, and creates only an annotated tag and a **draft**
  release from already staged bytes. It never performs final publication.
- Release control scripts are separated from the source under test.
  `preflight`, `stage`, `staging-check` and `release-draft` check out a
  `toolbox` tree at the dispatched workflow commit (`github.sha`) and run
  `toolbox/experiments/release/release_candidate.py` from it. In
  `preflight`, `stage` and `release-draft`, the caller-supplied source commit
  is checked out separately as `source` data; `staging-check` does not consume
  the source tree. The trusted toolbox preflight validates the source commit
  (full commit, clean tree, committed toolchain, main ancestry and conflict
  checks) before downstream jobs run; for `release-draft`, the trusted
  validation enforces `--ref refs/heads/main`, so `github.sha` is trusted
  `main`. `release-draft` never executes release/publish control code from
  `source_commit`. Read-only build/verify jobs build and test the validated
  source tree (including its record/verification helper calls) without write
  authority.

### Protected release environment (maintainer setup)

Configure a GitHub Actions environment named `release` for the repository
with:

- deployment branches restricted to `main`;
- required reviewers (at least one maintainer);
- no stored release credentials required by the workflow (it uses the
  ephemeral job token with `contents: write` only in `release-draft`).

The workflow references `environment: release`. If the repository environment
is not configured, the workflow still does not finalize a release: exact-byte
authorization and the separate manual final publication step remain mandatory
gates.

## Toolchain pin and hosted compiler provenance

Native builds use the committed Spinel source pin from `toolchain.json`
(`spinel.tag`, `spinel.commit`, `spinel.source.revision`) on standard
GitHub-hosted `macos-15` arm64 and `ubuntu-24.04` x86-64 runners. The workflow
asserts the actual runner OS/architecture and documented ABI/system-library
baseline (`libSystem` + Homebrew `openssl@3` on macOS; Ubuntu 24.04 glibc +
system OpenSSL 3 on Linux). It never uses moving upstream master/stable and
never edits committed pins.

The local manual release pins also record a locally built compiler binary
SHA256. A GitHub-hosted runner rebuilt from the same exact source commit may
have a different compiler binary byte hash because the hosted C compiler
version differs. The workflow calls `build_spinel.sh --sha <commit> --tag
<tag>`, which fetches the exact tag ref, verifies it points at the pinned
commit, and makes the compiler version output match the committed tag/commit
pin instead of `unreleased`. For the binary hash difference the workflow
passes the explicit `--compiler-build-info` file produced by `build_spinel.sh`; the tooling
requires the exact committed source commit/tag, matching `--version` output
and actual compiler binary SHA, embeds the build info in archive
`PROVENANCE.json` and verification provenance, and binds its digest into the
approval package. Without this explicit build info the existing strict binary
hash check is unchanged.

## Operator commands

### 1. Strict dry-run (release candidate build, verify and stage only)

Run from `main` with the reviewed full commit:

```sh
gh workflow run release-candidate.yml --ref main \
  -f version=0.2.0 \
  -f tag=v0.2.0 \
  -f source_commit=<40-hex-reviewed-main-commit> \
  -f mode=dry-run

gh run watch "$(gh run list --workflow release-candidate.yml --limit 1 --json databaseId --jq '.[0].databaseId')"
```

Dry-run produces:

- `release-staging-<run_id>-<run_attempt>` artifact containing exactly:
  - `dist/dan-<version>.gem`
  - `dist/dan-v<version>-macos-arm64.tar.gz`
  - `dist/dan-v<version>-linux-x86_64.tar.gz`
  - `dist/SHA256SUMS`
  - `approval-package.json` (source commit/tree, staging run/attempt,
    build/verify artifact IDs, checksums, sizes, verification results,
    NOT RUN boundaries and `approval_digest`);
- separate `release-verification-evidence-<run_id>-<run_attempt>` artifact
  with bounded sanitized logs/records (never inside user archives).

No tag, release, asset or publication is created.

### 2. Hosted infrastructure dry-run on an unmerged branch

This path exists only to exercise both native targets and the stage job on a
pushed branch before merge:

```sh
gh workflow run release-candidate.yml --ref issue-95-agent \
  -f version=0.1.1 -f tag=v0.1.1 \
  -f source_commit="$(git rev-parse HEAD)" \
  -f mode=dry-run -f candidate_override=true
```

The resulting approval package has `publication_eligible: false` and cannot
be used for `release-draft`.

### 3. Review the approval package

```sh
RUN_ID=<dry-run-run-id>
RUN_ATTEMPT=<run attempt shown for the run; 1 for a first attempt>
STAGING_ARTIFACT="release-staging-$RUN_ID-$RUN_ATTEMPT"
gh run download "$RUN_ID" -n "$STAGING_ARTIFACT" -D /tmp/dan-staging
jq . /tmp/dan-staging/approval-package.json
python3 experiments/release/release_candidate.py verify-staging \
  --staging /tmp/dan-staging \
  --version 0.2.0 --tag v0.2.0 --source-commit <commit> \
  --require-publication-eligible \
  --staging-run-id "$RUN_ID" \
  --staging-artifact-name "$STAGING_ARTIFACT"
```

Required verification in the package (no skipped/optional surface is claimed
PASS):

- CRuby regression (`bundle exec rake check`) for every version in
  `toolchain.json` `compatibility_matrix` (the verification job matrix is
  derived from the committed toolchain manifest by preflight), plus the
  frozen-string-literal oracle from `toolchain.json`;
- gem clean-install smoke for every supported CRuby matrix leg
  (`dan`, `dan-selector`, `dan-mcp` optional dependency boundary, gem
  metadata/allowlist/licensing, schemas, retained replay, Taisan selector
  contract, live read-only GitHub observation);
- native clean-runtime smoke and CRuby/native canonical parity for both
  `macos-arm64` and `linux-x86_64` (`dan`/`dan-selector`, package allowlist,
  schemas, fixed modes, dynamic-library allowlist, no Ruby runtime,
  verification-only artifacts excluded). macOS masks Ruby executables via
  `sandbox-exec`; GitHub-hosted Ubuntu 24.04 forbids the unprivileged
  bubblewrap user namespace, so Linux enforces clean runtime with empty
  `PATH`/`env -i`, no Ruby/gem linkage and CRuby/native parity instead of
  claiming `--mask-ruby`;
- optional CRuby MCP, native MCP, live Taisan launcher/admission and
  RubyGems.org are recorded as **NOT RUN** boundaries.

### 4. Maintainer authorization bound to exact bytes

The approval package records `approval_digest`, a SHA256 over the canonical
package content including all four artifact checksums/sizes, verification
results, source commit/tree, staging run and input artifact IDs. Compute:

```sh
DIGEST=$(jq -r .approval_digest /tmp/dan-staging/approval-package.json)
AUTH="authorize-release v0.2.0 <40-hex-source-commit> $DIGEST"
```

Record the approval in the release tracking issue. Authorization is exact:
tag, source commit and approval digest must match the downloaded staging
package; a dry-run result or version alone is never sufficient.

### 5. Authorized annotated tag + draft release (no final publication)

```sh
gh workflow run release-candidate.yml --ref main \
  -f version=0.2.0 -f tag=v0.2.0 \
  -f source_commit=<40-hex-source-commit> \
  -f mode=release-draft \
  -f staging_run_id="$RUN_ID" \
  -f staging_artifact_name="$STAGING_ARTIFACT" \
  -f authorization="$AUTH"
```

Preconditions fail closed on:

- missing/mismatched authorization or a candidate-override/non-eligible
  staging package;
- staging run not a successful `workflow_dispatch` run of
  `release-candidate.yml` from `main`, wrong `head_sha`, expired/missing
  staging artifact, or staging older than 7 days (`--max-staging-age-hours`);
- source checkout/version/toolchain/Spinel pin/release notes changed since
  staging, or staged/dist bytes/checksum mismatch;
- existing tag that is lightweight or points to another commit, existing
  published release, or draft assets with mismatched size/hash.

The job creates (or idempotently reuses a matching) annotated tag on the
exact source commit and a **draft** GitHub Release containing exactly the four
approved files (`dan-<version>.gem`, both native archives and `SHA256SUMS`)
with the versioned release notes body. It downloads the draft assets again
and runs `verify-release --expect draft` to check the annotated tag target,
release notes, asset metadata, downloaded bytes and `SHA256SUMS`. The job
never calls final publish, never moves a tag, and never overwrites a published
release.

### 6. Pre-publication maintainer verification and manual final publication

Before finalizing the draft, a maintainer verifies (the API verification
needs a token to read the draft release; `gh release download` uses the `gh`
login):

```sh
export GH_TOKEN="$(gh auth token)"
# Draft releases must be resolved through the releases list and asset API;
# `gh release download <tag>` does not resolve draft releases.
mkdir -p /tmp/dan-download
gh api "repos/ttbc-dev/dan/releases?per_page=100" > /tmp/dan-releases.json
RELEASE_ID=$(python3 -c 'import json,sys; rs=[r for r in json.load(open(sys.argv[1])) if r["tag_name"]==sys.argv[2]]; r=sorted(rs,key=lambda x:x["id"])[-1]; assert r["draft"] is True; print(r["id"])' /tmp/dan-releases.json v0.2.0)
gh api "repos/ttbc-dev/dan/releases/$RELEASE_ID/assets?per_page=100" \
  --jq '.[] | "\(.id)\t\(.name)"' | while IFS=$'\t' read -r id name; do
  gh api -H "Accept: application/octet-stream" "repos/ttbc-dev/dan/releases/assets/$id" \
    > "/tmp/dan-download/$name"
done
python3 experiments/release/release_candidate.py verify-release \
  --approval-package /tmp/dan-staging/approval-package.json \
  --version 0.2.0 --tag v0.2.0 --source-commit <commit> \
  --repository ttbc-dev/dan --expect draft --download-dir /tmp/dan-download \
  --repo .
```

Check the annotated tag target, release notes, exact asset set, sizes and
SHA256 values. Then finalize manually (never automated):

```sh
gh release edit v0.2.0 --draft=false --latest
```

### 7. Post-publication verification

```sh
gh release download v0.2.0 --dir /tmp/dan-published
python3 experiments/release/release_candidate.py verify-release \
  --approval-package /tmp/dan-staging/approval-package.json \
  --version 0.2.0 --tag v0.2.0 --source-commit <commit> \
  --repository ttbc-dev/dan --expect published --download-dir /tmp/dan-published
```

Then re-run the published-artifact smoke checks from the downloaded bytes.
`--allow-live-observation-pin` explicitly allows generating a verification-only
live observation pin even when a committed historical distribution pin exists;
without it smoke refuses to ignore an existing committed pin (use
`--expected-github-pin` for exact-pin verification):

Each verification leg gets its own fresh `--outdir`. `smoke_distribution.py`
refuses a non-empty `--outdir`, so do not reuse a directory across legs and do
not work around the check by deleting or overwriting earlier evidence.

```sh
# gem clean-install smoke: one fresh outdir per supported CRuby leg.
gh auth token | python3 experiments/release/smoke_distribution.py \
  --mode gem --package /tmp/dan-published/dan-0.2.0.gem \
  --ruby <cruby-3.4.13-ruby> --source-commit <commit> \
  --github-observation-pin-out /tmp/dan-post-publication/observations/gem-cruby-3.4.json \
  --allow-live-observation-pin \
  --outdir /tmp/dan-post-publication/gem-cruby-3.4 --repo "$PWD"

gh auth token | python3 experiments/release/smoke_distribution.py \
  --mode gem --package /tmp/dan-published/dan-0.2.0.gem \
  --ruby <cruby-4.0.10-ruby> --source-commit <commit> \
  --github-observation-pin-out /tmp/dan-post-publication/observations/gem-cruby-4.0.json \
  --allow-live-observation-pin \
  --outdir /tmp/dan-post-publication/gem-cruby-4.0 --repo "$PWD"

gh auth token | python3 experiments/release/smoke_distribution.py \
  --mode gem --package /tmp/dan-published/dan-0.2.0.gem \
  --ruby <cruby-4.1.0-ruby> --source-commit <commit> \
  --github-observation-pin-out /tmp/dan-post-publication/observations/gem-cruby-4.1.json \
  --allow-live-observation-pin \
  --outdir /tmp/dan-post-publication/gem-cruby-4.1 --repo "$PWD"

# native clean-runtime smoke. The verification-only github-smoke driver and
# custom-rule fixtures are never shipped in user archives or uploaded in the
# bounded evidence artifact; rebuild them from the same clean commit and
# committed Spinel pin (build_native_distribution.sh --verification-outdir)
# before running this post-publication smoke.
gh auth token | python3 experiments/release/smoke_distribution.py \
  --mode native --target macos-arm64 --mask-ruby --allow-rebuilt-compiler \
  --package /tmp/dan-published/dan-v0.2.0-macos-arm64.tar.gz \
  --github-driver <macos-verification-driver-path> \
  --github-observation-pin-out /tmp/dan-post-publication/observations/native-macos-arm64.json \
  --allow-live-observation-pin \
  --outdir /tmp/dan-post-publication/native-macos-arm64 --repo "$PWD"

# On Linux GitHub-hosted runners omit --mask-ruby (user namespace unavailable);
# use empty PATH/env-i and runtime-dependency checks there.
gh auth token | python3 experiments/release/smoke_distribution.py \
  --mode native --target linux-x86_64 --allow-rebuilt-compiler \
  --package /tmp/dan-published/dan-v0.2.0-linux-x86_64.tar.gz \
  --github-driver <linux-verification-driver-path> \
  --github-observation-pin-out /tmp/dan-post-publication/observations/native-linux-x86_64.json \
  --allow-live-observation-pin \
  --outdir /tmp/dan-post-publication/native-linux-x86_64 --repo "$PWD"
```

Record the post-publication result (re-download/checksum/version/startup/
smoke and README/release link checks) in the release tracking issue and
evidence document. Optional CRuby/native MCP and live Taisan remain NOT RUN
unless separately verified; do not report untested surfaces as PASS.

## Release checklist

- [ ] Version in `lib/dan/version.rb` and release notes
      `docs/release-notes-v<version>.md` committed on `main`; gem allowlist
      reviewed for the new version if needed; historical pins/artifacts
      untouched.
- [ ] For a new release version, add its expected selection-record digest to
      `EXPECTED_DIGESTS` in `experiments/release/smoke_distribution.py`
      (computed from the clean-start selection record for that version)
      before dispatching dry-run; smoke_distribution aborts at startup for a
      version without a mapping.
- [ ] CI required checks green on the reviewed source commit.
- [ ] Strict dry-run run PASS; approval package reviewed; artifact sizes and
      SHA256 values recorded; all verification results PASS and optional
      boundaries explicitly NOT RUN.
- [ ] Maintainer approval recorded with exact `authorize-release <tag>
      <source_commit> <approval_digest>`.
- [ ] `release-draft` run PASS in protected `release` environment (annotated
      tag + draft release only; no final publication).
- [ ] Maintainer pre-publication `verify-release --expect draft` PASS on
      downloaded draft assets, tag target, notes and checksums.
- [ ] Manual final publication (`gh release edit ... --draft=false`).
- [ ] Post-publication `verify-release --expect published` and artifact
      smoke/version/link verification PASS recorded.

## Failure recovery and idempotency

- **Partial tag/draft failure:** rerun `release-draft` with the same staging
  run/artifact and authorization. If an annotated tag already exists and
  points at the exact source commit it is reused without moving; if a draft
  release exists with the same name/body and matching existing assets, only
  missing approved assets are uploaded. Existing assets are never replaced.
- **Mismatched or corrupt state:** a lightweight tag, a tag pointing to
  another commit, a published release, a draft with different notes/assets,
  or an asset with a different size/hash causes a fail-closed refusal. Do not
  move the tag or overwrite a published release. Inspect the draft/release
  manually, delete only an incomplete draft after maintainer review, and
  restart from a new approved dry-run staging package if source/notes
  changed.
- **Workflow rerun:** the stage job downloads all artifacts from the run and
  selects, per input key, the highest non-expired attempt within the same run,
  validating that build records match the selected artifact name/attempt.
  This supports rerunning failed jobs without merging same-key files or
  accepting mismatched attempt provenance.
- **Stale/missing/expired staging:** artifacts are retained 14 days and
  release-draft rejects staging older than 7 days or missing artifacts. Run a
  new strict dry-run and obtain a new exact approval.
- **Changed source:** if the approved source commit is no longer on `main`,
  or release notes, toolchain pins or any staged byte changed after approval,
  `release-draft` fails closed. Never rebuild or substitute bytes after
  approval; stage and approve a new dry-run package.
- **Authorization mismatch:** regenerate the exact authorization from the
  reviewed package; do not weaken comparison.

## Resource bounds

- Job timeouts: preflight 10m, gem build 15m, native build+verify 90m,
  per-CRuby verification 30m, oracle 30m, stage 15m, staging check 10m,
  draft release 15m.
- Concurrency is keyed by version + source commit with
  `cancel-in-progress: false`.
- Staging/evidence/draft-record artifacts retained 14 days; intermediate
  build/verify input artifacts 7 days.
- The workflow is manual only and combines native build+verify per target so
  Spinel is built once per target per dispatch. It does not run on push/PR/
  schedule and does not replace the advisory upstream compatibility workflow,
  avoiding duplicate scheduled macOS runner use.
