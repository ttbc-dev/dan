#!/usr/bin/env bash
# run_cruby_leg.sh — run one CRuby parity leg of the upstream compatibility
# lane and write its surface evidence (issue #78).
#
# Usage:
#   run_cruby_leg.sh --tooling DIR --repo DIR --ruby PATH --leg NAME \
#     --outdir LEG_DIR --evidence-dir DIR --track TRACK --run-id ID

set -euo pipefail

TOOLING=""
REPO=""
RUBY=""
LEG=""
OUTDIR=""
EVIDENCE_DIR=""
TRACK=""
RUN_ID=""

while [ $# -gt 0 ]; do
  case "$1" in
    --tooling) TOOLING=${2:-}; shift 2 ;;
    --repo) REPO=${2:-}; shift 2 ;;
    --ruby) RUBY=${2:-}; shift 2 ;;
    --leg) LEG=${2:-}; shift 2 ;;
    --outdir) OUTDIR=${2:-}; shift 2 ;;
    --evidence-dir) EVIDENCE_DIR=${2:-}; shift 2 ;;
    --track) TRACK=${2:-}; shift 2 ;;
    --run-id) RUN_ID=${2:-}; shift 2 ;;
    *) echo "run_cruby_leg: unknown arg: $1" >&2; exit 64 ;;
  esac
done
[ -n "$TOOLING" ] && [ -n "$REPO" ] && [ -n "$RUBY" ] && [ -n "$LEG" ] && \
  [ -n "$OUTDIR" ] && [ -n "$EVIDENCE_DIR" ] && [ -n "$TRACK" ] && [ -n "$RUN_ID" ] || {
  echo "usage: run_cruby_leg.sh --tooling DIR --repo DIR --ruby PATH --leg NAME --outdir LEG_DIR --evidence-dir DIR --track TRACK --run-id ID" >&2
  exit 64
}
TOOLING=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$TOOLING")
REPO=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$REPO")
RUBY=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$RUBY")
OUTDIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$OUTDIR")
EVIDENCE_DIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$EVIDENCE_DIR")
[ -x "$RUBY" ] || { echo "run_cruby_leg: ruby not executable: $RUBY" >&2; exit 69; }
mkdir -p "$EVIDENCE_DIR" "$(dirname "$OUTDIR")"
if [ -e "$OUTDIR" ]; then
  echo "run_cruby_leg: outdir already exists: $OUTDIR" >&2
  exit 64
fi
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/run_lib.sh"

RAW_DIR=$(mktemp -d /tmp/dan-upstream-cruby-raw.XXXXXX)
cleanup() { rm -rf -- "$RAW_DIR"; }
trap cleanup EXIT
STARTED_AT=$(utc_now)
RUNTIME_LINE=$("$RUBY" --version)
set +e
run_bounded "$RAW_DIR/run-matrix.log" 600 \
  "$TOOLING/experiments/native-artifacts/run_matrix.sh" \
  --leg "$LEG" --ruby "$RUBY" --repo "$REPO" --outdir "$OUTDIR" \
  --offline --stage "/tmp/dan-native-matrix"
RC=$?
set -e
FINISHED_AT=$(utc_now)
STATUS=PASS
FAIL_CLASS=""
if [ "$RC" -ne 0 ]; then
  STATUS=FAIL
  ruby "$SCRIPT_DIR/classify.rb" --phase cruby_run --exit-code "$RC" \
    --signal test_failure=true --log "$RAW_DIR/run-matrix.log" \
    --out "$EVIDENCE_DIR/classification.json" >/dev/null || true
  FAIL_CLASS=$(python3 - "$EVIDENCE_DIR/classification.json" <<'PY'
import json, sys
try:
    print(json.load(open(sys.argv[1], encoding="utf-8")).get("failure_class", ""))
except Exception:
    print("")
PY
  )
fi
ruby "$SCRIPT_DIR/sanitize.rb" --dir "$RAW_DIR" --out "$EVIDENCE_DIR/logs" \
  --max-bytes 262144 --secret-env GH_TOKEN --secret-env GITHUB_TOKEN >/dev/null 2>&1 || true
python3 - "$EVIDENCE_DIR/cruby-result.json" "$STATUS" "$LEG" "$RUBY" "$RUNTIME_LINE" \
  "$STARTED_AT" "$FINISHED_AT" "$RC" "$FAIL_CLASS" <<'PY'
import json, sys
(out, status, leg, ruby, runtime, started, finished, rc, failure_class) = sys.argv[1:10]
doc = {
    "schema": "dan.spinel-upstream-surface/v1",
    "surface": "cruby_parity",
    "mode": "cruby",
    "leg": leg,
    "status": status,
    "ruby_path": ruby,
    "ruby_version": runtime,
    "exit_code": int(rc),
    "failure_class": failure_class or None,
    "started_at": started,
    "finished_at": finished,
    "checks": {
        "deterministic_fixture_parity_leg": status,
        "live_github_observation": "NOT RUN",
        "optional_mcp_native": "NOT RUN",
        "taisan_live_launcher_admission": "NOT RUN",
    },
    "details": "Offline deterministic CRuby parity leg; live GitHub observation, optional native MCP and live Taisan launcher NOT RUN; compared byte-for-byte with native legs.",
    "boundary": "Offline deterministic CRuby parity leg; compared byte-for-byte with native legs in the compare job.",
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY
echo "CRUBY leg=$LEG status=$STATUS exit=$RC"
exit "$RC"
