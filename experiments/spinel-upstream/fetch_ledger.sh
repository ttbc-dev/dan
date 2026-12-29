#!/usr/bin/env bash
# fetch_ledger.sh — download bounded prior stable-track evidence artifacts for
# exact-tuple deduplication (issue #78).
#
# Usage:
#   fetch_ledger.sh --repo OWNER/REPO --out DIR [--max-age-days 30]
#
# Uses the read-only GitHub token supplied via GH_TOKEN/GITHUB_TOKEN. Lists
# artifact pages (bounded to DAN_UPSTREAM_LEDGER_MAX_PAGES, default 50) and
# filters client-side for matching stable evidence artifacts. Any API or
# download failure is recorded as ledger-status.json (unavailable/partial)
# and exits 0: an unavailable or partial ledger causes a normal full
# verification run, never a skipped check or a fallback to the committed
# compiler pin.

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
TMP=$(mktemp -d /tmp/dan-upstream-ledger.XXXXXX)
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

MAX_PAGES=${DAN_UPSTREAM_LEDGER_MAX_PAGES:-50}
case "$MAX_PAGES" in
  *[!0-9]*|""|0) echo "fetch_ledger: DAN_UPSTREAM_LEDGER_MAX_PAGES must be a positive integer" >&2; exit 64 ;;
esac

: > "$TMP/artifacts.jsonl"
: > "$TMP/total_count"
page=1
fetched=0
listing_error=""
listing_failed=0
while [ "$page" -le "$MAX_PAGES" ]; do
  if ! gh api "repos/$REPO/actions/artifacts?per_page=100&page=$page" > "$TMP/page.json" 2> "$TMP/err"; then
    err_text=$(head -c 300 "$TMP/err" 2>/dev/null | tr '\n' ' ')
    listing_error="list-failed:page$page:$err_text"
    listing_failed=1
    break
  fi
  page_result=$(python3 - "$TMP/page.json" "$TMP/artifacts.jsonl" "$TMP/total_count" <<'PY'
import json
import sys

page_path, out_path, total_path = sys.argv[1:4]
try:
    doc = json.load(open(page_path, encoding="utf-8"))
    if not isinstance(doc, dict):
        raise ValueError("page is not an object")
    artifacts = doc.get("artifacts")
    if not isinstance(artifacts, list):
        raise ValueError("artifacts is not a list")
    total = doc.get("total_count")
    if isinstance(total, int):
        with open(total_path, "w", encoding="utf-8") as fh:
            fh.write(str(total))
    with open(out_path, "a", encoding="utf-8") as fh:
        for artifact in artifacts:
            if isinstance(artifact, dict):
                fh.write(json.dumps(artifact, sort_keys=True) + "\n")
    print(len(artifacts))
except Exception as exc:
    print(str(exc), file=sys.stderr)
    sys.exit(1)
PY
  ) || {
    listing_error="parse-failed:page$page"
    listing_failed=1
    break
  }
  fetched=$((fetched + page_result))
  total_count=$(cat "$TMP/total_count" 2>/dev/null || echo 0)
  if [ "$page_result" -eq 0 ]; then
    break
  fi
  if [ "$total_count" -gt 0 ] && [ "$fetched" -ge "$total_count" ]; then
    break
  fi
  if [ "$page_result" -lt 100 ]; then
    break
  fi
  page=$((page + 1))
done
total_count=$(cat "$TMP/total_count" 2>/dev/null || echo 0)
if [ "$total_count" -gt "$fetched" ]; then
  if [ "$page" -gt "$MAX_PAGES" ]; then
    listing_error="page-cap:$MAX_PAGES"
  else
    listing_error="incomplete:$fetched/$total_count"
  fi
  listing_failed=1
fi

if [ "$listing_failed" -eq 1 ] && [ "$fetched" -eq 0 ]; then
  write_status "unavailable" 0 0 0 "$listing_error"
  exit 0
fi

python3 - "$TMP/artifacts.jsonl" "$MAX_AGE_DAYS" > "$TMP/selection.tsv" <<'PY'
import json
import sys
from datetime import datetime, timedelta, timezone

path, max_age = sys.argv[1], int(sys.argv[2])
cutoff = datetime.now(timezone.utc) - timedelta(days=max_age)
selected = []
seen = set()
try:
    with open(path, encoding="utf-8") as fh:
        lines = fh.readlines()
except OSError:
    lines = []
for line in lines:
    try:
        art = json.loads(line)
    except Exception:
        continue
    if not isinstance(art, dict):
        continue
    aid = art.get("id")
    if not isinstance(aid, int) or aid in seen:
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
    seen.add(aid)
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
    if python3 - "$TMP/$artifact_id.zip" "$target" <<'PY'
import os
import sys
import zipfile

zip_path, target = sys.argv[1:3]
max_entry = 5 * 1024 * 1024
max_total = 20 * 1024 * 1024
os.makedirs(target, exist_ok=True)
total = 0
try:
    with zipfile.ZipFile(zip_path) as zf:
        for info in zf.infolist():
            if info.is_dir():
                continue
            name = info.filename
            if not name.endswith(".json"):
                continue
            if info.file_size > max_entry:
                raise ValueError("json entry too large")
            rel = os.path.normpath(name)
            if rel.startswith("..") or os.path.isabs(rel) or rel.startswith("/"):
                raise ValueError("unsafe archive path")
            total += info.file_size
            if total > max_total:
                raise ValueError("archive json total too large")
            dest = os.path.join(target, rel)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            with zf.open(info) as src, open(dest, "wb") as dst:
                remaining = max_entry + 1
                while True:
                    chunk = src.read(65536)
                    if not chunk:
                        break
                    remaining -= len(chunk)
                    if remaining < 0:
                        raise ValueError("entry expanded beyond limit")
                    dst.write(chunk)
except Exception as exc:
    print(str(exc), file=sys.stderr)
    sys.exit(1)
PY
    then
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

if [ "$listing_failed" -eq 1 ]; then
  status="partial"
elif [ "$failed" -gt 0 ] && [ "$downloaded" -gt 0 ]; then
  status="partial"
elif [ "$failed" -gt 0 ]; then
  status="unavailable"
elif [ "$listed" -eq 0 ]; then
  status="empty"
else
  status="ok"
fi
if [ -n "$listing_error" ]; then
  errors="$errors $listing_error"
fi
errors=$(printf '%s' "$errors" | head -c 300 | tr '\n' ' ')
write_status "$status" "$listed" "$downloaded" "$failed" "$errors"
echo "LEDGER status=$status listed=$listed downloaded=$downloaded failed=$failed"
