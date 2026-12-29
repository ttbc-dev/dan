#!/usr/bin/env bash
# build_artifacts.sh — build the pinned-Spinel native artifacts for one target.
#
# Usage:
#   build_artifacts.sh --spinel PATH --outdir DIR [--repo DIR]
#     [--experimental-compiler] [--experimental-compiler-commit FULL40HEX]
#
# Compiles the two mandatory executables, the clean-runtime GitHub smoke
# driver, and the executable custom-rule fixtures with the exact pinned
# compiler, copies the frozen schemas beside the executables (the packaged
# artifact layout resolved by Dan::Schema.schema_root), and records one
# compile log per artifact. Exit non-zero if any compile fails.
#
# --experimental-compiler is the explicit upstream-compatibility-lane
# override (issue #78). It skips the committed version/hash pin comparison and
# writes experimental-compiler.json beside the bundle (used by the
# spinel-upstream lane); it never modifies toolchain.json.
# --experimental-compiler-commit additionally requires a full 40-hex upstream
# commit whose built compiler version short revision matches and records
# spinel-source-commit.txt (used by the merged upstream-compatibility lane).
# Without either override the committed toolchain pin checks are unchanged and
# strict.

set -euo pipefail

SPINEL=""
OUTDIR=""
REPO=""
EXPERIMENTAL_COMMIT=""
EXPERIMENTAL_COMPILER=0
while [ $# -gt 0 ]; do
  case "$1" in
    --spinel) SPINEL=${2:-}; shift 2 ;;
    --outdir) OUTDIR=${2:-}; shift 2 ;;
    --repo) REPO=${2:-}; shift 2 ;;
    --experimental-compiler) EXPERIMENTAL_COMPILER=1; shift ;;
    --experimental-compiler-commit) EXPERIMENTAL_COMMIT=${2:-}; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$SPINEL" ] && [ -n "$OUTDIR" ] || { echo "usage: build_artifacts.sh --spinel PATH --outdir DIR [--repo DIR] [--experimental-compiler] [--experimental-compiler-commit FULL40HEX]" >&2; exit 64; }
if [ -n "$EXPERIMENTAL_COMMIT" ]; then
  case "$EXPERIMENTAL_COMMIT" in
    *[!0-9a-f]*|"") echo "invalid --experimental-compiler-commit: expected 40 lowercase hex characters" >&2; exit 64 ;;
  esac
  [ "${#EXPERIMENTAL_COMMIT}" -eq 40 ] || { echo "invalid --experimental-compiler-commit length" >&2; exit 64; }
fi
if [ -z "$REPO" ]; then
  REPO=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
fi
REPO=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$REPO")
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/source_provenance.sh" || { echo "cannot load source provenance helper from $SCRIPT_DIR" >&2; exit 69; }
validate_safe_scratch_dir --outdir "$OUTDIR" "$REPO"
[ -x "$SPINEL" ] || { echo "spinel not executable: $SPINEL" >&2; exit 69; }

rm -rf "$OUTDIR"
mkdir -p "$OUTDIR/rules" "$OUTDIR/schemas" "$OUTDIR/compile-logs"

SPINEL_VERSION=$("$SPINEL" --version 2>&1) || { echo "spinel --version failed" >&2; exit 69; }
[ -n "$SPINEL_VERSION" ] || { echo "spinel --version produced no output" >&2; exit 69; }
if [ -n "$EXPERIMENTAL_COMMIT" ]; then
  python3 - "$EXPERIMENTAL_COMMIT" "$SPINEL_VERSION" <<'PY' || { echo "experimental spinel version mismatch: got '$SPINEL_VERSION' for $EXPERIMENTAL_COMMIT" >&2; exit 69; }
import re, sys
expected_commit, line = sys.argv[1], sys.argv[2].strip()
match = re.fullmatch(
    r"spinel (unreleased|[0-9]{4}\.[0-9]{2}\.[0-9]{2}(?:\.[0-9]+)?(?:\+[0-9]+)?) \(([0-9a-f]{7,40})\)(?: \[[^\]]*\])?",
    line,
)
if not match:
    sys.exit("invalid experimental spinel version line: %r" % (line,))
short_rev = match.group(2)
if len(short_rev) < 7 or not expected_commit.startswith(short_rev):
    sys.exit("experimental spinel revision %r does not match %s" % (short_rev, expected_commit))
PY
elif [ "$EXPERIMENTAL_COMPILER" -ne 1 ]; then
  python3 - "$REPO/toolchain.json" "$SPINEL_VERSION" <<'PY' || { echo "unpinned spinel: got '$SPINEL_VERSION'" >&2; exit 69; }
import json, re, sys
data = json.load(open(sys.argv[1]))
spinel = data["spinel"]
tag, commit = spinel["tag"], spinel["commit"]
line = sys.argv[2].strip()
expected = "spinel %s (%s)" % (tag, commit[:8])
# Exact version line shape: tag, short commit, optional bracketed compiler
# info only. Trailing arbitrary text is rejected.
if not re.fullmatch(re.escape(expected) + r"(?: \[[^\]]*\])?", line):
    sys.exit("unpinned spinel: got %r, expected %r" % (line, expected))
PY
fi
UNAME_SM=$(uname -sm)
case "$UNAME_SM" in
  "Darwin arm64") SPINEL_TARGET=macos-arm64 ;;
  "Linux x86_64") SPINEL_TARGET=linux-x86_64 ;;
  *) echo "unsupported build host for pinned Spinel compiler hash: $UNAME_SM" >&2; exit 69 ;;
esac
SPINEL_SHA256=$(python3 - "$SPINEL" <<'PY'
import hashlib, sys
with open(sys.argv[1], "rb") as f:
    print(hashlib.sha256(f.read()).hexdigest())
PY
) || { echo "cannot hash spinel binary" >&2; exit 69; }
if [ -z "$EXPERIMENTAL_COMMIT" ] && [ "$EXPERIMENTAL_COMPILER" -ne 1 ]; then
  python3 - "$REPO/toolchain.json" "$SPINEL_TARGET" "$SPINEL_SHA256" <<'PY' || { echo "unpinned spinel binary: got $SPINEL_SHA256" >&2; exit 69; }
import json, sys
data = json.load(open(sys.argv[1]))
expected = data["spinel"]["binary_sha256"][sys.argv[2]]
if sys.argv[3] != expected:
    sys.exit("unpinned spinel binary: got %s, expected %s" % (sys.argv[3], expected))
PY
elif [ -n "$EXPERIMENTAL_COMMIT" ]; then
  printf '%s\n' "$EXPERIMENTAL_COMMIT" > "$OUTDIR/spinel-source-commit.txt"
fi
printf '%s\n' "$SPINEL_SHA256" > "$OUTDIR/spinel-sha256.txt"
printf '%s\n' "$SPINEL_VERSION" > "$OUTDIR/spinel.txt"
if [ "$EXPERIMENTAL_COMPILER" -eq 1 ] || [ -n "$EXPERIMENTAL_COMMIT" ]; then
  python3 - "$OUTDIR/experimental-compiler.json" "$SPINEL_VERSION" "$SPINEL_SHA256" "$SPINEL_TARGET" "$EXPERIMENTAL_COMMIT" <<'PY'
import json, sys
out, version, sha, target, source_commit = sys.argv[1:6]
doc = {
    "schema": "dan.experimental-compiler/v1",
    "experimental": True,
    "target": target,
    "version": version.strip(),
    "binary_sha256": sha,
    "source_commit": source_commit or None,
    "note": "Explicit upstream compatibility override; not the committed toolchain pin.",
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY
fi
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
