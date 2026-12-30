# Dan v0.1.1 distribution packaging and verification

Status: **release preparation in progress — final v0.1.1 candidate not yet
built.** This document is the v0.1.1 distribution procedure. The published
v0.1.0 procedure and historical evidence remain in
[docs/distribution-v0.1.md](distribution-v0.1.md) and are not rewritten.
Release checklist: [docs/release-v0.1.1.md](release-v0.1.1.md). Release notes:
[docs/release-notes-v0.1.1.md](release-notes-v0.1.1.md).

No tag, GitHub Release, asset upload, RubyGems publication or repository
visibility/security-setting change is performed by this procedure. Publication
requires explicit maintainer approval of the exact candidate bytes.

## Distribution artifacts

| Artifact | Form | Contents |
| --- | --- | --- |
| GitHub source | repository tree at the approved `v0.1.1` tag | committed tree; GitHub-generated source archive created when the release is published |
| `dan-0.1.1.gem` | RubyGems package built from `dan.gemspec` | deliberate allowlist: `lib/**/*.rb`, `exe/*`, `schemas/**/*.json`, user-facing docs including v0.1.1 release notes, `README.md`, `toolchain.json`, `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/**/*`; excludes tests, experiments, internal results/pins and release working docs |
| `dan-v0.1.1-macos-arm64.tar.gz` | user-facing native distribution for macOS arm64 | `dan`, `dan-selector`, `schemas/`, `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/`, `README.md`, `USAGE.md`, `docs/`, `PROVENANCE.json` |
| `dan-v0.1.1-linux-x86_64.tar.gz` | user-facing native distribution for Linux x86-64 | same layout as macOS arm64 |
| `SHA256SUMS` | checksums of the built distribution files | `dan-0.1.1.gem`, `dan-v0.1.1-macos-arm64.tar.gz`, `dan-v0.1.1-linux-x86_64.tar.gz` |

Native archives are built with the verified Spinel pin in `toolchain.json`
(tag `2026.11.29`, commit `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`); the
compiler binary SHA256 is checked against `toolchain.json` and recorded in
each archive's `PROVENANCE.json`. Archives are AOT-distributed and dynamically
linked, not statically linked; they need no Ruby runtime and do not link
CRuby, libruby, gems or RubyMCP.

## Version-parameterized release tooling

The release tooling derives the version instead of hardcoding v0.1.0:

- `experiments/release/build_native_distribution.sh` reads `VERSION` from
  `lib/dan/version.rb`, validates `MAJOR.MINOR.PATCH`, and uses it for the
  staging path (`/tmp/dan-release-src-v<version>`), archive root
  (`dan-v<version>-<target>`) and `PROVENANCE.json` `version`.
- `experiments/release/smoke_distribution.py` derives `<version>` from the
  package filename (`dan-<version>.gem` or `dan-v<version>-<target>.tar.gz`),
  verifies version output/metadata/provenance and the selection-record digest
  for that version, and accepts an explicit verification-only observation pin
  through `--expected-github-pin` (its in-repo fallback is
  `docs/pins/distribution-v<version>.json`).
- `experiments/release/gem_github_smoke.rb` activates the installed `dan` gem
  without a hardcoded version.
- `experiments/release/verify_release.rb` remains the historical v0.1.0
  release-pin and example verifier used by the preserved v0.1.0 evidence and
  advisory upstream lane; it is not the v0.1.1 candidate build tool.
- v0.1.0 historical pins, evidence, release notes and assets are left
  untouched.

## Final candidate build procedure

Run from a clean checkout at the approved merged `main` commit on each build
host (`source_dirty=0` is required). Verification logs go to a separate
directory such as `$HOME/releases/dan-v0.1.1-verification/`; only the four
distribution files go to `$HOME/releases/dan-v0.1.1/`.

```sh
VERSION=0.1.1
COMMIT=$(git rev-parse HEAD)
test -z "$(git status --porcelain --untracked-files=all)"
DIST="$HOME/releases/dan-v0.1.1"
VERIFY="$HOME/releases/dan-v0.1.1-verification"
mkdir -p "$DIST" "$VERIFY"

# 1. Ruby gem (no publication)
gem build dan.gemspec --output "$DIST/dan-$VERSION.gem"

# 2. Native macOS arm64 archive from the clean checkout
experiments/release/build_native_distribution.sh \
  --spinel "$HOME/.local/spinel-2026.11.29/bin/spinel" \
  --outdir "$DIST" \
  --verification-outdir "$VERIFY/native-macos-arm64"

# 3. Native Linux x86-64 archive from the same committed tree on Linux
git bundle create /tmp/dan-release-$VERSION.bundle HEAD
scp /tmp/dan-release-$VERSION.bundle taisan-vps:/tmp/
ssh taisan-vps "rm -rf /tmp/dan-release-src-checkout-$VERSION && \
  git clone -q /tmp/dan-release-$VERSION.bundle /tmp/dan-release-src-checkout-$VERSION && \
  git -C /tmp/dan-release-src-checkout-$VERSION checkout -q $COMMIT && \
  cd /tmp/dan-release-src-checkout-$VERSION && \
  experiments/release/build_native_distribution.sh \
    --spinel /root/.local/spinel-2026.11.29/bin/spinel \
    --outdir /tmp/dan-release-$VERSION \
    --verification-outdir /tmp/dan-release-verification-$VERSION"
scp taisan-vps:/tmp/dan-release-$VERSION/dan-v$VERSION-linux-x86_64.tar.gz "$DIST/"

# 4. SHA256SUMS of the actual built files
python3 - "$DIST" "$VERSION" <<'PY'
import hashlib, os, sys
d, v = sys.argv[1], sys.argv[2]
names = ["dan-%s.gem" % v, "dan-v%s-linux-x86_64.tar.gz" % v,
         "dan-v%s-macos-arm64.tar.gz" % v]
lines = []
for name in names:
    digest = hashlib.sha256(open(os.path.join(d, name), "rb").read()).hexdigest()
    lines.append("%s  %s" % (digest, name))
with open(os.path.join(d, "SHA256SUMS"), "w") as f:
    f.write("\n".join(lines) + "\n")
PY

# 5. Verify recorded checksums
(cd "$DIST" && (sha256sum -c SHA256SUMS 2>/dev/null || shasum -a 256 -c SHA256SUMS)) \
  | tee "$VERIFY/SHA256SUMS.check.txt"
```

### GitHub observation pin without dirtying the build checkout

The build checkout must remain clean before and during artifact creation:
`git status --porcelain --untracked-files=all` must be empty and the source
commit must be the approved release source commit. Do **not** create
`docs/pins/distribution-v0.1.1.json` inside the build checkout before building:
an untracked file makes `source_dirty=1` and the native builder correctly
refuses to package, while committing it would change the source commit.

Instead, generate the candidate observation pin in the separate verification
directory:

```sh
# After a successful read-only observation against ttbc-dev/dan, validate
# status/complete/coverage/schema_valid/token_leaked and save the sanitized
# summary JSON outside the repository.
cp "$VERIFY/live-observation-summary.json" "$VERIFY/observation-summary.json"

python3 - "$VERIFY/observation-summary.json" \
         "$VERIFY/distribution-v$VERSION.json" <<'PY'
import json, sys
summary = json.load(open(sys.argv[1], encoding="utf-8"))
required = ["status", "complete", "coverage", "issues_count",
            "dependencies_count", "digest", "schema_valid", "token_leaked"]
assert summary.get("status") == "ok", "GitHub observation failed"
assert summary.get("complete") is True, "GitHub observation incomplete"
assert summary.get("coverage") == {"issues": "complete",
                                   "dependencies": "complete",
                                   "in_flight": "complete"}
assert summary.get("schema_valid") is True, "snapshot schema invalid"
assert summary.get("token_leaked") is False, "credential token leaked"
missing = [key for key in required if key not in summary]
assert not missing, "observation summary missing fields: %r" % missing
doc = {"github_smoke": {"legs": {"leg0": {"summary": {
    key: summary[key] for key in required
}}}}}
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(doc, f, sort_keys=True, indent=2)
    f.write("\n")
PY
```

Pass this verification-only file explicitly to every smoke run with
`--expected-github-pin "$VERIFY/distribution-v$VERSION.json"`. Never overwrite
`docs/pins/distribution-v0.1.0.json`, and never relax the smoke assertions.
The historical v0.1.0 pin recorded 36 issues; later repository issue/PR state
changes (for example the 48 observed after #72) legitimately change the
observation digest, which is why the final candidate records a new sanitized
observation pin in the verification directory rather than editing history.

Only after the candidate build and verification complete may a reviewed
evidence-only commit record
`docs/pins/distribution-v0.1.1.json` from that verification copy. If the tag
target/evidence commit differs from the packaged source commit, verify that
the diff between the commits touches only non-shipped evidence/working files
and that every distributed file is byte-identical between the two commits
(for example compare the gemspec file list and the native package file list
with `git diff --name-only <packaged-commit> <evidence-commit>` and
`git show <commit>:<path>` hashes).

## Mandatory verification matrix

All final candidate checks run against the committed merged `main` tree and
its exact built artifacts. Logs and exit codes are retained under the separate
verification directory.

### CRuby regression (all required)

- CRuby `3.4.13`: full `bundle exec rake check` — PASS required.
- CRuby `4.0.10`: full `bundle exec rake check` — PASS required.
- CRuby `4.1.0`: full `bundle exec rake check` — PASS required.
- CRuby `4.1.0` with `RUBYOPT=--enable-frozen-string-literal`: full suite —
  PASS required.

Optional `TAISAN_BIN` tests skipped without the binary are recorded as
NOT RUN, not PASS.

### Gem distribution smoke (all three CRuby runtimes)

For CRuby `3.4.13`, `4.0.10` and `4.1.0`:

```sh
gh auth token | python3 experiments/release/smoke_distribution.py \
  --mode gem --package "$DIST/dan-$VERSION.gem" \
  --ruby "$HOME/.local/share/mise/installs/ruby/<version>/bin/ruby" \
  --source-commit "$COMMIT" \
  --expected-github-pin "$VERIFY/distribution-v$VERSION.json" \
  --outdir "$VERIFY/gem-cruby<version>" --repo "$PWD"
```

The smoke covers version/help, configuration validation, selection, explain,
retained replay, custom rules, GitHub read-only observation with token scan,
Taisan selector contract and sidecar mode, gem metadata/Ruby version bounds,
package contents/licensing and source-commit byte matching.

### Native distribution smoke (both targets)

```sh
gh auth token | python3 experiments/release/smoke_distribution.py \
  --mode native --target macos-arm64 --mask-ruby \
  --package "$DIST/dan-v$VERSION-macos-arm64.tar.gz" \
  --github-driver "$VERIFY/native-macos-arm64/macos-arm64/github-smoke" \
  --expected-github-pin "$VERIFY/distribution-v$VERSION.json" \
  --outdir "$VERIFY/native-smoke-macos-arm64" --repo "$PWD"
```

Run the equivalent Linux command on the Linux host with `--target linux-x86_64`
and the Linux verification driver directory. The smoke covers `dan` and
`dan-selector` behavior, Ruby runtime absence/masking, package contents and
fixed modes, deterministic archive layout, sibling schema resolution and
tamper rejection, package/verification provenance, source-commit byte
matching, dynamic-library allowlist, SHA256 and token scan. CRuby/native
canonical parity is verified with the existing
`experiments/native-artifacts/run_matrix.sh` + `compare_legs.sh` harness on
the final source commit.

### Security and integrity

- Scan verification logs and package outputs for credentials/tokens.
- Confirm user archives contain only the documented allowlist (no
  `github-smoke`, `rules/`, compile logs, evidence or internal scripts).
- Confirm public CI required checks still match `test (CRuby 3.4.13)`,
  `test (CRuby 4.0.10)`, `test (CRuby 4.1.0)` and
  `oracle (frozen-string-literal)`, and repository security settings are
  unchanged.
- Confirm the v0.1.0 tag, release assets, pins, results and release notes are
  unchanged.

## Publication approval package

After all mandatory checks pass, prepare the publication approval package with:
executive summary; GO / CONDITIONAL GO / NO-GO recommendation; release scope;
final source commit/tree/tag target; CI run URL and all four job results;
artifact list with sizes, SHA256 and durable storage path; all regression,
smoke and parity results; toolchain/compiler/runtime provenance; release notes
and known limitations; residual risks, NOT RUN items and follow-up Issues;
and exact publication steps. Create the release tracking Issue if one does not
exist and record the approval package and verification evidence there.

## Publication gate and post-publication plan

No `v0.1.1` tag, GitHub Release/draft, asset upload or RubyGems.org
publication is performed before explicit maintainer approval of the exact
candidate bytes. The repository is already public, so v0.1.0 Gate 1 is not
needed.

After approval: create and push the annotated `v0.1.1` tag at the approved tag
target, publish the GitHub Release with the approved notes and exact four
files, re-download and SHA256-verify published assets, run
version/startup/smoke checks from published artifacts, verify README/docs/
release links, and update the release checklist and tracking Issue.

## NOT RUN

- Release preparation final candidate build, final verification and
  publication approval package: NOT RUN until the preparation PR merges.
- Tag/release/asset publication, post-publication verification and RubyGems.org
  publication: NOT RUN.
- Optional native MCP artifact, other native targets, live Taisan
  launcher/admission E2E rerun and advisory upstream checks as release gates:
  NOT RUN / non-blocking.
