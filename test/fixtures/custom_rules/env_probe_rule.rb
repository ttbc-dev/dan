# frozen_string_literal: true

require "json"

request = JSON.parse($stdin.read)
response = {
  "schema" => "dan.rule/v1",
  "message" => "response",
  "request_id" => request["request_id"],
  "rule" => request["rule"],
  "result" => "PASS",
  "reason_code" => "env_probed",
  "reason" => nil,
  "evidence" => {
    "secret_visible" => ENV.key?("DAN_SECRET_MARKER"),
    "github_token_visible" => ENV.key?("GITHUB_TOKEN"),
    "taisan_visible" => ENV.key?("TAISAN_AUTHORITY"),
    "allowlisted_visible" => ENV["RULES_HOME"] == "allowed-value",
    "allowlisted_value" => ENV["RULES_HOME"]
  }
}
$stdout.write(JSON.generate(response))
