#!/usr/bin/env ruby
# frozen_string_literal: true

# Regression test for the example custom rule's bounded Markdown handling.
# Run with: ruby docs/examples/custom-rule/test_design_guard.rb
require "json"
require "open3"

RULE = File.join(__dir__, "rules/design_guard.rb")
FAILURES = []

def request_for(body)
  {
    "schema" => "dan.rule/v1",
    "message" => "request",
    "request_id" => "req-design-guard-test",
    "rule" => { "id" => "custom/design-approved", "version" => 1 },
    "issue" => {
      "repository" => { "host" => "github.com", "repository" => "acme/widgets" },
      "issue" => "I_design_test",
      "display_number" => 1,
      "revision" => "rev-test",
      "content_digest" => "0" * 64,
      "title" => "Design guard test",
      "body" => body,
      "labels" => ["type:feature"],
      "milestone" => "v0.5",
      "state" => "open",
      "state_reason" => nil,
      "created_at" => "2026-12-01T00:00:00Z",
      "updated_at" => "2026-12-01T00:00:00Z",
      "in_flight" => []
    },
    "facts" => {},
    "config" => {
      "section" => "Design Review",
      "marker" => "Status: approved"
    }
  }
end

def evaluate(body)
  stdout, stderr, status = Open3.capture3(
    RULE, stdin_data: JSON.generate(request_for(body))
  )
  unless status.success?
    raise "design_guard exited #{status.exitstatus}: #{stderr}"
  end
  JSON.parse(stdout)
end

def assert_result(label, body, expected_result, expected_reason)
  actual = evaluate(body)
  if actual["result"] != expected_result || actual["reason_code"] != expected_reason
    FAILURES << "#{label}: expected #{expected_result}/#{expected_reason}, " \
                 "got #{actual['result']}/#{actual['reason_code']}"
  end
end

assert_result(
  "approved section",
  "## Design Review\n\nStatus: approved\n",
  "PASS", "design_approved"
)
assert_result(
  "missing section",
  "## Objective\n\nNo design review.\n",
  "FAIL", "section_missing"
)
assert_result(
  "unapproved marker",
  "## Design Review\n\nStatus: draft\n",
  "FAIL", "marker_missing"
)
assert_result(
  "fenced approval content",
  "## Objective\n\n```text\n## Design Review\nStatus: approved\n```\n",
  "FAIL", "section_missing"
)
assert_result(
  "fence with trailing info text does not close",
  "## Objective\n\n```text\nintro\n```ruby\n## Design Review\nStatus: approved\n```\n",
  "FAIL", "section_missing"
)
assert_result(
  "tilde fence with backtick info text does not close",
  "## Objective\n\n~~~text\nintro\n```ruby\n## Design Review\nStatus: approved\n~~~\n",
  "FAIL", "section_missing"
)
assert_result(
  "comment-fenced approval content",
  "## Objective\n\n<!--\n## Design Review\nStatus: approved\n-->\n",
  "FAIL", "section_missing"
)
assert_result(
  "closing fence with trailing spaces still closes",
  "## Objective\n\n```text\ncode\n```   \n## Design Review\nStatus: approved\n",
  "PASS", "design_approved"
)
assert_result(
  "backtick in backtick fence info does not open a fence",
  "```ruby`info\n## Design Review\nStatus: approved\n",
  "PASS", "design_approved"
)

unless FAILURES.empty?
  warn FAILURES.join("\n")
  exit 1
end

puts "design_guard bounded Markdown regression: PASS (9 cases)"
