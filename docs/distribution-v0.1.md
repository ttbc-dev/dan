# Dan v0.1.0 distribution packaging and verification

Status: **final v0.1.0 release candidate prepared and verified by issue #70
(2026-12-29); publication pending Gate 1 and Gate 2 maintainer approval**.
Final candidate results and artifact hashes:
[docs/results/2026-12-29-v0.1.0-release-candidate.md](results/2026-12-29-v0.1.0-release-candidate.md);
machine-readable final pin:
[docs/pins/distribution-v0.1.0.json](pins/distribution-v0.1.0.json).
Historical issue #60 preparation results:
[docs/results/2026-12-28-v0.1.0-distribution.md](results/2026-12-28-v0.1.0-distribution.md)
(retained as historical evidence; superseded by the final candidate pin).
No tag, GitHub release, RubyGems publication or repository visibility change
is performed by this procedure.

## Distribution artifacts

| Artifact | Form | Contents |
| --- | --- | --- |
| GitHub source | repository tree at the recorded source commit | the committed tree; GitHub-generated source archives are created only when a release/tag is published (NOT RUN in #60) |
| `dan-0.1.0.gem` | RubyGems package built from `dan.gemspec` | deliberate allowlist: `lib/**/*.rb`, `exe/*`, `schemas/**/*.json`, user-facing docs listed in `dan.gemspec`, `README.md`, `toolchain.json`, `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/**/*`; excludes internal results/pins/release working docs |
| `dan-v0.1.0-macos-arm64.tar.gz` | user-facing native distribution for macOS arm64 | `dan`, `dan-selector`, `schemas/`, `LICENSE-MIT`, `LICENSE-APACHE`, `NOTICE`, `THIRD_PARTY.md`, `licenses/`, `README.md`, `USAGE.md`, `docs/`, `PROVENANCE.json` |
| `dan-v0.1.0-linux-x86_64.tar.gz` | user-facing native distribution for Linux x86-64 | same layout as macOS arm64 |
| `SHA256SUMS` | checksums of the actual built distribution files | `dan-0.1.0.gem`, `dan-v0.1.0-macos-arm64.tar.gz`, `dan-v0.1.0-linux-x86_64.tar.gz` |

Native archives are built with the verified Spinel pin in `toolchain.json`
(tag `2026.11.29`, commit `355f03cb3c2b2fa2ce345dce8986419a0e8b815d`); the
compiler binary SHA256 is checked against `toolchain.json` and recorded in
each archive's `PROVENANCE.json`. The archives are AOT-distributed,
dynamically linked binaries, not statically linked; they need no Ruby runtime
and do not link CRuby, libruby, gems or RubyMCP.

### User distribution versus verification-only artifacts

Only the files listed in the `PROVENANCE.json` `files` map are in the user
archives. Verification-only tooling from the #20 native harness is
intentionally **not** shipped in the user archives:

- `github-smoke` (compiled clean-runtime GitHub observation driver);
- compiled custom-rule fixture binaries under `rules/`;
- compile logs, target/leg manifests, parity logs and other evidence.

The #20 harness (`experiments/native-artifacts/build_artifacts.sh`) still
builds those verification-only artifacts because the clean-runtime matrix
needs them. `experiments/release/build_native_distribution.sh` reuses that
harness unchanged and copies only the user subset into the archive; with
`--verification-outdir DIR` it writes the verification-only driver, fixtures
and compile logs to a separate directory that is never packed into the user
archive.

`PROVENANCE.json` binds each archive to its clean source revision
(`source_commit`, `source_dirty=0`, `source_manifest_sha256`), the pinned
Spinel version/binary hash, and the SHA256 of every packaged file including
`dan`, `dan-selector` and the frozen `schemas/` set. The source manifest is
the same per-file manifest used by the #20 native evidence
(`experiments/native-artifacts/source_provenance.sh`). The distribution
smoke test also compares every non-binary packaged file byte-for-byte with
its blob at the recorded `source_commit`.

The `USAGE.md` in the archive is the user-facing guide
[usage-v0.1.md](usage-v0.1.md), and `docs/native-artifacts-v1.md` in the
archive is the self-contained user runtime contract
[native-artifacts-v0.1-user.md](native-artifacts-v0.1-user.md). The
repository release procedure in this file is not shipped in user archives.

## Native runtime and dynamic-library dependencies

The native binaries require the platform system libraries plus OpenSSL 3 for
HTTPS/TLS:

| Target | Approved libraries | Host requirement |
| --- | --- | --- |
| `macos-arm64` | `/usr/lib/libSystem.B.dylib`, `/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib`, `/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib` | macOS arm64 with Homebrew `openssl@3` installed; a host without the OpenSSL 3 pair cannot run the HTTPS-capable artifact |
| `linux-x86_64` | `/lib/x86_64-linux-gnu/libc.so.6`, `/lib/x86_64-linux-gnu/libm.so.6`, `/lib/x86_64-linux-gnu/libssl.so.3`, `/lib/x86_64-linux-gnu/libcrypto.so.3`, `/lib64/ld-linux-x86-64.so.2` | Ubuntu 24.04 x86-64 with glibc and system OpenSSL 3 |

No other dynamic library is admitted. Exact per-archive `otool -L` / `ldd`
output is recorded with the issue #60 evidence and checked fail-closed by the
distribution smoke test. The full contract is
[docs/native-artifacts-v1.md](native-artifacts-v1.md).

## User installation and usage

Native archive (no Ruby required):

```sh
mkdir -p /tmp/dan && tar -xzf dan-v0.1.0-macos-arm64.tar.gz -C /tmp/dan
/tmp/dan/dan-v0.1.0-macos-arm64/dan version
/tmp/dan/dan-v0.1.0-macos-arm64/dan help
/tmp/dan/dan-v0.1.0-macos-arm64/dan validate-config --config /path/to/config.yaml
```

`Dan::Schema.schema_root` resolves the complete sibling `schemas/` directory
beside the executable first; no source checkout or working-directory layout
is used. Run `dan-selector` with
`--policy POLICY.json --snapshot SNAPSHOT.json [--sidecar RECORD.json] < request.json`
as documented in [docs/cli-v1.md](cli-v1.md) and
[docs/taisan-selector-v1.md](taisan-selector-v1.md).

Ruby gem (CRuby 3.4.x or 4.0.x):

```sh
gem install --local dan-0.1.0.gem
dan version
dan select --snapshot SNAPSHOT.json --config CONFIG.yaml
dan select --snapshot SNAPSHOT.json --config CONFIG.yaml \
  --sidecar selection-record.json
dan replay --record selection-record.json
dan explain --issue OWNER/NAME#N --record selection-record.json
dan-selector --policy POLICY.json --snapshot SNAPSHOT.json < request.json
```

The gem has no runtime gem dependency. `ruby-mcp` is optional and is not
required by the gem: `dan` and `dan-selector` work without it, and `dan-mcp`
fails with an explicit optional-dependency message when `ruby_mcp` is not on
the load path. `dan-mcp` is not included in the native archives (its native
Spinel artifact is NOT RUN and MCP is optional for v0.1).

Read-only GitHub observation is provided by the library adapter
(`Dan::Adapters::GitHub::Source`); it is not a `dan` CLI subcommand in v0.1.
The gem smoke test exercises it through the installed gem; the native smoke
test uses the verification-only `github-smoke` binary compiled from the same
source revision and pinned Spinel (excluded from the user archive).

## Reproducible release build and packaging procedure

All local build/test commands run from a clean committed git checkout on the
target host (`source_dirty=0` is required for packaging). The native build
requires `--repo` to be a git worktree root at the build commit; it refuses
to reuse an existing `/tmp/dan-release-src-v0.1.0` directory, stages the
exact committed tree with `git archive` (never untracked/ignored working
files) at that fixed compile path, and verifies that the staged source
manifest digest equals the clean repository provenance digest. The pinned
Spinel compiler's embedded source paths are therefore stable and independent
of the developer checkout location. The tar/gzip writer is deterministic
(sorted entries, uid/gid 0, mtime 0, fixed 0644/0755 modes, gzip mtime 0 and
no filename); the smoke test verifies these archive metadata properties.

On a host without GitHub credentials, transfer the committed repository with
`git bundle` (or a normal clone) so the build still runs on a real git
checkout at the exact commit.

```sh
DIST=/tmp/dan-release-v0.1.0
mkdir -p "$DIST"

# 1. Ruby gem (no publication)
gem build dan.gemspec --output "$DIST/dan-0.1.0.gem"

# 2. Native macOS arm64 archive from the clean checkout
experiments/release/build_native_distribution.sh \
  --spinel "$HOME/.local/spinel-2026.11.29/bin/spinel" \
  --outdir "$DIST" \
  --verification-outdir /tmp/dan-release-verification-v0.1.0

# 3. Native Linux x86-64 archive from the same committed source tree.
#    Use a real git checkout at the same commit on the Linux host.
COMMIT=$(git rev-parse HEAD)
git bundle create /tmp/dan-issue-60.bundle HEAD
scp /tmp/dan-issue-60.bundle taisan-vps:/tmp/
ssh taisan-vps "rm -rf /tmp/dan-issue-60-src && \
  git clone -q /tmp/dan-issue-60.bundle /tmp/dan-issue-60-src && \
  git -C /tmp/dan-issue-60-src checkout -q $COMMIT && \
  cd /tmp/dan-issue-60-src && \
  experiments/release/build_native_distribution.sh \
    --spinel /root/.local/spinel-2026.11.29/bin/spinel \
    --outdir /tmp/dan-release-v0.1.0 \
    --verification-outdir /tmp/dan-release-verification-v0.1.0"
scp taisan-vps:/tmp/dan-release-v0.1.0/dan-v0.1.0-linux-x86_64.tar.gz "$DIST/"

# 4. Record checksums of the actual built files
python3 - "$DIST" <<'PY'
import hashlib, os, sys
d = sys.argv[1]
names = ["dan-0.1.0.gem", "dan-v0.1.0-linux-x86_64.tar.gz", "dan-v0.1.0-macos-arm64.tar.gz"]
lines = []
for name in names:
    h = hashlib.sha256(open(os.path.join(d, name), "rb").read()).hexdigest()
    lines.append("%s  %s" % (h, name))
with open(os.path.join(d, "SHA256SUMS"), "w") as f:
    f.write("\n".join(lines) + "\n")
PY

# 5. Record the SHA256SUMS verification output
(cd "$DIST" && (sha256sum -c SHA256SUMS 2>/dev/null || shasum -a 256 -c SHA256SUMS) \
  | tee "$DIST/SHA256SUMS.check.txt")
```

The archive builder intentionally requires a clean tree; the source commit
recorded in `PROVENANCE.json` is the commit the archive was built from. Only
the committed source tree at that revision is distributed as GitHub source
(no tag/release is created here).

## Distribution smoke tests (clean environments)

The smoke harness stages controlled inputs into a temporary directory and
runs the actual built package from `/` with a minimal environment, no
development checkout on the load path/PATH, and no `BUNDLE_GEMFILE`:

```sh
# Native clean-runtime smoke (no Ruby needed). Use --mask-ruby on both
# platforms: macOS denies process-exec of host Ruby candidates with
# sandbox-exec; Linux hides/masks Ruby files with bubblewrap. The build
# wrote verification-provenance.json beside the verification-only driver
# and the smoke test checks the driver SHA/pin against the archive
# PROVENANCE.json. --outdir must be a new or empty directory.
gh auth token | python3 experiments/release/smoke_distribution.py \
  --mode native --target macos-arm64 --mask-ruby \
  --package "$DIST/dan-v0.1.0-macos-arm64.tar.gz" \
  --github-driver /tmp/dan-release-verification-v0.1.0/macos-arm64/github-smoke \
  --outdir /tmp/dan-release-smoke/native-macos-arm64 --repo "$PWD"

# Linux native smoke on the Linux host (after transferring the archive and
# verification-only driver directory from /tmp/dan-release-verification-v0.1.0)
# uses the same command with --target linux-x86_64 --mask-ruby.

# Ruby gem smoke (clean isolated GEM_HOME/HOME, installed from the local .gem).
# --source-commit is the clean git commit the gem was built from; the smoke
# test compares every installed gem file with that commit's gemspec file set.
gh auth token | python3 experiments/release/smoke_distribution.py \
  --mode gem --package "$DIST/dan-0.1.0.gem" \
  --ruby "$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby" \
  --source-commit "$(git rev-parse HEAD)" \
  --outdir /tmp/dan-release-smoke/gem-cruby40 --repo "$PWD"
```

Each leg verifies: version/help, `validate-config`, `select`, `explain`,
retained `replay`, GitHub read-only observation (token never logged and
independently scanned from outputs; core summary values compared with
`docs/pins/distribution-v0.1.0.json`), Taisan selector protocol (wire
response and mode-0600 sidecar), schema discovery (sibling schemas for native
with a tampered-schema negative control / installed gem schema path),
runtime dependencies (exact approved dynamic-library paths plus OpenSSL 3 for
native; empty runtime-dependency list and optional MCP for gem), package
contents and fixed modes, archive determinism metadata, provenance bound to
the recorded source commit (including comparison of packaged non-binary
files with that commit), the fixed compile path in native binaries and
absence of the developer checkout path, and the gem payload bidirectionally
against the explicit build commit's gemspec file set.

## Final candidate verification (issue #70)

Final source commit `678bf723021e3a2a8a8ba49a4e4fc18f1778d82d` (clean checkout,
`source_dirty=0`, source manifest digest
`e156640e24dc85b0ca67d21b357160282c396096fa965849bcc60992190acdc0`) was
rebuilt with pinned Spinel `2026.11.29` / `355f03cb`. Final artifacts:

| Artifact | Size | SHA256 |
| --- | ---: | --- |
| `dan-0.1.0.gem` | 249856 | `560a4fcbd3462e1166c976ae20e8d5aaa9df1b3d36f32287b1fe0831baaeab55` |
| `dan-v0.1.0-macos-arm64.tar.gz` | 5102788 | `4bc447c69f03f4271846a707eb01de6375ad150dea60d81151c45dd790f5bc45` |
| `dan-v0.1.0-linux-x86_64.tar.gz` | 5400484 | `7261f3ab432d08baa04b4c8cd9f5197f1315bb63cd414428d015c7ba50d478f3` |
| `SHA256SUMS` | 273 | `0e6e2564e37ec1de38749897d359c495eb07c090da38614b232b45ce0e9e7caa` |

Artifacts are stored durably at `$HOME/releases/dan-v0.1.0/` with verbose
verification output at `$HOME/releases/dan-v0.1.0-verification/` and committed
summaries/logs under
`docs/results/2026-12-29-v0.1.0-release-candidate/`. Clean-install gem smoke
on CRuby 3.4.13/4.0.10 and clean-runtime native smokes on macOS arm64/Linux
x86-64 all **PASS**, including live GitHub observation and token scan. The
final pin supersedes the #60 pin for release verification.

## NOT RUN

- Repository public visibility, tag creation, GitHub release/source archive
  publication and RubyGems publication: NOT RUN (require Gate 1/Gate 2
  maintainer approval and separate human-approved release actions).
- Public GitHub-hosted runner execution and post-public-visibility security
  settings: NOT RUN (to verify after Gate 1 approval).
- Native targets beyond `macos-arm64` and `linux-x86_64`: NOT RUN.
- Optional MCP native artifact: NOT RUN (same pinned-Spelin limitation as
  #20; MCP is optional for v0.1).
