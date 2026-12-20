# frozen_string_literal: true

require_relative "domain/freeze"

module Dan
  # Engine, builtin rules, externally registered custom rule adapter (spec §2, §7).
  module Readiness
    # Frozen built-in rule registry (technical-spec section 7): the rules
    # the engine ships, their registered version and their parameter
    # contract. A config entry naming an absent id or a mismatched version
    # is an invalid policy, not a SKIP. Param types are the shallow JSON
    # classes "string", "boolean", "integer"; entries list required keys,
    # then permitted optional keys — unknown params make the entry invalid.
    BUILTIN_RULES = Domain.deep_freeze({
      "builtin/required_section" => {
        "version" => 1,
        "required" => { "section" => "string" },
        "optional" => {}
      },
      "builtin/non_empty_section" => {
        "version" => 1,
        "required" => { "section" => "string" },
        "optional" => {}
      },
      "builtin/required_label" => {
        "version" => 1,
        "required" => { "label" => "string" },
        "optional" => {}
      },
      "builtin/checklist_resolved" => {
        "version" => 1,
        "required" => {},
        "optional" => { "section" => "string" }
      },
      "builtin/decisions_resolved" => {
        "version" => 1,
        "required" => {
          "section" => "string",
          "allow_missing" => "boolean",
          "require_rationale" => "boolean"
        },
        "optional" => {}
      }
    })
  end
end
