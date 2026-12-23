# frozen_string_literal: true

# Writes a marker immediately after process start so a deadline test can
# prove the custom rule was actually spawned before the invocation
# deadline expired (a pre-expired request never starts the rule).
File.write(ARGV[0], "started\n") unless ARGV[0].nil?
sleep 60
