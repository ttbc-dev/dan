# frozen_string_literal: true

require_relative "../schema"
require_relative "../schema/canonical_json"
require_relative "../domain/freeze"
require_relative "../domain/results"
require_relative "../policy/condition"
require_relative "contract"
require_relative "builtins"

module Dan
  module Readiness
    # One rule's evaluation evidence. Fields mirror
    # dan.selection-record/v1 $defs/ruleEvaluation exactly so the recorded
    # evidence can be built from it without reinterpretation; config holds
    # the rule's validated parameters, external the validated execution
    # metadata for an externally observed rule (nil in-process).
    RuleOutcome = Data.define(
      :rule_id, :rule_version, :applicability, :result, :reason_code,
      :evidence, :config, :external
    )

    # The readiness report for one issue: the aggregate outcome, every
    # rule's independent evidence and the policy's explicit
    # empty-readiness opt-in (spec sections 6-7).
    Assessment = Data.define(:outcome, :rules, :empty_readiness_opt_in)

    # The mandatory readiness rule engine (technical-spec section 7).
    # Pure and deterministic: it reads no clock, no environment and no
    # files, and never spawns a process. Applicability is evaluated
    # separately from the rule; built-in rules run through an injected
    # evaluator table; custom rules are observed through an injected host
    # using the dan.rule/v1 request/response contract. Every malformed,
    # mis-addressed, missing or exception-raising outcome is UNKNOWN with
    # a reason — never PASS, never an implicit SKIP.
    module Engine
      EMPTY_FACTS = {}.freeze
      EMPTY_CUSTOM_RULES = [].freeze

      RULE_RESULTS = %i[pass fail unknown skip].freeze

      REQUEST_REF = "dan.rule/v1#/$defs/request"
      RESPONSE_REF = "dan.rule/v1#/$defs/response"
      ID_REF = "dan.rule/v1#/$defs/id"
      EVIDENCE_REF = "dan.rule/v1#/$defs/evidence"
      EXTERNAL_REF = "dan.selection-record/v1#/$defs/externalExecution"
      RULE_ENTRY_REF = "dan.config/v1#/$defs/ruleEntry"
      FACTS_REF = "dan.rule/v1#/$defs/boundedJson"
      OUTCOME_CONFIG_REF = "dan.selection-record/v1#/$defs/boundedJson"

      # The condition AST has no byte bound of its own in the schema;
      # bound its canonical size to the system's JSON data bound
      # (boundedJson) so a shared-reference DAG cannot expand schema
      # validation, condition evaluation or the copy without limit.
      CONDITION_MAX_BYTES = 16_384

      REQUEST_DIGEST_PREFIX = "dan.rule-request/v1:"

      # Same width as a real request_id ("req-" + 64 hex) so the byte
      # limit measured on the placeholder equals the emitted request size.
      REQUEST_ID_PLACEHOLDER = "req-" + "0" * 64

      module_function

      # Evaluates every configured readiness rule for one issue and folds
      # the mandatory outcomes into READY/NOT_READY/UNKNOWN. All rules in
      # v0.1 are mandatory.
      def evaluate(
        issue, readiness_policy,
        custom_rules: EMPTY_CUSTOM_RULES, facts: EMPTY_FACTS,
        rule_host: nil, builtin_evaluators: Builtins::EVALUATORS
      )
        outcomes = readiness_policy.rules.map do |entry|
          evaluate_rule(
            issue, entry,
            custom_rules: custom_rules, facts: facts,
            rule_host: rule_host, builtin_evaluators: builtin_evaluators
          )
        end.freeze
        opt_in = readiness_policy.allow_empty == true
        Assessment.new(
          outcome: aggregate(outcomes, allow_empty: opt_in),
          rules: outcomes,
          empty_readiness_opt_in: opt_in
        )
      end

      # Deterministic mandatory-readiness fold (spec sections 6-7): a
      # definite FAIL on an applicable mandatory rule wins NOT_READY;
      # otherwise any UNKNOWN wins UNKNOWN; otherwise all applicable
      # mandatory rules passing yields READY. Zero applicable mandatory
      # rules fold to UNKNOWN unless the policy explicitly opted into an
      # empty readiness policy. Mirrors the frozen
      # dan.selection-record/v1 fold so evidence and aggregate cannot
      # diverge.
      def aggregate(outcomes, allow_empty:)
        contributions = outcomes.filter_map do |outcome|
          if outcome.applicability == :not_applicable
            # SKIP means proved not applicable; any other recorded result
            # on a non-applicable rule is contradictory evidence.
            outcome.result == :skip ? nil : :unknown
          elsif outcome.applicability != :applicable ||
                (outcome.result != :pass && outcome.result != :fail)
            :unknown
          else
            outcome.result
          end
        end
        if contributions.include?(:fail)
          :not_ready
        elsif contributions.empty?
          allow_empty ? :ready : :unknown
        elsif contributions.include?(:unknown)
          :unknown
        else
          :ready
        end
      end

      # Evaluates one configured rule entry: the injected entry is copied
      # into bounded containers first, then applicability, then the rule
      # itself only when it is applicable.
      def evaluate_rule(issue, entry, custom_rules: EMPTY_CUSTOM_RULES, facts: EMPTY_FACTS, rule_host: nil, builtin_evaluators: Builtins::EVALUATORS)
        bound = safe_entry(entry)
        unless bound
          # The malformed fallback still must produce a conforming
          # ruleEvaluation: a rejected type/version is recorded only
          # when it itself satisfies the record's id/version contract.
          return unknown_outcome(
            entry.with(
              type: valid_id?(entry.type) ? entry.type : "unknown",
              version: valid_rule_version?(entry.version) ? entry.version : 1,
              params: EMPTY_FACTS, when: nil
            ),
            "malformed_rule_config"
          )
        end
        entry = bound
        case applicability_for(entry, issue)
        when :not_applicable
          build_outcome(entry, :not_applicable, :skip, "not_applicable", nil, nil)
        when :unknown
          # Applicability Unknown is UNKNOWN, never SKIP and never PASS.
          build_outcome(entry, :unknown, :unknown, "applicability_unknown", nil, nil)
        else
          if entry.type.start_with?("builtin/")
            evaluate_builtin(issue, entry, facts, builtin_evaluators)
          else
            evaluate_custom(issue, entry, custom_rules, facts, rule_host)
          end
        end
      end

      # A caller-injected rule entry is trusted only after satisfying
      # the frozen ruleEntry contract — type pattern, integer version
      # range, bounded params and a schema-valid `when` condition — and
      # being copied into fresh bounded containers. Validation runs on
      # the raw injected structure (the validator is depth- and
      # error-bounded), so a cyclic or over-deep field is rejected here
      # instead of reaching a recursive walk, and the copies keep
      # evaluation and the frozen request from freezing or following
      # caller-owned structure. A conforming entry also guarantees the
      # recorded outcome's rule id/version/config fit ruleEvaluation.
      def safe_entry(entry)
        unless entry.when.nil?
          size = Schema::CanonicalJson.bounded_size(entry.when, CONDITION_MAX_BYTES, Schema::Validator::MAX_DEPTH)
          return nil if size == :too_deep || size > CONDITION_MAX_BYTES
        end
        return nil unless Schema.check_ref(
          RULE_ENTRY_REF,
          {
            "type" => entry.type, "version" => entry.version,
            "params" => entry.params, "when" => entry.when
          }
        ).empty?
        # ruleEntry bounds params' size and property count but leaves
        # values unconstrained; the recorded outcome config must satisfy
        # the tighter boundedJson contract (bounded scalars and
        # containers). Params outside it are malformed config here, for
        # every rule type, instead of producing an outcome whose
        # recorded config cannot validate as ruleEvaluation.
        return nil unless Schema.check_ref(OUTCOME_CONFIG_REF, entry.params).empty?

        entry.with(
          type: copy_value(entry.type),
          version: copy_value(entry.version),
          params: copy_value(entry.params),
          when: entry.when.nil? ? nil : copy_value(entry.when)
        )
      rescue Schema::Error
        nil
      end

      # Applicability is decided separately from the rule outcome: a nil
      # `when` applies to every issue in scope, a definite match is
      # applicable, a definite non-match is proved non-applicability and
      # an undecided predicate is UNKNOWN.
      def applicability_for(entry, issue)
        return :applicable if entry.when.nil?

        case Policy::Condition.evaluate(entry.when, issue)
        when :match then :applicable
        when :no_match then :not_applicable
        else :unknown
        end
      end

      # Builds the dan.rule/v1 request for one custom rule: the normalized
      # issue projection, only the declared auxiliary facts and the
      # validated rule configuration — never credentials or unrelated
      # issues. The request id is a deterministic digest of the same
      # content. Returns nil when the assembled request is not a valid
      # dan.rule/v1 request.
      def build_request(issue, entry, registration, facts)
        limit = registration.limits.max_request_bytes
        budget = limit
        payload_facts = {}
        registration.inputs.each do |name|
          # Each declared input is measured on the raw value before it
          # is copied, against the *remaining* byte budget: the declared
          # bound limits the total traversal and copy cost across all
          # inputs, not each input in isolation. An over-limit measure
          # rejects as request_too_large; an unbounded or unserializable
          # value is a malformed request, matching the copy path.
          size = Schema::CanonicalJson.bounded_size(facts[name], budget, Schema::Validator::MAX_DEPTH)
          return nil if size == :too_deep
          return :too_large if size > budget

          budget -= size
          payload_facts[name] = copy_value(facts[name])
        end
        # Config and the issue projection go through the same
        # measure-then-copy gate as the declared inputs: the declared
        # bound limits the total copy cost of building the request, not
        # only the facts. An over-limit component is rejected before it
        # is duplicated; an over-deep or unserializable one is malformed.
        size = Schema::CanonicalJson.bounded_size(entry.params, budget, Schema::Validator::MAX_DEPTH)
        return nil if size == :too_deep
        return :too_large if size > budget

        budget -= size
        config = copy_value(entry.params)
        rule = { "id" => entry.type, "version" => entry.version }
        projection = issue.to_h
        size = Schema::CanonicalJson.bounded_size(projection, budget, Schema::Validator::MAX_DEPTH)
        return nil if size == :too_deep
        return :too_large if size > budget

        issue_projection = copy_value(projection)
        request = {
          "schema" => "dan.rule/v1",
          "message" => "request",
          "request_id" => REQUEST_ID_PLACEHOLDER,
          "rule" => rule,
          "issue" => issue_projection,
          "facts" => payload_facts,
          "config" => config
        }
        # The declared byte bound is a resource bound: it is measured
        # before the O(size) digest/freeze/validate work so an over-limit
        # request is rejected at bound cost, not after building it. An
        # over-deep assembled request is malformed, matching the
        # per-input measurement.
        size = Schema::CanonicalJson.bounded_size(request, limit, Schema::Validator::MAX_DEPTH)
        return nil if size == :too_deep
        return :too_large if size > limit

        request["request_id"] = request_id(rule, issue_projection, payload_facts, config)
        Domain.deep_freeze(request)
        return nil unless Schema.check_ref(REQUEST_REF, request).empty?

        request
      rescue Schema::Error
        # A value that cannot be canonicalized or bounded (for example a
        # non-JSON injected fact) makes the request unbuildable.
        nil
      end

      def request_id(rule, issue_projection, payload_facts, config)
        digest = Schema::CanonicalJson.digest(
          REQUEST_DIGEST_PREFIX,
          {
            "rule" => rule,
            "issue" => issue_projection,
            "facts" => payload_facts,
            "config" => config
          }
        )
        "req-" + digest
      end

      def evaluate_builtin(issue, entry, facts, builtin_evaluators)
        spec = Dan::Readiness::BUILTIN_RULES[entry.type]
        unless spec && spec["version"] == entry.version
          return unknown_outcome(entry, "unregistered_rule")
        end
        # The registry's param contract is enforced on injected policies
        # exactly as the loader enforces it on configured ones — an
        # evaluator only ever sees contract-conforming params.
        if Dan::Readiness.builtin_param_violation(spec, entry.params)
          return unknown_outcome(entry, "malformed_rule_config")
        end
        evaluator = builtin_evaluators[entry.type]
        unless evaluator
          return unknown_outcome(entry, "rule_unavailable")
        end

        # The evaluator receives the same bounded copy guarantee as the
        # request path: injected facts must satisfy the wire facts
        # contract (boundedJson — bounded canonical size, bounded
        # structure) before a copy runs, so a shared-reference DAG
        # cannot expand past it and a non-Hash facts argument is
        # malformed input rather than a crash.
        return unknown_outcome(entry, "malformed_rule_request") unless Schema.check_ref(FACTS_REF, facts).empty?

        begin
          bound_facts = copy_value(facts)
        rescue Schema::Error
          return unknown_outcome(entry, "malformed_rule_request")
        end
        result =
          begin
            evaluator.call(issue, entry.params, bound_facts)
          rescue StandardError => e
            return unknown_outcome(entry, "rule_exception", exception_evidence(e))
          end
        validate_builtin_result(entry, result)
      end

      def validate_builtin_result(entry, result)
        unless result.is_a?(RuleResult)
          return unknown_outcome(entry, "malformed_rule_result")
        end
        unless RULE_RESULTS.include?(result.result)
          return unknown_outcome(entry, "malformed_rule_result")
        end
        unless valid_id?(result.reason_code)
          return unknown_outcome(entry, "malformed_rule_result")
        end
        unless valid_evidence?(result.evidence)
          return unknown_outcome(entry, "malformed_rule_result")
        end

        build_outcome(
          entry, :applicable, result.result, result.reason_code,
          result.evidence, nil
        )
      end

      def evaluate_custom(issue, entry, custom_rules, facts, rule_host)
        registration = custom_rules.find do |rule|
          rule.id == entry.type && rule.version == entry.version
        end
        unless registration
          return unknown_outcome(entry, "unregistered_rule")
        end

        return unknown_outcome(entry, "malformed_rule_request") unless Schema.check_ref(FACTS_REF, facts).empty?

        missing = registration.inputs.reject do |name|
          facts.key?(name) && !facts[name].nil?
        end
        unless missing.empty?
          return unknown_outcome(entry, "missing_input", missing_input_evidence(missing))
        end

        request = build_request(issue, entry, registration, facts)
        return unknown_outcome(entry, "malformed_rule_request") if request.nil?
        return unknown_outcome(entry, "request_too_large") if request == :too_large
        return unknown_outcome(entry, "rule_host_unavailable") if rule_host.nil?

        observation =
          begin
            rule_host.observe(request)
          rescue StandardError => e
            return unknown_outcome(entry, "rule_exception", exception_evidence(e))
          end
        validate_observation(entry, request, observation, registration.limits)
      end

      # An external observation is trusted only after both halves validate
      # against the frozen contracts and the response addresses exactly
      # the request that was sent.
      def validate_observation(entry, request, observation, limits)
        unless observation.is_a?(Observation)
          return unknown_outcome(entry, "malformed_rule_result")
        end
        response = observation.response
        return unknown_outcome(entry, "rule_observation_missing") if response.nil?
        # The byte bound is measured before full schema validation so an
        # oversized response is rejected at bound cost: bounded_size
        # aborts at the declared limit. An unbounded or unserializable
        # response is a malformed result, matching the validation path.
        begin
          size = Schema::CanonicalJson.bounded_size(response, limits.max_response_bytes, Schema::Validator::MAX_DEPTH)
        rescue Schema::Error
          return unknown_outcome(entry, "malformed_rule_result")
        end
        return unknown_outcome(entry, "malformed_rule_result") if size == :too_deep
        return unknown_outcome(entry, "response_too_large") if size > limits.max_response_bytes
        unless Schema.check_ref(RESPONSE_REF, response).empty?
          return unknown_outcome(entry, "malformed_rule_result")
        end
        unless response["request_id"] == request["request_id"] &&
               response["rule"] == request["rule"]
          return unknown_outcome(entry, "rule_identity_mismatch")
        end
        result_value = Domain::Results.outcome(response["result"])
        unless RULE_RESULTS.include?(result_value)
          return unknown_outcome(entry, "malformed_rule_result")
        end

        # Host-supplied external metadata gets the same bound-cost gate
        # as the response: the byte/depth bound is measured before the
        # echo comparison and full schema validation, so the echo and
        # validation only ever run on a bound-checked structure. The
        # external embeds the response
        # for the selection record — the same echo contract as
        # request_id/rule above — so external["response"] must equal the
        # validated response. That makes the bound exact: the declared
        # limit on top of the already-measured response size, with
        # response bytes not charged against the limit twice. A
        # mismatched, unserializable or over-deep value is malformed
        # metadata; an over-limit one is too large.
        external = observation.external
        unless external.nil?
          return unknown_outcome(entry, "malformed_rule_metadata") unless external.is_a?(Hash)
          begin
            external_size = Schema::CanonicalJson.bounded_size(external, limits.max_response_bytes + size, Schema::Validator::MAX_DEPTH)
          rescue Schema::Error
            return unknown_outcome(entry, "malformed_rule_metadata")
          end
          return unknown_outcome(entry, "malformed_rule_metadata") if external_size == :too_deep
          return unknown_outcome(entry, "metadata_too_large") if external_size > limits.max_response_bytes + size
          return unknown_outcome(entry, "malformed_rule_metadata") unless external["response"].eql?(response)
          return unknown_outcome(entry, "malformed_rule_metadata") unless Schema.check_ref(EXTERNAL_REF, external).empty?
        end

        build_outcome(
          entry, :applicable, result_value, response["reason_code"],
          response["evidence"], external.nil? ? nil : Domain.deep_freeze(copy_value(external))
        )
      end

      def build_outcome(entry, applicability, result, reason_code, evidence, external)
        RuleOutcome.new(
          rule_id: copy_value(entry.type),
          rule_version: entry.version,
          applicability: applicability,
          result: result,
          reason_code: reason_code && copy_value(reason_code),
          evidence: evidence && Domain.deep_freeze(copy_value(evidence)),
          config: copy_value(entry.params),
          external: external
        )
      end

      # Evidence attached to an UNKNOWN outcome is itself bounded: an
      # evidence shape that would not fit dan.rule/v1#/$defs/evidence is
      # dropped rather than carried into the record. The outcome is
      # already UNKNOWN, so dropping it can never promote a result.
      def unknown_outcome(entry, reason_code, evidence = nil)
        evidence = nil unless valid_evidence?(evidence)
        build_outcome(entry, :applicable, :unknown, reason_code, evidence, nil)
      end

      # Missing declared inputs as bounded evidence: the listed names
      # are capped at 16 AND the evidence hash itself must fit the
      # schema's 4096-byte bound — names may each approach the 512-byte
      # id bound, so names are dropped until it validates rather than
      # losing the diagnostic wholesale to valid_evidence?.
      def missing_input_evidence(missing)
        listed = missing.first(16)
        loop do
          evidence = { "missing_inputs" => listed, "missing_input_total" => missing.length }
          return evidence if listed.empty? || valid_evidence?(evidence)

          listed = listed[0...-1]
        end
      end

      def valid_id?(value)
        value.is_a?(String) && Schema.check_ref(ID_REF, value).empty?
      end

      # dan.config/v1 ruleEntry and dan.selection-record/v1
      # ruleEvaluation share the same version bound.
      def valid_rule_version?(value)
        value.is_a?(Integer) && value >= 1 && value <= 4_294_967_295
      end

      def valid_evidence?(value)
        value.nil? || Schema.check_ref(EVIDENCE_REF, value).empty?
      end

      def exception_evidence(error)
        { "exception" => error.class.name }
      end

      # Copies injected data into fresh, frozen containers so evaluating
      # an issue never freezes or mutates caller-owned values. The walk
      # is bounded like every other structural traversal in the system:
      # nesting past the validator's data bound or a cyclic reference
      # raises Schema::Error instead of recursing without limit, so an
      # injected structure can never escape evaluation as a stack fault.
      # A shared acyclic reference is not a cycle — only containers on
      # the current copy path are tracked.
      def copy_value(node, depth = 0, active = {})
        case node
        when Hash, Array
          if depth > Schema::Validator::MAX_DEPTH
            raise Schema::Error.new(
              Schema::Violation.new(
                path: ["$"], code: "exceeds maximum nesting depth",
                detail: Schema::Validator::MAX_DEPTH
              )
            )
          end
          id = node.object_id
          if active[id]
            raise Schema::Error.new(
              Schema::Violation.new(
                path: ["$"], code: "cyclic value cannot be copied", detail: nil
              )
            )
          end
          active[id] = true
          begin
            if node.is_a?(Hash)
              node.each_with_object({}) do |(key, value), copy|
                copy[copy_value(key, depth + 1, active)] = copy_value(value, depth + 1, active)
              end.freeze
            else
              node.map { |value| copy_value(value, depth + 1, active) }.freeze
            end
          ensure
            active.delete(id)
          end
        when String
          node.dup.freeze
        else
          node
        end
      end
    end
  end
end
