#!/usr/bin/env ruby
# frozen_string_literal: true

# Bounded, sanitized evidence logs for the upstream compatibility lane
# (issue #78). Redacts credential-shaped strings and known secret values,
# then truncates each file to a fixed byte bound.

require "fileutils"
require "json"

module DanSpinelUpstream
  SANITIZE_SCHEMA = "dan.spinel-upstream-sanitized-logs/v1"
  DEFAULT_MAX_BYTES = 262_144
  GENERIC_SECRET_PATTERNS = [
    /gh[pousr]_[A-Za-z0-9_]{8,}/,
    /github_pat_[A-Za-z0-9_]{8,}/,
    /(?<=Bearer\s)\S+/i,
    /(?<=Authorization:\s)[^\n]+/i,
    /(?<=GITHUB_TOKEN=)\S+/,
    /(?<=GH_TOKEN=)\S+/
  ].freeze

  module Sanitizer
    module_function

    def sanitize_text(text, secrets: [], max_bytes: DEFAULT_MAX_BYTES)
      cleaned = text.to_s.dup
      cleaned = cleaned.force_encoding("UTF-8")
      cleaned = cleaned.scrub("?") unless cleaned.valid_encoding?
      secrets.each do |secret|
        value = secret.to_s
        next if value.empty? || value.length < 8

        cleaned = cleaned.gsub(value, "[REDACTED]")
      end
      GENERIC_SECRET_PATTERNS.each { |pattern| cleaned = cleaned.gsub(pattern, "[REDACTED]") }
      cleaned = cleaned.gsub(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F]/, "?")

      limit = [max_bytes.to_i, 1024].max
      bytes = cleaned.b
      return cleaned if bytes.bytesize <= limit

      original_bytes = bytes.bytesize
      head = bytes.byteslice(0, (limit * 2 / 3))
      tail_size = limit / 4
      tail = bytes.byteslice(bytes.bytesize - tail_size, tail_size)
      marker = "\n...[truncated #{original_bytes - head.bytesize - tail.bytesize} bytes; limit #{limit}]...\n"
      result = head + marker.b + tail
      while result.bytesize > limit
        result = result.byteslice(0, result.bytesize - 1)
      end
      result.force_encoding("UTF-8").scrub("?")
    end

    def sanitize_dir(input_dir, output_dir, max_bytes: DEFAULT_MAX_BYTES, secrets: [])
      FileUtils.rm_rf(output_dir)
      FileUtils.mkdir_p(output_dir)
      entries = []
      if Dir.exist?(input_dir)
        Dir.glob(File.join(input_dir, "**", "*")).sort.each do |path|
          next unless File.file?(path)

          rel = path.sub(/\A#{Regexp.escape(input_dir)}\/?/, "")
          source = File.binread(path).force_encoding("UTF-8").scrub("?")
          if File.extname(path).downcase == ".json"
            begin
              parsed = JSON.parse(source)
              next if parsed.is_a?(Hash) && parsed["schema"] == "dan.spinel-upstream-evidence/v1"
            rescue StandardError
              # fall through and sanitize/truncate malformed JSON as text
            end
          end
          sanitized = sanitize_text(source, secrets: secrets, max_bytes: max_bytes)
          destination = File.join(output_dir, rel)
          FileUtils.mkdir_p(File.dirname(destination))
          File.binwrite(destination, sanitized)
          entries << {
            "path" => rel,
            "source_bytes" => File.size(path),
            "recorded_bytes" => sanitized.bytesize,
            "truncated" => File.size(path) > sanitized.bytesize
          }
        end
      end
      {
        "schema" => SANITIZE_SCHEMA,
        "max_bytes_per_file" => max_bytes.to_i,
        "files" => entries
      }
    end
  end

  def self.main(argv)
    options = {
      input: nil, output: nil, max_bytes: DEFAULT_MAX_BYTES,
      secret_envs: [], secrets: []
    }
    until argv.empty?
      arg = argv.shift
      case arg
      when "--dir" then options[:input] = argv.shift
      when "--out" then options[:output] = argv.shift
      when "--max-bytes" then options[:max_bytes] = argv.shift.to_i
      when "--secret-env" then options[:secret_envs] << argv.shift.to_s
      when "--secret" then options[:secrets] << argv.shift.to_s
      else
        warn "sanitize.rb: unknown argument #{arg}"
        return 64
      end
    end
    if options[:input].to_s.empty? || options[:output].to_s.empty?
      warn "usage: sanitize.rb --dir DIR --out DIR [--max-bytes N] [--secret-env NAME]"
      return 64
    end
    secrets = options[:secrets].dup
    options[:secret_envs].each do |name|
      value = ENV[name].to_s
      secrets << value unless value.empty?
    end
    report = Sanitizer.sanitize_dir(
      options[:input], options[:output], max_bytes: options[:max_bytes], secrets: secrets
    )
    File.write(File.join(options[:output], "sanitize-report.json"), JSON.pretty_generate(report) + "\n")
    puts JSON.generate(report)
    0
  rescue StandardError => e
    warn "sanitize.rb: #{e.class}: #{e.message}"
    1
  end
end

if __FILE__ == $PROGRAM_NAME
  exit DanSpinelUpstream.main(ARGV.dup)
end
