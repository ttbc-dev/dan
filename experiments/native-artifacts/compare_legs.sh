#!/usr/bin/env bash
# compare_legs.sh — compare canonical per-leg output bytes across the
# recorded runtime legs. Excludes metadata files and live-GitHub summaries
# (observed_at/live state are intentionally not byte-parity inputs).
#
# Usage: compare_legs.sh OUTDIR LEG1 LEG2 [...]

set -u
if [ "$#" -lt 3 ]; then
  echo "usage: compare_legs.sh OUTDIR LEG1 LEG2 [...]" >&2
  exit 64
fi
OUTDIR=$1
shift
BASE=$1
shift

status=0
if [ ! -d "$OUTDIR/$BASE" ]; then
  echo "base leg directory missing: $OUTDIR/$BASE" >&2
  exit 1
fi
shopt -s nullglob
base_files=("$OUTDIR/$BASE"/*.stdout)
if [ "${#base_files[@]}" -eq 0 ]; then
  echo "base leg has no canonical *.stdout files: $OUTDIR/$BASE" >&2
  exit 1
fi
for leg in "$@"; do
  if [ ! -d "$OUTDIR/$leg" ]; then
    echo "leg directory missing: $OUTDIR/$leg" >&2
    status=1
  fi
done
compared=0
for f in "${base_files[@]}"; do
  name=$(basename "$f")
  for leg in "$@"; do
    [ -d "$OUTDIR/$leg" ] || continue
    compared=$((compared + 1))
    if [ ! -f "$OUTDIR/$leg/$name" ]; then
      echo "MISSING $leg/$name" >&2
      status=1
      continue
    fi
    if cmp -s "$f" "$OUTDIR/$leg/$name"; then
      echo "MATCH $name: $BASE == $leg"
    else
      echo "DIFF $name: $BASE != $leg" >&2
      status=1
    fi
  done
done
if [ "$compared" -eq 0 ]; then
  echo "no comparisons were executed" >&2
  status=1
fi
echo "compared_files=${#base_files[@]} comparisons=$compared"
exit "$status"
