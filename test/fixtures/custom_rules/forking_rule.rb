# frozen_string_literal: true

require "json"

request = JSON.parse($stdin.read)
pid_file = ARGV[0]
child = fork do
  $stdout.close
  $stderr.close
  $stdin.close
  sleep 30
  exit 0
end
File.write(pid_file, child.to_s)
response = {
  "schema" => "dan.rule/v1",
  "message" => "response",
  "request_id" => request["request_id"],
  "rule" => request["rule"],
  "result" => "PASS",
  "reason_code" => "forked",
  "reason" => nil,
  "evidence" => nil
}
$stdout.write(JSON.generate(response))
$stdout.flush
