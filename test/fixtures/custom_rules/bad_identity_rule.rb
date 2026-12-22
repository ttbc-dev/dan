# frozen_string_literal: true

require "json"

request = JSON.parse($stdin.read)
response = {
  "schema" => "dan.rule/v1",
  "message" => "response",
  "request_id" => "req-wrong",
  "rule" => request["rule"],
  "result" => "PASS",
  "reason_code" => "wrong_identity",
  "reason" => nil,
  "evidence" => nil
}
$stdout.write(JSON.generate(response))
