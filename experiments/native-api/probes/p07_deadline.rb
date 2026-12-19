# frozen_string_literal: true

# Probe: deadline enforcement with a monotonic clock (technical-spec §7.1,
# §10 deadline_unix_ms). On expiry the child is signalled and reaped. The
# TERM->KILL escalation is exercised against a TERM-ignoring child when the
# runtime supports trap.

$results = []

def check(id, pass, detail)
  $results << pass
  puts "check #{id}: #{pass ? "PASS" : "FAIL"} — #{detail}"
end

tool = ENV["DAN_RULE_ARGV"]
if tool.nil?
  puts "check deadline: NOT RUN — DAN_RULE_ARGV unset"
  puts "probe_result: FAIL"
  exit 1
end
TOOL_ARGV = tool.split("\x1f")

def monotonic
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

# Wait for pid until deadline_ms, then escalate TERM -> KILL.
# Returns [outcome, elapsed_ms] where outcome is :reaped_term, :reaped_kill,
# or :reaped_early.
def wait_deadline(pid, deadline_ms, kill_grace_ms: 1_000)
  start = monotonic
  loop do
    done = Process.waitpid(pid, Process::WNOHANG)
    return [:reaped_early, ((monotonic - start) * 1000).to_i] if done

    if (monotonic - start) * 1000 >= deadline_ms
      begin
        Process.kill("TERM", pid)
      rescue Errno::ESRCH
        return [:reaped_early, ((monotonic - start) * 1000).to_i]
      end
      grace_end = monotonic + kill_grace_ms / 1000.0
      loop do
        done = Process.waitpid(pid, Process::WNOHANG)
        return [:reaped_term, ((monotonic - start) * 1000).to_i] if done
        if monotonic >= grace_end
          begin
            Process.kill("KILL", pid)
          rescue Errno::ESRCH
          end
          Process.waitpid(pid)
          return [:reaped_kill, ((monotonic - start) * 1000).to_i]
        end
        sleep 0.01
      end
    end
    sleep 0.01
  end
end

pid = spawn(*TOOL_ARGV, "sleep_ms", "30000", out: File::NULL, err: File::NULL)
outcome, elapsed = wait_deadline(pid, 300)
check("term_reaps_sleeper", outcome == :reaped_term && elapsed < 3_000,
      "outcome=#{outcome} elapsed_under_3s=#{elapsed < 3_000}")

pid = spawn(*TOOL_ARGV, "sleep_ms", "200", out: File::NULL, err: File::NULL)
outcome, elapsed = wait_deadline(pid, 5_000)
check("early_completion_reaped", outcome == :reaped_early && elapsed < 4_900,
      "outcome=#{outcome} elapsed_under_4s9=#{elapsed < 4_900}")

ign = ENV["DAN_IGN_TERM_ARGV"]
if ign.nil?
  check("kill_escalation_reaps", false, "NOT RUN — DAN_IGN_TERM_ARGV unset")
else
  ign_argv = ign.split("\x1f")
  arm_r, arm_w = IO.pipe
  pid = spawn(*ign_argv, "30000", out: arm_w, err: File::NULL)
  arm_w.close
  armed = false
  if IO.select([arm_r], nil, nil, 5)
    line = arm_r.gets
    armed = !line.nil? && line.include?("ARMED")
  end
  arm_r.close
  unless armed
    begin
      Process.kill("KILL", pid)
      Process.waitpid(pid)
    rescue Errno::ESRCH, Errno::ECHILD
    end
    check("kill_escalation_reaps", false, "child never armed")
  else
    outcome, elapsed = wait_deadline(pid, 300, kill_grace_ms: 500)
    check("kill_escalation_reaps", outcome == :reaped_kill && elapsed < 4_000,
          "outcome=#{outcome} elapsed_under_4s=#{elapsed < 4_000}")
  end
end

puts "probe_result: #{$results.all? ? "PASS" : "FAIL"}"
exit($results.all? ? 0 : 1)
