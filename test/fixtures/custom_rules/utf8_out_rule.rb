# frozen_string_literal: true

require "json"

request = JSON.parse($stdin.read)
config = request["config"] || {}
response = {
  "schema" => "dan.rule/v1",
  "message" => "response",
  "request_id" => request["request_id"],
  "rule" => request["rule"],
  "result" => "PASS",
  "reason_code" => "utf8_out_ok",
  "reason" => "日" * (config["n"] || 4000),
  "evidence" => nil
}
# Written as raw bytes: under unsetenv_others the child's stdout is
# US-ASCII, and a text write would attempt UTF-8→US-ASCII transcoding.
$stdout.write(JSON.generate(response).b)
