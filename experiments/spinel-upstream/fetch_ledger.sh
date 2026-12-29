#!/usr/bin/env bash
# fetch_ledger.sh — download bounded prior stable-track evidence artifacts for
# exact-tuple deduplication (issue #78).
#
# Usage:
#   fetch_ledger.sh --repo OWNER/REPO --out DIR [--max-age-days 30]
#
# Uses the read-only GitHub token supplied via GH_TOKEN/GITHUB_TOKEN. Any API
# or download failure is recorded as ledger-status.json (unavailable/partial)
# and exits 0: a missing ledger causes a normal full verification run, never
# a skipped check or a fallback to the committed compiler pin.

set -euo pipefail

REPO=""
OUT=""
MAX_AGE_DAYS=30

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO=${2:-}; shift 2 ;;
    --out) OUT=${2:-}; shift 2 ;;
    --max-age-days) MAX_AGE_DAYS=${2:-}; shift 2 ;;
    *) echo "fetch_ledger: unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$REPO" ] && [ -n "$OUT" ] || {
  echo "usage: fetch_ledger.sh --repo OWNER/REPO --out DIR [--max-age-days N]" >&2
  exit 64
}
case "$REPO" in
  *[!A-Za-z0-9._/-]*|*/*/*|/*|*/) echo "fetch_ledger: invalid repo" >&2; exit 64 ;;
esac
mkdir -p "$OUT"
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/run_lib.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/dan-upstream-ledger.XXXXXX")
cleanup() { rm -rf -- "$TMP"; }
trap cleanup EXIT

write_status() {
  local status=$1 listed=$2 downloaded=$3 failed=$4 error=${5:-}
  python3 - "$OUT/ledger-status.json" "$status" "$REPO" "$MAX_AGE_DAYS" "$listed" "$downloaded" "$failed" "$error" "$(utc_now)" <<'PY'
import json
import sys

out, status, repo, max_age, listed, downloaded, failed, error, checked = sys.argv[1:10]
doc = {
    "schema": "dan.spinel-upstream-ledger-status/v1",
    "status": status,
    "repository": repo,
    "max_age_days": int(max_age),
    "artifacts_listed": int(listed),
    "downloaded": int(downloaded),
    "failed": int(failed),
    "checked_at": checked,
    "error": error or None,
    "note": "Prior evidence is advisory dedupe input only; unavailable/partial ledgers force a full verification run.",
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY
}

if ! command -v gh >/dev/null 2>&1; then
  write_status "unavailable" 0 0 0 "gh CLI not installed"
  exit 0
fi
if ! gh api "repos/$REPO/actions/artifacts?per_page=100" > "$TMP/artifacts.json" 2> "$TMP/err"; then
  err_text=$(head -c 300 "$TMP/err" 2>/dev/null | tr '\n' ' ')
  write_status "unavailable" 0 0 0 "$err_text"
  exit 0
fi

python3 - "$TMP/artifacts.json" "$MAX_AGE_DAYS" > "$TMP/selection.tsv" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

path, max_age = sys.argv[1], int(sys.argv[2])
try:
    doc = json.load(open(path, encoding="utf-8"))
    artifacts = doc.get("artifacts") or []
except Exception:
    artifacts = []
now = datetime.now(timezone.utc)
cutoff = now - timedelta(days=max_age)
selected = []
for art in artifacts:
    if not isinstance(art, dict):
        continue
    name = str(art.get("name") or "")
    if not name.startswith("spinel-upstream-evidence-stable-"):
        continue
    if art.get("expired") is True:
        continue
    created = str(art.get("created_at") or "")
    try:
        when = datetime.fromisoformat(created.replace("Z", "+00:00"))
    except ValueError:
        continue
    if when < cutoff:
        continue
    aid = art.get("id")
    if not isinstance(aid, int):
        continue
    selected.append((when, aid, name))
selected.sort(reverse=True)
for _, aid, name in selected[:20]:
    print("%d\t%s" % (aid, name))
PY

listed=$(wc -l < "$TMP/selection.tsv" | tr -d ' ')
downloaded=0
failed=0
errors=""
while IFS=$'\t' read -r artifact_id artifact_name; do
  [ -n "${artifact_id:-}" ] || continue
  if gh api "repos/$REPO/actions/artifacts/$artifact_id/zip" > "$TMP/$artifact_id.zip" 2> "$TMP/dl-err"; then
    target="$OUT/${artifact_name}-${artifact_id}"
    if python3 -m zipfile -e "$TMP/$artifact_id.zip" "$target" >/dev/null 2>&1; then
      downloaded=$((downloaded + 1))
    else
      failed=$((failed + 1))
      errors="$errors invalid-zip:$artifact_id"
      rm -rf -- "$target"
    fi
  else
    failed=$((failed + 1))
    errors="$errors download-failed:$artifact_id"
  fi
  rm -f "$TMP/$artifact_id.zip"
done < "$TMP/selection.tsv"

if [ "$failed" -gt 0 ] && [ "$downloaded" -gt 0 ]; then
  status="partial"
elif [ "$failed" -gt 0 ]; then
  status="unavailable"
elif [ "$listed" -eq 0 ]; then
  status="empty"
else
  status="ok"
fi
errors=$(printf '%s' "$errors" | head -c 300 | tr '\n' ' ')
write_status "$status" "$listed" "$downloaded" "$failed" "$errors"
echo "LEDGER status=$status listed=$listed downloaded=$downloaded failed=$failed"
