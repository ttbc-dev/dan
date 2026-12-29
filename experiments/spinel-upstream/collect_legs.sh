#!/usr/bin/env bash
# collect_legs.sh — normalize downloaded leg artifacts into OUT/<leg>/
# directories for experiments/native-artifacts/compare_legs.sh.
#
# Usage:
#   collect_legs.sh --artifacts DIR --out DIR --expected LEG1,LEG2,...
#
# Each leg directory is identified by the `leg=NAME` first record written by
# run_matrix.sh, so it is independent of artifact extraction nesting.

set -euo pipefail

ARTIFACTS=""
OUT=""
EXPECTED=""

while [ $# -gt 0 ]; do
  case "$1" in
    --artifacts) ARTIFACTS=${2:-}; shift 2 ;;
    --out) OUT=${2:-}; shift 2 ;;
    --expected) EXPECTED=${2:-}; shift 2 ;;
    *) echo "collect_legs: unknown arg: $1" >&2; exit 64 ;;
  esac
done
[ -n "$ARTIFACTS" ] && [ -n "$OUT" ] && [ -n "$EXPECTED" ] || {
  echo "usage: collect_legs.sh --artifacts DIR --out DIR --expected LEG1,LEG2,..." >&2
  exit 64
}
python3 - "$ARTIFACTS" "$OUT" "$EXPECTED" <<'PY'
import os
import shutil
import sys

artifacts, out, expected_raw = sys.argv[1:4]
expected = [item for item in expected_raw.split(",") if item]
if not expected:
    raise SystemExit("no expected legs supplied")
if os.path.exists(out):
    shutil.rmtree(out)
os.makedirs(out)
found = {}
if not os.path.isdir(artifacts):
    raise SystemExit("artifacts directory missing: %s" % artifacts)
for base, dirs, names in os.walk(artifacts):
    if "leg.txt" not in names:
        continue
    leg_txt = os.path.join(base, "leg.txt")
    leg_name = None
    try:
        with open(leg_txt, encoding="utf-8") as f:
            for line in f:
                if line.startswith("leg="):
                    leg_name = line.strip().split("=", 1)[1]
                    break
    except OSError:
        continue
    if not leg_name:
        continue
    if leg_name in found:
        raise SystemExit("duplicate leg directory for %s: %s and %s" % (leg_name, found[leg_name], base))
    found[leg_name] = base
missing = [name for name in expected if name not in found]
extra = [name for name in sorted(found) if name not in expected]
if missing:
    raise SystemExit("missing leg outputs: %s" % ", ".join(missing))
if extra:
    raise SystemExit("unexpected leg outputs: %s" % ", ".join(extra))
for name in expected:
    os.symlink(os.path.abspath(found[name]), os.path.join(out, name))
    print("COLLECTED %s <- %s" % (name, found[name]))
PY
