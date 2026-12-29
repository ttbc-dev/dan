#!/usr/bin/env bash
# Shared bounded-command helpers for experiments/spinel-upstream scripts.

utc_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

sha256_file() {
  local file=$1
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  else
    shasum -a 256 "$file" | awk '{print $1}'
  fi
}

# run_bounded LOG TIMEOUT_SECONDS COMMAND [ARGS...]
# Appends command stdout/stderr to LOG, enforces a wall timeout, returns the
# command status (124 on timeout).
run_bounded() {
  local log=$1 timeout=$2
  shift 2
  {
    printf '+'
    for arg in "$@"; do
      printf ' %s' "$arg"
    done
    printf '\n'
  } >> "$log"
  python3 - "$timeout" "$log" "$@" <<'PY'
import subprocess
import sys

timeout = float(sys.argv[1])
log_path = sys.argv[2]
argv = sys.argv[3:]
try:
    with open(log_path, "ab") as log:
        proc = subprocess.run(argv, stdout=log, stderr=subprocess.STDOUT, timeout=timeout)
    sys.exit(proc.returncode)
except subprocess.TimeoutExpired:
    with open(log_path, "ab") as log:
        log.write(("\nTIMEOUT after %ss: %s\n" % (timeout, " ".join(argv))).encode())
    sys.exit(124)
except FileNotFoundError as exc:
    with open(log_path, "ab") as log:
        log.write(("\nCOMMAND NOT FOUND: %s\n" % exc).encode())
    sys.exit(127)
PY
}

ensure_not_exists() {
  local label=$1 path=$2
  if [ -e "$path" ] || [ -L "$path" ]; then
    echo "$label already exists: $path" >&2
    return 1
  fi
}

file_tree_sha256() {
  local dir=$1
  python3 - "$dir" <<'PY'
import hashlib
import os
import sys

root = sys.argv[1]
if not os.path.isdir(root):
    print("")
    raise SystemExit(0)
h = hashlib.sha256()
for base, dirs, names in os.walk(root):
    dirs.sort()
    names.sort()
    for name in names:
        full = os.path.join(base, name)
        if not os.path.isfile(full) or os.path.islink(full):
            continue
        rel = os.path.relpath(full, root).replace(os.sep, "/")
        h.update(rel.encode("utf-8") + b"\0")
        with open(full, "rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                h.update(chunk)
        h.update(b"\0")
print(h.hexdigest())
PY
}

makefile_version() {
  local makefile=$1 variable=$2
  sed -n "s/^${variable} *?= *\\([^[:space:]]*\\).*/\\1/p" "$makefile" | head -n 1
}
