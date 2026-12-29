#!/usr/bin/env python3
"""Deterministic control helpers for Dan's upstream Spinel compatibility lanes.

The workflow treats moving upstream source as untrusted. This script only
reads GitHub metadata (GET), evaluates stable-release evidence tuples, classes
failures, and bounds/sanitizes log evidence. It never writes to the tracker or
repository and never resolves a failed upstream discovery to the committed
Spinel pin.

Commands:
  validate-ref   validate workflow_dispatch ref/tag/SHA inputs
  resolve        resolve upstream master/stable/manual ref to one full SHA
  dedup          evaluate stable evidence tuples (skip current / verify stale)
  classify       classify a failed lane stage without echoing raw logs
  sanitize-log   bound and redact log bytes for evidence artifacts
  render-outcome render one markdown summary from an outcome JSON file
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
TAG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]{0,127}$")
DAN_REF_RE = re.compile(r"^(?:[0-9a-f]{40}|v?[0-9][0-9A-Za-z._+-]{0,127})$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
SAFE_TAGLIKE_RE = re.compile(r"^(?:unreleased|[0-9]{4}\.[0-9]{2}\.[0-9]{2}(?:\.[0-9]+)?(?:\+[0-9]+)?)$")
SPINEL_VERSION_RE = re.compile(
    r"^spinel ([0-9A-Za-z.+_-]+) \(([0-9a-f]{7,40})\)(?: \[[^\]]*\])?$"
)

DEFAULT_STATE = "docs/pins/upstream-compatibility.json"
STATE_SCHEMA = "dan.upstream-compatibility-state/v1"
DISCOVERY_SCHEMA = "dan.upstream-compatibility-discovery/v1"
DEDUP_SCHEMA = "dan.upstream-compatibility-dedup/v1"


class UsageError(Exception):
    pass


class DiscoveryError(Exception):
    pass


def utc_now_str(now_arg: str | None) -> str:
    if now_arg:
        parse_utc(now_arg)
        return normalize_utc(now_arg)
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_utc(value: str) -> dt.datetime:
    if not isinstance(value, str) or not value.strip():
        raise ValueError("empty timestamp")
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    parsed = dt.datetime.fromisoformat(text)
    if parsed.tzinfo is None:
        raise ValueError("timestamp must carry timezone")
    return parsed.astimezone(dt.timezone.utc)


def normalize_utc(value: str) -> str:
    return parse_utc(value).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")


def validate_tag(value: str, label: str = "tag") -> str:
    if not isinstance(value, str) or not TAG_RE.match(value):
        raise UsageError(f"invalid {label}: must match {TAG_RE.pattern}")
    if ".." in value or value in {"main", "master", "HEAD"}:
        raise UsageError(f"invalid {label}: floating/unsafe ref rejected")
    return value


def validate_sha(value: str, label: str = "sha") -> str:
    if not isinstance(value, str) or not SHA_RE.match(value):
        raise UsageError(f"invalid {label}: expected 40 lowercase hex characters")
    return value


def validate_dan_ref(value: str) -> str:
    if not isinstance(value, str) or not DAN_REF_RE.match(value):
        raise UsageError("invalid dan_ref: expected full 40-hex commit or release tag")
    if ".." in value or value in {"main", "master", "HEAD"}:
        raise UsageError("invalid dan_ref: floating/unsafe ref rejected")
    return value


def validate_upstream_ref(value: str) -> str:
    if SHA_RE.match(value):
        return value
    return validate_tag(value, "upstream_ref")


class GitHubClient:
    def __init__(self, repository: str, api_base: str, fixture: str | None, token: str | None, timeout: float = 30.0):
        if not REPO_RE.match(repository):
            raise UsageError("invalid repository")
        self.repository = repository
        self.api_base = api_base.rstrip("/")
        self.fixture = fixture
        self.token = token or ""
        self.timeout = timeout
        self._fixture_doc = None
        if fixture:
            with open(fixture, "r", encoding="utf-8") as fh:
                self._fixture_doc = json.load(fh)
            if not isinstance(self._fixture_doc, dict):
                raise UsageError("fixture must be a JSON object keyed by API path")

    def get(self, path: str):
        key = path.lstrip("/")
        if self._fixture_doc is not None:
            if key not in self._fixture_doc:
                raise DiscoveryError(f"fixture_missing:{key}")
            spec = self._fixture_doc[key]
            if isinstance(spec, dict) and "__error__" in spec:
                raise DiscoveryError(f"network_error:{str(spec['__error__'])[:80]}")
            if isinstance(spec, dict) and ("status" in spec or "body" in spec):
                status = int(spec.get("status", 200))
                if status != 200:
                    raise DiscoveryError(f"github_api_http_{status}")
                body = spec.get("body")
            else:
                body = spec
            if not isinstance(body, (dict, list)):
                raise DiscoveryError("invalid_api_response")
            return body

        url = f"{self.api_base}/repos/{self.repository}/{key}"
        headers = {
            "Accept": "application/vnd.github+json",
            "User-Agent": "dan-upstream-compatibility/1",
            "X-GitHub-Api-Version": "2022-11-28",
        }
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        last_error = None
        for attempt in range(2):
            request = urllib.request.Request(url, headers=headers, method="GET")
            try:
                with urllib.request.urlopen(request, timeout=self.timeout) as response:
                    raw = response.read(4 * 1024 * 1024 + 1)
                    if len(raw) > 4 * 1024 * 1024:
                        raise DiscoveryError("api_response_too_large")
                    body = json.loads(raw.decode("utf-8"))
                    if not isinstance(body, (dict, list)):
                        raise DiscoveryError("invalid_api_response")
                    return body
            except urllib.error.HTTPError as exc:
                last_error = f"github_api_http_{exc.code}"
                if exc.code >= 500 and attempt == 0:
                    time.sleep(1)
                    continue
                raise DiscoveryError(last_error) from None
            except DiscoveryError:
                raise
            except Exception as exc:  # network/JSON/timeout; keep class only, no token
                last_error = f"network_error:{type(exc).__name__}"
                if attempt == 0:
                    time.sleep(1)
                    continue
                raise DiscoveryError(last_error) from None
        raise DiscoveryError(last_error or "network_error")


def resolve_upstream(args) -> dict:
    track = args.track
    if track not in {"master", "stable"}:
        raise UsageError("track must be master or stable")
    now = utc_now_str(args.now)
    token = os.environ.get(args.token_env, "") if args.token_env else ""
    client = GitHubClient(args.repository, args.api_base_url, args.fixture, token)

    upstream_ref = args.upstream_ref or ""
    upstream_tag = None
    published_at = None
    requested_ref = None
    if upstream_ref:
        ref = validate_upstream_ref(upstream_ref)
        requested_ref = ref
        if SHA_RE.match(ref):
            body = client.get(f"commits/{ref}")
            if not isinstance(body, dict) or not SHA_RE.match(str(body.get("sha", ""))):
                raise DiscoveryError("invalid_commit_response")
            sha = body["sha"]
            if sha != ref:
                raise DiscoveryError("commit_sha_mismatch")
            source_kind = "manual-sha"
        else:
            upstream_tag = ref
            body = client.get(f"commits/{urllib.parse.quote(ref, safe='')}")
            if not isinstance(body, dict) or not SHA_RE.match(str(body.get("sha", ""))):
                raise DiscoveryError("invalid_commit_response")
            sha = body["sha"]
            source_kind = "manual-tag"
    elif track == "master":
        body = client.get("commits/master")
        if not isinstance(body, dict) or not SHA_RE.match(str(body.get("sha", ""))):
            raise DiscoveryError("invalid_master_response")
        sha = body["sha"]
        source_kind = "master"
    else:
        release = client.get("releases/latest")
        if not isinstance(release, dict):
            raise DiscoveryError("invalid_release_response")
        if release.get("draft") is not False or release.get("prerelease") is not False:
            raise DiscoveryError("release_is_draft_or_prerelease")
        tag = release.get("tag_name")
        try:
            upstream_tag = validate_tag(tag, "release tag")
        except UsageError as exc:
            raise DiscoveryError(f"invalid_release_tag:{exc}") from None
        published_at = release.get("published_at")
        if published_at is not None and not isinstance(published_at, str):
            raise DiscoveryError("invalid_release_timestamp")
        body = client.get(f"commits/{urllib.parse.quote(upstream_tag, safe='')}")
        if not isinstance(body, dict) or not SHA_RE.match(str(body.get("sha", ""))):
            raise DiscoveryError("invalid_commit_response")
        sha = body["sha"]
        source_kind = "stable-release"

    return {
        "schema": DISCOVERY_SCHEMA,
        "track": track,
        "repository": args.repository,
        "source_kind": source_kind,
        "requested_ref": requested_ref,
        "upstream_sha": sha,
        "upstream_tag": upstream_tag,
        "release_published_at": published_at,
        "resolved_at": now,
        "fallback_to_committed_pin": False,
    }


def dependency_tuple(toolchain_sha: str, ruby_matrix: list[str], oracle: str) -> str:
    return "toolchain_sha256={};ruby_matrix={};oracle={}".format(
        toolchain_sha, ",".join(ruby_matrix), oracle
    )


def build_tuple(args, target: str) -> dict:
    return {
        "upstream_sha": args.upstream_sha,
        "dan_commit": args.dan_commit,
        "dan_tree": args.dan_tree,
        "target": target,
        "toolchain_sha256": args.toolchain_sha,
        "ruby_matrix": sorted(args.ruby_matrix),
        "oracle": args.oracle,
        "dependency_tuple": dependency_tuple(args.toolchain_sha, sorted(args.ruby_matrix), args.oracle),
    }


def normalize_tuple(tuple_doc: dict) -> dict | None:
    if not isinstance(tuple_doc, dict):
        return None
    required = {
        "upstream_sha", "dan_commit", "dan_tree", "target",
        "toolchain_sha256", "ruby_matrix", "oracle",
    }
    if not required.issubset(tuple_doc.keys()):
        return None
    matrix = tuple_doc.get("ruby_matrix")
    if not isinstance(matrix, list) or not all(isinstance(v, str) for v in matrix):
        return None
    normalized = {key: tuple_doc[key] for key in required}
    normalized["ruby_matrix"] = sorted(matrix)
    normalized["dependency_tuple"] = dependency_tuple(
        normalized["toolchain_sha256"], normalized["ruby_matrix"], normalized["oracle"]
    )
    return normalized


def load_state_entries(path: str) -> tuple[list, str | None]:
    if not path or not os.path.isfile(path):
        return [], "state_missing"
    try:
        with open(path, "r", encoding="utf-8") as fh:
            doc = json.load(fh)
        if not isinstance(doc, dict) or doc.get("schema") != STATE_SCHEMA:
            return [], "state_schema_invalid"
        entries = doc.get("evidence", [])
        if not isinstance(entries, list):
            return [], "state_evidence_invalid"
        return entries, None
    except Exception:
        return [], "state_unreadable"


def dedup_target(args, entries: list, target: str, now_dt: dt.datetime) -> dict:
    if args.track != "stable":
        return {
            "action": "verify",
            "state": "not-applicable",
            "display_state": "VERIFY",
            "reason": "stable-only dedup; master lane always verifies",
            "counts_as_new_pass": False,
            "last_verified_at": None,
            "last_verified_sha": None,
            "last_verified_upstream_tag": None,
            "last_verified_run_url": None,
        }
    if args.force:
        return {
            "action": "verify",
            "state": "forced",
            "display_state": "FORCED-RERUN",
            "reason": "explicit forced rerun requested",
            "counts_as_new_pass": False,
            "last_verified_at": None,
            "last_verified_sha": None,
            "last_verified_upstream_tag": None,
            "last_verified_run_url": None,
        }
    if args.manual_ref:
        return {
            "action": "verify",
            "state": "manual",
            "display_state": "VERIFY-MANUAL",
            "reason": "explicitly selected upstream ref is always verified",
            "counts_as_new_pass": False,
            "last_verified_at": None,
            "last_verified_sha": None,
            "last_verified_upstream_tag": None,
            "last_verified_run_url": None,
        }

    wanted = build_tuple(args, target)
    matches = []
    for index, entry in enumerate(entries):
        if not isinstance(entry, dict):
            continue
        candidate = normalize_tuple(entry.get("tuple"))
        if candidate != wanted:
            continue
        verified_at = entry.get("verified_at")
        try:
            at = parse_utc(verified_at)
        except Exception:
            continue
        matches.append((at, index, entry))
    if not matches:
        state_reason = args.state_note or "no evidence for exact tuple"
        return {
            "action": "verify",
            "state": "missing",
            "display_state": "VERIFY-NO-EVIDENCE",
            "reason": state_reason,
            "counts_as_new_pass": False,
            "last_verified_at": None,
            "last_verified_sha": None,
            "last_verified_upstream_tag": None,
            "last_verified_run_url": None,
        }
    matches.sort(key=lambda item: (item[0], item[1]))
    latest_at, _, latest = matches[-1]
    pass_matches = [item for item in matches if item[2].get("result") == "PASS"]
    last_pass = pass_matches[-1] if pass_matches else None
    last_info = {
        "last_verified_at": normalize_utc(last_pass[2].get("verified_at")) if last_pass else None,
        "last_verified_sha": wanted["upstream_sha"] if last_pass else None,
        "last_verified_upstream_tag": (
            last_pass[2].get("tuple", {}).get("upstream_tag")
            if last_pass and isinstance(last_pass[2].get("tuple"), dict) else None
        ),
        "last_verified_run_url": last_pass[2].get("run_url") if last_pass else None,
    }
    if latest.get("result") != "PASS":
        return {
            "action": "verify",
            "state": "last_failed",
            "display_state": "VERIFY-LAST-ATTEMPT-FAILED",
            "reason": "latest evidence for exact tuple is not PASS",
            "counts_as_new_pass": False,
            "last_attempt_at": normalize_utc(latest.get("verified_at")),
            "last_attempt_result": latest.get("result"),
            **last_info,
        }
    age_seconds = (now_dt - latest_at).total_seconds()
    max_age = args.max_age_days * 86400
    if age_seconds < 0:
        return {
            "action": "verify",
            "state": "future_timestamp",
            "display_state": "VERIFY-INVALID-EVIDENCE-TIME",
            "reason": "evidence timestamp is in the future",
            "counts_as_new_pass": False,
            **last_info,
        }
    if age_seconds > max_age:
        return {
            "action": "verify",
            "state": "stale",
            "display_state": "VERIFY-STALE",
            "reason": "last PASS evidence is older than %d days" % args.max_age_days,
            "counts_as_new_pass": False,
            **last_info,
        }
    return {
        "action": "skip",
        "state": "current",
        "display_state": "SKIPPED-CURRENT-EVIDENCE",
        "reason": "exact tuple already has fresh PASS evidence; skipped is not a new PASS",
        "counts_as_new_pass": False,
        **last_info,
    }


def dedup(args) -> dict:
    now = utc_now_str(args.now)
    now_dt = parse_utc(now)
    entries, state_note = load_state_entries(args.state)
    args.state_note = state_note
    if args.max_age_days <= 0:
        raise UsageError("max_age_days must be positive")
    validate_sha(args.upstream_sha, "upstream_sha")
    validate_sha(args.dan_commit, "dan_commit")
    validate_sha(args.dan_tree, "dan_tree")
    if not re.fullmatch(r"[0-9a-f]{64}", args.toolchain_sha):
        raise UsageError("invalid toolchain_sha: expected 64 lowercase hex characters")
    matrix = [v for v in args.ruby_matrix.split(",") if v]
    if not matrix:
        raise UsageError("ruby_matrix must be non-empty")
    for version in matrix:
        if not re.match(r"^[0-9]+\.[0-9]+\.[0-9]+$", version):
            raise UsageError("invalid ruby version in matrix: " + version)
    args.ruby_matrix = matrix
    targets = [v for v in args.targets.split(",") if v]
    allowed = {"macos-arm64", "linux-x86_64"}
    if not targets or any(t not in allowed for t in targets):
        raise UsageError("invalid targets")
    result = {
        "schema": DEDUP_SCHEMA,
        "track": args.track,
        "generated_at": now,
        "max_age_days": args.max_age_days,
        "forced": bool(args.force),
        "manual_ref": bool(args.manual_ref),
        "upstream_sha": args.upstream_sha,
        "state_file": args.state,
        "state_note": state_note,
        "targets": {},
    }
    for target in targets:
        result["targets"][target] = dedup_target(args, entries, target, now_dt)
    return result


NETWORK_PATTERNS = [
    "could not resolve host", "temporary failure in name resolution", "network is unreachable",
    "connection reset", "connection timed out", "operation timed out", "timeout after",
    "timeoutexpired", "curl:", "ssl connect error", "rpc failed", "fetch-pack",
    "unable to access", "could not read from remote repository", "the remote end hung up",
    "early eof", "failed to connect", "connection refused", "gnutls_handshake",
    "ssl_connect", "rate limit", "secondary rate limit", "http 429", "http 502",
    "http 503", "http 504", "temporary failure", "econnreset", "etimedout",
    "no space left", "enospc", "resource temporarily unavailable", "killed",
    "runner.*shutting down", "apt-get", "unable to locate package", "failed to fetch",
    "brew:",
]
INFRA_MARKERS = ["architecture mismatch", "unsupported runner", "unexpected runner", "runner architecture"]
TIMEOUT_MARKERS = ["timeout", "timed out", "deadline exceeded"]


def read_log_bounded(path: str | None, limit: int = 512 * 1024) -> str:
    if not path or not os.path.isfile(path):
        return ""
    try:
        with open(path, "rb") as fh:
            data = fh.read(limit)
    except Exception:
        return ""
    text = data.decode("utf-8", "replace")
    return "".join(ch for ch in text if ch in "\n\t" or ord(ch) >= 32)


def classify_failure(args) -> dict:
    stage = args.stage
    log = read_log_bounded(args.log).lower()
    network = any(re.search(pattern, log) for pattern in NETWORK_PATTERNS)
    timed_out = bool(args.timed_out) or args.exit_code in {124, 137}
    infra = any(marker in log for marker in INFRA_MARKERS)
    result = {
        "schema": "dan.upstream-compatibility-failure/v1",
        "stage": stage,
        "exit_code": args.exit_code,
        "class": "dan-or-tooling-defect",
        "cause": "unknown",
        "pinned_baseline_required": True,
        "automatic_upstream_comment": False,
        "upstream_reporting": "manual-after-pinned-baseline-confirmation",
        "summary": "",
    }
    if stage in {"discovery", "prepare", "validate"}:
        result["class"] = "upstream-discovery-failure" if not (timed_out or network) else "runner-capacity-network-timeout"
        result["cause"] = "timeout-or-network" if (timed_out or network) else "upstream-discovery-failed"
        result["pinned_baseline_required"] = False
        result["summary"] = "Upstream discovery/setup failed; no fallback to the committed pin was attempted."
    elif stage in {"setup", "runner"}:
        result["class"] = "runner-capacity-network-timeout"
        result["cause"] = "runner-architecture-check" if infra else ("timeout-or-network" if (timed_out or network) else "runner-setup-failure")
        result["pinned_baseline_required"] = False
        result["summary"] = "Runner environment, dependency provisioning, capacity, or network failure."
    elif stage == "build-spinel":
        if timed_out or network:
            result["class"] = "runner-capacity-network-timeout"
            result["cause"] = "timeout-or-network"
            result["pinned_baseline_required"] = False
            result["summary"] = "Building the upstream compiler failed in a network/capacity/timeout path."
        else:
            result["class"] = "upstream-compiler-or-dependency-regression"
            result["cause"] = "upstream-source-build-failure"
            result["summary"] = "Upstream Spinel source failed to build; confirm with pinned baseline and bisect."
    elif stage == "build-dan":
        if timed_out and not log:
            result["class"] = "runner-capacity-network-timeout"
            result["cause"] = "timeout"
            result["pinned_baseline_required"] = False
            result["summary"] = "Dan native build timed out at the runner boundary."
        else:
            result["class"] = "upstream-compiler-or-dependency-regression"
            result["cause"] = "dan-native-compile-failure"
            result["summary"] = "Dan failed to compile with the resolved upstream Spinel compiler."
    elif stage == "run-cruby":
        if timed_out:
            result["class"] = "runner-capacity-network-timeout"
            result["cause"] = "timeout"
            result["pinned_baseline_required"] = False
            result["summary"] = "CRuby contract leg timed out."
        else:
            result["class"] = "dan-or-tooling-defect"
            result["cause"] = "cruby-contract-or-oracle-failure"
            result["summary"] = "CRuby oracle/contract leg failed; inspect Dan or fixture/tooling defect."
    elif stage in {"run-native", "compare", "run-quickstart"}:
        result["class"] = "upstream-compiler-or-dependency-regression"
        result["cause"] = "native-runtime-or-parity-failure" if not timed_out else "native-execution-timeout"
        result["summary"] = "Native artifact execution or CRuby/native parity failed; confirm against pinned baseline."
    elif stage == "mcp-cruby" or stage.startswith("mcp-cruby-"):
        if timed_out or network:
            result["class"] = "runner-capacity-network-timeout"
            result["cause"] = "timeout-or-network"
            result["pinned_baseline_required"] = False
            result["summary"] = "Optional MCP CRuby surface failed in network/capacity/timeout path."
        else:
            result["class"] = "dan-or-tooling-defect"
            result["cause"] = "optional-mcp-cruby-contract-failure"
            result["summary"] = "Optional MCP CRuby stdio contract failed against the committed ruby-mcp pin."
    elif stage == "optional-mcp":
        if timed_out or network:
            result["class"] = "runner-capacity-network-timeout"
            result["cause"] = "timeout-or-network"
            result["pinned_baseline_required"] = False
            result["summary"] = "Optional MCP fetch/setup failed in network/capacity/timeout path."
        else:
            result["class"] = "dan-or-tooling-defect"
            result["cause"] = "optional-mcp-tooling-failure"
            result["summary"] = "Optional MCP surface setup or contract failed."
    return result


def sanitize_text(text: str, secrets: list[str]) -> str:
    cleaned = text.replace("\r\n", "\n").replace("\r", "\n")
    cleaned = "".join(ch for ch in cleaned if ch in "\n\t" or (32 <= ord(ch) < 127) or ord(ch) >= 160)
    for secret in secrets:
        if secret and len(secret) >= 6:
            cleaned = cleaned.replace(secret, "[REDACTED]")
    patterns = [
        (re.compile(r"(?i)(authorization:\s*(?:bearer|token)\s+)[^\s]+"), r"\1[REDACTED]"),
        (re.compile(r"https?://[^/\s:@]+:[^@\s]+@"), "https://[REDACTED]@"),
        (re.compile(r"\bgh[pousr]_[A-Za-z0-9_]{8,}\b"), "[REDACTED]"),
        (re.compile(r"\bgithub_pat_[A-Za-z0-9_]{8,}\b"), "[REDACTED]"),
        (re.compile(r"(?i)([?&](?:token|access_token|api_key|signature|secret)=)[^&\s]+"), r"\1[REDACTED]"),
    ]
    for pattern, replacement in patterns:
        cleaned = pattern.sub(replacement, cleaned)
    return cleaned


def sanitize_log_file(input_path: str, max_bytes: int, secrets: list[str]) -> str:
    with open(input_path, "rb") as fh:
        raw = fh.read(4 * 1024 * 1024 + 1)
    if len(raw) > 4 * 1024 * 1024:
        raw = raw[:4 * 1024 * 1024]
    text = sanitize_text(raw.decode("utf-8", "replace"), secrets)
    data = text.encode("utf-8")
    if len(data) <= max_bytes:
        return text
    marker = "\n...[truncated {} bytes]...\n"
    # Reserve enough room for the marker and split remaining bytes head/tail.
    reserved = len(marker.format(len(data))) + 16
    budget = max(0, max_bytes - reserved)
    head_budget = budget // 2
    tail_budget = budget - head_budget
    head = data[:head_budget].decode("utf-8", "ignore")
    tail = data[-tail_budget:].decode("utf-8", "ignore") if tail_budget else ""
    truncated = len(data) - len(head.encode("utf-8")) - len(tail.encode("utf-8"))
    out = head + marker.format(truncated) + tail
    return out.encode("utf-8")[:max_bytes].decode("utf-8", "ignore")


def collect_dir(src: str, dest: str, max_total: int, max_file: int, secrets: list[str]) -> int:
    os.makedirs(dest, exist_ok=True)
    total = 0
    copied = 0
    for base, dirs, names in os.walk(src):
        dirs.sort()
        names.sort()
        rel_dir = os.path.relpath(base, src)
        for name in names:
            full = os.path.join(base, name)
            if os.path.islink(full) or not os.path.isfile(full):
                continue
            rel = name if rel_dir == "." else os.path.join(rel_dir, name)
            try:
                size = os.path.getsize(full)
            except OSError:
                continue
            if size > max_file:
                continue
            if total + size > max_total:
                continue
            try:
                with open(full, "rb") as fh:
                    raw = fh.read(max_file + 1)
            except OSError:
                continue
            if b"\x00" in raw:
                continue
            text = sanitize_text(raw.decode("utf-8", "replace"), secrets)
            out = os.path.join(dest, rel)
            os.makedirs(os.path.dirname(out), exist_ok=True)
            data = text.encode("utf-8")
            if len(data) > max_file:
                data = data[:max_file].decode("utf-8", "ignore").encode("utf-8")
            with open(out, "wb") as fh:
                fh.write(data)
            total += len(data)
            copied += 1
    return copied


def collect_secrets(names: list[str]) -> list[str]:
    values = []
    for name in names:
        value = os.environ.get(name, "")
        if value and len(value) >= 6:
            values.append(value)
    return values


def write_outcome(args) -> dict:
    def load_optional(path):
        if not path:
            return None
        try:
            with open(path, "r", encoding="utf-8") as fh:
                return json.load(fh)
        except Exception:
            return None

    result = args.result
    if result not in {"PASS", "FAIL", "SKIPPED"}:
        raise UsageError("invalid outcome result")
    if result == "PASS" and not args.counts_as_new_pass:
        raise UsageError("PASS outcome requires explicit --counts-as-new-pass")
    doc = {
        "schema": "dan.upstream-compat-outcome/v1",
        "track": args.track,
        "target": args.target,
        "result": result,
        "status_label": args.status_label or result,
        "counts_as_new_pass": bool(args.counts_as_new_pass) and result == "PASS",
        "upstream_sha": args.upstream_sha,
        "upstream_tag": args.upstream_tag or None,
        "dan_commit": args.dan_commit,
        "dan_tree": args.dan_tree,
        "compiler_sha": args.compiler_sha or None,
        "compiler_version": args.compiler_version or None,
        "os_arch": args.os_arch or None,
        "ruby_matrix": [v for v in (args.ruby_matrix or "").split(",") if v],
        "oracle": args.oracle or None,
        "started_at": args.started_at or None,
        "finished_at": args.finished_at or utc_now_str(None),
        "run_url": args.run_url or None,
        "native_mcp": "NOT RUN",
        "note": args.note or None,
        "last_verified_at": args.last_verified_at or None,
        "last_verified_sha": args.last_verified_sha or None,
        "failure_class": None,
        "failure_cause": None,
        "failure_summary": None,
        "failed_stage": None,
        "pinned_baseline_required": None,
    }
    metadata = load_optional(args.metadata)
    if metadata:
        doc["metadata"] = metadata
        if metadata.get("os_arch"):
            doc["os_arch"] = metadata["os_arch"]
        if metadata.get("compiler"):
            doc["compiler_sha"] = metadata["compiler"].get("sha256")
            doc["compiler_version"] = metadata["compiler"].get("version")
    discovery = load_optional(args.discovery_json)
    if discovery:
        doc["discovery"] = discovery
        doc["upstream_sha"] = discovery.get("upstream_sha", doc["upstream_sha"])
        doc["upstream_tag"] = discovery.get("upstream_tag", doc["upstream_tag"])
    dedup = load_optional(args.dedup_json)
    if dedup and isinstance(dedup.get("targets"), dict):
        target_info = dedup["targets"].get(args.target)
        if isinstance(target_info, dict):
            doc["dedup"] = target_info
            for key in ("last_verified_at", "last_verified_sha"):
                if target_info.get(key) and not doc.get(key):
                    doc[key] = target_info.get(key)
    failure = load_optional(args.failure_json)
    if failure:
        doc["failed_stage"] = failure.get("stage")
        doc["failure_class"] = failure.get("class")
        doc["failure_cause"] = failure.get("cause")
        doc["failure_summary"] = failure.get("summary")
        doc["pinned_baseline_required"] = failure.get("pinned_baseline_required")
    with open(args.output, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, sort_keys=True, indent=2)
        fh.write("\n")
    return doc


def render_outcome(path: str) -> str:
    with open(path, "r", encoding="utf-8") as fh:
        doc = json.load(fh)
    lines = [
        f"## Upstream compatibility — {doc.get('track','?')} / {doc.get('target','?')}",
        "",
        f"- **Result**: `{doc.get('result','UNKNOWN')}`"
        + (f" ({doc.get('failure_class')})" if doc.get("failure_class") else ""),
        f"- **Status label**: `{doc.get('status_label','?')}`",
        f"- **Counts as new PASS**: `{str(doc.get('counts_as_new_pass', False)).lower()}`",
        f"- **Upstream**: `{doc.get('upstream_sha','?')}`"
        + (f" tag `{doc.get('upstream_tag')}`" if doc.get("upstream_tag") else ""),
        f"- **Dan source**: `{doc.get('dan_commit','?')}` tree `{doc.get('dan_tree','?')}`",
    ]
    if doc.get("compiler_sha"):
        lines.append(
            f"- **Compiler**: `{doc.get('compiler_sha')}`"
            + (f" version `{doc.get('compiler_version')}`" if doc.get("compiler_version") else "")
        )
    lines.append(f"- **Target**: `{doc.get('target','?')}` / `{doc.get('os_arch','?')}`")
    dedup = doc.get("dedup") if isinstance(doc.get("dedup"), dict) else None
    if dedup and dedup.get("display_state"):
        lines.append(
            f"- **Dedup state**: `{dedup.get('display_state')}`"
            + (f" ({dedup.get('state')})" if dedup.get("state") else "")
        )
    if doc.get("last_verified_at"):
        lines.append(
            f"- **Last verified evidence**: `{doc.get('last_verified_at')}`"
            f" SHA `{doc.get('last_verified_sha')}`"
        )
    if doc.get("note"):
        lines.append(f"- **Note**: {doc.get('note')}")
    if doc.get("failure_summary"):
        lines.append(f"- **Failure summary**: {doc.get('failure_summary')}")
    lines.append("- **Native MCP**: `NOT RUN` (optional MCP is verified only on CRuby in a separate surface)")
    lines.append("")
    return "\n".join(lines)


def build_parser():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("validate-ref")
    p.add_argument("--kind", choices=["dan", "upstream", "spinel-sha"], required=True)
    p.add_argument("--value", required=True)

    p = sub.add_parser("resolve")
    p.add_argument("--track", choices=["master", "stable"], required=True)
    p.add_argument("--upstream-ref", default="")
    p.add_argument("--repository", default="matz/spinel")
    p.add_argument("--api-base-url", default="https://api.github.com")
    p.add_argument("--fixture", default=None)
    p.add_argument("--token-env", default="GITHUB_TOKEN")
    p.add_argument("--now", default=None)

    p = sub.add_parser("dedup")
    p.add_argument("--state", default=DEFAULT_STATE)
    p.add_argument("--track", choices=["master", "stable"], required=True)
    p.add_argument("--upstream-sha", required=True)
    p.add_argument("--dan-commit", required=True)
    p.add_argument("--dan-tree", required=True)
    p.add_argument("--toolchain-sha", required=True)
    p.add_argument("--ruby-matrix", required=True)
    p.add_argument("--oracle", required=True)
    p.add_argument("--targets", default="macos-arm64,linux-x86_64")
    p.add_argument("--max-age-days", type=int, default=14)
    p.add_argument("--now", default=None)
    p.add_argument("--force", action="store_true")
    p.add_argument("--manual-ref", action="store_true")

    p = sub.add_parser("classify")
    p.add_argument("--stage", required=True)
    p.add_argument("--exit-code", type=int, default=1)
    p.add_argument("--log", default=None)
    p.add_argument("--timed-out", action="store_true")

    p = sub.add_parser("sanitize-log")
    p.add_argument("--input", required=True)
    p.add_argument("--output", required=True)
    p.add_argument("--max-bytes", type=int, default=131072)
    p.add_argument("--secret-env", action="append", default=["GITHUB_TOKEN", "GH_TOKEN"])

    p = sub.add_parser("outcome")
    p.add_argument("--output", required=True)
    p.add_argument("--track", required=True)
    p.add_argument("--target", required=True)
    p.add_argument("--result", required=True)
    p.add_argument("--status-label", default="")
    p.add_argument("--counts-as-new-pass", action="store_true")
    p.add_argument("--upstream-sha", required=True)
    p.add_argument("--upstream-tag", default="")
    p.add_argument("--dan-commit", required=True)
    p.add_argument("--dan-tree", required=True)
    p.add_argument("--compiler-sha", default="")
    p.add_argument("--compiler-version", default="")
    p.add_argument("--os-arch", default="")
    p.add_argument("--ruby-matrix", default="")
    p.add_argument("--oracle", default="")
    p.add_argument("--started-at", default="")
    p.add_argument("--finished-at", default="")
    p.add_argument("--run-url", default="")
    p.add_argument("--note", default="")
    p.add_argument("--last-verified-at", default="")
    p.add_argument("--last-verified-sha", default="")
    p.add_argument("--metadata", default="")
    p.add_argument("--discovery-json", default="")
    p.add_argument("--dedup-json", default="")
    p.add_argument("--failure-json", default="")

    p = sub.add_parser("collect-dir")
    p.add_argument("--src", required=True)
    p.add_argument("--dest", required=True)
    p.add_argument("--max-total", type=int, default=4 * 1024 * 1024)
    p.add_argument("--max-file", type=int, default=131072)
    p.add_argument("--secret-env", action="append", default=["GITHUB_TOKEN", "GH_TOKEN"])

    p = sub.add_parser("render-outcome")
    p.add_argument("--input", required=True)
    return parser


def main(argv=None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if args.command == "validate-ref":
            if args.kind == "dan":
                value = validate_dan_ref(args.value)
            elif args.kind == "upstream":
                value = validate_upstream_ref(args.value)
            else:
                value = validate_sha(args.value, "spinel sha")
            print(value)
            return 0
        if args.command == "resolve":
            try:
                doc = resolve_upstream(args)
            except DiscoveryError as exc:
                print(f"upstream discovery failed: {exc}", file=sys.stderr)
                return 20
            print(json.dumps(doc, sort_keys=True, separators=(",", ":")))
            return 0
        if args.command == "dedup":
            doc = dedup(args)
            print(json.dumps(doc, sort_keys=True, separators=(",", ":")))
            return 0
        if args.command == "classify":
            doc = classify_failure(args)
            print(json.dumps(doc, sort_keys=True, separators=(",", ":")))
            return 0
        if args.command == "sanitize-log":
            secrets = collect_secrets(args.secret_env or [])
            text = sanitize_log_file(args.input, args.max_bytes, secrets)
            with open(args.output, "w", encoding="utf-8") as fh:
                fh.write(text)
            return 0
        if args.command == "outcome":
            doc = write_outcome(args)
            print(json.dumps(doc, sort_keys=True, separators=(",", ":")))
            return 0
        if args.command == "collect-dir":
            secrets = collect_secrets(args.secret_env or [])
            copied = collect_dir(args.src, args.dest, args.max_total, args.max_file, secrets)
            print(f"collected_files={copied}")
            return 0
        if args.command == "render-outcome":
            print(render_outcome(args.input), end="")
            return 0
        parser.error("unknown command")
        return 2
    except UsageError as exc:
        print(f"usage error: {exc}", file=sys.stderr)
        return 2
    except (OSError, ValueError) as exc:
        print(f"error: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
