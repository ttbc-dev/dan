# frozen_string_literal: true

# Separate tool for the TERM->KILL escalation check: ignores TERM and sleeps
# ARGV[0] milliseconds. Kept out of rule_tool.rb so a runtime that cannot
# compile Signal.trap only loses this one check, not the whole probe set.

trap("TERM", "IGNORE")
# `Integer(ARGV[0] || "30000")` inline trips a codegen defect on pin
# 355f03cb (sp_String* passed where const char* expected); the two-step
# form compiles on every runtime.
arg = ARGV[0] || "30000"
# ARMED handshake: without it a TERM can land before the trap registers and
# the check flakes (observed on the pinned native build).
puts "ARMED"
$stdout.flush
sleep(Integer(arg) / 1000.0)
