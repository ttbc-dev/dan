# frozen_string_literal: true

require_relative "test_helper"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "fileutils"

# Real Taisan launcher/admission integration tests (issue #19).
#
# These drive an actual `taisan` binary (built from the pinned Taisan commit
# 482ce118 when the gate runs) launching the actual `exe/dan-selector` executable through its
# bounded direct-argv exchange and admission path. They are an optional
# integration leg: without `TAISAN_BIN` pointing at a built `taisan`
# executable every test skips explicitly instead of claiming a pass.
#
# Prerequisites for the integration leg: `TAISAN_BIN` (executable built from
# the pinned Taisan commit 482ce118eccfb17b48d9b8c754fac2d00c8468f0) and the
# `sqlite3` CLI used to inspect the recorded Work specs. See
# docs/results/2026-12-24-taisan-selector-integration.md for the recorded run
# from the local-only f09179d1 commit/binary; that evidence is
# upstream-unverifiable because f09179d1 is absent from ttbc-dev/taisan on
# GitHub. The reproducible upstream integration run is recorded in
# docs/results/2026-12-28-taisan-upstream-integration.md.
#
# By default the launcher drives `RbConfig.ruby exe/dan-selector`; set
# `DAN_SELECTOR_BIN` to an executable built `dan-selector` artifact to drive
# the native selector instead (same wire exchange, no CRuby on its argv).
class TestTaisanIntegration < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  DAN_SELECTOR = File.join(ROOT, "exe", "dan-selector")
  FIXTURES = File.expand_path("fixtures/taisan", __dir__)
  POLICY = File.join(FIXTURES, "policy-revision.json")
  SNAPSHOT = File.join(FIXTURES, "snapshot.json")
  SUCCESS_RESPONSE = File.join(FIXTURES, "success-response.json")
  REQUEST = File.join(FIXTURES, "request.json")

  TASK_CONSTRAINTS = ["Run the full test suite."].freeze
  VERIFICATION_ARGV = ["bundle", "exec", "rake"].freeze
  REQUIRED_PERMISSIONS = ["workspace_write", "read_repository"].freeze

  # Golden proposal keys for the fixture snapshot/task defaults with no
  # exclusions (computed by Dan and recomputed by Taisan admission).
  GOLDEN_KEYS = [
    "a49da6a1b3afb4329ffc90ba2e6a92eb3b8aa247dda2d99e3125368e2d04bd5d",
    "4fc32c18e40fdbc9a545c80155bc19b76ddaa2bf8bd6e2c1b772ee1210ff171b"
  ].freeze

  def taisan_bin
    value = ENV["TAISAN_BIN"]
    return nil if value.nil? || value.empty?

    path = File.expand_path(value)
    raise "TAISAN_BIN=#{value.inspect} is not an executable" unless File.executable?(path)

    path
  end

  def selector_command
    value = ENV["DAN_SELECTOR_BIN"]
    return [RbConfig.ruby, DAN_SELECTOR] if value.nil? || value.empty?

    path = File.expand_path(value)
    raise "DAN_SELECTOR_BIN=#{value.inspect} is not an executable" unless File.executable?(path)

    [path]
  end

  def setup
    skip "set TAISAN_BIN to a built taisan executable to run Taisan integration" if taisan_bin.nil?
    skip "sqlite3 CLI is required for the Taisan integration leg" unless sqlite3_available?
  end

  def sqlite3_available?
    _out, _err, status = Open3.capture3("sqlite3", "--version")
    status.success?
  rescue Errno::ENOENT
    false
  end

  def fixture(path)
    JSON.parse(File.read(path))
  end

  def now_ms
    (Time.now.to_r * 1000).floor
  end

  def toml_value(value)
    JSON.generate(value)
  end

  def write_profile(dir, argv:, timeout_seconds: 10, policy_revision: 7)
    path = File.join(dir, "profile.toml")
    body = <<~TOML
      schema_version = 1

      [hosts.h1]
      adapter = "github"
      endpoint = "https://api.github.com"
      contract_version = 1

      [[hosts.h1.repositories]]
      id = "opaque-repo-a"
      use = "publication"

      [roles.publication]
      host = "h1"
      actor = "taisan-publisher"
      credential_ref = "env:TAISAN_TOKEN"

      [intake]
      enabled = true
      interval_minutes = 30
      timeout_seconds = #{timeout_seconds}
      pending_queue_limit = 10

      [intake.selector]
      adapter = "dan"
      selector_version = 1
      policy_revision = #{policy_revision}
      argv = #{toml_value(argv)}
      task_constraints = #{toml_value(TASK_CONSTRAINTS)}
      verification_argv = #{toml_value(VERIFICATION_ARGV)}
      required_permissions = #{toml_value(REQUIRED_PERMISSIONS)}
    TOML
    File.write(path, body)
    path
  end

  def selector_argv(dir, snapshot: File.join(dir, "snapshot.json"),
                    policy: File.join(dir, "policy-revision.json"), sidecar: nil)
    argv = selector_command + [
      "--policy", policy,
      "--snapshot", snapshot
    ]
    argv += ["--sidecar", sidecar] if sidecar
    argv
  end

  def workspace(tag)
    Dir.mktmpdir("dan-taisan-#{tag}") do |dir|
      FileUtils.cp(SNAPSHOT, File.join(dir, "snapshot.json"))
      FileUtils.cp(POLICY, File.join(dir, "policy-revision.json"))
      yield dir
    end
  end

  def isolated_env(dir, profile)
    {
      "TAISAN_CONFIG" => profile,
      "XDG_CONFIG_HOME" => File.join(dir, "xdg-config"),
      "XDG_STATE_HOME" => File.join(dir, "xdg-state")
    }
  end

  def run_taisan(dir, profile, *args)
    Open3.capture3(
      isolated_env(dir, profile),
      taisan_bin,
      "--db", File.join(dir, "workloop.db"),
      "--state-dir", dir,
      *args,
      chdir: dir
    )
  end

  def run_intake(dir, profile)
    out, err, status = run_taisan(dir, profile, "intake")
    assert status.success?, "taisan intake failed: #{err}\n#{out}"
    assert_equal "", err, "taisan intake stderr must stay empty"
    envelope = JSON.parse(out)
    assert_equal "1", envelope["schema_version"]
    assert_equal "accepted", envelope["status"], out
    envelope
  end

  def sqlite_json(dir, sql)
    out, err, status = Open3.capture3(
      "sqlite3", "-json", File.join(dir, "workloop.db"), sql
    )
    assert status.success?, "sqlite3 query failed: #{err}"
    return [] if out.strip.empty?

    JSON.parse(out)
  end

  def works(dir)
    sqlite_json(dir, "SELECT id FROM works ORDER BY id")
  end

  def specs(dir)
    rows = sqlite_json(dir, "SELECT work_id, payload FROM specs ORDER BY work_id, revision")
    rows.map { |row| [row.fetch("work_id"), JSON.parse(row.fetch("payload"))] }
  end

  def intake_runs(dir)
    sqlite_json(dir, "SELECT run_id, state, detail_code FROM intake_runs ORDER BY run_id")
  end

  def write_script(dir, name, body)
    path = File.join(dir, name)
    File.write(path, body)
    File.chmod(0o755, path)
    path
  end

  # AC: valid candidate maps to expected source/task and preserved order;
  # evidence sidecar correlates with the admitted proposal evidence. A
  # re-observation of an owned source (changed revision) is excluded and
  # never creates duplicate Work while the live Work holds its claim.
  def test_valid_intake_maps_sources_tasks_order_and_sidecar
    workspace("valid") do |dir|
      sidecar = File.join(dir, "record.json")
      profile = write_profile(
        dir, argv: selector_argv(dir, sidecar: sidecar)
      )

      envelope = run_intake(dir, profile)
      result = envelope.fetch("result")
      assert_equal "completed", result["state"]
      assert_equal true, result["launched"]
      assert_nil result["detail_code"]

      candidates = result.fetch("candidates")
      assert_equal 2, candidates.length, candidates.inspect
      assert_equal [0, 1], candidates.map { |c| c["ordinal"] }
      assert_equal %w[accepted accepted], candidates.map { |c| c["status"] }
      assert_equal GOLDEN_KEYS, candidates.map { |c| c["proposal_key"] }
      assert_equal GOLDEN_KEYS.map { |k| "proposal/dan:#{k}" },
                   candidates.map { |c| c["replay_key"] }
      work_ids = candidates.map { |c| c["work_id"] }
      assert_equal 2, work_ids.uniq.length
      assert work_ids.all? { |id| id.is_a?(String) && !id.empty? }

      assert File.exist?(sidecar), "sidecar evidence was not written"
      assert_equal 0o600, File.stat(sidecar).mode & 0o777
      raw = File.read(sidecar)
      assert_equal 1, raw.count("\n")
      record_doc = JSON.parse(raw)
      assert_equal "dan.selection-record/v1", record_doc["schema"]
      record = Dan::Domain::Loader.record(record_doc)
      assert_equal record_doc["digest"], record.digest
      assert_equal ["I_kwDO_issue1", "I_kwDO_issue2"],
                   record.candidates.map { |c| c.issue.identity.issue }
      assert_empty record.exclusions
      assert_equal "7", record.policy.revision
      request_ids = record.operational.request_ids
      assert_equal 1, request_ids.length
      assert_match(/\Aintake-req-/, request_ids.first)

      recorded = specs(dir)
      assert_equal work_ids.sort, recorded.map(&:first)
      payloads = recorded.to_h
      first = payloads.fetch(work_ids.first)
      second = payloads.fetch(work_ids.last)
      assert_equal "Add rate limiting", first["intent"]
      assert_equal "Fix flaky test", second["intent"]
      assert_equal [
        {
          "issue" => {
            "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
            "issue" => "11",
            "display_number" => 11
          },
          "source_revision" => "rev-1001",
          "content_digest" => "ace9a8bdb0fe66ed1d7092bf901356b52e11b397e70f8eb44b0fda5a62d9568d"
        }
      ], first["sources"]
      assert_equal [
        {
          "issue" => {
            "repository" => { "host" => "github.com", "repository" => "opaque-repo-a" },
            "issue" => "12",
            "display_number" => 12
          },
          "source_revision" => "rev-1002",
          "content_digest" => "6ae0578db16bb27360a264b10ee0fa6e867905112e867225e6e03f12c0f51147"
        }
      ], second["sources"]
      assert_equal ["Do not change public interfaces.", "Run the full test suite."],
                   first["constraints"]
      assert_equal [VERIFICATION_ARGV], first["verification_argv"]
      assert_equal first["constraints"], second["constraints"]
      assert_equal [VERIFICATION_ARGV], second["verification_argv"]

      # Re-observe the owned source with a changed revision: Taisan supplies
      # both live claims as request exclusions, Dan excludes them, and zero
      # additional Work is admitted. The recorded snapshot evidence stays
      # the original revision.
      changed = fixture(File.join(dir, "snapshot.json"))
      changed["issues"][0]["revision"] = "rev-2001"
      File.write(File.join(dir, "snapshot.json"), JSON.generate(changed))
      second_envelope = run_intake(dir, profile)
      second_result = second_envelope.fetch("result")
      assert_equal "completed", second_result["state"]
      assert_equal [], second_result.fetch("candidates")
      assert_equal work_ids.sort, works(dir).map { |w| w["id"] }
      assert_equal first["sources"], specs(dir).to_h.fetch(work_ids.first)["sources"]

      second_doc = JSON.parse(File.read(sidecar))
      second_record = Dan::Domain::Loader.record(second_doc)
      assert_empty second_record.candidates
      assert_equal ["I_kwDO_issue1", "I_kwDO_issue2"],
                   second_record.exclusions.map { |ref| ref.identity.issue }.sort
      assert_equal "7", second_record.policy.revision
      observed = second_doc.dig("snapshot", "payload", "issues")
                            .find { |issue| issue["issue"] == "I_kwDO_issue1" }
      assert_equal "rev-2001", observed["revision"],
                   "second invocation must observe the changed-revision snapshot"
    end
  end

  # AC: malformed selector output admits zero Work and records one bounded
  # failed run.
  def test_malformed_response_admits_zero_work
    workspace("malformed") do |dir|
      script = write_script(dir, "malformed.rb", <<~RUBY)
        $stdin.binmode.read
        $stdout.binmode.write("{not json")
      RUBY
      profile = write_profile(dir, argv: [RbConfig.ruby, script])

      envelope = run_intake(dir, profile)
      result = envelope.fetch("result")
      assert_equal "failed", result["state"]
      assert_equal "malformed_response", result["detail_code"]
      assert_equal true, result["launched"]
      assert_equal [], result.fetch("candidates")
      assert_equal [], works(dir)
      assert_equal [{ "run_id" => "intake-1", "state" => "failed",
                      "detail_code" => "malformed_response" }], intake_runs(dir)
    end
  end

  # AC: a schema-valid-looking response whose proposal key does not match
  # the recomputed proposal-v1 identity admits zero Work (whole-response
  # rejection, never partial acceptance).
  def test_wrong_proposal_key_response_admits_zero_work
    workspace("wrong-key") do |dir|
      script = write_script(dir, "wrong_key.rb", <<~RUBY)
        require "json"
        request = JSON.parse($stdin.read)
        response = JSON.parse(File.read(ARGV.fetch(0)))
        response["request_id"] = request["request_id"]
        response["candidates"].first["key"] = "0" * 64
        $stdout.write(JSON.generate(response))
      RUBY
      profile = write_profile(
        dir, argv: [RbConfig.ruby, script, SUCCESS_RESPONSE]
      )

      envelope = run_intake(dir, profile)
      result = envelope.fetch("result")
      assert_equal "failed", result["state"]
      assert_equal "contract_proposal_key", result["detail_code"]
      assert_equal [], result.fetch("candidates")
      assert_equal [], works(dir)
    end
  end

  # AC: launcher monotonic timeout terminates the selector process group,
  # records the bounded deadline diagnostic, and admits zero Work.
  def test_launcher_monotonic_timeout_admits_zero_work
    workspace("timeout") do |dir|
      pid_path = File.join(dir, "selector-pids.json")
      script = write_script(dir, "slow.rb", <<~RUBY)
        require "json"
        child = Process.spawn("/bin/sleep", "30")
        File.write(ARGV.fetch(0), JSON.generate("selector" => Process.pid, "child" => child))
        $stdin.binmode.read
        sleep 30
      RUBY
      profile = write_profile(
        dir, argv: [RbConfig.ruby, script, pid_path], timeout_seconds: 1
      )

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      envelope = run_intake(dir, profile)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      result = envelope.fetch("result")
      assert_equal "failed", result["state"]
      assert_equal "exchange_deadline", result["detail_code"]
      assert_equal true, result["launched"]
      assert_equal [], result.fetch("candidates")
      assert_equal [], works(dir)
      assert_operator elapsed, :>=, 0.8
      assert_operator elapsed, :<, 5.0, "launcher did not enforce its 1s deadline"

      pids = JSON.parse(File.read(pid_path)).values
      assert_equal 2, pids.length
      assert pids.all? { |pid| pid.is_a?(Integer) && pid.positive? }
      gone = false
      60.times do
        alive = pids.select do |pid|
          Process.kill(0, pid)
          true
        rescue Errno::ESRCH
          false
        end
        if alive.empty?
          gone = true
          break
        end
        sleep 0.05
      end
      assert gone, "launcher did not terminate the selector process group (pids #{pids.inspect})"
    end
  end

  # AC: Dan fail-closed failure responses (unresolvable policy revision and
  # incomplete source observation) pass through the real launcher as
  # bounded run failures and admit zero Work.
  def test_dan_failure_responses_admit_zero_work
    workspace("policy-mismatch") do |dir|
      profile = write_profile(
        dir,
        argv: selector_argv(
          dir,
          policy: File.join(dir, "policy-revision.json"),
          snapshot: File.join(dir, "snapshot.json")
        ),
        policy_revision: 9
      )
      envelope = run_intake(dir, profile)
      result = envelope.fetch("result")
      assert_equal "failed", result["state"]
      assert_equal "adapter_invalid_request", result["detail_code"]
      assert_equal [], result.fetch("candidates")
      assert_equal [], works(dir)
    end

    workspace("incomplete") do |dir|
      snapshot_path = File.join(dir, "snapshot.json")
      snapshot = fixture(snapshot_path)
      snapshot["complete"] = false
      snapshot["coverage"]["issues"] = "incomplete"
      File.write(snapshot_path, JSON.generate(snapshot))
      profile = write_profile(
        dir,
        argv: selector_argv(
          dir,
          policy: File.join(dir, "policy-revision.json"),
          snapshot: snapshot_path
        )
      )
      envelope = run_intake(dir, profile)
      result = envelope.fetch("result")
      assert_equal "failed", result["state"]
      assert_equal "adapter_source_unavailable", result["detail_code"]
      assert_equal [], result.fetch("candidates")
      assert_equal [], works(dir)
    end
  end

  # AC: expired deadline is rejected as one bounded wire failure response
  # from the actual Dan selector executable (exit 0, schema-valid failure).
  def test_expired_deadline_is_bounded_wire_rejection
    request = fixture(REQUEST)
    request["deadline_unix_ms"] = now_ms - 1
    out, err, status = Open3.capture3(
      *selector_command,
      "--policy", POLICY,
      "--snapshot", SNAPSHOT,
      stdin_data: JSON.generate(request)
    )
    assert_equal 0, status.exitstatus
    assert_equal "", err
    assert_equal 1, out.count("\n")
    doc = JSON.parse(out)
    assert_empty Dan::Schema.check("taisan.selector-protocol/v1", doc)
    assert_equal "error", doc["status"]
    assert_equal "deadline_exceeded", doc.dig("error", "code")
    assert_equal "req-001", doc["request_id"]
  end

  # AC: conflicting ownership acquired while validation is in flight is a
  # bounded admission rejection (zero new Work), not malformed-output
  # acceptance and not a duplicate Work.
  def test_ownership_race_rejects_candidates_with_zero_new_work
    workspace("race") do |dir|
      inner_snapshot = fixture(File.join(dir, "snapshot.json"))
      propose_snapshot = File.join(dir, "inner_snapshot.json")
      File.write(propose_snapshot, JSON.generate({
        "issues" => inner_snapshot["issues"].map do |issue|
          {
            "issue" => {
              "repository" => issue["repository"],
              # Taisan's GitHub source identity is the emitted decimal
              # display_number (#51); the inner claim must name the same
              # source identity the outer selector emits.
              "issue" => issue["display_number"].to_s,
              "display_number" => issue["display_number"]
            },
            "state" => issue["state"],
            "revision" => issue["revision"],
            "content_digest" => issue["content_digest"],
            "title" => issue["title"]
          }
        end,
        "cursor" => nil,
        "fetched_unix_seconds" => 1_798_075_253
      }))

      # Materialize the store/config the inner propose command reads, then
      # overlay the fixed host/repository identity and selector config.
      out, err, status = run_taisan(dir, nil, "work-list")
      assert status.success?, "work-list failed: #{err}\n#{out}"
      config_path = File.join(dir, "workloop.config.json")
      config = fixture(config_path)
      config["host_instance"] = "github.com"
      config["repository"] = "opaque-repo-a"
      config["adapter"] = "github"
      config["selector"] = {
        "adapter" => "dan",
        "policy_revision" => 7,
        "allowlist" => ["opaque-repo-a"],
        "excluded" => [],
        "max_proposals" => 5,
        "task_constraints" => [],
        "verification_argv" => [],
        "required_permissions" => []
      }
      File.write(config_path, JSON.pretty_generate(config))

      wrapper = write_script(dir, "race.rb", <<~RUBY)
        require "json"
        require "open3"
        taisan, config, db, state, inner, policy, snapshot, *selector = ARGV
        request = $stdin.binmode.read
        out, err, status = Open3.capture3(
          taisan, "--db", db, "--config", config, "--state-dir", state,
          "propose", "--snapshot", inner
        )
        abort "inner propose failed: \#{err} \#{out}" unless status.success?
        inner_result = JSON.parse(out)
        unless inner_result["status"] == "accepted" &&
               inner_result.dig("result", "proposals").all? { |p| p["status"] == "accepted" }
          abort "inner propose did not accept: \#{out}"
        end
        resp_out, resp_err, resp_status = Open3.capture3(
          *selector, "--policy", policy, "--snapshot", snapshot,
          stdin_data: request
        )
        $stderr.write(resp_err) unless resp_err.empty?
        $stdout.binmode.write(resp_out)
        exit resp_status.exitstatus
      RUBY

      argv = [
        RbConfig.ruby, wrapper,
        taisan_bin, config_path, File.join(dir, "workloop.db"), dir,
        propose_snapshot,
        File.join(dir, "policy-revision.json"), File.join(dir, "snapshot.json"),
        *selector_command
      ]
      profile = write_profile(dir, argv: argv)

      envelope = run_intake(dir, profile)
      result = envelope.fetch("result")
      assert_equal "completed", result["state"]
      assert_nil result["detail_code"]
      candidates = result.fetch("candidates")
      assert_equal 2, candidates.length
      assert_equal [0, 1], candidates.map { |c| c["ordinal"] }
      # Upstream Taisan admission treats a live issue-claim conflict over a
      # newly acquired source as a transient condition refusal: the
      # candidate is `capacity_deferred` with the `ineligible` reason and no
      # persisted command decision (no command_id), so a later run decides
      # it fresh once ownership clears (docs/selector-protocol.md).
      assert_equal %w[capacity_deferred capacity_deferred],
                   candidates.map { |c| c["status"] }
      assert_equal %w[ineligible ineligible], candidates.map { |c| c["status_reason"] }
      assert_equal GOLDEN_KEYS, candidates.map { |c| c["proposal_key"] }
      assert candidates.all? { |c| c["work_id"].nil? }
      assert candidates.all? { |c| c["command_id"].nil? }

      # Only the inner propose claims exist; the race added no Work.
      assert_equal 2, works(dir).length
      assert_equal 2, specs(dir).length
    end
  end
end
