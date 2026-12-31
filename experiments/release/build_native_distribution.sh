#!/usr/bin/env bash
# build_native_distribution.sh — build one user-facing native distribution
# archive for the version in lib/dan/version.rb with the existing
# pinned-Spinel harness.
#
# Usage:
#   build_native_distribution.sh --spinel PATH --outdir DIR [--repo DIR]
#     [--verification-outdir DIR] [--compiler-build-info FILE]
#
# Reuses experiments/native-artifacts/build_artifacts.sh unchanged (same
# pinned Spinel compiler hash/version and per-file source manifest) and then
# packages ONLY the user distribution subset: dan, dan-selector, frozen
# schemas/, LICENSE-MIT, LICENSE-APACHE, NOTICE, THIRD_PARTY.md,
# licenses/, README, usage/contract/licensing docs and PROVENANCE.json.
# Verification-only artifacts (github-smoke, compiled custom-rule fixtures,
# compile logs, evidence) are never added to the user archive. When
# --verification-outdir is given, they are written to a separate directory.
#
# The archive is a deterministic gzip/ustar tar: sorted entries, uid/gid 0,
# mtime 0, fixed permissions. The clean-source requirement (source_dirty=0)
# binds the archive to a committed source revision and source-manifest
# digest.

set -euo pipefail

SPINEL=""
OUTDIR=""
REPO=""
VERIFY_OUTDIR=""
COMPILER_BUILD_INFO=""
while [ $# -gt 0 ]; do
  case "$1" in
    --spinel) SPINEL=${2:-}; shift 2 ;;
    --outdir) OUTDIR=${2:-}; shift 2 ;;
    --repo) REPO=${2:-}; shift 2 ;;
    --verification-outdir) VERIFY_OUTDIR=${2:-}; shift 2 ;;
    --compiler-build-info) COMPILER_BUILD_INFO=${2:-}; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$SPINEL" ] && [ -n "$OUTDIR" ] || {
  echo "usage: build_native_distribution.sh --spinel PATH --outdir DIR [--repo DIR] [--verification-outdir DIR] [--compiler-build-info FILE]" >&2
  exit 64
}
if [ -n "$COMPILER_BUILD_INFO" ] && [ ! -f "$COMPILER_BUILD_INFO" ]; then
  echo "missing --compiler-build-info file: $COMPILER_BUILD_INFO" >&2
  exit 64
fi
if [ -z "$REPO" ]; then
  REPO=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
fi
REPO_REAL=$(CDPATH='' cd -- "$REPO" && pwd -P) || {
  echo "cannot resolve repository path: $REPO" >&2
  exit 69
}
TOP_REAL=$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null) || {
  echo "distribution build requires a git checkout at the repository root: $REPO" >&2
  exit 69
}
TOP_REAL=$(CDPATH='' cd -- "$TOP_REAL" && pwd -P) || {
  echo "cannot resolve repository toplevel" >&2
  exit 69
}
[ "$TOP_REAL" = "$REPO_REAL" ] || {
  echo "distribution build requires --repo to be the git worktree toplevel: $REPO" >&2
  exit 69
}
VERSION=$(sed -n 's/^[[:space:]]*VERSION[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$REPO/lib/dan/version.rb" | head -n 1)
if ! python3 - "$VERSION" <<'PYVER'
import re, sys
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", sys.argv[1]):
    sys.exit(1)
PYVER
then
  echo "invalid or missing Dan version in lib/dan/version.rb: '$VERSION'" >&2
  exit 69
fi
. "$REPO/experiments/native-artifacts/source_provenance.sh" || {
  echo "cannot load source provenance helper from $REPO" >&2
  exit 69
}
validate_safe_scratch_dir --outdir "$OUTDIR" "$REPO"
if [ -n "$VERIFY_OUTDIR" ]; then
  validate_safe_scratch_dir --verification-outdir "$VERIFY_OUTDIR" "$REPO"
fi
[ -x "$SPINEL" ] || { echo "spinel not executable: $SPINEL" >&2; exit 69; }

UNAME_SM=$(uname -sm)
case "$UNAME_SM" in
  "Darwin arm64") TARGET=macos-arm64 ;;
  "Linux x86_64") TARGET=linux-x86_64 ;;
  *) echo "unsupported build host for pinned Spinel distribution: $UNAME_SM" >&2; exit 69 ;;
esac

WORK=$(mktemp -d /tmp/dan-release-build.XXXXXX)
validate_safe_scratch_dir --workdir "$WORK" "$REPO"
SRC_STAGE=/tmp/dan-release-src-v$VERSION
validate_safe_scratch_dir --src-stage "$SRC_STAGE" "$REPO"
CREATED_SRC_STAGE=0
cleanup() {
  rm -rf -- "$WORK"
  if [ "$CREATED_SRC_STAGE" -eq 1 ]; then
    rm -rf -- "$SRC_STAGE"
  fi
}
trap cleanup EXIT
if [ -e "$SRC_STAGE" ] || [ -L "$SRC_STAGE" ]; then
  echo "refusing to remove or reuse existing staging path: $SRC_STAGE" >&2
  exit 69
fi

mkdir -p "$WORK/prov"
write_source_provenance "$REPO" "$WORK/prov"
C="$(cat "$WORK/prov/source-commit.txt")"
D="$(cat "$WORK/prov/source-dirty.txt")"
if [ "$D" != "0" ]; then
  echo "release packaging requires a clean source tree (source_dirty=$D)" >&2
  exit 69
fi
case "$C" in
  *[!0-9a-f]*|"") echo "invalid source commit: $C" >&2; exit 69 ;;
esac
[ "${#C}" -eq 40 ] || { echo "invalid source commit length: $C" >&2; exit 69; }

# Compile from a fixed staging path (without .git) so the pinned Spinel
# compiler's embedded source paths are stable and independent of the
# developer checkout location. Stage the exact committed tree with
# `git archive` (never the working directory, which could contain ignored
# files), and require the staged source manifest to match the clean original
# repository provenance.
mkdir -- "$SRC_STAGE"
CREATED_SRC_STAGE=1
git -C "$REPO" archive --format=tar "$C" | tar -xf - -C "$SRC_STAGE"
export SOURCE_COMMIT="$C" SOURCE_DIRTY="$D"

BUNDLE="$WORK/bundle"
# Reuse the verified native build harness unchanged. A rebuilt compiler is
# accepted only with explicit build info pinned to the committed source SHA.
if [ -n "$COMPILER_BUILD_INFO" ]; then
  "$REPO/experiments/native-artifacts/build_artifacts.sh" \
    --spinel "$SPINEL" --outdir "$BUNDLE" --repo "$SRC_STAGE" \
    --compiler-build-info "$COMPILER_BUILD_INFO"
else
  "$REPO/experiments/native-artifacts/build_artifacts.sh" \
    --spinel "$SPINEL" --outdir "$BUNDLE" --repo "$SRC_STAGE"
fi

[ "$(cat "$BUNDLE/source-commit.txt")" = "$C" ] || { echo "source commit changed during build" >&2; exit 69; }
[ "$(cat "$BUNDLE/source-dirty.txt")" = "$D" ] || { echo "source dirty marker changed during build" >&2; exit 69; }
[ "$(cat "$BUNDLE/source-manifest.sha256")" = "$(cat "$WORK/prov/source-manifest.sha256")" ] || {
  echo "staged source manifest digest differs from the clean repository provenance" >&2
  exit 69
}

PKG_NAME="dan-v$VERSION-$TARGET"
STAGE="$WORK/stage/$PKG_NAME"
mkdir -p "$STAGE/schemas" "$STAGE/docs" "$STAGE/licenses"

install -m 0755 "$BUNDLE/dan" "$STAGE/dan"
install -m 0755 "$BUNDLE/dan-selector" "$STAGE/dan-selector"
cp "$BUNDLE"/schemas/*.json "$STAGE/schemas/"
chmod 0644 "$STAGE"/schemas/*.json
install -m 0644 "$SRC_STAGE/LICENSE-MIT" "$STAGE/LICENSE-MIT"
install -m 0644 "$SRC_STAGE/LICENSE-APACHE" "$STAGE/LICENSE-APACHE"
install -m 0644 "$SRC_STAGE/NOTICE" "$STAGE/NOTICE"
install -m 0644 "$SRC_STAGE/THIRD_PARTY.md" "$STAGE/THIRD_PARTY.md"
for license_file in "$SRC_STAGE"/licenses/*; do
  install -m 0644 "$license_file" "$STAGE/licenses/$(basename "$license_file")"
done
install -m 0644 "$SRC_STAGE/README.md" "$STAGE/README.md"
install -m 0644 "$SRC_STAGE/docs/usage-v0.1.md" "$STAGE/USAGE.md"
install -m 0644 "$SRC_STAGE/docs/cli-v1.md" "$STAGE/docs/cli-v1.md"
install -m 0644 "$SRC_STAGE/docs/taisan-selector-v1.md" "$STAGE/docs/taisan-selector-v1.md"
install -m 0644 "$SRC_STAGE/docs/native-artifacts-v0.1-user.md" "$STAGE/docs/native-artifacts-v1.md"
install -m 0644 "$SRC_STAGE/docs/licensing.md" "$STAGE/docs/licensing.md"
install -m 0644 "$SRC_STAGE/docs/dan.config.example.yaml" "$STAGE/docs/dan.config.example.yaml"

# Verify the packaged schema set is the complete frozen repository set,
# byte for byte, before writing provenance.
python3 - "$SRC_STAGE/schemas" "$STAGE/schemas" <<'PY'
import os, sys
repo_dir, pkg_dir = sys.argv[1], sys.argv[2]
repo_files = sorted(f for f in os.listdir(repo_dir) if f.endswith(".json"))
pkg_files = sorted(f for f in os.listdir(pkg_dir) if f.endswith(".json"))
if repo_files != pkg_files:
    sys.exit("packaged schema set differs from repository schemas: %r vs %r" % (pkg_files, repo_files))
for name in repo_files:
    with open(os.path.join(repo_dir, name), "rb") as a, open(os.path.join(pkg_dir, name), "rb") as b:
        if a.read() != b.read():
            sys.exit("packaged schema differs from repository schema: %s" % name)
PY

# Embed deterministic provenance: source revision, source manifest digest,
# compiler pin/hash, artifact/schema/file SHA256 hashes.
python3 - "$STAGE" "$BUNDLE" "$SRC_STAGE/toolchain.json" "$TARGET" "$VERSION" <<'PY'
import hashlib, json, os, sys
stage, bundle, toolchain_path, target, version = sys.argv[1:6]

def read_text(path):
    with open(path, "r", encoding="utf-8") as f:
        return f.read().strip()

def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

toolchain = json.load(open(toolchain_path, encoding="utf-8"))
spinel = toolchain["spinel"]
files = {}
for base, dirs, names in os.walk(stage):
    dirs.sort()
    names.sort()
    for name in names:
        full = os.path.join(base, name)
        rel = os.path.relpath(full, stage)
        if rel == "PROVENANCE.json":
            continue
        files[rel] = sha256(full)
schemas = {name: files["schemas/" + name] for name in sorted(os.listdir(os.path.join(stage, "schemas"))) if name.endswith(".json")}
doc = {
    "schema": "dan.distribution-provenance/v1",
    "name": "dan",
    "version": version,
    "target": target,
    "source_commit": read_text(os.path.join(bundle, "source-commit.txt")),
    "source_dirty": int(read_text(os.path.join(bundle, "source-dirty.txt"))),
    "source_manifest_sha256": read_text(os.path.join(bundle, "source-manifest.sha256")),
    "spinel": {
        "tag": spinel["tag"],
        "commit": spinel["commit"],
        "binary_sha256": read_text(os.path.join(bundle, "spinel-sha256.txt")),
        "version": read_text(os.path.join(bundle, "spinel.txt")),
    },
    "artifacts": {
        "dan": files["dan"],
        "dan-selector": files["dan-selector"],
    },
    "schemas": schemas,
    "files": files,
}
build_info_path = os.path.join(bundle, "compiler-build-info.json")
if os.path.isfile(build_info_path):
    with open(build_info_path, "rb") as bf:
        build_raw = bf.read()
    build_info = json.loads(build_raw.decode("utf-8"))
    build_info_sha = hashlib.sha256(
        json.dumps(build_info, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    ).hexdigest()
    if build_info.get("requested_sha") != spinel["commit"] or build_info.get("commit") != spinel["commit"]:
        sys.exit("compiler build info does not match committed Spinel pin")
    if build_info.get("binary_sha256") != doc["spinel"]["binary_sha256"]:
        sys.exit("compiler build info binary hash differs from built compiler")
    doc["spinel"]["build"] = {
        "source_pin_tag": spinel["tag"],
        "source_pin_commit": spinel["commit"],
        "built_from_pinned_source": True,
        "binary_sha256": doc["spinel"]["binary_sha256"],
        "pin_binary_sha256": spinel["binary_sha256"][target],
        "version_output": build_info.get("version_output"),
        "build_info_sha256": build_info_sha,
        "build_info": build_info,
    }
if doc["spinel"]["binary_sha256"] != spinel["binary_sha256"][target] and "build" not in doc["spinel"]:
    sys.exit("compiler hash in build bundle does not match toolchain target pin")
with open(os.path.join(stage, "PROVENANCE.json"), "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY

mkdir -p "$OUTDIR"
ARCHIVE="$OUTDIR/$PKG_NAME.tar.gz"
TMP_ARCHIVE="$WORK/$PKG_NAME.tar.gz"
python3 - "$STAGE" "$PKG_NAME" "$TMP_ARCHIVE" <<'PY'
import gzip, io, os, sys, tarfile
stage, root_name, out_path = sys.argv[1:4]
files = []
for base, dirs, names in os.walk(stage):
    dirs.sort()
    names.sort()
    for name in names:
        full = os.path.join(base, name)
        rel = os.path.relpath(full, stage)
        files.append((rel, full))
files.sort()
with open(out_path, "wb") as raw:
    with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0, compresslevel=9) as gz:
        with tarfile.open(fileobj=gz, mode="w", format=tarfile.USTAR_FORMAT) as tf:
            for rel, full in files:
                st = os.stat(full)
                info = tarfile.TarInfo(name=root_name + "/" + rel)
                info.size = st.st_size
                info.mtime = 0
                info.uid = 0
                info.gid = 0
                info.uname = ""
                info.gname = ""
                info.mode = 0o755 if (st.st_mode & 0o111) else 0o644
                info.type = tarfile.REGTYPE
                with open(full, "rb") as src:
                    tf.addfile(info, src)
PY
mv "$TMP_ARCHIVE" "$ARCHIVE"
chmod 0644 "$ARCHIVE"

if [ -n "$VERIFY_OUTDIR" ]; then
  mkdir -p "$VERIFY_OUTDIR/$TARGET/rules" "$VERIFY_OUTDIR/$TARGET/compile-logs"
  install -m 0755 "$BUNDLE/github-smoke" "$VERIFY_OUTDIR/$TARGET/github-smoke"
  install -m 0755 "$BUNDLE/dan" "$VERIFY_OUTDIR/$TARGET/dan"
  install -m 0755 "$BUNDLE/dan-selector" "$VERIFY_OUTDIR/$TARGET/dan-selector"
  cp "$BUNDLE/spinel-sha256.txt" "$VERIFY_OUTDIR/$TARGET/spinel-sha256.txt"
  cp "$BUNDLE/spinel.txt" "$VERIFY_OUTDIR/$TARGET/spinel.txt"
  mkdir -p "$VERIFY_OUTDIR/$TARGET/schemas"
  cp "$BUNDLE"/schemas/*.json "$VERIFY_OUTDIR/$TARGET/schemas/"
  for rule in echo_rule crash_rule malformed_rule hang_rule stubborn_rule; do
    install -m 0755 "$BUNDLE/rules/$rule" "$VERIFY_OUTDIR/$TARGET/rules/$rule"
  done
  cp "$BUNDLE/compile-logs/"*.log "$VERIFY_OUTDIR/$TARGET/compile-logs/"
  if [ -f "$BUNDLE/compiler-build-info.json" ]; then
    cp "$BUNDLE/compiler-build-info.json" "$VERIFY_OUTDIR/$TARGET/compiler-build-info.json"
  fi
  python3 - "$VERIFY_OUTDIR/$TARGET" "$BUNDLE" "$SRC_STAGE/toolchain.json" "$TARGET" <<'PYV'
import hashlib, json, os, sys
outdir, bundle, toolchain_path, target = sys.argv[1:5]

def read_text(path):
    with open(path, "r", encoding="utf-8") as f:
        return f.read().strip()

def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

toolchain = json.load(open(toolchain_path, encoding="utf-8"))
spinel = toolchain["spinel"]
doc = {
    "schema": "dan.distribution-verification/v1",
    "target": target,
    "source_commit": read_text(os.path.join(bundle, "source-commit.txt")),
    "source_dirty": int(read_text(os.path.join(bundle, "source-dirty.txt"))),
    "source_manifest_sha256": read_text(os.path.join(bundle, "source-manifest.sha256")),
    "spinel": {
        "tag": spinel["tag"],
        "commit": spinel["commit"],
        "binary_sha256": read_text(os.path.join(bundle, "spinel-sha256.txt")),
        "version": read_text(os.path.join(bundle, "spinel.txt")),
    },
    "github_smoke_driver_sha256": sha256(os.path.join(outdir, "github-smoke")),
}
build_info_path = os.path.join(bundle, "compiler-build-info.json")
if os.path.isfile(build_info_path):
    with open(build_info_path, "rb") as bf:
        build_raw = bf.read()
    build_info = json.loads(build_raw.decode("utf-8"))
    build_info_sha = hashlib.sha256(
        json.dumps(build_info, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    ).hexdigest()
    doc["compiler_build_info_sha256"] = build_info_sha
    doc["compiler_build"] = {
        "source_pin_tag": spinel["tag"],
        "source_pin_commit": spinel["commit"],
        "binary_sha256": doc["spinel"]["binary_sha256"],
        "version_output": build_info.get("version_output"),
    }
    doc["spinel"]["build"] = {
        "source_pin_tag": spinel["tag"],
        "source_pin_commit": spinel["commit"],
        "built_from_pinned_source": True,
        "binary_sha256": doc["spinel"]["binary_sha256"],
        "pin_binary_sha256": spinel["binary_sha256"][target],
        "version_output": build_info.get("version_output"),
        "build_info_sha256": build_info_sha,
        "build_info": build_info,
    }
with open(os.path.join(outdir, "verification-provenance.json"), "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PYV
fi

SHA=$(python3 - "$ARCHIVE" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b""):
        h.update(chunk)
print(h.hexdigest())
PY
)
echo "BUILT $ARCHIVE"
echo "SHA256 $SHA"
