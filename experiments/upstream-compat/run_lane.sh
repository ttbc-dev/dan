#!/usr/bin/env bash
# run_lane.sh — execute one upstream-compatibility platform lane.
#
# Usage:
#   run_lane.sh --toolbox DIR --repo DIR --target TARGET --track TRACK \
#     --upstream-sha SHA [--upstream-tag TAG] --dan-commit SHA --dan-tree SHA \
#     --ruby PATH --ruby-matrix CSV --oracle DESC \
#     --evidence-dir DIR --spinel-build-dir DIR --action verify|skip \
#     [--run-url URL]
#
# Env: DISCOVERY_JSON, DEDUP_JSON (single-line JSON from the discover job),
#      GITHUB_TOKEN (ephemeral read-only token; never logged or exported to
#      child build steps; passed only on stdin to run_matrix.sh).
#
# The lane records metadata and bounded sanitized evidence, classifies any
# failure, and writes outcome.json. It never changes committed pins, never
# writes the repository, and never falls back to the committed compiler pin.

set -euo pipefail

TOOLBOX=""
REPO=""
TARGET=""
TRACK=""
UPSTREAM_SHA=""
UPSTREAM_TAG=""
DAN_COMMIT=""
DAN_TREE=""
RUBY=""
RUBY_MATRIX=""
ORACLE=""
EVIDENCE_DIR=""
SPINEL_BUILD_DIR="/tmp/dan-upstream-spinel"
ACTION="verify"
RUN_URL=""

while [ $# -gt 0 ]; do
  case "$1" in
    --toolbox) TOOLBOX=${2:-}; shift 2 ;;
    --repo) REPO=${2:-}; shift 2 ;;
    --target) TARGET=${2:-}; shift 2 ;;
    --track) TRACK=${2:-}; shift 2 ;;
    --upstream-sha) UPSTREAM_SHA=${2:-}; shift 2 ;;
    --upstream-tag) UPSTREAM_TAG=${2:-}; shift 2 ;;
    --dan-commit) DAN_COMMIT=${2:-}; shift 2 ;;
    --dan-tree) DAN_TREE=${2:-}; shift 2 ;;
    --ruby) RUBY=${2:-}; shift 2 ;;
    --ruby-matrix) RUBY_MATRIX=${2:-}; shift 2 ;;
    --oracle) ORACLE=${2:-}; shift 2 ;;
    --evidence-dir) EVIDENCE_DIR=${2:-}; shift 2 ;;
    --spinel-build-dir) SPINEL_BUILD_DIR=${2:-}; shift 2 ;;
    --action) ACTION=${2:-}; shift 2 ;;
    --run-url) RUN_URL=${2:-}; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$TOOLBOX" ] && [ -d "$TOOLBOX" ] || { echo "--toolbox directory required" >&2; exit 64; }
[ -n "$REPO" ] && [ -d "$REPO" ] || { echo "--repo directory required" >&2; exit 64; }
case "$TARGET" in macos-arm64|linux-x86_64) ;; *) echo "invalid --target" >&2; exit 64 ;; esac
case "$TRACK" in master|stable) ;; *) echo "invalid --track" >&2; exit 64 ;; esac
case "$ACTION" in verify|skip) ;; *) echo "invalid --action" >&2; exit 64 ;; esac
for pair in "upstream-sha:$UPSTREAM_SHA" "dan-commit:$DAN_COMMIT" "dan-tree:$DAN_TREE"; do
  label=${pair%%:*}; value=${pair#*:}
  case "$value" in *[!0-9a-f]*|"") echo "invalid $label" >&2; exit 64 ;; esac
  [ "${#value}" -eq 40 ] || { echo "invalid $label length" >&2; exit 64; }
done
[ -n "$EVIDENCE_DIR" ] || { echo "--evidence-dir required" >&2; exit 64; }
case "$EVIDENCE_DIR" in /*) ;; *) echo "--evidence-dir must be absolute" >&2; exit 64 ;; esac
if [ -e "$EVIDENCE_DIR" ]; then
  [ -d "$EVIDENCE_DIR" ] || { echo "--evidence-dir must be a directory" >&2; exit 64; }
  [ -z "$(ls -A "$EVIDENCE_DIR")" ] || { echo "--evidence-dir must be new or empty" >&2; exit 64; }
else
  mkdir -p "$EVIDENCE_DIR"
fi
mkdir -p "$EVIDENCE_DIR/logs" "$EVIDENCE_DIR/compile-logs"

HELPER="$TOOLBOX/experiments/upstream-compat/upstream_compat.py"
[ -f "$HELPER" ] || { echo "missing helper: $HELPER" >&2; exit 64; }

# Capture the ephemeral token in a non-exported shell variable only.
TOKEN="${GITHUB_TOKEN:-}"
export -n TOKEN 2>/dev/null || true
unset GITHUB_TOKEN GH_TOKEN || true

RAW_DIR=$(mktemp -d /tmp/dan-upstream-raw.XXXXXX)
cleanup() { rm -rf -- "$RAW_DIR"; }
trap cleanup EXIT

STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
OS_ARCH="$(uname -srm)"
UNEXPECTED_STAGE_FILE="$EVIDENCE_DIR/.current-stage"

sanitize_to() {
  local src=$1 dest=$2
  if ! python3 "$HELPER" sanitize-log --input "$src" --output "$dest" --max-bytes 131072 >/dev/null 2>&1; then
    printf '[log sanitization failed; raw content omitted]\n' > "$dest"
  fi
}

write_metadata() {
  local compiler_info="${SPINEL_BUILD_DIR:-/nonexistent}/build-info.json"
  python3 - "$REPO" "$EVIDENCE_DIR/metadata.json" "$compiler_info" \
    "$TARGET" "$TRACK" "$UPSTREAM_SHA" "$UPSTREAM_TAG" "$DAN_COMMIT" "$DAN_TREE" \
    "$RUBY" "$RUBY_MATRIX" "$ORACLE" "$RUN_URL" "$STARTED_AT" <<'PY'
import hashlib, json, os, platform, subprocess, sys, time
(repo, out, compiler_info, target, track, upstream_sha, upstream_tag,
 dan_commit, dan_tree, ruby_path, matrix, oracle, run_url, started_at) = sys.argv[1:15]

def run(argv):
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=30)
        return (p.stdout + p.stderr).strip()
    except Exception as exc:
        return "unavailable: " + type(exc).__name__

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

toolchain_path = os.path.join(repo, "toolchain.json")
toolchain_sha = sha256_file(toolchain_path) if os.path.isfile(toolchain_path) else None
compiler = None
if os.path.isfile(compiler_info):
    try:
        compiler = json.load(open(compiler_info, encoding="utf-8"))
    except Exception:
        compiler = None
if compiler and compiler.get("binary_sha256"):
    compiler["sha256"] = compiler.get("binary_sha256")
    compiler["version"] = compiler.get("version_output")
os_release = None
if os.path.isfile("/etc/os-release"):
    try:
        for line in open("/etc/os-release", encoding="utf-8"):
            if line.startswith(("PRETTY_NAME=", "VERSION_ID=", "ID=")):
                key, value = line.strip().split("=", 1)
                os_release = os_release or {}
                os_release[key] = value.strip('"')
    except Exception:
        os_release = None
doc = {
    "schema": "dan.upstream-compat-metadata/v1",
    "track": track,
    "target": target,
    "upstream_sha": upstream_sha,
    "upstream_tag": upstream_tag or None,
    "dan_commit": dan_commit,
    "dan_tree": dan_tree,
    "dan_toolchain_sha256": toolchain_sha,
    "supported_cruby_matrix": [v for v in matrix.split(",") if v],
    "oracle": oracle,
    "compiler": compiler,
    "compiler_source_sha": upstream_sha,
    "build_host_ruby": run([ruby_path, "--version"]),
    "build_host_ruby_path": ruby_path,
    "oracle_ruby_version": run([ruby_path, "--version"]),
    "c_compiler": run(["cc", "--version"]).splitlines()[0] if run(["cc", "--version"]) else "unavailable",
    "os_arch": "%s %s %s" % (platform.system(), platform.release(), platform.machine()),
    "os_release": os_release,
    "uname": " ".join(platform.uname()),
    "python": platform.python_version(),
    "started_at": started_at,
    "recorded_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    "run_url": run_url or None,
    "native_mcp": "NOT RUN",
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, sort_keys=True, indent=2)
    fh.write("\n")
PY
}

write_json_evidence() {
  python3 - "$EVIDENCE_DIR" <<'PY'
import json, os, sys
ev = sys.argv[1]
for env_name, filename in (("DISCOVERY_JSON", "discovery.json"), ("DEDUP_JSON", "dedup.json")):
    raw = os.environ.get(env_name, "")
    if not raw:
        continue
    try:
        doc = json.loads(raw)
    except Exception as exc:
        print("invalid %s: %s" % (env_name, exc), file=sys.stderr)
        sys.exit(1)
    with open(os.path.join(ev, filename), "w", encoding="utf-8") as fh:
        json.dump(doc, fh, sort_keys=True, indent=2)
        fh.write("\n")
PY
}

write_json_evidence || { echo "invalid discovery/dedup JSON" >&2; exit 64; }

if [ "$ACTION" = "skip" ]; then
  SKIP_VALUES=$(python3 - "$EVIDENCE_DIR/dedup.json" "$TARGET" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
info = (doc.get("targets") or {}).get(sys.argv[2]) or {}
for key in ("display_state", "reason", "last_verified_at", "last_verified_sha"):
    print(info.get(key) or "")
PY
)
  LABEL=$(printf '%s\n' "$SKIP_VALUES" | sed -n '1p')
  REASON=$(printf '%s\n' "$SKIP_VALUES" | sed -n '2p')
  LAST_AT=$(printf '%s\n' "$SKIP_VALUES" | sed -n '3p')
  LAST_SHA=$(printf '%s\n' "$SKIP_VALUES" | sed -n '4p')
  python3 "$HELPER" outcome \
    --output "$EVIDENCE_DIR/outcome.json" \
    --track "$TRACK" --target "$TARGET" --result SKIPPED \
    --status-label "${LABEL:-SKIPPED-CURRENT-EVIDENCE}" \
    --upstream-sha "$UPSTREAM_SHA" --upstream-tag "$UPSTREAM_TAG" \
    --dan-commit "$DAN_COMMIT" --dan-tree "$DAN_TREE" \
    --ruby-matrix "$RUBY_MATRIX" --oracle "$ORACLE" \
    --started-at "$STARTED_AT" --finished-at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --run-url "$RUN_URL" --note "Skipped: ${REASON:-current tuple evidence exists; skipped is not a new PASS}" \
    --last-verified-at "$LAST_AT" --last-verified-sha "$LAST_SHA" \
    --metadata "$EVIDENCE_DIR/metadata.json" \
    --discovery-json "$EVIDENCE_DIR/discovery.json" \
    --dedup-json "$EVIDENCE_DIR/dedup.json" >/dev/null
  exit 0
fi

[ -x "$RUBY" ] || { echo "ruby not executable: $RUBY" >&2; exit 64; }

NATIVE_DIR="/tmp/dan-native-upstream-$TARGET"
OUT_ROOT="/tmp/dan-upstream-out-$TARGET"
STAGE_ROOT="/tmp/dan-native-matrix"

collect_evidence() {
  if [ -d "$SPINEL_BUILD_DIR" ]; then
    [ -f "$SPINEL_BUILD_DIR/build-info.json" ] && cp "$SPINEL_BUILD_DIR/build-info.json" "$EVIDENCE_DIR/spinel-build-info.json" || true
  fi
  if [ -d "$NATIVE_DIR/compile-logs" ]; then
    python3 "$HELPER" collect-dir --src "$NATIVE_DIR/compile-logs" --dest "$EVIDENCE_DIR/compile-logs" >/dev/null 2>&1 || true
  fi
  for f in artifact-sha256.txt dylib-manifest.txt ldd-manifest.txt schema-sha256.txt spinel.txt spinel-sha256.txt spinel-source-commit.txt source-commit.txt source-dirty.txt source-manifest.sha256 leg-runtime.txt; do
    if [ -f "$NATIVE_DIR/$f" ]; then cp "$NATIVE_DIR/$f" "$EVIDENCE_DIR/$f"; fi
  done
  for leg in oracle "native-$TARGET"; do
    if [ -d "$OUT_ROOT/$leg" ]; then
      python3 "$HELPER" collect-dir --src "$OUT_ROOT/$leg" --dest "$EVIDENCE_DIR/legs/$leg" --max-total 2097152 >/dev/null 2>&1 || true
    fi
  done
}

write_failure_and_exit() {
  local stage=$1 rc=$2 raw=$3
  if [ -s "$raw" ]; then
    sanitize_to "$raw" "$EVIDENCE_DIR/logs/$stage.log"
  fi
  python3 "$HELPER" classify --stage "$stage" --exit-code "$rc" --log "$raw" > "$EVIDENCE_DIR/failure.json" 2>/dev/null || {
    printf '{"schema":"dan.upstream-compatibility-failure/v1","stage":"%s","exit_code":%s,"class":"dan-or-tooling-defect","cause":"classifier-unavailable","pinned_baseline_required":true,"summary":"failure classifier unavailable"}\n' "$stage" "$rc" > "$EVIDENCE_DIR/failure.json"
  }
  collect_evidence
  python3 "$HELPER" outcome \
    --output "$EVIDENCE_DIR/outcome.json" \
    --track "$TRACK" --target "$TARGET" --result FAIL --status-label FAIL \
    --upstream-sha "$UPSTREAM_SHA" --upstream-tag "$UPSTREAM_TAG" \
    --dan-commit "$DAN_COMMIT" --dan-tree "$DAN_TREE" \
    --compiler-sha "$UPSTREAM_SHA" \
    --ruby-matrix "$RUBY_MATRIX" --oracle "$ORACLE" --os-arch "$OS_ARCH" \
    --started-at "$STARTED_AT" --finished-at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --run-url "$RUN_URL" \
    --metadata "$EVIDENCE_DIR/metadata.json" \
    --discovery-json "$EVIDENCE_DIR/discovery.json" \
    --dedup-json "$EVIDENCE_DIR/dedup.json" \
    --failure-json "$EVIDENCE_DIR/failure.json" >/dev/null
  echo "FAIL stage=$stage rc=$rc class=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("class"))' "$EVIDENCE_DIR/failure.json" 2>/dev/null || echo unknown)" >&2
  [ "$rc" -ne 0 ] || rc=1
  exit "$rc"
}

run_stage() {
  local stage=$1
  shift
  printf '%s\n' "$stage" > "$UNEXPECTED_STAGE_FILE"
  echo "== stage: $stage =="
  local raw="$RAW_DIR/$stage.log"
  local rc=0
  "$@" >"$raw" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    write_failure_and_exit "$stage" "$rc" "$raw"
  fi
  sanitize_to "$raw" "$EVIDENCE_DIR/logs/$stage.log"
  echo "== $stage PASS =="
}

arch_check() {
  local sys mach
  sys=$(uname -s); mach=$(uname -m)
  case "$TARGET" in
    macos-arm64)
      [ "$sys" = Darwin ] && [ "$mach" = arm64 ] || {
        echo "architecture mismatch: expected Darwin arm64, got $sys $mach"
        return 1
      }
      if [ ! -f /opt/homebrew/opt/openssl@3/lib/libssl.3.dylib ]; then
        echo "installing Homebrew openssl@3 for the documented native dependency baseline"
        HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 brew install openssl@3 || {
          echo "failed to install Homebrew openssl@3"
          return 1
        }
      fi
      [ -f /opt/homebrew/opt/openssl@3/lib/libssl.3.dylib ] || {
        echo "missing documented macOS OpenSSL 3 library path /opt/homebrew/opt/openssl@3/lib/libssl.3.dylib"
        return 1
      }
      ;;
    linux-x86_64)
      [ "$sys" = Linux ] && [ "$mach" = x86_64 ] || {
        echo "architecture mismatch: expected Linux x86_64, got $sys $mach"
        return 1
      }
      grep -q '^VERSION_ID="24\.04"' /etc/os-release 2>/dev/null || {
        echo "runner OS version mismatch: expected Ubuntu 24.04"
        return 1
      }
      if [ ! -f /usr/include/openssl/ssl.h ]; then
        echo "installing Ubuntu libssl-dev for the documented native dependency baseline"
        sudo apt-get update -qq || { echo "apt-get update failed"; return 1; }
        sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends libssl-dev || {
          echo "apt-get install libssl-dev failed"
          return 1
        }
      fi
      for lib in /lib/x86_64-linux-gnu/libssl.so.3 /lib/x86_64-linux-gnu/libcrypto.so.3; do
        [ -f "$lib" ] || { echo "missing documented Linux OpenSSL 3 library: $lib"; return 1; }
      done
      ;;
  esac
  echo "runner=$sys $mach target=$TARGET"
  cc --version | head -1
  "$RUBY" --version
}

run_oracle_leg() {
  printf '%s\n' "$TOKEN" | "$TOOLBOX/experiments/native-artifacts/run_matrix.sh" \
    --leg oracle --outdir "$OUT_ROOT/oracle" --ruby "$RUBY" \
    --repo "$REPO" --stage "$STAGE_ROOT" --github
}

run_native_leg() {
  printf '%s\n' "$TOKEN" | "$TOOLBOX/experiments/native-artifacts/run_matrix.sh" \
    --leg "native-$TARGET" --outdir "$OUT_ROOT/native-$TARGET" \
    --native-dir "$NATIVE_DIR" --repo "$REPO" --stage "$STAGE_ROOT" \
    --experimental-compiler-commit "$UPSTREAM_SHA" --github
}

run_stage setup arch_check
write_metadata
run_stage build-spinel "$TOOLBOX/experiments/upstream-compat/build_spinel.sh" \
  --sha "$UPSTREAM_SHA" --outdir "$SPINEL_BUILD_DIR" --jobs 4
SPINEL_BIN="$SPINEL_BUILD_DIR/compiler/bin/spinel"
[ -x "$SPINEL_BIN" ] || { echo "built spinel binary missing: $SPINEL_BIN" >&2; exit 1; }
write_metadata
run_stage build-dan "$TOOLBOX/experiments/native-artifacts/build_artifacts.sh" \
  --spinel "$SPINEL_BIN" --outdir "$NATIVE_DIR" --repo "$REPO" \
  --experimental-compiler-commit "$UPSTREAM_SHA"
run_stage run-cruby run_oracle_leg
run_stage run-native run_native_leg
run_stage compare "$TOOLBOX/experiments/native-artifacts/compare_legs.sh" \
  "$OUT_ROOT" oracle "native-$TARGET"
if [ -f "$REPO/experiments/release/verify_release.rb" ]; then
  run_stage run-quickstart "$RUBY" "$REPO/experiments/release/verify_release.rb" \
    --ruby "$RUBY" --native-run "$NATIVE_DIR"
fi

COMPILER_VERSION=$(cat "$NATIVE_DIR/spinel.txt" 2>/dev/null || true)
collect_evidence
DEDUP_STATE=$(python3 - "$EVIDENCE_DIR/dedup.json" "$TARGET" <<'PY'
import json, sys
try:
    doc = json.load(open(sys.argv[1], encoding="utf-8"))
    print(((doc.get("targets") or {}).get(sys.argv[2]) or {}).get("state") or "")
except Exception:
    print("")
PY
)
case "$DEDUP_STATE" in
  forced) PASS_LABEL="PASS (forced rerun)" ;;
  stale) PASS_LABEL="PASS (stale re-verification)" ;;
  manual) PASS_LABEL="PASS (manual upstream ref)" ;;
  missing|current|last_failed|state_missing|state_schema_invalid|state_unreadable) PASS_LABEL="PASS" ;;
  *) PASS_LABEL="PASS" ;;
esac
python3 "$HELPER" outcome \
  --output "$EVIDENCE_DIR/outcome.json" \
  --track "$TRACK" --target "$TARGET" --result PASS --status-label "$PASS_LABEL" \
  --counts-as-new-pass \
  --upstream-sha "$UPSTREAM_SHA" --upstream-tag "$UPSTREAM_TAG" \
  --dan-commit "$DAN_COMMIT" --dan-tree "$DAN_TREE" \
  --compiler-sha "$UPSTREAM_SHA" --compiler-version "$COMPILER_VERSION" \
  --ruby-matrix "$RUBY_MATRIX" --oracle "$ORACLE" --os-arch "$OS_ARCH" \
  --started-at "$STARTED_AT" --finished-at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --run-url "$RUN_URL" \
  --metadata "$EVIDENCE_DIR/metadata.json" \
  --discovery-json "$EVIDENCE_DIR/discovery.json" \
  --dedup-json "$EVIDENCE_DIR/dedup.json" \
  --note "CRuby oracle and native artifacts passed clean-runtime parity on $TARGET; native MCP remains NOT RUN." >/dev/null
rm -f "$UNEXPECTED_STAGE_FILE"
echo "PASS $TARGET $UPSTREAM_SHA"
