#!/usr/bin/env ruby
# frozen_string_literal: true

# Official ruby-sdk real-client smoke for Dan's optional MCP adapter
# (issue #22). Harness-only: the SDK is loaded from a pinned checkout via
# -I and is never a Dan or ruby-mcp runtime dependency.
#
#   RUBY=$HOME/.local/share/mise/installs/ruby/4.0.10/bin/ruby
#   $RUBY -I $HOME/.local/src/ruby-sdk/lib experiments/mcp/sdk_client_smoke.rb \
#     --ruby-mcp-lib $HOME/.local/src/ruby-mcp-aa67105/lib
#
# Prints one JSON result document and exits 0 only when every check passes.

require "json"
require "optparse"
require "rbconfig"
require "timeout"
require_relative "../../lib/dan/version"

REPO_ROOT = File.expand_path("../..", __dir__)
SDK_PIN = "87cb94cc67996bfe15186984e58a128848b20f11"
SMOKE_TIMEOUT = 30

def main
  opts = { "ruby" => RbConfig.ruby, "ruby_mcp_lib" => ENV["RUBY_MCP_LIB"], "server" => File.join(REPO_ROOT, "exe/dan-mcp") }
  OptionParser.new do |o|
    o.on("--ruby PATH") { |v| opts["ruby"] = v }
    o.on("--ruby-mcp-lib PATH") { |v| opts["ruby_mcp_lib"] = v }
    o.on("--server PATH") { |v| opts["server"] = v }
  end.parse!

  unless opts["ruby_mcp_lib"] && File.file?(File.join(opts["ruby_mcp_lib"], "ruby_mcp.rb"))
    warn "sdk_client_smoke: --ruby-mcp-lib must name the pinned ruby-mcp lib directory"
    exit 2
  end

  begin
    require "mcp"
  rescue LoadError => e
    warn "sdk_client_smoke: cannot load mcp (#{e.message}); pass -I <ruby-sdk>/lib"
    exit 2
  end

  checks = {}
  result = {
    "runtime" => RUBY_DESCRIPTION,
    "sdk_version" => MCP::VERSION,
    "sdk_commit" => sdk_commit,
    "pinned_sdk_commit" => SDK_PIN,
    "server_command" => [opts["ruby"], opts["server"]],
    "ruby_mcp_lib" => opts["ruby_mcp_lib"],
    "checks" => checks
  }
  checks["sdk_checkout_is_pin"] = sdk_commit == SDK_PIN
  secret = "DAN_SECRET_ENV_MARKER_sdk_smoke"
  seen = []

  begin
    Timeout.timeout(SMOKE_TIMEOUT) do
      env = { "RUBYLIB" => opts["ruby_mcp_lib"], "GITHUB_TOKEN" => secret }
      transport = MCP::Client::Stdio.new(command: opts["ruby"], args: [opts["server"]], env: env)
      client = MCP::Client.new(transport: transport)
      client.connect(
        client_info: { "name" => "dan-mcp-sdk-smoke", "version" => "1" },
        protocol_version: "2025-11-25"
      )
      checks["connect"] = client.connected?
      checks["protocol_version"] = client.protocol_version == "2025-11-25"
      info = client.server_info
      checks["server_info"] = info.is_a?(Hash) &&
                              info["serverInfo"] == { "name" => "dan-mcp", "version" => Dan::VERSION }
      caps = client.server_capabilities
      checks["capabilities_tools_only"] = caps.is_a?(Hash) && caps.keys == ["tools"]

      tools = client.tools
      seen << tools.map { |tool| [tool.name, tool.description, tool.input_schema] }
      checks["tools_list_three_named"] =
        tools.map(&:name) == %w[dan.select dan.explain dan.validate_config] &&
        tools.all? { |tool| tool.input_schema.is_a?(Hash) && tool.input_schema["type"] == "object" }

      select_args = {
        "snapshot_path" => File.join(REPO_ROOT, "test/fixtures/selection/backlog.json"),
        "config_path" => File.join(REPO_ROOT, "test/fixtures/selection/config.json"),
        "profile" => "milestone",
        "max_candidates" => 2
      }
      response = client.call_tool(name: "dan.select", arguments: select_args)
      seen << response
      call_result = response.is_a?(Hash) ? response["result"] : nil
      select_doc = call_result.is_a?(Hash) ? call_result["structuredContent"] : nil
      checks["call_select"] =
        select_doc.is_a?(Hash) &&
        select_doc["schema"] == "dan.selection-record/v1" &&
        select_doc["snapshot"]["payload"].nil? &&
        select_doc["snapshot"]["ref"] == "sha256:" + select_doc["snapshot"]["digest"] &&
        select_doc["candidates"].map { |c| c["issue"] } == %w[I_crit I_feat] &&
        (call_result["isError"].nil? || call_result["isError"] == false)

      response = client.call_tool(name: "dan.explain", arguments: select_args.merge("issue" => "acme/widgets#101"))
      seen << response
      call_result = response.is_a?(Hash) ? response["result"] : nil
      explain_doc = call_result.is_a?(Hash) ? call_result["structuredContent"] : nil
      checks["call_explain_matches_select_digest"] =
        explain_doc.is_a?(Hash) &&
        explain_doc["schema"] == "dan.cli-explain/v1" &&
        explain_doc["mode"] == "snapshot" &&
        select_doc && explain_doc["selection_digest"] == select_doc["digest"]

      response = client.call_tool(
        name: "dan.validate_config",
        arguments: { "config_path" => File.join(REPO_ROOT, "test/fixtures/config/valid-minimal.json") }
      )
      seen << response
      call_result = response.is_a?(Hash) ? response["result"] : nil
      validate_doc = call_result.is_a?(Hash) ? call_result["structuredContent"] : nil
      checks["call_validate_config"] =
        validate_doc.is_a?(Hash) && validate_doc["schema"] == "dan.cli-validate-config/v1" && validate_doc["valid"] == true

      response = client.call_tool(
        name: "dan.select",
        arguments: select_args.merge("extra" => true)
      )
      seen << response
      call_result = response.is_a?(Hash) ? response["result"] : nil
      checks["schema_invalid_is_in_band_error"] =
        call_result.is_a?(Hash) && call_result["isError"] == true &&
        call_result["content"][0]["text"].start_with?("Invalid arguments for tool dan.select")

      response = client.call_tool(
        name: "dan.validate_config",
        arguments: { "config_path" => File.join(REPO_ROOT, "test/fixtures/config/invalid/empty-rules.json") }
      )
      seen << response
      call_result = response.is_a?(Hash) ? response["result"] : nil
      error_doc = call_result.is_a?(Hash) ? call_result["structuredContent"] : nil
      checks["invalid_config_tool_error"] =
        call_result.is_a?(Hash) && call_result["isError"] == true &&
        error_doc.is_a?(Hash) && error_doc["schema"] == "dan.mcp-error/v1" &&
        error_doc["error"]["code"] == "invalid_config" && error_doc["exit_code"] == 65

      begin
        response = client.call_tool(name: "missing_tool", arguments: {})
        seen << response
        error = response.is_a?(Hash) ? response["error"] : nil
        call_result = response.is_a?(Hash) ? response["result"] : nil
        checks["unknown_tool_fails"] =
          (error.is_a?(Hash) && error["code"] == -32602) ||
          (call_result.is_a?(Hash) && call_result["isError"] == true)
      rescue MCP::Client::ServerError => e
        checks["unknown_tool_fails"] = e.code == -32602
      end

      checks["no_secret_in_responses"] = !JSON.generate(seen).include?(secret)
      transport.close
      checks["close"] = true
    end
  rescue Timeout::Error
    checks["timeout"] = false
  rescue StandardError => e
    checks["exception"] = e.class.name + ": " + e.message
  end

  ok = checks["sdk_checkout_is_pin"] && checks.values.all? { |value| value == true }
  result["status"] = ok ? "PASS" : "FAIL"
  puts JSON.generate(result)
  exit(ok ? 0 : 1)
end

def sdk_commit
  loaded = $LOADED_FEATURES.find { |file| file.end_with?("/lib/mcp.rb") }
  return nil unless loaded

  require "open3"
  out, = Open3.capture2("git", "-C", File.expand_path("../..", loaded), "rev-parse", "HEAD")
  out.strip.empty? ? nil : out.strip
rescue StandardError
  nil
end

main
