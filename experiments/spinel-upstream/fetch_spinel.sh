#!/usr/bin/env bash
# fetch_spinel.sh — fetch one immutable upstream Spinel commit and its
# pinned build dependencies (issue #78).
#
# Usage:
#   fetch_spinel.sh --sha FULL_SHA --ref-name NAME --src DIR \
#     --deps-json FILE --source-json FILE --log-dir DIR \
#     [--repository https://github.com/matz/spinel] [--timeout-seconds 900]
#
# Never checks out a branch/tag after resolution: git fetch requests the full
# commit SHA and verifies FETCH_HEAD/checkout/tree equality. make deps is the
# only network step for build dependencies; its versions and vendor tree
# digests are recorded for the exact-tuple dedupe key.

set -euo pipefail

SHA=""
REF_NAME=""
SRC=""
DEPS_JSON=""
SOURCE_JSON=""
LOG_DIR=""
REPOSITORY="https://github.com/matz/spinel"
TIMEOUT_SECONDS=900

while [ $# -gt 0 ]; do
  case "$1" in
    --sha) SHA=${2:-}; shift 2 ;;
    --ref-name) REF_NAME=${2:-}; shift 2 ;;
    --src) SRC=${2:-}; shift 2 ;;
    --deps-json) DEPS_JSON=${2:-}; shift 2 ;;
    --source-json) SOURCE_JSON=${2:-}; shift 2 ;;
    --log-dir) LOG_DIR=${2:-}; shift 2 ;;
    --repository) REPOSITORY=${2:-}; shift 2 ;;
    --timeout-seconds) TIMEOUT_SECONDS=${2:-}; shift 2 ;;
    *) echo "fetch_spinel: unknown arg: $1" >&2; exit 64 ;;
  esac
done

[ -n "$SHA" ] && [ -n "$REF_NAME" ] && [ -n "$SRC" ] && [ -n "$DEPS_JSON" ] && \
  [ -n "$SOURCE_JSON" ] && [ -n "$LOG_DIR" ] || {
  echo "usage: fetch_spinel.sh --sha FULL_SHA --ref-name NAME --src DIR --deps-json FILE --source-json FILE --log-dir DIR" >&2
  exit 64
}
case "$SHA" in
  *[!0-9a-f]*|"") echo "fetch_spinel: --sha must be a full lowercase 40-hex commit SHA" >&2; exit 64 ;;
esac
[ "${#SHA}" -eq 40 ] || { echo "fetch_spinel: --sha must be 40 hex characters" >&2; exit 64; }
case "$REF_NAME" in
  *[!A-Za-z0-9._/-]*|"") echo "fetch_spinel: unsafe ref name" >&2; exit 64 ;;
esac
case "$SRC" in
  ""|"/"|"."|"..") echo "fetch_spinel: invalid src path" >&2; exit 64 ;;
esac
if [ -e "$SRC" ] || [ -L "$SRC" ]; then
  echo "fetch_spinel: src path already exists: $SRC" >&2
  exit 64
fi
mkdir -p "$LOG_DIR" "$(dirname "$DEPS_JSON")" "$(dirname "$SOURCE_JSON")"
SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$SCRIPT_DIR/run_lib.sh"

STARTED_AT=$(utc_now)
git init -q "$SRC"
git -C "$SRC" remote add origin "$REPOSITORY"
git -C "$SRC" config advice.detachedHead false

if ! run_bounded "$LOG_DIR/git-fetch.log" "$TIMEOUT_SECONDS" \
  git -C "$SRC" fetch --depth 1 origin "$SHA"; then
  echo "fetch_spinel: git fetch failed for $SHA" >&2
  exit 70
fi
FETCHED=$(git -C "$SRC" rev-parse FETCH_HEAD)
if [ "$FETCHED" != "$SHA" ]; then
  echo "fetch_spinel: FETCH_HEAD $FETCHED does not equal resolved SHA $SHA" >&2
  exit 70
fi
git -C "$SRC" checkout -q --detach "$SHA"
HEAD_SHA=$(git -C "$SRC" rev-parse HEAD)
TREE_SHA=$(git -C "$SRC" rev-parse 'HEAD^{tree}')
if [ "$HEAD_SHA" != "$SHA" ]; then
  echo "fetch_spinel: checked out HEAD $HEAD_SHA does not equal resolved SHA $SHA" >&2
  exit 70
fi
case "$TREE_SHA" in
  *[!0-9a-f]*|"") echo "fetch_spinel: invalid tree SHA $TREE_SHA" >&2; exit 70 ;;
esac
if [ "${#TREE_SHA}" -ne 40 ]; then
  echo "fetch_spinel: invalid tree SHA length" >&2
  exit 70
fi

if ! (cd "$SRC" && run_bounded "$LOG_DIR/make-deps.log" "$TIMEOUT_SECONDS" make deps); then
  echo "fetch_spinel: make deps failed for $SHA" >&2
  exit 71
fi

PRISM_VERSION=$(makefile_version "$SRC/Makefile" PRISM_VERSION)
RBS_VERSION=$(makefile_version "$SRC/Makefile" RBS_VERSION)
PRISM_TREE_SHA=$(file_tree_sha256 "$SRC/vendor/prism")
RBS_TREE_SHA=$(file_tree_sha256 "$SRC/vendor/rbs")
MAKEFILE_SHA=$(sha256_file "$SRC/Makefile")
COMMON_MK_SHA=$(sha256_file "$SRC/common.mk")
FINISHED_AT=$(utc_now)

python3 - "$SOURCE_JSON" "$SHA" "$TREE_SHA" "$REF_NAME" "$REPOSITORY" "$STARTED_AT" "$FINISHED_AT" <<'PY'
import json
import sys

out, sha, tree, ref_name, repo, started, finished = sys.argv[1:8]
doc = {
    "schema": "dan.spinel-source/v1",
    "repository": repo,
    "ref_name": ref_name,
    "commit": sha,
    "tree_sha": tree,
    "started_at": started,
    "finished_at": finished,
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY

python3 - "$DEPS_JSON" "$PRISM_VERSION" "$PRISM_TREE_SHA" "$RBS_VERSION" "$RBS_TREE_SHA" \
  "$MAKEFILE_SHA" "$COMMON_MK_SHA" "$FINISHED_AT" <<'PY'
import json
import sys

(out, prism_version, prism_tree, rbs_version, rbs_tree,
 makefile_sha, common_mk_sha, finished) = sys.argv[1:9]
doc = {
    "schema": "dan.spinel-deps/v1",
    "recorded_at": finished,
    "make_deps": "PASS",
    "dependencies": {
        "prism": {
            "version": prism_version or None,
            "vendor_tree_sha256": prism_tree or None,
        },
        "rbs": {
            "version": rbs_version or None,
            "vendor_tree_sha256": rbs_tree or None,
        },
        "spinel_makefile_sha256": makefile_sha,
        "spinel_common_mk_sha256": common_mk_sha,
    },
}
with open(out, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True, indent=2) + "\n")
PY

echo "FETCHED $SHA tree=$TREE_SHA prism=$PRISM_VERSION rbs=$RBS_VERSION"
