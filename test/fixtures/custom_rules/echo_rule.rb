# frozen_string_literal: true

require "json"

request = JSON.parse($stdin.read)
config = request["config"] || {}
response = {
  "schema" => "dan.rule/v1",
  "message" => "response",
  "request_id" => request["request_id"],
  "rule" => request["rule"],
  "result" => config["result"] || "PASS",
  "reason_code" => config["reason_code"] || "custom_echo_ok",
  "reason" => nil,
  "evidence" => {
    "argv" => ARGV,
    "issue" => request["issue"]["issue"],
    "facts" => request["facts"].keys.sort,
    "config_keys" => config.keys.sort
  }
}
$stdout.write(JSON.generate(response))
