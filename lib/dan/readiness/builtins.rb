# frozen_string_literal: true

require_relative "../domain/freeze"
require_relative "contract"
require_relative "markdown"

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
    # facts) returning a RuleResult. Each rule is pure and deterministic;
    # an absent evaluator makes an applicable rule UNKNOWN
    # (rule_unavailable), never PASS.
    module Builtins
      SECTION_MAX_LENGTH = 1024
      LABEL_MAX_LENGTH = 256
      CONTROL_CHARS = /[\u0000-\u001f\u007f-\u009f]/
      EVIDENCE_LIST_LIMIT = 16
      EVIDENCE_SECTION_MAX_BYTES = 3072

      module_function

      def required_section(issue, params)
        return invalid_config("section") unless section_only_params?(params)
        return missing_input("body") if issue.body.nil?

        section = params["section"]
        set = Markdown.section_lines(Markdown.scan(issue.body), section)
        if set.count.positive?
          result(:pass, "section_present", {
            "section" => evidence_section(section),
            "section_count" => set.count
          })
        else
          result(:fail, "section_missing", {
            "section" => evidence_section(section),
            "section_count" => 0
          })
        end
      end

      def non_empty_section(issue, params)
        return invalid_config("section") unless section_only_params?(params)
        return missing_input("body") if issue.body.nil?

        section = params["section"]
        set = Markdown.section_lines(Markdown.scan(issue.body), section)
        content_lines = Markdown.non_empty_lines(set.lines).length
        if set.count.zero?
          result(:fail, "section_missing", {
            "section" => evidence_section(section),
            "section_count" => 0,
            "content_lines" => 0
          })
        elsif content_lines.zero?
          result(:fail, "section_empty", {
            "section" => evidence_section(section),
            "section_count" => set.count,
            "content_lines" => 0
          })
        else
          result(:pass, "section_non_empty", {
            "section" => evidence_section(section),
            "section_count" => set.count,
            "content_lines" => content_lines
          })
        end
      end

      def required_label(issue, params)
        return invalid_config("label") unless label_only_params?(params)
        return missing_input("labels") if issue.labels.nil?

        label = params["label"]
        if issue.labels.include?(label)
          result(:pass, "label_present", { "label" => label })
        else
          result(:fail, "label_missing", { "label" => label })
        end
      end

      def checklist_resolved(issue, params)
        return invalid_config("section") unless checklist_params?(params)
        return missing_input("body") if issue.body.nil?

        scanned = Markdown.scan(issue.body)
        section = params["section"]
        if section
          set = Markdown.section_lines(scanned, section)
          if set.count.zero?
            return result(:fail, "section_missing", {
              "section" => evidence_section(section),
              "section_count" => 0,
              "checked_items" => 0,
              "unchecked_items" => 0,
              "unchecked_lines" => []
            })
          end
          scope = set.lines
          base = { "section" => evidence_section(section), "section_count" => set.count }
        else
          scope = scanned
          base = { "scope" => "body" }
        end

        items = Markdown.task_items(scope)
        if items.empty?
          return result(:fail, "checklist_missing", base.merge({
            "checked_items" => 0,
            "unchecked_items" => 0,
            "unchecked_lines" => []
          }))
        end
        unchecked = items.select { |item| item.state == :unchecked }
        checked_count = items.length - unchecked.length
        if unchecked.empty?
          result(:pass, "checklist_complete", base.merge({
            "checked_items" => checked_count,
            "unchecked_items" => 0,
            "unchecked_lines" => []
          }))
        else
          result(:fail, "checklist_unresolved", base.merge({
            "checked_items" => checked_count,
            "unchecked_items" => unchecked.length,
            "unchecked_lines" => unchecked.first(EVIDENCE_LIST_LIMIT).map(&:line_number)
          }))
        end
      end

      def decisions_resolved(issue, params)
        return invalid_config("section") unless decisions_params?(params)
        return missing_input("body") if issue.body.nil?

        section = params["section"]
        allow_missing = params["allow_missing"]
        require_rationale = params["require_rationale"]
        set = Markdown.section_lines(Markdown.scan(issue.body), section)
        if set.count.zero?
          evidence = { "section" => evidence_section(section), "section_count" => 0 }
          if allow_missing
            return result(:pass, "section_missing_allowed", evidence.merge({ "allow_missing" => true }))
          end
          return result(:fail, "section_missing", evidence.merge({ "allow_missing" => false }))
        end

        items = Markdown.decision_items(set.lines, require_rationale: require_rationale)
        unresolved = items.select { |item| item.state == :unresolved }
        resolved_count = items.length - unresolved.length
        evidence = {
          "section" => evidence_section(section),
          "section_count" => set.count,
          "decisions" => items.length,
          "resolved" => resolved_count,
          "unresolved" => unresolved.length,
          "unresolved_lines" => unresolved.first(EVIDENCE_LIST_LIMIT).map(&:line_number),
          "unresolved_kinds" => unresolved.map(&:kind).uniq.sort.first(EVIDENCE_LIST_LIMIT)
        }
        if unresolved.empty?
          if items.empty?
            result(:pass, "no_decisions_required", evidence)
          else
            result(:pass, "decisions_complete", evidence)
          end
        else
          result(:fail, "decisions_unresolved", evidence)
        end
      end

      # Section params may be up to 1024 characters, which can exceed
      # the 4096-byte evidence bound when multibyte. Echo a UTF-8-safe
      # bounded prefix in evidence; the full value remains in config.
      def evidence_section(section)
        return section if section.bytesize <= EVIDENCE_SECTION_MAX_BYTES

        out = +""
        section.each_char do |char|
          break if out.bytesize + char.bytesize > EVIDENCE_SECTION_MAX_BYTES

          out << char
        end
        out
      end

      def result(outcome, reason_code, evidence)
        RuleResult.new(result: outcome, reason_code: reason_code, evidence: evidence)
      end

      def missing_input(field)
        result(:unknown, "missing_input", { "missing_inputs" => [field] })
      end

      def invalid_config(param)
        result(:unknown, "invalid_rule_config", { "param" => param })
      end

      def section_only_params?(params)
        params.is_a?(Hash) && params.keys == ["section"] && valid_section?(params["section"])
      end

      def label_only_params?(params)
        params.is_a?(Hash) && params.keys == ["label"] && valid_label?(params["label"])
      end

      def checklist_params?(params)
        return false unless params.is_a?(Hash)

        extra = params.keys - ["section"]
        return false unless extra.empty?
        return true unless params.key?("section")

        valid_section?(params["section"])
      end

      def decisions_params?(params)
        return false unless params.is_a?(Hash)
        return false unless params.keys.sort == ["allow_missing", "require_rationale", "section"]

        valid_section?(params["section"]) &&
          boolean?(params["allow_missing"]) &&
          boolean?(params["require_rationale"])
      end

      def boolean?(value)
        value == true || value == false
      end

      def valid_section?(value)
        valid_text?(value, SECTION_MAX_LENGTH)
      end

      def valid_label?(value)
        valid_text?(value, LABEL_MAX_LENGTH)
      end

      def valid_text?(value, max_length)
        value.is_a?(String) &&
          !value.empty? &&
          value.length <= max_length &&
          !CONTROL_CHARS.match?(value)
      end

      EVALUATORS = {
        "builtin/required_section" => lambda { |issue, params, _facts| required_section(issue, params) },
        "builtin/non_empty_section" => lambda { |issue, params, _facts| non_empty_section(issue, params) },
        "builtin/required_label" => lambda { |issue, params, _facts| required_label(issue, params) },
        "builtin/checklist_resolved" => lambda { |issue, params, _facts| checklist_resolved(issue, params) },
        "builtin/decisions_resolved" => lambda { |issue, params, _facts| decisions_resolved(issue, params) }
      }.freeze
    end
  end
end
