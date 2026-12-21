# frozen_string_literal: true

require_relative "../domain/freeze"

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

    # Semantic parameter contract of one built-in rule spec — the same
    # check the policy loader applies to configured rules, kept beside
    # the registry so every consumer (loader, engine) shares one
    # mechanism. params must already be a validated Hash with string
    # keys. Returns nil when params conform, or [code, detail] naming
    # the first violation in the loader's check order: required
    # presence/kind, unknown keys, optional kinds.
    def self.builtin_param_violation(spec, params)
      allowed = spec["required"].merge(spec["optional"])
      spec["required"].each do |key, kind|
        return ["missing required rule param", key] unless params.key?(key)
        return ["rule param has wrong type", [key, kind]] unless param_kind?(params[key], kind)
      end
      params.each_key do |key|
        return ["unknown rule param", key] unless allowed.key?(key)
      end
      spec["optional"].each do |key, kind|
        if params.key?(key) && !param_kind?(params[key], kind)
          return ["rule param has wrong type", [key, kind]]
        end
      end
      nil
    end

    # The shallow JSON kinds named by BUILTIN_RULES param contracts.
    def self.param_kind?(value, kind)
      case kind
      when "string" then value.is_a?(String)
      when "boolean" then value == true || value == false
      when "integer" then value.is_a?(Integer)
      else false
      end
    end

    # In-process evaluator table: rule id => callable(issue, params,
    # facts) returning a RuleResult. Empty until the built-in rule
    # implementations land (#7); an absent evaluator makes an applicable
    # rule UNKNOWN (rule_unavailable), never PASS.
    module Builtins
      EVALUATORS = {}.freeze
    end
  end
end
