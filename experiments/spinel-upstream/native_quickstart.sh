#!/usr/bin/env bash
# native_quickstart.sh — clean-runtime quickstart verification against a built
# native bundle (issue #78). Runs with an empty environment (`env -i`), cwd=/,
# no Ruby on PATH, and absolute fixture paths from the Dan source tree.
#
# Usage:
#   native_quickstart.sh --native-dir DIR --repo DIR --outdir DIR
#
# Exercises documented quickstart commands: version, help, validate-config,
# select/explain/sidecar/replay, plus records the host OpenSSL/system library
# availability required by the documented native contract.

set -euo pipefail

NATIVE_DIR=""
REPO=""
OUTDIR=""

while [ $# -gt 0 ]; do
  case "$1" in
    --native-dir) NATIVE_DIR=${2:-}; shift 2 ;;
    --repo) REPO=${2:-}; shift 2 ;;
    --outdir) OUTDIR=${2:-}; shift 2 ;;
    *) echo "native_quickstart: unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$NATIVE_DIR" ] && [ -n "$REPO" ] && [ -n "$OUTDIR" ] || {
  echo "usage: native_quickstart.sh --native-dir DIR --repo DIR --outdir DIR" >&2
  exit 64
}
NATIVE_DIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$NATIVE_DIR")
REPO=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$REPO")
OUTDIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$OUTDIR")
[ -x "$NATIVE_DIR/dan" ] || { echo "missing native dan: $NATIVE_DIR/dan" >&2; exit 69; }
[ -d "$NATIVE_DIR/schemas" ] || { echo "missing native schemas: $NATIVE_DIR/schemas" >&2; exit 69; }
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/run_lib.sh"

TIMEOUT_SECONDS=${DAN_CMD_TIMEOUT_SECONDS:-60}
mkdir -p "$OUTDIR"
STARTED_AT=$(utc_now)
VERSION_EXPECTED=$(sed -n 's/^ *VERSION *= *"\([^"]*\)".*/\1/p' "$REPO/lib/dan/version.rb" | head -n 1)
[ -n "$VERSION_EXPECTED" ] || VERSION_EXPECTED="unknown"

record() { echo "$1" >> "$OUTDIR/quickstart.txt"; }
FAIL=0

# run_clean NAME EXPECTED_RC COMMAND [ARGS...]
run_clean() {
  local name=$1 expected=$2
  shift 2
  local rc=0
  python3 - "$TIMEOUT_SECONDS" "$OUTDIR/$name.stdout" "$OUTDIR/$name.stderr" "$@" <<'PY' || rc=$?
import os
import subprocess
import sys

timeout = float(sys.argv[1])
out_path, err_path = sys.argv[2], sys.argv[3]
argv = sys.argv[4:]
try:
    with open(out_path, "wb") as out, open(err_path, "wb") as err:
        proc = subprocess.run(argv, cwd="/", env={}, stdin=subprocess.DEVNULL,
                              stdout=out, stderr=err, timeout=timeout)
    sys.exit(proc.returncode)
except subprocess.TimeoutExpired:
    with open(err_path, "ab") as err:
        err.write(("timeout after %ss\n" % timeout).encode())
    sys.exit(124)
except OSError as exc:
    with open(err_path, "ab") as err:
        err.write(("exec error: %s\n" % exc).encode())
    sys.exit(127)
PY
  local rc=$?
  echo "$rc" > "$OUTDIR/$name.rc"
  if [ "$rc" -ne "$expected" ]; then
    record "FAIL quickstart-$name: rc=$rc expected=$expected"
    FAIL=1
  elif [ "$expected" -eq 0 ] && [ -s "$OUTDIR/$name.stderr" ]; then
    record "FAIL quickstart-$name: unexpected stderr bytes"
    FAIL=1
  elif [ "$expected" -ne 0 ] && [ -s "$OUTDIR/$name.stdout" ]; then
    record "FAIL quickstart-$name: failure wrote stdout"
    FAIL=1
  else
    record "PASS quickstart-$name (rc=$rc)"
  fi
  return 0
}

run_clean version 0 "$NATIVE_DIR/dan" version
if ! python3 - "$OUTDIR/version.stdout" "$VERSION_EXPECTED" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read().strip()
expected = sys.argv[2]
if not text.startswith("dan ") or (expected != "unknown" and expected not in text):
    print("unexpected version output: %r (expected containing %r)" % (text, expected), file=sys.stderr)
    sys.exit(1)
PY
then
  record "FAIL quickstart-version-content"
  FAIL=1
else
  record "PASS quickstart-version-content"
fi

run_clean help 0 "$NATIVE_DIR/dan" help
if ! grep -q "Usage: dan" "$OUTDIR/help.stdout"; then
  record "FAIL quickstart-help-content"
  FAIL=1
else
  record "PASS quickstart-help-content"
fi

EXAMPLE_CONFIG="$REPO/docs/examples/selection/config.yaml"
EXAMPLE_SNAPSHOT="$REPO/docs/examples/selection/backlog.json"
run_clean validate-example 0 "$NATIVE_DIR/dan" validate-config --config "$EXAMPLE_CONFIG"
if ! python3 - "$OUTDIR/validate-example.stdout" <<'PY'
import json
import sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
if doc.get("schema") != "dan.cli-validate-config/v1" or doc.get("valid") is not True:
    print("unexpected validate-config output", file=sys.stderr)
    sys.exit(1)
PY
then
  record "FAIL quickstart-validate-example-content"
  FAIL=1
else
  record "PASS quickstart-validate-example-content"
fi

SIDECAR="$OUTDIR/quickstart-sidecar.json"
rm -f "$SIDECAR"
run_clean select-example 0 "$NATIVE_DIR/dan" select \
  --snapshot "$EXAMPLE_SNAPSHOT" --config "$EXAMPLE_CONFIG" \
  --profile open-ended --sidecar "$SIDECAR"
if ! python3 - "$OUTDIR/select-example.stdout" "$SIDECAR" <<'PY'
import json
import os
import sys
out_path, sidecar = sys.argv[1:3]
doc = json.load(open(out_path, encoding="utf-8"))
if doc.get("schema") != "dan.selection-record/v1":
    print("unexpected selection schema", file=sys.stderr)
    sys.exit(1)
if not isinstance(doc.get("candidates"), list) or not doc.get("candidates"):
    print("quickstart select returned no candidates", file=sys.stderr)
    sys.exit(1)
if not os.path.isfile(sidecar):
    print("quickstart sidecar missing", file=sys.stderr)
    sys.exit(1)
if open(sidecar, encoding="utf-8").read().strip() != open(out_path, encoding="utf-8").read().strip():
    print("quickstart sidecar differs from stdout record", file=sys.stderr)
    sys.exit(1)
PY
then
  record "FAIL quickstart-select-example-content"
  FAIL=1
else
  record "PASS quickstart-select-example-content"
fi

run_clean replay-example 0 "$NATIVE_DIR/dan" replay --record "$SIDECAR"
if ! cmp -s "$OUTDIR/select-example.stdout" "$OUTDIR/replay-example.stdout"; then
  record "FAIL quickstart-replay-byte-identity"
  FAIL=1
else
  record "PASS quickstart-replay-byte-identity"
fi

ISSUE=""
if ! ISSUE=$(python3 - "$OUTDIR/select-example.stdout" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
cand = doc["candidates"][0]
print(cand["repository"]["repository"] + "#" + str(cand["display_number"]))
PY
); then
  record "FAIL quickstart-explain-issue-extract"
  FAIL=1
  ISSUE=""
fi
if [ -n "$ISSUE" ]; then
  run_clean explain-example 0 "$NATIVE_DIR/dan" explain --issue "$ISSUE" --record "$SIDECAR"
  if ! python3 - "$OUTDIR/explain-example.stdout" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
if doc.get("schema") != "dan.cli-explain/v1" or doc.get("selected") is not True:
    print("unexpected explain output", file=sys.stderr)
    sys.exit(1)
PY
  then
    record "FAIL quickstart-explain-example-content"
    FAIL=1
  else
    record "PASS quickstart-explain-example-content"
  fi
else
  record "FAIL quickstart-explain-example: no issue could be extracted"
  FAIL=1
fi

# Record host OpenSSL/system-library availability required by the documented
# native contract (run_matrix.sh additionally enforces the exact allowlist).
{
  echo "uname=$(uname -sm)"
  if command -v openssl >/dev/null 2>&1; then
    echo "openssl_cli=$(openssl version 2>&1 | head -n 1)"
  else
    echo "openssl_cli=missing"
  fi
  if [ "$(uname -s)" = "Darwin" ]; then
    for lib in /opt/homebrew/opt/openssl@3/lib/libssl.3.dylib /opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib; do
      if [ -e "$lib" ]; then echo "openssl_library=$lib present"; else echo "openssl_library=$lib missing"; fi
    done
  else
    for lib in /lib/x86_64-linux-gnu/libssl.so.3 /lib/x86_64-linux-gnu/libcrypto.so.3; do
      if [ -e "$lib" ]; then echo "openssl_library=$lib present"; else echo "openssl_library=$lib missing"; fi
    done
  fi
  if [ -f "$OUTDIR/../ldd-manifest.txt" ]; then
    echo "dynamic_manifest=../ldd-manifest.txt"
  elif [ -f "$OUTDIR/../dylib-manifest.txt" ]; then
    echo "dynamic_manifest=../dylib-manifest.txt"
  fi
} > "$OUTDIR/host-libraries.txt"
record "host_libraries=host-libraries.txt"

FINISHED_AT=$(utc_now)
echo "started_at=$STARTED_AT" > "$OUTDIR/quickstart-meta.txt"
echo "finished_at=$FINISHED_AT" >> "$OUTDIR/quickstart-meta.txt"
echo "exit=$FAIL" >> "$OUTDIR/quickstart.txt"
exit "$FAIL"
