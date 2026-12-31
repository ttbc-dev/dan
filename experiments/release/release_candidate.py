#!/usr/bin/env python3
"""Control helpers for Dan's manually dispatched release-candidate workflow.

The workflow builds release artifacts from an exact reviewed source commit,
verifies them, stages only the user-facing bytes and produces a byte-bound
approval package. Publication authorization must name the exact approval
digest; only then may the authorized release job create the annotated tag and
a draft GitHub Release from the already staged bytes. Final publication of the
draft remains a separate manual maintainer step.

Commands:
  validate           validate inputs, source tree, toolchain pin, refs and
                     tag/release conflicts (dry-run and release-draft)
  record-build       record build metadata for gem/native artifacts
  record-verification parse smoke/regression/parity evidence into a record
  stage              verify inputs and write exact staging + approval package
                     + bounded sanitized separate evidence
  verify-staging     re-verify staged bytes, approval package and optional
                     exact-byte authorization
  publish-draft      create/reuse annotated tag and create/resume matching
                     draft release from staged bytes (never final publish)
  verify-release     verify annotated tag, release notes, assets, checksums and
                     downloaded bytes for a draft or published release
"""

from __future__ import annotations

import argparse
import base64
import datetime as dt
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.parse
import urllib.request

SHA_RE = re.compile(r"^[0-9a-f]{40}$")
VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
REPO_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
DIGEST_RE = re.compile(r"^[0-9a-f]{64}$")
GITHUB_DIGEST_RE = re.compile(r"^sha256:([0-9a-f]{64})$")

APPROVAL_SCHEMA = "dan.release-approval-package/v1"
BUILD_SCHEMA = "dan.release-build-record/v1"
VERIFY_SCHEMA = "dan.release-verification-record/v1"
EVIDENCE_INDEX_SCHEMA = "dan.release-evidence-index/v1"
TARGETS = ("macos-arm64", "linux-x86_64")
EXPECTED_GEM_DOCS_MARKER = "docs/release-notes-v"

MAX_EVIDENCE_FILE = 256 * 1024
MAX_EVIDENCE_TOTAL = 4 * 1024 * 1024


class UsageError(Exception):
    pass


class Refusal(Exception):
    pass


def fail(message: str):
    raise Refusal(message)


def require(condition, message):
    if not condition:
        fail(message)


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def read_bytes(path: str) -> bytes:
    with open(path, "rb") as fh:
        return fh.read()


def read_json(path: str):
    with open(path, "r", encoding="utf-8") as fh:
        return json.load(fh)


def write_json(path: str, doc):
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(doc, fh, sort_keys=True, indent=2)
        fh.write("\n")


def canonical_json(doc) -> bytes:
    return json.dumps(doc, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def parse_utc(value: str) -> dt.datetime:
    require(isinstance(value, str) and bool(value.strip()), "empty timestamp")
    text = value.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    parsed = dt.datetime.fromisoformat(text)
    require(parsed.tzinfo is not None, "timestamp missing timezone: " + value)
    return parsed.astimezone(dt.timezone.utc)


def now_utc(now_arg=None) -> dt.datetime:
    if now_arg:
        return parse_utc(now_arg)
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0)


def utc_string(value: dt.datetime) -> str:
    return value.astimezone(dt.timezone.utc).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")


def git(repo: str, *args, check=True):
    proc = subprocess.run(["git", "-C", repo, *args], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True)
    if check and proc.returncode != 0:
        fail("git %s failed: %s" % (" ".join(args), proc.stderr.strip()[:400]))
    return proc


def git_bytes(repo: str, commit: str, rel: str):
    proc = subprocess.run(["git", "-C", repo, "show", "%s:%s" % (commit, rel)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if proc.returncode != 0:
        return None
    return proc.stdout


def require_clean_source(repo: str, expected_commit: str):
    repo = os.path.abspath(repo)
    top = git(repo, "rev-parse", "--show-toplevel").stdout.strip()
    require(os.path.realpath(top) == os.path.realpath(repo),
            "repository must be the checkout toplevel")
    head = git(repo, "rev-parse", "HEAD").stdout.strip()
    require(SHA_RE.match(expected_commit) is not None,
            "source_commit must be a full 40-hex commit")
    require(head == expected_commit,
            "checked-out commit %s does not match requested source_commit %s" % (head, expected_commit))
    status = git(repo, "status", "--porcelain", "--untracked-files=all").stdout
    require(status == "", "source tree is not clean:\n" + status[:400])
    tree = git(repo, "rev-parse", "HEAD^{tree}").stdout.strip()
    require(SHA_RE.match(tree) is not None, "invalid source tree id")
    return head, tree


def resolve_main_ref(repo: str) -> str:
    for ref in ("refs/remotes/origin/main", "refs/heads/main"):
        proc = git(repo, "rev-parse", "--verify", "--quiet", ref, check=False)
        if proc.returncode == 0:
            return ref
    fail("main ref is missing; cannot verify main ancestry")


def check_main_ancestry(repo: str, source_commit: str):
    main_ref = resolve_main_ref(repo)
    proc = git(repo, "merge-base", "--is-ancestor", source_commit, main_ref, check=False)
    require(proc.returncode == 0,
            "source_commit %s is not an ancestor of %s" % (source_commit, main_ref))


def repo_version(repo: str) -> str:
    path = os.path.join(repo, "lib/dan/version.rb")
    require(os.path.isfile(path), "missing lib/dan/version.rb")
    text = open(path, "r", encoding="utf-8").read()
    match = re.search(r'VERSION\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"', text)
    require(match is not None, "cannot parse Dan::VERSION from lib/dan/version.rb")
    return match.group(1)


def load_toolchain(repo: str):
    path = os.path.join(repo, "toolchain.json")
    require(os.path.isfile(path), "missing toolchain.json")
    raw = read_bytes(path)
    doc = json.loads(raw.decode("utf-8"))
    require(doc.get("schema") == "dan.toolchain/v1", "unexpected toolchain schema")
    ruby = doc.get("ruby") or {}
    development_version = (ruby.get("development") or {}).get("version")
    require(isinstance(development_version, str) and VERSION_RE.match(development_version),
            "toolchain development version is missing or malformed")
    matrix = [e.get("version") for e in (ruby.get("compatibility_matrix") or [])
              if isinstance(e, dict)]
    require(matrix and all(isinstance(v, str) and VERSION_RE.match(v) for v in matrix),
            "toolchain compatibility_matrix is missing or malformed")
    oracle = ruby.get("oracle") or {}
    oracle_version = oracle.get("version")
    require(oracle_version in matrix, "toolchain oracle version is not in compatibility_matrix")
    flags = oracle.get("flags") or []
    require(isinstance(flags, list) and all(isinstance(f, str) for f in flags),
            "toolchain oracle flags malformed")
    require("--enable-frozen-string-literal" in flags,
            "toolchain oracle must include --enable-frozen-string-literal")
    spinel = doc.get("spinel") or {}
    commit = spinel.get("commit")
    tag = spinel.get("tag")
    require(isinstance(commit, str) and SHA_RE.match(commit) is not None,
            "toolchain spinel commit is invalid")
    require(isinstance(tag, str) and bool(tag), "toolchain spinel tag is invalid")
    require(spinel.get("source", {}).get("revision") == commit,
            "toolchain spinel source revision does not match commit pin")
    require(sorted(spinel.get("targets") or []) == sorted(TARGETS),
            "toolchain native targets must be exactly %s" % (", ".join(TARGETS)))
    binary = spinel.get("binary_sha256") or {}
    require(sorted(binary.keys()) == sorted(TARGETS),
            "toolchain spinel binary_sha256 targets malformed")
    for target in TARGETS:
        require(isinstance(binary.get(target), str) and DIGEST_RE.match(binary[target]),
                "toolchain spinel binary_sha256 invalid for " + target)
    return doc, {
        "sha256": sha256_bytes(raw),
        "matrix": matrix,
        "development_version": development_version,
        "oracle_version": oracle_version,
        "oracle_flags": flags,
        "spinel": spinel,
    }


def validate_release_notes(repo: str, version: str):
    rel = "docs/release-notes-v%s.md" % version
    path = os.path.join(repo, rel)
    require(os.path.isfile(path), "missing release notes: " + rel)
    text = open(path, "r", encoding="utf-8").read()
    require(version in text, "release notes do not mention version " + version)
    return rel, text.encode("utf-8")


def validate_ref_and_mode(args, candidate_override: bool):
    require(args.event_name == "workflow_dispatch",
            "release candidate workflow only accepts workflow_dispatch")
    require(args.mode in ("dry-run", "release-draft"), "invalid mode")
    require(isinstance(args.ref, str) and args.ref.startswith("refs/heads/"),
            "untrusted ref rejected: expected refs/heads/<branch>, got %r" % args.ref)
    if args.mode == "release-draft":
        require(not candidate_override,
                "candidate_override is not allowed for release-draft")
        require(args.ref == "refs/heads/main",
                "release-draft must be dispatched from refs/heads/main, got %s" % args.ref)
    elif not candidate_override:
        require(args.ref == "refs/heads/main",
                "dry-run without candidate_override must be dispatched from refs/heads/main, got %s" % args.ref)
    require(SHA_RE.match(args.github_sha or "") is not None,
            "github_sha must be a full 40-hex commit")
    if args.mode == "dry-run":
        require(args.source_commit == args.github_sha,
                "dry-run source_commit must equal the dispatched commit")
    else:
        require(args.ref == "refs/heads/main", "release-draft ref must be main")


def validate_compiler_build_info(build_info, toolchain, actual_binary_sha):
    require(isinstance(build_info, dict), "compiler build info must be a JSON object")
    require(build_info.get("schema") in ("dan.upstream-compat-spinel-build/v1",),
            "unexpected compiler build info schema")
    spinel = toolchain["spinel"]
    require(build_info.get("requested_sha") == spinel["commit"],
            "compiler build info requested_sha does not match committed Spinel pin")
    require(build_info.get("commit") == spinel["commit"],
            "compiler build info commit does not match committed Spinel pin")
    require(build_info.get("binary_sha256") == actual_binary_sha,
            "compiler build info binary_sha256 does not match compiler binary")
    version_output = build_info.get("version_output")
    require(isinstance(version_output, str), "compiler build info version_output missing")
    expected = "spinel %s (%s)" % (spinel["tag"], spinel["commit"][:8])
    require(re.match(re.escape(expected) + r"(?: \[[^\]]*\])?$", version_output.strip()) is not None,
            "compiler version output %r does not match committed pin %r" % (version_output, expected))
    return {
        "source_pin_tag": spinel["tag"],
        "source_pin_commit": spinel["commit"],
        "built_from_pinned_source": True,
        "binary_sha256": actual_binary_sha,
        "version_output": version_output.strip(),
        "build_info": build_info,
    }


def validate_package_spinel_build(package_spinel, toolchain, target, build_info_path=None):
    spinel = toolchain["spinel"]
    pin_sha = spinel["binary_sha256"][target]
    require(package_spinel.get("tag") == spinel["tag"], "package spinel tag mismatch")
    require(package_spinel.get("commit") == spinel["commit"], "package spinel commit mismatch")
    binary_sha = package_spinel.get("binary_sha256")
    require(isinstance(binary_sha, str) and DIGEST_RE.match(binary_sha),
            "package spinel binary hash invalid")
    require(str(package_spinel.get("version", "")).startswith(
        "spinel %s (%s)" % (spinel["tag"], spinel["commit"][:8])),
        "package spinel version line mismatch")
    build = package_spinel.get("build")
    if binary_sha == pin_sha and build is None:
        return None
    require(isinstance(build, dict),
            "rebuilt compiler binary requires explicit pinned-source build provenance")
    require(build.get("source_pin_commit") == spinel["commit"],
            "package compiler build source_pin_commit mismatch")
    require(build.get("source_pin_tag") == spinel["tag"],
            "package compiler build source_pin_tag mismatch")
    require(build.get("built_from_pinned_source") is True,
            "package compiler build source pin flag is not true")
    require(build.get("binary_sha256") == binary_sha,
            "package compiler build binary hash mismatch")
    require(build.get("pin_binary_sha256") == pin_sha,
            "package compiler build pin binary hash mismatch")
    require(str(build.get("version_output", "")).startswith(
        "spinel %s (%s)" % (spinel["tag"], spinel["commit"][:8])),
        "package compiler build version output mismatch")
    require(isinstance(build.get("build_info"), dict),
            "package compiler build info body missing")
    normalized = validate_compiler_build_info(build["build_info"], toolchain, binary_sha)
    expected_sha = sha256_bytes(canonical_json(build["build_info"]))
    require(build.get("build_info_sha256") == expected_sha,
            "package compiler build_info_sha256 inconsistent with build info")
    if build_info_path:
        raw = read_bytes(build_info_path)
        provided = json.loads(raw.decode("utf-8"))
        require(build["build_info"] == provided,
                "package compiler build info differs from provided build info")
    return build


def expected_asset_names(version: str):
    return [
        "dan-%s.gem" % version,
        "dan-v%s-linux-x86_64.tar.gz" % version,
        "dan-v%s-macos-arm64.tar.gz" % version,
    ]


def expected_staging_names(version: str):
    return sorted(expected_asset_names(version) + ["SHA256SUMS"])


# --------------------------------------------------------------------------
# GitHub API adapter (real + deterministic state-file test adapter)
# --------------------------------------------------------------------------

class ApiError(Exception):
    pass


class ConflictError(ApiError):
    pass


class GitHubAPI:
    def __init__(self, repository, token="", api_base="https://api.github.com",
                 uploads_base="https://uploads.github.com", state_path=None):
        if not REPO_RE.match(repository):
            raise UsageError("invalid repository: %s" % repository)
        self.repository = repository
        self.token = token or ""
        self.api_base = api_base.rstrip("/")
        self.uploads_base = uploads_base.rstrip("/")
        self.state_path = state_path
        if state_path:
            require(os.path.isfile(state_path), "API state fixture missing: " + state_path)

    # -- state adapter ----------------------------------------------------
    def _load(self):
        doc = read_json(self.state_path)
        doc.setdefault("refs", {})
        doc.setdefault("tags", {})
        doc.setdefault("releases", [])
        doc.setdefault("assets", [])
        doc.setdefault("asset_data", {})
        doc.setdefault("runs", {})
        doc.setdefault("artifacts", [])
        doc.setdefault("next_id", 1000)
        return doc

    def _save(self, doc):
        write_json(self.state_path, doc)

    def _next_id(self, doc):
        value = int(doc.get("next_id", 1000))
        doc["next_id"] = value + 1
        return value

    # -- real HTTP --------------------------------------------------------
    def _request(self, method, url, body=None, raw=False, headers=None, allowed_status=()):
        hdrs = {
            "Accept": "application/vnd.github+json",
            "User-Agent": "dan-release-candidate/1",
            "X-GitHub-Api-Version": "2022-11-28",
        }
        if self.token:
            hdrs["Authorization"] = "Bearer " + self.token
        if headers:
            hdrs.update(headers)
        data = None
        if body is not None:
            if isinstance(body, (bytes, bytearray)):
                data = bytes(body)
            else:
                data = json.dumps(body).encode("utf-8")
                hdrs.setdefault("Content-Type", "application/json")
        req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
        try:
            with urllib.request.urlopen(req, timeout=90) as resp:
                payload = resp.read()
                if raw:
                    return payload
                if not payload:
                    return {}
                return json.loads(payload.decode("utf-8"))
        except urllib.error.HTTPError as exc:
            status = exc.code
            detail = exc.read(2048).decode("utf-8", "replace")
            if status in allowed_status:
                return None
            if status in (404, 422):
                raise ConflictError("%s %s -> HTTP %d: %s" % (method, url, status, detail[:240]))
            raise ApiError("%s %s -> HTTP %d: %s" % (method, url, status, detail[:240]))
        except urllib.error.URLError as exc:
            raise ApiError("%s %s -> network failure: %s" % (method, url, exc.reason))

    def _url(self, path):
        return self.api_base + path

    # -- operations -------------------------------------------------------
    def get_ref(self, tag):
        ref = "refs/tags/" + tag
        if self.state_path:
            doc = self._load()
            return doc["refs"].get(ref)
        # GitHub's Get a reference endpoint takes `tags/<tag>` / `heads/<branch>`
        # without the leading `refs/` prefix.
        short_ref = ref[len("refs/"):] if ref.startswith("refs/") else ref
        doc = self._request("GET", self._url("/repos/%s/git/ref/%s" %
                                             (self.repository, short_ref)),
                            allowed_status=(404, 422))
        if doc is None:
            return None
        if doc.get("message") == "Not Found":
            return None
        return doc

    def get_tag(self, sha):
        if self.state_path:
            doc = self._load()
            value = doc["tags"].get(sha)
            if value is None:
                raise ConflictError("tag object not found: " + sha)
            return value
        doc = self._request("GET", self._url("/repos/%s/git/tags/%s" % (self.repository, sha)),
                            allowed_status=(404, 422))
        if doc is None or doc.get("message") == "Not Found":
            raise ConflictError("tag object not found: " + sha)
        return doc

    def create_tag(self, tag, message, target_sha):
        if self.state_path:
            doc = self._load()
            obj = {
                "tag": tag,
                "message": message,
                "object": {"type": "commit", "sha": target_sha},
                "tagger": {"name": "release-candidate", "email": "release@example.invalid",
                           "date": "1970-01-01T00:00:00Z"},
            }
            sha = sha256_bytes(canonical_json(obj))
            obj["sha"] = sha
            doc["tags"][sha] = obj
            self._save(doc)
            return obj
        return self._request("POST", self._url("/repos/%s/git/tags" % self.repository),
                             body={"tag": tag, "message": message,
                                   "object": target_sha, "type": "commit"})

    def create_ref(self, ref, sha):
        if self.state_path:
            doc = self._load()
            if ref in doc["refs"]:
                raise ConflictError("reference already exists: " + ref)
            obj_type = "tag" if sha in doc["tags"] else "commit"
            doc["refs"][ref] = {"ref": ref, "object": {"type": obj_type, "sha": sha}}
            self._save(doc)
            return doc["refs"][ref]
        return self._request("POST", self._url("/repos/%s/git/refs" % self.repository),
                             body={"ref": ref, "sha": sha})

    def get_release_by_tag(self, tag):
        if self.state_path:
            doc = self._load()
            matches = [r for r in doc["releases"] if r.get("tag_name") == tag]
            if not matches:
                return None
            return sorted(matches, key=lambda r: int(r.get("id", 0)))[-1]
        # List releases rather than GET /releases/tags/<tag>: the tags
        # endpoint is not reliable for drafts, while listing with an
        # authorized token exposes drafts so release-draft can resume them.
        for page in range(1, 11):
            doc = self._request(
                "GET", self._url("/repos/%s/releases?per_page=100&page=%d" %
                                 (self.repository, page)))
            if not isinstance(doc, list):
                raise ConflictError("unexpected releases list response")
            matches = [r for r in doc if r.get("tag_name") == tag]
            if matches:
                return sorted(matches, key=lambda r: int(r.get("id", 0)))[-1]
            if len(doc) < 100:
                return None
        raise ConflictError("release listing exceeded bounded pagination")

    def create_release(self, tag, name, body, draft, prerelease, target_commitish):
        if self.state_path:
            doc = self._load()
            rid = self._next_id(doc)
            release = {
                "id": rid,
                "tag_name": tag,
                "name": name,
                "body": body,
                "draft": bool(draft),
                "prerelease": bool(prerelease),
                "target_commitish": target_commitish,
                "html_url": "https://example.invalid/releases/%d" % rid,
                "created_at": "1970-01-01T00:00:00Z",
                "published_at": None,
            }
            doc["releases"].append(release)
            self._save(doc)
            return release
        return self._request("POST", self._url("/repos/%s/releases" % self.repository),
                             body={"tag_name": tag, "name": name, "body": body,
                                   "draft": bool(draft), "prerelease": bool(prerelease),
                                   "target_commitish": target_commitish})

    def list_release_assets(self, release_id):
        if self.state_path:
            doc = self._load()
            assets = [a for a in doc["assets"] if str(a.get("release_id")) == str(release_id)]
            return sorted(assets, key=lambda a: a.get("name", ""))
        doc = self._request("GET", self._url("/repos/%s/releases/%s/assets?per_page=100" %
                                             (self.repository, release_id)))
        return doc if isinstance(doc, list) else []

    def upload_asset(self, release_id, name, data: bytes):
        if self.state_path:
            doc = self._load()
            assets = [a for a in doc["assets"] if str(a.get("release_id")) == str(release_id)]
            if any(a.get("name") == name for a in assets):
                raise ConflictError("asset already exists: " + name)
            aid = self._next_id(doc)
            digest = "sha256:" + sha256_bytes(data)
            asset = {
                "id": aid,
                "release_id": release_id,
                "name": name,
                "size": len(data),
                "digest": digest,
                "content_type": "application/octet-stream",
            }
            doc["assets"].append(asset)
            doc["asset_data"][str(aid)] = base64.b64encode(data).decode("ascii")
            self._save(doc)
            return asset
        url = "%s/repos/%s/releases/%s/assets?%s" % (
            self.uploads_base, self.repository, release_id,
            urllib.parse.urlencode({"name": name}))
        return self._request("POST", url, body=data,
                             headers={"Content-Type": "application/octet-stream"})

    def get_run(self, run_id):
        if self.state_path:
            doc = self._load()
            run = doc["runs"].get(str(run_id))
            if run is None:
                raise ConflictError("run not found: %s" % run_id)
            return run
        doc = self._request("GET", self._url("/repos/%s/actions/runs/%s" %
                                             (self.repository, run_id)),
                            allowed_status=(404, 422))
        if doc is None or doc.get("message") == "Not Found":
            raise ConflictError("run not found: %s" % run_id)
        return doc

    def list_run_artifacts(self, run_id):
        if self.state_path:
            doc = self._load()
            return [a for a in doc["artifacts"] if str(a.get("run_id")) == str(run_id)]
        doc = self._request("GET", self._url("/repos/%s/actions/runs/%s/artifacts?per_page=100" %
                                             (self.repository, run_id)))
        return doc.get("artifacts", []) if isinstance(doc, dict) else []


# --------------------------------------------------------------------------
# validate
# --------------------------------------------------------------------------

def cmd_validate(args):
    now = now_utc(args.now)
    if args.candidate_override and args.mode != "dry-run":
        fail("candidate_override is only valid for dry-run staging validation")
    validate_ref_and_mode(args, bool(args.candidate_override))
    require(VERSION_RE.match(args.version or "") is not None, "invalid version: %r" % args.version)
    require(args.tag == "v" + args.version,
            "tag %r must equal v<version> (%s)" % (args.tag, "v" + args.version))
    repo = os.path.abspath(args.repo)
    source_commit, source_tree = require_clean_source(repo, args.source_commit)
    actual_version = repo_version(repo)
    require(actual_version == args.version,
            "input version %s does not match source version %s" % (args.version, actual_version))
    toolchain_doc, toolchain = load_toolchain(repo)
    release_notes_rel, release_notes_bytes = validate_release_notes(repo, args.version)
    gemspec = os.path.join(repo, "dan.gemspec")
    require(os.path.isfile(gemspec) and "Dan::VERSION" in open(gemspec, encoding="utf-8").read(),
            "dan.gemspec must derive version from Dan::VERSION")

    if args.mode == "release-draft" or not args.candidate_override:
        check_main_ancestry(repo, source_commit)

    api = GitHubAPI(args.repository, token=os.environ.get(args.token_env, ""),
                    api_base=args.api_base_url, state_path=args.api_state)
    warnings = []
    existing_tag = api.get_ref(args.tag)
    existing_release = api.get_release_by_tag(args.tag)
    staging_run = None
    if args.mode == "dry-run":
        if not args.candidate_override:
            require(existing_tag is None, "tag %s already exists" % args.tag)
            require(existing_release is None, "release %s already exists" % args.tag)
        else:
            if existing_tag is not None:
                warnings.append("existing-tag-allowed-only-for-candidate-override")
            if existing_release is not None:
                warnings.append("existing-release-allowed-only-for-candidate-override")
    else:
        require(args.staging_run_id, "release-draft requires --staging-run-id")
        require(args.staging_artifact_name, "release-draft requires --staging-artifact-name")
        if existing_tag is not None:
            obj = existing_tag.get("object") or {}
            require(obj.get("type") == "tag",
                    "existing tag %s is lightweight; refusing to move or reuse" % args.tag)
            tag_obj = api.get_tag(obj.get("sha"))
            require(tag_obj.get("tag") == args.tag, "existing tag object tag name mismatch")
            target = tag_obj.get("object") or {}
            require(target.get("type") == "commit" and target.get("sha") == source_commit,
                    "existing tag %s does not point at source commit %s" % (args.tag, source_commit))
            warnings.append("existing-matching-annotated-tag-reused-idempotently")
        if existing_release is not None:
            require(existing_release.get("draft") is True,
                    "published release %s already exists; refusing to overwrite" % args.tag)
            if existing_tag is None:
                fail("draft release exists without an existing tag; refusing ambiguous state")
            warnings.append("existing-draft-release-may-be-resumed-idempotently")
        run = api.get_run(args.staging_run_id)
        path = str(run.get("path") or "")
        require(path.endswith(".github/workflows/release-candidate.yml"),
                "staging run %s is not from release-candidate.yml (path=%r)" %
                (args.staging_run_id, path))
        require(run.get("event") == "workflow_dispatch",
                "staging run event must be workflow_dispatch")
        require(run.get("status") == "completed" and run.get("conclusion") == "success",
                "staging run must be completed and successful")
        require(run.get("head_sha") == source_commit,
                "staging run head_sha %r does not match source_commit %s" %
                (run.get("head_sha"), source_commit))
        require(str(run.get("head_branch") or "") == "main",
                "staging run must be from main, got %r" % run.get("head_branch"))
        created = run.get("created_at") or run.get("updated_at")
        require(isinstance(created, str), "staging run has no created_at")
        age_hours = (now - parse_utc(created)).total_seconds() / 3600.0
        require(age_hours >= -0.1 and age_hours <= args.max_staging_age_hours,
                "staging run is stale or future-dated: age %.2fh exceeds %.2fh" %
                (age_hours, args.max_staging_age_hours))
        artifacts = api.list_run_artifacts(args.staging_run_id)
        matches = [a for a in artifacts if a.get("name") == args.staging_artifact_name]
        require(len(matches) == 1,
                "staging artifact %s not found uniquely in run %s" %
                (args.staging_artifact_name, args.staging_run_id))
        artifact = matches[0]
        require(not artifact.get("expired"), "staging artifact is expired")
        if artifact.get("created_at"):
            art_age = (now - parse_utc(artifact["created_at"])).total_seconds() / 3600.0
            require(art_age >= -0.1 and art_age <= args.max_staging_age_hours,
                    "staging artifact is stale")
        staging_run = {
            "run_id": str(args.staging_run_id),
            "artifact_name": args.staging_artifact_name,
            "artifact_id": str(artifact.get("id", "")),
            "artifact_size": int(artifact.get("size_in_bytes",
                                              artifact.get("size", 0)) or 0),
            "head_sha": run.get("head_sha"),
            "created_at": created,
        }

    out = {
        "schema": "dan.release-validation/v1",
        "mode": args.mode,
        "valid": True,
        "version": args.version,
        "tag": args.tag,
        "source_commit": source_commit,
        "source_tree": source_tree,
        "ref": args.ref,
        "github_sha": args.github_sha,
        "candidate_override": bool(args.candidate_override),
        "publication_eligible": (args.mode == "dry-run" and not args.candidate_override),
        "toolchain_sha256": toolchain["sha256"],
        "ruby_matrix": toolchain["matrix"],
        "ruby_development": toolchain["development_version"],
        "oracle_version": toolchain["oracle_version"],
        "oracle_flags": toolchain["oracle_flags"],
        "spinel_tag": toolchain["spinel"]["tag"],
        "spinel_commit": toolchain["spinel"]["commit"],
        "release_notes": {"path": release_notes_rel,
                          "sha256": sha256_bytes(release_notes_bytes)},
        "warnings": warnings,
        "staging_run": staging_run,
        "validated_at": utc_string(now),
    }
    if args.output:
        write_json(args.output, out)
    print(json.dumps(out, sort_keys=True, separators=(",", ":")))
    return 0


# --------------------------------------------------------------------------
# record-build
# --------------------------------------------------------------------------

def parse_gem_metadata(repo, gem_path, ruby_path="ruby"):
    script = os.path.join(repo, "experiments/release/gem_inspect.rb")
    require(os.path.isfile(script), "missing gem_inspect.rb")
    proc = subprocess.run([ruby_path, script, gem_path, "metadata"],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    require(proc.returncode == 0, "gem_inspect.rb failed: " + proc.stderr.strip()[:300])
    return json.loads(proc.stdout)


def forbidden_gem_content(item):
    prefixes = ("test/", "experiments/", ".github/", "docs/results/",
                "docs/pins/", "docs/examples/")
    if any(item.startswith(p) for p in prefixes):
        return True
    if item in ("docs/spinel-upstream-tracker.md", "Gemfile", "dan.gemspec", "Rakefile"):
        return True
    if re.match(r"^docs/(?:release|distribution)-v[0-9][^/]*\.md$", item):
        return True
    if item == "github-smoke" or item.startswith("rules/"):
        return True
    return False


def cmd_record_build(args):
    repo = os.path.abspath(args.repo)
    source_commit, source_tree = require_clean_source(repo, args.source_commit)
    toolchain_doc, toolchain = load_toolchain(repo)
    require(repo_version(repo) == args.version, "version mismatch for build record")
    artifact = os.path.abspath(args.artifact)
    require(os.path.isfile(artifact), "missing artifact: " + artifact)
    artifact_sha = sha256_file(artifact)
    artifact_size = os.path.getsize(artifact)
    record = {
        "schema": BUILD_SCHEMA,
        "kind": args.kind,
        "version": args.version,
        "source_commit": source_commit,
        "source_tree": source_tree,
        "source_dirty": 0,
        "toolchain_sha256": toolchain["sha256"],
        "spinel_pin": {
            "tag": toolchain["spinel"]["tag"],
            "commit": toolchain["spinel"]["commit"],
        },
        "run_id": args.run_id or None,
        "run_attempt": args.run_attempt or None,
        "run_url": args.run_url or None,
        "os_platform": platform.system(),
        "os_release": platform.release(),
        "machine": platform.machine(),
        "recorded_at": utc_string(now_utc(args.now)),
        "artifact": {
            "name": os.path.basename(artifact),
            "size": artifact_size,
            "sha256": artifact_sha,
        },
    }
    if args.kind == "gem":
        require(os.path.basename(artifact) == "dan-%s.gem" % args.version,
                "gem artifact filename must be dan-<version>.gem")
        meta = parse_gem_metadata(repo, artifact, args.ruby or "ruby")
        contents = sorted(meta.get("contents") or [])
        forbidden = [item for item in contents if forbidden_gem_content(item)]
        require(not forbidden, "gem contains forbidden internal files: %r" % forbidden[:10])
        require(meta.get("name") == "dan", "gem name is not dan")
        require(meta.get("version") == args.version, "gem version mismatch")
        require(sorted(meta.get("executables") or []) == ["dan", "dan-mcp", "dan-selector"],
                "gem executables mismatch")
        require(meta.get("runtime_dependencies") == [], "gem must have no runtime dependencies")
        require(sorted(meta.get("licenses") or []) == ["Apache-2.0", "MIT"],
                "gem licenses must be MIT and Apache-2.0")
        require("docs/release-notes-v%s.md" % args.version in contents,
                "gem is missing versioned release notes")
        record["gem_metadata"] = {
            "metadata_sha256": sha256_bytes(canonical_json(meta)),
            "name": meta["name"],
            "version": meta["version"],
            "licenses": meta["licenses"],
            "executables": meta["executables"],
            "bindir": meta.get("bindir"),
            "required_ruby_version": meta.get("required_ruby_version"),
            "runtime_dependencies": meta.get("runtime_dependencies", []),
            "development_dependencies": meta.get("development_dependencies", []),
            "contents_count": len(contents),
            "contents": contents,
        }
    elif args.kind == "native":
        require(args.target in TARGETS, "invalid native target")
        expected_name = "dan-v%s-%s.tar.gz" % (args.version, args.target)
        require(os.path.basename(artifact) == expected_name,
                "native archive filename must be " + expected_name)
        expected_uname = ("Darwin", "arm64") if args.target == "macos-arm64" else ("Linux", "x86_64")
        require((platform.system(), platform.machine()) == expected_uname,
                "host OS/architecture %s/%s does not match %s" %
                (platform.system(), platform.machine(), args.target))
        if args.target == "linux-x86_64":
            os_release = {}
            if os.path.isfile("/etc/os-release"):
                for line in open("/etc/os-release", encoding="utf-8"):
                    if "=" in line:
                        key, value = line.strip().split("=", 1)
                        os_release[key] = value.strip('"')
            require(os_release.get("VERSION_ID") == "24.04",
                    "Linux native release requires Ubuntu 24.04, got %r" %
                    os_release.get("VERSION_ID"))
            record["os_release_info"] = os_release
        else:
            sw = subprocess.run(["sw_vers", "-productVersion"], stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, text=True)
            if sw.returncode == 0:
                record["os_product_version"] = sw.stdout.strip()
        build_info_path = None
        build_info = None
        if args.compiler_build_info:
            build_info_path = os.path.abspath(args.compiler_build_info)
            require(os.path.isfile(build_info_path), "missing compiler build info")
            build_info = read_json(build_info_path)
            actual_binary_sha = build_info.get("binary_sha256")
            validate_compiler_build_info(build_info, toolchain_doc, actual_binary_sha)
            record["compiler_build_info_sha256"] = sha256_bytes(canonical_json(build_info))
        provenance = None
        with tarfile.open(artifact, "r:gz") as tf:
            root = "dan-v%s-%s" % (args.version, args.target)
            names = tf.getnames()
            forbidden = [n for n in names if os.path.basename(n) in (
                "github-smoke", "echo_rule", "crash_rule", "malformed_rule",
                "hang_rule", "stubborn_rule") or "/rules/" in n]
            require(not forbidden,
                    "verification-only files present in user archive: %r" % forbidden[:5])
            member = tf.getmember(root + "/PROVENANCE.json")
            with tf.extractfile(member) as fh:
                provenance = json.loads(fh.read().decode("utf-8"))
        require(provenance.get("schema") == "dan.distribution-provenance/v1",
                "archive provenance schema mismatch")
        require(provenance.get("version") == args.version, "archive provenance version mismatch")
        require(provenance.get("target") == args.target, "archive provenance target mismatch")
        require(provenance.get("source_commit") == source_commit,
                "archive provenance source_commit mismatch")
        require(int(provenance.get("source_dirty", -1)) == 0,
                "archive provenance source_dirty is not 0")
        spinel_prov = provenance.get("spinel") or {}
        validate_package_spinel_build(spinel_prov, toolchain_doc, args.target, build_info_path)
        if build_info is not None:
            require(spinel_prov.get("binary_sha256") == build_info.get("binary_sha256"),
                    "archive compiler binary hash differs from build info")
            record["compiler_build"] = spinel_prov.get("build")
        else:
            require(spinel_prov.get("binary_sha256") ==
                    toolchain["spinel"]["binary_sha256"][args.target],
                    "archive compiler binary hash does not match toolchain pin")
        record["package_provenance"] = {
            "schema": provenance.get("schema"),
            "source_manifest_sha256": provenance.get("source_manifest_sha256"),
            "spinel": spinel_prov,
            "artifacts": provenance.get("artifacts"),
            "schemas": provenance.get("schemas"),
            "files_count": len(provenance.get("files") or {}),
        }
    else:
        raise UsageError("invalid kind: %s" % args.kind)
    write_json(args.out, record)
    print(json.dumps(record, sort_keys=True, separators=(",", ":")))
    return 0


# --------------------------------------------------------------------------
# record-verification
# --------------------------------------------------------------------------

def parse_smoke_outdir(smoke_dir):
    smoke_txt = os.path.join(smoke_dir, "smoke.txt")
    require(os.path.isfile(smoke_txt), "smoke.txt missing")
    lines = open(smoke_txt, "r", encoding="utf-8").read().splitlines()
    require(lines and lines[-1] == "exit=0", "smoke did not finish with exit=0")
    fails = [line for line in lines if line.startswith("FAIL ")]
    require(not fails, "smoke recorded FAIL lines: %r" % fails[:3])
    passes = []
    for line in lines:
        if line.startswith("PASS "):
            token = line[5:].split(" ", 1)[0].split("(", 1)[0].strip()
            passes.append(token)
    require(passes, "smoke recorded no PASS checks")
    summary = read_json(os.path.join(smoke_dir, "summary.json"))
    pkg_sha = open(os.path.join(smoke_dir, "package-sha256.txt"),
                   encoding="utf-8").read().split()[0]
    require(DIGEST_RE.match(pkg_sha) is not None, "invalid package sha in smoke output")
    github_doc = None
    gh_path = os.path.join(smoke_dir, "github-smoke.json")
    if os.path.isfile(gh_path):
        github_doc = read_json(gh_path)
        require(github_doc.get("status") == "ok", "github smoke status is not ok")
        require(github_doc.get("complete") is True, "github smoke incomplete")
        require(github_doc.get("schema_valid") is True, "github smoke schema invalid")
        require(github_doc.get("token_leaked") is False, "github smoke reports token leak")
        require(github_doc.get("coverage") == {
            "issues": "complete", "dependencies": "complete", "in_flight": "complete"},
            "github smoke coverage is not complete")
        digest = github_doc.get("digest")
        require(isinstance(digest, str) and DIGEST_RE.match(digest), "invalid github digest")
        require(isinstance(github_doc.get("issues_count"), int) and github_doc["issues_count"] >= 1,
                "invalid github issues_count")
        require(isinstance(github_doc.get("dependencies_count"), int)
                and github_doc["dependencies_count"] >= 1,
                "invalid github dependencies_count")
    return {
        "checks_passed": len(passes),
        "checks_failed": 0,
        "passed_checks": sorted(set(passes)),
        "package_sha256": pkg_sha,
        "summary": summary,
        "github_observation": None if github_doc is None else {
            key: github_doc[key] for key in (
                "status", "complete", "coverage", "issues_count",
                "dependencies_count", "digest", "schema_valid", "token_leaked")},
        "smoke_txt_sha256": sha256_file(smoke_txt),
    }


def cmd_record_verification(args):
    kind = args.kind
    record = {
        "schema": VERIFY_SCHEMA,
        "kind": kind,
        "version": args.version,
        "source_commit": args.source_commit,
        "result": "PASS",
        "recorded_at": utc_string(now_utc(args.now)),
    }
    if kind == "cruby-regression":
        require(args.leg and args.ruby_version and args.log, "missing cruby-regression args")
        log = open(args.log, "r", encoding="utf-8", errors="replace").read()
        matches = re.findall(
            r"(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips", log)
        require(matches, "no minitest summary found in regression log")
        runs, assertions, failures, errors, skips = (int(x) for x in matches[-1])
        require(failures == 0 and errors == 0,
                "regression log reports failures=%d errors=%d" % (failures, errors))
        require(runs > 0, "regression log reports zero runs")
        require(args.leg in (
            ["cruby-%s" % v for v in args.matrix.split(",") if v] + ["oracle-" + args.ruby_version]),
            "unexpected cruby regression leg name: %s" % args.leg)
        record.update({
            "leg": args.leg,
            "runtime_version": args.ruby_version,
            "runtime_version_output": args.ruby_version_output or "",
            "oracle": bool(args.oracle),
            "rubyopt": args.rubyopt or "",
            "runs": runs,
            "assertions": assertions,
            "failures": failures,
            "errors": errors,
            "skips": skips,
            "log_sha256": sha256_file(args.log),
        })
        if args.oracle:
            require(args.rubyopt and "--enable-frozen-string-literal" in args.rubyopt,
                    "oracle regression run did not record frozen-string-literal RUBYOPT")
    elif kind in ("gem-smoke", "native-smoke"):
        require(args.smoke_dir, "missing --smoke-dir")
        parsed = parse_smoke_outdir(os.path.abspath(args.smoke_dir))
        require(parsed["package_sha256"] == args.package_sha256,
                "smoke package sha %s does not match %s" %
                (parsed["package_sha256"], args.package_sha256))
        if kind == "gem-smoke":
            require(args.runtime, "missing --runtime for gem-smoke")
            required_checks = [
                "source-clean", "schema-set-matches-source", "github-smoke-content",
                "github-smoke-token-scan", "select-content", "replay-byte-identity",
                "selector-content", "gem-install", "gem-contents",
                "gem-files-match-contents", "gem-inspect-contents-match",
                "gem-ruby-requirement-bounds", "gem-source-match", "schema-discovery",
                "installed-gem-dependencies-content", "optional-mcp-not-mandatory",
            ]
            missing = [c for c in required_checks if c not in parsed["passed_checks"]]
            require(not missing, "gem smoke missing required PASS checks: %r" % missing)
            require(str(parsed["summary"].get("mode")) == "gem", "smoke mode is not gem")
            require(str(parsed["summary"].get("source_commit")) == args.source_commit,
                    "gem smoke source_commit mismatch")
            record.update({
                "leg": "gem-" + args.runtime,
                "runtime_version": args.runtime,
                "runtime_version_output": args.ruby_version_output or "",
                "package_sha256": parsed["package_sha256"],
                "checks_passed": parsed["checks_passed"],
                "checks_failed": parsed["checks_failed"],
                "passed_checks": parsed["passed_checks"],
                "github_observation": parsed["github_observation"],
                "smoke_txt_sha256": parsed["smoke_txt_sha256"],
            })
        else:
            require(args.target in TARGETS, "invalid native smoke target")
            required_checks = [
                "source-clean", "archive-deterministic-layout", "package-contents",
                "package-fixed-modes", "package-fixed-modes-applied",
                "binary-fixed-compile-path", "binary-absent-developer-checkout-path",
                "package-provenance", "package-source-matches-commit",
                "github-driver-provenance", "schema-set-matches-source",
                "runtime-dependencies", "no-ruby-on-path", "select-content",
                "replay-byte-identity", "selector-content", "github-smoke-content",
                "github-smoke-token-scan", "schema-sibling-tamper-content",
                "github-smoke-uses-archive-schemas",
            ]
            missing = [c for c in required_checks if c not in parsed["passed_checks"]]
            require(not missing, "native smoke missing required PASS checks: %r" % missing)
            require(str(parsed["summary"].get("mode")) == "native",
                    "native smoke mode mismatch")
            require(str(parsed["summary"].get("target")) == args.target,
                    "native smoke target mismatch")
            require(str(parsed["summary"].get("source_commit")) == args.source_commit,
                    "native smoke source_commit mismatch")
            no_ruby = open(os.path.join(args.smoke_dir, "no-ruby.txt"),
                           encoding="utf-8").read()
            mask_match = re.search(r"^mask_ruby=(\d)$", no_ruby, re.M)
            method_match = re.search(r"^mask_ruby_method=(.*)$", no_ruby, re.M)
            mask_ruby = bool(mask_match and mask_match.group(1) == "1")
            if mask_ruby:
                require("mask-ruby-absent" in parsed["passed_checks"],
                        "masked smoke did not record PASS mask-ruby-absent")
            record.update({
                "leg": "native-" + args.target,
                "target": args.target,
                "package_sha256": parsed["package_sha256"],
                "checks_passed": parsed["checks_passed"],
                "checks_failed": parsed["checks_failed"],
                "passed_checks": parsed["passed_checks"],
                "mask_ruby": mask_ruby,
                "mask_ruby_method": method_match.group(1) if method_match else "unknown",
                "github_observation": parsed["github_observation"],
                "smoke_txt_sha256": parsed["smoke_txt_sha256"],
            })
    elif kind == "native-parity":
        require(args.target in TARGETS, "invalid parity target")
        require(args.oracle_dir and args.native_dir and args.comparison_log,
                "missing parity args")
        comp = open(args.comparison_log, "r", encoding="utf-8", errors="replace").read()
        comp_lines = comp.splitlines()
        require(not any(l.startswith(("DIFF ", "FILE-SET-DIFF ", "MISSING "))
                        for l in comp_lines),
                "parity comparison contains differences")
        matches = re.findall(r"compared_files=(\d+) comparisons=(\d+)", comp)
        require(matches, "parity comparison summary missing")
        compared_files, comparisons = (int(x) for x in matches[-1])
        require(compared_files > 0, "parity compared zero files")
        require(comparisons == compared_files,
                "parity comparisons %d != compared_files %d for two legs" %
                (comparisons, compared_files))
        legs = {}
        for label, d in (("oracle", args.oracle_dir), ("native", args.native_dir)):
            expected_leg = "oracle" if label == "oracle" else "native-" + args.target
            expected_mode = "cruby" if label == "oracle" else "native"
            leg_txt = os.path.join(d, "leg.txt")
            require(os.path.isfile(leg_txt), "missing leg.txt in " + d)
            text = open(leg_txt, "r", encoding="utf-8").read()
            require("exit=0" in text.splitlines()[-1:], "leg %s did not exit=0" % label)
            require(not any(l.startswith("FAIL ") for l in text.splitlines()),
                    "leg %s recorded FAIL" % label)
            require("PASS github-smoke-token-scan" in text,
                    "leg %s missing github token scan PASS" % label)
            lines = text.splitlines()
            require(f"leg={expected_leg}" in lines,
                    "leg %s has unexpected leg metadata" % label)
            require(f"mode={expected_mode}" in lines,
                    "leg %s has unexpected mode metadata" % label)
            require(f"source_commit={args.source_commit}" in lines,
                    "leg %s source_commit does not match requested commit" % label)
            require("source_dirty=0" in lines,
                    "leg %s source tree is not clean" % label)
            if label == "oracle":
                require("oracle_frozen_literal=verified" in text,
                        "oracle leg did not verify frozen-string-literal")
            gh = read_json(os.path.join(d, "github-smoke.json"))
            require(gh.get("status") == "ok" and gh.get("complete") is True
                    and gh.get("schema_valid") is True and gh.get("token_leaked") is False,
                    "leg %s github observation invalid" % label)
            require(gh.get("coverage") == {
                "issues": "complete", "dependencies": "complete", "in_flight": "complete"},
                "leg %s github coverage is not complete" % label)
            require(isinstance(gh.get("issues_count"), int) and gh["issues_count"] >= 1
                    and isinstance(gh.get("dependencies_count"), int)
                    and gh["dependencies_count"] >= 1,
                    "leg %s github counts invalid" % label)
            require(isinstance(gh.get("digest"), str)
                    and DIGEST_RE.match(gh["digest"]) is not None,
                    "leg %s github digest invalid" % label)
            legs[label] = {
                "log_sha256": sha256_file(leg_txt),
                "leg": expected_leg,
                "mode": expected_mode,
                "source_commit": args.source_commit,
                "github_observation": {
                    key: gh[key] for key in (
                        "status", "complete", "coverage", "issues_count",
                        "dependencies_count", "digest", "schema_valid", "token_leaked")},
            }
        record.update({
            "leg": "parity-" + args.target,
            "target": args.target,
            "compared_files": compared_files,
            "comparisons": comparisons,
            "diffs": 0,
            "legs": legs,
            "comparison_log_sha256": sha256_file(args.comparison_log),
        })
    else:
        raise UsageError("invalid verification kind: %s" % kind)
    write_json(args.out, record)
    print(json.dumps(record, sort_keys=True, separators=(",", ":")))
    return 0


# --------------------------------------------------------------------------
# stage / verify-staging / approval package
# --------------------------------------------------------------------------

def checksum_file_content(artifact_meta: dict) -> bytes:
    lines = []
    for name in sorted(k for k in artifact_meta.keys() if k != "SHA256SUMS"):
        lines.append("%s  %s" % (artifact_meta[name]["sha256"], name))
    return ("\n".join(lines) + "\n").encode("utf-8")


def sanitize_text(text: str, secrets):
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


def collect_evidence(key_dirs: dict, out_dir: str, version: str, source_commit: str):
    os.makedirs(out_dir, exist_ok=True)
    secrets = [os.environ.get(name, "") for name in ("GH_TOKEN", "GITHUB_TOKEN")]
    entries = {}
    total = 0
    for key in sorted(key_dirs):
        ev_root = os.path.join(key_dirs[key], "evidence")
        if not os.path.isdir(ev_root):
            continue
        for base, dirs, names in os.walk(ev_root):
            dirs.sort()
            names.sort()
            for name in names:
                full = os.path.join(base, name)
                if os.path.islink(full) or not os.path.isfile(full):
                    continue
                rel = os.path.relpath(full, ev_root)
                dest_rel = os.path.join(key, rel)
                size = os.path.getsize(full)
                if size > MAX_EVIDENCE_FILE:
                    continue
                raw = read_bytes(full)
                if b"\x00" in raw:
                    continue
                text = sanitize_text(raw.decode("utf-8", "replace"), secrets)
                data = text.encode("utf-8")
                if len(data) > MAX_EVIDENCE_FILE:
                    data = data[:MAX_EVIDENCE_FILE].decode("utf-8", "ignore").encode("utf-8")
                if total + len(data) > MAX_EVIDENCE_TOTAL:
                    continue
                dest = os.path.join(out_dir, dest_rel)
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                with open(dest, "wb") as fh:
                    fh.write(data)
                total += len(data)
                entries[dest_rel.replace(os.sep, "/")] = {
                    "size": len(data), "sha256": sha256_bytes(data)}
    index = {
        "schema": EVIDENCE_INDEX_SCHEMA,
        "version": version,
        "source_commit": source_commit,
        "files": entries,
        "total_bytes": total,
        "max_file_bytes": MAX_EVIDENCE_FILE,
        "max_total_bytes": MAX_EVIDENCE_TOTAL,
    }
    index_bytes = (json.dumps(index, sort_keys=True, indent=2) + "\n").encode("utf-8")
    with open(os.path.join(out_dir, "evidence-index.json"), "wb") as fh:
        fh.write(index_bytes)
    return index, sha256_bytes(index_bytes)


def validate_artifact_content(version, target, path):
    if target.endswith(".gem") or path.endswith(".gem"):
        return
    root = "dan-v%s-%s" % (version, target)
    with tarfile.open(path, "r:gz") as tf:
        members = tf.getmembers()
        names = []
        for member in members:
            require(member.isfile(), "archive contains non-regular entry: %s" % member.name)
            require(not member.name.startswith("/"),
                    "archive contains absolute path: %s" % member.name)
            parts = member.name.split("/")
            require(".." not in parts and "." not in parts,
                    "archive contains unsafe path segment: %s" % member.name)
            require(member.name.startswith(root + "/"),
                    "archive has unexpected root entry: %s" % member.name)
            names.append(member.name)
        require(len(names) == len(set(names)), "archive contains duplicate entries")
        require(root + "/PROVENANCE.json" in names, "archive missing PROVENANCE.json")
        forbidden = [n for n in names if os.path.basename(n) in (
            "github-smoke", "echo_rule", "crash_rule", "malformed_rule",
            "hang_rule", "stubborn_rule") or "/rules/" in n]
        require(not forbidden, "verification-only files in user archive: %r" % forbidden[:5])
    with tarfile.open(path, "r:gz") as tf:
        for member in tf.getmembers():
            require(os.path.join(os.sep, member.name).startswith(os.sep + root + os.sep)
                    and os.path.normpath("/" + member.name) == "/" + member.name,
                    "archive path escapes root: %s" % member.name)


def compute_approval_digest(package_doc: dict) -> str:
    doc = dict(package_doc)
    doc.pop("approval_digest", None)
    return sha256_bytes(canonical_json(doc))


def validate_approval_package(package: dict, require_eligible=False):
    require(package.get("schema") == APPROVAL_SCHEMA, "approval package schema mismatch")
    require(VERSION_RE.match(str(package.get("version", ""))) is not None,
            "approval package version invalid")
    version = package["version"]
    require(package.get("tag") == "v" + version, "approval package tag mismatch")
    require(SHA_RE.match(str(package.get("source_commit", ""))) is not None,
            "approval package source_commit invalid")
    require(SHA_RE.match(str(package.get("source_tree", ""))) is not None,
            "approval package source_tree invalid")
    require(package.get("approval_digest") == compute_approval_digest(package),
            "approval package digest mismatch")
    require(package.get("publication_eligible") is True
            if require_eligible else isinstance(package.get("publication_eligible"), bool),
            "approval package is not publication eligible")
    artifacts = package.get("artifacts") or {}
    require(sorted(artifacts.keys()) == expected_staging_names(version),
            "approval package artifact set mismatch")
    for name, meta in artifacts.items():
        require(isinstance(meta, dict), "artifact metadata malformed: " + name)
        require(isinstance(meta.get("size"), int) and meta["size"] > 0,
                "artifact size invalid: " + name)
        require(isinstance(meta.get("sha256"), str) and DIGEST_RE.match(meta["sha256"]),
                "artifact sha invalid: " + name)
    require(artifacts["SHA256SUMS"]["sha256"] == sha256_bytes(checksum_file_content(artifacts)),
            "SHA256SUMS checksum digest inconsistent")
    source = package.get("source") or {}
    require(source.get("commit") == package["source_commit"], "source commit mismatch in package")
    require(source.get("tree") == package["source_tree"], "source tree mismatch in package")
    require(source.get("dirty") == 0, "source dirty flag is not 0")
    toolchain = source.get("toolchain") or {}
    require(DIGEST_RE.match(str(toolchain.get("sha256", ""))),
            "toolchain sha missing in package")
    spinel = source.get("spinel_pin") or {}
    require(SHA_RE.match(str(spinel.get("commit", ""))) is not None
            and isinstance(spinel.get("tag"), str) and spinel["tag"],
            "spinel pin missing in package")
    ruby = source.get("ruby") or {}
    matrix = ruby.get("compatibility_matrix") or []
    oracle = ruby.get("oracle") or {}
    require(isinstance(matrix, list) and matrix and oracle.get("version") in matrix,
            "package ruby matrix/oracle malformed")
    verification = package.get("verification") or {}
    cruby = verification.get("cruby_regression") or []
    legs = {entry.get("leg"): entry for entry in cruby}
    expected_legs = {"cruby-" + v for v in matrix} | {"oracle-" + oracle["version"]}
    require(set(legs.keys()) == expected_legs,
            "cruby regression legs differ from toolchain matrix/oracle")
    for leg_name in expected_legs:
        entry = legs[leg_name]
        require(entry.get("result") == "PASS", "failed cruby leg: " + leg_name)
        require(entry.get("failures") == 0 and entry.get("errors") == 0,
                "cruby leg has failures/errors: " + leg_name)
        require(entry.get("runs", 0) > 0, "cruby leg has zero runs: " + leg_name)
        if leg_name.startswith("oracle-"):
            require(entry.get("oracle") is True, "oracle leg is not marked oracle")
            require("--enable-frozen-string-literal" in (entry.get("rubyopt") or ""),
                    "oracle leg lacks frozen-string-literal flag")
        else:
            require(entry.get("oracle") is False, "matrix leg mistakenly marked oracle")
    gem_smoke = verification.get("gem_smoke") or []
    gem_runtimes = sorted(e.get("runtime_version") for e in gem_smoke)
    require(gem_runtimes == sorted(matrix),
            "gem smoke runtimes do not match CRuby matrix")
    for entry in gem_smoke:
        require(entry.get("result") == "PASS", "gem smoke failed")
        require(entry.get("checks_failed") == 0 and entry.get("checks_passed", 0) > 0,
                "gem smoke check counts invalid")
        require(entry.get("package_sha256") == artifacts["dan-%s.gem" % version]["sha256"],
                "gem smoke package sha mismatch")
    native_smoke = verification.get("native_smoke") or []
    native_targets = sorted(e.get("target") for e in native_smoke)
    require(native_targets == sorted(TARGETS),
            "native smoke targets must cover both macos-arm64 and linux-x86_64")
    for entry in native_smoke:
        require(entry.get("result") == "PASS", "native smoke failed")
        require(entry.get("checks_failed") == 0 and entry.get("checks_passed", 0) > 0,
                "native smoke check counts invalid")
        target = entry["target"]
        name = "dan-v%s-%s.tar.gz" % (version, target)
        require(entry.get("package_sha256") == artifacts[name]["sha256"],
                "native smoke package sha mismatch for " + target)
    parity = verification.get("native_parity") or []
    require(sorted(e.get("target") for e in parity) == sorted(TARGETS),
            "native parity must cover both targets")
    for entry in parity:
        require(entry.get("result") == "PASS", "native parity failed")
        require(entry.get("diffs") == 0 and entry.get("compared_files", 0) > 0,
                "native parity comparison invalid")
        require(entry.get("comparisons") == entry.get("compared_files"),
                "native parity comparison count mismatch")
    builds = verification.get("builds") or {}
    require(sorted(builds.keys()) == ["gem", "macos-arm64", "linux-x86_64"]
            or sorted(builds.keys()) == ["gem", "linux-x86_64", "macos-arm64"],
            "build verification records missing")
    boundaries = verification.get("boundaries") or {}
    for surface in ("optional_cruby_mcp", "native_mcp", "live_taisan", "rubygems_org"):
        entry = boundaries.get(surface) or {}
        require(entry.get("status") == "NOT RUN",
                "unverified boundary %s must be recorded as NOT RUN" % surface)
    staging = package.get("staging") or {}
    require(str(staging.get("run_id", "")).isdigit(), "staging run id invalid")
    require(isinstance(staging.get("artifact_name"), str)
            and staging["artifact_name"].startswith("release-staging-"),
            "staging artifact name invalid")
    require(isinstance(staging.get("input_artifacts"), dict)
            and all(k in staging["input_artifacts"] for k in (
                "gem-build", "native-macos-arm64", "native-linux-x86_64")),
            "staging input artifact ids missing")


def cmd_stage(args):
    repo = os.path.abspath(args.repo)
    inputs = os.path.abspath(args.inputs_dir) if args.inputs_dir else None
    require(bool(args.inputs_dir) != bool(args.artifact_root_dir),
            "provide exactly one of --inputs-dir or --artifact-root-dir")
    staging_out = os.path.abspath(args.staging_out)
    evidence_out = os.path.abspath(args.evidence_out)
    require(not os.path.exists(staging_out) or not os.listdir(staging_out),
            "staging-out must be a new or empty directory")
    require(not os.path.exists(evidence_out) or not os.listdir(evidence_out),
            "evidence-out must be a new or empty directory")
    source_commit, source_tree = require_clean_source(repo, args.source_commit)
    require(repo_version(repo) == args.version, "stage version does not match source")
    toolchain_doc, toolchain = load_toolchain(repo)
    notes_rel, notes_bytes = validate_release_notes(repo, args.version)
    require(args.tag == "v" + args.version, "stage tag mismatch")
    require(VERSION_RE.match(args.version) is not None, "invalid version")

    expected_keys = (["gem-build", "native-macos-arm64", "native-linux-x86_64"]
                     + ["cruby-" + v for v in toolchain["matrix"]]
                     + ["oracle-" + toolchain["oracle_version"]])
    artifact_ids = {}
    for item in args.artifact_id or []:
        require("=" in item, "artifact-id must be key=value")
        key, value = item.split("=", 1)
        require(value.strip().isdigit(), "artifact id must be numeric: %s" % item)
        artifact_ids[key] = value.strip()
    artifact_entries_all = []
    if args.artifact_list_json and not args.artifact_root_dir:
        listing = read_json(os.path.abspath(args.artifact_list_json))
        artifacts_list = listing.get("artifacts", listing) if isinstance(listing, dict) else listing
        expected_names = {
            "release-input-%s-%s-%s" % (key, args.run_id, args.run_attempt): key
            for key in expected_keys
        }
        for artifact in artifacts_list:
            artifact_entries_all.append(artifact)
            name = artifact.get("name")
            if name in expected_names:
                key = expected_names[name]
                if artifact.get("expired"):
                    fail("input artifact is expired: " + name)
                require(key not in artifact_ids, "duplicate input artifact: " + name)
                artifact_ids[key] = str(artifact.get("id"))
    if not args.artifact_root_dir:
        missing_ids = [k for k in expected_keys if k not in artifact_ids]
        require(not missing_ids, "missing artifact ids: %r" % missing_ids)

    if args.artifact_root_dir:
        root_dir = os.path.abspath(args.artifact_root_dir)
        require(os.path.isdir(root_dir), "artifact root dir missing")
        require(args.artifact_list_json, "--artifact-root-dir requires --artifact-list-json")
        listing = read_json(os.path.abspath(args.artifact_list_json))
        artifacts_list = listing.get("artifacts", listing) if isinstance(listing, dict) else listing
        selected = {}
        expired_keys = set()
        for artifact in artifacts_list:
            name = str(artifact.get("name") or "")
            for key in expected_keys:
                prefix = "release-input-%s-%s-" % (key, args.run_id)
                if not name.startswith(prefix):
                    continue
                suffix = name[len(prefix):]
                if not suffix.isdigit():
                    continue
                attempt = int(suffix)
                if attempt > int(args.run_attempt):
                    fail("input artifact attempt %d is newer than stage attempt %s" %
                         (attempt, args.run_attempt))
                if bool(artifact.get("expired")):
                    expired_keys.add(key)
                    continue
                entry = {
                    "id": str(artifact.get("id")),
                    "name": name,
                    "attempt": attempt,
                    "expired": False,
                }
                current = selected.get(key)
                if current is None or attempt > current["attempt"]:
                    selected[key] = entry
                elif attempt == current["attempt"]:
                    fail("duplicate input artifact for %s attempt %d" % (key, attempt))
        key_dirs = {}
        artifact_entries = {}
        for key in expected_keys:
            entry = selected.get(key)
            if entry is None:
                if key in expired_keys:
                    fail("input artifact is expired for %s" % key)
                fail("missing artifact ids: %r" % [key])
            path = os.path.join(root_dir, entry["name"], key)
            require(os.path.isdir(path),
                    "downloaded input artifact directory missing: %s (%s)" %
                    (entry["name"], path))
            key_dirs[key] = path
            artifact_entries[key] = entry
            artifact_ids[key] = entry["id"]
    else:
        require(os.path.isdir(inputs), "inputs dir missing")
        key_dirs = {key: os.path.join(inputs, key) for key in expected_keys}
        artifact_entries = {}
        for key in expected_keys:
            require(os.path.isdir(key_dirs[key]),
                    "missing input artifact directory: " + key)
            entry = next((a for a in (artifact_entries_all or [])
                          if str(a.get("id")) == artifact_ids.get(key)), None)
            artifact_entries[key] = {
                "id": artifact_ids.get(key),
                "name": (entry or {}).get("name", "release-input-%s-%s-%s" %
                                          (key, args.run_id, args.run_attempt)),
                "attempt": int(args.run_attempt),
                "expired": False,
            }

    gem_name = "dan-%s.gem" % args.version
    gem_path = os.path.join(key_dirs["gem-build"], gem_name)
    require(os.path.isfile(gem_path), "missing built gem: " + gem_name)
    gem_build = read_json(os.path.join(key_dirs["gem-build"], "build-record.json"))
    artifact_paths = {gem_name: gem_path}
    build_records = {"gem": gem_build}
    for target in TARGETS:
        name = "dan-v%s-%s.tar.gz" % (args.version, target)
        path = os.path.join(key_dirs["native-" + target], name)
        require(os.path.isfile(path), "missing native archive: " + name)
        artifact_paths[name] = path
        build_records[target] = read_json(
            os.path.join(key_dirs["native-" + target], "build-record.json"))
        validate_artifact_content(args.version, target, path)

    artifact_meta = {}
    for name, path in artifact_paths.items():
        require(os.path.isfile(path) and not os.path.islink(path), "artifact not regular: " + name)
        artifact_meta[name] = {"size": os.path.getsize(path), "sha256": sha256_file(path)}
    checksum_bytes = checksum_file_content(artifact_meta)

    # Validate build records.
    for kind, rec in build_records.items():
        require(rec.get("schema") == BUILD_SCHEMA, "build record schema mismatch: %s" % kind)
        require(rec.get("source_commit") == source_commit,
                "build record source_commit mismatch: %s" % kind)
        require(rec.get("source_tree") == source_tree,
                "build record source_tree mismatch: %s" % kind)
        require(rec.get("toolchain_sha256") == toolchain["sha256"],
                "build record toolchain sha mismatch: %s" % kind)
        require(rec.get("version") == args.version, "build record version mismatch: %s" % kind)
        record_key = "gem-build" if kind == "gem" else "native-" + kind
        expected_attempt = artifact_entries[record_key]["attempt"]
        require(str(rec.get("run_id")) == str(args.run_id)
                and str(rec.get("run_attempt")) == str(expected_attempt),
                "build record run id/attempt mismatch: %s" % kind)
        spinel_pin = rec.get("spinel_pin") or {}
        require(spinel_pin.get("commit") == toolchain["spinel"]["commit"]
                and spinel_pin.get("tag") == toolchain["spinel"]["tag"],
                "build record spinel pin mismatch: %s" % kind)
        rec_art = rec.get("artifact") or {}
        if kind == "gem":
            expected_name = gem_name
        else:
            expected_name = "dan-v%s-%s.tar.gz" % (args.version, kind)
        require(rec_art.get("name") == expected_name,
                "build record artifact name mismatch: %s" % kind)
        require(rec_art.get("sha256") == artifact_meta[expected_name]["sha256"]
                and rec_art.get("size") == artifact_meta[expected_name]["size"],
                "build record artifact bytes mismatch: %s" % kind)
        if kind == "gem":
            meta = rec.get("gem_metadata") or {}
            require(meta.get("version") == args.version, "gem metadata version mismatch")
            require(meta.get("runtime_dependencies") == [], "gem has runtime dependencies")
            require(all(not forbidden_gem_content(c) for c in (meta.get("contents") or [])),
                    "gem metadata contents include forbidden files")
        else:
            prov = rec.get("package_provenance") or {}
            require(prov.get("schema") == "dan.distribution-provenance/v1",
                    "native build package provenance schema mismatch")
            spinel_prov = prov.get("spinel") or {}
            require(spinel_prov.get("commit") == toolchain["spinel"]["commit"]
                    and spinel_prov.get("tag") == toolchain["spinel"]["tag"],
                    "native package provenance spinel pin mismatch")
            validate_package_spinel_build(spinel_prov, toolchain_doc, kind)

    # Validate verification records.
    cruby_records = []
    for version in toolchain["matrix"]:
        rec = read_json(os.path.join(key_dirs["cruby-" + version],
                                     "verification-regression.json"))
        require(rec.get("kind") == "cruby-regression"
                and rec.get("leg") == "cruby-" + version,
                "unexpected cruby regression record for " + version)
        require(rec.get("source_commit") == source_commit
                and rec.get("version") == args.version,
                "cruby regression provenance mismatch for " + version)
        require(rec.get("runtime_version") == version,
                "cruby regression runtime version mismatch for " + version)
        require(rec.get("result") == "PASS", "cruby regression failed for " + version)
        cruby_records.append(rec)
    oracle_leg = "oracle-" + toolchain["oracle_version"]
    oracle_rec = read_json(os.path.join(key_dirs[oracle_leg], "verification-regression.json"))
    require(oracle_rec.get("kind") == "cruby-regression"
            and oracle_rec.get("leg") == oracle_leg,
            "unexpected oracle regression record")
    require(oracle_rec.get("source_commit") == source_commit
            and oracle_rec.get("version") == args.version,
            "oracle regression provenance mismatch")
    require(oracle_rec.get("runtime_version") == toolchain["oracle_version"],
            "oracle regression runtime mismatch")
    require(oracle_rec.get("oracle") is True
            and all(flag in (oracle_rec.get("rubyopt") or "")
                    for flag in toolchain["oracle_flags"]),
            "oracle regression flags mismatch")
    require(oracle_rec.get("result") == "PASS", "oracle regression failed")
    cruby_records.append(oracle_rec)

    gem_smoke = []
    for version in toolchain["matrix"]:
        rec = read_json(os.path.join(key_dirs["cruby-" + version],
                                     "verification-gem-smoke.json"))
        require(rec.get("kind") == "gem-smoke" and rec.get("leg") == "gem-" + version,
                "unexpected gem smoke record for " + version)
        require(rec.get("result") == "PASS", "gem smoke failed for " + version)
        require(rec.get("source_commit") == source_commit
                and rec.get("version") == args.version
                and rec.get("runtime_version") == version,
                "gem smoke provenance mismatch for " + version)
        require(rec.get("package_sha256") == artifact_meta[gem_name]["sha256"],
                "gem smoke package sha mismatch for " + version)
        gem_smoke.append(rec)

    native_smoke = []
    native_parity = []
    for target in TARGETS:
        rec = read_json(os.path.join(key_dirs["native-" + target],
                                     "verification-smoke.json"))
        require(rec.get("kind") == "native-smoke" and rec.get("target") == target,
                "unexpected native smoke record for " + target)
        require(rec.get("result") == "PASS", "native smoke failed for " + target)
        require(rec.get("source_commit") == source_commit
                and rec.get("version") == args.version,
                "native smoke provenance mismatch for " + target)
        name = "dan-v%s-%s.tar.gz" % (args.version, target)
        require(rec.get("package_sha256") == artifact_meta[name]["sha256"],
                "native smoke package sha mismatch for " + target)
        native_smoke.append(rec)
        prec = read_json(os.path.join(key_dirs["native-" + target],
                                      "verification-parity.json"))
        require(prec.get("kind") == "native-parity" and prec.get("target") == target,
                "unexpected native parity record for " + target)
        require(prec.get("result") == "PASS", "native parity failed for " + target)
        require(prec.get("source_commit") == source_commit
                and prec.get("version") == args.version,
                "native parity provenance mismatch for " + target)
        native_parity.append(prec)

    # Verify all types of verification records report PASS no failures.
    for rec in cruby_records + gem_smoke + native_smoke + native_parity:
        require(rec.get("result") == "PASS", "verification record not PASS")

    os.makedirs(os.path.join(staging_out, "dist"), exist_ok=False)
    dist = os.path.join(staging_out, "dist")
    for name, path in artifact_paths.items():
        dest = os.path.join(dist, name)
        shutil.copyfile(path, dest)
        require(sha256_file(dest) == artifact_meta[name]["sha256"],
                "staged artifact changed while copying: " + name)
    artifact_meta["SHA256SUMS"] = {
        "size": len(checksum_bytes), "sha256": sha256_bytes(checksum_bytes)}
    with open(os.path.join(dist, "SHA256SUMS"), "wb") as fh:
        fh.write(checksum_bytes)
    require(sha256_file(os.path.join(dist, "SHA256SUMS")) == artifact_meta["SHA256SUMS"]["sha256"],
            "staged SHA256SUMS changed while writing")

    ev_index, ev_index_sha = collect_evidence(key_dirs, evidence_out, args.version, source_commit)

    artifact_ids_for_package = dict(artifact_ids)
    staging_artifact_name = "release-staging-%s-%s" % (args.run_id, args.run_attempt)
    evidence_artifact_name = "release-verification-evidence-%s-%s" % (
        args.run_id, args.run_attempt)
    package = {
        "schema": APPROVAL_SCHEMA,
        "created_at": utc_string(now_utc(args.now)),
        "version": args.version,
        "tag": args.tag,
        "source_commit": source_commit,
        "source_tree": source_tree,
        "publication_eligible": not bool(args.candidate_override),
        "eligibility_reasons": (["candidate-override-dry-run"] if args.candidate_override else []),
        "staging": {
            "workflow": ".github/workflows/release-candidate.yml",
            "run_id": str(args.run_id),
            "run_attempt": str(args.run_attempt),
            "run_url": args.run_url,
            "ref": args.ref,
            "event": args.event_name,
            "github_sha": args.github_sha,
            "artifact_name": staging_artifact_name,
            "evidence_artifact_name": evidence_artifact_name,
            "input_artifacts": artifact_ids_for_package,
            "input_artifact_details": artifact_entries,
        },
        "source": {
            "commit": source_commit,
            "tree": source_tree,
            "dirty": 0,
            "toolchain": {"path": "toolchain.json", "sha256": toolchain["sha256"]},
            "spinel_pin": {
                "tag": toolchain["spinel"]["tag"],
                "commit": toolchain["spinel"]["commit"],
                "targets": list(TARGETS),
                "binary_sha256": toolchain["spinel"]["binary_sha256"],
            },
            "ruby": {
                "compatibility_matrix": toolchain["matrix"],
                "oracle": {"version": toolchain["oracle_version"],
                           "flags": toolchain["oracle_flags"]},
            },
        },
        "artifacts": artifact_meta,
        "checksum_file": {
            "name": "SHA256SUMS",
            "content": checksum_bytes.decode("utf-8"),
        },
        "release_notes": {
            "path": notes_rel,
            "sha256": sha256_bytes(notes_bytes),
        },
        "verification": {
            "cruby_regression": cruby_records,
            "gem_smoke": gem_smoke,
            "native_smoke": native_smoke,
            "native_parity": native_parity,
            "builds": build_records,
            "boundaries": {
                "optional_cruby_mcp": {
                    "status": "NOT RUN",
                    "reason": "optional CRuby MCP surface is not exercised by the release-candidate workflow",
                },
                "native_mcp": {
                    "status": "NOT RUN",
                    "reason": "optional native MCP artifact remains NOT RUN",
                },
                "live_taisan": {
                    "status": "NOT RUN",
                    "reason": "live Taisan launcher/admission E2E is not run; only deterministic selector fixtures run in parity legs",
                },
                "rubygems_org": {
                    "status": "NOT RUN",
                    "reason": "RubyGems.org publication is out of scope; GitHub Releases only",
                },
            },
            "evidence": {
                "artifact_name": evidence_artifact_name,
                "index_sha256": ev_index_sha,
                "files_count": len(ev_index["files"]),
            },
        },
    }
    package["approval_digest"] = compute_approval_digest(package)
    validate_approval_package(package)
    write_json(os.path.join(staging_out, "approval-package.json"), package)
    print(json.dumps({
        "schema": "dan.release-staging-result/v1",
        "approval_digest": package["approval_digest"],
        "publication_eligible": package["publication_eligible"],
        "artifact_names": sorted(artifact_meta.keys()),
        "evidence_artifact_name": evidence_artifact_name,
        "staging_artifact_name": staging_artifact_name,
    }, sort_keys=True, separators=(",", ":")))
    return 0


def verify_staging_dir(staging_dir, version, tag, source_commit,
                       require_eligible=False, authorization=None,
                       staging_run_id=None, staging_artifact_name=None):
    staging_dir = os.path.abspath(staging_dir)
    require(os.path.isdir(staging_dir), "staging directory missing")
    package_path = os.path.join(staging_dir, "approval-package.json")
    dist = os.path.join(staging_dir, "dist")
    require(os.path.isfile(package_path) and not os.path.islink(package_path),
            "approval-package.json missing")
    require(os.path.isdir(dist) and not os.path.islink(dist), "dist directory missing")
    entries = sorted(os.listdir(staging_dir))
    require(entries == ["approval-package.json", "dist"],
            "staging directory contains unexpected entries: %r" % entries)
    package = read_json(package_path)
    validate_approval_package(package, require_eligible=require_eligible)
    require(package.get("version") == version, "staging version mismatch")
    require(package.get("tag") == tag, "staging tag mismatch")
    require(package.get("source_commit") == source_commit,
            "staging source_commit mismatch")
    if staging_run_id is not None:
        require(str(package["staging"].get("run_id")) == str(staging_run_id),
                "staging run id differs from approval package")
    if staging_artifact_name is not None:
        require(package["staging"].get("artifact_name") == staging_artifact_name,
                "staging artifact name differs from approval package")
    require(sorted(os.listdir(dist)) == expected_staging_names(version),
            "staged dist contains unexpected or missing files")
    artifacts = package["artifacts"]
    for name in expected_staging_names(version):
        path = os.path.join(dist, name)
        require(os.path.isfile(path) and not os.path.islink(path),
                "staged file missing or not regular: " + name)
        require(os.path.getsize(path) == artifacts[name]["size"],
                "staged size mismatch: " + name)
        require(sha256_file(path) == artifacts[name]["sha256"],
                "staged sha mismatch: " + name)
    checksum_path = os.path.join(dist, "SHA256SUMS")
    require(read_bytes(checksum_path) == checksum_file_content(artifacts),
            "staged SHA256SUMS content mismatch")
    require(package.get("checksum_file", {}).get("content") ==
            read_bytes(checksum_path).decode("utf-8"),
            "approval package checksum content mismatch")
    if authorization is not None:
        expected = "authorize-release %s %s %s" % (
            tag, source_commit, package["approval_digest"])
        require(authorization == expected,
                "authorization mismatch: expected %r" % expected)
    return package, dist


def cmd_verify_staging(args):
    package, _dist = verify_staging_dir(
        args.staging, args.version, args.tag, args.source_commit,
        require_eligible=bool(args.require_publication_eligible),
        authorization=args.authorization,
        staging_run_id=args.staging_run_id,
        staging_artifact_name=args.staging_artifact_name)
    print(json.dumps({
        "schema": "dan.release-staging-verification/v1",
        "result": "PASS",
        "approval_digest": package["approval_digest"],
        "publication_eligible": package["publication_eligible"],
    }, sort_keys=True, separators=(",", ":")))
    return 0


# --------------------------------------------------------------------------
# publish-draft / verify-release
# --------------------------------------------------------------------------

def verify_repo_matches_package(repo, package):
    repo = os.path.abspath(repo)
    source_commit = package["source_commit"]
    require_clean_source(repo, source_commit)
    require(repo_version(repo) == package["version"], "repo version mismatch")
    toolchain_doc, toolchain = load_toolchain(repo)
    require(toolchain["sha256"] == package["source"]["toolchain"]["sha256"],
            "toolchain.json changed since staging")
    require(toolchain["spinel"]["commit"] == package["source"]["spinel_pin"]["commit"]
            and toolchain["spinel"]["tag"] == package["source"]["spinel_pin"]["tag"],
            "Spinel pin changed since staging")
    require(toolchain["matrix"] == package["source"]["ruby"]["compatibility_matrix"],
            "CRuby matrix changed since staging")
    notes_rel, notes_bytes = validate_release_notes(repo, package["version"])
    require(notes_rel == package["release_notes"]["path"],
            "release notes path changed since staging")
    require(sha256_bytes(notes_bytes) == package["release_notes"]["sha256"],
            "release notes changed since staging")
    return notes_bytes.decode("utf-8")


def asset_digest_matches(asset, expected_sha):
    digest = asset.get("digest")
    if not isinstance(digest, str):
        return False
    match = GITHUB_DIGEST_RE.match(digest)
    return match is not None and match.group(1) == expected_sha


def cmd_publish_draft(args):
    authorization = args.authorization or os.environ.get("RELEASE_AUTHORIZATION", "")
    package, dist = verify_staging_dir(
        args.staging, args.version, args.tag, args.source_commit,
        require_eligible=True,
        authorization=authorization,
        staging_run_id=args.staging_run_id,
        staging_artifact_name=args.staging_artifact_name)
    require(args.execute, "publish-draft requires explicit --execute")
    notes_text = verify_repo_matches_package(args.repo, package)
    artifacts = package["artifacts"]
    expected_names = expected_asset_names(package["version"])
    all_expected = sorted(expected_names + ["SHA256SUMS"])
    api = GitHubAPI(args.repository, token=os.environ.get(args.token_env, ""),
                    api_base=args.api_base_url, uploads_base=args.uploads_base_url,
                    state_path=args.api_state)
    tag = args.tag
    source_commit = args.source_commit

    # Check existing release state before any tag mutation so a refusal
    # (published release, orphan draft or mismatch) never creates/moves a tag.
    release = api.get_release_by_tag(tag)
    tag_ref = api.get_ref(tag)
    if release is not None:
        require(release.get("draft") is True,
                "existing published release for %s; refusing to overwrite" % tag)
        require(release.get("tag_name") == tag, "existing draft tag mismatch")
        require(release.get("name") == "Dan %s" % tag,
                "existing draft name mismatch; refusing to overwrite")
        require((release.get("body") or "") == notes_text,
                "existing draft release notes differ; refusing to overwrite")
        require(tag_ref is not None,
                "existing draft release has no matching annotated tag; refusing to create one")
        release_action = "resumed"
    else:
        release_action = "created"

    if tag_ref is not None:
        obj = tag_ref.get("object") or {}
        require(obj.get("type") == "tag",
                "existing tag %s is lightweight; refusing to move or reuse" % tag)
        tag_obj = api.get_tag(obj.get("sha"))
        require(tag_obj.get("tag") == tag, "existing tag object name mismatch")
        target = tag_obj.get("object") or {}
        require(target.get("type") == "commit" and target.get("sha") == source_commit,
                "existing tag %s points at %r instead of %s" %
                (tag, target.get("sha"), source_commit))
        tag_sha = obj["sha"]
        tag_action = "reused"
    else:
        tag_obj = api.create_tag(tag, "Dan %s\n" % tag, source_commit)
        tag_sha = tag_obj["sha"]
        try:
            api.create_ref("refs/tags/" + tag, tag_sha)
        except ConflictError:
            ref = api.get_ref(tag)
            require(ref is not None, "tag ref creation conflict but ref missing")
            require((ref.get("object") or {}).get("sha") == tag_sha,
                    "tag ref creation conflict with different tag object")
        tag_action = "created"

    if release is None:
        release = api.create_release(
            tag, name="Dan %s" % tag, body=notes_text, draft=True,
            prerelease=False, target_commitish=source_commit)
        require(release.get("draft") is True, "created release is not a draft")
    release_id = release["id"]

    existing_assets = {a.get("name"): a for a in api.list_release_assets(release_id)}
    unknown = sorted(set(existing_assets.keys()) - set(all_expected))
    require(not unknown, "draft release has unexpected assets: %r" % unknown)
    for name, asset in existing_assets.items():
        meta = artifacts[name]
        require(int(asset.get("size", -1)) == meta["size"],
                "existing draft asset size mismatch: " + name)
        require(asset_digest_matches(asset, meta["sha256"]),
                "existing draft asset digest mismatch: " + name)

    uploaded = []
    for name in all_expected:
        if name in existing_assets:
            continue
        data = read_bytes(os.path.join(dist, name))
        require(sha256_bytes(data) == artifacts[name]["sha256"],
                "staged bytes changed before upload: " + name)
        asset = api.upload_asset(release_id, name, data)
        require(asset.get("name") == name, "uploaded asset name mismatch: " + name)
        require(int(asset.get("size", -1)) == artifacts[name]["size"],
                "uploaded asset size mismatch: " + name)
        require(asset_digest_matches(asset, artifacts[name]["sha256"]),
                "uploaded asset digest mismatch: " + name)
        uploaded.append(name)

    final_assets = api.list_release_assets(release_id)
    final_by_name = {a.get("name"): a for a in final_assets}
    require(sorted(final_by_name.keys()) == all_expected,
            "final draft release asset set mismatch")
    for name, asset in final_by_name.items():
        meta = artifacts[name]
        require(int(asset.get("size", -1)) == meta["size"],
                "final draft asset size mismatch: " + name)
        require(asset_digest_matches(asset, meta["sha256"]),
                "final draft asset digest mismatch: " + name)

    result = {
        "schema": "dan.release-draft-result/v1",
        "result": "PASS",
        "version": package["version"],
        "tag": tag,
        "tag_object_sha256": tag_sha,
        "tag_action": tag_action,
        "release_id": release_id,
        "release_action": release_action,
        "release_draft": True,
        "release_url": release.get("html_url"),
        "approval_digest": package["approval_digest"],
        "assets": {
            name: {
                "id": final_by_name[name].get("id"),
                "size": final_by_name[name].get("size"),
                "sha256": artifacts[name]["sha256"],
            } for name in sorted(all_expected)
        },
        "final_published": False,
        "published_at": utc_string(now_utc(args.now)),
    }
    if args.output:
        write_json(args.output, result)
    print(json.dumps(result, sort_keys=True, separators=(",", ":")))
    return 0


def cmd_verify_release(args):
    package = read_json(args.approval_package)
    validate_approval_package(package)
    require(package.get("version") == args.version
            and package.get("tag") == args.tag
            and package.get("source_commit") == args.source_commit,
            "approval package does not match requested version/tag/source commit")
    if args.repo:
        verify_repo_matches_package(args.repo, package)
    api = GitHubAPI(args.repository, token=os.environ.get(args.token_env, ""),
                    api_base=args.api_base_url, state_path=args.api_state)
    tag_ref = api.get_ref(args.tag)
    require(tag_ref is not None, "tag ref missing: " + args.tag)
    obj = tag_ref.get("object") or {}
    require(obj.get("type") == "tag", "tag is not annotated: " + args.tag)
    tag_obj = api.get_tag(obj.get("sha"))
    require(tag_obj.get("tag") == args.tag, "tag object name mismatch")
    target = tag_obj.get("object") or {}
    require(target.get("type") == "commit" and target.get("sha") == args.source_commit,
            "annotated tag target mismatch")
    release = api.get_release_by_tag(args.tag)
    require(release is not None, "release missing for " + args.tag)
    expect_draft = args.expect == "draft"
    require(bool(release.get("draft")) == expect_draft,
            "release draft state mismatch: expected %s" % args.expect)
    require(release.get("tag_name") == args.tag, "release tag mismatch")
    require(release.get("name") == "Dan %s" % args.tag, "release name mismatch")
    body = release.get("body") or ""
    require(sha256_bytes(body.encode("utf-8")) == package["release_notes"]["sha256"],
            "release notes body hash mismatch")
    artifacts = package["artifacts"]
    expected = expected_staging_names(args.version)
    assets = {a.get("name"): a for a in api.list_release_assets(release["id"])}
    require(sorted(assets.keys()) == expected,
            "release assets differ from expected set: %r" % sorted(assets.keys()))
    for name, asset in assets.items():
        meta = artifacts[name]
        require(int(asset.get("size", -1)) == meta["size"],
                "release asset size mismatch: " + name)
        require(asset_digest_matches(asset, meta["sha256"]),
                "release asset digest mismatch: " + name)
    download_dir = os.path.abspath(args.download_dir)
    require(os.path.isdir(download_dir), "download dir missing: " + download_dir)
    entries = sorted(os.listdir(download_dir))
    require(entries == expected,
            "downloaded asset files differ from expected set: %r" % entries)
    for name in expected:
        path = os.path.join(download_dir, name)
        require(os.path.isfile(path) and not os.path.islink(path),
                "downloaded file not regular: " + name)
        require(os.path.getsize(path) == artifacts[name]["size"],
                "downloaded file size mismatch: " + name)
        require(sha256_file(path) == artifacts[name]["sha256"],
                "downloaded file sha mismatch: " + name)
    require(read_bytes(os.path.join(download_dir, "SHA256SUMS")) ==
            checksum_file_content(artifacts),
            "downloaded SHA256SUMS differs from approval package")
    result = {
        "schema": "dan.release-verification-result/v1",
        "result": "PASS",
        "version": args.version,
        "tag": args.tag,
        "tag_object_sha256": obj["sha"],
        "tag_target": args.source_commit,
        "release_id": release["id"],
        "release_state": args.expect,
        "release_url": release.get("html_url"),
        "approval_digest": package["approval_digest"],
        "assets_verified": expected,
        "verification_scope": (
            "annotated tag target, release notes/body, release asset metadata, "
            "downloaded asset bytes and SHA256SUMS"),
        "smoke_surfaces": "NOT RUN by verify-release; run documented post-publication smoke separately",
    }
    if args.output:
        write_json(args.output, result)
    print(json.dumps(result, sort_keys=True, separators=(",", ":")))
    return 0


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def build_parser():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="command", required=True)

    v = sub.add_parser("validate")
    v.add_argument("--repo", required=True)
    v.add_argument("--version", required=True)
    v.add_argument("--tag", required=True)
    v.add_argument("--source-commit", required=True)
    v.add_argument("--mode", choices=["dry-run", "release-draft"], default="dry-run")
    v.add_argument("--candidate-override", action="store_true")
    v.add_argument("--ref", required=True)
    v.add_argument("--event-name", required=True)
    v.add_argument("--github-sha", required=True)
    v.add_argument("--repository", default="ttbc-dev/dan")
    v.add_argument("--api-base-url", default="https://api.github.com")
    v.add_argument("--api-state", default=None)
    v.add_argument("--token-env", default="GH_TOKEN")
    v.add_argument("--staging-run-id", default=None)
    v.add_argument("--staging-artifact-name", default=None)
    v.add_argument("--max-staging-age-hours", type=float, default=168.0)
    v.add_argument("--now", default=None)
    v.add_argument("--output", default=None)

    b = sub.add_parser("record-build")
    b.add_argument("--repo", required=True)
    b.add_argument("--kind", choices=["gem", "native"], required=True)
    b.add_argument("--version", required=True)
    b.add_argument("--source-commit", required=True)
    b.add_argument("--artifact", required=True)
    b.add_argument("--target", default=None)
    b.add_argument("--compiler-build-info", default=None)
    b.add_argument("--ruby", default=None)
    b.add_argument("--run-id", default=None)
    b.add_argument("--run-attempt", default=None)
    b.add_argument("--run-url", default=None)
    b.add_argument("--now", default=None)
    b.add_argument("--out", required=True)

    rv = sub.add_parser("record-verification")
    rv.add_argument("--kind", choices=[
        "cruby-regression", "gem-smoke", "native-smoke", "native-parity"], required=True)
    rv.add_argument("--version", required=True)
    rv.add_argument("--source-commit", required=True)
    rv.add_argument("--out", required=True)
    rv.add_argument("--leg", default=None)
    rv.add_argument("--matrix", default="")
    rv.add_argument("--ruby-version", default=None)
    rv.add_argument("--ruby-version-output", default=None)
    rv.add_argument("--log", default=None)
    rv.add_argument("--oracle", action="store_true")
    rv.add_argument("--rubyopt", default="")
    rv.add_argument("--smoke-dir", default=None)
    rv.add_argument("--package-sha256", default=None)
    rv.add_argument("--runtime", default=None)
    rv.add_argument("--target", default=None)
    rv.add_argument("--oracle-dir", default=None)
    rv.add_argument("--native-dir", default=None)
    rv.add_argument("--comparison-log", default=None)
    rv.add_argument("--now", default=None)

    s = sub.add_parser("stage")
    s.add_argument("--repo", required=True)
    s.add_argument("--version", required=True)
    s.add_argument("--tag", required=True)
    s.add_argument("--source-commit", required=True)
    s.add_argument("--inputs-dir", default=None)
    s.add_argument("--artifact-root-dir", default=None)
    s.add_argument("--staging-out", required=True)
    s.add_argument("--evidence-out", required=True)
    s.add_argument("--run-id", required=True)
    s.add_argument("--run-attempt", required=True)
    s.add_argument("--run-url", required=True)
    s.add_argument("--ref", required=True)
    s.add_argument("--event-name", required=True)
    s.add_argument("--github-sha", required=True)
    s.add_argument("--candidate-override", action="store_true")
    s.add_argument("--artifact-id", action="append", default=[])
    s.add_argument("--artifact-list-json", default=None)
    s.add_argument("--now", default=None)

    vs = sub.add_parser("verify-staging")
    vs.add_argument("--staging", required=True)
    vs.add_argument("--version", required=True)
    vs.add_argument("--tag", required=True)
    vs.add_argument("--source-commit", required=True)
    vs.add_argument("--require-publication-eligible", action="store_true")
    vs.add_argument("--authorization", default=None)
    vs.add_argument("--staging-run-id", default=None)
    vs.add_argument("--staging-artifact-name", default=None)

    pd = sub.add_parser("publish-draft")
    pd.add_argument("--staging", required=True)
    pd.add_argument("--repo", required=True)
    pd.add_argument("--version", required=True)
    pd.add_argument("--tag", required=True)
    pd.add_argument("--source-commit", required=True)
    pd.add_argument("--staging-run-id", required=True)
    pd.add_argument("--staging-artifact-name", required=True)
    pd.add_argument("--authorization", default="")
    pd.add_argument("--repository", default="ttbc-dev/dan")
    pd.add_argument("--api-base-url", default="https://api.github.com")
    pd.add_argument("--uploads-base-url", default="https://uploads.github.com")
    pd.add_argument("--api-state", default=None)
    pd.add_argument("--token-env", default="GH_TOKEN")
    pd.add_argument("--execute", action="store_true")
    pd.add_argument("--output", default=None)
    pd.add_argument("--now", default=None)

    vr = sub.add_parser("verify-release")
    vr.add_argument("--approval-package", required=True)
    vr.add_argument("--version", required=True)
    vr.add_argument("--tag", required=True)
    vr.add_argument("--source-commit", required=True)
    vr.add_argument("--repo", default=None)
    vr.add_argument("--repository", default="ttbc-dev/dan")
    vr.add_argument("--api-base-url", default="https://api.github.com")
    vr.add_argument("--api-state", default=None)
    vr.add_argument("--token-env", default="GH_TOKEN")
    vr.add_argument("--expect", choices=["draft", "published"], required=True)
    vr.add_argument("--download-dir", required=True)
    vr.add_argument("--output", default=None)
    return p


def main(argv=None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if args.command == "validate":
            return cmd_validate(args)
        if args.command == "record-build":
            return cmd_record_build(args)
        if args.command == "record-verification":
            return cmd_record_verification(args)
        if args.command == "stage":
            return cmd_stage(args)
        if args.command == "verify-staging":
            return cmd_verify_staging(args)
        if args.command == "publish-draft":
            return cmd_publish_draft(args)
        if args.command == "verify-release":
            return cmd_verify_release(args)
        parser.error("unknown command")
        return 2
    except UsageError as exc:
        print("usage error: %s" % exc, file=sys.stderr)
        return 64
    except Refusal as exc:
        print("FAIL: %s" % exc, file=sys.stderr)
        return 65
    except (ConflictError, ApiError) as exc:
        print("FAIL: %s" % exc, file=sys.stderr)
        return 69
    except Exception as exc:
        print("FAIL: %s: %s" % (type(exc).__name__, exc), file=sys.stderr)
        return 70


if __name__ == "__main__":
    sys.exit(main())
