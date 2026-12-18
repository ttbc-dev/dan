# frozen_string_literal: true

# Spawned helper for the native-api probes. Doubles as a minimal
# dan.rule/v1-shaped external rule: `echo` reads one bounded JSON request on
# stdin and writes one JSON response on stdout.
#
#   rule_tool echo           stdin JSON -> rule/v1-shaped JSON response
#   rule_tool envdump        print {"argv": ARGV, "env": {...}} as JSON
#   rule_tool malformed      emit non-JSON bytes on stdout
#   rule_tool oversize N     emit N bytes on stdout
#   rule_tool partial_eof    emit a truncated JSON line then exit
#   rule_tool diag_flood N   emit N bytes on stderr, then a valid response
#   rule_tool exit3          exit 3
#   rule_tool sleep_ms N     sleep N milliseconds then exit 0
#   rule_tool spawn_sleeper PATH
#     spawn "sleep 30" in our own process group, write its pid to PATH,
#     print READY, then sleep 60 (so a group kill must reap both).
#   rule_tool spawn_ign_sleeper PATH
#     same, but the grandchild ignores SIGTERM and writes its own pid to
#     PATH only after the trap is armed — READY is printed once the pid
#     exists, so a group TERM never lands before the trap (ignored
#     dispositions survive exec; only a group KILL reaps it).

require "json"
require "digest"

mode = ARGV[0] || ""

case mode
when "echo"
  input = $stdin.read || ""
  request = JSON.parse(input)
  response = {
    "rule_id" => request["rule_id"],
    "rule_version" => request["rule_version"],
    "result" => "PASS",
    "reason_code" => "echo_ok",
    "evidence" => { "input_sha256" => Digest::SHA256.hexdigest(input) }
  }
  print JSON.generate(response)
  print "\n"
when "envdump"
  print JSON.generate({ "argv" => ARGV, "env" => ENV.to_h })
  print "\n"
when "malformed"
  print "this is not json {"
when "oversize"
  n = Integer(ARGV[1])
  print "x" * n
when "partial_eof"
  print '{"rule_id":"x","result":"PA'
when "diag"
  warn "diagnostic noise on stderr"
  print JSON.generate({ "result" => "PASS", "reason_code" => "diag_ok" })
  print "\n"
when "diag_flood"
  n = Integer(ARGV[1])
  warn "d" * n
  print JSON.generate({ "result" => "PASS", "reason_code" => "diag_ok" })
  print "\n"
when "exit3"
  exit 3
when "sleep_ms"
  sleep(Integer(ARGV[1]) / 1000.0)
when "spawn_sleeper"
  path = ARGV[1]
  gpid = spawn("sleep", "30")
  File.write(path, gpid.to_s)
  puts "READY"
  $stdout.flush
  sleep 60
when "spawn_ign_sleeper"
  path = ARGV[1]
  spawn("sh", "-c", "trap '' TERM; echo $$ > \"$0\"; exec sleep 30", path)
  20.times { break if File.exist?(path); sleep 0.05 }
  puts "READY"
  $stdout.flush
  sleep 60
else
  warn "rule_tool: unknown mode #{mode.inspect}"
  exit 2
end
