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

      REQUEST_DIGEST_PREFIX = "dan.rule-request/v1:"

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

      # Evaluates one configured rule entry: applicability first, then the
      # rule itself only when it is applicable.
      def evaluate_rule(issue, entry, custom_rules: EMPTY_CUSTOM_RULES, facts: EMPTY_FACTS, rule_host: nil, builtin_evaluators: Builtins::EVALUATORS)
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
        payload_facts = {}
        registration.inputs.each do |name|
          payload_facts[name] = copy_value(facts[name])
        end
        config = copy_value(entry.params)
        rule = { "id" => entry.type, "version" => entry.version }
        request = {
          "schema" => "dan.rule/v1",
          "message" => "request",
          "request_id" => request_id(rule, issue, payload_facts, config),
          "rule" => rule,
          "issue" => copy_value(issue.to_h),
          "facts" => payload_facts,
          "config" => config
        }
        Domain.deep_freeze(request)
        return nil unless Schema.check_ref(REQUEST_REF, request).empty?

        request
      rescue Schema::Error
        # A value that cannot be canonicalized or bounded (for example a
        # non-JSON injected fact) makes the request unbuildable.
        nil
      end

      def request_id(rule, issue, payload_facts, config)
        digest = Schema::CanonicalJson.digest(
          REQUEST_DIGEST_PREFIX,
          {
            "rule" => rule,
            "issue" => [
              issue.identity.repository.host,
              issue.identity.repository.repository,
              issue.identity.issue
            ],
            "revision" => issue.revision,
            "content_digest" => issue.content_digest,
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
        evaluator = builtin_evaluators[entry.type]
        unless evaluator
          return unknown_outcome(entry, "rule_unavailable")
        end

        result =
          begin
            evaluator.call(issue, entry.params, facts)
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

        missing = registration.inputs.reject do |name|
          facts.key?(name) && !facts[name].nil?
        end
        unless missing.empty?
          return unknown_outcome(entry, "missing_input", missing_input_evidence(missing))
        end

        request = build_request(issue, entry, registration, facts)
        return unknown_outcome(entry, "malformed_rule_request") if request.nil?
        return unknown_outcome(entry, "rule_host_unavailable") if rule_host.nil?

        observation =
          begin
            rule_host.observe(request)
          rescue StandardError => e
            return unknown_outcome(entry, "rule_exception", exception_evidence(e))
          end
        validate_observation(entry, request, observation)
      end

      # An external observation is trusted only after both halves validate
      # against the frozen contracts and the response addresses exactly
      # the request that was sent.
      def validate_observation(entry, request, observation)
        unless observation.is_a?(Observation)
          return unknown_outcome(entry, "malformed_rule_result")
        end
        response = observation.response
        return unknown_outcome(entry, "rule_observation_missing") if response.nil?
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

        external = observation.external
        unless external.nil? || Schema.check_ref(EXTERNAL_REF, external).empty?
          return unknown_outcome(entry, "malformed_rule_metadata")
        end

        build_outcome(
          entry, :applicable, result_value, response["reason_code"],
          response["evidence"], external && Domain.deep_freeze(copy_value(external))
        )
      end

      def build_outcome(entry, applicability, result, reason_code, evidence, external)
        RuleOutcome.new(
          rule_id: entry.type,
          rule_version: entry.version,
          applicability: applicability,
          result: result,
          reason_code: reason_code && copy_value(reason_code),
          evidence: evidence && Domain.deep_freeze(copy_value(evidence)),
          config: entry.params,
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

      # Missing declared inputs as bounded evidence: the evidence array
      # bound (16) is smaller than the registration input bound (32), so
      # the listed names are capped and the total is recorded separately.
      def missing_input_evidence(missing)
        { "missing_inputs" => missing.first(16), "missing_input_total" => missing.length }
      end

      def valid_id?(value)
        value.is_a?(String) && Schema.check_ref(ID_REF, value).empty?
      end

      def valid_evidence?(value)
        value.nil? || Schema.check_ref(EVIDENCE_REF, value).empty?
      end

      def exception_evidence(error)
        { "exception" => error.class.name }
      end

      # Copies injected data into fresh, frozen containers so evaluating
      # an issue never freezes or mutates caller-owned values.
      def copy_value(node)
        case node
        when Hash
          node.each_with_object({}) do |(key, value), copy|
            copy[copy_value(key)] = copy_value(value)
          end.freeze
        when Array
          node.map { |value| copy_value(value) }.freeze
        when String
          node.dup.freeze
        else
          node
        end
      end
    end
  end
end
