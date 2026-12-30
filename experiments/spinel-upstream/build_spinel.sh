#!/usr/bin/env bash
# build_spinel.sh — build and install the fetched upstream Spinel tree with
# the documented serialized recipe (make -j1 && make install PREFIX=...).
#
# Usage:
#   build_spinel.sh --src DIR --prefix DIR --log-dir DIR \
#     [--timeout-seconds 1800]
#
# Writes build-spinel.json into LOG_DIR.

set -euo pipefail

SRC=""
PREFIX=""
LOG_DIR=""
TIMEOUT_SECONDS=1800

while [ $# -gt 0 ]; do
  case "$1" in
    --src) SRC=${2:-}; shift 2 ;;
    --prefix) PREFIX=${2:-}; shift 2 ;;
    --log-dir) LOG_DIR=${2:-}; shift 2 ;;
    --timeout-seconds) TIMEOUT_SECONDS=${2:-}; shift 2 ;;
    *) echo "build_spinel: unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$SRC" ] && [ -n "$PREFIX" ] && [ -n "$LOG_DIR" ] || {
  echo "usage: build_spinel.sh --src DIR --prefix DIR --log-dir DIR [--timeout-seconds N]" >&2
  exit 64
}
[ -d "$SRC/.git" ] || { echo "build_spinel: src is not a git checkout: $SRC" >&2; exit 64; }
if [ -e "$PREFIX" ] || [ -L "$PREFIX" ]; then
  echo "build_spinel: prefix already exists: $PREFIX" >&2
  exit 64
fi
mkdir -p "$LOG_DIR"
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/run_lib.sh"

COMMIT=$(git -C "$SRC" rev-parse HEAD)
TREE=$(git -C "$SRC" rev-parse 'HEAD^{tree}')
STARTED_AT=$(utc_now)

if ! (cd "$SRC" && run_bounded "$LOG_DIR/make-build.log" "$TIMEOUT_SECONDS" make -j1); then
  echo "build_spinel: make -j1 failed" >&2
  exit 72
fi
if ! (cd "$SRC" && run_bounded "$LOG_DIR/make-install.log" "${DAN_SPINEL_INSTALL_TIMEOUT_SECONDS:-300}" make install PREFIX="$PREFIX"); then
  echo "build_spinel: make install failed" >&2
  exit 73
fi

SPINEL_BIN="$PREFIX/bin/spinel"
if [ ! -x "$SPINEL_BIN" ]; then
  echo "build_spinel: installed compiler missing or not executable: $SPINEL_BIN" >&2
  exit 73
fi
VERSION_OUTPUT=$("$SPINEL_BIN" --version 2>&1) || {
  echo "build_spinel: installed compiler --version failed" >&2
  exit 73
}
[ -n "$VERSION_OUTPUT" ] || { echo "build_spinel: installed compiler --version was empty" >&2; exit 73; }
BINARY_SHA=$(sha256_file "$SPINEL_BIN")
FINISHED_AT=$(utc_now)

python3 - "$LOG_DIR/build-spinel.json" "$SPINEL_BIN" "$VERSION_OUTPUT" "$BINARY_SHA" \
  "$COMMIT" "$TREE" "$STARTED_AT" "$FINISHED_AT" <<'PY'
import json
import sys

out, path, version, sha, commit, tree, started, finished = sys.argv[1:9]
doc = {
    "schema": "dan.spinel-build/v1",
    "spinel_path": path,
    "version_output": version.strip(),
    "binary_sha256": sha,
    "source_commit": commit,
    "source_tree_sha": tree,
    "build_recipe": ["make -j1", "make install PREFIX=..."],
    "started_at": started,
    "finished_at": finished,
    "result": "PASS",
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY

echo "BUILT $SPINEL_BIN $VERSION_OUTPUT sha256=$BINARY_SHA"
