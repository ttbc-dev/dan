# frozen_string_literal: true

require_relative "../schema"
require_relative "../domain/freeze"
require_relative "../domain/loader"
require_relative "../readiness"
require_relative "config"

module Dan
  module Policy
    # Decodes a schema-valid dan.config/v1 document into immutable policy
    # values. Schema validation runs first; this layer adds the semantic
    # checks the schema cannot express: rule identity/version against the
    # registries, per-rule parameter contracts, registration references,
    # the empty-readiness opt-in and ambiguous duplicates. Every failure
    # raises Schema::Error carrying Violations — an invalid configuration
    # produces no candidates.
    module Loader
      module_function

      def config(data)
        Schema.assert_valid!("dan.config/v1", data)
        data = Domain.deep_freeze(data)

        repository = decode_repository_policy(data["repository_policy"])
        profiles = {}
        data["selection_profiles"].each do |name, entry|
          profiles[name] = Profile.new(
            name: name,
            filter: entry["filter"],
            priority: entry["priority"] && decode_priority(entry["priority"])
          )
        end

        check_readiness_rules!(repository.readiness.rules, repository.custom_rules)

        Config.new(repository_policy: repository, selection_profiles: profiles.freeze)
      end

      def decode_repository_policy(entry)
        RepositoryPolicy.new(
          exclusions: decode_exclusions(entry["exclusions"]),
          readiness: decode_readiness(entry["readiness"]),
          dependencies: decode_dependencies(entry["dependencies"]),
          availability: decode_availability(entry["availability"]),
          custom_rules: decode_custom_rules(entry["custom_rules"]),
          origins: %w[exclusions readiness dependencies availability custom_rules]
            .map { |f| [f, entry.key?(f) ? :repository_policy : :default] }
            .to_h.freeze
        )
      end

      def decode_exclusions(entry)
        entry ||= {}
        Exclusions.new(
          labels: (entry["labels"] || []).freeze,
          issues: (entry["issues"] || []).map { |e| decode_identity(e) }.freeze
        )
      end

      def decode_readiness(entry)
        rules = entry["rules"].map do |r|
          RuleEntry.new(
            type: r["type"],
            version: r["version"],
            params: r["params"],
            when: r["when"]
          )
        end.freeze
        if rules.empty? && entry["allow_empty"] != true
          raise Schema::Error.new(
            Schema::Violation.new(
              path: ["repository_policy", "readiness"],
              code: "empty readiness rules require explicit allow_empty",
              detail: nil
            )
          )
        end
        ReadinessPolicy.new(rules: rules, allow_empty: entry["allow_empty"])
      end

      def decode_dependencies(entry)
        entry ||= {}
        strategies = (entry["strategies"] || []).map do |s|
          DependencyStrategy.new(
            type: s["type"] == "github_native" ? :github_native : :markdown_section,
            section: s["section"],
            absent: s["absent"]&.to_sym
          )
        end.freeze
        sections = strategies.filter_map(&:section)
        if sections.uniq.length != sections.length
          raise Schema::Error.new(
            Schema::Violation.new(
              path: ["repository_policy", "dependencies", "strategies"],
              code: "duplicate markdown_section strategy sections",
              detail: nil
            )
          )
        end
        DependencyPolicy.new(
          strategies: strategies,
          completed_state_reasons: (entry["completed_state_reasons"] || ["completed"]).freeze
        )
      end

      def decode_availability(entry)
        entry ||= {}
        AvailabilityPolicy.new(
          selectable_states: (entry["selectable_states"] || ["open"]).map(&:to_sym).freeze
        )
      end

      def decode_custom_rules(entries)
        rules = (entries || []).map do |e|
          limits = e["limits"]
          CustomRule.new(
            id: e["id"],
            version: e["version"],
            argv: e["argv"].freeze,
            env_allowlist: e["env_allowlist"].freeze,
            inputs: e["inputs"].freeze,
            limits: RuleLimits.new(
              max_request_bytes: limits["max_request_bytes"],
              max_response_bytes: limits["max_response_bytes"],
              max_wall_ms: limits["max_wall_ms"],
              max_stderr_bytes: limits["max_stderr_bytes"]
            )
          )
        end.freeze
        seen = {}
        rules.each_with_index do |rule, i|
          key = [rule.id, rule.version]
          if seen[key]
            raise Schema::Error.new(
              Schema::Violation.new(
                path: ["repository_policy", "custom_rules", i],
                code: "duplicate custom rule registration",
                detail: key
              )
            )
          end
          seen[key] = true
        end
        rules
      end

      # Decodes a priority object — shared by profile decoding and
      # invocation-priority decoding; already-decoded values pass through.
      def decode_priority(entry)
        return entry if entry.is_a?(PriorityPolicy)

        rules = (entry["rules"] || []).map do |r|
          PriorityRule.new(when: r["when"], mandatory: r["mandatory"] == true)
        end.freeze
        order = entry["order_by"]
        order_by = order && OrderBy.new(
          field: order["field"].to_sym,
          direction: order["direction"].to_sym
        )
        PriorityPolicy.new(rules: rules, order_by: order_by)
      end

      def decode_identity(entry)
        Domain::Loader.decode_identity(entry)
      end

      def check_readiness_rules!(rules, custom_rules)
        registrations = {}
        custom_rules.each { |r| registrations[[r.id, r.version]] = true }

        rules.each_with_index do |rule, i|
          path = ["repository_policy", "readiness", "rules", i]
          if rule.type.start_with?("builtin/")
            check_builtin!(rule, path)
          else
            unless registrations[[rule.type, rule.version]]
              raise Schema::Error.new(
                Schema::Violation.new(
                  path: path,
                  code: "rule references an unregistered custom rule",
                  detail: [rule.type, rule.version]
                )
              )
            end
          end
        end
      end

      def check_builtin!(rule, path)
        spec = Dan::Readiness::BUILTIN_RULES[rule.type]
        unless spec
          raise Schema::Error.new(
            Schema::Violation.new(path: path, code: "unknown builtin rule", detail: rule.type)
          )
        end
        if rule.version != spec["version"]
          raise Schema::Error.new(
            Schema::Violation.new(
              path: path, code: "unregistered rule version",
              detail: [rule.type, rule.version, spec["version"]]
            )
          )
        end
        check_params!(rule, spec, path)
      end

      def check_params!(rule, spec, path)
        allowed = spec["required"].merge(spec["optional"])
        spec["required"].each do |key, kind|
          unless rule.params.key?(key)
            raise Schema::Error.new(
              Schema::Violation.new(path: path, code: "missing required rule param", detail: key)
            )
          end
          unless param_kind?(rule.params[key], kind)
            raise Schema::Error.new(
              Schema::Violation.new(path: path, code: "rule param has wrong type", detail: [key, kind])
            )
          end
        end
        rule.params.each_key do |key|
          unless allowed.key?(key)
            raise Schema::Error.new(
              Schema::Violation.new(path: path, code: "unknown rule param", detail: key)
            )
          end
        end
        spec["optional"].each do |key, kind|
          if rule.params.key?(key) && !param_kind?(rule.params[key], kind)
            raise Schema::Error.new(
              Schema::Violation.new(path: path, code: "rule param has wrong type", detail: [key, kind])
            )
          end
        end
        check_param_values!(rule, allowed, path)
      end

      # Built-in rule string params reuse the shared text grammars: a
      # section name must be a single control-free line and a label must
      # match the snapshot label grammar. Fail closed at configuration
      # load rather than treating a malformed param as a rule UNKNOWN.
      PARAM_REFS = {
        "section" => "dan.config/v1#/$defs/sectionName",
        "label" => "dan.snapshot/v1#/$defs/label"
      }.freeze

      def check_param_values!(rule, allowed, path)
        allowed.each do |key, kind|
          next unless kind == "string" && rule.params.key?(key)

          ref = PARAM_REFS[key]
          next unless ref

          violations = Schema.check_ref(ref, rule.params[key])
          next if violations.empty?

          raise Schema::Error.new(
            Schema::Violation.new(
              path: path + ["params", key],
              code: "rule param violates constraint",
              detail: [key, violations.first.code]
            )
          )
        end
      end

      def param_kind?(value, kind)
        case kind
        when "string" then value.is_a?(String)
        when "boolean" then value == true || value == false
        when "integer" then value.is_a?(Integer)
        else false
        end
      end
    end
  end
end
