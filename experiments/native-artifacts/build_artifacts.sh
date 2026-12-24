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
case "$OUTDIR" in
  /tmp/?*|/private/tmp/?*) ;;
  *) echo "--outdir must be a non-root path under /tmp (got '$OUTDIR')" >&2; exit 64 ;;
esac
case "$OUTDIR" in
  */..|*/../*|*/.) echo "--outdir must not contain '..' or '.' path segments" >&2; exit 64 ;;
  *//*|*/) echo "--outdir must not have empty or trailing separators" >&2; exit 64 ;;
esac
if [ -z "$REPO" ]; then
  REPO=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
fi
[ -x "$SPINEL" ] || { echo "spinel not executable: $SPINEL" >&2; exit 69; }
. "$REPO/experiments/native-artifacts/source_provenance.sh"

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR/rules" "$OUTDIR/schemas" "$OUTDIR/compile-logs"

SPINEL_VERSION=$("$SPINEL" --version 2>&1) || { echo "spinel --version failed" >&2; exit 69; }
EXPECTED_SPINEL=$(python3 - "$REPO/toolchain.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
spinel = data["spinel"]
sys.stdout.write("spinel %s (%s)" % (spinel["tag"], spinel["commit"][:8]))
PY
) || { echo "cannot read toolchain Spinel pin" >&2; exit 69; }
case "$SPINEL_VERSION" in
  *"$EXPECTED_SPINEL"*) ;;
  *) echo "unpinned spinel: got '$SPINEL_VERSION', expected '$EXPECTED_SPINEL'" >&2; exit 69 ;;
esac
printf '%s\n' "$SPINEL_VERSION" > "$OUTDIR/spinel.txt"
write_source_provenance "$REPO" "$OUTDIR" || { echo "source provenance failed" >&2; exit 69; }
compile_one() {
  local src=$1 out=$2 log=$3
  shift 3
  if ! "$SPINEL" "$REPO/$src" -I"$REPO/lib" "$@" -o "$OUTDIR/$out" > "$OUTDIR/compile-logs/$log" 2>&1; then
    echo "COMPILE-FAIL $src (log $OUTDIR/compile-logs/$log)" >&2
    return 1
  fi
  echo "COMPILED $src -> $out"
}

# Compile independent artifacts concurrently so the pinned compiler can use
# the host's cores; per-artifact compile logs remain separate.
pids=()
compile_one exe/dan dan dan.compile.log & pids+=("$!")
compile_one exe/dan-selector dan-selector dan-selector.compile.log & pids+=("$!")
compile_one experiments/native-artifacts/github_smoke.rb github-smoke github-smoke.compile.log & pids+=("$!")
for rule in echo_rule crash_rule malformed_rule hang_rule stubborn_rule; do
  compile_one "test/fixtures/custom_rules/$rule.rb" "rules/$rule" "$rule.compile.log" & pids+=("$!")
done

wait_status=0
for pid in "${pids[@]}"; do
  wait "$pid" || wait_status=1
done

cp "$REPO"/schemas/*.json "$OUTDIR/schemas/"

if [ "$wait_status" -ne 0 ]; then
  exit 1
fi
for f in dan dan-selector github-smoke rules/echo_rule rules/crash_rule rules/malformed_rule rules/hang_rule rules/stubborn_rule; do
  [ -x "$OUTDIR/$f" ] || { echo "missing compiled artifact: $f" >&2; exit 1; }
done
