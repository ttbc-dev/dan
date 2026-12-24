#!/usr/bin/env bash
# build_artifacts.sh — build the pinned-Spinel native artifacts for one target.
#
# Usage:
#   build_artifacts.sh --spinel PATH --outdir DIR [--repo DIR]
#
# Compiles the two mandatory executables, the clean-runtime GitHub smoke
# driver, and the executable custom-rule fixtures with the exact pinned
# compiler, copies the frozen schemas beside the executables (the packaged
# artifact layout resolved by Dan::Schema.schema_root), and records one
# compile log per artifact. Exit non-zero if any compile fails.

set -euo pipefail

SPINEL=""
OUTDIR=""
REPO=""
while [ $# -gt 0 ]; do
  case "$1" in
    --spinel) SPINEL=${2:-}; shift 2 ;;
    --outdir) OUTDIR=${2:-}; shift 2 ;;
    --repo) REPO=${2:-}; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$SPINEL" ] && [ -n "$OUTDIR" ] || { echo "usage: build_artifacts.sh --spinel PATH --outdir DIR [--repo DIR]" >&2; exit 64; }
if [ -z "$REPO" ]; then
  REPO=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
fi
[ -x "$SPINEL" ] || { echo "spinel not executable: $SPINEL" >&2; exit 69; }

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR/rules" "$OUTDIR/schemas" "$OUTDIR/compile-logs"

"$SPINEL" --version > "$OUTDIR/spinel.txt"
if [ -n "${SOURCE_COMMIT:-}" ]; then
  echo "$SOURCE_COMMIT" > "$OUTDIR/source-commit.txt"
else
  echo "$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)" > "$OUTDIR/source-commit.txt"
fi
wait_status=0

compile_one() {
  local src=$1 out=$2 log=$3
  shift 3
  if ! "$SPINEL" "$REPO/$src" -I"$REPO/lib" "$@" -o "$OUTDIR/$out" > "$OUTDIR/compile-logs/$log" 2>&1; then
    echo "COMPILE-FAIL $src (log $OUTDIR/compile-logs/$log)" >&2
    wait_status=1
    return 1
  fi
  echo "COMPILED $src -> $out"
}

compile_one exe/dan dan dan.compile.log || true
compile_one exe/dan-selector dan-selector dan-selector.compile.log || true
compile_one experiments/native-artifacts/github_smoke.rb github-smoke github-smoke.compile.log || true

for rule in echo_rule crash_rule malformed_rule hang_rule stubborn_rule; do
  compile_one "test/fixtures/custom_rules/$rule.rb" "rules/$rule" "$rule.compile.log" || true
done

cp "$REPO"/schemas/*.json "$OUTDIR/schemas/"

if [ "$wait_status" -ne 0 ]; then
  exit 1
fi
for f in dan dan-selector github-smoke rules/echo_rule rules/crash_rule rules/malformed_rule rules/hang_rule rules/stubborn_rule; do
  [ -x "$OUTDIR/$f" ] || { echo "missing compiled artifact: $f" >&2; exit 1; }
done
