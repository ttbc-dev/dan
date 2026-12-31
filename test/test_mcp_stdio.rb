# frozen_string_literal: true

require_relative "test_helper"
require "dan/adapters/mcp"
require "open3"
require "rbconfig"
require "json"
require "tmpdir"

# Real stdio integration tests for the separate dan-mcp entry point and the
# pinned aot_mcp library (issue #22; renamed from ruby-mcp/M2). They run
# only when the pinned aot_mcp lib directory is supplied via AOT_MCP_LIB;
# absence skips the
# integration leg explicitly instead of claiming a pass.
class TestMcpStdio < Minitest::Test
  REPO_ROOT = File.expand_path("..", __dir__)
  MCP_EXE = File.join(REPO_ROOT, "exe/dan-mcp")
  SELECTION_FIXTURES = File.expand_path("fixtures/selection", __dir__)
  CONFIG_FIXTURES = File.expand_path("fixtures/config", __dir__)
  SECRET_MARKER = "DAN_SECRET_ENV_MARKER_5d9c2f"

  def aot_mcp_lib
    lib = ENV["AOT_MCP_LIB"]
    return nil if lib.nil? || lib.empty?
    return lib if File.file?(File.join(lib, "aot_mcp.rb"))

    raise "AOT_MCP_LIB=#{lib.inspect} does not contain aot_mcp.rb; " \
          "unset it to skip the MCP stdio integration tests"
  end

  def setup
    skip "set AOT_MCP_LIB to the pinned aot_mcp lib directory to run MCP stdio integration" if aot_mcp_lib.nil?
  end

  def selection_fixture(name)
    File.join(SELECTION_FIXTURES, name)
  end

  def run_stdio(lines, extra_env = {})
    env = {
      "RUBYLIB" => aot_mcp_lib,
      "GITHUB_TOKEN" => SECRET_MARKER,
      "GH_TOKEN" => SECRET_MARKER
    }.merge(extra_env)
    Open3.capture3(
      env, RbConfig.ruby, MCP_EXE,
      stdin_data: lines.join("\n") + "\n",
      chdir: REPO_ROOT
    )
  end

  def request(id, method, params = nil)
    frame = { "jsonrpc" => "2.0", "id" => id, "method" => method }
    frame["params"] = params unless params.nil?
    JSON.generate(frame)
  end

  def notification(method, params = nil)
    frame = { "jsonrpc" => "2.0", "method" => method }
    frame["params"] = params unless params.nil?
    JSON.generate(frame)
  end

  def call_tool(id, name, arguments)
    request(id, "tools/call", { "name" => name, "arguments" => arguments })
  end

  def parse_responses(stdout)
    stdout.lines.map(&:chomp).reject(&:empty?).map do |line|
      begin
        JSON.parse(line)
      rescue JSON::ParserError
        flunk "stdout line is not valid JSON-RPC (clean MCP stdout violated): #{line.inspect}"
      end
    end
  end

  def index_responses(responses)
    by_id = {}
    without_id = []
    responses.each do |frame|
      assert_equal "2.0", frame["jsonrpc"], "every frame must be JSON-RPC 2.0"
      assert(frame.key?("result") ^ frame.key?("error"), "frame must carry exactly one of result/error: #{frame.inspect}")
      if frame.key?("id")
        refute by_id.key?(frame["id"]), "duplicate response id #{frame['id']}"
        by_id[frame["id"]] = frame
      else
        without_id << frame
      end
    end
    [by_id, without_id]
  end

  def result_document(frame)
    JSON.parse(frame["result"]["content"][0]["text"])
  end

  def test_clean_stdio_lifecycle_list_call_and_errors
    lines = []
    lines << request(1, "initialize", {
      "protocolVersion" => "2025-11-25",
      "capabilities" => {},
      "clientInfo" => { "name" => "dan-mcp-test", "version" => "1" }
    })
    lines << notification("notifications/initialized")
    lines << notification("notifications/progress", { "progressToken" => "p1", "progress" => 1 })
    lines << request(2, "tools/list")
    lines << call_tool(3, "dan.validate_config", {
      "config_path" => File.join(CONFIG_FIXTURES, "valid-minimal.json")
    })
    lines << call_tool(4, "dan.select", {
      "snapshot_path" => selection_fixture("backlog.json"),
      "config_path" => selection_fixture("config.json"),
      "profile" => "milestone",
      "max_candidates" => 2
    })
    lines << call_tool(5, "dan.explain", {
      "issue" => "acme/widgets#101",
      "snapshot_path" => selection_fixture("backlog.json"),
      "config_path" => selection_fixture("config.json"),
      "profile" => "milestone",
      "max_candidates" => 2
    })
    lines << request(6, "unknown/method")
    lines << request(7, "initialize", {
      "protocolVersion" => "2025-11-25",
      "capabilities" => {},
      "clientInfo" => { "name" => "dan-mcp-test", "version" => "1" }
    })
    lines << request(8, "ping")
    lines << "not-json"
    lines << request(9, "tools/call", { "name" => "missing_tool", "arguments" => {} })

    stdout, stderr, status = run_stdio(lines)
    assert_equal 0, status.exitstatus, "clean EOF must exit 0 (stderr: #{stderr})"
    assert_equal "", stderr, "clean MCP run must not write diagnostics to stderr"
    refute_includes stdout, SECRET_MARKER
    refute_includes stdout, "\"payload\":{"

    by_id, without_id = index_responses(parse_responses(stdout))
    assert_equal [1, 2, 3, 4, 5, 6, 7, 8, 9].sort, by_id.keys.sort
    assert_equal 1, without_id.length
    assert_equal(-32700, without_id[0]["error"]["code"])

    init = by_id[1]["result"]
    assert_equal "2025-11-25", init["protocolVersion"]
    assert_equal({ "tools" => {} }, init["capabilities"])
    assert_equal({ "name" => "dan-mcp", "version" => Dan::VERSION }, init["serverInfo"])

    tools = by_id[2]["result"]["tools"]
    expected_tools = Dan::Adapters::MCP::TOOLS
    assert_equal expected_tools.map { |tool| tool["name"] }, tools.map { |tool| tool["name"] }
    expected_tools.each_with_index do |expected, index|
      assert_equal expected["metadata"]["description"], tools[index]["description"]
      assert_equal expected["metadata"]["inputSchema"], tools[index]["inputSchema"]
    end

    validate = by_id[3]["result"]
    refute validate["isError"]
    validate_doc = validate["structuredContent"]
    assert_equal validate_doc, result_document(by_id[3])
    assert_equal "dan.cli-validate-config/v1", validate_doc["schema"]
    assert_equal true, validate_doc["valid"]

    select_result = by_id[4]["result"]
    refute select_result["isError"]
    select_doc = select_result["structuredContent"]
    assert_equal select_doc, result_document(by_id[4])
    assert_equal "dan.selection-record/v1", select_doc["schema"]
    assert_nil select_doc["snapshot"]["payload"]
    assert_equal "sha256:" + select_doc["snapshot"]["digest"], select_doc["snapshot"]["ref"]
    assert_equal %w[I_crit I_feat], select_doc["candidates"].map { |c| c["issue"] }
    decoded = Dan::Domain::Loader.record(select_doc)
    assert_equal select_doc["digest"], decoded.digest
    refute_includes JSON.generate(select_result), SECRET_MARKER

    explain_result = by_id[5]["result"]
    refute explain_result["isError"]
    explain_doc = explain_result["structuredContent"]
    assert_equal "dan.cli-explain/v1", explain_doc["schema"]
    assert_equal "snapshot", explain_doc["mode"]
    assert_equal select_doc["digest"], explain_doc["selection_digest"]
    assert_equal true, explain_doc["selected"]
    assert_equal 1, explain_doc["rank"]

    assert_equal(-32601, by_id[6]["error"]["code"])
    assert_equal(-32600, by_id[7]["error"]["code"])
    assert_equal "Server already initialized", by_id[7]["error"]["message"]
    assert_equal({}, by_id[8]["result"])
    assert_equal(-32602, by_id[9]["error"]["code"])
  end

  def test_schema_invalid_and_cross_field_errors_fail_closed
    Dir.mktmpdir("dan-mcp-errors") do |dir|
      marker = "PRIVATE_CONFIG_CONTENT_MARKER_4a8e"
      config_path = File.join(dir, "config.json")
      config = JSON.parse(File.read(File.join(CONFIG_FIXTURES, "valid-minimal.json")))
      config["repository_policy"]["readiness"] = {
        "rules" => [{
          "type" => "builtin/required_section",
          "version" => 1,
          "params" => { "section" => marker },
          "when" => nil
        }],
        "allow_empty" => false
      }
      File.write(config_path, JSON.generate(config))

      snapshot_path = selection_fixture("backlog.json")
      valid_config = selection_fixture("config.json")
      v2_snapshot = File.join(dir, "snapshot-v2.json")
      File.write(v2_snapshot, JSON.generate({
        "schema" => "dan.snapshot/v2",
        "observed_at" => "2026-12-19T00:00:00Z",
        "source" => { "adapter" => "github", "version" => "1" },
        "scope" => [{ "host" => "github.com", "repository" => "acme/widgets" }],
        "complete" => true,
        "issues" => [],
        "dependencies" => [],
        "coverage" => { "issues" => "complete", "dependencies" => "complete", "in_flight" => "complete" }
      }))

      snapshot = Dan::Adapters::SnapshotFile.read(snapshot_path).value
      ref_only = Dan::Selection::Service.run(
        snapshot: snapshot,
        config: JSON.parse(File.read(valid_config)),
        profile: "milestone", max_candidates: 32,
        snapshot_ref: "sha256:" + snapshot.digest,
        retain_snapshot: false
      ).record
      ref_record_path = File.join(dir, "ref-only-record.json")
      File.write(ref_record_path, JSON.generate(ref_only.to_h))

      lines = []
      lines << request(1, "initialize", {
        "protocolVersion" => "2025-11-25",
        "capabilities" => {},
        "clientInfo" => { "name" => "dan-mcp-test", "version" => "1" }
      })
      lines << notification("notifications/initialized")
      lines << call_tool(10, "dan.select", { "config_path" => valid_config })
      lines << call_tool(11, "dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => valid_config,
        "extra" => true
      })
      lines << call_tool(12, "dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => valid_config,
        "max_candidates" => 0
      })
      lines << call_tool(13, "dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => valid_config,
        "max_candidates" => "2"
      })
      lines << call_tool(14, "dan.explain", {
        "issue" => "acme/widgets#101",
        "snapshot_path" => snapshot_path,
        "config_path" => valid_config,
        "record_path" => ref_record_path
      })
      lines << call_tool(15, "dan.explain", { "issue" => "acme/widgets#101" })
      lines << call_tool(16, "dan.explain", {
        "issue" => "acme/widgets#101",
        "record_path" => ref_record_path
      })
      lines << call_tool(17, "dan.validate_config", {
        "config_path" => File.join(dir, "config.txt")
      })
      lines << call_tool(18, "dan.select", {
        "snapshot_path" => v2_snapshot,
        "config_path" => valid_config
      })
      lines << call_tool(19, "dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => File.join(CONFIG_FIXTURES, "invalid", "empty-rules.json")
      })
      lines << call_tool(20, "dan.validate_config", { "config_path" => config_path })
      lines << call_tool(21, "dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => valid_config,
        "repositories" => ["acme/widgets", "acme/widgets"]
      })
      lines << call_tool(22, "dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => valid_config,
        "repositories" => []
      })
      lines << call_tool(23, "dan.explain", {
        "issue" => "acme/widgets#101",
        "record_path" => ref_record_path,
        "repositories" => []
      })

      stdout, stderr, status = run_stdio(lines)
      assert_equal 0, status.exitstatus, stderr
      assert_equal "", stderr
      refute_includes stdout, marker
      refute_includes stdout, SECRET_MARKER

      by_id, without_id = index_responses(parse_responses(stdout))
      assert_empty without_id
      assert_equal [1, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23].sort, by_id.keys.sort

      [10, 11, 12, 13, 22, 23].each do |id|
        result = by_id[id]["result"]
        assert_equal true, result["isError"], "schema-invalid call #{id} must be in-band isError"
        assert includes_validation_message?(result["content"][0]["text"]),
               "schema-invalid call #{id} must be rejected by tool inputSchema: #{result.inspect}"
        refute result.key?("structuredContent")
      end

      conflicting = by_id[14]["result"]
      assert_equal true, conflicting["isError"]
      doc = conflicting["structuredContent"]
      assert_equal Dan::Adapters::MCP::ERROR_SCHEMA, doc["schema"]
      assert_equal Dan::CLI::EXIT_USAGE, doc["exit_code"]
      assert_equal "conflicting_options", doc["error"]["code"]

      missing_options = by_id[15]["result"]
      assert_equal true, missing_options["isError"]
      assert_equal "missing_required_option", missing_options["structuredContent"]["error"]["code"]
      assert_equal Dan::CLI::EXIT_USAGE, missing_options["structuredContent"]["exit_code"]

      missing_payload = by_id[16]["result"]
      assert_equal true, missing_payload["isError"]
      assert_equal "retained_snapshot_missing", missing_payload["structuredContent"]["error"]["code"]
      assert_equal Dan::CLI::EXIT_RECORD, missing_payload["structuredContent"]["exit_code"]

      unsupported_ext = by_id[17]["result"]
      assert_equal true, unsupported_ext["isError"]
      assert_equal "unsupported_extension", unsupported_ext["structuredContent"]["error"]["code"]
      assert_equal Dan::CLI::EXIT_USAGE, unsupported_ext["structuredContent"]["exit_code"]

      incompatible = by_id[18]["result"]
      assert_equal true, incompatible["isError"]
      assert_equal "incompatible_protocol", incompatible["structuredContent"]["error"]["code"]
      assert_equal Dan::CLI::EXIT_PROTOCOL, incompatible["structuredContent"]["exit_code"]

      invalid_config = by_id[19]["result"]
      assert_equal true, invalid_config["isError"]
      assert_equal "invalid_config", invalid_config["structuredContent"]["error"]["code"]
      assert_equal Dan::CLI::EXIT_CONFIG, invalid_config["structuredContent"]["exit_code"]

      validate_ok = by_id[20]["result"]
      refute validate_ok["isError"]
      validate_doc = validate_ok["structuredContent"]
      assert_equal "dan.cli-validate-config/v1", validate_doc["schema"]
      assert_equal true, validate_doc["valid"]
      refute_includes JSON.generate(validate_ok), marker

      duplicate_repo = by_id[21]["result"]
      assert_equal true, duplicate_repo["isError"]
      assert_equal "duplicate_repo", duplicate_repo["structuredContent"]["error"]["code"]
      assert_equal Dan::CLI::EXIT_USAGE, duplicate_repo["structuredContent"]["exit_code"]
    end
  end



  def test_stdio_non_utf8_external_encoding_delivers_full_record
    Dir.mktmpdir("dan-mcp-encoding") do |dir|
      snapshot_doc = JSON.parse(File.read(selection_fixture("backlog.json")))
      section = "受け入れ条件"
      snapshot_doc["issues"][0]["body"] = "## Objective\n\n日本語の本文です。\n\n## " + section + "\n\n- [x] 完了"
      config_doc = JSON.parse(File.read(selection_fixture("config.json")))
      config_doc["repository_policy"]["readiness"]["rules"] = [{
        "type" => "builtin/required_section",
        "version" => 1,
        "params" => { "section" => section },
        "when" => nil
      }]
      snapshot_path = File.join(dir, "snapshot.json")
      config_path = File.join(dir, "config.json")
      File.write(snapshot_path, JSON.generate(snapshot_doc))
      File.write(config_path, JSON.generate(config_doc))

      lines = []
      lines << request(1, "initialize", {
        "protocolVersion" => "2025-11-25",
        "capabilities" => {},
        "clientInfo" => { "name" => "dan-mcp-test", "version" => "1" }
      })
      lines << notification("notifications/initialized")
      lines << call_tool(2, "dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => config_path,
        "profile" => "milestone",
        "max_candidates" => 2
      })

      [
        { "RUBYOPT" => "-EUS-ASCII" },
        { "LANG" => "C", "LC_ALL" => "C" }
      ].each do |env_case|
        stdout, stderr, status = run_stdio(lines, env_case)
        assert_equal 0, status.exitstatus, "case #{env_case.inspect}: #{stderr}"
        assert_equal "", stderr
        stdout = stdout.dup.force_encoding(Encoding::UTF_8)
        assert stdout.valid_encoding?
        assert_includes stdout, section
        by_id, without_id = index_responses(parse_responses(stdout))
        assert_empty without_id
        result = by_id[2]["result"]
        refute result["isError"]
        doc = result["structuredContent"]
        assert_equal "dan.selection-record/v1", doc["schema"]
        assert_includes JSON.generate(doc), section
        decoded = Dan::Domain::Loader.record(doc)
        assert_equal doc["digest"], decoded.digest
        assert_equal %w[I_crit], doc["candidates"].map { |c| c["issue"] }
      end
    end
  end

  def test_fixture_session_is_public_contract_example
    fixture = File.join(REPO_ROOT, "test/fixtures/mcp/session.jsonl")
    lines = File.readlines(fixture, chomp: true).reject(&:empty?)
    stdout, stderr, status = run_stdio(lines)
    assert_equal 0, status.exitstatus, stderr
    assert_equal "", stderr
    by_id, without_id = index_responses(parse_responses(stdout))
    assert_empty without_id
    assert_equal [1, 2, 3, 4, 5, 6], by_id.keys.sort
    assert_equal "2025-11-25", by_id[1]["result"]["protocolVersion"]
    assert_equal %w[dan.select dan.explain dan.validate_config],
                 by_id[2]["result"]["tools"].map { |tool| tool["name"] }
    assert_equal true, by_id[3]["result"]["structuredContent"]["valid"]
    select_doc = by_id[4]["result"]["structuredContent"]
    assert_equal "dan.selection-record/v1", select_doc["schema"]
    assert_nil select_doc["snapshot"]["payload"]
    explain_doc = by_id[5]["result"]["structuredContent"]
    assert_equal select_doc["digest"], explain_doc["selection_digest"]
    assert_equal({}, by_id[6]["result"])
  end

  def includes_validation_message?(text)
    text.is_a?(String) && text.start_with?("Invalid arguments for tool ")
  end
end
