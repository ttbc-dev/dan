#!/usr/bin/env python3
"""Clean-environment smoke test for Dan v0.1.0 distribution packages.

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

EXPECTED_DIGEST = "fdb9504de90a8cfb7768db38c90302c17273f795431dabd9a502883fc9d4142c"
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
TOOL_TIMEOUT = 60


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
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
    )
    if proc.returncode != 0 or proc.stdout.strip() != "true":
        return False
    proc = subprocess.run(
        ["git", "-C", repo, "merge-base", "--is-ancestor", commit, head],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )
    return proc.returncode == 0


def compute_source_provenance(helper, repo, work, h):
    prov_dir = os.path.join(work, "prov")
    proc = subprocess.run(
        ["bash", "-c", 'set -e; . "$1"; write_source_provenance "$2" "$3"',
         "_", helper, repo, prov_dir],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        env=os.environ.copy()
    )
    require(proc.returncode == 0, "source provenance failed: " + proc.stderr)
    commit = open(os.path.join(prov_dir, "source-commit.txt"), encoding="utf-8").read().strip()
    dirty = open(os.path.join(prov_dir, "source-dirty.txt"), encoding="utf-8").read().strip()
    digest = open(os.path.join(prov_dir, "source-manifest.sha256"), encoding="utf-8").read().strip()
    return {"commit": commit, "dirty": dirty, "digest": digest, "dir": prov_dir}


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


def check_schema_set_against_repo(h, schema_dir, repo):
    repo_dir = os.path.join(repo, "schemas")
    names = sorted(n for n in os.listdir(repo_dir) if n.endswith(".json"))
    pkg_names = sorted(n for n in os.listdir(schema_dir) if n.endswith(".json"))
    ok = names == pkg_names == sorted(SELECTOR_SCHEMA_NAMES)
    detail = "schema names differ: %r" % pkg_names
    if ok:
        for name in names:
            if sha256_file(os.path.join(schema_dir, name)) != sha256_file(os.path.join(repo_dir, name)):
                ok = False
                detail = "schema bytes differ: " + name
                break
    h.check("schema-set-matches-repo", ok, detail)
    write_schema_manifest(h, schema_dir)


def shared_smoke_checks(h, dan_argv, sel_argv, env, inputs, work, label):
    config_example = os.path.join(inputs, "config-example.yaml")
    invalid_config = os.path.join(inputs, "invalid-alias.yaml")
    selection_config = os.path.join(inputs, "selection/config.yaml")
    selection_backlog = os.path.join(inputs, "selection/backlog.json")
    taisan_policy = os.path.join(inputs, "taisan/policy-revision.json")
    taisan_snapshot = os.path.join(inputs, "taisan/snapshot.json")
    taisan_request = os.path.join(inputs, "taisan/request.json")

    r = run_capture(h, "version", dan_argv + ["version"], env, 0)
    h.check("version-content", r["stdout"] == b"dan 0.1.0\n",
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
        require(doc.get("digest") == EXPECTED_DIGEST,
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
            require(doc.get("selection_digest") == EXPECTED_DIGEST, "bad selection digest"),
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
                            doc.get("digest") == EXPECTED_DIGEST,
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


def validate_github_summary(h, outdir, name, env, argv, token_bytes, expected_schema_root=None):
    r = run_capture(h, name, argv, env, 0, stdin_bytes=token_bytes)
    doc = check_json_output(
        h, name + "-content", r["stdout"],
        lambda d: (
            require(d.get("status") == "ok", "status is not ok: %r" % d.get("status")),
            require(d.get("complete") is True, "snapshot complete is not true"),
            require(d.get("schema_valid") is True, "snapshot schema_valid is not true"),
            require(d.get("token_leaked") is False, "token_leaked is not false"),
            require(isinstance(d.get("issues_count"), int) and d["issues_count"] >= 1,
                    "issues_count invalid"),
            require(isinstance(d.get("dependencies_count"), int) and d["dependencies_count"] >= 1,
                    "dependencies_count invalid"),
            require(isinstance(d.get("digest"), str) and re.fullmatch(r"[0-9a-f]{64}", d["digest"]),
                    "invalid semantic digest"),
            require(d.get("coverage") == {"issues": "complete", "dependencies": "complete",
                                          "in_flight": "complete"},
                    "snapshot coverage is not complete"),
        )
    )
    if doc and expected_schema_root:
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


def native_mode(args, h, repo, work, helper):
    target = args.target
    require(target in ("macos-arm64", "linux-x86_64"), "invalid --target")
    package = os.path.abspath(args.package)
    require(os.path.isfile(package), "missing archive: " + package)
    driver = os.path.abspath(args.github_driver)
    require(os.path.isfile(driver) and os.access(driver, os.X_OK),
            "missing verification-only github-smoke driver: " + driver)
    pkg_sha = sha256_file(package)
    with open(os.path.join(h.outdir, "package-sha256.txt"), "w", encoding="utf-8") as f:
        f.write("%s  %s\n" % (pkg_sha, os.path.basename(package)))

    prov = compute_source_provenance(helper, repo, work, h)
    h.check("source-clean", prov["dirty"] == "0",
            "source tree is not clean (source_dirty=%s)" % prov["dirty"])

    root_name = "dan-v0.1.0-" + target
    expected_rel = [
        "LICENSE", "PROVENANCE.json", "README.md", "USAGE.md",
        "dan", "dan-selector", "docs/cli-v1.md", "docs/dan.config.example.yaml",
        "docs/native-artifacts-v1.md", "docs/taisan-selector-v1.md",
    ] + ["schemas/" + name for name in sorted(SELECTOR_SCHEMA_NAMES)]

    try:
        tf = tarfile.open(package, "r:gz")
        members = tf.getmembers()
    except Exception as exc:
        raise SmokeError("cannot open archive: %s" % exc)
    actual_rel = []
    for m in members:
        require(m.isfile(), "archive contains non-regular entry: %s" % m.name)
        prefix = root_name + "/"
        require(m.name.startswith(prefix), "unexpected archive root: %s" % m.name)
        rel = m.name[len(prefix):]
        require(".." not in rel.split("/") and not rel.startswith("/"),
                "unsafe archive path: %s" % m.name)
        actual_rel.append(rel)
    actual_rel.sort()
    h.check("package-contents", actual_rel == sorted(expected_rel),
            "archive contents differ: %r" % actual_rel)
    with open(os.path.join(h.outdir, "package-contents.txt"), "w", encoding="utf-8") as f:
        for rel in actual_rel:
            f.write(root_name + "/" + rel + "\n")
    forbidden = [rel for rel in actual_rel
                 if rel == "github-smoke" or rel.startswith("rules/") or
                 rel.startswith("test/") or rel.startswith("experiments/") or
                 rel.startswith("compile-logs/")]
    h.check("package-excludes-verification-only", not forbidden,
            "verification-only entries present: %r" % forbidden)

    extract_root = os.path.join(work, "extract")
    pkg_root = os.path.join(extract_root, root_name)
    for m in members:
        dest = os.path.join(extract_root, m.name)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with tf.extractfile(m) as src, open(dest, "wb") as dst:
            dst.write(src.read())
        os.chmod(dest, m.mode & 0o777)
    tf.close()

    for rel in ("dan", "dan-selector"):
        path = os.path.join(pkg_root, rel)
        h.check("package-executable-" + rel,
                bool(os.stat(path).st_mode & stat.S_IXUSR),
                "packaged file is not executable: " + rel)
    for rel in ("LICENSE", "README.md", "USAGE.md", "PROVENANCE.json"):
        os.chmod(os.path.join(pkg_root, rel), 0o644)

    package_prov = read_json(os.path.join(pkg_root, "PROVENANCE.json"))
    toolchain = read_json(os.path.join(repo, "toolchain.json"))
    spinel = toolchain["spinel"]

    def check_prov():
        require(package_prov.get("schema") == "dan.distribution-provenance/v1", "bad schema")
        require(package_prov.get("version") == "0.1.0", "bad version")
        require(package_prov.get("target") == target, "bad target")
        recorded_commit = package_prov.get("source_commit")
        require(isinstance(recorded_commit, str) and re.fullmatch(r"[0-9a-f]{40}", recorded_commit),
                "invalid source_commit")
        require(is_commit_ancestor(repo, recorded_commit, prov["commit"]),
                "source_commit is not HEAD or an ancestor of HEAD: %r" % recorded_commit)
        require(int(package_prov.get("source_dirty")) == 0, "source_dirty is not 0")
        require(package_prov.get("source_manifest_sha256") == prov["digest"],
                "source manifest digest mismatch")
        sp = package_prov.get("spinel") or {}
        require(sp.get("tag") == spinel["tag"], "spinel tag mismatch")
        require(sp.get("commit") == spinel["commit"], "spinel commit mismatch")
        require(sp.get("binary_sha256") == spinel["binary_sha256"][target],
                "spinel binary hash mismatch")
        require(str(sp.get("version", "")).startswith(
            "spinel %s (%s)" % (spinel["tag"], spinel["commit"][:8])),
            "spinel version line mismatch")
        files = package_prov.get("files") or {}
        require(set(files.keys()) == set(expected_rel) - {"PROVENANCE.json"},
                "provenance file set mismatch")
        for rel, expected in files.items():
            actual = sha256_file(os.path.join(pkg_root, rel))
            require(actual == expected, "packaged file hash mismatch: " + rel)
        require(package_prov["artifacts"]["dan"] == files["dan"], "dan hash mismatch")
        require(package_prov["artifacts"]["dan-selector"] == files["dan-selector"],
                "dan-selector hash mismatch")
        require(package_prov["schemas"] == {name: files["schemas/" + name]
                                           for name in sorted(SELECTOR_SCHEMA_NAMES)},
                "schema provenance map mismatch")

    try:
        check_prov()
        h.pass_("package-provenance")
    except Exception as exc:
        h.fail("package-provenance", str(exc))
    shutil.copy2(os.path.join(pkg_root, "PROVENANCE.json"),
                 os.path.join(h.outdir, "package-provenance.json"))

    check_schema_set_against_repo(h, os.path.join(pkg_root, "schemas"), repo)

    # Dynamic library dependencies (approved system libraries + OpenSSL 3).
    otool = shutil.which("otool")
    ldd = shutil.which("ldd")
    manifest_lines = []
    blocks = {}
    if otool:
        for name in ("dan", "dan-selector"):
            proc = subprocess.run([otool, "-L", os.path.join(pkg_root, name)],
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            require(proc.returncode == 0, "otool failed for %s: %s" % (name, proc.stderr))
            lines = [line.strip() for line in proc.stdout.splitlines()[1:] if line.strip()]
            blocks[name] = lines
            manifest_lines.append("== " + name)
            manifest_lines.extend(lines)
    elif ldd:
        for name in ("dan", "dan-selector"):
            proc = subprocess.run([ldd, os.path.join(pkg_root, name)],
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
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if proc.returncode == 0:
            with open(os.path.join(h.outdir, "file.txt"), "w", encoding="utf-8") as f:
                f.write(proc.stdout)

    if target == "macos-arm64":
        allowed = ["libSystem", "libssl.3", "libcrypto.3"]
        policy = ("macos: allowed system libSystem + Homebrew openssl@3 "
                  "libssl.3/libcrypto.3 (explicitly documented)")
    else:
        allowed = ["libc.so", "libm.so", "ld-linux", "libssl.so.3", "libcrypto.so.3"]
        policy = ("linux: allowed glibc libc/libm/ld-linux + system OpenSSL 3 "
                  "libssl.so.3/libcrypto.so.3 (documented)")
    with open(os.path.join(h.outdir, "runtime-deps.txt"), "w", encoding="utf-8") as f:
        f.write("policy=" + policy + "\n")
        f.write("artifacts=dan,dan-selector\n")

    def check_dylibs():
        for name in ("dan", "dan-selector"):
            lines = blocks.get(name) or []
            require(lines, "missing dynamic dependency lines for " + name)
            for line in lines:
                if "linux-vdso.so.1" in line:
                    continue
                require(any(lib in line for lib in allowed),
                        "%s: unapproved dynamic library %s" % (name, line))
                require("ruby" not in line.lower() and "gem" not in line.lower(),
                        "%s: ruby/gem linked: %s" % (name, line))
            require(any("libssl" in line for line in lines),
                    "%s: missing OpenSSL libssl" % name)
            require(any("libcrypto" in line for line in lines),
                    "%s: missing OpenSSL libcrypto" % name)

    try:
        check_dylibs()
        h.pass_("runtime-dependencies")
    except Exception as exc:
        h.fail("runtime-dependencies", str(exc))

    empty_bin = os.path.join(work, "empty-bin")
    os.makedirs(empty_bin, exist_ok=True)
    proc = subprocess.run(["/bin/sh", "-c", "command -v ruby"],
                          env={"PATH": empty_bin}, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True)
    h.check("no-ruby-on-path", proc.returncode != 0 and proc.stdout.strip() == "",
            "ruby resolved despite empty PATH: %r" % proc.stdout.strip())

    prefix = []
    mask_ruby = bool(args.mask_ruby)
    mask_method = "none"
    if mask_ruby:
        if sys.platform == "darwin":
            sandbox_exec = shutil.which("sandbox-exec")
            require(sandbox_exec, "--mask-ruby requires sandbox-exec on macOS")
            ruby_paths = []
            for pattern in ("/usr/bin/ruby*", "/usr/local/bin/ruby*",
                            "/opt/homebrew/bin/ruby*"):
                ruby_paths.extend(glob.glob(pattern))
            ruby_paths = sorted(set(p for p in ruby_paths
                                    if os.path.lexists(p) and not os.path.isdir(p)))
            literals = " ".join('(literal "%s")' % p for p in ruby_paths)
            profile = "(version 1)(allow default)(deny process-exec %s)" % literals
            prefix = [sandbox_exec, "-p", profile]
            probe_ruby = shutil.which("ruby", path="/usr/bin:/bin")
            if probe_ruby:
                proc = subprocess.run(prefix + [probe_ruby, "--version"],
                                      env={"PATH": "/usr/bin:/bin"},
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                      text=True)
                h.check("mask-ruby-absent",
                        proc.returncode != 0 and "ruby 2" not in proc.stdout.lower(),
                        "ruby still executable under sandbox-exec mask: %r %r" %
                        (proc.stdout, proc.stderr))
            else:
                h.pass_("mask-ruby-absent")
            mask_method = "sandbox-exec-process-exec-deny"
        else:
            bwrap = shutil.which("bwrap")
            require(bwrap, "--mask-ruby requires bubblewrap (bwrap) on the host")
            mask_args = ["--ro-bind", "/", "/", "--bind", "/tmp", "/tmp",
                         "--proc", "/proc", "--dev", "/dev"]
            for directory in ("/usr/lib/ruby", "/usr/lib/x86_64-linux-gnu/ruby",
                              "/usr/lib64/ruby"):
                if os.path.isdir(directory):
                    mask_args.extend(["--tmpfs", directory])
            paths = []
            for pattern in ("/usr/bin/ruby*", "/usr/bin/gem*", "/usr/bin/irb*",
                            "/usr/bin/erb*", "/usr/bin/bundle*"):
                paths.extend(glob.glob(pattern))
            for path in sorted(set(paths)):
                if os.path.lexists(path) and not os.path.isdir(path):
                    mask_args.extend(["--ro-bind", "/dev/null", path])
            prefix = [bwrap] + mask_args
            proc = subprocess.run(prefix + ["/bin/sh", "-c", "command -v ruby"],
                                  env={"PATH": "/usr/bin:/bin"}, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True)
            h.check("mask-ruby-absent", proc.returncode != 0 and proc.stdout.strip() == "",
                    "ruby still resolvable under bubblewrap mask: %r" % proc.stdout.strip())
            mask_method = "bubblewrap-hide-ruby-files"
    with open(os.path.join(h.outdir, "no-ruby.txt"), "w", encoding="utf-8") as f:
        f.write("PATH=%s\n" % empty_bin)
        f.write("mask_ruby=%s\n" % ("1" if mask_ruby else "0"))
        f.write("mask_ruby_method=%s\n" % mask_method)

    env = {"PATH": empty_bin}
    inputs = stage_inputs(repo, work)
    dan_argv = prefix + [os.path.join(pkg_root, "dan")]
    sel_argv = prefix + [os.path.join(pkg_root, "dan-selector")]

    shared_smoke_checks(h, dan_argv, sel_argv, env, inputs, work, "native")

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

    token = sys.stdin.readline().strip()
    if not token:
        h.fail("github-smoke", "missing credential line on stdin")
        token_scan(h, h.outdir, token) if token else None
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
        validate_github_summary(
            h, h.outdir, "github-smoke",
            env, prefix + [github_bin, "ttbc-dev/dan"],
            (token + "\n").encode("utf-8")
        )
        token_scan(h, h.outdir, token)

    return {"mode": "native", "target": target, "package_sha256": pkg_sha,
            "source_commit": package_prov.get("source_commit", prov["commit"]),
            "source_manifest_sha256": prov["digest"]}


def gem_mode(args, h, repo, work, helper):
    package = os.path.abspath(args.package)
    require(os.path.isfile(package), "missing gem: " + package)
    ruby = os.path.abspath(args.ruby)
    require(os.access(ruby, os.X_OK), "ruby not executable: " + ruby)
    ruby_bin = os.path.dirname(ruby)
    gem_exe = os.path.join(ruby_bin, "gem")
    require(os.access(gem_exe, os.X_OK), "gem executable not found beside ruby")

    prov = compute_source_provenance(helper, repo, work, h)
    h.check("source-clean", prov["dirty"] == "0",
            "source tree is not clean (source_dirty=%s)" % prov["dirty"])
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
            require(m.get("version") == "0.1.0", "gem version is not 0.1.0"),
            require(m.get("license") == "MIT" or "MIT" in (m.get("licenses") or []),
                    "gem license is not MIT"),
            require(sorted(m.get("executables") or []) == ["dan", "dan-mcp", "dan-selector"],
                    "unexpected executables: %r" % (m.get("executables"),)),
            require(m.get("bindir") == "exe", "unexpected bindir"),
            require(str(m.get("required_ruby_version", "")).find("3.4") >= 0 and
                    str(m.get("required_ruby_version", "")).find("4.1") >= 0,
                    "unexpected required_ruby_version: %r" % m.get("required_ruby_version")),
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
        required_contents = [
            "LICENSE", "README.md", "toolchain.json",
            "lib/dan.rb", "lib/dan/version.rb", "lib/dan/schema.rb",
            "exe/dan", "exe/dan-selector", "exe/dan-mcp",
            "docs/cli-v1.md", "docs/taisan-selector-v1.md",
            "docs/native-artifacts-v1.md", "docs/distribution-v0.1.md",
            "docs/pins/release-v0.1.0.json",
        ] + ["schemas/" + name for name in SELECTOR_SCHEMA_NAMES]
        missing = [item for item in required_contents if item not in contents]
        forbidden = [item for item in contents
                     if item.startswith("test/") or item.startswith("experiments/") or
                     item == "github-smoke" or item.startswith("rules/")]
        h.check("gem-contents", not missing and not forbidden,
                "missing=%r forbidden=%r" % (missing, forbidden))
        h.check("gem-files-match-contents", meta.get("files") == sorted(contents),
                "gem spec files differ from package contents")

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

    installed_dir = os.path.join(gem_home, "gems", "dan-0.1.0")
    expected_schema_root = os.path.realpath(os.path.join(installed_dir, "schemas"))
    check_schema_set_against_repo(h, os.path.join(installed_dir, "schemas"), repo)

    # Installed gem source payload matches the current repository tree.
    def check_installed_source():
        matched = 0
        mismatches = []
        for base, dirs, names in os.walk(installed_dir):
            for name in sorted(names):
                full = os.path.join(base, name)
                rel = os.path.relpath(full, installed_dir)
                repo_file = os.path.join(repo, rel)
                if not os.path.isfile(repo_file):
                    mismatches.append("extra:" + rel)
                    continue
                if sha256_file(full) != sha256_file(repo_file):
                    mismatches.append("diff:" + rel)
                    continue
                matched += 1
        require(matched > 0, "no installed gem files compared")
        require(not mismatches, "installed gem source mismatch: %r" % mismatches[:8])
        h.pass_("gem-source-match")

    try:
        check_installed_source()
    except Exception as exc:
        h.fail("gem-source-match", str(exc))

    r = run_capture(
        h, "gem-schema-root",
        [ruby, "-e",
         'gem "dan", "= 0.1.0"; require "dan"; puts Dan::VERSION; puts Dan::Schema.schema_root'],
        gem_env, 0
    )
    schema_root_lines = r["stdout"].decode("utf-8", "replace").splitlines()
    def check_schema_root():
        require(len(schema_root_lines) == 2, "unexpected schema root output: %r" % schema_root_lines)
        require(schema_root_lines[0] == "0.1.0", "unexpected version: %r" % schema_root_lines[0])
        require(os.path.realpath(schema_root_lines[1]) == expected_schema_root,
                "schema_root %r != %r" % (schema_root_lines[1], expected_schema_root))
    try:
        check_schema_root()
        h.pass_("schema-discovery")
    except Exception as exc:
        h.fail("schema-discovery", str(exc))

    # Runtime dependencies: no runtime gems; optional MCP is not mandatory.
    r = run_capture(
        h, "installed-gem-dependencies",
        [ruby, "-rrubygems", "-rjson", "-e",
         's = Gem::Specification.find_by_name("dan", "= 0.1.0"); '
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
            require(not any(name in ("mcp", "ruby_mcp", "ruby-mcp")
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
         'begin; require "ruby_mcp"; exit 1; rescue LoadError; exit 0; end'],
        gem_env, 0
    )
    r = run_capture(h, "dan-mcp-optional", [mcp_bin], gem_env, 1)
    h.check("optional-mcp-not-mandatory",
            b"optional dependency ruby-mcp is not available" in r["stderr"] and
            r["stdout"] == b"",
            "dan-mcp did not fail with optional dependency message: %r" % r["stderr"][:300])
    with open(os.path.join(h.outdir, "runtime-deps.txt"), "w", encoding="utf-8") as f:
        f.write("gem_runtime_dependencies=[]\n")
        f.write("ruby=CRuby\n")
        f.write("optional_mcp=not installed; dan/dan-selector work; dan-mcp reports missing optional ruby-mcp\n")

    ruby_version = subprocess.run([ruby, "--version"], env={"PATH": ruby_bin + ":/usr/bin:/bin"},
                                  stdout=subprocess.PIPE, text=True).stdout.strip()
    with open(os.path.join(h.outdir, "runtime.txt"), "w", encoding="utf-8") as f:
        f.write("ruby=%s\n" % ruby_version)
        f.write("ruby_sha256=%s\n" % sha256_file(ruby))

    shared_smoke_checks(h, [dan_bin], [sel_bin], gem_env, inputs, work, "gem")

    token = sys.stdin.readline().strip()
    if not token:
        h.fail("github-smoke", "missing credential line on stdin")
    else:
        validate_github_summary(
            h, h.outdir, "github-smoke",
            gem_env,
            [ruby, os.path.join(inputs, "gem_github_smoke.rb"), "ttbc-dev/dan"],
            (token + "\n").encode("utf-8"),
            expected_schema_root=expected_schema_root
        )
        token_scan(h, h.outdir, token)

    return {"mode": "gem", "target": "ruby-gem", "package_sha256": pkg_sha,
            "source_commit": prov["commit"], "source_manifest_sha256": prov["digest"],
            "ruby_version": ruby_version}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=["native", "gem"], required=True)
    parser.add_argument("--package", required=True)
    parser.add_argument("--target")
    parser.add_argument("--outdir", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--ruby")
    parser.add_argument("--github-driver")
    parser.add_argument("--mask-ruby", action="store_true")
    args = parser.parse_args()

    repo = os.path.abspath(args.repo)
    helper = os.path.join(repo, "experiments/native-artifacts/source_provenance.sh")
    require(os.path.isfile(helper), "missing source provenance helper: " + helper)
    validate_scratch_dir(helper, "--outdir", args.outdir, repo)
    os.makedirs(args.outdir, exist_ok=True)
    for entry in os.listdir(args.outdir):
        path = os.path.join(args.outdir, entry)
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
        else:
            os.unlink(path)

    work = tempfile.mkdtemp(prefix="dan-release-smoke.", dir="/tmp")
    validate_scratch_dir(helper, "--workdir", work, repo)
    atexit.register(lambda: shutil.rmtree(work, ignore_errors=True))

    h = Harness(args.outdir)
    info = {}
    try:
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
