# frozen_string_literal: true

require_relative "test_helper"
require "dan/adapters/mcp"
require "open3"
require "rbconfig"
require "json"
require "tmpdir"

# Pure adapter tests for the optional aot_mcp consumer adapter (issue #22,
# migrated to the renamed aot_mcp/AotMCP project in issue #98).
# These tests exercise Dan's tool declarations and dispatch directly without
# loading aot_mcp; the real aot_mcp stdio transport/lifecycle integration is
# covered by test/test_mcp_stdio.rb when the pinned library is on AOT_MCP_LIB.
class TestMcpAdapter < Minitest::Test
  SELECTION_FIXTURES = File.expand_path("fixtures/selection", __dir__)
  CONFIG_FIXTURES = File.expand_path("fixtures/config", __dir__)
  REPO_ROOT = File.expand_path("..", __dir__)
  CLI_EXE = File.join(REPO_ROOT, "exe/dan")
  MCP_EXE = File.join(REPO_ROOT, "exe/dan-mcp")

  def selection_fixture(name)
    File.join(SELECTION_FIXTURES, name)
  end

  def invoke(name, arguments)
    Dan::Adapters::MCP.invoke(name, arguments)
  end

  def document(result)
    result["structuredContent"]
  end

  def text_document(result)
    JSON.parse(result["content"][0]["text"])
  end

  def test_select_matches_selection_service_and_is_read_only
    Dir.mktmpdir("dan-mcp-select") do |dir|
      snapshot_path = File.join(dir, "snapshot.json")
      config_path = File.join(dir, "config.json")
      File.write(snapshot_path, File.read(selection_fixture("backlog.json")))
      File.write(config_path, File.read(selection_fixture("config.json")))
      before = Dir.children(dir).sort

      result = invoke("dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => config_path,
        "profile" => "milestone",
        "max_candidates" => 2
      })

      refute result["isError"]
      doc = document(result)
      assert_equal doc, text_document(result)
      assert_equal "dan.selection-record/v1", doc["schema"]
      assert_nil doc["snapshot"]["payload"]
      assert_equal "sha256:" + doc["snapshot"]["digest"], doc["snapshot"]["ref"]
      assert_equal before, Dir.children(dir).sort, "MCP tool must not write sidecars or temp files"

      snapshot = Dan::Adapters::SnapshotFile.read(snapshot_path).value
      config = JSON.parse(File.read(config_path))
      expected = Dan::Selection::Service.run(
        snapshot: snapshot, config: config, profile: "milestone",
        max_candidates: 2, snapshot_ref: "sha256:" + snapshot.digest,
        retain_snapshot: false
      )
      assert_nil expected.failure
      assert_equal expected.record.digest, doc["digest"]
      assert_equal expected.record.to_h, doc
      assert_equal %w[I_crit I_feat], doc["candidates"].map { |c| c["issue"] }

      decoded = Dan::Domain::Loader.record(doc)
      assert_equal doc["digest"], decoded.digest
    end
  end

  def test_select_omits_snapshot_payload_and_secrets_by_default
    Dir.mktmpdir("dan-mcp-redaction") do |dir|
      marker = "PRIVATE_SNAPSHOT_MARKER_9f1c4b"
      snapshot_doc = JSON.parse(File.read(selection_fixture("backlog.json")))
      snapshot_doc["issues"][0]["body"] = snapshot_doc["issues"][0]["body"] + "\n" + marker
      snapshot_path = File.join(dir, "snapshot.json")
      config_path = File.join(dir, "config.json")
      File.write(snapshot_path, JSON.generate(snapshot_doc))
      File.write(config_path, File.read(selection_fixture("config.json")))

      secret = "DAN_SECRET_ENV_MARKER_a71d3e"
      old_token = ENV["GITHUB_TOKEN"]
      ENV["GITHUB_TOKEN"] = secret
      begin
        default_result = invoke("dan.select", {
          "snapshot_path" => snapshot_path,
          "config_path" => config_path,
          "profile" => "milestone"
        })
        refute default_result["isError"]
        default_doc = document(default_result)
        assert_nil default_doc["snapshot"]["payload"]
        refute_nil default_doc["snapshot"]["ref"]
        serialized = JSON.generate(default_result)
        refute_includes serialized, marker
        refute_includes serialized, secret

        included = invoke("dan.select", {
          "snapshot_path" => snapshot_path,
          "config_path" => config_path,
          "profile" => "milestone",
          "include_snapshot" => true
        })
        refute included["isError"]
        included_doc = document(included)
        refute_nil included_doc["snapshot"]["payload"]
        assert_includes JSON.generate(included_doc), marker
        refute_includes JSON.generate(included), secret

        explicit = invoke("dan.select", {
          "snapshot_path" => snapshot_path,
          "config_path" => config_path,
          "profile" => "milestone",
          "snapshot_ref" => "retained-ref-1"
        })
        refute explicit["isError"]
        assert_equal "retained-ref-1", document(explicit)["snapshot"]["ref"]
        assert_nil document(explicit)["snapshot"]["payload"]
      ensure
        if old_token.nil?
          ENV.delete("GITHUB_TOKEN")
        else
          ENV["GITHUB_TOKEN"] = old_token
        end
      end
    end
  end

  def test_explain_and_validate_contracts
    snapshot_path = selection_fixture("backlog.json")
    config_path = selection_fixture("config.json")
    select_result = invoke("dan.select", {
      "snapshot_path" => snapshot_path,
      "config_path" => config_path,
      "profile" => "milestone"
    })
    refute select_result["isError"]
    select_doc = document(select_result)

    explain_result = invoke("dan.explain", {
      "issue" => "acme/widgets#101",
      "snapshot_path" => snapshot_path,
      "config_path" => config_path,
      "profile" => "milestone"
    })
    refute explain_result["isError"]
    explain_doc = document(explain_result)
    assert_equal "dan.cli-explain/v1", explain_doc["schema"]
    assert_equal "snapshot", explain_doc["mode"]
    assert_equal select_doc["digest"], explain_doc["selection_digest"]
    assert_equal "sha256:" + select_doc["snapshot"]["digest"], explain_doc["snapshot"]["ref"]
    assert_equal true, explain_doc["selected"]
    assert_equal 1, explain_doc["rank"]
    assert_equal 101, explain_doc["issue"]["display_number"]

    Dir.mktmpdir("dan-mcp-explain") do |dir|
      full_record_path = File.join(dir, "full-record.json")
      full_result = invoke("dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => config_path,
        "profile" => "milestone",
        "include_snapshot" => true
      })
      File.write(full_record_path, JSON.generate(document(full_result)))
      record_explain = invoke("dan.explain", {
        "issue" => "acme/widgets#101",
        "record_path" => full_record_path
      })
      refute record_explain["isError"]
      assert_equal "record", document(record_explain)["mode"]
      assert_equal select_doc["digest"], document(record_explain)["selection_digest"]

      ref_path = File.join(dir, "ref-only-record.json")
      File.write(ref_path, JSON.generate(select_doc))
      missing_payload = invoke("dan.explain", {
        "issue" => "acme/widgets#101",
        "record_path" => ref_path
      })
      assert missing_payload["isError"]
      error_doc = document(missing_payload)
      assert_equal Dan::Adapters::MCP::ERROR_SCHEMA, error_doc["schema"]
      assert_equal Dan::CLI::EXIT_RECORD, error_doc["exit_code"]
      assert_equal "retained_snapshot_missing", error_doc["error"]["code"]
    end

    valid_result = invoke("dan.validate_config", {
      "config_path" => File.join(CONFIG_FIXTURES, "valid-minimal.json")
    })
    refute valid_result["isError"]
    valid_doc = document(valid_result)
    assert_equal "dan.cli-validate-config/v1", valid_doc["schema"]
    assert_equal true, valid_doc["valid"]
    assert_equal File.join(CONFIG_FIXTURES, "valid-minimal.json"), valid_doc["path"]

    invalid_result = invoke("dan.validate_config", {
      "config_path" => File.join(CONFIG_FIXTURES, "invalid", "empty-rules.json")
    })
    assert invalid_result["isError"]
    invalid_doc = document(invalid_result)
    assert_equal Dan::Adapters::MCP::ERROR_SCHEMA, invalid_doc["schema"]
    assert_equal Dan::CLI::EXIT_CONFIG, invalid_doc["exit_code"]
    assert_equal "invalid_config", invalid_doc["error"]["code"]
    refute_empty invalid_doc["error"]["violations"]
  end

  def test_repositories_empty_array_is_rejected_fail_closed
    snapshot_path = selection_fixture("backlog.json")
    config_path = selection_fixture("config.json")

    select = invoke("dan.select", {
      "snapshot_path" => snapshot_path,
      "config_path" => config_path,
      "repositories" => []
    })
    assert select["isError"], "explicit empty repositories must not widen selection scope"
    select_doc = document(select)
    assert_equal Dan::Adapters::MCP::ERROR_SCHEMA, select_doc["schema"]
    assert_equal Dan::CLI::EXIT_USAGE, select_doc["exit_code"]
    assert_equal "invalid_repo", select_doc["error"]["code"]

    Dir.mktmpdir("dan-mcp-empty-repos") do |dir|
      full = invoke("dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => config_path,
        "include_snapshot" => true
      })
      refute full["isError"]
      record_path = File.join(dir, "record.json")
      File.write(record_path, JSON.generate(document(full)))

      explain = invoke("dan.explain", {
        "issue" => "acme/widgets#101",
        "record_path" => record_path,
        "repositories" => []
      })
      assert explain["isError"], "record mode with explicit empty repositories must fail closed"
      explain_doc = document(explain)
      assert_equal Dan::CLI::EXIT_USAGE, explain_doc["exit_code"]
      refute_equal "ok", explain_doc["error"]["code"]
    end

    select_schema = Dan::Adapters::MCP::SELECT_METADATA["inputSchema"]["properties"]["repositories"]
    explain_schema = Dan::Adapters::MCP::EXPLAIN_METADATA["inputSchema"]["properties"]["repositories"]
    assert_equal 1, select_schema["minItems"]
    assert_equal 1, explain_schema["minItems"]
  end

  # INV-001: malformed `repositories` types must fail closed at the adapter
  # boundary. A direct invoke bypasses aot_mcp inputSchema validation, so a
  # non-Array value (or a non-String element) must never be silently dropped,
  # which would widen selection scope to the unrestricted snapshot scope.
  def test_repositories_malformed_types_fail_closed
    snapshot_path = selection_fixture("backlog.json")
    config_path = selection_fixture("config.json")

    malformed = {
      "explicit null" => nil,
      "top-level string" => "acme/widgets",
      "top-level integer" => 7,
      "top-level object" => { "0" => "acme/widgets" },
      "nil element" => ["acme/widgets", nil],
      "integer element" => ["acme/widgets", 7],
      "empty string element" => [""]
    }

    malformed.each do |label, repositories|
      select = invoke("dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => config_path,
        "repositories" => repositories
      })
      assert select["isError"], "malformed repositories (#{label}) must not silently widen scope"
      doc = document(select)
      assert_equal Dan::Adapters::MCP::ERROR_SCHEMA, doc["schema"]
      assert_equal Dan::CLI::EXIT_USAGE, doc["exit_code"]
      assert_equal "invalid_repo", doc["error"]["code"]
      refute doc["error"]["code"] == "ok"
      refute_includes JSON.generate(select), '"issues"',
                     "malformed repositories (#{label}) must not produce a selection record"
    end
  end

  # INV-001: a present `repositories` key with explicit null must fail closed
  # on every adapter entry point (direct ToolHandler#call and dan.explain
  # record mode), not only through MCP.invoke/schema validation.
  def test_repositories_explicit_null_fails_closed_on_all_entry_points
    snapshot_path = selection_fixture("backlog.json")
    config_path = selection_fixture("config.json")

    handler = Dan::Adapters::MCP::ToolHandler.new("dan.select")
    select = handler.call({
      "snapshot_path" => snapshot_path,
      "config_path" => config_path,
      "repositories" => nil
    })
    assert select["isError"], "ToolHandler with explicit null repositories must fail closed"
    select_doc = document(select)
    assert_equal Dan::Adapters::MCP::ERROR_SCHEMA, select_doc["schema"]
    assert_equal Dan::CLI::EXIT_USAGE, select_doc["exit_code"]
    assert_equal "invalid_repo", select_doc["error"]["code"]
    refute_includes JSON.generate(select), '"issues"'

    Dir.mktmpdir("dan-mcp-null-repos") do |dir|
      full = invoke("dan.select", {
        "snapshot_path" => snapshot_path,
        "config_path" => config_path,
        "include_snapshot" => true
      })
      refute full["isError"]
      record_path = File.join(dir, "record.json")
      File.write(record_path, JSON.generate(document(full)))

      explain = invoke("dan.explain", {
        "issue" => "acme/widgets#101",
        "record_path" => record_path,
        "repositories" => nil
      })
      assert explain["isError"], "record mode with explicit null repositories must fail closed"
      explain_doc = document(explain)
      assert_equal Dan::CLI::EXIT_USAGE, explain_doc["exit_code"]
      assert_equal "invalid_repo", explain_doc["error"]["code"]
      refute_includes JSON.generate(explain), '"selection_digest"'
    end
  end

  # INV-002: MCP error envelopes never echo file-derived content. The
  # document-supplied schema string must not appear in `message` (CLI embeds
  # the value only in `detail`) nor in `detail` (sanitized to bounded scalars
  # for every error code, not only invalid_config).
  def test_protocol_errors_do_not_echo_file_content
    marker = "DAN_SCHEMA_MARKER_3e7d1c"
    Dir.mktmpdir("dan-mcp-protocol") do |dir|
      config_path = File.join(dir, "config-v99.json")
      File.write(config_path, JSON.generate({ "schema" => marker }))

      validate = invoke("dan.validate_config", { "config_path" => config_path })
      assert validate["isError"]
      doc = document(validate)
      assert_equal Dan::Adapters::MCP::ERROR_SCHEMA, doc["schema"]
      assert_equal "incompatible_protocol", doc["error"]["code"]
      assert_equal Dan::CLI::EXIT_PROTOCOL, doc["exit_code"]
      refute_includes JSON.generate(validate), marker,
                      "validate_config must not echo the config-supplied schema value"

      v2_snapshot = File.join(dir, "snapshot-v99.json")
      File.write(v2_snapshot, JSON.generate({ "schema" => marker }))
      select = invoke("dan.select", {
        "snapshot_path" => v2_snapshot,
        "config_path" => selection_fixture("config.json")
      })
      assert select["isError"]
      doc = document(select)
      assert_equal "incompatible_protocol", doc["error"]["code"]
      assert_nil doc["error"]["detail"], "snapshot-supplied schema value must not appear in MCP detail"
      refute_includes JSON.generate(select), marker,
                      "select must not echo the snapshot-supplied schema value"
    end
  end

  # INV-002 (characterization): selection-input error paths use stable
  # phrases (Service ArgumentError messages are static; Schema::Error
  # violations drop config-derived detail), so config-supplied values such
  # as an unknown profile name never reach the MCP message or detail.
  def test_selection_input_errors_do_not_echo_config_values
    marker = "DAN_PROFILE_MARKER_91b3f2"
    select = invoke("dan.select", {
      "snapshot_path" => selection_fixture("backlog.json"),
      "config_path" => selection_fixture("config.json"),
      "profile" => marker
    })
    assert select["isError"]
    doc = document(select)
    assert_equal "invalid_selection_input", doc["error"]["code"]
    assert_equal "selection input is not valid", doc["error"]["message"]
    assert_nil doc["error"]["detail"]
    refute_includes JSON.generate(select), marker,
                    "selection input errors must not echo config-supplied values"
  end

  def test_invalid_config_error_does_not_echo_config_values
    marker = "DAN_CONFIG_SECRET_MARKER_7c2e"
    base = JSON.parse(File.read(File.join(CONFIG_FIXTURES, "valid-minimal.json")))
    full = JSON.parse(File.read(File.join(CONFIG_FIXTURES, "valid-full.json")))

    cases = {
      "unknown-builtin.json" => lambda do |_|
        config = Marshal.load(Marshal.dump(base))
        config["repository_policy"]["readiness"]["rules"] = [{
          "type" => "builtin/" + marker,
          "version" => 1,
          "params" => {},
          "when" => nil
        }]
        JSON.generate(config)
      end,
      "duplicate-custom.json" => lambda do |_|
        config = Marshal.load(Marshal.dump(full))
        config["repository_policy"]["custom_rules"] << config["repository_policy"]["custom_rules"].first.dup
        config["repository_policy"]["custom_rules"][0]["id"] = "custom/" + marker
        config["repository_policy"]["custom_rules"][1]["id"] = "custom/" + marker
        JSON.generate(config)
      end,
      "duplicate-key.json" => lambda do |_|
        "{\"#{marker}\": 1, \"#{marker}\": 2}"
      end,
      "unknown-key.json" => lambda do |_|
        config = Marshal.load(Marshal.dump(base))
        config[marker] = true
        JSON.generate(config)
      end,
      "invalid-profile.json" => lambda do |_|
        config = Marshal.load(Marshal.dump(base))
        config["selection_profiles"][marker] = config["selection_profiles"].values.first
        JSON.generate(config)
      end
    }

    Dir.mktmpdir("dan-mcp-config-redaction") do |dir|
      cases.each do |name, build|
        path = File.join(dir, name)
        File.write(path, build.call(nil))

        result = invoke("dan.validate_config", { "config_path" => path })
        assert result["isError"], "#{name} must be rejected"
        doc = document(result)
        assert_equal "invalid_config", doc["error"]["code"], name
        assert_equal Dan::CLI::EXIT_CONFIG, doc["exit_code"], name
        refute_empty doc["error"]["violations"], name
        refute_includes JSON.generate(result), marker,
                        "#{name}: invalid config response must not echo configuration content"
      end

      select_path = File.join(dir, "unknown-builtin.json")
      select = invoke("dan.select", {
        "snapshot_path" => selection_fixture("backlog.json"),
        "config_path" => select_path
      })
      assert select["isError"]
      assert_equal "invalid_config", document(select)["error"]["code"]
      refute_includes JSON.generate(select), marker,
                      "dan.select invalid_config must not echo configuration content"
    end
  end

  def test_sdk_smoke_unknown_tool_does_not_swallow_timeout_or_transport_errors
    timeout_result, = run_sdk_smoke_with_stub(:timeout)
    refute_equal true, timeout_result.dig("checks", "unknown_tool_fails")
    assert_equal false, timeout_result.dig("checks", "timeout")

    transport_result, = run_sdk_smoke_with_stub(:transport)
    refute_equal true, transport_result.dig("checks", "unknown_tool_fails")
    assert transport_result["checks"].key?("exception"),
           "transport failure must surface as an exception check, not a pass: #{transport_result.inspect}"

    expected_result, = run_sdk_smoke_with_stub(:expected_error)
    assert_equal true, expected_result.dig("checks", "unknown_tool_fails")
  end

  def test_stdio_integration_rejects_invalid_aot_mcp_lib_env
    Dir.mktmpdir("dan-mcp-invalid-lib") do |dir|
      out, err, status = Open3.capture3(
        { "AOT_MCP_LIB" => dir },
        RbConfig.ruby, "-Ilib", "-Itest", File.join(REPO_ROOT, "test/test_mcp_stdio.rb"),
        chdir: REPO_ROOT
      )
      refute status.success?, "AOT_MCP_LIB pointing at an invalid directory must fail, not skip"
      assert_includes(out + err, "aot_mcp.rb")

      # A directory holding only the unrelated/legacy ruby_mcp.rb must not
      # satisfy the renamed fixture check or silently load the old gem name.
      File.write(File.join(dir, "ruby_mcp.rb"), "module RubyMCP; end\n")
      out, err, status = Open3.capture3(
        { "AOT_MCP_LIB" => dir },
        RbConfig.ruby, "-Ilib", "-Itest", File.join(REPO_ROOT, "test/test_mcp_stdio.rb"),
        chdir: REPO_ROOT
      )
      refute status.success?, "AOT_MCP_LIB without aot_mcp.rb must fail even when ruby_mcp.rb exists"
      assert_includes(out + err, "aot_mcp.rb")
      refute_includes(out + err, "RubyMCP")
    end
  end

  def run_sdk_smoke_with_stub(failure_mode)
    Dir.mktmpdir("dan-mcp-sdk-stub") do |dir|
      lib = File.join(dir, "lib")
      Dir.mkdir(lib)
      File.write(File.join(lib, "aot_mcp.rb"), "# stub\n")
      failure_body =
        case failure_mode
        when :timeout then 'raise Timeout::Error, "stubbed timeout"'
        when :transport then 'raise IOError, "stubbed transport failure"'
        when :expected_error then 'raise MCP::Client::ServerError.new("unknown tool", code: -32602)'
        else "raise ArgumentError, \"unknown stub mode\""
        end
      File.write(File.join(lib, "mcp.rb"), <<~RUBY)
        require "timeout"
        module MCP
          VERSION = "0.0.0"
          class Client
            class ServerError < StandardError
              attr_reader :code
              def initialize(message, code:)
                super(message)
                @code = code
              end
            end
            class Stdio
              def initialize(**); end
              def close; end
            end
            def initialize(transport:); end
            def connect(**); end
            def connected?; true; end
            def protocol_version; "2025-11-25"; end
            def server_info; {}; end
            def server_capabilities; {}; end
            def tools; []; end
            def call_tool(name:, arguments: nil)
              if name == "missing_tool"
                #{failure_body}
              end
              {}
            end
          end
        end
      RUBY
      smoke = File.join(REPO_ROOT, "experiments/mcp/sdk_client_smoke.rb")
      stdout, stderr, status = Open3.capture3(
        RbConfig.ruby, "-I", lib, smoke, "--aot-mcp-lib", lib
      )
      result = stdout.strip.empty? ? {} : JSON.parse(stdout)
      [result, stderr, status]
    end
  end

  def test_internal_errors_are_sanitized
    result = invoke("dan.select", {
      "snapshot_path" => { "path" => selection_fixture("backlog.json") },
      "config_path" => selection_fixture("config.json")
    })
    assert result["isError"]
    doc = document(result)
    assert_equal Dan::Adapters::MCP::ERROR_SCHEMA, doc["schema"]
    assert_equal Dan::CLI::EXIT_INTERNAL, doc["exit_code"]
    assert_equal "internal_error", doc["error"]["code"]
    assert_equal "internal error", doc["error"]["message"]
    serialized = JSON.generate(result)
    refute_includes serialized, "TypeError"
    refute_includes serialized, "no implicit conversion"
  end

  def test_adapter_and_entrypoint_use_only_aot_mcp_contract
    adapter = File.read(File.join(REPO_ROOT, "lib/dan/adapters/mcp.rb"))
    entrypoint = File.read(File.join(REPO_ROOT, "exe/dan-mcp"))
    assert_includes adapter, "::AotMCP::Server.new("
    assert_includes entrypoint, 'require "aot_mcp"'
    refute_match(/RubyMCP|ruby_mcp|ruby-mcp/, adapter + entrypoint,
                 "active optional MCP code must not require legacy ruby-mcp names")
  end

  def test_dan_and_cli_remain_independent_without_aot_mcp
    stdout, stderr, status = Open3.capture3(
      { "RUBYLIB" => nil, "AOT_MCP_LIB" => nil }, RbConfig.ruby, CLI_EXE, "version"
    )
    assert status.success?, stderr
    assert_equal "dan #{Dan::VERSION}", stdout.strip

    Dir.mktmpdir("dan-mcp-absent") do |dir|
      # An unrelated published ruby_mcp gem/load path must never be imported
      # implicitly by Dan, the CLI or dan-mcp.
      File.write(File.join(dir, "ruby_mcp.rb"), <<~RUBY)
        module RubyMCP; end
        raise "unrelated ruby_mcp was loaded"
      RUBY

      script = <<~RUBY
        $LOAD_PATH.unshift #{File.join(REPO_ROOT, "lib").dump}
        $LOAD_PATH.unshift #{dir.dump}
        require "dan"
        foreign = $LOADED_FEATURES.select { |f| f.include?("ruby_mcp") || f.include?("aot_mcp") }
        missing_adapter = !Dan.const_defined?(:Adapters) || !Dan::Adapters.const_defined?(:MCP)
        exit(foreign.empty? && missing_adapter ? 0 : 1)
      RUBY
      _out, err, status = Open3.capture3(
        { "RUBYLIB" => nil, "AOT_MCP_LIB" => nil }, RbConfig.ruby, "--disable-gems", "-e", script
      )
      assert status.success?, "require 'dan' must not load aot_mcp, ruby_mcp or the MCP adapter:\n#{err}"

      out, err, status = Open3.capture3(
        { "RUBYLIB" => dir, "AOT_MCP_LIB" => nil }, RbConfig.ruby, "--disable-gems", MCP_EXE
      )
      assert_equal 1, status.exitstatus
      assert_equal "", out
      assert_includes err, "aot_mcp"
      assert_includes err, "optional dependency aot_mcp is not available"
      refute_includes err, "unrelated ruby_mcp was loaded"
    end
  end

  def test_pin_record_matches_adapter_contract
    pin_path = File.join(REPO_ROOT, "docs/pins/aot-mcp.json")
    pin = JSON.parse(File.read(pin_path))
    assert_equal "dan.aot-mcp-pin/v1", pin["schema"]
    assert_equal "aot_mcp", pin["library"]
    assert_equal "https://github.com/ttbc-dev/aot_mcp", pin["repository"]
    assert_equal "3298425be4127a0bd43b8f968291064de041306c", pin["commit"]
    assert_match(/\A[0-9a-f]{40}\z/, pin["commit"])
    assert_equal "2025-11-25", pin["protocol_revision"]
    assert_equal "AotMCP::Server", pin.dig("api_surface", "server_class")
    assert_equal "lib/aot_mcp.rb", pin.dig("api_surface", "library_file")
    assert_equal Dan::Adapters::MCP::TOOLS.map { |tool| tool["name"] }, pin["tool_names"]
    assert_equal "closed", pin.dig("gate", "ruby_migration_issue", "state")
    assert_equal "closed", pin.dig("gate", "m2_gate_issue", "state")
    assert_equal 0, pin.dig("gate", "m1_milestone", "open_issues")
    assert_equal 0, pin.dig("gate", "m2_milestone", "open_issues")
    assert_equal "public", pin.dig("public_disclosure_verification", "repository_visibility")
    assert_equal true, pin.dig("public_disclosure_verification", "pinned_commit_public")
    assert_equal "closed", pin.dig("public_disclosure_verification", "issue_15_public", "state")
    assert_equal "not_planned",
                 pin.dig("public_disclosure_verification", "issue_15_public", "state_reason")
    assert_equal "docs/pins/ruby-mcp.json", pin.dig("history", "previous_pin")
    assert_equal "aa67105321418a8180ac6aa0b7017a6b92cb3c18", pin.dig("history", "previous_commit")
    assert_equal true, pin.dig("history", "no_legacy_alias_or_require_shim")

    # Historical pre-rename pin stays immutable for v0.1.0/v0.1.1 evidence and links.
    historical = JSON.parse(File.read(File.join(REPO_ROOT, "docs/pins/ruby-mcp.json")))
    assert_equal "dan.ruby-mcp-pin/v1", historical["schema"]
    assert_equal "https://github.com/ttbc-dev/ruby-mcp", historical["repository"]
    assert_equal "aa67105321418a8180ac6aa0b7017a6b92cb3c18", historical["commit"]
    historical_fixture = JSON.parse(File.read(File.join(REPO_ROOT,
      historical.dig("public_disclosure_verification", "issue_15_public", "fixture"))))
    assert_equal "https://api.github.com/repos/ttbc-dev/ruby-mcp",
                 historical_fixture["repository_url"]
    assert_includes pin.dig("public_disclosure_verification", "issue_15_public", "fixture_match"),
                    "Historical pre-rename sanitized capture"

    spec = Dir.chdir(REPO_ROOT) { Gem::Specification.load("dan.gemspec") }
    %w[docs/pins/ruby-mcp.json docs/pins/aot-mcp.json].each do |internal_pin|
      refute_includes spec.files, internal_pin,
                      "internal pin records (including #{internal_pin}) must stay out of the user-facing gem"
    end

    doc_path = File.join(REPO_ROOT, "docs/mcp-v1.md")
    assert File.file?(doc_path), "docs/mcp-v1.md is missing"
    doc = File.read(doc_path)
    Dan::Adapters::MCP::TOOLS.each do |tool|
      assert_includes doc, tool["name"]
    end
    assert_includes doc, "docs/pins/aot-mcp.json"
    assert_includes doc, "AotMCP::Server"
    assert_includes doc, "AOT_MCP_LIB"
    assert_includes File.read(File.join(REPO_ROOT, "README.md")), "docs/mcp-v1.md"

    publication = pin.fetch("official_publication_verification")
    assert_equal "v0.1.1", publication.dig("github_release", "tag")
    assert_equal pin.fetch("commit"), publication.dig("github_release", "tag_commit")
    assert_equal true, publication.dig("github_release", "matches_pinned_commit")
    assert_equal "aot_mcp", publication.dig("rubygems_org", "gem")
    assert_equal "0.1.1", publication.dig("rubygems_org", "version")
    assert_equal true, publication.dig("rubygems_org", "published")
    assert_includes doc, "GitHub Release"
    assert_includes doc, "RubyGems.org"
    refute_includes doc, "unpublished candidate"

    names = Dan::Adapters::MCP::TOOLS.map { |tool| tool["metadata"]["name"] }
    assert_equal %w[dan.select dan.explain dan.validate_config], names
    assert_equal names.uniq, names
  end
end
