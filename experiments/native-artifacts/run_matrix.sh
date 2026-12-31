#!/usr/bin/env bash
# run_matrix.sh — execute one clean-runtime parity leg for issue #20.
#
# Usage:
#   run_matrix.sh --leg NAME --outdir DIR --ruby PATH   [--repo DIR] [--stage DIR] --github
#   run_matrix.sh --leg NAME --outdir DIR --native-dir DIR [--repo DIR] [--stage DIR]
#     [--compiler-build-info FILE] [--experimental-compiler-commit FULL40HEX] --github
#
# NAME is one of cruby3413, cruby40, cruby41, oracle, native-macos-arm64 or
# native-linux-x86_64. --github is required (every PASS leg includes the
# live read-only GitHub observation). CRuby legs execute the repository
# executables with the supplied Ruby (`exe/dan`, `exe/dan-selector`) and
# stage small executable wrappers for the custom-rule fixtures at the same
# stage path used by native legs so canonical record bytes are directly
# comparable. Native legs execute the supplied staged artifacts directly
# under `env -i` with no Ruby runtime on PATH and no inherited environment;
# `--native-dir` must contain `dan`, `dan-selector`, a complete `schemas/`
# set, `github-smoke`, and `rules/*` compiled by the pinned Spinel compiler.
# The stage path is locked (`$STAGE.lock`) so concurrent legs fail fast.
#
# The script writes per-command stdout/stderr/exit files plus leg metadata
# (runtime version/hash, uname, artifact hashes, dynamic-library manifest)
# into OUTDIR. Every child command runs under a bounded timeout
# (DAN_CMD_TIMEOUT_SECONDS, default 60). Exit 0 only when every executed
# scenario has its expected result.

set -u

# The live observation credential is supplied only on stdin; never inherit
# ambient GitHub token environment variables into executed code under test.
unset GITHUB_TOKEN GH_TOKEN

LEG=""
OUTDIR=""
REPO=""
RUBY=""
NATIVE_DIR=""
STAGE="/tmp/dan-native-matrix"
DO_GITHUB=0
EXPERIMENTAL_COMMIT=""
COMPILER_BUILD_INFO=""

while [ $# -gt 0 ]; do
  case "$1" in
    --leg) LEG=${2:-}; shift 2 ;;
    --outdir) OUTDIR=${2:-}; shift 2 ;;
    --repo) REPO=${2:-}; shift 2 ;;
    --ruby) RUBY=${2:-}; shift 2 ;;
    --native-dir) NATIVE_DIR=${2:-}; shift 2 ;;
    --stage) STAGE=${2:-}; shift 2 ;;
    --compiler-build-info) COMPILER_BUILD_INFO=${2:-}; shift 2 ;;
    --experimental-compiler-commit) EXPERIMENTAL_COMMIT=${2:-}; shift 2 ;;
    --github) DO_GITHUB=1; shift ;;
    *) echo "unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$LEG" ] && [ -n "$OUTDIR" ] || { echo "usage: run_matrix.sh --leg NAME --outdir DIR (--ruby PATH | --native-dir DIR)" >&2; exit 64; }
if [ -n "$EXPERIMENTAL_COMMIT" ]; then
  case "$EXPERIMENTAL_COMMIT" in
    *[!0-9a-f]*|"") echo "invalid --experimental-compiler-commit: expected 40 lowercase hex characters" >&2; exit 64 ;;
  esac
  [ "${#EXPERIMENTAL_COMMIT}" -eq 40 ] || { echo "invalid --experimental-compiler-commit length" >&2; exit 64; }
fi
if [ -n "$COMPILER_BUILD_INFO" ]; then
  [ -f "$COMPILER_BUILD_INFO" ] || { echo "missing --compiler-build-info file: $COMPILER_BUILD_INFO" >&2; exit 64; }
  [ -z "$EXPERIMENTAL_COMMIT" ] || { echo "--compiler-build-info and --experimental-compiler-commit are mutually exclusive" >&2; exit 64; }
fi
if [ -n "$RUBY" ] && [ -n "$NATIVE_DIR" ]; then
  echo "choose either --ruby or --native-dir" >&2
  exit 64
fi
if [ -z "$RUBY" ] && [ -z "$NATIVE_DIR" ]; then
  echo "one of --ruby or --native-dir is required" >&2
  exit 64
fi
case "$LEG" in
  cruby3413|cruby40|cruby41|oracle) EXPECTED_MODE=cruby ;;
  native-macos-arm64|native-linux-x86_64) EXPECTED_MODE=native ;;
  *) echo "unknown --leg '$LEG' (expected cruby3413, cruby40, cruby41, oracle, native-macos-arm64 or native-linux-x86_64)" >&2; exit 64 ;;
esac
MODE=cruby
[ -n "$NATIVE_DIR" ] && MODE=native
if [ "$MODE" != "$EXPECTED_MODE" ]; then
  echo "leg '$LEG' requires --$EXPECTED_MODE input, not --$MODE" >&2
  exit 64
fi
if [ -n "$EXPERIMENTAL_COMMIT" ] && [ "$MODE" != native ]; then
  echo "--experimental-compiler-commit is only valid with --native-dir" >&2
  exit 64
fi
if [ -n "$COMPILER_BUILD_INFO" ] && [ "$MODE" != native ]; then
  echo "--compiler-build-info is only valid with --native-dir" >&2
  exit 64
fi
if [ "$DO_GITHUB" -ne 1 ]; then
  echo "--github is required: every PASS leg includes the live read-only GitHub observation" >&2
  exit 64
fi

# Consume the single credential line before any helper is sourced or any
# external command runs, then detach stdin so no later child can read it.
# Clear any inherited value and export attribute first so TOKEN stays
# shell-local and is passed only to the observation driver/scanner.
unset TOKEN
TOKEN=""
if [ "$DO_GITHUB" -eq 1 ]; then
  IFS= read -r TOKEN || true
fi
exec </dev/null

if [ -z "$REPO" ]; then
  REPO=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
fi
. "$REPO/experiments/native-artifacts/source_provenance.sh" || { echo "cannot load source provenance helper from $REPO" >&2; exit 69; }
validate_safe_scratch_dir --stage "$STAGE" "$REPO"
validate_safe_scratch_dir --outdir "$OUTDIR" "$REPO"
stage_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$STAGE") || exit 64
outdir_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$OUTDIR") || exit 64
if [ "$stage_real" = "$outdir_real" ]; then
  echo "--stage and --outdir must differ (resolved: $stage_real)" >&2
  exit 64
fi
if [ -n "$RUBY" ]; then
  RUBY=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$RUBY")
fi
if [ -n "$NATIVE_DIR" ]; then
  NATIVE_DIR=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$NATIVE_DIR")
fi

RUBYOPT_FLAGS=""
if [ "$LEG" = oracle ]; then
  RUBYOPT_FLAGS="--enable-frozen-string-literal"
fi

LOCK="$STAGE.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  echo "stage is already in use: $STAGE (lock $LOCK)" >&2
  exit 69
fi
trap 'rmdir "$LOCK" 2>/dev/null || true' EXIT

mkdir -p "$OUTDIR"
find "$OUTDIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
mkdir -p "$STAGE"
# Remove only the harness-owned staging entries (never a wildcard over an
# unvalidated root); path safety was checked above before any deletion.
rm -rf "$STAGE/fixtures" "$STAGE/docs" "$STAGE/rules"
rm -f "$STAGE"/custom-echo.json "$STAGE"/custom-crash.json "$STAGE"/custom-malformed.json \
      "$STAGE"/custom-hang.json "$STAGE"/custom-stubborn.json \
      "$STAGE/record.json" "$STAGE/selector-sidecar.json"
mkdir -p "$STAGE/fixtures/selection" "$STAGE/fixtures/taisan" "$STAGE/docs" "$STAGE/rules"
cp "$REPO/test/fixtures/selection/backlog.json" "$STAGE/fixtures/selection/backlog.json"
cp "$REPO/test/fixtures/selection/config.json" "$STAGE/fixtures/selection/config.json"
cp "$REPO/test/fixtures/taisan/policy-revision.json" "$STAGE/fixtures/taisan/policy-revision.json"
cp "$REPO/test/fixtures/taisan/snapshot.json" "$STAGE/fixtures/taisan/snapshot.json"
cp "$REPO/docs/dan.config.example.yaml" "$STAGE/docs/dan.config.example.yaml"
cp "$REPO/test/fixtures/config/invalid/yaml-alias.yaml" "$STAGE/docs/invalid-alias.yaml"
cp "$REPO/test/fixtures/config/invalid/dup-yaml-key.yaml" "$STAGE/docs/dup-yaml-key.yaml"
cp "$REPO/test/fixtures/config/invalid/yaml-unsafe-tag.yaml" "$STAGE/docs/unsafe-tag.yaml"
cp "$REPO/test/fixtures/config/invalid/dup-json-key.json" "$STAGE/docs/dup-json-key.json"
cp "$REPO/test/fixtures/config/invalid/yaml-multi-doc.yaml" "$STAGE/docs/multi-doc.yaml"
cp "$REPO/test/fixtures/config/invalid/yaml-tagged-scalar.yaml" "$STAGE/docs/tagged-scalar.yaml"
cp "$REPO/test/fixtures/config/invalid/yaml-surrogate.yaml" "$STAGE/docs/surrogate.yaml"
cp "$REPO/test/fixtures/config/invalid/yaml-nested-mapping.yaml" "$STAGE/docs/nested-mapping.yaml"

python3 - "$REPO" "$STAGE" <<'PY'
import json, os, sys, time
repo, stage = sys.argv[1], sys.argv[2]
with open(os.path.join(repo, "test/fixtures/taisan/request.json")) as f:
    req = json.load(f)
req["deadline_unix_ms"] = int(time.time() * 1000) + 120000  # within protocol 300s bound
with open(os.path.join(stage, "fixtures/taisan/request.json"), "w") as f:
    json.dump(req, f, sort_keys=True, separators=(",", ":"))
    f.write("\n")
inv = json.loads(json.dumps(req))
inv["policy_revision"] = 999
inv["request_id"] = "req-invalid-policy"
with open(os.path.join(stage, "fixtures/taisan/request-invalid-policy.json"), "w") as f:
    json.dump(inv, f, sort_keys=True, separators=(",", ":"))
    f.write("\n")
expired = json.loads(json.dumps(req))
expired["deadline_unix_ms"] = 1
expired["request_id"] = "req-expired-deadline"
with open(os.path.join(stage, "fixtures/taisan/request-expired-deadline.json"), "w") as f:
    json.dump(expired, f, sort_keys=True, separators=(",", ":"))
    f.write("\n")
beyond = json.loads(json.dumps(req))
beyond["deadline_unix_ms"] = 4102444800000  # far beyond the 300_000 ms protocol bound
beyond["request_id"] = "req-deadline-beyond-bound"
with open(os.path.join(stage, "fixtures/taisan/request-deadline-beyond-bound.json"), "w") as f:
    json.dump(beyond, f, sort_keys=True, separators=(",", ":"))
    f.write("\n")

limits = {
    "max_request_bytes": 65536,
    "max_response_bytes": 65536,
    "max_wall_ms": 30000,
    "max_stderr_bytes": 8192,
}
def config(rule_id, executable, max_wall_ms=30000):
    return {
        "schema": "dan.config/v1",
        "repository_policy": {
            "readiness": {
                "rules": [{
                    "type": rule_id,
                    "version": 1,
                    "params": {},
                    "when": None,
                }],
                "allow_empty": False,
            },
            "dependencies": {
                "strategies": [{"type": "github_native"}],
                "completed_state_reasons": ["completed"],
            },
            "custom_rules": [{
                "id": rule_id,
                "version": 1,
                "argv": [executable],
                "env_allowlist": [],
                "inputs": [],
                "limits": dict(limits, max_wall_ms=max_wall_ms),
            }],
        },
        "selection_profiles": {},
    }
rules = [
    ("echo", "echo_rule", 30000),
    ("crash", "crash_rule", 30000),
    ("malformed", "malformed_rule", 30000),
    ("hang", "hang_rule", 150),
    ("stubborn", "stubborn_rule", 100),
]
for name, exe, wall in rules:
    path = os.path.join(stage, "rules", exe)
    doc = config("custom/" + name, path, wall)
    with open(os.path.join(stage, "custom-%s.json" % name), "w") as f:
        json.dump(doc, f, sort_keys=True, separators=(",", ":"))
        f.write("\n")
PY

# Stage executable custom rules at the same absolute paths for every leg.
if [ "$MODE" = native ]; then
  for src in echo_rule crash_rule malformed_rule hang_rule stubborn_rule; do
    if [ ! -x "$NATIVE_DIR/rules/$src" ]; then
      echo "missing native rule artifact: $NATIVE_DIR/rules/$src" >&2
      exit 69
    fi
    cp "$NATIVE_DIR/rules/$src" "$STAGE/rules/$src"
    chmod 0755 "$STAGE/rules/$src"
  done
else
  [ -x "$RUBY" ] || { echo "ruby not executable: $RUBY" >&2; exit 69; }
  for src in echo_rule crash_rule malformed_rule hang_rule stubborn_rule; do
    {
      echo '#!/bin/sh'
      if [ -n "$RUBYOPT_FLAGS" ]; then
        printf 'exec env RUBYOPT=%s %s %s "$@"\n' \
          "$(python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$RUBYOPT_FLAGS")" \
          "$(python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$RUBY")" \
          "$(python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$REPO/test/fixtures/custom_rules/$src.rb")"
      else
        printf 'exec %s %s "$@"\n' \
          "$(python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$RUBY")" \
          "$(python3 -c 'import shlex,sys; print(shlex.quote(sys.argv[1]))' "$REPO/test/fixtures/custom_rules/$src.rb")"
      fi
    } > "$STAGE/rules/$src"
    chmod 0755 "$STAGE/rules/$src"
  done
fi

# Assemble the command prefix; native artifacts always run with env -i.
if [ "$MODE" = native ]; then
  [ -x "$NATIVE_DIR/dan" ] && [ -x "$NATIVE_DIR/dan-selector" ] || {
    echo "missing native artifacts in $NATIVE_DIR" >&2
    exit 69
  }
  [ -d "$NATIVE_DIR/schemas" ] || {
    echo "missing packaged native schemas directory: $NATIVE_DIR/schemas" >&2
    exit 69
  }
  if ! python3 - "$REPO/schemas" "$NATIVE_DIR/schemas" "$OUTDIR/schema-sha256.txt" <<'PY'
import hashlib, os, sys
repo_schemas, native_schemas, out_path = sys.argv[1:4]
repo_files = sorted(f for f in os.listdir(repo_schemas) if f.endswith(".json"))
native_files = sorted(f for f in os.listdir(native_schemas) if f.endswith(".json"))
if repo_files != native_files:
    print("packaged native schema set differs from repository schemas", file=sys.stderr)
    sys.exit(1)
lines = []
for name in repo_files:
    with open(os.path.join(repo_schemas, name), "rb") as f:
        rb = f.read()
    with open(os.path.join(native_schemas, name), "rb") as f:
        nb = f.read()
    if rb != nb:
        print("packaged native schema differs from repository schema: %s" % name, file=sys.stderr)
        sys.exit(1)
    lines.append("%s  schemas/%s" % (hashlib.sha256(nb).hexdigest(), name))
with open(out_path, "w") as f:
    f.write("\n".join(lines) + "\n")
PY
  then
    echo "packaged native schemas incomplete or differ from repository schemas" >&2
    exit 69
  fi
  if [ -n "$EXPERIMENTAL_COMMIT" ]; then
    if ! python3 - "$NATIVE_DIR" "$EXPERIMENTAL_COMMIT" <<'PY'
import os, re, sys
native_dir, expected = sys.argv[1:3]
source_path = os.path.join(native_dir, "spinel-source-commit.txt")
version_path = os.path.join(native_dir, "spinel.txt")
sha_path = os.path.join(native_dir, "spinel-sha256.txt")
try:
    recorded = open(source_path, encoding="utf-8").read().strip()
    version = open(version_path, encoding="utf-8").read().strip()
    binary_sha = open(sha_path, encoding="utf-8").read().strip()
except Exception as exc:
    print("missing or unreadable experimental compiler metadata: %s" % exc, file=sys.stderr)
    sys.exit(1)
if recorded != expected:
    print("experimental compiler source commit mismatch: got %s expected %s" % (recorded, expected), file=sys.stderr)
    sys.exit(1)
if not re.fullmatch(r"[0-9a-f]{64}", binary_sha):
    print("invalid recorded experimental compiler binary hash", file=sys.stderr)
    sys.exit(1)
match = re.fullmatch(
    r"spinel (unreleased|[0-9]{4}\.[0-9]{2}\.[0-9]{2}(?:\.[0-9]+)?(?:\+[0-9]+)?) \(([0-9a-f]{7,40})\)(?: \[[^\]]*\])?",
    version,
)
if not match or len(match.group(2)) < 7 or not expected.startswith(match.group(2)):
    print("experimental compiler version does not match requested commit: %r" % (version,), file=sys.stderr)
    sys.exit(1)
PY
    then
      echo "invalid experimental compiler metadata in $NATIVE_DIR" >&2
      exit 69
    fi
  elif [ -n "$COMPILER_BUILD_INFO" ]; then
    if ! python3 - "$REPO/toolchain.json" "$NATIVE_DIR/spinel-sha256.txt" "$NATIVE_DIR/spinel.txt" "$LEG" "$COMPILER_BUILD_INFO" "$NATIVE_DIR/compiler-build-info.json" <<'PYCHECK'
import json, re, sys
toolchain_path, recorded_path, version_path, leg, info_path, native_info = sys.argv[1:7]
target = leg[len("native-"):]
toolchain = json.load(open(toolchain_path, encoding="utf-8"))
spinel = toolchain["spinel"]
try:
    expected = spinel["binary_sha256"][target]
    actual = open(recorded_path, encoding="utf-8").read().strip()
    version = open(version_path, encoding="utf-8").read().strip()
    info = json.load(open(info_path, encoding="utf-8"))
except Exception as exc:
    print("missing or unreadable pinned-source compiler metadata: %s" % exc, file=sys.stderr)
    sys.exit(1)
if info.get("schema") not in ("dan.upstream-compat-spinel-build/v1",):
    print("unexpected compiler build info schema", file=sys.stderr)
    sys.exit(1)
if info.get("requested_sha") != spinel["commit"] or info.get("commit") != spinel["commit"]:
    print("compiler build info does not match committed Spinel commit pin", file=sys.stderr)
    sys.exit(1)
if info.get("binary_sha256") != actual:
    print("compiler build info binary hash differs from recorded compiler", file=sys.stderr)
    sys.exit(1)
version_output = info.get("version_output")
pin_expected = "spinel %s (%s)" % (spinel["tag"], spinel["commit"][:8])
if not isinstance(version_output, str) or not re.fullmatch(
        re.escape(pin_expected) + r"(?: \[[^\]]*\])?", version_output.strip()):
    print("compiler version output does not match committed pin", file=sys.stderr)
    sys.exit(1)
# The native dir must carry the same build info when using a rebuilt compiler.
try:
    native_doc = json.load(open(native_info, encoding="utf-8"))
except Exception as exc:
    print("missing native compiler build info: %s" % exc, file=sys.stderr)
    sys.exit(1)
if native_doc != info:
    print("native dir compiler build info differs from supplied build info", file=sys.stderr)
    sys.exit(1)
if actual == expected:
    pass
elif not actual or not re.fullmatch(r"[0-9a-f]{64}", actual):
    print("invalid compiler binary hash", file=sys.stderr)
    sys.exit(1)
if not version.startswith(pin_expected):
    print("packaged compiler version line mismatch: %r" % version, file=sys.stderr)
    sys.exit(1)
PYCHECK
    then
      echo "missing or invalid pinned-source compiler metadata for $NATIVE_DIR" >&2
      exit 69
    fi
  else
    if ! python3 - "$REPO/toolchain.json" "$NATIVE_DIR/spinel-sha256.txt" "$LEG" <<'PYCHECK'
import json, sys
toolchain_path, recorded_path, leg = sys.argv[1:4]
target = leg[len("native-"):]
try:
    expected = json.load(open(toolchain_path))["spinel"]["binary_sha256"][target]
    actual = open(recorded_path).read().strip()
except Exception as exc:
    print("missing or unreadable Spinel compiler hash: %s" % exc, file=sys.stderr)
    sys.exit(1)
if actual != expected:
    print("Spinel compiler hash mismatch: got %s expected %s" % (actual, expected), file=sys.stderr)
    sys.exit(1)
PYCHECK
    then
      echo "missing or mismatched packaged Spinel compiler hash: $NATIVE_DIR/spinel-sha256.txt" >&2
      exit 69
    fi
  fi
  DAN_CMD=(env -i "$NATIVE_DIR/dan")
  SEL_CMD=(env -i "$NATIVE_DIR/dan-selector")
  RUNTIME_LINE="native artifact $NATIVE_DIR"
  if [ -f "$NATIVE_DIR/leg-runtime.txt" ]; then
    RUNTIME_LINE=$(cat "$NATIVE_DIR/leg-runtime.txt")
  fi
else
  if [ -n "$RUBYOPT_FLAGS" ]; then
    DAN_CMD=(env RUBYOPT="$RUBYOPT_FLAGS" "$RUBY" "$REPO/exe/dan")
    SEL_CMD=(env RUBYOPT="$RUBYOPT_FLAGS" "$RUBY" "$REPO/exe/dan-selector")
    RUNTIME_LINE="$("$RUBY" --version) RUBYOPT=$RUBYOPT_FLAGS"
  else
    DAN_CMD=("$RUBY" "$REPO/exe/dan")
    SEL_CMD=("$RUBY" "$REPO/exe/dan-selector")
    RUNTIME_LINE=$("$RUBY" --version)
  fi
fi

if [ "$MODE" = cruby ]; then
  case "$LEG" in
    cruby3413) expected_ruby="3.4.13" ;;
    cruby40) expected_ruby="4.0.10" ;;
    cruby41|oracle) expected_ruby="4.1.0" ;;
    *) echo "cruby leg required, got $LEG" >&2; exit 64 ;;
  esac
  if [ "$LEG" = oracle ]; then
    expected_ruby=$(python3 - "$REPO/toolchain.json" <<'PY'
import json, sys
try:
    version = json.load(open(sys.argv[1], encoding="utf-8"))["ruby"]["oracle"]["version"]
except Exception as exc:
    print("cannot read oracle version from toolchain.json: %s" % exc, file=sys.stderr)
    sys.exit(1)
if not isinstance(version, str) or not version:
    sys.exit("invalid toolchain oracle version")
print(version)
PY
) || { echo "cannot resolve oracle ruby version from toolchain.json" >&2; exit 69; }
  fi
  case "$RUNTIME_LINE" in
    *"ruby $expected_ruby "*|*"ruby $expected_ruby+"*) ;;
    *) echo "unpinned ruby for $LEG: '$RUNTIME_LINE' (expected ruby $expected_ruby)" >&2; exit 69 ;;
  esac
fi

FAIL=0
record() {
  echo "$1" >> "$OUTDIR/leg.txt"
}

. "$REPO/experiments/native-artifacts/source_provenance.sh"
write_source_provenance "$REPO" "$OUTDIR" || {
  echo "source provenance failed" >&2
  exit 69
}
for required in source-commit.txt source-dirty.txt source-manifest.txt source-manifest.sha256; do
  [ -s "$OUTDIR/$required" ] || { echo "missing provenance output: $required" >&2; exit 69; }
done
cd /
record "leg=$LEG"
record "mode=$MODE"
record "date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
record "uname=$(uname -sm)"
record "runtime=$RUNTIME_LINE"
record "source_commit=$(cat "$OUTDIR/source-commit.txt")"
record "source_dirty=$(cat "$OUTDIR/source-dirty.txt")"
record "source_manifest_sha256=$(cat "$OUTDIR/source-manifest.sha256")"
record "cwd=$(pwd)"
record "stage=$STAGE"
if [ -n "$EXPERIMENTAL_COMMIT" ]; then
  record "experimental_compiler_commit=$EXPERIMENTAL_COMMIT"
  record "experimental_compiler_version=$(cat "$NATIVE_DIR/spinel.txt")"
  record "experimental_compiler_sha256=$(cat "$NATIVE_DIR/spinel-sha256.txt")"
fi

if [ "$LEG" = oracle ]; then
  if env RUBYOPT="$RUBYOPT_FLAGS" "$RUBY" -e 'exit(("literal".frozen?) ? 0 : 1)' >/dev/null 2>&1; then
    record "oracle_frozen_literal=verified"
  else
    record "FAIL oracle-frozen-literal: RUBYOPT=$RUBYOPT_FLAGS did not freeze literals"
    FAIL=1
  fi
fi

validate_dynamic_manifest() {
  local manifest=$1 platform=$2
  python3 - "$manifest" "$platform" <<'PY'
import sys
path, platform = sys.argv[1], sys.argv[2]
if platform == "macos":
    main_allow = ["libSystem", "libssl.3", "libcrypto.3"]
    rule_allow = ["libSystem"]
else:
    main_allow = ["libc.so", "libm.so", "ld-linux", "libssl.so.3", "libcrypto.so.3"]
    rule_allow = ["libc.so", "libm.so", "ld-linux"]
current = None
seen = set()
deps = 0
with open(path) as f:
    for line in f:
        line = line.rstrip("\n")
        if line.startswith("== "):
            current = line[3:]
            seen.add(current)
            continue
        if not line.strip() or "linux-vdso.so.1" in line:
            continue
        if current is None:
            print("dependency line before artifact header", file=sys.stderr)
            sys.exit(1)
        allow = rule_allow if current.startswith("rules/") else main_allow
        if not any(lib in line for lib in allow):
            print("%s: unapproved dynamic library: %s" % (current, line), file=sys.stderr)
            sys.exit(1)
        lowered = line.lower()
        if "ruby" in lowered or "gem" in lowered:
            print("%s: ruby/gem library linked: %s" % (current, line), file=sys.stderr)
            sys.exit(1)
        deps += 1
if deps == 0:
    print("no dependency lines checked", file=sys.stderr)
    sys.exit(1)
for art in ["dan", "dan-selector", "github-smoke", "rules/echo_rule", "rules/crash_rule",
            "rules/malformed_rule", "rules/hang_rule", "rules/stubborn_rule"]:
    if art not in seen:
        print("missing dynamic library block for %s" % art, file=sys.stderr)
        sys.exit(1)
PY
}

if [ "$MODE" = native ]; then
  if ! (
    cd "$NATIVE_DIR" || exit 1
    for f in dan dan-selector github-smoke rules/echo_rule rules/crash_rule rules/malformed_rule rules/hang_rule rules/stubborn_rule; do
      if [ ! -f "$f" ]; then
        echo "missing native artifact: $f" >&2
        exit 1
      fi
      if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$f" || exit 1
      else
        shasum -a 256 "$f" || exit 1
      fi
    done
  ) > "$OUTDIR/artifact-sha256.txt"; then
    echo "native artifact manifest failed" >&2
    exit 69
  fi
  record "schema_sha256_file=schema-sha256.txt"
  if command -v otool >/dev/null 2>&1; then
    : > "$OUTDIR/dylib-manifest.txt"
    for f in "$NATIVE_DIR"/* "$NATIVE_DIR"/rules/*; do
      [ -f "$f" ] && [ -x "$f" ] || continue
      echo "== ${f#$NATIVE_DIR/}" >> "$OUTDIR/dylib-manifest.txt"
      otool -L "$f" | tail -n +2 | sed 's/^[[:space:]]*//' >> "$OUTDIR/dylib-manifest.txt"
    done
    if ! validate_dynamic_manifest "$OUTDIR/dylib-manifest.txt" macos; then
      record "FAIL dynamic-library-manifest: unapproved or missing library dependency"
      FAIL=1
    fi
    record "artifact_sha256_file=artifact-sha256.txt"
    record "dynamic_library_manifest=dylib-manifest.txt"
    record "dynamic_library_policy=macos: allowed system libSystem + Homebrew openssl@3 libssl.3/libcrypto.3 (explicitly documented)"
  elif command -v ldd >/dev/null 2>&1; then
    : > "$OUTDIR/ldd-manifest.txt"
    for f in "$NATIVE_DIR"/* "$NATIVE_DIR"/rules/*; do
      [ -f "$f" ] && [ -x "$f" ] || continue
      echo "== ${f#$NATIVE_DIR/}" >> "$OUTDIR/ldd-manifest.txt"
      ldd "$f" | sed 's/^[[:space:]]*//' >> "$OUTDIR/ldd-manifest.txt"
    done
    if ! validate_dynamic_manifest "$OUTDIR/ldd-manifest.txt" linux; then
      record "FAIL dynamic-library-manifest: unapproved or missing library dependency"
      FAIL=1
    fi
    record "artifact_sha256_file=artifact-sha256.txt"
    record "dynamic_library_manifest=ldd-manifest.txt"
    record "dynamic_library_policy=linux: allowed glibc libc/libm/ld-linux + system OpenSSL 3 libssl.so.3/libcrypto.so.3 (documented)"
  else
    record "artifact_sha256_file=artifact-sha256.txt"
    record "dynamic_library_manifest=NOT RUN (neither otool nor ldd)"
    record "FAIL dynamic-library-manifest: neither otool nor ldd available"
    FAIL=1
  fi
else
  {
    if command -v sha256sum >/dev/null 2>&1; then
      sha256sum "$RUBY"
    else
      shasum -a 256 "$RUBY"
    fi
  } > "$OUTDIR/runtime-sha256.txt"
  record "runtime_sha256_file=runtime-sha256.txt"
fi

# Expects stdout bytes at OUTDIR/<name>.stdout and stderr at .stderr and
# records the exit code. Expected exit status is the second argument.
RUN_TIMEOUT_SECONDS=${DAN_CMD_TIMEOUT_SECONDS:-60}
run_bounded() {
  local name=$1 stdin_path=$2
  shift 2
  python3 - "$RUN_TIMEOUT_SECONDS" "$OUTDIR/$name.stdout" "$OUTDIR/$name.stderr" "$stdin_path" "$@" <<'PY'
import subprocess, sys

timeout = float(sys.argv[1])
out_path, err_path, stdin_path = sys.argv[2], sys.argv[3], sys.argv[4]
argv = sys.argv[5:]
try:
    with open(out_path, "wb") as out, open(err_path, "wb") as err:
        if stdin_path == "-":
            proc = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=out, stderr=err, timeout=timeout)
        else:
            with open(stdin_path, "rb") as fin:
                proc = subprocess.run(argv, stdin=fin, stdout=out, stderr=err, timeout=timeout)
    rc = proc.returncode
except subprocess.TimeoutExpired:
    with open(err_path, "ab") as err:
        err.write(("timeout after %ss\n" % timeout).encode())
    rc = 124
sys.exit(rc)
PY
}

run_capture() {
  local name=$1 expected=$2
  shift 2
  run_bounded "$name" "-" "$@"
  local rc=$?
  echo "$rc" > "$OUTDIR/$name.rc"
  if [ "$rc" -ne "$expected" ]; then
    echo "FAIL $name: rc=$rc expected=$expected" >> "$OUTDIR/leg.txt"
    FAIL=1
  elif [ "$expected" -ne 0 ] && [ -s "$OUTDIR/$name.stdout" ]; then
    echo "FAIL $name: failure scenario wrote stdout bytes" >> "$OUTDIR/leg.txt"
    FAIL=1
  elif [ -s "$OUTDIR/$name.stderr" ] && [ "$expected" -eq 0 ]; then
    echo "FAIL $name: unexpected stderr bytes" >> "$OUTDIR/leg.txt"
    FAIL=1
  else
    echo "PASS $name (rc=$rc)" >> "$OUTDIR/leg.txt"
  fi
}

check_invalid_config() {
  local name=$1 code=$2
  if ! python3 - "$OUTDIR/$name.stderr" "$code" <<'PY'
import json, sys
path, expected_code = sys.argv[1], sys.argv[2]
try:
    doc = json.load(open(path))
except Exception as exc:
    print("invalid diagnostic JSON: %s" % exc, file=sys.stderr)
    sys.exit(1)
err = doc.get("error") or {}
violations = err.get("violations") or []
if doc.get("schema") != "dan.cli-diagnostic/v1" or doc.get("exit_code") != 65:
    print("invalid diagnostic envelope", file=sys.stderr)
    sys.exit(1)
if err.get("code") != "invalid_config":
    print("unexpected error code: %r" % (err.get("code"),), file=sys.stderr)
    sys.exit(1)
if not any(v.get("code") == expected_code for v in violations):
    print("missing violation code %r in %r" % (expected_code, violations), file=sys.stderr)
    sys.exit(1)
PY
  then
    echo "FAIL $name: invalid-config diagnostic contract failed" >> "$OUTDIR/leg.txt"
    FAIL=1
  fi
}

check_selector_response() {
  local name=$1 expected_status=$2 expected_code=$3
  if ! python3 - "$OUTDIR/$name.stdout" "$expected_status" "$expected_code" <<'PY'
import json, sys
path, status, code = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    doc = json.load(open(path))
except Exception as exc:
    print("invalid selector JSON: %s" % exc, file=sys.stderr)
    sys.exit(1)
if doc.get("status") != status:
    print("selector status %r != %r" % (doc.get("status"), status), file=sys.stderr)
    sys.exit(1)
if status == "ok":
    candidates = doc.get("candidates")
    if not isinstance(candidates, list) or not candidates:
        print("selector ok response has no candidates", file=sys.stderr)
        sys.exit(1)
else:
    err = doc.get("error") or {}
    if err.get("code") != code:
        print("selector error code %r != %r" % (err.get("code"), code), file=sys.stderr)
        sys.exit(1)
PY
  then
    echo "FAIL $name: selector response contract failed" >> "$OUTDIR/leg.txt"
    FAIL=1
    return 1
  fi
  return 0
}

run_capture validate-config 0 \
  "${DAN_CMD[@]}" validate-config --config "$STAGE/docs/dan.config.example.yaml"

if ! python3 - "$OUTDIR/validate-config.stdout" <<'PY'
import json, sys
try:
    doc = json.load(open(sys.argv[1]))
except Exception as exc:
    print("invalid validate-config JSON: %s" % exc, file=sys.stderr)
    sys.exit(1)
if doc.get("schema") != "dan.cli-validate-config/v1" or doc.get("valid") is not True:
    print("unexpected validate-config schema/valid", file=sys.stderr)
    sys.exit(1)
if not str(doc.get("message", "")).endswith("valid dan.config/v1"):
    print("unexpected validate-config message: %r" % (doc.get("message"),), file=sys.stderr)
    sys.exit(1)
if not str(doc.get("path", "")).endswith("docs/dan.config.example.yaml"):
    print("unexpected validate-config path: %r" % (doc.get("path"),), file=sys.stderr)
    sys.exit(1)
PY
then
  echo "FAIL validate-config: output content contract failed" >> "$OUTDIR/leg.txt"
  FAIL=1
else
  echo "PASS validate-config-content" >> "$OUTDIR/leg.txt"
fi
run_capture validate-invalid-alias 65 \
  "${DAN_CMD[@]}" validate-config --config "$STAGE/docs/invalid-alias.yaml"
run_capture validate-dup-yaml-key 65 \
  "${DAN_CMD[@]}" validate-config --config "$STAGE/docs/dup-yaml-key.yaml"
run_capture validate-unsafe-tag 65 \
  "${DAN_CMD[@]}" validate-config --config "$STAGE/docs/unsafe-tag.yaml"
run_capture validate-dup-json-key 65 \
  "${DAN_CMD[@]}" validate-config --config "$STAGE/docs/dup-json-key.json"
run_capture validate-multi-doc 65 \
  "${DAN_CMD[@]}" validate-config --config "$STAGE/docs/multi-doc.yaml"
run_capture validate-tagged-scalar 65 \
  "${DAN_CMD[@]}" validate-config --config "$STAGE/docs/tagged-scalar.yaml"
run_capture validate-surrogate 65 \
  "${DAN_CMD[@]}" validate-config --config "$STAGE/docs/surrogate.yaml"
run_capture validate-nested-mapping 65 \
  "${DAN_CMD[@]}" validate-config --config "$STAGE/docs/nested-mapping.yaml"
check_invalid_config validate-invalid-alias "YAML alias is not permitted"
check_invalid_config validate-dup-yaml-key "duplicate mapping key"
check_invalid_config validate-unsafe-tag "unsafe YAML tag"
check_invalid_config validate-dup-json-key "duplicate mapping key"
check_invalid_config validate-multi-doc "expected exactly one YAML document"
check_invalid_config validate-tagged-scalar "invalid tagged integer"
check_invalid_config validate-surrogate "invalid YAML"
check_invalid_config validate-nested-mapping "invalid YAML"
run_capture select 0 \
  "${DAN_CMD[@]}" select \
    --snapshot "$STAGE/fixtures/selection/backlog.json" \
    --config "$STAGE/fixtures/selection/config.json" \
    --profile milestone --max-candidates 2
run_capture explain 0 \
  "${DAN_CMD[@]}" explain --issue "acme/widgets#101" \
    --snapshot "$STAGE/fixtures/selection/backlog.json" \
    --config "$STAGE/fixtures/selection/config.json" \
    --profile milestone --max-candidates 2
cp "$OUTDIR/select.stdout" "$STAGE/record.json"
run_capture replay 0 "${DAN_CMD[@]}" replay --record "$STAGE/record.json"

if ! python3 - "$OUTDIR" <<'PY'
import json, os, sys
outdir = sys.argv[1]
def load(name):
    with open(os.path.join(outdir, name + ".stdout")) as f:
        return json.load(f)
sel = load("select")
if sel.get("schema") != "dan.selection-record/v1":
    print("unexpected select schema", file=sys.stderr)
    sys.exit(1)
cands = sel.get("candidates") or []
if [c.get("display_number") for c in cands] != [101, 102]:
    print("unexpected select candidates: %r" % ([c.get("display_number") for c in cands],), file=sys.stderr)
    sys.exit(1)
if sel.get("coverage") != {"dependencies": "complete", "in_flight": "complete", "issues": "complete"}:
    print("unexpected select coverage: %r" % (sel.get("coverage"),), file=sys.stderr)
    sys.exit(1)
exp = load("explain")
ev = exp.get("evaluation") or {}
if (ev.get("issue") or {}).get("display_number") != 101 or (ev.get("readiness") or {}).get("outcome") != "READY":
    print("unexpected explain evaluation", file=sys.stderr)
    sys.exit(1)
rep = load("replay")
if rep != sel:
    print("replay output differs from select record", file=sys.stderr)
    sys.exit(1)
PY
then
  echo "FAIL select/explain/replay: output content contract failed" >> "$OUTDIR/leg.txt"
  FAIL=1
else
  echo "PASS select/explain/replay-content" >> "$OUTDIR/leg.txt"
fi

for rule in echo crash malformed hang stubborn; do
  started=$(date +%s)
  run_capture "custom-$rule" 0 \
    "${DAN_CMD[@]}" select \
      --snapshot "$STAGE/fixtures/selection/backlog.json" \
      --config "$STAGE/custom-$rule.json"
  elapsed=$(( $(date +%s) - started ))
  echo "$elapsed" > "$OUTDIR/custom-$rule.elapsed"
  if [ "$elapsed" -gt 10 ]; then
    echo "FAIL custom-$rule: elapsed ${elapsed}s exceeds bounded budget" >> "$OUTDIR/leg.txt"
    FAIL=1
  fi
  if ! python3 - "$STAGE/rules/$rule" "$REPO/test/fixtures/custom_rules/$rule.rb" <<'PY'
import os, subprocess, sys
markers = sys.argv[1:]
out = subprocess.run(["ps", "-eo", "pid=,command="], capture_output=True, text=True).stdout
own = str(os.getpid())
leaked = []
for line in out.splitlines():
    parts = line.strip().split(None, 1)
    if len(parts) != 2:
        continue
    pid, cmd = parts
    if pid == own:
        continue
    if "ps -eo pid=,command=" in cmd:
        continue
    if any(marker in cmd for marker in markers):
        leaked.append(line.strip())
if leaked:
    print("leaked rule process: %s" % leaked, file=sys.stderr)
    sys.exit(1)
PY
  then
    echo "FAIL custom-$rule: leaked rule process after bounded cleanup" >> "$OUTDIR/leg.txt"
    FAIL=1
  else
    echo "PASS custom-$rule-no-leak" >> "$OUTDIR/leg.txt"
  fi
done

run_bounded selector "$STAGE/fixtures/taisan/request.json" \
  "${SEL_CMD[@]}" \
  --policy "$STAGE/fixtures/taisan/policy-revision.json" \
  --snapshot "$STAGE/fixtures/taisan/snapshot.json" \
  --sidecar "$STAGE/selector-sidecar.json"
rc=$?
echo "$rc" > "$OUTDIR/selector.rc"
if [ "$rc" -ne 0 ] || [ -s "$OUTDIR/selector.stderr" ] || [ ! -f "$STAGE/selector-sidecar.json" ]; then
  echo "FAIL selector: rc=$rc missing-sidecar=$([ -f "$STAGE/selector-sidecar.json" ] && echo no || echo yes)" >> "$OUTDIR/leg.txt"
  FAIL=1
else
  sidecar_mode=$(stat -c '%a' "$STAGE/selector-sidecar.json" 2>/dev/null || stat -f '%Lp' "$STAGE/selector-sidecar.json" 2>/dev/null)
  if [ "$sidecar_mode" != "600" ]; then
    echo "FAIL selector: sidecar mode=$sidecar_mode expected=600" >> "$OUTDIR/leg.txt"
    FAIL=1
  fi
  cp "$STAGE/selector-sidecar.json" "$OUTDIR/selector-sidecar.stdout"
  chmod 0644 "$OUTDIR/selector-sidecar.stdout"
  if check_selector_response selector ok ""; then
    echo "PASS selector (rc=$rc)" >> "$OUTDIR/leg.txt"
  fi
fi

rm -f "$STAGE/selector-invalid-policy-sidecar.json"
run_bounded selector-invalid-policy "$STAGE/fixtures/taisan/request-invalid-policy.json" \
  "${SEL_CMD[@]}" \
  --policy "$STAGE/fixtures/taisan/policy-revision.json" \
  --snapshot "$STAGE/fixtures/taisan/snapshot.json" \
  --sidecar "$STAGE/selector-invalid-policy-sidecar.json"
rc=$?
echo "$rc" > "$OUTDIR/selector-invalid-policy.rc"
if [ "$rc" -ne 0 ] || [ -s "$OUTDIR/selector-invalid-policy.stderr" ] || [ -e "$STAGE/selector-invalid-policy-sidecar.json" ]; then
  echo "FAIL selector-invalid-policy: rc=$rc" >> "$OUTDIR/leg.txt"
  FAIL=1
else
  if check_selector_response selector-invalid-policy error invalid_request; then
    echo "PASS selector-invalid-policy (rc=$rc)" >> "$OUTDIR/leg.txt"
  fi
fi

for scenario in expired-deadline deadline-beyond-bound; do
  expected_code=invalid_request
  if [ "$scenario" = "expired-deadline" ]; then expected_code=deadline_exceeded; fi
  sidecar_path="$STAGE/selector-$scenario-sidecar.json"
  rm -f "$sidecar_path"
  run_bounded "selector-$scenario" "$STAGE/fixtures/taisan/request-$scenario.json" \
    "${SEL_CMD[@]}" \
    --policy "$STAGE/fixtures/taisan/policy-revision.json" \
    --snapshot "$STAGE/fixtures/taisan/snapshot.json" \
    --sidecar "$sidecar_path"
  rc=$?
  echo "$rc" > "$OUTDIR/selector-$scenario.rc"
  if [ "$rc" -ne 0 ] || [ -s "$OUTDIR/selector-$scenario.stderr" ] || [ -e "$sidecar_path" ]; then
    echo "FAIL selector-$scenario: rc=$rc" >> "$OUTDIR/leg.txt"
    FAIL=1
  else
    if check_selector_response "selector-$scenario" error "$expected_code"; then
      echo "PASS selector-$scenario (rc=$rc)" >> "$OUTDIR/leg.txt"
    fi
  fi
done

# Validate custom-rule failure scenarios have no selected candidate and
# identify the rule result as unknown (no promotion of Unknown to PASS).
for rule in crash malformed hang stubborn; do
  if ! python3 - "$OUTDIR/custom-$rule.stdout" <<'PY'
import json, sys
try:
    doc = json.load(open(sys.argv[1]))
except Exception as e:
    print("invalid JSON: %s" % e, file=sys.stderr)
    sys.exit(1)
if doc.get("candidates") != []:
    print("candidates not empty: %r" % (doc.get("candidates"),), file=sys.stderr)
    sys.exit(1)
evals = doc.get("evaluations") or []
if not evals:
    print("no evaluations", file=sys.stderr)
    sys.exit(1)
if not any(e.get("readiness", {}).get("outcome") == "UNKNOWN" for e in evals):
    print("no UNKNOWN readiness outcome", file=sys.stderr)
    sys.exit(1)
PY
  then
    echo "FAIL custom-$rule: selected candidate or non-UNKNOWN outcome" >> "$OUTDIR/leg.txt"
    FAIL=1
  fi
done

if ! python3 - "$OUTDIR/custom-echo.stdout" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
if doc.get("schema") != "dan.selection-record/v1":
    print("unexpected record schema", file=sys.stderr)
    sys.exit(1)
if not doc.get("candidates"):
    print("echo scenario selected no candidates", file=sys.stderr)
    sys.exit(1)
evals = doc.get("evaluations") or []
if not any(
    rule.get("rule_id") == "custom/echo" and rule.get("result") == "PASS"
    for evaluation in evals
    for rule in (evaluation.get("readiness", {}).get("rules") or [])
):
    print("echo rule did not record PASS", file=sys.stderr)
    sys.exit(1)
PY
then
  echo "FAIL custom-echo: expected selected candidates with custom/echo PASS" >> "$OUTDIR/leg.txt"
  FAIL=1
fi

if [ "$DO_GITHUB" -eq 1 ]; then
  if [ -z "${TOKEN:-}" ]; then
    echo "FAIL github-smoke: missing credential line on stdin" >> "$OUTDIR/leg.txt"
    FAIL=1
  else
    if [ "$MODE" = native ]; then
      printf '%s\n' "$TOKEN" | env -i "$NATIVE_DIR/github-smoke" ttbc-dev/dan \
        > "$OUTDIR/github-smoke.json" 2> "$OUTDIR/github-smoke.stderr"
    elif [ -n "$RUBYOPT_FLAGS" ]; then
      printf '%s\n' "$TOKEN" | env RUBYOPT="$RUBYOPT_FLAGS" "$RUBY" "$REPO/experiments/native-artifacts/github_smoke.rb" ttbc-dev/dan \
        > "$OUTDIR/github-smoke.json" 2> "$OUTDIR/github-smoke.stderr"
    else
      printf '%s\n' "$TOKEN" | "$RUBY" "$REPO/experiments/native-artifacts/github_smoke.rb" ttbc-dev/dan \
        > "$OUTDIR/github-smoke.json" 2> "$OUTDIR/github-smoke.stderr"
    fi
    rc=$?
    if [ -n "${TOKEN:-}" ]; then
      # Trusted scanner: credential arrives only on stdin, never in argv or
      # environment. Exit 0 = complete scan/no match, 1 = detected, 2 = error.
      scan_code='
import os, stat, sys
def scanner_error():
    sys.exit(2)
try:
    marker = sys.stdin.buffer.readline()
except Exception:
    scanner_error()
if not marker:
    scanner_error()
if marker.endswith(b"\n"):
    marker = marker[:-1]
if not marker or len(sys.argv) != 2:
    scanner_error()
def contains(path, marker):
    overlap = len(marker) - 1
    tail = b""
    with open(path, "rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            data = tail + chunk
            if marker in data:
                return True
            tail = data[-overlap:] if overlap else b""
    return False
try:
    stack = [sys.argv[1]]
    seen = set()
    while stack:
        current = stack.pop()
        st = os.stat(current)
        if not stat.S_ISDIR(st.st_mode):
            scanner_error()
        key = (st.st_dev, st.st_ino)
        if key in seen:
            scanner_error()
        seen.add(key)
        with os.scandir(current) as entries:
            items = list(entries)
        for entry in items:
            est = entry.stat(follow_symlinks=True)
            mode = est.st_mode
            if stat.S_ISDIR(mode):
                stack.append(entry.path)
            elif stat.S_ISREG(mode):
                if contains(entry.path, marker):
                    sys.exit(1)
            else:
                scanner_error()
except Exception:
    scanner_error()
sys.exit(0)
'
      token_scan_rc=0
      printf '%s\n' "$TOKEN" | python3 -c "$scan_code" "$OUTDIR" || token_scan_rc=$?
      case "$token_scan_rc" in
        0)
          echo "PASS github-smoke-token-scan" >> "$OUTDIR/leg.txt"
          ;;
        1)
          echo "FAIL github-smoke: credential token appears in recorded outputs" >> "$OUTDIR/leg.txt"
          FAIL=1
          ;;
        2)
          echo "FAIL github-smoke: credential token scan failed (scanner rc=2)" >> "$OUTDIR/leg.txt"
          FAIL=1
          ;;
        *)
          echo "FAIL github-smoke: credential token scan failed (scanner rc=$token_scan_rc)" >> "$OUTDIR/leg.txt"
          FAIL=1
          ;;
      esac
    fi
    unset TOKEN
    echo "$rc" > "$OUTDIR/github-smoke.rc"
    if [ "$rc" -ne 0 ] || [ -s "$OUTDIR/github-smoke.stderr" ]; then
      echo "FAIL github-smoke: rc=$rc" >> "$OUTDIR/leg.txt"
      FAIL=1
    elif ! python3 - "$OUTDIR/github-smoke.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1]))
if doc.get("status") != "ok":
    print("status not ok: %r" % (doc.get("status"),), file=sys.stderr)
    sys.exit(1)
if doc.get("complete") is not True or doc.get("schema_valid") is not True:
    print("incomplete or schema-invalid snapshot", file=sys.stderr)
    sys.exit(1)
if doc.get("token_leaked") is not False:
    print("token leaked flag is not false", file=sys.stderr)
    sys.exit(1)
if not isinstance(doc.get("issues_count"), int) or doc["issues_count"] < 1:
    print("invalid or empty issues_count", file=sys.stderr)
    sys.exit(1)
if not isinstance(doc.get("dependencies_count"), int) or doc["dependencies_count"] < 1:
    print("invalid or empty dependencies_count", file=sys.stderr)
    sys.exit(1)
digest = doc.get("digest")
if not isinstance(digest, str) or len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
    print("invalid semantic digest", file=sys.stderr)
    sys.exit(1)
PY
    then
      echo "FAIL github-smoke: summary assertion failed" >> "$OUTDIR/leg.txt"
      FAIL=1
    else
      echo "PASS github-smoke (rc=$rc)" >> "$OUTDIR/leg.txt"
    fi
  fi
fi

echo "exit=$FAIL" >> "$OUTDIR/leg.txt"
exit "$FAIL"
