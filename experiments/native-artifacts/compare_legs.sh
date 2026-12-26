#!/usr/bin/env bash
# compare_legs.sh — compare canonical per-leg output bytes across the
# recorded runtime legs. Includes every *.stdout/*.stderr/*.rc record and
# the github-smoke.json summary; excludes only per-leg metadata files
# (leg.txt, elapsed, manifests, provenance) that legitimately differ.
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
collect_files() {
  local dir=$1 name
  shopt -s nullglob
  for name in "$dir"/*.stdout "$dir"/*.stderr "$dir"/*.rc "$dir"/github-smoke.json; do
    [ -f "$name" ] || continue
    basename "$name"
  done | LC_ALL=C sort
}
base_list=$(collect_files "$OUTDIR/$BASE")
if [ -z "$base_list" ]; then
  echo "base leg has no canonical output files: $OUTDIR/$BASE" >&2
  exit 1
fi
base_files=()
while IFS= read -r name; do
  [ -n "$name" ] && base_files+=("$name")
done <<< "$base_list"
for leg in "$@"; do
  if [ ! -d "$OUTDIR/$leg" ]; then
    echo "leg directory missing: $OUTDIR/$leg" >&2
    status=1
    continue
  fi
  leg_list=$(collect_files "$OUTDIR/$leg")
  if [ "$leg_list" != "$base_list" ]; then
    echo "FILE-SET-DIFF $leg: canonical file set differs from $BASE" >&2
    status=1
  fi
done
compared=0
for name in "${base_files[@]}"; do
  for leg in "$@"; do
    [ -d "$OUTDIR/$leg" ] || continue
    compared=$((compared + 1))
    if [ ! -f "$OUTDIR/$leg/$name" ]; then
      echo "MISSING $leg/$name" >&2
      status=1
      continue
    fi
    if cmp -s "$OUTDIR/$BASE/$name" "$OUTDIR/$leg/$name"; then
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
