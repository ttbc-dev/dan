#!/usr/bin/env python3
"""Clean-environment smoke test for Dan distribution packages.

Modes:
  native: extract the actual native tar.gz archive, run dan/dan-selector from
          an isolated directory with env -i (and optionally bubblewrap hiding
          the host Ruby executable/stdlib), and run the verification-only
          github-smoke driver compiled from the same source/pin.
  gem:    inspect the actual .gem, install it into an isolated GEM_HOME and
          HOME, and run the installed dan/dan-selector and gem GitHub adapter
          smoke script without the development checkout on the load path.

Inputs for selection/Taisan smoke checks are staged into a temporary
directory; package executions run from cwd=/ with no BUNDLE_GEMFILE/RUBYLIB
and no repository paths on PATH, and only absolute staged-input paths are
passed to the package.

Usage:
  python3 smoke_distribution.py --mode native --target TARGET --package PATH
      --github-driver PATH [--mask-ruby] --outdir DIR --repo DIR < token
  python3 smoke_distribution.py --mode gem --package PATH --ruby PATH
      --outdir DIR --repo DIR < token
"""

import argparse
import atexit
import glob
import hashlib
import io
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import tarfile

EXPECTED_DIGESTS = {
    "0.1.0": "fdb9504de90a8cfb7768db38c90302c17273f795431dabd9a502883fc9d4142c",
    "0.1.1": "c2422cb4a2113f7578eb1846eea082091693abb97cfd7fd8f9f0ec33f870ca83",
    "0.1.2": "c7a5a5cec434505ccd9af8f0cdcb23f5c0216f15d99a50a697e1464710fed074",
}
EXPECTED_CANDIDATES = [
    "I_crit", "I_explicit", "I_feat", "I_ready_dep", "I_bug_outside", "I_bug_second"
]
SELECTOR_CANDIDATE_KEY = "a49da6a1b3afb4329ffc90ba2e6a92eb3b8aa247dda2d99e3125368e2d04bd5d"
SELECTOR_SCHEMA_NAMES = [
    "dan.config.v1.schema.json",
    "dan.rule.v1.schema.json",
    "dan.selection-record.v1.schema.json",
    "dan.selector-policy.v1.schema.json",
    "dan.snapshot.v1.schema.json",
    "taisan.selector-protocol.v1.schema.json",
]
GITHUB_SUMMARY_KEYS = [
    "status", "complete", "coverage", "issues_count",
    "dependencies_count", "digest", "schema_valid", "token_leaked",
]
FORBIDDEN_GEM_PREFIXES = (
    "test/",
    "experiments/",
    ".github/",
    "docs/results/",
    "docs/pins/",
    "docs/examples/",
)
FORBIDDEN_GEM_FILES = (
    "docs/spinel-upstream-tracker.md",
    "Gemfile",
    "dan.gemspec",
    "Rakefile",
)
GENERIC_INTERNAL_RELEASE_DOC_RE = re.compile(
    r"^docs/(?:release|distribution)-v[0-9][^/]*\.md$")
PROJECT_LEGAL_FILES = [
    "LICENSE-MIT",
    "LICENSE-APACHE",
    "NOTICE",
    "THIRD_PARTY.md",
]
THIRD_PARTY_LICENSE_FILES = [
    "licenses/spinel-MIT.txt",
    "licenses/mruby-MIT.txt",
    "licenses/ruby-json-COPYING.txt",
    "licenses/ruby-json-BSDL.txt",
    "licenses/ruby-json-LEGAL.txt",
    "licenses/taisan-MIT.txt",
    "licenses/taisan-Apache-2.0.txt",
]
LEGAL_FILES = PROJECT_LEGAL_FILES + THIRD_PARTY_LICENSE_FILES
TOOL_TIMEOUT = 60


def read_github_credential():
    """Read the one-line GitHub credential from stdin and detach stdin."""
    line = ""
    try:
        if sys.stdin is not None:
            line = sys.stdin.readline()
    except OSError:
        line = ""
    token = (line or "").strip()
    try:
        devnull_fd = os.open(os.devnull, os.O_RDONLY)
        try:
            os.dup2(devnull_fd, 0)
        finally:
            if devnull_fd != 0:
                os.close(devnull_fd)
    except OSError:
        pass
    return token


class SmokeError(Exception):
    pass


class Harness:
    def __init__(self, outdir):
        self.outdir = outdir
        self.failed = False
        self.smoke_path = os.path.join(outdir, "smoke.txt")
        with open(self.smoke_path, "w", encoding="utf-8") as f:
            f.write("")

    def line(self, text):
        with open(self.smoke_path, "a", encoding="utf-8") as f:
            f.write(text + "\n")
        print(text)

    def pass_(self, name):
        self.line("PASS " + name)

    def fail(self, name, detail):
        self.failed = True
        message = "FAIL " + name + ": " + detail
        self.line(message)

    def check(self, name, condition, detail="condition failed"):
        if condition:
            self.pass_(name)
        else:
            self.fail(name, detail)

    def finish(self):
        self.line("exit=" + ("1" if self.failed else "0"))
        return 1 if self.failed else 0


def require(condition, message):
    if not condition:
        raise SmokeError(message)


def forbidden_gem_content(item):
    if any(item.startswith(prefix) for prefix in FORBIDDEN_GEM_PREFIXES):
        return True
    if item in FORBIDDEN_GEM_FILES:
        return True
    if GENERIC_INTERNAL_RELEASE_DOC_RE.match(item):
        return True
    if item == "github-smoke" or item.startswith("rules/"):
        return True
    return False


def package_version_from_path(path):
    base = os.path.basename(path)
    match = re.fullmatch(
        r"dan-v([0-9]+\.[0-9]+\.[0-9]+)-(?:macos-arm64|linux-x86_64)\.tar\.gz",
        base)
    if not match:
        match = re.fullmatch(r"dan-([0-9]+\.[0-9]+\.[0-9]+)\.gem", base)
    require(match is not None,
            "package filename does not carry a Dan release version: " + base)
    return match.group(1)


def expected_selection_digest(version):
    require(version in EXPECTED_DIGESTS,
            "no expected selection digest for Dan %s" % version)
    return EXPECTED_DIGESTS[version]


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def read_json(path):
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)


def validate_scratch_dir(helper, label, path, repo):
    proc = subprocess.run(
        ["bash", "-c", '. "$1"; validate_safe_scratch_dir "$2" "$3" "$4"',
         "_", helper, label, path, repo],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
    )
    if proc.returncode != 0:
        raise SystemExit(proc.stderr.strip() or ("invalid %s path" % label))


def run_capture(h, name, argv, env, expected=0, stdin_bytes=None,
                stdin_path=None, allow_success_stderr=False):
    out_path = os.path.join(h.outdir, name + ".stdout")
    err_path = os.path.join(h.outdir, name + ".stderr")
    rc_path = os.path.join(h.outdir, name + ".rc")
    fin = None
    try:
        with open(out_path, "wb") as out, open(err_path, "wb") as err:
            kwargs = {
                "cwd": "/",
                "env": env,
                "stdout": out,
                "stderr": err,
                "timeout": TOOL_TIMEOUT,
            }
            if stdin_bytes is not None:
                kwargs["input"] = stdin_bytes
            elif stdin_path is not None:
                fin = open(stdin_path, "rb")
                kwargs["stdin"] = fin
            else:
                kwargs["stdin"] = subprocess.DEVNULL
            try:
                proc = subprocess.run(argv, **kwargs)
                rc = proc.returncode
            except subprocess.TimeoutExpired:
                err.write(("timeout after %ss\n" % TOOL_TIMEOUT).encode())
                rc = 124
    finally:
        if fin is not None:
            fin.close()
    with open(rc_path, "w", encoding="utf-8") as f:
        f.write(str(rc) + "\n")
    with open(out_path, "rb") as f:
        stdout = f.read()
    with open(err_path, "rb") as f:
        stderr = f.read()
    ok = rc == expected
    detail = "rc=%s expected=%s" % (rc, expected)
    if ok and expected == 0 and stderr and not allow_success_stderr:
        ok = False
        detail = "unexpected stderr bytes"
    if ok and expected != 0 and stdout:
        ok = False
        detail = "failure scenario wrote stdout bytes"
    if ok:
        h.pass_("%s (rc=%s)" % (name, rc))
    else:
        h.fail(name, detail + (" stderr=%r" % stderr[:200] if stderr else ""))
    return {"name": name, "rc": rc, "stdout": stdout, "stderr": stderr}


def check_json_output(h, name, stdout, predicate):
    try:
        doc = json.loads(stdout.decode("utf-8"))
    except Exception as exc:
        h.fail(name, "invalid JSON: %s" % exc)
        return None
    try:
        predicate(doc)
        h.pass_(name)
    except Exception as exc:
        h.fail(name, str(exc))
    return doc


def stage_inputs(repo, work):
    inputs = os.path.join(work, "inputs")
    os.makedirs(os.path.join(inputs, "selection"))
    os.makedirs(os.path.join(inputs, "taisan"))
    shutil.copy2(os.path.join(repo, "docs/dan.config.example.yaml"),
                 os.path.join(inputs, "config-example.yaml"))
    shutil.copy2(os.path.join(repo, "docs/examples/selection/config.yaml"),
                 os.path.join(inputs, "selection/config.yaml"))
    shutil.copy2(os.path.join(repo, "docs/examples/selection/backlog.json"),
                 os.path.join(inputs, "selection/backlog.json"))
    shutil.copy2(os.path.join(repo, "test/fixtures/config/invalid/yaml-alias.yaml"),
                 os.path.join(inputs, "invalid-alias.yaml"))
    shutil.copytree(os.path.join(repo, "docs/examples/custom-rule"),
                    os.path.join(inputs, "custom-rule"))
    shutil.copy2(os.path.join(repo, "test/fixtures/taisan/policy-revision.json"),
                 os.path.join(inputs, "taisan/policy-revision.json"))
    shutil.copy2(os.path.join(repo, "test/fixtures/taisan/snapshot.json"),
                 os.path.join(inputs, "taisan/snapshot.json"))
    request = read_json(os.path.join(repo, "test/fixtures/taisan/request.json"))
    request["deadline_unix_ms"] = int(time.time() * 1000) + 120000
    with open(os.path.join(inputs, "taisan/request.json"), "w", encoding="utf-8") as f:
        json.dump(request, f, sort_keys=True, separators=(",", ":"))
        f.write("\n")
    shutil.copy2(os.path.join(repo, "experiments/release/gem_github_smoke.rb"),
                 os.path.join(inputs, "gem_github_smoke.rb"))
    shutil.copy2(os.path.join(repo, "experiments/release/gem_inspect.rb"),
                 os.path.join(inputs, "gem_inspect.rb"))
    return inputs


def is_commit_ancestor(repo, commit, head):
    if commit == head:
        return True
    proc = subprocess.run(
        ["git", "-C", repo, "rev-parse", "--is-inside-work-tree"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
    )
    if proc.returncode != 0 or proc.stdout.strip() != "true":
        return False
    proc = subprocess.run(
        ["git", "-C", repo, "merge-base", "--is-ancestor", commit, head],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )
    return proc.returncode == 0


def compute_source_provenance(helper, repo, work, h):
    prov_dir = os.path.join(work, "prov")
    proc = subprocess.run(
        ["bash", "-c", 'set -e; . "$1"; write_source_provenance "$2" "$3"',
         "_", helper, repo, prov_dir],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        env=os.environ.copy()
    )
    require(proc.returncode == 0, "source provenance failed: " + proc.stderr)
    commit = open(os.path.join(prov_dir, "source-commit.txt"), encoding="utf-8").read().strip()
    dirty = open(os.path.join(prov_dir, "source-dirty.txt"), encoding="utf-8").read().strip()
    digest = open(os.path.join(prov_dir, "source-manifest.sha256"), encoding="utf-8").read().strip()
    return {"commit": commit, "dirty": dirty, "digest": digest, "dir": prov_dir}


def git_show_bytes(repo, commit, rel):
    proc = subprocess.run(
        ["git", "-C", repo, "show", "%s:%s" % (commit, rel)],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE
    )
    if proc.returncode != 0:
        return None
    return proc.stdout


def git_commit_exists(repo, commit):
    proc = subprocess.run(
        ["git", "-C", repo, "cat-file", "-e", "%s^{commit}" % commit],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )
    return proc.returncode == 0


def extract_commit_tree(repo, commit, dest):
    proc = subprocess.run(
        ["git", "-C", repo, "archive", "--format=tar", commit],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE
    )
    require(proc.returncode == 0,
            "cannot export source commit %s: %s" %
            (commit, proc.stderr.decode("utf-8", "replace").strip()))
    os.makedirs(dest, exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(proc.stdout), mode="r:") as tf:
        for member in tf.getmembers():
            rel = member.name
            require(not rel.startswith("/") and ".." not in rel.split("/"),
                    "unsafe path in source commit tree: %r" % rel)
            full = os.path.join(dest, rel)
            if member.isdir():
                os.makedirs(full, exist_ok=True)
            elif member.isfile():
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with tf.extractfile(member) as src, open(full, "wb") as dst:
                    dst.write(src.read())
                os.chmod(full, member.mode & 0o777)
            else:
                raise SmokeError("non-regular entry in source commit tree: %r" % rel)


def compute_source_provenance_at_commit(helper, repo, commit, work, h):
    require(re.fullmatch(r"[0-9a-f]{40}", commit or "") is not None,
            "source commit must be a 40-character hex SHA: %r" % commit)
    require(git_commit_exists(repo, commit),
            "source commit is not present in repository: %s" % commit)
    tree = os.path.join(work, "source-tree-" + commit[:12])
    if not os.path.isdir(tree):
        extract_commit_tree(repo, commit, tree)
    prov_dir = os.path.join(work, "prov-" + commit[:12])
    env = os.environ.copy()
    env["SOURCE_COMMIT"] = commit
    env["SOURCE_DIRTY"] = "0"
    proc = subprocess.run(
        ["bash", "-c", 'set -e; . "$1"; write_source_provenance "$2" "$3"',
         "_", helper, tree, prov_dir],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env
    )
    require(proc.returncode == 0,
            "source provenance at %s failed: %s" % (commit, proc.stderr))
    digest = open(os.path.join(prov_dir, "source-manifest.sha256"),
                  encoding="utf-8").read().strip()
    dirty = open(os.path.join(prov_dir, "source-dirty.txt"),
                 encoding="utf-8").read().strip()
    return {"commit": commit, "dirty": dirty, "digest": digest,
            "dir": prov_dir, "tree": tree}


def gem_expected_files(ruby, source_tree):
    program = (
        'spec = Gem::Specification.load(ARGV[0]); '
        'abort("cannot load gemspec") unless spec; '
        'spec.files.each { |f| puts f }'
    )
    proc = subprocess.run(
        [ruby, "-e", program, os.path.join(source_tree, "dan.gemspec")],
        cwd=source_tree, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
    )
    require(proc.returncode == 0,
            "cannot evaluate build-commit gemspec: " + proc.stderr.strip())
    files = [line for line in proc.stdout.splitlines() if line.strip()]
    require(files, "build-commit gemspec produced no files")
    return sorted(files)


def expected_github_summary(repo, pin_path):
    if not os.path.isfile(pin_path):
        raise SmokeError("missing GitHub summary evidence pin: " + pin_path)
    pin = read_json(pin_path)
    legs = ((pin.get("github_smoke") or {}).get("legs") or {})
    require(legs, "evidence pin has no github_smoke legs: " + pin_path)
    keys = ["status", "complete", "coverage", "issues_count",
            "dependencies_count", "digest", "schema_valid", "token_leaked"]
    values = []
    for name, leg in legs.items():
        summary = leg.get("summary") or {}
        require(all(key in summary for key in keys),
                "github_smoke leg %s summary is missing expected keys" % name)
        values.append({key: summary[key] for key in keys})
    first = values[0]
    require(all(value == first for value in values),
            "GitHub summary evidence legs disagree in pin: %s" % pin_path)
    return first


def write_schema_manifest(h, schema_dir):
    lines = []
    for name in sorted(os.listdir(schema_dir)):
        if not name.endswith(".json"):
            continue
        path = os.path.join(schema_dir, name)
        lines.append("%s  schemas/%s" % (sha256_file(path), name))
    with open(os.path.join(h.outdir, "schema-sha256.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    return lines


def check_schema_set_against_source(h, schema_dir, source_tree):
    source_dir = os.path.join(source_tree, "schemas")
    names = sorted(n for n in os.listdir(source_dir) if n.endswith(".json"))
    pkg_names = sorted(n for n in os.listdir(schema_dir) if n.endswith(".json"))
    ok = names == pkg_names == sorted(SELECTOR_SCHEMA_NAMES)
    detail = "schema names differ: %r" % pkg_names
    if ok:
        for name in names:
            if sha256_file(os.path.join(schema_dir, name)) != sha256_file(os.path.join(source_dir, name)):
                ok = False
                detail = "schema bytes differ: " + name
                break
    h.check("schema-set-matches-source", ok, detail)
    write_schema_manifest(h, schema_dir)


def shared_smoke_checks(h, dan_argv, sel_argv, env, inputs, work, label, version):
    expected_digest = expected_selection_digest(version)
    config_example = os.path.join(inputs, "config-example.yaml")
    invalid_config = os.path.join(inputs, "invalid-alias.yaml")
    selection_config = os.path.join(inputs, "selection/config.yaml")
    selection_backlog = os.path.join(inputs, "selection/backlog.json")
    taisan_policy = os.path.join(inputs, "taisan/policy-revision.json")
    taisan_snapshot = os.path.join(inputs, "taisan/snapshot.json")
    taisan_request = os.path.join(inputs, "taisan/request.json")

    r = run_capture(h, "version", dan_argv + ["version"], env, 0)
    h.check("version-content", r["stdout"] == ("dan %s\n" % version).encode("utf-8"),
            "unexpected version stdout: %r" % r["stdout"])

    r = run_capture(h, "help", dan_argv + ["help"], env, 0)
    help_text = r["stdout"].decode("utf-8", "replace")
    h.check("help-content",
            all(token in help_text for token in [
                "Usage: dan <command> [options]", "select", "explain", "replay",
                "validate-config", "version", "help"
            ]),
            "help text is missing documented commands")

    r = run_capture(h, "validate-config",
                    dan_argv + ["validate-config", "--config", config_example], env, 0)
    check_json_output(
        h, "validate-config-content", r["stdout"],
        lambda doc: (
            require(doc.get("schema") == "dan.cli-validate-config/v1", "bad schema"),
            require(doc.get("valid") is True, "valid is not true"),
            require(str(doc.get("path", "")).endswith("config-example.yaml"), "bad path"),
            require(str(doc.get("message", "")).endswith("valid dan.config/v1"), "bad message")
        )
    )

    r = run_capture(h, "validate-invalid-alias",
                    dan_argv + ["validate-config", "--config", invalid_config], env, 65)
    check_json_output(
        h, "validate-invalid-alias-content", r["stderr"],
        lambda doc: (
            require(doc.get("schema") == "dan.cli-diagnostic/v1", "bad diagnostic schema"),
            require(doc.get("exit_code") == 65, "bad diagnostic exit code"),
            require((doc.get("error") or {}).get("code") == "invalid_config", "bad error code"),
            require(any(v.get("code") == "YAML alias is not permitted"
                        for v in ((doc.get("error") or {}).get("violations") or [])),
                    "missing alias violation")
        )
    )

    record_path = os.path.join(work, "selection-record.json")
    r = run_capture(
        h, "select",
        dan_argv + ["select", "--snapshot", selection_backlog, "--config", selection_config,
                    "--profile", "open-ended", "--sidecar", record_path], env, 0
    )
    select_stdout = r["stdout"]

    def check_select(doc):
        require(doc.get("schema") == "dan.selection-record/v1", "bad record schema")
        require(doc.get("digest") == expected_digest,
                "unexpected digest: %r" % doc.get("digest"))
        issues = [c.get("issue") for c in (doc.get("candidates") or [])]
        require(issues == EXPECTED_CANDIDATES, "unexpected candidates: %r" % issues)
        require(doc.get("coverage") == {"dependencies": "complete", "in_flight": "complete", "issues": "complete"},
                "unexpected coverage: %r" % doc.get("coverage"))

    check_json_output(h, "select-content", select_stdout, check_select)
    require(os.path.isfile(record_path), "select did not write sidecar")
    with open(record_path, "rb") as f:
        record_bytes = f.read()
    h.check("select-sidecar-bytes", record_bytes == select_stdout,
            "sidecar bytes differ from stdout")
    h.check("select-sidecar-mode", (os.stat(record_path).st_mode & 0o777) == 0o600,
            "sidecar mode is not 0600")

    r = run_capture(
        h, "explain",
        dan_argv + ["explain", "--issue", "acme/widgets#108",
                    "--snapshot", selection_backlog, "--config", selection_config,
                    "--profile", "open-ended"], env, 0
    )
    check_json_output(
        h, "explain-content", r["stdout"],
        lambda doc: (
            require(doc.get("schema") == "dan.cli-explain/v1", "bad explain schema"),
            require(doc.get("mode") == "snapshot", "bad explain mode"),
            require(doc.get("selected") is False, "issue 108 must not be selected"),
            require((doc.get("issue") or {}).get("display_number") == 108, "bad issue number"),
            require((doc["evaluation"]["dependency"] or {}).get("result") == "BLOCKED",
                    "issue 108 dependency is not BLOCKED"),
            require((doc["evaluation"]["readiness"] or {}).get("outcome") == "READY",
                    "issue 108 readiness is not READY")
        )
    )

    r = run_capture(h, "explain-record",
                    dan_argv + ["explain", "--issue", "acme/widgets#108",
                                "--record", record_path], env, 0)
    check_json_output(
        h, "explain-record-content", r["stdout"],
        lambda doc: (
            require(doc.get("schema") == "dan.cli-explain/v1", "bad explain schema"),
            require(doc.get("mode") == "record", "bad explain mode"),
            require(doc.get("selection_digest") == expected_digest, "bad selection digest"),
            require(doc.get("selected") is False, "issue 108 must not be selected"),
            require((doc.get("issue") or {}).get("display_number") == 108, "bad issue number")
        )
    )

    r = run_capture(h, "replay", dan_argv + ["replay", "--record", record_path], env, 0)
    h.check("replay-byte-identity", r["stdout"] == select_stdout,
            "replay stdout differs from select stdout")
    check_json_output(
        h, "replay-content", r["stdout"],
        lambda doc: require(doc.get("schema") == "dan.selection-record/v1" and
                            doc.get("digest") == expected_digest,
                            "unexpected replay record")
    )

    selector_sidecar = os.path.join(work, "selector-sidecar.json")
    r = run_capture(
        h, "selector",
        sel_argv + ["--policy", taisan_policy, "--snapshot", taisan_snapshot,
                    "--sidecar", selector_sidecar],
        env, 0, stdin_path=taisan_request
    )
    check_json_output(
        h, "selector-content", r["stdout"],
        lambda doc: (
            require(doc.get("status") == "ok", "selector status is not ok"),
            require(doc.get("protocol_version") == "1", "bad protocol version"),
            require(doc.get("request_id") == "req-001", "bad request id"),
            require(bool(doc.get("candidates")), "selector returned no candidates"),
            require(doc["candidates"][0].get("key") == SELECTOR_CANDIDATE_KEY,
                    "unexpected candidate key: %r" % doc["candidates"][0].get("key")),
            require(doc["candidates"][0]["sources"][0]["issue"]["display_number"] == 11,
                    "unexpected candidate display number")
        )
    )
    require(os.path.isfile(selector_sidecar), "selector did not write sidecar")
    h.check("selector-sidecar-mode", (os.stat(selector_sidecar).st_mode & 0o777) == 0o600,
            "selector sidecar mode is not 0600")
    check_json_output(
        h, "selector-sidecar-content", open(selector_sidecar, "rb").read(),
        lambda doc: (
            require(doc.get("schema") == "dan.selection-record/v1", "bad sidecar schema"),
            require(bool(doc.get("candidates")), "selector sidecar has no candidates")
        )
    )


def custom_rule_smoke(h, dan_argv, env, inputs, work, version):
    custom_dir = os.path.join(inputs, "custom-rule")
    rule_path = os.path.join(custom_dir, "rules/design_guard.rb")
    require(os.path.isfile(rule_path) and os.access(rule_path, os.X_OK),
            "staged custom rule is missing or not executable: " + rule_path)
    config_src = os.path.join(custom_dir, "config.yaml")
    config = open(config_src, "r", encoding="utf-8").read()
    relative = "./docs/examples/custom-rule/rules/design_guard.rb"
    require(relative in config, "custom-rule example config argv path changed")
    config = config.replace(relative, rule_path)
    config_path = os.path.join(work, "custom-rule-config.yaml")
    with open(config_path, "w", encoding="utf-8") as f:
        f.write(config)
    backlog = os.path.join(custom_dir, "backlog.json")
    record_path = os.path.join(work, "custom-rule-record.json")

    r = run_capture(
        h, "custom-select",
        dan_argv + ["select", "--snapshot", backlog, "--config", config_path,
                    "--profile", "feature", "--sidecar", record_path], env, 0
    )
    def check_custom_select(doc):
        require(doc.get("schema") == "dan.selection-record/v1", "bad custom record schema")
        require(doc.get("selector", {}).get("core_version") == version,
                "custom record core_version differs from package version")
        issues = [c.get("issue") for c in (doc.get("candidates") or [])]
        require(issues == ["I_design_ok"],
                "unexpected custom-rule candidates: %r" % issues)
        evaluation = next((e for e in (doc.get("evaluations") or [])
                           if (e.get("issue") or {}).get("issue") == "I_design_ok"), None)
        require(evaluation is not None, "missing custom-rule candidate evaluation")
        rules = ((evaluation.get("readiness") or {}).get("rules") or [])
        custom = next((rule for rule in rules
                       if rule.get("rule_id") == "custom/design-approved"), None)
        require(custom is not None, "custom rule outcome missing")
        require(custom.get("result") == "PASS", "custom rule did not PASS")
    check_json_output(h, "custom-select-content", r["stdout"], check_custom_select)
    h.check("custom-select-sidecar-mode",
            os.path.isfile(record_path) and
            (os.stat(record_path).st_mode & 0o777) == 0o600,
            "custom-rule sidecar missing or mode is not 0600")
    with open(record_path, "rb") as f:
        record_bytes = f.read()
    h.check("custom-select-sidecar-bytes", record_bytes == r["stdout"],
            "custom-rule sidecar bytes differ from stdout")

    r = run_capture(
        h, "custom-explain-fail-closed",
        dan_argv + ["explain", "--issue", "acme/widgets#202",
                    "--snapshot", backlog, "--config", config_path,
                    "--profile", "feature"], env, 0
    )
    check_json_output(
        h, "custom-explain-fail-closed-content", r["stdout"],
        lambda doc: (
            require(doc.get("schema") == "dan.cli-explain/v1", "bad explain schema"),
            require(doc.get("selected") is False, "custom-rule FAIL selected"),
            require(any(rule.get("rule_id") == "custom/design-approved" and
                        rule.get("result") == "FAIL"
                        for rule in (((doc.get("evaluation") or {}).get("readiness") or {})
                                     .get("rules") or [])),
                    "custom-rule FAIL outcome missing")
        )
    )

    r = run_capture(h, "custom-replay",
                    dan_argv + ["replay", "--record", record_path], env, 0)
    h.check("custom-replay-byte-identity", r["stdout"] == record_bytes,
            "custom-rule replay stdout differs from select stdout")


def finalize_github_observation_pin(h, doc, expected_github, pin_out):
    if expected_github is not None:
        return
    if h.failed or doc is None:
        return
    require(pin_out, "missing --github-observation-pin-out for live observation pin")
    summary = {key: doc[key] for key in GITHUB_SUMMARY_KEYS}
    pin = {"github_smoke": {"legs": {"leg0": {"summary": summary}}}}
    with open(pin_out, "w", encoding="utf-8") as fh:
        json.dump(pin, fh, sort_keys=True, indent=2)
        fh.write("\n")
    h.pass_("github-observation-pin-recorded")


def validate_github_summary(h, outdir, name, env, argv, token_bytes,
                           expected_github, expected_schema_root=None):
    r = run_capture(h, name, argv, env, 0, stdin_bytes=token_bytes)

    def predicate(d):
        require(d.get("status") == "ok", "status is not ok: %r" % d.get("status"))
        require(d.get("complete") is True, "snapshot complete is not true")
        require(d.get("schema_valid") is True, "snapshot schema_valid is not true")
        require(d.get("token_leaked") is False, "token_leaked is not false")
        require(isinstance(d.get("issues_count"), int) and d["issues_count"] >= 1,
                "issues_count invalid")
        require(isinstance(d.get("dependencies_count"), int) and d["dependencies_count"] >= 1,
                "dependencies_count invalid")
        require(isinstance(d.get("digest"), str) and re.fullmatch(r"[0-9a-f]{64}", d["digest"]),
                "invalid semantic digest")
        require(d.get("coverage") == {"issues": "complete", "dependencies": "complete",
                                      "in_flight": "complete"},
                "snapshot coverage is not complete")
        if expected_github is not None:
            require(expected_github is not None, "missing expected GitHub summary pin")
            require(d.get("status") == expected_github["status"], "status differs from evidence pin")
            require(d.get("complete") == expected_github["complete"],
                    "complete differs from evidence pin")
            require(d.get("coverage") == expected_github["coverage"],
                    "coverage differs from evidence pin")
            require(d.get("issues_count") == expected_github["issues_count"],
                    "issues_count %r differs from evidence pin %r" %
                    (d.get("issues_count"), expected_github["issues_count"]))
            require(d.get("dependencies_count") == expected_github["dependencies_count"],
                    "dependencies_count %r differs from evidence pin %r" %
                    (d.get("dependencies_count"), expected_github["dependencies_count"]))
            require(d.get("digest") == expected_github["digest"],
                    "digest %r differs from evidence pin %r" %
                    (d.get("digest"), expected_github["digest"]))
            require(d.get("schema_valid") == expected_github["schema_valid"],
                    "schema_valid differs from evidence pin")
            require(d.get("token_leaked") == expected_github["token_leaked"],
                    "token_leaked differs from evidence pin")

    try:
        doc = json.loads(r["stdout"].decode("utf-8"))
    except Exception as exc:
        h.fail(name + "-content", "invalid JSON: %s" % exc)
        return None
    try:
        predicate(doc)
        h.pass_(name + "-content")
    except Exception as exc:
        h.fail(name + "-content", str(exc))
    # The live observation pin/PASS is finalized only after later schema-root,
    # tamper and token-scan checks succeed (see finalize_github_observation_pin).
    if doc and expected_schema_root:
        require(isinstance(doc.get("schema_root"), str) and doc.get("schema_root"),
                "github smoke summary is missing schema_root")
        actual = os.path.realpath(str(doc.get("schema_root", "")))
        h.check(name + "-schema-root", actual == expected_schema_root,
                "github smoke schema_root %r != %r" % (actual, expected_schema_root))
    with open(os.path.join(outdir, name + ".json"), "wb") as f:
        f.write(r["stdout"])
    return doc


def token_scan(h, directory, token):
    marker = token.encode("utf-8")
    leaked = []
    for base, dirs, names in os.walk(directory):
        for name in names:
            path = os.path.join(base, name)
            try:
                with open(path, "rb") as f:
                    if marker in f.read():
                        leaked.append(os.path.relpath(path, directory))
            except OSError:
                pass
    h.check("github-smoke-token-scan", not leaked,
            "credential token appears in recorded outputs: %r" % leaked)


def observe_github(h, args, env, argv, expected_schema_root=None,
                   before_finalize=None):
    token = args.github_token
    if not token:
        h.fail("github-smoke", "missing credential line on stdin")
        return None
    gh_doc = validate_github_summary(
        h, h.outdir, "github-smoke", env, argv,
        (token + "\n").encode("utf-8"), args.expected_github,
        expected_schema_root=expected_schema_root)
    if before_finalize is not None:
        before_finalize(token)
    token_scan(h, h.outdir, token)
    finalize_github_observation_pin(h, gh_doc, args.expected_github,
                                    args.github_observation_pin_out)
    return gh_doc


def _ruby_tool_candidates():
    home = os.path.expanduser("~")
    names = ("ruby", "gem", "irb", "erb", "bundle")
    candidates = set()
    for name in names:
        found = shutil.which(name)
        if found:
            candidates.add(found)
    bases = [
        "/usr/bin", "/usr/local/bin", "/opt/homebrew/bin",
        "/opt/homebrew/opt/ruby/bin", "/usr/local/opt/ruby/bin",
        home + "/.local/share/mise/installs/ruby/*/bin",
        home + "/.rbenv/versions/*/bin",
        home + "/.asdf/installs/ruby/*/bin",
        home + "/.local/share/asdf/installs/ruby/*/bin",
        "/opt/rubies/*/bin",
        "/root/.local/share/mise/installs/ruby/*/bin",
        "/home/*/.local/share/mise/installs/ruby/*/bin",
    ]
    for base in bases:
        for directory in glob.glob(base):
            for name in names:
                for path in glob.glob(os.path.join(directory, name + "*")):
                    if os.path.lexists(path) and not os.path.isdir(path):
                        candidates.add(path)
    expanded = set()
    for path in candidates:
        expanded.add(path)
        try:
            real = os.path.realpath(path)
        except OSError:
            real = path
        expanded.add(real)
    return sorted(p for p in expanded if os.path.lexists(p) and not os.path.isdir(p))


def _probe_ruby_mask(prefix, env_path):
    failures = []
    ruby_bins = [p for p in _ruby_tool_candidates()
                 if os.path.basename(p).startswith("ruby")
                 and os.path.isfile(p) and os.access(p, os.X_OK)]
    for path in ruby_bins:
        proc = subprocess.run(prefix + [path, "--version"],
                              env={"PATH": env_path},
                              stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if proc.returncode == 0 or "ruby" in proc.stdout.lower():
            failures.append("%s rc=%s stdout=%r" % (path, proc.returncode, proc.stdout[:80]))
    return ruby_bins, failures


def require_spinel_driver_identity(pkg_sp, drv_sp):
    # package_prov.spinel has already been validated against the committed
    # toolchain pin by check_prov in native_mode before this identity check.
    require(isinstance(pkg_sp, dict) and isinstance(drv_sp, dict),
            "verification provenance spinel pin identity invalid")
    tag = pkg_sp.get("tag")
    commit = pkg_sp.get("commit")
    require(isinstance(tag, str) and tag and isinstance(commit, str) and len(commit) == 40,
            "package spinel pin identity invalid")
    require(drv_sp.get("tag") == tag and drv_sp.get("commit") == commit,
            "verification provenance spinel pin identity mismatch")
    expected = "spinel %s (%s)" % (tag, commit[:8])

    def validate_side(label, sp):
        require(str(sp.get("version", "")).startswith(expected),
                "verification provenance %s spinel version mismatch" % label)
        binary = sp.get("binary_sha256")
        require(isinstance(binary, str) and re.fullmatch(r"[0-9a-f]{64}", binary) is not None,
                "verification provenance %s spinel binary hash invalid" % label)
        build = sp.get("build")
        if build is None:
            return None
        require(isinstance(build, dict),
                "verification provenance %s spinel build provenance invalid" % label)
        require(build.get("source_pin_tag") == tag
                and build.get("source_pin_commit") == commit,
                "verification provenance %s spinel build source pin mismatch" % label)
        require(build.get("built_from_pinned_source") is True,
                "verification provenance %s spinel build pin flag mismatch" % label)
        require(build.get("binary_sha256") == binary,
                "verification provenance %s spinel build binary hash mismatch" % label)
        pin_sha = build.get("pin_binary_sha256")
        require(isinstance(pin_sha, str) and re.fullmatch(r"[0-9a-f]{64}", pin_sha) is not None,
                "verification provenance %s pin binary hash invalid" % label)
        require(str(build.get("version_output", "")).startswith(expected),
                "verification provenance %s build version mismatch" % label)
        bi = build.get("build_info")
        require(isinstance(bi, dict), "verification provenance %s build info missing" % label)
        require(bi.get("schema") == "dan.upstream-compat-spinel-build/v1",
                "verification provenance %s build info schema mismatch" % label)
        require(bi.get("requested_sha") == commit and bi.get("commit") == commit,
                "verification provenance %s build info source mismatch" % label)
        require(bi.get("binary_sha256") == binary,
                "verification provenance %s build info binary hash mismatch" % label)
        require(bi.get("version_output") == build.get("version_output"),
                "verification provenance %s build info version mismatch" % label)
        require(re.fullmatch(re.escape(expected) + r"(?: \[[^\]]*\])?",
                             str(bi.get("version_output", "")).strip()) is not None,
                "verification provenance %s build info version format mismatch" % label)
        canonical = json.dumps(bi, sort_keys=True, separators=(",", ":"),
                               ensure_ascii=False).encode("utf-8")
        require(build.get("build_info_sha256") == sha256_bytes(canonical),
                "verification provenance %s build info digest mismatch" % label)
        return build

    pkg_build = validate_side("package", pkg_sp)
    drv_build = validate_side("driver", drv_sp)
    if pkg_build is None and drv_build is None:
        require(pkg_sp.get("binary_sha256") == drv_sp.get("binary_sha256"),
                "verification provenance spinel binary hash mismatch")
        return
    pins = {b.get("pin_binary_sha256") for b in (pkg_build, drv_build) if b is not None}
    require(len(pins) == 1, "verification provenance pin binary hash disagreement")
    pin_sha = pins.pop()
    for label, sp, build in (("package", pkg_sp, pkg_build),
                             ("driver", drv_sp, drv_build)):
        if build is None:
            require(sp.get("binary_sha256") == pin_sha,
                    "verification provenance %s binary does not match pinned compiler" % label)


def check_driver_provenance(h, driver, package_prov):
    path = os.path.join(os.path.dirname(driver), "verification-provenance.json")
    require(os.path.isfile(path),
            "missing verification provenance beside github driver: " + path)
    vprov = read_json(path)
    require(vprov.get("schema") == "dan.distribution-verification/v1",
            "bad verification provenance schema")
    require(vprov.get("target") == package_prov.get("target"),
            "verification provenance target mismatch")
    require(vprov.get("source_commit") == package_prov.get("source_commit"),
            "verification provenance source_commit mismatch")
    require(int(vprov.get("source_dirty")) == 0,
            "verification provenance source_dirty is not 0")
    require(vprov.get("source_manifest_sha256") == package_prov.get("source_manifest_sha256"),
            "verification provenance source_manifest_sha256 mismatch")
    require_spinel_driver_identity(package_prov.get("spinel") or {},
                                   vprov.get("spinel") or {})
    require(vprov.get("github_smoke_driver_sha256") == sha256_file(driver),
            "github-smoke driver SHA256 does not match verification provenance")
    return vprov


def validate_package_spinel_provenance(sp, spinel, target, allow_rebuilt):
    pin_sha = spinel["binary_sha256"][target]
    binary_sha = sp.get("binary_sha256")
    expected_version = "spinel %s (%s)" % (spinel["tag"], spinel["commit"][:8])
    require(str(sp.get("version", "")).startswith(expected_version),
            "spinel version line mismatch")
    build = sp.get("build")
    if binary_sha == pin_sha:
        # Strict hash match passes; still validate explicit build provenance
        # if present instead of rejecting a legitimately pinned rebuild.
        if build is None:
            return None
    elif not allow_rebuilt:
        require(False, "spinel binary hash mismatch (use --allow-rebuilt-compiler for pinned-source rebuilds)")
    require(isinstance(build, dict), "missing rebuilt compiler build provenance")
    require(build.get("source_pin_tag") == spinel["tag"],
            "rebuilt compiler source pin tag mismatch")
    require(build.get("source_pin_commit") == spinel["commit"],
            "rebuilt compiler source pin commit mismatch")
    require(build.get("built_from_pinned_source") is True,
            "rebuilt compiler source pin flag is not true")
    require(build.get("binary_sha256") == binary_sha,
            "rebuilt compiler binary hash mismatch")
    require(build.get("pin_binary_sha256") == pin_sha,
            "rebuilt compiler pin binary hash mismatch")
    require(str(build.get("version_output", "")).startswith(expected_version),
            "rebuilt compiler version output mismatch")
    bi = build.get("build_info") or {}
    require(isinstance(bi, dict), "rebuilt compiler build info must be an object")
    require(bi.get("schema") == "dan.upstream-compat-spinel-build/v1",
            "rebuilt compiler build info schema mismatch")
    require(bi.get("requested_sha") == spinel["commit"]
            and bi.get("commit") == spinel["commit"],
            "rebuilt compiler build info source commit mismatch")
    require(bi.get("binary_sha256") == binary_sha,
            "rebuilt compiler build info binary hash mismatch")
    require(bi.get("version_output") == build.get("version_output"),
            "rebuilt compiler build info version differs from provenance")
    require(re.fullmatch(
        re.escape(expected_version) + r"(?: \[[^\]]*\])?",
        str(bi.get("version_output", "")).strip()) is not None,
        "rebuilt compiler build info version mismatch")
    canonical = json.dumps(bi, sort_keys=True, separators=(",", ":"),
                           ensure_ascii=False).encode("utf-8")
    require(build.get("build_info_sha256") == sha256_bytes(canonical),
            "rebuilt compiler build info sha mismatch")
    return build


def native_mode(args, h, repo, work, helper):
    target = args.target
    version = args.package_version
    require(target in ("macos-arm64", "linux-x86_64"), "invalid --target")
    package = os.path.abspath(args.package)
    require(os.path.isfile(package), "missing archive: " + package)
    driver = os.path.abspath(args.github_driver)
    require(os.path.isfile(driver) and os.access(driver, os.X_OK),
            "missing verification-only github-smoke driver: " + driver)
    pkg_sha = sha256_file(package)
    with open(os.path.join(h.outdir, "package-sha256.txt"), "w", encoding="utf-8") as f:
        f.write("%s  %s\n" % (pkg_sha, os.path.basename(package)))

    current_prov = compute_source_provenance(helper, repo, work, h)
    h.check("source-clean", current_prov["dirty"] == "0",
            "source tree is not clean (source_dirty=%s)" % current_prov["dirty"])

    root_name = "dan-v%s-%s" % (version, target)
    expected_rel = [
        "PROVENANCE.json", "README.md", "USAGE.md",
        "dan", "dan-selector", "docs/cli-v1.md", "docs/dan.config.example.yaml",
        "docs/native-artifacts-v1.md", "docs/taisan-selector-v1.md",
        "docs/licensing.md",
    ] + LEGAL_FILES + ["schemas/" + name for name in sorted(SELECTOR_SCHEMA_NAMES)]
    fixed_modes = {rel: (0o755 if rel in ("dan", "dan-selector") else 0o644)
                   for rel in expected_rel}

    try:
        tf = tarfile.open(package, "r:gz")
        members = tf.getmembers()
    except Exception as exc:
        raise SmokeError("cannot open archive: %s" % exc)

    with open(package, "rb") as f:
        gz_header = f.read(10)
    gzip_ok = (len(gz_header) == 10 and gz_header[:2] == b"\x1f\x8b" and
               gz_header[3] == 0 and int.from_bytes(gz_header[4:8], "little") == 0)

    actual_rel = []
    tar_modes = {}
    member_names = []
    metadata_ok = gzip_ok
    metadata_detail = "gzip header must have zero mtime and no filename flag"
    for m in members:
        require(m.isfile(), "archive contains non-regular entry: %s" % m.name)
        prefix = root_name + "/"
        require(m.name.startswith(prefix), "unexpected archive root: %s" % m.name)
        rel = m.name[len(prefix):]
        require(".." not in rel.split("/") and not rel.startswith("/"),
                "unsafe archive path: %s" % m.name)
        actual_rel.append(rel)
        member_names.append(m.name)
        tar_modes[rel] = m.mode & 0o777
        if not (m.mtime == 0 and m.uid == 0 and m.gid == 0 and
                m.uname == "" and m.gname == ""):
            metadata_ok = False
            metadata_detail = "non-deterministic tar metadata on %s" % m.name
            break
    if metadata_ok and member_names != sorted(member_names):
        metadata_ok = False
        metadata_detail = "archive entries are not sorted"
    h.check("archive-deterministic-layout", metadata_ok, metadata_detail)
    actual_rel_sorted = sorted(actual_rel)
    h.check("package-contents", actual_rel_sorted == sorted(expected_rel),
            "archive contents differ: %r" % actual_rel_sorted)
    with open(os.path.join(h.outdir, "package-contents.txt"), "w", encoding="utf-8") as f:
        for rel in actual_rel_sorted:
            f.write(root_name + "/" + rel + "\n")
    h.check("package-fixed-modes",
            all(tar_modes.get(rel) == mode for rel, mode in fixed_modes.items()),
            "archive modes differ from fixed 0644/0755 policy: %r" % tar_modes)

    extract_root = os.path.join(work, "extract")
    pkg_root = os.path.join(extract_root, root_name)
    for m in members:
        dest = os.path.join(extract_root, m.name)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with tf.extractfile(m) as src, open(dest, "wb") as dst:
            dst.write(src.read())
        os.chmod(dest, m.mode & 0o777)
    tf.close()
    h.check("package-fixed-modes-applied",
            all((os.stat(os.path.join(pkg_root, rel)).st_mode & 0o777) == mode
                for rel, mode in fixed_modes.items()),
            "extracted file modes differ from archive modes")

    fixed_marker = ("/tmp/dan-release-src-v%s/lib/dan" % version).encode("utf-8")
    repo_paths = sorted(set(p.encode("utf-8") for p in
                            (os.path.abspath(repo), os.path.realpath(repo))))
    fixed_missing = []
    developer_path_leaks = []
    for rel in ("dan", "dan-selector"):
        with open(os.path.join(pkg_root, rel), "rb") as f:
            binary = f.read()
        if fixed_marker not in binary:
            fixed_missing.append(rel)
        for repo_path in repo_paths:
            if repo_path and repo_path in binary:
                developer_path_leaks.append("%s:%s" % (rel, repo_path.decode()))
    h.check("binary-fixed-compile-path", not fixed_missing,
            "fixed compile path absent from binaries: %r" % fixed_missing)
    h.check("binary-absent-developer-checkout-path", not developer_path_leaks,
            "developer checkout path present in binaries: %r" % developer_path_leaks)

    package_prov = read_json(os.path.join(pkg_root, "PROVENANCE.json"))
    recorded_commit = package_prov.get("source_commit")
    require(isinstance(recorded_commit, str) and
            re.fullmatch(r"[0-9a-f]{40}", recorded_commit),
            "invalid source_commit: %r" % recorded_commit)
    build_prov = compute_source_provenance_at_commit(
        helper, repo, recorded_commit, work, h)
    toolchain = read_json(os.path.join(build_prov["tree"], "toolchain.json"))
    spinel = toolchain["spinel"]

    source_map = {
        "USAGE.md": "docs/usage-v0.1.md",
        "docs/native-artifacts-v1.md": "docs/native-artifacts-v0.1-user.md",
    }

    def check_prov():
        require(package_prov.get("schema") == "dan.distribution-provenance/v1", "bad schema")
        require(package_prov.get("version") == version, "bad version")
        require(package_prov.get("target") == target, "bad target")
        require(is_commit_ancestor(repo, recorded_commit, current_prov["commit"]),
                "source_commit is not HEAD or an ancestor of HEAD: %r" % recorded_commit)
        require(int(package_prov.get("source_dirty")) == 0, "source_dirty is not 0")
        require(package_prov.get("source_manifest_sha256") == build_prov["digest"],
                "source manifest digest mismatch")
        sp = package_prov.get("spinel") or {}
        require(sp.get("tag") == spinel["tag"], "spinel tag mismatch")
        require(sp.get("commit") == spinel["commit"], "spinel commit mismatch")
        validate_package_spinel_provenance(sp, spinel, target,
                                           bool(args.allow_rebuilt_compiler))
        files = package_prov.get("files") or {}
        require(set(files.keys()) == set(expected_rel) - {"PROVENANCE.json"},
                "provenance file set mismatch")
        for rel, expected in files.items():
            path = os.path.join(pkg_root, rel)
            actual = sha256_file(path)
            require(actual == expected, "packaged file hash mismatch: " + rel)
            if rel in ("dan", "dan-selector"):
                continue
            src_rel = source_map.get(rel, rel)
            expected_bytes = git_show_bytes(repo, recorded_commit, src_rel)
            require(expected_bytes is not None,
                    "packaged source file missing at source commit: " + src_rel)
            with open(path, "rb") as fh:
                require(fh.read() == expected_bytes,
                        "packaged file differs from source commit: " + rel)
        require(package_prov["artifacts"]["dan"] == files["dan"], "dan hash mismatch")
        require(package_prov["artifacts"]["dan-selector"] == files["dan-selector"],
                "dan-selector hash mismatch")
        require(package_prov["schemas"] == {name: files["schemas/" + name]
                                           for name in sorted(SELECTOR_SCHEMA_NAMES)},
                "schema provenance map mismatch")

    try:
        check_prov()
        h.pass_("package-provenance")
        h.pass_("package-source-matches-commit")
    except Exception as exc:
        h.fail("package-provenance", str(exc))
        h.fail("package-source-matches-commit", str(exc))
    shutil.copy2(os.path.join(pkg_root, "PROVENANCE.json"),
                 os.path.join(h.outdir, "package-provenance.json"))

    try:
        vprov = check_driver_provenance(h, driver, package_prov)
        h.pass_("github-driver-provenance")
        with open(os.path.join(h.outdir, "github-driver-provenance.json"), "w",
                  encoding="utf-8") as f:
            json.dump(vprov, f, sort_keys=True, indent=2)
            f.write("\n")
    except Exception as exc:
        h.fail("github-driver-provenance", str(exc))

    check_schema_set_against_source(h, os.path.join(pkg_root, "schemas"),
                                    build_prov["tree"])

    # Dynamic library dependencies (exact approved paths + OpenSSL 3).
    otool = shutil.which("otool")
    ldd = shutil.which("ldd")
    manifest_lines = []
    blocks = {}
    if otool:
        for name in ("dan", "dan-selector"):
            proc = subprocess.run([otool, "-L", os.path.join(pkg_root, name)],
                                  stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            require(proc.returncode == 0, "otool failed for %s: %s" % (name, proc.stderr))
            lines = [line.strip() for line in proc.stdout.splitlines()[1:] if line.strip()]
            blocks[name] = lines
            manifest_lines.append("== " + name)
            manifest_lines.extend(lines)
    elif ldd:
        for name in ("dan", "dan-selector"):
            proc = subprocess.run([ldd, os.path.join(pkg_root, name)],
                                  stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            require(proc.returncode == 0, "ldd failed for %s: %s" % (name, proc.stderr))
            lines = [line.strip() for line in proc.stdout.splitlines() if line.strip()]
            blocks[name] = lines
            manifest_lines.append("== " + name)
            manifest_lines.extend(lines)
    else:
        raise SmokeError("neither otool nor ldd available for runtime dependency check")
    with open(os.path.join(h.outdir, "dylib-manifest.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(manifest_lines) + "\n")
    file_tool = shutil.which("file")
    if file_tool:
        proc = subprocess.run([file_tool, os.path.join(pkg_root, "dan"),
                               os.path.join(pkg_root, "dan-selector")],
                              stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if proc.returncode == 0:
            with open(os.path.join(h.outdir, "file.txt"), "w", encoding="utf-8") as f:
                f.write(proc.stdout)

    if target == "macos-arm64":
        approved_paths = {
            "/usr/lib/libSystem.B.dylib",
            "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib",
            "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib",
        }
        policy = ("macos: exact approved paths /usr/lib/libSystem.B.dylib, "
                  "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib, "
                  "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib")
    else:
        approved_paths = {
            "/lib/x86_64-linux-gnu/libc.so.6",
            "/lib/x86_64-linux-gnu/libm.so.6",
            "/lib/x86_64-linux-gnu/libssl.so.3",
            "/lib/x86_64-linux-gnu/libcrypto.so.3",
            "/lib64/ld-linux-x86-64.so.2",
        }
        policy = ("linux: exact approved paths /lib/x86_64-linux-gnu/{libc.so.6,"
                  "libm.so.6,libssl.so.3,libcrypto.so.3} and "
                  "/lib64/ld-linux-x86-64.so.2")
    with open(os.path.join(h.outdir, "runtime-deps.txt"), "w", encoding="utf-8") as f:
        f.write("policy=" + policy + "\n")
        f.write("artifacts=dan,dan-selector\n")

    def parse_dylib_path(line):
        if target == "linux-x86_64" and line.startswith("linux-vdso.so.1"):
            return None
        if target == "macos-arm64":
            match = re.match(r"^(\S+)\s+\(", line)
            require(match is not None, "unexpected otool line: " + line)
            return match.group(1)
        if "=>" in line:
            rest = line.split("=>", 1)[1].strip()
            require(rest and rest != "not found", "unresolved ldd line: " + line)
            return rest.split()[0]
        return line.split()[0]

    def check_dylibs():
        for name in ("dan", "dan-selector"):
            lines = blocks.get(name) or []
            require(lines, "missing dynamic dependency lines for " + name)
            resolved = []
            for line in lines:
                path = parse_dylib_path(line)
                if path is None:
                    continue
                resolved.append(path)
                require(path in approved_paths,
                        "%s: unapproved dynamic library path %r (line %r)" %
                        (name, path, line))
                require("ruby" not in path.lower() and "gem" not in path.lower(),
                        "%s: ruby/gem linked: %s" % (name, path))
            require(any(path.endswith("libssl.3.dylib") or path.endswith("libssl.so.3")
                        for path in resolved), "%s: missing OpenSSL libssl" % name)
            require(any(path.endswith("libcrypto.3.dylib") or path.endswith("libcrypto.so.3")
                        for path in resolved), "%s: missing OpenSSL libcrypto" % name)

    try:
        check_dylibs()
        h.pass_("runtime-dependencies")
    except Exception as exc:
        h.fail("runtime-dependencies", str(exc))

    empty_bin = os.path.join(work, "empty-bin")
    os.makedirs(empty_bin, exist_ok=True)
    proc = subprocess.run(["/bin/sh", "-c", "command -v ruby"],
                          env={"PATH": empty_bin}, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    h.check("no-ruby-on-path", proc.returncode != 0 and proc.stdout.strip() == "",
            "ruby resolved despite empty PATH: %r" % proc.stdout.strip())

    prefix = []
    mask_ruby = bool(args.mask_ruby)
    mask_method = "none"
    masked_count = 0
    if mask_ruby:
        tool_candidates = _ruby_tool_candidates()
        if sys.platform == "darwin":
            sandbox_exec = shutil.which("sandbox-exec")
            require(sandbox_exec, "--mask-ruby requires sandbox-exec on macOS")
            ruby_paths = [p for p in tool_candidates
                          if os.path.basename(p).startswith("ruby")]
            masked_count = len(ruby_paths)
            if ruby_paths:
                literals = " ".join('(literal "%s")' % p for p in ruby_paths)
                profile = "(version 1)(allow default)(deny process-exec %s)" % literals
            else:
                profile = "(version 1)(allow default)"
            prefix = [sandbox_exec, "-p", profile]
            _bins, failures = _probe_ruby_mask(prefix, "/usr/bin:/bin")
            h.check("mask-ruby-absent", not failures,
                    "ruby still executable under sandbox-exec mask: %r" % failures)
            mask_method = "sandbox-exec-process-exec-deny"
        else:
            bwrap = shutil.which("bwrap")
            require(bwrap, "--mask-ruby requires bubblewrap (bwrap) on the host")
            mask_args = ["--ro-bind", "/", "/", "--bind", "/tmp", "/tmp",
                         "--proc", "/proc", "--dev", "/dev"]
            hidden_dirs = set()
            for pattern in ("/usr/lib/ruby", "/usr/lib/*/ruby",
                            "/usr/lib64/ruby", "/usr/local/lib/ruby",
                            "/opt/*/lib/ruby"):
                for directory in glob.glob(pattern):
                    if os.path.isdir(directory):
                        hidden_dirs.add(directory)
            for directory in sorted(hidden_dirs):
                mask_args.extend(["--tmpfs", directory])
            tool_paths = [p for p in tool_candidates if not os.path.isdir(p)]
            masked_count = len(tool_paths)
            for path in tool_paths:
                mask_args.extend(["--ro-bind", "/dev/null", path])
            prefix = [bwrap] + mask_args
            proc = subprocess.run(prefix + ["/bin/sh", "-c", "command -v ruby"],
                                  env={"PATH": "/usr/bin:/bin"}, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            h.check("mask-ruby-on-path",
                    proc.returncode != 0 and proc.stdout.strip() == "",
                    "ruby still resolvable under bubblewrap mask: %r" % proc.stdout.strip())
            _bins, failures = _probe_ruby_mask(prefix, "/usr/bin:/bin")
            h.check("mask-ruby-absent", not failures,
                    "ruby still executable under bubblewrap mask: %r" % failures)
            mask_method = "bubblewrap-hide-ruby-files"
    with open(os.path.join(h.outdir, "no-ruby.txt"), "w", encoding="utf-8") as f:
        f.write("PATH=%s\n" % empty_bin)
        f.write("mask_ruby=%s\n" % ("1" if mask_ruby else "0"))
        f.write("mask_ruby_method=%s\n" % mask_method)
        f.write("masked_ruby_candidates=%d\n" % masked_count)

    env = {"PATH": empty_bin}
    inputs = stage_inputs(repo, work)
    dan_argv = prefix + [os.path.join(pkg_root, "dan")]
    sel_argv = prefix + [os.path.join(pkg_root, "dan-selector")]

    shared_smoke_checks(h, dan_argv, sel_argv, env, inputs, work, "native", version)

    # Schema discovery: sibling schemas are used; a tampered complete sibling
    # schema set must fail closed rather than silently falling back.
    tamper_root = os.path.join(work, "tamper")
    shutil.copytree(pkg_root, tamper_root)
    with open(os.path.join(tamper_root, "schemas/dan.config.v1.schema.json"), "w",
              encoding="utf-8") as f:
        f.write("{ invalid schema\n")
    r = run_capture(
        h, "schema-sibling-tamper",
        prefix + [os.path.join(tamper_root, "dan"), "validate-config",
                  "--config", os.path.join(inputs, "config-example.yaml")], env, 65
    )
    check_json_output(
        h, "schema-sibling-tamper-content", r["stderr"],
        lambda doc: (
            require(doc.get("schema") == "dan.cli-diagnostic/v1", "bad diagnostic schema"),
            require(doc.get("exit_code") == 65, "bad exit code"),
            require((doc.get("error") or {}).get("code") == "invalid_config", "bad error code"),
            require(any(v.get("code") == "schema unreadable"
                        for v in ((doc.get("error") or {}).get("violations") or [])),
                    "missing schema unreadable violation")
        )
    )

    if not args.github_token:
        observe_github(h, args, env, [])
    else:
        github_root = os.path.join(work, "github-root")
        os.makedirs(os.path.join(github_root, "schemas"))
        for name in SELECTOR_SCHEMA_NAMES:
            shutil.copy2(os.path.join(pkg_root, "schemas", name),
                         os.path.join(github_root, "schemas", name))
        github_bin = os.path.join(github_root, "github-smoke")
        shutil.copy2(driver, github_bin)
        os.chmod(github_bin, 0o755)
        with open(os.path.join(h.outdir, "github-driver-sha256.txt"), "w", encoding="utf-8") as f:
            f.write("%s  github-smoke\n" % sha256_file(driver))

        def check_driver_tamper(token):
            tamper_github_root = os.path.join(work, "github-smoke-tamper")
            os.makedirs(os.path.join(tamper_github_root, "schemas"))
            for name in SELECTOR_SCHEMA_NAMES:
                shutil.copy2(os.path.join(pkg_root, "schemas", name),
                             os.path.join(tamper_github_root, "schemas", name))
            with open(os.path.join(tamper_github_root, "schemas/dan.snapshot.v1.schema.json"),
                      "w", encoding="utf-8") as f:
                f.write("{ invalid schema\n")
            tamper_bin = os.path.join(tamper_github_root, "github-smoke")
            shutil.copy2(driver, tamper_bin)
            os.chmod(tamper_bin, 0o755)
            r = run_capture(
                h, "github-smoke-schema-tamper",
                prefix + [tamper_bin, "ttbc-dev/dan"], env, 1,
                stdin_bytes=(token + "\n").encode("utf-8")
            )
            h.check("github-smoke-uses-archive-schemas",
                    r["rc"] != 0 and r["stdout"] == b"",
                    "tampered sibling schema did not fail the native github-smoke driver")

        observe_github(
            h, args, env, prefix + [github_bin, "ttbc-dev/dan"],
            before_finalize=check_driver_tamper)

    return {"mode": "native", "target": target, "package_sha256": pkg_sha,
            "source_commit": recorded_commit,
            "source_manifest_sha256": build_prov["digest"]}


def gem_mode(args, h, repo, work, helper):
    version = args.package_version
    package = os.path.abspath(args.package)
    require(os.path.isfile(package), "missing gem: " + package)
    ruby = os.path.abspath(args.ruby)
    require(os.access(ruby, os.X_OK), "ruby not executable: " + ruby)
    ruby_bin = os.path.dirname(ruby)
    gem_exe = os.path.join(ruby_bin, "gem")
    require(os.access(gem_exe, os.X_OK), "gem executable not found beside ruby")
    require(args.source_commit,
            "--source-commit is required in gem mode (build source commit)")

    current_prov = compute_source_provenance(helper, repo, work, h)
    h.check("source-clean", current_prov["dirty"] == "0",
            "source tree is not clean (source_dirty=%s)" % current_prov["dirty"])
    build_prov = compute_source_provenance_at_commit(
        helper, repo, args.source_commit, work, h)
    require(is_commit_ancestor(repo, build_prov["commit"], current_prov["commit"]),
            "build source commit is not HEAD or an ancestor of HEAD: %s" %
            build_prov["commit"])
    pkg_sha = sha256_file(package)
    with open(os.path.join(h.outdir, "package-sha256.txt"), "w", encoding="utf-8") as f:
        f.write("%s  %s\n" % (pkg_sha, os.path.basename(package)))

    inputs = stage_inputs(repo, work)

    gem_home = os.path.join(work, "gem/gem_home")
    gem_bin_dir = os.path.join(work, "gem/bin")
    gem_home_dir = os.path.join(work, "gem/home")
    for d in (gem_home, gem_bin_dir, gem_home_dir):
        os.makedirs(d, exist_ok=True)
    inspect_env = {"PATH": ruby_bin + ":/usr/bin:/bin", "HOME": gem_home_dir}
    inspect_script = os.path.join(inputs, "gem_inspect.rb")

    r = run_capture(h, "gem-inspect-metadata",
                    [ruby, inspect_script, package, "metadata"], inspect_env, 0)
    meta = check_json_output(
        h, "gem-metadata", r["stdout"],
        lambda m: (
            require(m.get("name") == "dan", "gem name is not dan"),
            require(m.get("version") == version, "gem version is not %s" % version),
            require("MIT" in (m.get("licenses") or []) and
                    "Apache-2.0" in (m.get("licenses") or []),
                    "gem licenses must declare MIT and Apache-2.0: %r" % (m.get("licenses"),)),
            require(m.get("license") in ("MIT", "MIT OR Apache-2.0"),
                    "unexpected primary gem license: %r" % (m.get("license"),)),
            require(sorted(m.get("executables") or []) == ["dan", "dan-mcp", "dan-selector"],
                    "unexpected executables: %r" % (m.get("executables"),)),
            require(m.get("bindir") == "exe", "unexpected bindir"),
            require(isinstance(m.get("required_ruby_version"), str) and
                    m.get("required_ruby_version").strip(),
                    "missing required_ruby_version"),
            require(m.get("runtime_dependencies") == [],
                    "gem must have no runtime dependencies: %r" % m.get("runtime_dependencies")),
            require(sorted(d.get("name") for d in (m.get("development_dependencies") or [])) ==
                    ["minitest", "rake"], "unexpected development dependencies")
        )
    )
    if meta:
        with open(os.path.join(h.outdir, "gem-metadata.json"), "w", encoding="utf-8") as f:
            json.dump(meta, f, sort_keys=True, indent=2)
            f.write("\n")
        contents = meta.get("contents") or []
        with open(os.path.join(h.outdir, "gem-contents.txt"), "w", encoding="utf-8") as f:
            f.write("\n".join(contents) + "\n")
        required_contents = ([
            "README.md", "toolchain.json", "docs/licensing.md",
            "lib/dan.rb", "lib/dan/version.rb", "lib/dan/schema.rb",
            "exe/dan", "exe/dan-selector", "exe/dan-mcp",
            "docs/cli-v1.md", "docs/taisan-selector-v1.md",
            "docs/native-artifacts-v1.md",
            "docs/usage-v0.1.md", "docs/native-artifacts-v0.1-user.md",
        ] + LEGAL_FILES +
            ["schemas/" + name for name in SELECTOR_SCHEMA_NAMES])
        missing = [item for item in required_contents if item not in contents]
        forbidden = [item for item in contents if forbidden_gem_content(item)]
        h.check("gem-contents", not missing and not forbidden,
                "missing=%r forbidden=%r" % (missing, forbidden))
        h.check("gem-files-match-contents", meta.get("files") == sorted(contents),
                "gem spec files differ from package contents")

        r = run_capture(h, "gem-inspect-contents",
                        [ruby, inspect_script, package, "contents"], inspect_env, 0)
        contents_mode = sorted(line for line in
                               r["stdout"].decode("utf-8", "replace").splitlines()
                               if line.strip())
        h.check("gem-inspect-contents-match", contents_mode == sorted(contents),
                "gem_inspect.rb contents output differs from metadata contents")

        def check_ruby_requirement_bounds():
            req = str(meta.get("required_ruby_version", ""))
            program = (
                'r = Gem::Requirement.new(*ARGV[0].split(",").map(&:strip)); '
                '{"3.4.0" => true, "4.0.10" => true, "4.1.0" => true, '
                '"3.3.9" => false, "4.2.0" => false}.each do |v, expected| '
                'actual = r.satisfied_by?(Gem::Version.new(v)); '
                'abort("#{v}: #{actual}") unless actual == expected; end'
            )
            proc = subprocess.run(
                [ruby, "-rrubygems", "-e", program, req],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                env=inspect_env
            )
            require(proc.returncode == 0,
                    "required_ruby_version bounds check failed for %r: %s" %
                    (req, proc.stderr.strip()))
        try:
            check_ruby_requirement_bounds()
            h.pass_("gem-ruby-requirement-bounds")
        except Exception as exc:
            h.fail("gem-ruby-requirement-bounds", str(exc))

    # Some host CRuby distributions ship a RubyGems post-install plugin that
    # shells out to their toolchain manager (for example mise reshim). Keep
    # the isolated install independent of the developer tool manager with a
    # harmless no-op stub only for that host plugin hook.
    tool_bin = os.path.join(work, "gem/toolbin")
    os.makedirs(tool_bin, exist_ok=True)
    mise_stub = os.path.join(tool_bin, "mise")
    with open(mise_stub, "w", encoding="utf-8") as f:
        f.write("#!/bin/sh\nexit 0\n")
    os.chmod(mise_stub, 0o755)
    install_env = {
        "HOME": gem_home_dir,
        "PATH": tool_bin + ":" + ruby_bin + ":/usr/bin:/bin",
        "GEM_HOME": gem_home,
        "GEM_PATH": gem_home,
    }
    run_capture(
        h, "gem-install",
        [gem_exe, "install", "--local", "--no-document",
         "--install-dir", gem_home, "--bindir", gem_bin_dir, package],
        install_env, 0, allow_success_stderr=True
    )
    dan_bin = os.path.join(gem_bin_dir, "dan")
    sel_bin = os.path.join(gem_bin_dir, "dan-selector")
    mcp_bin = os.path.join(gem_bin_dir, "dan-mcp")
    h.check("gem-installed-executables",
            all(os.path.isfile(p) and os.access(p, os.X_OK)
                for p in (dan_bin, sel_bin, mcp_bin)),
            "installed executables missing")

    gem_env = {
        "HOME": gem_home_dir,
        "PATH": ruby_bin + ":" + gem_bin_dir + ":/usr/bin:/bin",
        "GEM_HOME": gem_home,
        "GEM_PATH": gem_home,
    }

    installed_dir = os.path.join(gem_home, "gems", "dan-%s" % version)
    expected_schema_root = os.path.realpath(os.path.join(installed_dir, "schemas"))
    check_schema_set_against_source(h, os.path.join(installed_dir, "schemas"),
                                    build_prov["tree"])

    # Installed gem payload must equal the gem file set and bytes of the
    # explicit build source commit in both directions.
    def check_installed_source():
        expected_files = gem_expected_files(ruby, build_prov["tree"])
        actual_files = []
        for base, dirs, names in os.walk(installed_dir):
            for name in sorted(names):
                rel = os.path.relpath(os.path.join(base, name), installed_dir)
                actual_files.append(rel)
        actual_files.sort()
        expected_set = set(expected_files)
        actual_set = set(actual_files)
        missing = sorted(expected_set - actual_set)
        extra = sorted(actual_set - expected_set)
        mismatches = []
        for rel in sorted(expected_set & actual_set):
            source_bytes = git_show_bytes(repo, build_prov["commit"], rel)
            if source_bytes is None:
                mismatches.append("not-in-commit:" + rel)
                continue
            with open(os.path.join(installed_dir, rel), "rb") as f:
                if f.read() != source_bytes:
                    mismatches.append("diff:" + rel)
        require(not missing, "installed gem missing build-commit files: %r" % missing[:8])
        require(not extra, "installed gem has extra files: %r" % extra[:8])
        require(not mismatches,
                "installed gem source mismatch: %r" % mismatches[:8])
        require(len(expected_files) > 0, "no expected gem files from build commit")
        h.line("gem-source-files=%d" % len(expected_files))
        h.pass_("gem-source-match")

    try:
        check_installed_source()
    except Exception as exc:
        h.fail("gem-source-match", str(exc))

    r = run_capture(
        h, "gem-schema-root",
        [ruby, "-e",
         'gem "dan", "= %s"; require "dan"; puts Dan::VERSION; puts Dan::Schema.schema_root' % version],
        gem_env, 0
    )
    schema_root_lines = r["stdout"].decode("utf-8", "replace").splitlines()
    def check_schema_root():
        require(len(schema_root_lines) == 2, "unexpected schema root output: %r" % schema_root_lines)
        require(schema_root_lines[0] == version,
                "unexpected version: %r" % schema_root_lines[0])
        require(os.path.realpath(schema_root_lines[1]) == expected_schema_root,
                "schema_root %r != %r" % (schema_root_lines[1], expected_schema_root))
    try:
        check_schema_root()
        h.pass_("schema-discovery")
    except Exception as exc:
        h.fail("schema-discovery", str(exc))

    r = run_capture(
        h, "gem-schema-root-executable",
        [ruby, "-e",
         'gem "dan", "= %s"; require "dan"; $0 = ARGV[0]; puts Dan::Schema.schema_root' % version,
         os.path.join(installed_dir, "exe/dan")],
        gem_env, 0
    )
    exe_root_lines = r["stdout"].decode("utf-8", "replace").splitlines()
    h.check("schema-discovery-via-executable",
            len(exe_root_lines) == 1 and
            os.path.realpath(exe_root_lines[0]) == expected_schema_root,
            "executable-relative schema root differs: %r" % exe_root_lines)

    # Runtime dependencies: no runtime gems; optional MCP is not mandatory.
    r = run_capture(
        h, "installed-gem-dependencies",
        [ruby, "-rrubygems", "-rjson", "-e",
         's = Gem::Specification.find_by_name("dan", "= %s"); ' % version +
         'puts JSON.generate({"runtime_dependencies" => s.runtime_dependencies.map(&:name).sort, '
         '"development_dependencies" => s.development_dependencies.map(&:name).sort})'],
        gem_env, 0
    )
    deps_doc = check_json_output(
        h, "installed-gem-dependencies-content", r["stdout"],
        lambda d: (
            require(d.get("runtime_dependencies") == [],
                    "installed gem has runtime dependencies: %r" % d.get("runtime_dependencies")),
            require(sorted(d.get("development_dependencies") or []) == ["minitest", "rake"],
                    "unexpected development dependencies"),
            require(not any(name in ("mcp", "aot_mcp", "aot-mcp", "ruby_mcp", "ruby-mcp")
                            for name in (d.get("runtime_dependencies") or [])),
                    "optional MCP became a mandatory runtime dependency")
        )
    )
    if deps_doc:
        with open(os.path.join(h.outdir, "installed-gem-dependencies.json"), "w",
                  encoding="utf-8") as f:
            json.dump(deps_doc, f, sort_keys=True, indent=2)
            f.write("\n")

    r = run_capture(
        h, "optional-mcp-absent",
        [ruby, "-e",
         'begin; require "aot_mcp"; exit 1; rescue LoadError; end; ' \
         'begin; require "ruby_mcp"; exit 1; rescue LoadError; exit 0; end'],
        gem_env, 0
    )
    r = run_capture(h, "dan-mcp-optional", [mcp_bin], gem_env, 1)
    h.check("optional-mcp-not-mandatory",
            b"optional dependency aot_mcp is not available" in r["stderr"] and
            b"ruby_mcp" not in r["stderr"] and
            r["stdout"] == b"",
            "dan-mcp did not fail with optional dependency message: %r" % r["stderr"][:300])
    with open(os.path.join(h.outdir, "runtime-deps.txt"), "w", encoding="utf-8") as f:
        f.write("gem_runtime_dependencies=[]\n")
        f.write("ruby=CRuby\n")
        f.write("optional_mcp=not installed; dan/dan-selector work; dan-mcp reports missing optional aot_mcp; unrelated ruby_mcp not imported\n")

    ruby_version = subprocess.run([ruby, "--version"], env={"PATH": ruby_bin + ":/usr/bin:/bin"},
                                  stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, text=True).stdout.strip()
    with open(os.path.join(h.outdir, "runtime.txt"), "w", encoding="utf-8") as f:
        f.write("ruby=%s\n" % ruby_version)
        f.write("ruby_sha256=%s\n" % sha256_file(ruby))

    shared_smoke_checks(h, [dan_bin], [sel_bin], gem_env, inputs, work, "gem", version)
    custom_rule_smoke(h, [dan_bin], gem_env, inputs, work, version)

    observe_github(
        h, args, gem_env,
        [ruby, os.path.join(inputs, "gem_github_smoke.rb"), "ttbc-dev/dan"],
        expected_schema_root=expected_schema_root)

    return {"mode": "gem", "target": "ruby-gem", "package_sha256": pkg_sha,
            "source_commit": build_prov["commit"],
            "source_manifest_sha256": build_prov["digest"],
            "ruby_version": ruby_version}


def prepare_github_observation_pin_path(path):
    if not path:
        return
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    if os.path.lexists(path):
        if os.path.islink(path) or not os.path.isfile(path):
            raise SmokeError("observation pin path must be a regular file: " + path)
        os.remove(path)


def resolve_github_pin(repo, version, explicit_pin, pin_out, allow_live):
    committed = os.path.join(repo, "docs/pins/distribution-v%s.json" % version)
    if explicit_pin and pin_out:
        raise SmokeError("--expected-github-pin and --github-observation-pin-out are mutually exclusive")
    if explicit_pin:
        return explicit_pin
    if pin_out:
        if os.path.isfile(committed) and not allow_live:
            raise SmokeError(
                "committed GitHub observation pin exists (%s); refusing to ignore it "
                "for --github-observation-pin-out without --allow-live-observation-pin"
                % committed)
        return None
    return committed


def main():
    # The live observation credential is accepted only on stdin; never inherit
    # ambient GitHub token variables into repository-script/subprocess envs.
    for name in ("GH_TOKEN", "GITHUB_TOKEN"):
        os.environ.pop(name, None)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=["native", "gem"], required=True)
    parser.add_argument("--package", required=True)
    parser.add_argument("--target")
    parser.add_argument("--outdir", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--ruby")
    parser.add_argument("--github-driver")
    parser.add_argument("--source-commit")
    parser.add_argument("--expected-github-pin")
    parser.add_argument("--github-observation-pin-out")
    parser.add_argument("--allow-live-observation-pin", action="store_true")
    parser.add_argument("--allow-rebuilt-compiler", action="store_true")
    parser.add_argument("--mask-ruby", action="store_true")
    args = parser.parse_args()
    # Consume before the first helper/subprocess and detach stdin from the
    # credential channel for the rest of the run.
    args.github_token = read_github_credential()

    repo = os.path.abspath(args.repo)
    helper = os.path.join(repo, "experiments/native-artifacts/source_provenance.sh")
    require(os.path.isfile(helper), "missing source provenance helper: " + helper)
    validate_scratch_dir(helper, "--outdir", args.outdir, repo)
    if os.path.lexists(args.outdir):
        if (os.path.islink(args.outdir) or not os.path.isdir(args.outdir) or
                os.listdir(args.outdir)):
            sys.stderr.write("error: --outdir must be a new or empty directory: %s\n" %
                             args.outdir)
            return 64
    else:
        os.makedirs(args.outdir)

    args.package_version = package_version_from_path(args.package)
    expected_selection_digest(args.package_version)
    pin_path = resolve_github_pin(
        repo, args.package_version, args.expected_github_pin,
        args.github_observation_pin_out, args.allow_live_observation_pin)
    prepare_github_observation_pin_path(args.github_observation_pin_out)

    work = tempfile.mkdtemp(prefix="dan-release-smoke.", dir="/tmp")
    validate_scratch_dir(helper, "--workdir", work, repo)
    atexit.register(lambda: shutil.rmtree(work, ignore_errors=True))

    h = Harness(args.outdir)
    info = {}
    try:
        args.expected_github = (expected_github_summary(repo, pin_path)
                                if pin_path is not None else None)
        if args.github_observation_pin_out:
            os.makedirs(os.path.dirname(os.path.abspath(args.github_observation_pin_out)),
                        exist_ok=True)
        with open(os.path.join(h.outdir, "environment.txt"), "w", encoding="utf-8") as f:
            f.write("date=%s\n" % time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
            f.write("uname=%s %s\n" % (os.uname().sysname, os.uname().machine))
            f.write("mode=%s\n" % args.mode)
            f.write("target=%s\n" % (args.target or "ruby-gem"))
            f.write("package=%s\n" % os.path.abspath(args.package))
        if args.mode == "native":
            require(args.target, "--target is required in native mode")
            require(args.github_driver, "--github-driver is required in native mode")
            info = native_mode(args, h, repo, work, helper)
        else:
            require(args.ruby, "--ruby is required in gem mode")
            info = gem_mode(args, h, repo, work, helper)
        h.line("mode=%s" % info["mode"])
        h.line("target=%s" % info["target"])
        h.line("package_sha256=%s" % info["package_sha256"])
        h.line("source_commit=%s" % info["source_commit"])
        h.line("source_manifest_sha256=%s" % info["source_manifest_sha256"])
        if "ruby_version" in info:
            h.line("runtime=%s" % info["ruby_version"])
        with open(os.path.join(h.outdir, "summary.json"), "w", encoding="utf-8") as f:
            json.dump(info, f, sort_keys=True, indent=2)
            f.write("\n")
    except SmokeError as exc:
        h.fail("smoke-aborted", str(exc))
    except Exception as exc:
        h.fail("smoke-aborted", "%s: %s" % (type(exc).__name__, exc))
    return h.finish()


if __name__ == "__main__":
    sys.exit(main())
