# frozen_string_literal: true

require "json"

# Emits more than a pipe buffer of stderr BEFORE consuming the request:
# with a sequential write-then-read exchange, a request larger than the
# pipe buffer deadlocks — the parent blocks writing stdin while the
# child blocks writing stderr. Only once the write leg and the drain
# legs run inside one select loop does this exchange complete.
$stderr.write("e" * 100_000)
$stderr.flush

request = JSON.parse($stdin.read)
response = {
  "schema" => "dan.rule/v1",
  "message" => "response",
  "request_id" => request["request_id"],
  "rule" => request["rule"],
  "result" => "PASS",
  "reason_code" => "early_stderr_ok",
  "reason" => nil,
  "evidence" => { "request_bytes" => JSON.generate(request).bytesize }
}
$stdout.write(JSON.generate(response))
