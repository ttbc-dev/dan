# frozen_string_literal: true

require "json"

request = JSON.parse($stdin.read)
$stderr.write("diag\n")
response = {
  "schema" => "dan.rule/v1",
  "message" => "response",
  "request_id" => request["request_id"],
  "rule" => request["rule"],
  "result" => "PASS",
  "reason_code" => "stderr_small",
  "reason" => nil,
  "evidence" => nil
}
$stdout.write(JSON.generate(response))
