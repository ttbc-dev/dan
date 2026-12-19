# frozen_string_literal: true

# Probe: bounded stdin/stdout pipes for the dan.rule/v1 external-rule
# protocol (technical-spec §7.1, D-03). One request in, one bounded response
# out, stderr separate and capped; oversize / malformed / early-EOF /
# nonzero-exit / deadline all fail closed with an observed classification.

require "json"

$results = []

def check(id, pass, detail)
  $results << pass
  puts "check #{id}: #{pass ? "PASS" : "FAIL"} — #{detail}"
end

tool = ENV["DAN_RULE_ARGV"]
if tool.nil?
  puts "check pipes: NOT RUN — DAN_RULE_ARGV unset"
  puts "probe_result: FAIL"
  exit 1
end
TOOL_ARGV = tool.split("\x1f")

def monotonic
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

# Run one external rule invocation. Returns
#   [:ok, parsed_json, stderr] | [:over_limit] | [:malformed, raw] |
#   [:exit_nonzero, code] | [:deadline]
def run_rule(extra_argv, payload, out_cap: 65_536, err_cap: 8_192, deadline_ms: 3_000)
  in_r, in_w = IO.pipe
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  pid = spawn(*TOOL_ARGV, *extra_argv, in: in_r, out: out_w, err: err_w)
  in_r.close
  out_w.close
  err_w.close

  begin
    in_w.write(payload)
  rescue Errno::EPIPE
    # child exited without reading; observed via exit status below
  end
  in_w.close

  out = +""
  err = +""
  abort = nil
  readers = { out_r => out, err_r => err }
  deadline = monotonic + deadline_ms / 1000.0

  until readers.empty? || abort
    remaining = deadline - monotonic
    if remaining <= 0
      abort = :deadline
      break
    end
    ready = IO.select(readers.keys, nil, nil, remaining)
    next unless ready

    ready[0].each do |io|
      begin
        readers[io] << io.readpartial(65_536)
      rescue EOFError
        readers.delete(io)
      end
      if io == out_r && readers.key?(io) && readers[io].bytesize > out_cap
        abort = :over_limit
      elsif io == err_r && readers.key?(io) && readers[io].bytesize > err_cap
        readers[io].slice!(err_cap..)
      end
    end
  end

  if abort
    begin
      Process.kill("KILL", pid)
    rescue Errno::ESRCH
    end
    Process.waitpid(pid)
    return [abort, nil]
  end

  _, status = Process.wait2(pid)
  return [:exit_nonzero, status ? status.exitstatus : nil] if status.nil? || !status.exited? || status.exitstatus != 0
  return [:malformed, out] if out.empty?

  begin
    [:ok, JSON.parse(out), err]
  rescue StandardError
    [:malformed, out]
  end
end

request = JSON.generate({
  "rule_id" => "builtin/required_section",
  "rule_version" => 1,
  "issue" => { "id" => "github.com/r/1" },
  "facts" => {},
  "config" => {}
})

r = run_rule(["echo"], request)
check("echo_roundtrip", r[0] == :ok && r[1]["result"] == "PASS" && r[1]["rule_id"] == "builtin/required_section",
      r[0] == :ok ? "result=#{r[1]["result"]}" : r[0].to_s)

r = run_rule(["oversize", "1000000"], "")
check("oversize_aborts", r[0] == :over_limit, r[0].to_s)

r = run_rule(["malformed"], "")
check("malformed_fails_closed", r[0] == :malformed, r[0].to_s)

r = run_rule(["partial_eof"], "")
check("early_eof_fails_closed", r[0] == :malformed, r[0].to_s)

r = run_rule(["exit3"], "")
check("nonzero_exit_fails_closed", r[0] == :exit_nonzero && r[1] == 3, "#{r[0]} code=#{r[1]}")

r = run_rule(["diag"], "")
check("stderr_separated", r[0] == :ok && r[1]["reason_code"] == "diag_ok" && r[2].include?("diagnostic noise"),
      r[0] == :ok ? "stderr_bytes=#{r[2].bytesize}" : r[0].to_s)

r = run_rule(["diag_flood", "20000"], "")
check("stderr_capped", r[0] == :ok && r[2].bytesize <= 8_192,
      r[0] == :ok ? "stderr_bytes=#{r[2].bytesize}" : r[0].to_s)

r = run_rule(["sleep_ms", "10000"], "", deadline_ms: 250)
check("deadline_aborts", r[0] == :deadline, r[0].to_s)

puts "probe_result: #{$results.all? ? "PASS" : "FAIL"}"
exit($results.all? ? 0 : 1)
