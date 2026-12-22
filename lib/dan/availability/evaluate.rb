# frozen_string_literal: true

require_relative "../domain/issue"
require_relative "../domain/identity"
require_relative "../domain/snapshot"
require_relative "../policy/config"

module Dan
  module Availability
    # One issue's availability outcome plus ordered reason codes, mirroring
    # the frozen dan.selection-record/v1 availability stage. result is
    # :available, :blocked or :unknown.
    Assessment = Data.define(:result, :reasons)

    # Caller-exclusion match evidence: whether any exclusion matched the
    # issue's scoped identity and whether any matched by non-null display
    # number within the same scoped repository. Single source of truth for
    # exclusion matching (the selection pipeline uses the same helper to
    # compute the record fold's excluded flag).
    Match = Data.define(:by_identity, :by_number) do
      def excluded?
        by_identity || by_number
      end
    end

    # Frozen reason vocabulary (docs/availability-v1.md).
    REASON_EXCLUDED_IDENTITY = "caller_excluded_identity"
    REASON_EXCLUDED_DISPLAY_NUMBER = "caller_excluded_display_number"
    REASON_IN_FLIGHT_ACTIVE = "active_in_flight"
    REASON_STATE_NOT_SELECTABLE = "issue_state_not_selectable"
    REASON_IN_FLIGHT_STATE_UNKNOWN = "in_flight_state_unknown"
    REASON_IN_FLIGHT_UNOBSERVED = "in_flight_unobserved"
    REASON_IN_FLIGHT_COVERAGE_INCOMPLETE = "in_flight_coverage_incomplete"
    REASON_STATE_UNOBSERVED = "issue_state_unobserved"

    # Canonical reason order: definite blockers first, then unknowns. The
    # order is fixed so identical inputs yield identical reason arrays
    # regardless of fact or exclusion ordering.
    CANONICAL_REASONS = [
      REASON_EXCLUDED_IDENTITY,
      REASON_EXCLUDED_DISPLAY_NUMBER,
      REASON_IN_FLIGHT_ACTIVE,
      REASON_STATE_NOT_SELECTABLE,
      REASON_IN_FLIGHT_STATE_UNKNOWN,
      REASON_IN_FLIGHT_UNOBSERVED,
      REASON_IN_FLIGHT_COVERAGE_INCOMPLETE,
      REASON_STATE_UNOBSERVED
    ].freeze
    private_constant :CANONICAL_REASONS

    ACTIVE_IN_FLIGHT_STATES = %w[open draft].freeze
    INACTIVE_IN_FLIGHT_STATES = %w[closed merged].freeze
    private_constant :ACTIVE_IN_FLIGHT_STATES, :INACTIVE_IN_FLIGHT_STATES

    DEFAULT_SELECTABLE_STATES = [:open].freeze
    EMPTY_EXCLUSIONS = [].freeze
    private_constant :DEFAULT_SELECTABLE_STATES, :EMPTY_EXCLUSIONS

    module_function

    # Evaluates availability for one observed issue (technical-spec
    # sections 6, 8, 10). `exclusions` are the caller-supplied issue
    # references (Taisan excluded_sources); `coverage` is the snapshot's
    # declared aspect coverage; `policy` is the validated
    # AvailabilityPolicy (nil means the frozen default selectable states
    # [:open]). Pure and deterministic: no network, process, environment,
    # clock or filesystem access, and no access to any Taisan execution
    # store. Inputs are never mutated or frozen.
    def evaluate(issue, coverage:, exclusions: EMPTY_EXCLUSIONS, policy: nil)
      unless issue.is_a?(Domain::Issue)
        raise ArgumentError, "issue must be a Domain::Issue"
      end
      unless coverage.is_a?(Domain::Coverage)
        raise ArgumentError, "coverage must be a Domain::Coverage"
      end
      unless policy.nil? || policy.is_a?(Policy::AvailabilityPolicy)
        raise ArgumentError, "policy must be an AvailabilityPolicy or nil"
      end
      unless policy.nil? ||
             (policy.selectable_states.is_a?(Array) &&
              policy.selectable_states.all? { |state| state.is_a?(Symbol) })
        raise ArgumentError, "policy.selectable_states must be an Array of Symbol states"
      end
      facts = issue.in_flight
      unless facts.nil? || (facts.is_a?(Array) && facts.all? { |fact| fact.is_a?(Domain::InFlightFact) })
        raise ArgumentError, "issue.in_flight must be nil or an Array of InFlightFact values"
      end

      seen = {}

      # Caller exclusions always block, regardless of rank or any other
      # gate: matched by scoped opaque identity, or by a non-null display
      # number within the same scoped repository. A null display number
      # never matches by number and numbers never collide across
      # repositories.
      match = exclusion_match(issue, exclusions)
      seen[REASON_EXCLUDED_IDENTITY] = true if match.by_identity
      seen[REASON_EXCLUDED_DISPLAY_NUMBER] = true if match.by_number

      # In-flight facts: unobserved facts or incomplete in-flight
      # coverage are UNKNOWN, never "no active work".
      if facts.nil?
        seen[REASON_IN_FLIGHT_UNOBSERVED] = true
      else
        facts.each do |fact|
          state = fact.state
          if ACTIVE_IN_FLIGHT_STATES.include?(state)
            seen[REASON_IN_FLIGHT_ACTIVE] = true
          elsif !INACTIVE_IN_FLIGHT_STATES.include?(state)
            # nil or an unrecognized state cannot prove inactivity.
            seen[REASON_IN_FLIGHT_STATE_UNKNOWN] = true
          end
        end
      end
      unless coverage.in_flight == :complete
        seen[REASON_IN_FLIGHT_COVERAGE_INCOMPLETE] = true
      end

      # Issue state: a selectable state is required; missing state is
      # UNKNOWN and a non-selectable state is BLOCKED.
      selectable = policy ? policy.selectable_states : DEFAULT_SELECTABLE_STATES
      state = issue.state
      if state.nil?
        seen[REASON_STATE_UNOBSERVED] = true
      elsif !selectable.include?(state)
        seen[REASON_STATE_NOT_SELECTABLE] = true
      end

      blocked = seen.key?(REASON_EXCLUDED_IDENTITY) ||
                seen.key?(REASON_EXCLUDED_DISPLAY_NUMBER) ||
                seen.key?(REASON_IN_FLIGHT_ACTIVE) ||
                seen.key?(REASON_STATE_NOT_SELECTABLE)
      unknown = seen.key?(REASON_IN_FLIGHT_STATE_UNKNOWN) ||
                seen.key?(REASON_IN_FLIGHT_UNOBSERVED) ||
                seen.key?(REASON_IN_FLIGHT_COVERAGE_INCOMPLETE) ||
                seen.key?(REASON_STATE_UNOBSERVED)

      result =
        if blocked
          :blocked
        elsif unknown
          :unknown
        else
          :available
        end
      reasons = CANONICAL_REASONS.select { |code| seen.key?(code) }.freeze
      Assessment.new(result: result, reasons: reasons)
    end

    # Matches caller exclusions against one issue: by equal scoped opaque
    # identity, or by a non-null display number equal to the issue's
    # display number within the same scoped repository. `issue` is a
    # Domain::Issue observation or a Domain::IssueRef carrying the same
    # identity/display_number pair (the selection-record verifier matches
    # on retained refs through this same helper). Pure; inputs are not
    # mutated or frozen.
    def exclusion_match(issue, exclusions)
      unless issue.is_a?(Domain::Issue) || issue.is_a?(Domain::IssueRef)
        raise ArgumentError, "issue must be a Domain::Issue or Domain::IssueRef"
      end
      unless exclusions.is_a?(Array)
        raise ArgumentError, "exclusions must be an Array of IssueRef values"
      end
      unless exclusions.is_a?(Array) && exclusions.all? { |ref| ref.is_a?(Domain::IssueRef) }
        raise ArgumentError, "exclusions must be an Array of IssueRef values"
      end

      ident = issue.identity
      by_identity = false
      by_number = false
      exclusions.each do |ref|
        ref_identity = ref.identity
        next unless ref_identity.is_a?(Domain::IssueIdentity)

        by_identity = true if same_identity?(ref_identity, ident)
        if !ref.display_number.nil? &&
           same_repository?(ref_identity.repository, ident.repository) &&
           ref.display_number == issue.display_number
          by_number = true
        end
      end
      Match.new(by_identity: by_identity, by_number: by_number)
    end

    # Canonical UTF-8 comparison for scoped identity strings: bytes valid
    # UTF-8 under an ASCII-compatible encoding tag compare equal to the
    # UTF-8 spelling, matching CanonicalJson's wire normalization. Invalid
    # encodings never match.
    def same_identity?(left, right)
      return false unless left.is_a?(Domain::IssueIdentity) &&
                          right.is_a?(Domain::IssueIdentity)

      same_repository?(left.repository, right.repository) &&
        same_identity_string?(left.issue, right.issue)
    end

    def same_repository?(left, right)
      return false unless left.is_a?(Domain::RepositoryRef) &&
                          right.is_a?(Domain::RepositoryRef)

      same_identity_string?(left.host, right.host) &&
        same_identity_string?(left.repository, right.repository)
    end

    def same_identity_string?(left, right)
      canonical = lambda do |value|
        next nil unless value.is_a?(String) && value.encoding.ascii_compatible?

        utf8 = if value.encoding == Encoding::UTF_8
                 value
               else
                 value.dup.force_encoding(Encoding::UTF_8)
               end
        utf8.valid_encoding? ? utf8 : nil
      end
      left_utf8 = canonical.call(left)
      right_utf8 = canonical.call(right)
      !left_utf8.nil? && !right_utf8.nil? && left_utf8 == right_utf8
    end
  end
end
