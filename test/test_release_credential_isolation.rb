# frozen_string_literal: true

require_relative "test_helper"
require "fileutils"
require "json"
require "open3"
require "shellwords"
require "tmpdir"

# Regression coverage for release credential isolation: a synthetic stdin
# sentinel must be unavailable to helper/verification subprocesses, and only
# the explicitly selected GitHub observation driver may receive it.
class TestReleaseCredentialIsolation < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  RUN_MATRIX = File.join(ROOT, "experiments/native-artifacts/run_matrix.sh")
  SMOKE = File.join(ROOT, "experiments/release/smoke_distribution.py")
  SENTINEL = "ghs_synthetic_credential_0123456789abcdef"

  def write_executable(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    File.chmod(0o755, path)
  end

  def files_containing(dir, token)
    return [] unless File.directory?(dir)
    Dir.glob(File.join(dir, "**/*"), File::FNM_DOTMATCH).select do |path|
      File.file?(path) && File.binread(path).include?(token)
    end
  end

  def build_matrix_fixture(dir)
    repo = File.join(dir, "repo")
    probe = File.join(dir, "probe")
    %w[
      experiments/native-artifacts lib exe test/fixtures/selection
      test/fixtures/taisan test/fixtures/config/invalid
      test/fixtures/custom_rules docs schemas .github/workflows
    ].each { |rel| FileUtils.mkdir_p(File.join(repo, rel)) }
    FileUtils.mkdir_p(probe)

    FileUtils.cp_r(File.join(ROOT, "schemas/."), File.join(repo, "schemas"))
    %w[backlog.json config.json].each do |name|
      FileUtils.cp(File.join(ROOT, "test/fixtures/selection", name),
                   File.join(repo, "test/fixtures/selection", name))
    end
    Dir[File.join(ROOT, "test/fixtures/taisan/*")].each do |src|
      FileUtils.cp(src, File.join(repo, "test/fixtures/taisan"))
    end
    Dir[File.join(ROOT, "test/fixtures/config/invalid/*")].each do |src|
      FileUtils.cp(src, File.join(repo, "test/fixtures/config/invalid"))
    end
    %w[echo_rule crash_rule malformed_rule hang_rule stubborn_rule].each do |name|
      FileUtils.cp(File.join(ROOT, "test/fixtures/custom_rules/#{name}.rb"),
                   File.join(repo, "test/fixtures/custom_rules/#{name}.rb"))
    end
    FileUtils.cp(File.join(ROOT, "docs/dan.config.example.yaml"),
                 File.join(repo, "docs/dan.config.example.yaml"))
    FileUtils.cp(File.join(ROOT, "toolchain.json"), File.join(repo, "toolchain.json"))
    File.write(File.join(repo, "lib/base.rb"), "class Base; end\n")
    File.write(File.join(repo, "exe/dan"), "#!/bin/sh\nexit 0\n")
    File.write(File.join(repo, "test/test_stub.rb"), "# stub\n")
    File.write(File.join(repo, ".github/workflows/ci.yml"), "name: CI\n")
    File.write(File.join(repo, "Rakefile"), "# rakefile\n")
    File.write(File.join(repo, "Gemfile"), "# gemfile\n")
    File.write(File.join(repo, "dan.gemspec"), "# gemspec\n")

    source_leak = File.join(probe, "source-leak.txt")
    source_env = File.join(probe, "source-env.txt")
    source_args = File.join(probe, "source-args.txt")
    real_helper = File.read(
      File.join(ROOT, "experiments/native-artifacts/source_provenance.sh"))
    probe_lines = <<~SH
      /bin/sh -c 'IFS= read -r __probe_line || true; printf "%s\\n" "${__probe_line:-}" >> "$1"' _ #{Shellwords.escape(source_leak)}
      /usr/bin/env > #{Shellwords.escape(source_env)}
      printf '%s\\n' "$@" > #{Shellwords.escape(source_args)}
    SH
    helper_path = File.join(repo, "experiments/native-artifacts/source_provenance.sh")
    File.write(helper_path, probe_lines + real_helper)

    dan_probe = <<~SH
      #!/bin/sh
      IFS= read -r __probe_line || true
      printf 'dan:%s\\n' "${__probe_line:-}" >> #{Shellwords.escape(File.join(probe, "dan-leak.txt"))}
      /usr/bin/env > #{Shellwords.escape(File.join(probe, "dan-env.txt"))}
      printf '%s\\n' "$@" > #{Shellwords.escape(File.join(probe, "dan-args.txt"))}
      exit 0
    SH
    selector_probe = <<~SH
      #!/bin/sh
      IFS= read -r __probe_line || true
      printf 'selector:%s\\n' "${__probe_line:-}" >> #{Shellwords.escape(File.join(probe, "selector-leak.txt"))}
      exit 0
    SH

    native = File.join(dir, "native")
    FileUtils.mkdir_p(File.join(native, "rules"))
    FileUtils.cp_r(File.join(ROOT, "schemas"), File.join(native, "schemas"))
    write_executable(File.join(native, "dan"), dan_probe)
    write_executable(File.join(native, "dan-selector"), selector_probe)
    %w[echo_rule crash_rule malformed_rule hang_rule stubborn_rule].each do |name|
      write_executable(File.join(native, "rules", name), "#!/bin/sh\nexit 0\n")
    end
    toolchain = JSON.parse(File.read(File.join(ROOT, "toolchain.json")))
    File.write(File.join(native, "spinel-sha256.txt"),
               toolchain.dig("spinel", "binary_sha256", "macos-arm64") + "\n")

    receipt = File.join(probe, "driver-receipt.txt")
    driver = <<~SH
      #!/bin/sh
      IFS= read -r __driver_token || true
      if [ "${__driver_token:-}" = #{Shellwords.escape(SENTINEL)} ]; then
        printf 'matched\\n' > #{Shellwords.escape(receipt)}
      else
        printf 'mismatch\\n' > #{Shellwords.escape(receipt)}
      fi
      /usr/bin/env > #{Shellwords.escape(File.join(probe, "driver-env.txt"))}
      printf '%s\\n' "$@" > #{Shellwords.escape(File.join(probe, "driver-args.txt"))}
      printf '%s\\n' '{"status":"ok","complete":true,"schema_valid":true,"token_leaked":false,"issues_count":1,"dependencies_count":1,"digest":"dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"}'
      exit 0
    SH
    write_executable(File.join(native, "github-smoke"), driver)

    {
      repo: repo, probe: probe, native: native, source_leak: source_leak,
      source_env: source_env, source_args: source_args,
      dan_leak: File.join(probe, "dan-leak.txt"),
      dan_env: File.join(probe, "dan-env.txt"),
      dan_args: File.join(probe, "dan-args.txt"),
      selector_leak: File.join(probe, "selector-leak.txt"),
      driver_receipt: receipt,
      driver_env: File.join(probe, "driver-env.txt"),
      driver_args: File.join(probe, "driver-args.txt")
    }
  end

  def matrix_command(fixture, outdir, stage)
    [
      RUN_MATRIX, "--leg", "native-macos-arm64",
      "--native-dir", fixture[:native], "--repo", fixture[:repo],
      "--stage", stage, "--outdir", outdir, "--github"
    ]
  end

  def assert_no_token_in(path, label)
    return unless File.file?(path)
    refute_includes File.binread(path), SENTINEL,
                    "#{label} must not contain the credential sentinel"
  end

  def test_run_matrix_isolates_stdin_credential_and_only_driver_receives_it
    Dir.mktmpdir("dan-cred-matrix", "/tmp") do |dir|
      fixture = build_matrix_fixture(dir)
      outdir = File.join(dir, "out")
      stage = File.join(dir, "stage")
      env = { "SOURCE_COMMIT" => "a" * 40, "SOURCE_DIRTY" => "0" }
      _out, err, status = Open3.capture3(
        env, *matrix_command(fixture, outdir, stage),
        stdin_data: SENTINEL + "\n"
      )
      log = File.read(File.join(outdir, "leg.txt"))
      assert_includes log, "PASS github-smoke (rc=0)", err
      assert_includes log, "PASS github-smoke-token-scan", err
      assert_equal "matched\n", File.read(fixture[:driver_receipt]),
                   "designated observation driver did not receive the credential"
      assert_equal 1, status.exitstatus,
                   "fixture's stubbed CLI scenarios are expected to fail checks"

      [
        [fixture[:source_leak], "sourced provenance helper subprocess"],
        [fixture[:source_env], "sourced provenance helper environment"],
        [fixture[:source_args], "sourced provenance helper arguments"],
        [fixture[:dan_leak], "native executable stdin"],
        [fixture[:dan_env], "native executable environment"],
        [fixture[:dan_args], "native executable arguments"],
        [fixture[:selector_leak], "native selector stdin"],
        [fixture[:driver_env], "observation driver environment"],
        [fixture[:driver_args], "observation driver arguments"]
      ].each { |path, label| assert_no_token_in(path, label) }
      assert_empty files_containing(outdir, SENTINEL),
                   "recorded outputs must not contain the credential sentinel"

      # Missing credential remains fail-closed.
      outdir2 = File.join(dir, "out-missing")
      stage2 = File.join(dir, "stage-missing")
      _o, _e, missing_status = Open3.capture3(
        env, *matrix_command(fixture, outdir2, stage2), stdin_data: ""
      )
      refute missing_status.success?, "missing credential must fail closed"
      assert_includes File.read(File.join(outdir2, "leg.txt")),
                      "FAIL github-smoke: missing credential line on stdin"
    end
  end

  def build_smoke_probe_repo(dir)
    repo = File.join(dir, "repo")
    probe = File.join(dir, "probe")
    FileUtils.mkdir_p(File.join(repo, "experiments/native-artifacts"))
    FileUtils.mkdir_p(probe)
    leak = File.join(probe, "helper-leak.txt")
    env_file = File.join(probe, "helper-env.txt")
    args_file = File.join(probe, "helper-args.txt")
    helper = <<~SH
      #!/usr/bin/env bash
      /bin/sh -c 'IFS= read -r __probe_line || true; printf "%s\\n" "${__probe_line:-}" >> "$1"' _ #{Shellwords.escape(leak)}
      /usr/bin/env > #{Shellwords.escape(env_file)}
      printf '%s\\n' "$@" > #{Shellwords.escape(args_file)}
      validate_safe_scratch_dir() { return 0; }
    SH
    File.write(File.join(repo, "experiments/native-artifacts/source_provenance.sh"), helper)
    { repo: repo, leak: leak, env: env_file, args: args_file }
  end

  def test_smoke_distribution_reads_credential_before_early_subprocess_in_gem_and_native
    Dir.mktmpdir("dan-cred-smoke", "/tmp") do |dir|
      fixture = build_smoke_probe_repo(dir)
      env = { "GH_TOKEN" => SENTINEL, "GITHUB_TOKEN" => SENTINEL }
      invocations = [
        ["gem", [
          "--mode", "gem", "--package", File.join(dir, "dan-0.1.1.gem"),
          "--ruby", "/bin/true"
        ]],
        ["native", [
          "--mode", "native", "--target", "macos-arm64",
          "--package", File.join(dir, "dan-v0.1.1-macos-arm64.tar.gz"),
          "--github-driver", "/bin/true"
        ]]
      ]
      invocations.each do |mode, mode_args|
        outdir = File.join(dir, "out-#{mode}")
        _out, err, status = Open3.capture3(
          env, "python3", SMOKE, "--repo", fixture[:repo],
          "--outdir", outdir, *mode_args, stdin_data: SENTINEL + "\n"
        )
        refute status.success?, "#{mode}: missing fixture package must fail: #{err}"
        assert File.file?(File.join(outdir, "smoke.txt")), "#{mode}: missing smoke log"
        assert_no_token_in(fixture[:leak], "#{mode} early helper subprocess")
        assert_no_token_in(fixture[:env], "#{mode} early helper environment")
        assert_no_token_in(fixture[:args], "#{mode} early helper arguments")
        assert_empty files_containing(outdir, SENTINEL),
                     "#{mode}: recorded outputs must not contain the credential"
      end
    end
  end

  def test_smoke_observation_driver_receives_credential_without_env_or_arg_leak
    Dir.mktmpdir("dan-cred-observation", "/tmp") do |dir|
      driver = File.join(dir, "driver.py")
      receipt = File.join(dir, "receipt.txt")
      env_dump = File.join(dir, "driver-env.json")
      args_dump = File.join(dir, "driver-args.json")
      File.write(driver, <<~PY)
        #!/usr/bin/env python3
        import json, os, sys
        token = sys.stdin.readline().strip()
        with open(#{receipt.inspect}, "w", encoding="utf-8") as f:
            f.write("matched\\n" if token == #{SENTINEL.inspect} else "mismatch\\n")
        with open(#{env_dump.inspect}, "w", encoding="utf-8") as f:
            json.dump(dict(os.environ), f, sort_keys=True)
        with open(#{args_dump.inspect}, "w", encoding="utf-8") as f:
            json.dump(sys.argv, f)
        print(json.dumps({
            "status": "ok", "complete": True, "schema_valid": True,
            "token_leaked": False, "issues_count": 1, "dependencies_count": 1,
            "digest": "d" * 64,
            "coverage": {"issues": "complete", "dependencies": "complete",
                         "in_flight": "complete"}
        }))
      PY
      File.chmod(0o755, driver)
      fail_driver = File.join(dir, "fail_driver.py")
      File.write(fail_driver, <<~PY)
        #!/usr/bin/env python3
        import json, sys
        sys.stdin.readline()
        print(json.dumps({
            "status": "failed", "failure_code": "test", "detail": "failed",
            "token_leaked": False
        }))
        sys.exit(1)
      PY
      File.chmod(0o755, fail_driver)

      outdir = File.join(dir, "out-ok")
      outdir_missing = File.join(dir, "out-missing")
      outdir_failed = File.join(dir, "out-failed")
      pin_ok = File.join(dir, "pin-ok.json")
      pin_missing = File.join(dir, "pin-missing.json")
      pin_failed = File.join(dir, "pin-failed.json")
      [outdir, outdir_missing, outdir_failed].each { |d| FileUtils.mkdir_p(d) }

      program = <<~'PY'
        import contextlib, importlib.util, io, json, sys, types
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location("smoke_distribution", sys.argv[1])
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        driver, fail_driver = sys.argv[2], sys.argv[3]
        sentinel = sys.argv[4]
        paths = dict(zip(
            ["ok_dir", "missing_dir", "failed_dir", "pin_ok", "pin_missing", "pin_failed"],
            sys.argv[5:11]))

        def invoke(outdir, token, argv, pin):
            h = mod.Harness(outdir)
            args = types.SimpleNamespace(
                github_token=token, expected_github=None,
                github_observation_pin_out=pin)
            with contextlib.redirect_stdout(io.StringIO()):
                doc = mod.observe_github(h, args, {"PATH": "/usr/bin:/bin"}, argv)
                rc = h.finish()
            return {
                "rc": rc, "doc_ok": bool(doc and doc.get("status") == "ok"),
                "log": open(h.smoke_path, encoding="utf-8").read(),
                "pin_exists": __import__("os").path.isfile(pin),
            }

        result = {
            "ok": invoke(paths["ok_dir"], sentinel,
                         [driver, "ttbc-dev/dan"], paths["pin_ok"]),
            "missing": invoke(paths["missing_dir"], "",
                              [driver, "ttbc-dev/dan"], paths["pin_missing"]),
            "failed": invoke(paths["failed_dir"], sentinel,
                             [fail_driver, "ttbc-dev/dan"], paths["pin_failed"]),
        }
        print(json.dumps(result))
      PY
      out, err, status = Open3.capture3(
        "python3", "-B", "-c", program, SMOKE, driver, fail_driver, SENTINEL,
        outdir, outdir_missing, outdir_failed, pin_ok, pin_missing, pin_failed
      )
      assert status.success?, err
      result = JSON.parse(out)

      assert_equal 0, result.dig("ok", "rc")
      assert_equal true, result.dig("ok", "doc_ok")
      assert_equal true, result.dig("ok", "pin_exists")
      assert_equal "matched\n", File.read(receipt)
      assert_no_token_in(env_dump, "observation driver environment")
      assert_no_token_in(args_dump, "observation driver arguments")
      assert_no_token_in(pin_ok, "observation pin")
      assert_empty files_containing(outdir, SENTINEL),
                   "observation outputs must not contain the credential"

      assert_equal 1, result.dig("missing", "rc")
      assert_equal false, result.dig("missing", "pin_exists")
      assert_includes result.dig("missing", "log"),
                      "FAIL github-smoke: missing credential line on stdin"

      assert_equal 1, result.dig("failed", "rc")
      assert_equal false, result.dig("failed", "pin_exists")
      assert_includes result.dig("failed", "log"), "FAIL github-smoke"
    end
  end
end
