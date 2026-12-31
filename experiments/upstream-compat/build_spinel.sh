#!/usr/bin/env bash
# build_spinel.sh — build one exact upstream Spinel commit from source.
#
# Usage:
#   build_spinel.sh --sha FULL40HEX --outdir DIR [--jobs N] [--tag TAG]
#
# --tag TAG additionally fetches the exact release tag and verifies it points
# at SHA before building so the compiler's git-derived version output matches
# the committed tag pin (release-candidate builds). Without --tag behavior is
# unchanged (advisory lanes accept unreleased version output).
#
# The source is fetched by exact commit SHA into a fresh build directory,
# built with the upstream Makefile (`make deps` then `make`), and installed
# under DIR/compiler. The installed compiler is written to
# DIR/compiler/bin/spinel and metadata to DIR/build-info.json. This is the
# untrusted/probe compiler; it never reads or changes Dan's committed pin and
# never falls back to another SHA. Exit codes: 20 fetch, 21 deps, 22 build,
# 23 version mismatch, 24 install, 64 usage.

set -euo pipefail

SHA=""
OUTDIR=""
TAG=""
JOBS="${SPINEL_BUILD_JOBS:-4}"

while [ $# -gt 0 ]; do
  case "$1" in
    --sha) SHA=${2:-}; shift 2 ;;
    --outdir) OUTDIR=${2:-}; shift 2 ;;
    --tag) TAG=${2:-}; shift 2 ;;
    --jobs) JOBS=${2:-}; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done

if [ -z "$SHA" ] || [ -z "$OUTDIR" ]; then
  echo "usage: build_spinel.sh --sha FULL40HEX --outdir DIR [--jobs N] [--tag TAG]" >&2
  exit 64
fi
if [ -n "$TAG" ]; then
  case "$TAG" in
    *..*|*[!A-Za-z0-9._+-]*|"") echo "invalid --tag: expected release tag characters only" >&2; exit 64 ;;
  esac
  [ "${#TAG}" -le 128 ] || { echo "invalid --tag length" >&2; exit 64; }
fi
case "$SHA" in
  *[!0-9a-f]*|"") echo "invalid --sha: expected 40 lowercase hex characters" >&2; exit 64 ;;
esac
[ "${#SHA}" -eq 40 ] || { echo "invalid --sha length" >&2; exit 64; }
case "$JOBS" in
  *[!0-9]*|"") echo "invalid --jobs" >&2; exit 64 ;;
esac
[ "$JOBS" -ge 1 ] && [ "$JOBS" -le 8 ] || { echo "--jobs must be 1..8" >&2; exit 64; }
case "$OUTDIR" in
  /*) ;;
  *) echo "--outdir must be an absolute path" >&2; exit 64 ;;
esac
case "/$OUTDIR/" in
  */../*|*/./*) echo "--outdir must not contain '..' or '.' segments" >&2; exit 64 ;;
esac
case "$OUTDIR" in
  *//*|*/) echo "--outdir must not have empty or trailing separators" >&2; exit 64 ;;
esac
if [ -e "$OUTDIR" ]; then
  echo "--outdir must be a new directory: $OUTDIR" >&2
  exit 64
fi
mkdir -p "$OUTDIR"
SRC="$OUTDIR/source"
LOG="$OUTDIR/build.log"
: > "$LOG"

log() { printf '%s\n' "$*" | tee -a "$LOG" >&2; }

log "date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
log "requested_spinel_sha=$SHA"
log "uname=$(uname -sm)"
log "jobs=$JOBS"

git init -q "$SRC"
git -C "$SRC" remote add origin https://github.com/matz/spinel.git
if ! git -C "$SRC" fetch --depth=1 --no-tags origin "$SHA" >>"$LOG" 2>&1; then
  log "FETCH-FAIL $SHA"
  exit 20
fi
git -C "$SRC" checkout -q --detach FETCH_HEAD >>"$LOG" 2>&1 || exit 20
ACTUAL=$(git -C "$SRC" rev-parse HEAD)
if [ "$ACTUAL" != "$SHA" ]; then
  log "FETCH-SHA-MISMATCH got=$ACTUAL expected=$SHA"
  exit 20
fi
if [ -n "$TAG" ]; then
  if ! git -C "$SRC" fetch --depth=1 --no-tags origin "refs/tags/$TAG:refs/tags/$TAG" >>"$LOG" 2>&1; then
    log "TAG-FETCH-FAIL tag=$TAG"
    exit 20
  fi
  TAG_COMMIT=$(git -C "$SRC" rev-list -n 1 "refs/tags/$TAG" 2>/dev/null || true)
  if [ "$TAG_COMMIT" != "$SHA" ]; then
    log "TAG-SHA-MISMATCH tag=$TAG got=$TAG_COMMIT expected=$SHA"
    exit 20
  fi
  log "tag=$TAG"
fi

PRISM_VERSION=$(sed -n -E 's/^PRISM_VERSION[[:space:]]*(\?=|=)[[:space:]]*//p' "$SRC/Makefile" | head -1)
RBS_VERSION=$(sed -n -E 's/^RBS_VERSION[[:space:]]*(\?=|=)[[:space:]]*//p' "$SRC/Makefile" | head -1)
if [ -z "$PRISM_VERSION" ] || [ -z "$RBS_VERSION" ]; then
  log "DEP-VERSION-MISSING prism='$PRISM_VERSION' rbs='$RBS_VERSION' (upstream Makefile changed)"
  exit 22
fi
log "prism_version=$PRISM_VERSION"
log "rbs_version=$RBS_VERSION"

log "stage=deps"
if ! make -C "$SRC" deps >>"$LOG" 2>&1; then
  log "DEPS-FAIL"
  exit 21
fi
log "stage=build"
if ! make -C "$SRC" -j"$JOBS" >>"$LOG" 2>&1; then
  log "BUILD-FAIL"
  exit 22
fi

VERSION_OUT=$("$SRC/bin/spinel" --version 2>&1) || { log "VERSION-FAIL"; exit 23; }
if ! python3 - "$SHA" "$VERSION_OUT" <<'PY'
import re, sys
sha, line = sys.argv[1], sys.argv[2].strip()
match = re.fullmatch(
    r"spinel (unreleased|[0-9]{4}\.[0-9]{2}\.[0-9]{2}(?:\.[0-9]+)?(?:\+[0-9]+)?) \(([0-9a-f]{7,40})\)(?: \[[^\]]*\])?",
    line,
)
if not match:
    sys.exit("invalid spinel --version line: %r" % (line,))
rev = match.group(2)
if len(rev) < 7 or not sha.startswith(rev):
    sys.exit("spinel build revision %r does not match requested SHA %s" % (rev, sha))
PY
then
  log "VERSION-MISMATCH version=$VERSION_OUT expected_sha=$SHA"
  exit 23
fi

log "stage=install"
if ! make -C "$SRC" install PREFIX="$OUTDIR/compiler" >>"$LOG" 2>&1; then
  log "INSTALL-FAIL"
  exit 24
fi
BIN="$OUTDIR/compiler/bin/spinel"
[ -x "$BIN" ] || { log "INSTALL-BIN-MISSING $BIN"; exit 24; }
INSTALLED_VERSION=$("$BIN" --version 2>&1) || { log "INSTALLED-VERSION-FAIL"; exit 23; }
if [ "$INSTALLED_VERSION" != "$VERSION_OUT" ]; then
  log "INSTALLED-VERSION-MISMATCH '$INSTALLED_VERSION' != '$VERSION_OUT'"
  exit 23
fi
if command -v sha256sum >/dev/null 2>&1; then
  SHA256=$(sha256sum "$BIN" | awk '{print $1}')
else
  SHA256=$(shasum -a 256 "$BIN" | awk '{print $1}')
fi
CC_VERSION=$( (cc --version 2>&1 || true) | head -1 )
MAKE_VERSION=$(make --version 2>&1 | head -1)
log "spinel_version=$INSTALLED_VERSION"
log "spinel_sha256=$SHA256"

python3 - "$OUTDIR/build-info.json" "$SHA" "$SHA256" "$INSTALLED_VERSION" \
  "$PRISM_VERSION" "$RBS_VERSION" "$CC_VERSION" "$MAKE_VERSION" "$(uname -sm)" <<'PY'
import json, sys, time
out, sha, sha256, version, prism, rbs, cc_version, make_version, uname = sys.argv[1:10]
doc = {
    "schema": "dan.upstream-compat-spinel-build/v1",
    "requested_sha": sha,
    "commit": sha,
    "binary_sha256": sha256,
    "version_output": version,
    "dependencies": {
        "prism_version": prism,
        "rbs_version": rbs,
        "fetch": "rubygems.org gems via upstream make deps",
    },
    "build_host": {
        "uname": uname,
        "cc_version": cc_version,
        "make_version": make_version,
    },
    "built_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, sort_keys=True, indent=2)
    fh.write("\n")
PY
echo "$BIN"
