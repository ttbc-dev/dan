# frozen_string_literal: true

module Dan
  # Command dispatch and rendering (spec §2, §10).
  module CLI
    EXIT_OK = 0
    EXIT_USAGE = 64
    EXIT_CONFIG = 65
    EXIT_NOT_IMPLEMENTED = 69

    USAGE = <<~TEXT
      Usage: dan <command> [options]

      Commands:
        select             Select actionable issues (not implemented in M0)
        explain            Explain a stored selection (not implemented in M0)
        replay             Replay a selection from a retained snapshot (not implemented in M0)
        validate-config    Validate a dan.config/v1 file (.json, .yaml, .yml)
        version            Print the Dan version
        help               Show this message
    TEXT

    PLANNED = %w[select explain replay].freeze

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
      when "validate-config"
        validate_config(argv[1..], stdout, stderr)
      when *PLANNED
        stderr.puts "dan #{command}: not implemented in M0 (see docs/technical-spec-v0.1.md)"
        EXIT_NOT_IMPLEMENTED
      else
        stderr.puts "dan: unknown command #{command}"
        stderr.puts USAGE
        EXIT_USAGE
      end
    end

    def self.validate_config(args, stdout, stderr)
      path = args.length == 1 ? args.first : nil
      unless path
        stderr.puts "Usage: dan validate-config <path>"
        return EXIT_USAGE
      end

      text =
        begin
          File.read(path, Policy::DataSource::MAX_SOURCE_BYTES + 1)
        rescue SystemCallError => e
          stderr.puts "dan validate-config: cannot read #{path}: #{e.class}"
          return EXIT_USAGE
        end

      data =
        case File.extname(path)
        when ".json"
          Policy::DataSource.load_json(text)
        when ".yaml", ".yml"
          Policy::DataSource.load_yaml(text)
        else
          stderr.puts "dan validate-config: unsupported extension (use .json, .yaml or .yml)"
          return EXIT_USAGE
        end

      Policy::Loader.config(data)
      stdout.puts "#{path}: valid dan.config/v1"
      EXIT_OK
    rescue Schema::Error => e
      stderr.puts "dan validate-config: #{path} is not a valid dan.config/v1"
      e.violations.each do |v|
        line = "  at #{v.path.join('.')}: #{v.code}"
        line += " (#{v.detail})" unless v.detail.nil?
        stderr.puts line
      end
      EXIT_CONFIG
    end
  end
end
