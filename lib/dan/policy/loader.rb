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
        strategies.each_with_index do |strategy, i|
          next unless strategy.section

          origin = "markdown_section:" + strategy.section
          next if Schema.check_ref("dan.snapshot/v1#/$defs/id", origin).empty?

          raise Schema::Error.new(
            Schema::Violation.new(
              path: ["repository_policy", "dependencies", "strategies", i, "section"],
              code: "markdown_section origin exceeds the snapshot id bound",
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
          check_condition!(rule, path)
          check_recorded_params!(rule, path)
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
          check_condition!(rule, path)
          check_recorded_params!(rule, path)
        end
      end

      # The condition AST has no byte bound of its own in the config
      # schema; the engine bounds it at CONDITION_MAX_BYTES. A `when`
      # past that bound is a schema-valid document that deterministically
      # evaluates to UNKNOWN/malformed_rule_config on every issue — an
      # invalid configuration, rejected here like the params bound. The
      # engine keeps the same check for injected policies that never
      # pass through this loader.
      def check_condition!(rule, path)
        return if rule.when.nil?

        size = Schema::CanonicalJson.bounded_size(
          rule.when,
          Dan::Readiness::Engine::CONDITION_MAX_BYTES,
          Schema::Validator::MAX_DEPTH
        )
        return if size.is_a?(Integer) && size <= Dan::Readiness::Engine::CONDITION_MAX_BYTES

        raise Schema::Error.new(
          Schema::Violation.new(
            path: path + ["when"],
            code: "rule when exceeds the engine condition bound",
            detail: size
          )
        )
      end

      # ruleEntry bounds params' size and property count only; the
      # recorded outcome config must satisfy the tighter boundedJson
      # contract (bounded scalars and containers). A params value legal
      # here but illegal there would load and then deterministically
      # evaluate to UNKNOWN/malformed_rule_config on every issue — an
      # invalid configuration, so it is rejected like every other
      # semantic param violation. The engine keeps the same check for
      # injected policies that never pass through this loader.
      def check_recorded_params!(rule, path)
        violations = Schema.check_ref(Dan::Readiness::Engine::OUTCOME_CONFIG_REF, rule.params)
        return if violations.empty?

        raise Schema::Error.new(
          Schema::Violation.new(
            path: path + ["params"],
            code: "rule params exceed the recorded config bound",
            detail: violations.map(&:code)
          )
        )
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

      # The contract itself lives beside the registry so the engine
      # enforces the same rule on injected policies; this adapter only
      # turns the first violation into a Schema::Error.
      def check_params!(rule, spec, path)
        violation = Dan::Readiness.builtin_param_violation(spec, rule.params)
        if violation
          raise Schema::Error.new(
            Schema::Violation.new(path: path, code: violation[0], detail: violation[1])
          )
        end
        check_param_values!(rule, spec, path)
      end

      # Built-in rule string params reuse the shared text grammars: a
      # section name must be a single control-free line and a label must
      # match the snapshot label grammar. Fail closed at configuration
      # load rather than treating a malformed param as a rule UNKNOWN.
      PARAM_REFS = {
        "section" => "dan.config/v1#/$defs/sectionName",
        "label" => "dan.snapshot/v1#/$defs/label"
      }.freeze

      def check_param_values!(rule, spec, path)
        allowed = spec["required"].merge(spec["optional"])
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
    end
  end
end
