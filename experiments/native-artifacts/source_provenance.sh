#!/usr/bin/env bash
# source_provenance.sh — record the exact source tree compiled/tested.
#
# Sourced by build_artifacts.sh and run_matrix.sh:
#   . "$REPO/experiments/native-artifacts/source_provenance.sh"
#   write_source_provenance "$REPO" "$OUTDIR"
#
# Writes:
#   OUTDIR/source-manifest.txt     sorted "<sha256>  <relative path>" inputs
#   OUTDIR/source-manifest.sha256  SHA256 of source-manifest.txt
#   OUTDIR/source-commit.txt       git HEAD (SOURCE_COMMIT override allowed
#                                  for a synced checkout without .git)
#   OUTDIR/source-dirty.txt        1 if tracked files were modified, else 0
#                                  (SOURCE_DIRTY override allowed for a synced
#                                  checkout without .git)

source_manifest_paths() {
  local repo=$1
  (
    cd "$repo" || exit 1
    {
      find lib -type f -name '*.rb'
      find exe -type f
      find schemas -type f -name '*.json'
      find test/fixtures -type f
      find experiments/native-artifacts -maxdepth 1 -type f \
        \( -name '*.sh' -o -name '*.rb' \)
      printf '%s\n' docs/dan.config.example.yaml toolchain.json
    } | LC_ALL=C sort
  )
}

source_sha256_file() {
  local file=$1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  else
    shasum -a 256 "$file" | awk '{print $1}'
  fi
}

write_source_provenance() {
  local repo=$1 out=$2
  mkdir -p "$out"
  (
    cd "$repo" || exit 1
    while IFS= read -r rel; do
      [ -f "$rel" ] || { echo "missing source input: $rel" >&2; exit 1; }
      if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$rel"
      else
        shasum -a 256 "$rel"
      fi
    done < <(source_manifest_paths "$repo")
  ) > "$out/source-manifest.txt" || return 1
  source_sha256_file "$out/source-manifest.txt" > "$out/source-manifest.sha256"

  local commit dirty
  if [ -n "${SOURCE_COMMIT:-}" ]; then
    commit=$SOURCE_COMMIT
  else
    commit=$(git -C "$repo" rev-parse HEAD 2>/dev/null || echo unknown)
  fi
  if [ -n "${SOURCE_DIRTY:-}" ]; then
    dirty=$SOURCE_DIRTY
  elif git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if [ -n "$(git -C "$repo" status --porcelain --untracked-files=all 2>/dev/null)" ]; then
      dirty=1
    else
      dirty=0
    fi
  else
    dirty=unknown
  fi
  printf '%s\n' "$commit" > "$out/source-commit.txt"
  printf '%s\n' "$dirty" > "$out/source-dirty.txt"
}
