# frozen_string_literal: true

require_relative "policy/condition"
require_relative "readiness/engine"

module Dan
  # Eligibility gate: standing exclusions plus the effective Filter
  # (technical-spec sections 5-6). Pure, deterministic, read-only.
  #
  # Standing exclusions are non-overridable repository policy: no profile
  # or invocation Filter can widen past them. The Filter restricts
  # candidate selection only, and its unknown predicates propagate
  # Unknown. Both checks are evaluated independently and every reason is
  # retained, including for issues that are rejected.
  module Eligibility
    # Scope outcome plus ordered reason codes (result is :eligible,
    # :ineligible or :unknown).
    Result = Data.define(:result, :reasons)

    # Both gates for one issue. Readiness evidence is always produced,
    # even when eligibility already rejected the issue, so no stage
    # evidence is dropped by an earlier gate (spec section 6).
    Assessment = Data.define(:scope, :readiness)

    REASON_EXCLUSION_LABEL = "standing_exclusion_label"
    REASON_EXCLUSION_ISSUE = "standing_exclusion_issue"
    REASON_LABELS_UNOBSERVED = "exclusion_labels_unobserved"
    REASON_FILTER_NO_MATCH = "filter_no_match"
    REASON_FILTER_UNKNOWN = "filter_unknown"

    module_function

    # Evaluates standing exclusions and the effective Filter. A definite
    # ineligibility (an excluded label or identity, or a filter
    # non-match) outranks an unknown check; an unknown check alone yields
    # UNKNOWN; otherwise the issue is ELIGIBLE.
    def evaluate(issue, policy)
      reasons = []
      definite = false
      unknown = false

      exclusions = policy.repository_policy.exclusions
      labels = issue.labels
      unless exclusions.labels.empty?
        if labels.nil?
          # Unobserved labels cannot prove the issue is not excluded.
          reasons << REASON_LABELS_UNOBSERVED
          unknown = true
        elsif !(labels & exclusions.labels).empty?
          reasons << REASON_EXCLUSION_LABEL
          definite = true
        end
      end
      if exclusions.issues.include?(issue.identity)
        reasons << REASON_EXCLUSION_ISSUE
        definite = true
      end

      filter = policy.filter
      if filter
        case Policy::Condition.evaluate(filter, issue)
        when :match
          nil
        when :no_match
          reasons << REASON_FILTER_NO_MATCH
          definite = true
        else
          reasons << REASON_FILTER_UNKNOWN
          unknown = true
        end
      end

      result =
        if definite
          :ineligible
        elsif unknown
          :unknown
        else
          :eligible
        end
      Result.new(result: result, reasons: reasons.uniq.freeze)
    end

    # Evaluates eligibility and readiness for one issue, keeping both
    # stages' independent evidence.
    def assess(
      issue, policy, facts: Readiness::Engine::EMPTY_FACTS,
      rule_host: nil, builtin_evaluators: Readiness::Builtins::EVALUATORS
    )
      scope = evaluate(issue, policy)
      readiness = Readiness::Engine.evaluate(
        issue, policy.repository_policy.readiness,
        custom_rules: policy.repository_policy.custom_rules,
        facts: facts, rule_host: rule_host,
        builtin_evaluators: builtin_evaluators
      )
      Assessment.new(scope: scope, readiness: readiness)
    end
  end
end
