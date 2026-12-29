#!/usr/bin/env bash
# record_surface.sh — write a surface evidence document (optionally merging a
# failure classification) through experiments/spinel-upstream/evidence.rb.

set -euo pipefail

ARGS=()
OUT=""
CLASSIFICATION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT=${2:-}; shift 2 ;;
    --classification) CLASSIFICATION=${2:-}; shift 2 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
[ -n "$OUT" ] || { echo "record_surface: --out is required" >&2; exit 64; }
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ruby "$SCRIPT_DIR/evidence.rb" surface "${ARGS[@]}" --out "$OUT" >/dev/null
if [ -n "$CLASSIFICATION" ] && [ -f "$CLASSIFICATION" ]; then
  python3 - "$OUT" "$CLASSIFICATION" <<'PY'
import json, sys
out, classification_path = sys.argv[1:3]
doc = json.load(open(out, encoding="utf-8"))
classification = json.load(open(classification_path, encoding="utf-8"))
doc["failure_class"] = classification.get("failure_class")
doc["failure_classification"] = classification
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY
fi
