# experiments/native-artifacts — issue #20 native release matrix

This directory contains the reproducible build and clean-runtime matrix
harness for Dan's pinned-Spinel native artifacts. It is verification tooling,
not part of the shipped library; `lib/` never depends on anything here.

## Files

- `build_artifacts.sh` — compiles `exe/dan`, `exe/dan-selector`, the GitHub
  smoke driver and the executable custom-rule fixtures with one pinned Spinel
  binary, copies `schemas/` beside the executables (the packaged artifact
  layout), and records one compile log per artifact. `--experimental-compiler`
  is the explicit opt-in override used only by the upstream compatibility
  lane; it skips the committed version/hash comparison and writes
  `experimental-compiler.json`, leaving the strict default unchanged.
- `run_matrix.sh` — executes one controlled parity leg (`cruby3413`,
  `cruby40`, `cruby41`, `oracle`, `cruby-<version>`, `oracle-<version>`,
  `native-macos-arm64`, or `native-linux-x86_64`) under the
  shared staged path `/tmp/dan-native-matrix` (locked against concurrent
  legs), capturing stdout/stderr/exit status and leg metadata (runtime
  version/hash, OS/arch, artifact hashes, dynamic-library manifest). Native
  legs use `env -i` with no Ruby on PATH and require the packaged
  `schemas/` beside the executables. `--github` requires the live read-only
  GitHub observation credential line on stdin; `--offline` is the deterministic
  no-secret lane and records `github_smoke=NOT RUN` instead of claiming a live
  PASS. `--experimental-compiler` accepts a bundle carrying
  `experimental-compiler.json` (upstream lane only). Generic
  `cruby-<version>` / `oracle-<version>` legs extend the advertised matrix.
- `compare_legs.sh` — byte-compares every `*.stdout` canonical record,
  selector response/sidecar and diagnostic fixture across recorded legs.
- `github_smoke.rb` — sanitized read-only GitHub HTTPS/TLS live observation
  driver; reads one credential line from stdin so clean-runtime runs need no
  credential environment variable, never prints the token, and reports
  schema validity/coverage/digest/token-redaction state.

## Build and run (one target)

```sh
# build pinned artifacts (macOS arm64 example; use the Linux Spinel on x86-64)
experiments/native-artifacts/build_artifacts.sh \
  --spinel "$HOME/.local/spinel-2026.11.29/bin/spinel" \
  --outdir /tmp/dan-native-macos

# one CRuby matrix / oracle leg (--github reads the token from stdin)
gh auth token | experiments/native-artifacts/run_matrix.sh \
  --leg cruby3413 --outdir /tmp/dan-matrix-out/cruby3413 \
  --ruby "$HOME/.local/share/mise/installs/ruby/3.4.13/bin/ruby" --github
gh auth token | experiments/native-artifacts/run_matrix.sh \
  --leg cruby40 --outdir /tmp/dan-matrix-out/cruby40 \
  --ruby "$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby" --github
gh auth token | experiments/native-artifacts/run_matrix.sh \
  --leg cruby41 --outdir /tmp/dan-matrix-out/cruby41 \
  --ruby "$HOME/.local/share/mise/installs/ruby/4.1.0/bin/ruby" --github
gh auth token | experiments/native-artifacts/run_matrix.sh \
  --leg oracle --outdir /tmp/dan-matrix-out/oracle \
  --ruby "$HOME/.local/share/mise/installs/ruby/4.1.0/bin/ruby" --github

# one native clean-runtime leg; --github reads the token from stdin
gh auth token | experiments/native-artifacts/run_matrix.sh \
  --leg native-macos-arm64 --outdir /tmp/dan-matrix-out/native-macos-arm64 \
  --native-dir /tmp/dan-native-macos --github

# byte parity across legs (exits non-zero on any difference)
experiments/native-artifacts/compare_legs.sh /tmp/dan-matrix-out \
  cruby3413 cruby40 cruby41 oracle native-macos-arm64 native-linux-x86_64
```

The controlled fixtures and custom-rule executables are staged at the same
absolute paths on every target so canonical record/argv-digest bytes are
directly comparable across CRuby and native binaries. The recorded release
evidence is in
[docs/results/2026-12-26-native-artifacts.md](../../docs/results/2026-12-26-native-artifacts.md)
and the machine-readable pin is
[docs/pins/native-artifacts.json](../../docs/pins/native-artifacts.json).
