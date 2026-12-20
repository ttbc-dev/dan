# frozen_string_literal: true

require_relative "../domain/loader"

module Dan
  module Policy
    # The structural predicate AST (dan.config/v1 $defs/condition): all /
    # any / not plus exact label, milestone and scoped-identity leaf
    # comparisons. Evaluation is Kleene three-valued — :match, :no_match,
    # :unknown — where unknown inputs propagate :unknown over sibling
    # branches but never outrank a definite result, and a leaf never
    # matches by default. Conditions are data: no code evaluation, no
    # reflection, no dynamic lookup.
    module Condition
      OUTCOMES = %i[match no_match unknown].freeze

      module_function

      # node is a schema-validated (deep-frozen) condition hash; issue is
      # a Domain::Issue.
      def evaluate(node, issue)
        if node.key?("all")
          fold(node["all"], issue, :no_match, :match)
        elsif node.key?("any")
          fold(node["any"], issue, :match, :no_match)
        elsif node.key?("not")
          invert(evaluate(node["not"], issue))
        elsif node.key?("label")
          match_label(node["label"], issue)
        elsif node.key?("milestone")
          issue.milestone == node["milestone"] ? :match : :no_match
        elsif node.key?("issue")
          Domain::Loader.decode_identity(node["issue"]) == issue.identity ? :match : :no_match
        else
          :unknown
        end
      end

      # Kleene fold: short-circuit on the decisive outcome, otherwise
      # :unknown wins over the neutral default.
      def fold(children, issue, decisive, fallback)
        unknown = false
        children.each do |child|
          outcome = evaluate(child, issue)
          return decisive if outcome == decisive

          unknown = true if outcome == :unknown
        end
        unknown ? :unknown : fallback
      end

      def invert(outcome)
        case outcome
        when :match then :no_match
        when :no_match then :match
        else :unknown
        end
      end

      # labels is a required-but-nullable fact: nil means unobserved and
      # yields :unknown, while [] is observed-empty and yields :no_match.
      def match_label(wanted, issue)
        labels = issue.labels
        return :unknown if labels.nil?

        labels.include?(wanted) ? :match : :no_match
      end
    end
  end
end
