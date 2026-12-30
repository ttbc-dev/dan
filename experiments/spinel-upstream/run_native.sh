#!/usr/bin/env bash
# run_native.sh — execute one target leg of the Spinel upstream compatibility
# lane (issue #78) using the existing native-artifacts build/matrix harness
# with the explicit experimental compiler override.
#
# Usage:
#   run_native.sh --tooling DIR --repo DIR --target linux-x86_64|macos-arm64 \
#     --resolution FILE --evidence-dir DIR --leg-dir DIR --run-id ID \
#     --artifact-name NAME --track TRACK --runner-label LABEL \
#     [--prior-ledger DIR] [--force true|false] [--baseline true|false] \
#     [--max-age-days 14] [--workdir DIR]
#
# Behaviour:
#   - Stable track dedupes an exact tuple (Spinel source/tree, Dan source/tree,
#     platform, runner/C compiler, build/oracle CRuby, dependency tree digests,
#     tooling revision) against prior fresh PASS evidence. A skipped check is
#     recorded as SKIPPED_CURRENT, never as a new PASS.
#   - Fetch checks out the resolved full SHA only; make deps records dependency
#     digests before the heavy compiler build.
#   - Any failure writes classified, bounded sanitized evidence and exits 1.
#   - No committed pin is modified; the explicit experimental override is
#     passed only to the harness invocations for this lane.

set -euo pipefail

TOOLING=""
REPO=""
TARGET=""
RESOLUTION=""
EVIDENCE_DIR=""
LEG_DIR=""
RUN_ID=""
ARTIFACT_NAME=""
TRACK=""
RUNNER_LABEL=""
PRIOR_LEDGER=""
FORCE="false"
BASELINE="false"
MAX_AGE_DAYS="14"
WORK_ROOT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --tooling) TOOLING=${2:-}; shift 2 ;;
    --repo) REPO=${2:-}; shift 2 ;;
    --target) TARGET=${2:-}; shift 2 ;;
    --resolution) RESOLUTION=${2:-}; shift 2 ;;
    --evidence-dir) EVIDENCE_DIR=${2:-}; shift 2 ;;
    --leg-dir) LEG_DIR=${2:-}; shift 2 ;;
    --run-id) RUN_ID=${2:-}; shift 2 ;;
    --artifact-name) ARTIFACT_NAME=${2:-}; shift 2 ;;
    --track) TRACK=${2:-}; shift 2 ;;
    --runner-label) RUNNER_LABEL=${2:-}; shift 2 ;;
    --prior-ledger) PRIOR_LEDGER=${2:-}; shift 2 ;;
    --force) FORCE=${2:-true}; shift 2 ;;
    --baseline) BASELINE=${2:-true}; shift 2 ;;
    --max-age-days) MAX_AGE_DAYS=${2:-14}; shift 2 ;;
    --workdir) WORK_ROOT=${2:-}; shift 2 ;;
    *) echo "run_native: unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$TOOLING" ] && [ -n "$REPO" ] && [ -n "$TARGET" ] && [ -n "$RESOLUTION" ] && \
  [ -n "$EVIDENCE_DIR" ] && [ -n "$LEG_DIR" ] && [ -n "$RUN_ID" ] && \
  [ -n "$ARTIFACT_NAME" ] && [ -n "$TRACK" ] && [ -n "$RUNNER_LABEL" ] || {
  echo "usage: run_native.sh --tooling DIR --repo DIR --target TARGET --resolution FILE --evidence-dir DIR --leg-dir DIR --run-id ID --artifact-name NAME --track TRACK --runner-label LABEL" >&2
  exit 64
}

case "$TARGET" in
  linux-x86_64) EXPECTED_SYSTEM=Linux; EXPECTED_MACHINE=x86_64 ;;
  macos-arm64) EXPECTED_SYSTEM=Darwin; EXPECTED_MACHINE=arm64 ;;
  *) echo "run_native: unsupported target '$TARGET'" >&2; exit 64 ;;
esac

TOOLING=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$TOOLING")
REPO=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$REPO")
RESOLUTION=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$RESOLUTION")
EVIDENCE_DIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$EVIDENCE_DIR")
LEG_DIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$LEG_DIR")
if [ -n "$PRIOR_LEDGER" ]; then
  PRIOR_LEDGER=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$PRIOR_LEDGER")
fi
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/run_lib.sh"

if [ -z "$WORK_ROOT" ]; then
  WORK_ROOT=$(mktemp -d "/tmp/dan-upstream-native-$TARGET.XXXXXX")
  CREATED_WORK=1
else
  WORK_ROOT=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$WORK_ROOT")
  if [ -e "$WORK_ROOT" ]; then
    echo "run_native: workdir already exists: $WORK_ROOT" >&2
    exit 64
  fi
  mkdir -p "$WORK_ROOT"
  CREATED_WORK=1
fi
cleanup() {
  if [ "${CREATED_WORK:-0}" -eq 1 ] && [ "${DAN_KEEP_WORKDIR:-0}" != "1" ]; then
    rm -rf -- "$WORK_ROOT"
  fi
}
trap cleanup EXIT

META="$WORK_ROOT/meta"
RAW="$WORK_ROOT/raw-logs"
mkdir -p "$META" "$RAW" "$(dirname "$LEG_DIR")"
if [ -e "$LEG_DIR" ]; then
  echo "run_native: leg-dir already exists: $LEG_DIR" >&2
  exit 64
fi
SPINEL_SRC="$WORK_ROOT/spinel-src"
SPINEL_PREFIX="$WORK_ROOT/spinel-install"
BUNDLE="$WORK_ROOT/bundle"
TOOLCHAIN="$TOOLING/toolchain.json"
RUBY_BIN=$(command -v ruby || true)
STARTED_AT=$(utc_now)

record_finalize() {
  local status=$1
  local exit_code=${2:-0}
  local finished_at
  finished_at=$(utc_now)
  mkdir -p "$EVIDENCE_DIR"
  if [ -d "$RAW" ]; then
    if [ -d "$LEG_DIR" ]; then
      cp "$LEG_DIR/leg.txt" "$RAW/leg.txt" 2>/dev/null || true
      if [ "$status" = "FAIL" ]; then
        cp -R "$LEG_DIR" "$RAW/leg-output" 2>/dev/null || true
      fi
    fi
    ruby "$SCRIPT_DIR/sanitize.rb" --dir "$RAW" --out "$EVIDENCE_DIR/logs" \
      --secret-env GH_TOKEN --secret-env GITHUB_TOKEN >/dev/null
  fi
  ruby "$SCRIPT_DIR/evidence.rb" native \
    --meta-dir "$META" --out "$EVIDENCE_DIR/evidence.json" \
    --status "$status" --track "$TRACK" --platform "$TARGET" \
    --run-id "$RUN_ID" --artifact-name "$ARTIFACT_NAME" \
    --started-at "$STARTED_AT" --finished-at "$finished_at" \
    --baseline "$BASELINE" --job-status "$([ "$exit_code" -eq 0 ] && echo success || echo failure)" \
    >/dev/null
  echo "EVIDENCE status=$status target=$TARGET track=$TRACK artifact=$ARTIFACT_NAME"
  exit "$exit_code"
}

write_classification() {
  local phase=$1
  local exit_code=${2:-0}
  shift 2
  # Remaining args: optional --signal key=value, then log paths separated by
  # '::' followed by a comma list is avoided; callers pass --log arguments.
  local args=(--phase "$phase" --exit-code "$exit_code" --out "$META/classification.json")
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --signal) args+=(--signal "$2"); shift 2 ;;
      --log) args+=(--log "$2"); shift 2 ;;
      --timed-out) args+=(--timed-out); shift ;;
      *) shift ;;
    esac
  done
  ruby "$SCRIPT_DIR/classify.rb" "${args[@]}" >/dev/null || true
}

fail_now() {
  local phase=$1
  local exit_code=$2
  shift 2
  write_classification "$phase" "$exit_code" "$@"
  record_finalize "FAIL" 1
}

# --- runner identity and architecture verification -------------------------
ACTUAL_SYSTEM=$(uname -s)
ACTUAL_MACHINE=$(uname -m)
ACTUAL_SM=$(uname -sm)
RUBY_VERSION_LINE=$([ -n "$RUBY_BIN" ] && "$RUBY_BIN" --version || echo "ruby missing")
RUBY_SHA=$([ -n "$RUBY_BIN" ] && sha256_file "$RUBY_BIN" || echo "")
CC_BIN=$(command -v cc || command -v gcc || true)
CC_VERSION=$([ -n "$CC_BIN" ] && "$CC_BIN" --version 2>&1 | head -n 3 | tr '\n' ' ' || echo "cc missing")
OS_VERSION=$([ "$ACTUAL_SYSTEM" = "Darwin" ] && sw_vers -productVersion 2>/dev/null || uname -r)
OPENSSL_CLI=$(command -v openssl >/dev/null 2>&1 && openssl version 2>&1 | head -n 1 || echo "missing")
python3 - "$META/runner.json" "$RUNNER_LABEL" "$ACTUAL_SYSTEM" "$ACTUAL_MACHINE" "$ACTUAL_SM" \
  "$EXPECTED_SYSTEM" "$EXPECTED_MACHINE" "$OS_VERSION" "$CC_VERSION" \
  "$RUBY_BIN" "$RUBY_VERSION_LINE" "$RUBY_SHA" "$OPENSSL_CLI" "$STARTED_AT" <<'PY'
import json, sys
(out, label, system, machine, uname_sm, expected_system, expected_machine,
 os_version, cc_version, ruby_path, ruby_version, ruby_sha, openssl_cli, started) = sys.argv[1:15]
doc = {
    "schema": "dan.spinel-upstream-runner/v1",
    "runner_label": label,
    "system": system,
    "machine": machine,
    "uname_sm": uname_sm,
    "expected_system": expected_system,
    "expected_machine": expected_machine,
    "architecture_matches": system == expected_system and machine == expected_machine,
    "os_version": os_version,
    "c_compiler": cc_version.strip(),
    "ruby_path": ruby_path or None,
    "ruby_version": ruby_version.strip(),
    "ruby_sha256": ruby_sha or None,
    "openssl_cli": openssl_cli.strip(),
    "recorded_at": started,
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY

if ! python3 - "$META/runner.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
if doc.get("architecture_matches") is not True:
    raise SystemExit("runner architecture mismatch: %s/%s" % (doc.get("system"), doc.get("machine")))
PY
then
  fail_now "workflow" 1 --signal "runner_arch_mismatch=true"
fi

# --- resolution, tooling identity, baseline source -------------------------
if [ "$BASELINE" = "true" ]; then
  TOOLCHAIN_PIN_SHA=$(python3 - "$TOOLCHAIN" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["spinel"]["commit"])
PY
  )
  TOOLCHAIN_PIN_TAG=$(python3 - "$TOOLCHAIN" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["spinel"]["tag"])
PY
  )
  python3 - "$RESOLUTION" "$TOOLCHAIN" "$META/resolution.json" <<'PY'
import json, sys
src, toolchain_path, out = sys.argv[1:4]
resolution = json.load(open(src, encoding="utf-8"))
toolchain = json.load(open(toolchain_path, encoding="utf-8"))
spinel_pin = toolchain["spinel"]
resolution["track"] = "pinned-baseline"
resolution["requested"] = {"event": "pinned-baseline-confirmation", "upstream_ref": spinel_pin["tag"], "dan_ref": resolution["dan"]["ref_name"]}
resolution["spinel"] = {
    "repository": spinel_pin["source"]["repository"],
    "kind": "pinned-baseline",
    "ref_name": spinel_pin["tag"],
    "release_tag": spinel_pin["tag"],
    "released_at": None,
    "html_url": None,
    "commit": spinel_pin["commit"],
    "tree_sha": None,
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(resolution, sort_keys=True, indent=2) + "\n")
PY
  SPINEL_SHA="$TOOLCHAIN_PIN_SHA"
  SPINEL_REF="$TOOLCHAIN_PIN_TAG"
else
  cp "$RESOLUTION" "$META/resolution.json"
  SPINEL_SHA=$(python3 - "$RESOLUTION" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
if doc.get("status") != "resolved":
    raise SystemExit("resolution is not resolved")
print(doc["spinel"]["commit"])
PY
  ) || fail_now "discovery" 1
  SPINEL_REF=$(python3 - "$RESOLUTION" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["spinel"]["ref_name"])
PY
  )
fi

# --- fetch immutable source + dependencies ---------------------------------
if ! "$SCRIPT_DIR/fetch_spinel.sh" \
  --sha "$SPINEL_SHA" --ref-name "$SPINEL_REF" --src "$SPINEL_SRC" \
  --deps-json "$META/deps.json" --source-json "$META/source.json" \
  --log-dir "$RAW" --timeout-seconds "${DAN_SPINEL_FETCH_TIMEOUT_SECONDS:-600}"; then
  fail_now "spinel_fetch_deps" 1 --log "$RAW/git-fetch.log" --log "$RAW/make-deps.log"
fi

if ! python3 - "$META/source.json" "$SPINEL_SHA" "$META/resolution.json" "$BASELINE" <<'PY'
import json, sys
source_path, expected_sha, resolution_path, baseline = sys.argv[1:5]
source = json.load(open(source_path, encoding="utf-8"))
if source.get("commit") != expected_sha:
    raise SystemExit("fetched source commit mismatch: %r != %r" % (source.get("commit"), expected_sha))
resolution = json.load(open(resolution_path, encoding="utf-8"))
resolution["spinel"]["commit"] = source["commit"]
resolution["spinel"]["tree_sha"] = source["tree_sha"]
with open(resolution_path, "w", encoding="utf-8") as f:
    f.write(json.dumps(resolution, sort_keys=True, indent=2) + "\n")
PY
then
  fail_now "workflow" 1 --signal "tooling_failure=true"
fi

ruby "$SCRIPT_DIR/ledger.rb" tooling-identity --repo "$TOOLING" \
  --resolution "$META/resolution.json" --out "$META/tooling.json" >/dev/null || \
  fail_now "workflow" 1 --signal "tooling_failure=true"

# --- tuple + stable dedupe decision ---------------------------------------
ruby "$SCRIPT_DIR/ledger.rb" build-tuple \
  --resolution "$META/resolution.json" --platform "$TARGET" \
  --deps "$META/deps.json" --runner "$META/runner.json" \
  --toolchain "$TOOLCHAIN" --tooling "$META/tooling.json" \
  --out "$META/tuple.json" >/dev/null || fail_now "workflow" 1 --signal "tooling_failure=true"

LEDGER_STATUS="ok"
if [ -n "$PRIOR_LEDGER" ] && [ -f "$PRIOR_LEDGER/ledger-status.json" ]; then
  LEDGER_STATUS=$(python3 - "$PRIOR_LEDGER/ledger-status.json" <<'PY'
import json, sys
try:
    print(json.load(open(sys.argv[1], encoding="utf-8")).get("status", "ok"))
except Exception:
    print("unavailable")
PY
  )
elif [ -n "$PRIOR_LEDGER" ]; then
  LEDGER_STATUS="unavailable"
fi

if [ "$BASELINE" = "true" ]; then
  DECIDED_FORCE="true"
else
  DECIDED_FORCE="$FORCE"
fi
ruby "$SCRIPT_DIR/ledger.rb" decide \
  --tuple "$META/tuple.json" --ledger-dir "${PRIOR_LEDGER:-}" \
  --max-age-days "$MAX_AGE_DAYS" --force "$DECIDED_FORCE" \
  --ledger-status "$LEDGER_STATUS" --out "$META/decision.json" >/dev/null || \
  fail_now "workflow" 1 --signal "tooling_failure=true"

if [ "$BASELINE" != "true" ] && [ "$FORCE" != "true" ]; then
  DECISION=$(python3 - "$META/decision.json" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["decision"])
PY
  )
  if [ "$DECISION" = "skip_current" ]; then
    python3 - "$META/checks.json" "$META/decision.json" <<'PY'
import json, sys
out, decision_path = sys.argv[1:3]
decision = json.load(open(decision_path, encoding="utf-8"))
doc = {
  "native_leg": {"result": "SKIPPED_CURRENT", "reason": decision.get("reason")},
  "native_quickstart": {"result": "SKIPPED_CURRENT", "reason": decision.get("reason")},
  "offline_github_observation": {"result": "NOT RUN", "reason": "offline deterministic lane"},
  "optional_mcp_native": {"result": "NOT RUN", "reason": "separate CRuby surface only"},
  "taisan_live_launcher_admission": {"result": "NOT RUN", "reason": "no live service"},
}
with open(out, "w", encoding="utf-8") as f:
  f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY
    record_finalize "SKIPPED_CURRENT" 0
  fi
fi

# --- build compiler + artifacts -------------------------------------------
if ! "$SCRIPT_DIR/build_spinel.sh" --src "$SPINEL_SRC" --prefix "$SPINEL_PREFIX" \
  --log-dir "$RAW" --timeout-seconds "${DAN_SPINEL_BUILD_TIMEOUT_SECONDS:-1800}"; then
  fail_now "spinel_build" 1 --log "$RAW/make-build.log" --log "$RAW/make-install.log"
fi

SPINEL_BIN="$SPINEL_PREFIX/bin/spinel"
BUILD_JSON="$RAW/build-spinel.json"
if ! python3 - "$BUILD_JSON" "$SPINEL_SHA" "$META/compiler.json" "$BASELINE" <<'PY'
import json, sys
build_path, expected_sha, out_path, baseline = sys.argv[1:5]
build = json.load(open(build_path, encoding="utf-8"))
version = build.get("version_output", "")
short = expected_sha[:8]
matches = short.lower() in version.lower()
doc = {
    "mode": "pinned_baseline_experimental_build" if baseline == "true" else "experimental_upstream_source",
    "experimental_override": True,
    "experimental_flag": "--experimental-compiler",
    "committed_pin_modified": False,
    "version_output": version,
    "binary_path": build.get("spinel_path"),
    "binary_sha256": build.get("binary_sha256"),
    "source_commit": build.get("source_commit"),
    "source_tree_sha": build.get("source_tree_sha"),
    "version_commit_matches_source": matches,
    "source_commit_matches_resolution": build.get("source_commit") == expected_sha,
    "build_recipe": build.get("build_recipe"),
    "build_started_at": build.get("started_at"),
    "build_finished_at": build.get("finished_at"),
}
with open(out_path, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
if build.get("source_commit") != expected_sha:
    raise SystemExit("built compiler source commit mismatch")
if not matches:
    raise SystemExit("compiler --version does not report source commit prefix %s: %r" % (short, version))
PY
then
  fail_now "workflow" 1 --signal "tooling_failure=true"
fi

if ! run_bounded "$RAW/build-artifacts.log" 900 \
  "$TOOLING/experiments/native-artifacts/build_artifacts.sh" \
  --spinel "$SPINEL_BIN" --outdir "$BUNDLE" --repo "$REPO" --experimental-compiler; then
  if [ -d "$BUNDLE/compile-logs" ]; then
    mkdir -p "$RAW/compile-logs"
    cp "$BUNDLE/compile-logs/"*.log "$RAW/compile-logs/" 2>/dev/null || true
  fi
  FAIL_ARGS=(--log "$RAW/build-artifacts.log")
  for log in "$RAW"/compile-logs/*.log; do
    [ -f "$log" ] && FAIL_ARGS+=(--log "$log")
  done
  fail_now "compile_artifacts" 1 "${FAIL_ARGS[@]}"
fi

if ! python3 - "$META/compiler.json" "$BUNDLE/experimental-compiler.json" "$BUNDLE/spinel.txt" "$BUNDLE/spinel-sha256.txt" <<'PY'
import json, sys
compiler_path, meta_path, version_path, sha_path = sys.argv[1:5]
compiler = json.load(open(compiler_path, encoding="utf-8"))
meta = json.load(open(meta_path, encoding="utf-8"))
version = open(version_path, encoding="utf-8").read().strip()
sha = open(sha_path, encoding="utf-8").read().strip()
if meta.get("schema") != "dan.experimental-compiler/v1" or meta.get("experimental") is not True:
    raise SystemExit("bundle experimental compiler metadata missing/invalid")
if meta.get("binary_sha256") != compiler.get("binary_sha256") or sha != compiler.get("binary_sha256"):
    raise SystemExit("bundle compiler hash does not match built compiler")
if meta.get("version") != compiler.get("version_output"):
    raise SystemExit("bundle compiler version does not match built compiler")
compiler["bundle_metadata"] = meta
with open(compiler_path, "w", encoding="utf-8") as f:
    f.write(json.dumps(compiler, sort_keys=True, indent=2) + "\n")
PY
then
  fail_now "compile_artifacts" 1 --log "$RAW/build-artifacts.log"
fi

# --- execute native clean-runtime matrix + quickstart ----------------------
if ! run_bounded "$RAW/run-native-matrix.log" 600 \
  "$TOOLING/experiments/native-artifacts/run_matrix.sh" \
  --leg "native-$TARGET" --native-dir "$BUNDLE" --outdir "$LEG_DIR" \
  --repo "$REPO" --offline --experimental-compiler \
  --stage "/tmp/dan-native-matrix"; then
  fail_now "native_run" 1 --log "$RAW/run-native-matrix.log"
fi

sanitize_quickstart() {
  if [ -d "$RAW/quickstart" ]; then
    ruby "$SCRIPT_DIR/sanitize.rb" --dir "$RAW/quickstart" --out "$EVIDENCE_DIR/quickstart" \
      --max-bytes 262144 --secret-env GH_TOKEN --secret-env GITHUB_TOKEN >/dev/null 2>&1 || true
  fi
}
if ! run_bounded "$RAW/native-quickstart.log" 180 \
  "$SCRIPT_DIR/native_quickstart.sh" --native-dir "$BUNDLE" --repo "$REPO" \
  --outdir "$RAW/quickstart"; then
  sanitize_quickstart
  FAIL_ARGS=(--log "$RAW/native-quickstart.log")
  [ -f "$RAW/quickstart/quickstart.txt" ] && FAIL_ARGS+=(--log "$RAW/quickstart/quickstart.txt")
  fail_now "native_quickstart" 1 "${FAIL_ARGS[@]}"
fi
sanitize_quickstart

LEG_PASS_COUNT=$(grep -c '^PASS ' "$LEG_DIR/leg.txt" 2>/dev/null || true)
if ! python3 - "$META/checks.json" "$TARGET" "$LEG_PASS_COUNT" <<'PY'
import json, sys
out, target, pass_count = sys.argv[1:4]
doc = {
  "native_leg": {
    "result": "PASS",
    "leg": "native-" + target,
    "leg_artifact": "leg-native-" + target,
    "pass_lines_in_leg_log": int(pass_count or 0),
    "scenarios": [
      "validate-config", "invalid-config-negative-controls", "select", "explain",
      "replay", "custom-rule-echo", "custom-rule-failure-unknown-controls",
      "taisan-selector-wire", "taisan-selector-invalid-policy",
      "taisan-selector-expired-deadline", "dynamic-library-manifest",
      "packaged-schema-parity"
    ],
  },
  "native_quickstart": {"result": "PASS", "log": "quickstart/quickstart.txt"},
  "offline_github_observation": {
    "result": "NOT RUN", "reason": "offline deterministic lane; no live service credentials"
  },
  "optional_mcp_native": {
    "result": "NOT RUN", "reason": "separate CRuby surface only; not proof of native MCP"
  },
  "taisan_live_launcher_admission": {
    "result": "NOT RUN", "reason": "no TAISAN_BIN/live service; deterministic local contracts recorded separately"
  },
}
with open(out, "w", encoding="utf-8") as f:
  f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY
then
  fail_now "workflow" 1 --signal "tooling_failure=true"
fi

record_finalize "PASS" 0
