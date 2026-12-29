#!/usr/bin/env bash
# verify_taisan.sh — deterministic local Taisan selector/consumer contracts
# under CRuby (issue #78). The live launcher/admission integration remains
# NOT RUN here and is recorded separately (no TAISAN_BIN / external service).
#
# Usage:
#   verify_taisan.sh --repo DIR --ruby PATH --outdir DIR
#
# Writes taisan-result.json and bounded logs into OUTDIR.

set -euo pipefail

REPO=""
RUBY=""
OUTDIR=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO=${2:-}; shift 2 ;;
    --ruby) RUBY=${2:-}; shift 2 ;;
    --outdir) OUTDIR=${2:-}; shift 2 ;;
    *) echo "verify_taisan: unknown arg: $1" >&2; exit 64 ;;
  esac
done
[ -n "$REPO" ] && [ -n "$RUBY" ] && [ -n "$OUTDIR" ] || {
  echo "usage: verify_taisan.sh --repo DIR --ruby PATH --outdir DIR" >&2
  exit 64
}
REPO=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$REPO")
RUBY=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$RUBY")
OUTDIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$OUTDIR")
[ -x "$RUBY" ] || { echo "verify_taisan: ruby not executable: $RUBY" >&2; exit 69; }
mkdir -p "$OUTDIR"
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/run_lib.sh"
RAW_DIR=$(mktemp -d /tmp/dan-upstream-taisan-raw.XXXXXX)
cleanup() { rm -rf -- "$RAW_DIR"; }
trap cleanup EXIT

STARTED_AT=$(utc_now)
FAIL=0
record() { echo "$1" >> "$OUTDIR/taisan.txt"; }
RUNTIME_LINE=$("$RUBY" --version)
PIN_FILE="$REPO/docs/pins/taisan-selector-protocol.json"
PIN_COMMIT=""
if [ -f "$PIN_FILE" ]; then
  PIN_COMMIT=$(python3 - "$PIN_FILE" <<'PY'
import json, sys
try:
    doc = json.load(open(sys.argv[1], encoding="utf-8"))
    for key in ("commit", "pinned_commit", "upstream_commit"):
        if isinstance(doc.get(key), str):
            print(doc[key])
            raise SystemExit(0)
    for container in ("source", "upstream"):
        value = doc.get(container)
        if isinstance(value, dict) and isinstance(value.get("commit"), str):
            print(value["commit"])
            raise SystemExit(0)
    print("")
except Exception:
    print("")
PY
  )
fi
record "taisan_pin_commit=${PIN_COMMIT:-unknown}"
record "ruby=$RUNTIME_LINE"
record "live_launcher_admission=NOT RUN (TAISAN_BIN/external service not provided)"

for spec in "local_wire_contracts:test/test_taisan_wire.rb" \
            "local_selector_contracts:test/test_taisan_selector.rb"; do
  name=${spec%%:*}
  file=${spec#*:}
  if ! (cd "$REPO" && unset TAISAN_BIN DAN_SELECTOR_BIN && \
    run_bounded "$RAW_DIR/$name.log" 300 "$RUBY" -Ilib -Itest "$file"); then
    record "FAIL $name"
    FAIL=1
  else
    record "PASS $name"
  fi
done

# The optional live integration test must skip explicitly without TAISAN_BIN;
# a skip is recorded as NOT RUN, never promoted to PASS.
if ! (cd "$REPO" && unset TAISAN_BIN DAN_SELECTOR_BIN && \
  run_bounded "$RAW_DIR/integration-boundary.log" 120 \
  "$RUBY" -Ilib -Itest test/test_taisan_integration.rb); then
  record "FAIL integration-boundary"
  FAIL=1
else
  if grep -q "skips" "$RAW_DIR/integration-boundary.log" || grep -qi "skip" "$RAW_DIR/integration-boundary.log"; then
    record "PASS integration-boundary (live launcher/admission NOT RUN by explicit skip)"
  else
    record "FAIL integration-boundary: expected explicit skip without TAISAN_BIN"
    FAIL=1
  fi
fi

FINISHED_AT=$(utc_now)
STATUS=PASS
[ "$FAIL" -eq 0 ] || STATUS=FAIL
if [ "$FAIL" -ne 0 ]; then
  ruby "$SCRIPT_DIR/classify.rb" --phase taisan --exit-code 1 \
    --log "$RAW_DIR/local_wire_contracts.log" --log "$RAW_DIR/local_selector_contracts.log" \
    --log "$RAW_DIR/integration-boundary.log" --out "$OUTDIR/classification.json" >/dev/null || true
fi
ruby "$SCRIPT_DIR/sanitize.rb" --dir "$RAW_DIR" --out "$OUTDIR/logs" \
  --max-bytes 262144 --secret-env GH_TOKEN --secret-env GITHUB_TOKEN >/dev/null 2>&1 || true
python3 - "$OUTDIR/taisan-result.json" "$STATUS" "$RUBY" "$RUNTIME_LINE" "$PIN_COMMIT" \
  "$STARTED_AT" "$FINISHED_AT" "$FAIL" "$OUTDIR/classification.json" <<'PY'
import json, sys
(out, status, ruby, runtime, pin, started, finished, fail, classification_path) = sys.argv[1:10]
failure_class = None
if fail != "0":
    try:
        failure_class = json.load(open(classification_path, encoding="utf-8")).get("failure_class")
    except Exception:
        failure_class = None
doc = {
    "schema": "dan.spinel-upstream-surface/v1",
    "surface": "taisan_selector",
    "mode": "local-deterministic-cruby",
    "status": status,
    "failure_class": failure_class,
    "ruby_path": ruby,
    "ruby_version": runtime,
    "taisan_protocol_pin": pin or None,
    "started_at": started,
    "finished_at": finished,
    "checks": {
        "local_wire_contracts": status,
        "local_selector_contracts": status,
        "live_launcher_admission": "NOT RUN",
        "linux_native_live_launcher": "NOT RUN",
    },
    "details": "Deterministic local wire/selector contracts executed under CRuby; live launcher/admission NOT RUN; Linux native live launcher NOT RUN; native selector wire evidence is separate.",
    "boundary": "Deterministic local consumer/selection contracts only; live launcher/admission and unsupported targets remain NOT RUN.",
    "failures": int(fail),
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY
echo "exit=$FAIL" >> "$OUTDIR/taisan.txt"
exit "$FAIL"
