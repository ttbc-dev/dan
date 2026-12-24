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
      find test -type f -name '*.rb'
      find test/fixtures -type f
      find experiments/native-artifacts -maxdepth 1 -type f \
        \( -name '*.sh' -o -name '*.rb' \)
      if [ -d .github ]; then find .github -type f; fi
      printf '%s\n' Rakefile Gemfile docs/dan.config.example.yaml toolchain.json
      ls *.gemspec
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
  if ! source_sha256_file "$out/source-manifest.txt" > "$out/source-manifest.sha256"; then
    echo "source manifest digest failed" >&2
    return 1
  fi

  local commit dirty in_git=0 measured_dirty status_out
  if git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    in_git=1
  fi
  if [ "$in_git" -eq 1 ]; then
    if ! commit=$(git -C "$repo" rev-parse HEAD 2>/dev/null); then
      echo "git HEAD lookup failed" >&2
      return 1
    fi
    if ! status_out=$(git -C "$repo" status --porcelain --untracked-files=all 2>/dev/null); then
      echo "git status failed" >&2
      return 1
    fi
    if [ -n "$status_out" ]; then measured_dirty=1; else measured_dirty=0; fi
    dirty=$measured_dirty
    if [ -n "${SOURCE_COMMIT:-}" ] && [ "$SOURCE_COMMIT" != "$commit" ]; then
      echo "SOURCE_COMMIT does not match git HEAD" >&2
      return 1
    fi
    if [ -n "${SOURCE_DIRTY:-}" ] && [ "$SOURCE_DIRTY" != "$dirty" ]; then
      echo "SOURCE_DIRTY does not match measured git state" >&2
      return 1
    fi
  else
    if [ -z "${SOURCE_COMMIT:-}" ] || [ -z "${SOURCE_DIRTY:-}" ]; then
      echo "non-git checkout requires explicit SOURCE_COMMIT and SOURCE_DIRTY" >&2
      return 1
    fi
    commit=$SOURCE_COMMIT
    dirty=$SOURCE_DIRTY
  fi
  case "$commit" in
    *[!0-9a-f]*|"") echo "invalid SOURCE_COMMIT value" >&2; return 1 ;;
  esac
  if [ "${#commit}" -ne 40 ]; then
    echo "invalid SOURCE_COMMIT length" >&2
    return 1
  fi
  case "$dirty" in
    0|1) ;;
    *) echo "invalid SOURCE_DIRTY value: $dirty" >&2; return 1 ;;
  esac
  printf '%s\n' "$commit" > "$out/source-commit.txt"
  printf '%s\n' "$dirty" > "$out/source-dirty.txt"
}
