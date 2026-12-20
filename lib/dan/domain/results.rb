# frozen_string_literal: true

module Dan
  module Domain
    # Frozen result algebras (technical-spec sections 6, 7, 9). Domain
    # values hold lowercase Symbols; the wire values are the uppercase
    # outcome names. An unrecognized value is rejected at the boundary,
    # never reinterpreted — failed or unknown conditions never promote.
    module Results
      RULE = %i[pass fail unknown skip].freeze
      APPLICABILITY = %i[applicable not_applicable unknown].freeze
      READINESS = %i[ready not_ready unknown].freeze
      SCOPE = %i[eligible ineligible unknown].freeze
      DEPENDENCY = %i[resolved blocked unknown].freeze
      AVAILABILITY = %i[available blocked unknown].freeze
      COVERAGE = %i[complete incomplete unknown].freeze
      ISSUE_STATE = %i[open closed].freeze
      POLICY_ORIGIN = %i[repository_policy profile invocation default].freeze

      # Uppercase wire spellings for the result algebras; domain values
      # keep lowercase Symbols. Explicit maps because core may not cast
      # through to_s/interpolation.
      UPPER_WIRE = {
        pass: "PASS", fail: "FAIL", unknown: "UNKNOWN", skip: "SKIP",
        applicable: "APPLICABLE", not_applicable: "NOT_APPLICABLE",
        ready: "READY", not_ready: "NOT_READY",
        eligible: "ELIGIBLE", ineligible: "INELIGIBLE",
        resolved: "RESOLVED", blocked: "BLOCKED",
        available: "AVAILABLE"
      }.freeze

      # Lowercase wire spellings for coverage aspects, issue state and
      # policy field origins.
      LOWER_WIRE = {
        complete: "complete", incomplete: "incomplete", unknown: "unknown",
        open: "open", closed: "closed",
        repository_policy: "repository_policy", profile: "profile",
        invocation: "invocation", default: "default"
      }.freeze

      module_function

      # Wire "PASS" -> :pass, "NOT_APPLICABLE" -> :not_applicable.
      def outcome(value)
        value.downcase.to_sym
      end

      # :not_applicable -> "NOT_APPLICABLE".
      def wire(symbol)
        UPPER_WIRE.fetch(symbol)
      end

      # :repository_policy -> "repository_policy".
      def lower(symbol)
        LOWER_WIRE.fetch(symbol)
      end
    end
  end
end
