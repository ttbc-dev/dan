#!/usr/bin/env bash
# experiments/native-api/run_probes.sh — run one runtime leg of the
# native-api probes (issue #5) and write per-probe logs under
# <outdir>/<leg>/. Never fabricates output: an absent runtime or tool is
# recorded as NOT RUN/COMPILE-FAIL, not skipped silently.
#
#   run_probes.sh --leg cruby34|cruby40|cruby41|oracle|spinel --outdir DIR
#
# Runtime overrides: RUBY34 RUBY40 RUBY41 SPINEL. The spinel leg compiles
# tools/*.rb and probes/*.rb into <outdir>/<leg>/.bin/ and runs the
# binaries; CRuby legs interpret the probe sources and hand them
# `ruby tools/rule_tool.rb` as the spawned argv.
#
# Exit codes: 0 = all probes PASS, 1 = a probe FAIL/COMPILE-FAIL,
# 64 = usage error, 69 = leg runtime unavailable (NOT RUN is recorded,
# never reported as success).

set -u

LEG=""
OUTDIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --leg) LEG="$2"; shift 2 ;;
    --outdir) OUTDIR="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done
[ -n "$LEG" ] && [ -n "$OUTDIR" ] || { echo "usage: run_probes.sh --leg L --outdir D" >&2; exit 64; }
# Whitelist the leg BEFORE it reaches any path construction or deletion:
# LEGDIR derives from --leg and the cleanup below removes files under it.
case "$LEG" in
  cruby34|cruby40|cruby41|oracle|spinel) ;;
  *) echo "unknown leg: $LEG" >&2; exit 64 ;;
esac

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
LEGDIR="$OUTDIR/$LEG"
mkdir -p "$LEGDIR"
# Drop artifacts from a previous run of this leg: a run/compile log,
# binary, or .bin-derived manifest that this run does not regenerate
# must not linger next to a fresh summary (e.g. a stale PASS log or
# stale sha table beside a COMPILE-FAIL verdict).
rm -f "$LEGDIR"/*.run.log "$LEGDIR"/*.compile.log "$LEGDIR"/leg.txt \
      "$LEGDIR"/artifact-sha256.txt "$LEGDIR"/dylib-manifest.txt "$LEGDIR"/ldd-manifest.txt
rm -rf "$LEGDIR/.bin"
SUMMARY="$LEGDIR/summary.txt"
: > "$SUMMARY"

RUBY34="${RUBY34:-$HOME/.local/share/mise/installs/ruby/3.4.13/bin/ruby}"
RUBY40="${RUBY40:-$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby}"
RUBY41="${RUBY41:-$HOME/.local/share/mise/installs/ruby/4.1.0/bin/ruby}"
SPINEL="${SPINEL:-$HOME/.local/spinel-2026.11.29/bin/spinel}"

# Resolve this leg's interpreter and the spawned-tool argv it passes to
# probes via DAN_RULE_ARGV (a \x1f-joined vector).
RULE_ARGV=""
IGN_ARGV=""
RUNTIME_LINE=""

case "$LEG" in
  cruby34|cruby40|cruby41|oracle)
    case "$LEG" in
      cruby34) RB="$RUBY34" ;;
      cruby40) RB="$RUBY40" ;;
      *) RB="$RUBY41" ;;
    esac
    if ! [ -x "$RB" ]; then
      echo "leg $LEG: NOT RUN - ruby missing at $RB" | tee -a "$SUMMARY"
      exit 69
    fi
    RULE_ARGV="${RB}"$'\x1f'"$ROOT/tools/rule_tool.rb"
    IGN_ARGV="${RB}"$'\x1f'"$ROOT/tools/ign_term.rb"
    RUNTIME_LINE="$($RB --version)"
    ;;
  spinel)
    if ! [ -x "$SPINEL" ]; then
      echo "leg $LEG: NOT RUN - spinel missing at $SPINEL" | tee -a "$SUMMARY"
      exit 69
    fi
    BIN="$LEGDIR/.bin"
    mkdir -p "$BIN"
    toolfail=0
    for tool in rule_tool ign_term; do
      if "$SPINEL" "$ROOT/tools/$tool.rb" -o "$BIN/$tool" > "$LEGDIR/$tool.compile.log" 2>&1; then
        :
      else
        # Never leave a runnable stale binary behind a failed compile:
        # a leftover from an earlier run would silently serve old code.
        rm -f "$BIN/$tool"
        echo "tool $tool: COMPILE-FAIL (log $LEGDIR/$tool.compile.log)" | tee -a "$SUMMARY"
        toolfail=1
      fi
    done
    [ -x "$BIN/rule_tool" ] && RULE_ARGV="$BIN/rule_tool"
    [ -x "$BIN/ign_term" ] && IGN_ARGV="$BIN/ign_term"
    RUNTIME_LINE="$("$SPINEL" --version)"
    ;;
  *) echo "unknown leg: $LEG" >&2; exit 64 ;;
esac

{
  echo "leg=$LEG"
  echo "runtime=$RUNTIME_LINE"
  echo "uname=$(uname -sm)"
  echo "date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} | tee "$LEGDIR/leg.txt"

status=${toolfail:-0}
for src in "$ROOT"/probes/p*.rb; do
  [ -f "$src" ] || continue
  name=$(basename "$src" .rb)
  runlog="$LEGDIR/$name.run.log"
  if [ "$LEG" = spinel ]; then
    if ! "$SPINEL" "$src" -o "$BIN/$name" > "$LEGDIR/$name.compile.log" 2>&1; then
      rm -f "$BIN/$name"
      echo "$name: COMPILE-FAIL (log $LEGDIR/$name.compile.log)" | tee -a "$SUMMARY"
      status=1
      continue
    fi
    env DAN_PROBE_DIR="$ROOT" ${RULE_ARGV:+DAN_RULE_ARGV="$RULE_ARGV"} ${IGN_ARGV:+DAN_IGN_TERM_ARGV="$IGN_ARGV"} \
      "$BIN/$name" > "$runlog" 2>&1
  else
    if [ "$LEG" = oracle ]; then
      env DAN_PROBE_DIR="$ROOT" DAN_RULE_ARGV="$RULE_ARGV" DAN_IGN_TERM_ARGV="$IGN_ARGV" \
        RUBYOPT="--enable-frozen-string-literal" "$RB" "$src" > "$runlog" 2>&1
    else
      env DAN_PROBE_DIR="$ROOT" DAN_RULE_ARGV="$RULE_ARGV" DAN_IGN_TERM_ARGV="$IGN_ARGV" \
        "$RB" "$src" > "$runlog" 2>&1
    fi
  fi
  rc=$?
  verdict=$(sed -n 's/^probe_result: //p' "$runlog" | tail -1)
  if [ $rc -ne 0 ] || [ "$verdict" != "PASS" ]; then
    echo "$name: FAIL (rc=$rc, log $runlog)" | tee -a "$SUMMARY"
    status=1
  else
    echo "$name: PASS (log $runlog)" | tee -a "$SUMMARY"
  fi
done
# Regenerate .bin-derived provenance manifests for the spinel leg so the
# leg dir describes exactly the artifacts this run built.
if [ "$LEG" = spinel ] && [ -d "$BIN" ]; then
  (
    cd "$BIN" 2>/dev/null || exit 0
    for f in *; do
      [ -f "$f" ] || continue
      if command -v sha256sum >/dev/null 2>&1; then sha256sum "$f"; else shasum -a 256 "$f"; fi
    done
  ) > "$LEGDIR/artifact-sha256.txt"
  if command -v otool >/dev/null 2>&1; then
    MANIFEST="$LEGDIR/dylib-manifest.txt"
    LINKCMD="otool"
  elif command -v ldd >/dev/null 2>&1; then
    MANIFEST="$LEGDIR/ldd-manifest.txt"
    LINKCMD="ldd"
  else
    MANIFEST=""
  fi
  if [ -n "$MANIFEST" ]; then
    : > "$MANIFEST"
    for f in "$BIN"/*; do
      [ -f "$f" ] || continue
      echo "== $(basename "$f")" >> "$MANIFEST"
      if [ "$LINKCMD" = otool ]; then
        otool -L "$f" | tail -n +2 | sed 's/^[[:space:]]*//' >> "$MANIFEST"
      else
        ldd "$f" | sed 's/^[[:space:]]*//' >> "$MANIFEST"
      fi
    done
  fi
fi
echo "exit=$status" | tee -a "$SUMMARY"
exit "$status"
