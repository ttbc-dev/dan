#!/usr/bin/env ruby
# frozen_string_literal: true

# Example dan.rule/v1 external custom rule. It reads one bounded request from
# stdin and writes one JSON response to stdout. It performs no network or
# tracker access and inspects only the normalized issue projection and the
# validated rule `config` (the configured `params`).
require "json"

request = JSON.parse($stdin.read)
rule = request["rule"]
config = request["config"].is_a?(Hash) ? request["config"] : {}
issue = request["issue"].is_a?(Hash) ? request["issue"] : {}

def emit(request, rule, result, reason_code, evidence)
  $stdout.write(JSON.generate({
    "schema" => "dan.rule/v1",
    "message" => "response",
    "request_id" => request["request_id"],
    "rule" => rule,
    "result" => result,
    "reason_code" => reason_code,
    "reason" => nil,
    "evidence" => evidence
  }))
end

section = config["section"]
marker = config["marker"]
body = issue["body"]

unless section.is_a?(String) && marker.is_a?(String)
  emit(request, rule, "UNKNOWN", "invalid_rule_config",
       { "missing_inputs" => ["config.section", "config.marker"] })
  exit 0
end

unless body.is_a?(String)
  emit(request, rule, "UNKNOWN", "missing_input",
       { "missing_inputs" => ["body"], "section" => section, "marker" => marker })
  exit 0
end

# Bounded structural lines: ignore fenced code blocks and HTML comment blocks
# with the same shell as Dan's built-in Markdown contract. Untrusted body text
# inside a fence or comment must never become a heading or approval marker.
heading_re = /\A {0,3}(\#{1,6})[ \t]+(.+?)[ \t]*\#*[ \t]*\z/
fence_re = /\A {0,3}(`{3,}|~{3,})(.*)\z/
comment_re = /\A {0,3}<!--/
structural = []
fence = nil
in_comment = false
body.split(/\r?\n/, -1).each do |line|
  if in_comment
    in_comment = false if line.include?("-->")
    next
  end
  if (match = fence_re.match(line))
    marker_text = match[1]
    info = match[2]
    if fence.nil?
      if marker_text.start_with?("`") && info.include?("`")
        structural << line
        next
      end
      fence = marker_text
      next
    elsif marker_text[0] == fence[0] && marker_text.length >= fence.length
      fence = nil
      next
    else
      next
    end
  end
  next unless fence.nil?

  if comment_re.match?(line)
    in_comment = !line.include?("-->")
    next
  end
  structural << line
end

in_section = false
section_level = nil
section_found = false
marker_found = false
structural.each do |line|
  if (match = heading_re.match(line))
    level = match[1].length
    title = match[2].strip
    in_section = false if in_section && level <= section_level
    if title.casecmp(section).zero?
      section_found = true
      in_section = true
      section_level = level
    end
    next
  end
  next unless in_section

  marker_found = true if line.strip == marker
end

if !section_found
  emit(request, rule, "FAIL", "section_missing",
       { "section" => section, "marker" => marker,
         "section_found" => false, "marker_found" => false })
elsif !marker_found
  emit(request, rule, "FAIL", "marker_missing",
       { "section" => section, "marker" => marker,
         "section_found" => true, "marker_found" => false })
else
  emit(request, rule, "PASS", "design_approved",
       { "section" => section, "marker" => marker,
         "section_found" => true, "marker_found" => true })
end
