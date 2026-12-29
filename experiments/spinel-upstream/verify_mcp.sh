#!/usr/bin/env bash
# verify_mcp.sh — optional MCP integration verification under CRuby against
# Dan's committed ruby-mcp pin and existing stdio contract (issue #78).
# Native MCP is explicitly NOT RUN and is never claimed as part of this check.
#
# Usage:
#   verify_mcp.sh --repo DIR --ruby PATH --workdir DIR --outdir DIR
#
# Writes mcp-result.json and bounded logs into OUTDIR.

set -euo pipefail

REPO=""
RUBY=""
WORKDIR=""
OUTDIR=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO=${2:-}; shift 2 ;;
    --ruby) RUBY=${2:-}; shift 2 ;;
    --workdir) WORKDIR=${2:-}; shift 2 ;;
    --outdir) OUTDIR=${2:-}; shift 2 ;;
    *) echo "verify_mcp: unknown arg: $1" >&2; exit 64 ;;
  esac
done
[ -n "$REPO" ] && [ -n "$RUBY" ] && [ -n "$WORKDIR" ] && [ -n "$OUTDIR" ] || {
  echo "usage: verify_mcp.sh --repo DIR --ruby PATH --workdir DIR --outdir DIR" >&2
  exit 64
}
REPO=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$REPO")
RUBY=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$RUBY")
WORKDIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$WORKDIR")
OUTDIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$OUTDIR")
[ -x "$RUBY" ] || { echo "verify_mcp: ruby not executable: $RUBY" >&2; exit 69; }
[ -f "$REPO/docs/pins/ruby-mcp.json" ] || { echo "verify_mcp: missing docs/pins/ruby-mcp.json in $REPO" >&2; exit 69; }
mkdir -p "$OUTDIR" "$WORKDIR"
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/run_lib.sh"
RAW_DIR=$(mktemp -d /tmp/dan-upstream-mcp-raw.XXXXXX)
cleanup() { rm -rf -- "$RAW_DIR"; }
trap cleanup EXIT

STARTED_AT=$(utc_now)
FAIL=0
record() { echo "$1" >> "$OUTDIR/mcp.txt"; }

PIN_JSON=$(python3 - "$REPO/docs/pins/ruby-mcp.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
if doc.get("schema") != "dan.ruby-mcp-pin/v1":
    raise SystemExit("unexpected ruby-mcp pin schema")
repo = doc.get("repository")
commit = doc.get("commit")
if not isinstance(repo, str) or not repo.startswith("https://"):
    raise SystemExit("invalid ruby-mcp repository in pin")
if not isinstance(commit, str) or len(commit) != 40 or any(c not in "0123456789abcdef" for c in commit):
    raise SystemExit("invalid ruby-mcp commit in pin")
print(repo + " " + commit)
PY
)
PIN_REPO=$(printf '%s' "$PIN_JSON" | awk '{print $1}')
PIN_COMMIT=$(printf '%s' "$PIN_JSON" | awk '{print $2}')

MCP_SRC="$WORKDIR/ruby-mcp"
if [ -e "$MCP_SRC" ]; then
  echo "verify_mcp: workdir already exists: $MCP_SRC" >&2
  exit 64
fi
git init -q "$MCP_SRC"
git -C "$MCP_SRC" remote add origin "$PIN_REPO"
if ! run_bounded "$RAW_DIR/mcp-fetch.log" 300 git -C "$MCP_SRC" fetch --depth 1 origin "$PIN_COMMIT"; then
  record "FAIL mcp-fetch"
  FAIL=1
fi
if [ "$FAIL" -eq 0 ]; then
  ACTUAL=$(git -C "$MCP_SRC" rev-parse FETCH_HEAD 2>/dev/null || true)
  if [ "$ACTUAL" != "$PIN_COMMIT" ]; then
    record "FAIL mcp-pin: got '$ACTUAL' expected '$PIN_COMMIT'"
    FAIL=1
  else
    git -C "$MCP_SRC" checkout -q --detach "$PIN_COMMIT"
    RUNTIME_LINE=$("$RUBY" --version)
    record "ruby_mcp_pin=$PIN_COMMIT"
    record "ruby=$RUNTIME_LINE"
    MCPLIB="$MCP_SRC/lib"
    if [ ! -f "$MCPLIB/ruby_mcp.rb" ]; then
      record "FAIL mcp-lib: missing ruby_mcp.rb"
      FAIL=1
    else
      if ! (cd "$REPO" && run_bounded "$RAW_DIR/mcp-tests.log" 300 \
        env RUBY_MCP_LIB="$MCPLIB" "$RUBY" -Ilib -Itest \
        -e 'require "test_mcp_adapter"; require "test_mcp_stdio"'); then
        record "FAIL mcp-cruby-tests"
        FAIL=1
      else
        record "PASS mcp-cruby-tests"
      fi
      if ! python3 - "$RUBY" "$MCPLIB" "$RAW_DIR" "$REPO" <<'PY'
import json, os, subprocess, sys
ruby, mcplib, outdir, repo = sys.argv[1:5]
secret = "DAN_SECRET_ENV_MARKER_issue78_mcp"
fixture = os.path.join(repo, "test/fixtures/mcp/session.jsonl")
server = os.path.join(repo, "exe/dan-mcp")
env = {"RUBYLIB": mcplib, "GITHUB_TOKEN": secret}
stdout_path = os.path.join(outdir, "mcp-clean-runtime.jsonl")
stderr_path = os.path.join(outdir, "mcp-clean-runtime.stderr")
with open(fixture, "rb") as stdin, open(stdout_path, "wb") as out, open(stderr_path, "wb") as err:
    proc = subprocess.run([ruby, "--disable-gems", server], env=env, cwd=repo,
                          stdin=stdin, stdout=out, stderr=err, timeout=60)
if proc.returncode != 0:
    print("clean-runtime MCP exit %d" % proc.returncode, file=sys.stderr)
    sys.exit(1)
if os.path.getsize(stderr_path) != 0:
    print("clean-runtime MCP wrote stderr", file=sys.stderr)
    sys.exit(1)
raw = open(stdout_path, encoding="utf-8").read()
if secret in raw:
    print("secret marker leaked", file=sys.stderr)
    sys.exit(1)
lines = [line for line in raw.splitlines() if line.strip()]
if len(lines) != 6:
    print("expected 6 JSON-RPC lines, got %d" % len(lines), file=sys.stderr)
    sys.exit(1)
for line in lines:
    json.loads(line)
PY
      then
        record "FAIL mcp-clean-runtime-stdio"
        FAIL=1
      else
        record "PASS mcp-clean-runtime-stdio"
      fi
    fi
  fi
else
  RUNTIME_LINE=""
fi

FINISHED_AT=$(utc_now)
STATUS=PASS
[ "$FAIL" -eq 0 ] || STATUS=FAIL
if [ "$FAIL" -ne 0 ]; then
  ruby "$SCRIPT_DIR/classify.rb" --phase mcp --exit-code 1 \
    --log "$RAW_DIR/mcp-fetch.log" --log "$RAW_DIR/mcp-tests.log" \
    --log "$RAW_DIR/mcp-clean-runtime.stderr" --out "$OUTDIR/classification.json" >/dev/null || true
fi
ruby "$SCRIPT_DIR/sanitize.rb" --dir "$RAW_DIR" --out "$OUTDIR/logs" \
  --max-bytes 262144 --secret-env GH_TOKEN --secret-env GITHUB_TOKEN >/dev/null 2>&1 || true
python3 - "$OUTDIR/mcp-result.json" "$STATUS" "$RUBY" "${RUNTIME_LINE:-}" "$PIN_COMMIT" "$PIN_REPO" "$STARTED_AT" "$FINISHED_AT" "$FAIL" "$OUTDIR/classification.json" <<'PY'
import json, sys
(out, status, ruby, runtime, pin, repo, started, finished, fail, classification_path) = sys.argv[1:11]
failure_class = None
if fail != "0":
    try:
        failure_class = json.load(open(classification_path, encoding="utf-8")).get("failure_class")
    except Exception:
        failure_class = None
doc = {
    "schema": "dan.spinel-upstream-surface/v1",
    "surface": "optional_mcp",
    "mode": "cruby",
    "status": status,
    "failure_class": failure_class,
    "ruby_path": ruby,
    "ruby_version": runtime,
    "ruby_mcp_pin": pin,
    "ruby_mcp_repository": repo,
    "started_at": started,
    "finished_at": finished,
    "checks": {
        "committed_ruby_mcp_pin": status,
        "stdio_contract": status,
        "clean_runtime_stdio": status,
        "native_mcp": "NOT RUN",
    },
    "details": "MCP verified under CRuby against the committed ruby-mcp pin and existing stdio contract; native MCP NOT RUN; not proof of native MCP support.",
    "boundary": "CRuby MCP result is separate evidence; it is not proof of native MCP support.",
    "failures": int(fail),
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY
record "native_mcp=NOT RUN (Dan v0.1 support contract; separate experimental probe only)"
echo "exit=$FAIL" >> "$OUTDIR/mcp.txt"
exit "$FAIL"
