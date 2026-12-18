# frozen_string_literal: true

module Dan
  # Command dispatch and rendering (spec §2, §10).
  module CLI
    EXIT_OK = 0
    EXIT_USAGE = 64
    EXIT_NOT_IMPLEMENTED = 69

    USAGE = <<~TEXT
      Usage: dan <command> [options]

      Commands:
        select             Select actionable issues (not implemented in M0)
        explain            Explain a stored selection (not implemented in M0)
        replay             Replay a selection from a retained snapshot (not implemented in M0)
        validate-config    Validate a dan.config/v1 file (not implemented in M0)
        version            Print the Dan version
        help               Show this message
    TEXT

    PLANNED = %w[select explain replay validate-config].freeze

    def self.run(argv, stdout: $stdout, stderr: $stderr)
      command = argv.first

      case command
      when "version", "--version", "-v"
        stdout.puts "dan #{Dan::VERSION}"
        EXIT_OK
      when "help", "--help", "-h"
        stdout.puts USAGE
        EXIT_OK
      when nil
        stderr.puts USAGE
        EXIT_USAGE
      when *PLANNED
        stderr.puts "dan #{command}: not implemented in M0 (see docs/technical-spec-v0.1.md)"
        EXIT_NOT_IMPLEMENTED
      else
        stderr.puts "dan: unknown command #{command}"
        stderr.puts USAGE
        EXIT_USAGE
      end
    end
  end
end
