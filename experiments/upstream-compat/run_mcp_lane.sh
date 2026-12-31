#!/usr/bin/env bash
# run_mcp_lane.sh — verify Dan's optional MCP adapter on CRuby against the
# committed aot_mcp pin. This is a separate verification surface from the
# native Spinel lane; native MCP remains NOT RUN.
#
# Usage:
#   run_mcp_lane.sh --toolbox DIR --repo DIR --ruby PATH --evidence-dir DIR \
#     --dan-commit SHA --dan-tree SHA --ruby-matrix CSV --oracle DESC [--run-url URL]

set -euo pipefail

TOOLBOX=""
REPO=""
RUBY=""
EVIDENCE_DIR=""
DAN_COMMIT=""
DAN_TREE=""
RUBY_MATRIX=""
ORACLE=""
RUN_URL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --toolbox) TOOLBOX=${2:-}; shift 2 ;;
    --repo) REPO=${2:-}; shift 2 ;;
    --ruby) RUBY=${2:-}; shift 2 ;;
    --evidence-dir) EVIDENCE_DIR=${2:-}; shift 2 ;;
    --dan-commit) DAN_COMMIT=${2:-}; shift 2 ;;
    --dan-tree) DAN_TREE=${2:-}; shift 2 ;;
    --ruby-matrix) RUBY_MATRIX=${2:-}; shift 2 ;;
    --oracle) ORACLE=${2:-}; shift 2 ;;
    --run-url) RUN_URL=${2:-}; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done
[ -d "$TOOLBOX" ] && [ -d "$REPO" ] || { echo "--toolbox and --repo required" >&2; exit 64; }
# Evidence must be bound to the exact clean checkout being tested.
if ! git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "--repo must be a git worktree" >&2; exit 64
fi
if [ "$(git -C "$REPO" rev-parse HEAD)" != "$DAN_COMMIT" ]; then
  echo "--dan-commit does not match repository HEAD" >&2; exit 64
fi
if [ "$(git -C "$REPO" rev-parse 'HEAD^{tree}')" != "$DAN_TREE" ]; then
  echo "--dan-tree does not match repository HEAD tree" >&2; exit 64
fi
if [ -n "$(git -C "$REPO" status --porcelain)" ]; then
  echo "--repo worktree must be clean before recording evidence" >&2; exit 64
fi
[ -x "$RUBY" ] || { echo "--ruby must be executable" >&2; exit 64; }
[ -n "$EVIDENCE_DIR" ] || { echo "--evidence-dir required" >&2; exit 64; }
case "$EVIDENCE_DIR" in /*) ;; *) echo "--evidence-dir must be absolute" >&2; exit 64 ;; esac
if [ -e "$EVIDENCE_DIR" ]; then
  [ -d "$EVIDENCE_DIR" ] && [ -z "$(ls -A "$EVIDENCE_DIR")" ] || { echo "--evidence-dir must be new or empty" >&2; exit 64; }
else
  mkdir -p "$EVIDENCE_DIR"
fi
mkdir -p "$EVIDENCE_DIR/logs"
HELPER="$TOOLBOX/experiments/upstream-compat/upstream_compat.py"
[ -f "$HELPER" ] || { echo "missing helper" >&2; exit 64; }

STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RAW_DIR=$(mktemp -d /tmp/dan-upstream-mcp-raw.XXXXXX)
MCP_WORK=""
cleanup() {
  rm -rf -- "$RAW_DIR"
  if [ -n "$MCP_WORK" ] && [ -d "$MCP_WORK" ]; then rm -rf -- "$MCP_WORK"; fi
}
trap cleanup EXIT

sanitize_to() {
  local src=$1 dest=$2
  if ! python3 "$HELPER" sanitize-log --input "$src" --output "$dest" --max-bytes 131072 >/dev/null 2>&1; then
    printf '[log sanitization failed; raw content omitted]\n' > "$dest"
  fi
}

write_metadata() {
  python3 - "$REPO" "$EVIDENCE_DIR/metadata.json" "$RUBY" "$DAN_COMMIT" "$DAN_TREE" \
    "$RUBY_MATRIX" "$ORACLE" "$RUN_URL" "$STARTED_AT" "${AOT_MCP_PIN:-}" "${AOT_MCP_REMOTE:-}" <<'PY'
import json, platform, subprocess, sys, time
(repo, out, ruby, dan_commit, dan_tree, matrix, oracle, run_url,
 started_at, pin, remote) = sys.argv[1:12]
def run(argv):
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=30)
        return (p.stdout + p.stderr).strip()
    except Exception as exc:
        return "unavailable: " + type(exc).__name__
doc = {
    "schema": "dan.upstream-compat-mcp-metadata/v1",
    "surface": "optional-mcp-cruby",
    "track": "optional-mcp",
    "dan_commit": dan_commit,
    "dan_tree": dan_tree,
    "aot_mcp_pin": pin or None,
    "aot_mcp_remote": remote or None,
    "ruby_runtime": run([ruby, "--version"]),
    "ruby_path": ruby,
    "supported_cruby_matrix": [v for v in matrix.split(",") if v],
    "oracle": oracle,
    "os_arch": "%s %s %s" % (platform.system(), platform.release(), platform.machine()),
    "started_at": started_at,
    "recorded_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "run_url": run_url or None,
    "native_mcp": "NOT RUN",
    "note": "Optional MCP stdio contract verified under CRuby with the committed aot_mcp pin; standalone aot_mcp results are not used as Dan integration proof; native MCP is NOT RUN.",
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, sort_keys=True, indent=2)
    fh.write("\n")
PY
}

fail_lane() {
  local stage=$1 rc=$2 raw=$3
  if [ -s "$raw" ]; then sanitize_to "$raw" "$EVIDENCE_DIR/logs/$stage.log"; fi
  python3 "$HELPER" classify --stage "$stage" --exit-code "$rc" --log "$raw" > "$EVIDENCE_DIR/failure.json" 2>/dev/null || {
    printf '{"schema":"dan.upstream-compatibility-failure/v1","stage":"%s","exit_code":%s,"class":"dan-or-tooling-defect","cause":"classifier-unavailable","pinned_baseline_required":true,"summary":"failure classifier unavailable"}\n' "$stage" "$rc" > "$EVIDENCE_DIR/failure.json"
  }
  python3 "$HELPER" outcome \
    --output "$EVIDENCE_DIR/outcome.json" \
    --track optional-mcp --target cruby-stdio --result FAIL --status-label FAIL \
    --upstream-sha "${AOT_MCP_PIN:-$DAN_COMMIT}" --upstream-tag aot-mcp-pin \
    --dan-commit "$DAN_COMMIT" --dan-tree "$DAN_TREE" \
    --compiler-sha "" \
    --ruby-matrix "$RUBY_MATRIX" --oracle "$ORACLE" --os-arch "$(uname -srm)" \
    --started-at "$STARTED_AT" --finished-at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --run-url "$RUN_URL" --metadata "$EVIDENCE_DIR/metadata.json" \
    --failure-json "$EVIDENCE_DIR/failure.json" \
    --note "Separate optional MCP CRuby surface; native MCP NOT RUN." >/dev/null
  echo "FAIL optional MCP stage=$stage rc=$rc" >&2
  [ "$rc" -ne 0 ] || rc=1
  exit "$rc"
}

run_stage() {
  local stage=$1
  shift
  local raw="$RAW_DIR/$stage.log"
  local rc=0
  "$@" >"$raw" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then fail_lane "$stage" "$rc" "$raw"; fi
  sanitize_to "$raw" "$EVIDENCE_DIR/logs/$stage.log"
  echo "== $stage PASS =="
}

PIN_FILE="$REPO/docs/pins/aot-mcp.json"
[ -f "$PIN_FILE" ] || { echo "missing committed aot_mcp pin: $PIN_FILE" >&2; exit 64; }
AOT_MCP_PIN=$(python3 - "$PIN_FILE" <<'PY'
import json, re, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
if doc.get("repository") != "https://github.com/ttbc-dev/aot_mcp":
    sys.exit("aot_mcp pin repository is not the committed ttbc-dev/aot_mcp URL")
commit = doc.get("commit")
if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{40}", commit):
    sys.exit("aot_mcp pin commit is not a full 40-hex SHA")
print(commit)
PY
) || exit 64
AOT_MCP_REMOTE="https://github.com/ttbc-dev/aot_mcp.git"
write_metadata

fetch_mcp() {
  MCP_WORK=$(mktemp -d /tmp/dan-upstream-aot-mcp.XXXXXX)
  git init -q "$MCP_WORK"
  git -C "$MCP_WORK" remote add origin "$AOT_MCP_REMOTE"
  git -C "$MCP_WORK" fetch --depth=1 --no-tags origin "$AOT_MCP_PIN"
  git -C "$MCP_WORK" checkout -q --detach FETCH_HEAD
  actual=$(git -C "$MCP_WORK" rev-parse HEAD)
  [ "$actual" = "$AOT_MCP_PIN" ] || { echo "aot_mcp checkout mismatch: $actual"; return 1; }
  [ -f "$MCP_WORK/lib/aot_mcp.rb" ] || { echo "aot_mcp lib/aot_mcp.rb missing at pin"; return 1; }
}

MCP_LIB=""
run_mcp_stdio_tests() {
  MCP_LIB="$MCP_WORK/lib"
  cd "$REPO"
  AOT_MCP_LIB="$MCP_LIB" "$RUBY" -Ilib -Itest \
    -e 'require File.expand_path("test/test_mcp_adapter.rb"); require File.expand_path("test/test_mcp_stdio.rb")'
}

run_clean_runtime_fixture() {
  MCP_LIB="$MCP_WORK/lib"
  local out="$RAW_DIR/clean-runtime.jsonl"
  local err="$RAW_DIR/clean-runtime.stderr"
  (cd "$REPO" && env -i RUBYLIB="$MCP_LIB" GITHUB_TOKEN=DAN_SECRET_MARKER_clean_runtime \
    "$RUBY" --disable-gems "$REPO/exe/dan-mcp" < "$REPO/test/fixtures/mcp/session.jsonl" \
    > "$out" 2> "$err")
  [ -s "$out" ] || { echo "clean-runtime produced empty stdout"; return 1; }
  [ ! -s "$err" ] || { echo "clean-runtime produced stderr"; return 1; }
  python3 - "$out" <<'PY'
import json, sys
lines = [l for l in open(sys.argv[1], encoding="utf-8").read().splitlines() if l.strip()]
if len(lines) != 6:
    sys.exit("clean-runtime expected 6 JSON-RPC lines, got %d" % len(lines))
for line in lines:
    doc = json.loads(line)
    if doc.get("jsonrpc") != "2.0":
        sys.exit("clean-runtime line is not JSON-RPC 2.0")
    if "DAN_SECRET_MARKER_clean_runtime" in line:
        sys.exit("clean-runtime secret marker leaked")
PY
  sanitize_to "$out" "$EVIDENCE_DIR/logs/clean-runtime.jsonl"
  sanitize_to "$err" "$EVIDENCE_DIR/logs/clean-runtime.stderr"
}

run_stage optional-mcp fetch_mcp
run_stage mcp-cruby run_mcp_stdio_tests
run_stage mcp-cruby-clean-runtime run_clean_runtime_fixture

python3 "$HELPER" outcome \
  --output "$EVIDENCE_DIR/outcome.json" \
  --track optional-mcp --target cruby-stdio --result PASS --status-label PASS \
  --counts-as-new-pass \
  --upstream-sha "$AOT_MCP_PIN" --upstream-tag aot-mcp-pin \
  --dan-commit "$DAN_COMMIT" --dan-tree "$DAN_TREE" \
  --compiler-sha "" \
  --ruby-matrix "$RUBY_MATRIX" --oracle "$ORACLE" --os-arch "$(uname -srm)" \
  --started-at "$STARTED_AT" --finished-at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --run-url "$RUN_URL" --metadata "$EVIDENCE_DIR/metadata.json" \
  --note "Separate optional MCP CRuby surface PASS against committed aot_mcp pin; native MCP NOT RUN." >/dev/null
echo "PASS optional-mcp-cruby $AOT_MCP_PIN"
