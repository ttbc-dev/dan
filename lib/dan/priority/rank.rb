# frozen_string_literal: true

require_relative "../domain/identity"
require_relative "../policy/condition"
require_relative "../policy/config"

module Dan
  module Priority
    # One candidate's priority evidence, mirroring the frozen
    # dan.selection-record/v1 priority shape: tier, the first matching
    # rule index (nil for the default tier) and the predicate_unknown
    # diagnostic. rule_index is never set together with predicate_unknown.
    Evaluation = Data.define(:identity, :tier, :rule_index, :predicate_unknown)

    # A top-level invocation failure (spec section 6): the ranking is not
    # reliable. reason_code is one of the frozen reason constants; either
    # rule_index or identity carries the detail.
    Failure = Data.define(:reason_code, :rule_index, :identity)

    # The ranking result: evaluations in canonical identity order,
    # ordered in rank order, selected as the bounded prefix of ordered,
    # and failure when the invocation must fail (ordered/selected empty).
    Ranking = Data.define(:evaluations, :ordered, :selected, :failure)

    REASON_MANDATORY_PREDICATE_UNKNOWN = "mandatory_predicate_unknown"
    REASON_MISSING_SORT_FACT = "missing_sort_fact"

    # Frozen sort grammar (docs/priority-ranking-v1.md): absent order_by
    # means created_at ascending; scoped identity ascending is always the
    # final tiebreaker.
    DEFAULT_ORDER = Policy::OrderBy.new(field: :created_at, direction: :asc).freeze

    # dan.snapshot/v1 dateTime: UTC Z with an optional 1-9 digit fraction.
    # Fractional seconds compare chronologically by padding the fraction
    # to 9 digits — never lexicographically across a missing fraction.
    TIMESTAMP = /\A([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]{1,9}))?Z\z/
    private_constant :TIMESTAMP

    EMPTY_LIST = [].freeze
    private_constant :EMPTY_LIST

    MAX_CANDIDATES_MIN = 1
    MAX_CANDIDATES_MAX = 32
    private_constant :MAX_CANDIDATES_MIN, :MAX_CANDIDATES_MAX

    module_function

    # Ranks the selectable candidates (spec sections 6, 9). `issues` is
    # exactly the set that passed the gates: priority never evaluates or
    # bypasses a gate, and a pre-eliminated issue is not an input (so it
    # never needs sort facts). Pure and deterministic: no clock, no
    # iteration-order fallback, no mutation or freezing of inputs.
    def rank(issues:, max_candidates:, policy: nil)
      unless max_candidates.is_a?(Integer) &&
             max_candidates >= MAX_CANDIDATES_MIN && max_candidates <= MAX_CANDIDATES_MAX
        raise ArgumentError, "max_candidates must be an Integer in 1..32"
      end
      unless policy.nil? || policy.is_a?(Policy::PriorityPolicy)
        raise ArgumentError, "policy must be a PriorityPolicy or nil"
      end

      order_by = resolve_order_by(policy)
      rules = policy ? policy.rules : EMPTY_LIST

      sorted = issues.sort_by { |issue| identity_key(issue.identity) }
      evaluations = []
      failures = []
      sorted.each do |issue|
        evaluation, failure = evaluate_issue(issue, rules)
        evaluations << evaluation
        failures << failure if failure
      end

      unless failures.empty?
        return Ranking.new(
          evaluations: evaluations.freeze,
          ordered: EMPTY_LIST,
          selected: EMPTY_LIST,
          failure: failures.min_by { |failure| failure_sort_key(failure) }
        )
      end

      created_keys = {}
      if order_by.field == :created_at
        sorted.each do |issue|
          key = timestamp_key(issue.created_at)
          if key.nil?
            failures << Failure.new(
              reason_code: REASON_MISSING_SORT_FACT,
              rule_index: nil,
              identity: issue.identity
            )
          else
            created_keys[issue.identity] = key
          end
        end
        unless failures.empty?
          return Ranking.new(
            evaluations: evaluations.freeze,
            ordered: EMPTY_LIST,
            selected: EMPTY_LIST,
            failure: failures.min_by { |failure| failure_sort_key(failure) }
          )
        end
      end

      ordered = evaluations.sort do |left, right|
        compare_evaluations(left, right, order_by, created_keys)
      end.freeze
      Ranking.new(
        evaluations: evaluations.freeze,
        ordered: ordered,
        selected: ordered.first(max_candidates).freeze,
        failure: nil
      )
    end

    # Evaluates the ordered rules for one candidate: first definite match
    # wins. UNKNOWN never matches; an UNKNOWN before the decisive match
    # makes the attribution unreliable, so the candidate takes the
    # default tier with predicate_unknown true (record-compatible: no
    # rule_index). An UNKNOWN on a mandatory rule fails the invocation.
    def evaluate_issue(issue, rules)
      unknown_before = false
      rules.each_with_index do |rule, index|
        case Policy::Condition.evaluate(rule.when, issue)
        when :match
          return [
            Evaluation.new(
              identity: issue.identity,
              tier: unknown_before ? rules.length : index,
              rule_index: unknown_before ? nil : index,
              predicate_unknown: unknown_before
            ),
            nil
          ]
        when :unknown
          if rule.mandatory == true
            return [
              Evaluation.new(
                identity: issue.identity, tier: rules.length,
                rule_index: nil, predicate_unknown: true
              ),
              Failure.new(
                reason_code: REASON_MANDATORY_PREDICATE_UNKNOWN,
                rule_index: index, identity: issue.identity
              )
            ]
          end
          unknown_before = true
        when :no_match
          nil
        else
          # Policy::Condition is closed over :match/:no_match/:unknown;
          # any other outcome is a contract violation, never a no-match.
          raise ArgumentError, "unexpected condition outcome"
        end
      end
      [
        Evaluation.new(
          identity: issue.identity, tier: rules.length,
          rule_index: nil, predicate_unknown: unknown_before
        ),
        nil
      ]
    end

    def resolve_order_by(policy)
      order = policy && policy.order_by
      return DEFAULT_ORDER if order.nil?

      unless order.field == :created_at || order.field == :identity
        raise ArgumentError, "unknown order_by field"
      end
      unless order.direction == :asc || order.direction == :desc
        raise ArgumentError, "unknown order_by direction"
      end

      order
    end

    # Missing or malformed created_at is a data error, never an
    # identity-ordering fallback (spec section 6).
    def timestamp_key(value)
      return nil unless value.is_a?(String)

      matched = TIMESTAMP.match(value)
      return nil if matched.nil?

      fraction = matched[2] || ""
      [matched[1], fraction + ("0" * (9 - fraction.length))]
    end

    def compare_evaluations(left, right, order_by, created_keys)
      cmp = left.tier <=> right.tier
      return cmp unless cmp.zero?

      cmp = compare_order_field(left, right, order_by, created_keys)
      cmp = -cmp if order_by.direction == :desc
      return cmp unless cmp.zero?

      compare_keys(identity_key(left.identity), identity_key(right.identity))
    end

    def compare_order_field(left, right, order_by, created_keys)
      if order_by.field == :identity
        compare_keys(identity_key(left.identity), identity_key(right.identity))
      else
        compare_keys(created_keys.fetch(left.identity), created_keys.fetch(right.identity))
      end
    end

    def compare_keys(left, right)
      cmp = left <=> right
      return 0 if cmp.nil?

      cmp < 0 ? -1 : (cmp > 0 ? 1 : 0)
    end

    # Canonical scoped identity key: UTF-8 byte comparison of host,
    # repository and issue id.
    def identity_key(identity)
      [identity.repository.host, identity.repository.repository, identity.issue]
    end

    def failure_sort_key(failure)
      [
        failure.reason_code,
        failure.rule_index || -1,
        failure.identity ? identity_key(failure.identity) : EMPTY_LIST
      ]
    end
  end
end
