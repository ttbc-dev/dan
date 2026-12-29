# experiments/spinel-upstream — issue #78 upstream compatibility

Advisory verification lane for Spinel upstream master/stable releases. The
committed pin in `toolchain.json` remains authoritative; the full operating
contract, triage and pin-promotion procedure is
[docs/upstream-compatibility.md](../../docs/upstream-compatibility.md) and the
workflow is `.github/workflows/spinel-upstream.yml`.

## Files

- `resolve.rb` — resolves upstream master/latest stable release/explicit
  upstream ref and Dan main/latest published release/explicit ref once to
  immutable full commit + tree SHAs; validates inputs; writes failed
  resolution documents with `failure_class` and `fallback_to_pinned: false`.
- `ledger.rb` — canonical tuple key + stable-release dedupe decisions
  (`PASS`, `SKIPPED_CURRENT`, `stale`, `failed`, `forced` states) and tooling
  identity hashing.
- `fetch_spinel.sh` — fetches one full upstream SHA (`git fetch --depth 1
  origin <sha>`, verifies `FETCH_HEAD`/checkout/tree) and runs `make deps`,
  recording dependency versions/vendor tree digests.
- `build_spinel.sh` — bounded `make -j1` + `make install PREFIX=...` of the
  fetched source; records compiler version and binary SHA256.
- `run_native.sh` — target orchestrator: runner OS/arch check, fetch+deps,
  tuple/dedupe, compiler build, `build_artifacts.sh --experimental-compiler`,
  `run_matrix.sh --offline --experimental-compiler`, clean-runtime quickstart,
  classification, bounded sanitized evidence.
- `run_cruby_leg.sh` — one offline CRuby parity leg (`cruby-<version>` or
  `oracle-<version>`) with surface evidence and failure classification.
- `native_quickstart.sh` — clean-runtime (`env -i`, cwd=/) quickstart checks
  and host OpenSSL/system-library record.
- `verify_mcp.sh` — optional MCP verification under CRuby against the committed
  `docs/pins/ruby-mcp.json` pin and existing stdio contract; native MCP stays
  NOT RUN.
- `verify_taisan.sh` — deterministic local Taisan selector/consumer contracts;
  live launcher/admission stays NOT RUN without `TAISAN_BIN`.
- `fetch_ledger.sh` — read-only download of bounded prior stable evidence
  artifacts (`ledger-status.json` records ok/empty/partial/unavailable).
- `classify.rb` — failure classification (compiler/runtime/dependency
  regression vs Dan/tooling defect vs runner/capacity/network/timeout vs
  discovery/invalid input).
- `sanitize.rb` — bounded (256 KiB/file) log sanitization/truncation.
- `evidence.rb` — composes native/surface evidence JSON documents.
- `summarize.rb` — renders the Markdown report with explicit states, separate
  surfaces, last known verified revisions and NOT RUN boundaries.
- `collect_legs.sh` — normalizes downloaded leg artifacts for
  `experiments/native-artifacts/compare_legs.sh`.
- `record_surface.sh` — surface evidence writer wrapper.

## Quick local use

```sh
ruby experiments/spinel-upstream/resolve.rb --track master --event workflow_dispatch \
  --dan-ref main --toolchain toolchain.json --out /tmp/resolution.json
bash experiments/spinel-upstream/run_native.sh \
  --tooling . --repo . --target linux-x86_64 --resolution /tmp/resolution.json \
  --evidence-dir /tmp/evidence --leg-dir /tmp/leg --run-id local \
  --artifact-name local-linux-x86_64 --track master --runner-label local
```

The native harness additions used by this lane are explicit and opt-in:
`experiments/native-artifacts/build_artifacts.sh --experimental-compiler` and
`experiments/native-artifacts/run_matrix.sh --offline [--experimental-compiler]`.
Without those flags the existing pinned behavior remains strict.
