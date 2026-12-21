# frozen_string_literal: true

require "json"

request = JSON.parse($stdin.read)
$stderr.write("e" * 100_000)
response = {
  "schema" => "dan.rule/v1",
  "message" => "response",
  "request_id" => request["request_id"],
  "rule" => request["rule"],
  "result" => "PASS",
  "reason_code" => "stderr_flood",
  "reason" => nil,
  "evidence" => nil
}
$stdout.write(JSON.generate(response))
