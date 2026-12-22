# frozen_string_literal: true

require_relative "../domain/identity"
require_relative "../domain/snapshot"
require_relative "../policy/config"

module Dan
  module Dependency
    # Deterministic dependency graph resolution over a normalized
    # snapshot (technical-spec section 8, docs/dependency-resolution-v1.md).
    # Pure: no network, process, environment, clock or filesystem access.
    # Extraction strategies produced the edges; Core owns resolution
    # semantics here.
    module Resolver
      # One issue's dependency outcome plus ordered reason codes and the
      # unique, canonically sorted identities of its blocked direct
      # prerequisites. result is :resolved, :blocked or :unknown.
      Outcome = Data.define(:result, :reasons, :blockers)

      REASON_INCOMPLETE_PREREQUISITE = "incomplete_prerequisite"
      REASON_CYCLIC_PREREQUISITE = "cyclic_prerequisite"
      REASON_UNRESOLVED_TARGET = "unresolved_target"
      REASON_OUT_OF_SCOPE_TARGET = "out_of_scope_target"
      REASON_UNOBSERVED_ISSUE = "unobserved_issue"
      REASON_MISSING_TARGET_STATE = "missing_target_state"
      REASON_UNKNOWN_CLOSURE_REASON = "unknown_closure_reason"
      REASON_INCOMPLETE_COVERAGE = "incomplete_dependency_coverage"

      # Canonical reason order: definite blockers first, then unknowns.
      CANONICAL_REASONS = [
        REASON_INCOMPLETE_PREREQUISITE,
        REASON_CYCLIC_PREREQUISITE,
        REASON_UNRESOLVED_TARGET,
        REASON_OUT_OF_SCOPE_TARGET,
        REASON_UNOBSERVED_ISSUE,
        REASON_MISSING_TARGET_STATE,
        REASON_UNKNOWN_CLOSURE_REASON,
        REASON_INCOMPLETE_COVERAGE
      ].freeze
      private_constant :CANONICAL_REASONS

      # Closure reasons that prove a closure is NOT a completion. Any
      # other closure reason not in the configured completion list is
      # unknown, never complete and never a known blocker.
      NOT_COMPLETED_REASONS = %w[not_planned duplicate].freeze
      DEFAULT_COMPLETED_STATE_REASONS = ["completed"].freeze
      private_constant :NOT_COMPLETED_REASONS, :DEFAULT_COMPLETED_STATE_REASONS

      EMPTY_BLOCKERS = [].freeze
      private_constant :EMPTY_BLOCKERS

      module_function

      # Resolves every observed issue in the snapshot. Returns a frozen
      # Hash of issue identity -> Outcome; keys are the observed issues.
      def resolve_all(snapshot, policy = nil)
        context = build_context(snapshot, policy)
        outcomes = {}
        context[:observed].each_key do |identity|
          outcomes[identity] = evaluate(identity, context)
        end
        outcomes.freeze
      end

      # Resolves one issue identity against the snapshot. The identity
      # need not be observed (its outgoing edges, if any, are still
      # evaluated), but only observed in-scope issues can be resolved
      # complete or blocked targets.
      def resolve(identity, snapshot, policy = nil)
        unless identity.is_a?(Domain::IssueIdentity)
          raise ArgumentError, "identity must be a Domain::IssueIdentity"
        end

        context = build_context(snapshot, policy)
        evaluate(identity, context)
      end

      def build_context(snapshot, policy)
        raise ArgumentError, "snapshot must be a Domain::Snapshot" unless snapshot.is_a?(Domain::Snapshot)
        unless policy.nil? || policy.is_a?(Policy::DependencyPolicy)
          raise ArgumentError, "policy must be a DependencyPolicy or nil"
        end

        completed_reasons = policy ? policy.completed_state_reasons : DEFAULT_COMPLETED_STATE_REASONS
        observed = {}
        snapshot.issues.each { |issue| observed[issue.identity] = issue }
        scope_keys = snapshot.scope.map { |repo| [repo.host, repo.repository] }.freeze
        cycle_members = unresolved_cycle_members(snapshot, observed, scope_keys, completed_reasons)
        {
          snapshot: snapshot,
          observed: observed,
          scope_keys: scope_keys,
          completed_reasons: completed_reasons,
          cycle_members: cycle_members
        }.freeze
      end

      def evaluate(identity, context)
        seen = {}
        blockers = {}

        repo = identity.repository
        unless context[:observed].key?(identity) && context[:scope_keys].include?([repo.host, repo.repository])
          # An unobserved or out-of-scope issue cannot prove "no
          # dependencies": fail closed to UNKNOWN.
          seen[REASON_UNOBSERVED_ISSUE] = true
        end

        context[:snapshot].dependencies.each do |edge|
          next unless edge.source == identity

          classify_edge(edge, context, seen, blockers)
        end

        unless context[:snapshot].coverage.dependencies == :complete
          seen[REASON_INCOMPLETE_COVERAGE] = true
        end

        blocked = seen.key?(REASON_INCOMPLETE_PREREQUISITE) || seen.key?(REASON_CYCLIC_PREREQUISITE)
        unknown = seen.key?(REASON_UNRESOLVED_TARGET) ||
                  seen.key?(REASON_OUT_OF_SCOPE_TARGET) ||
                  seen.key?(REASON_UNOBSERVED_ISSUE) ||
                  seen.key?(REASON_MISSING_TARGET_STATE) ||
                  seen.key?(REASON_UNKNOWN_CLOSURE_REASON) ||
                  seen.key?(REASON_INCOMPLETE_COVERAGE)
        result =
          if blocked
            :blocked
          elsif unknown
            :unknown
          else
            :resolved
          end
        reasons = CANONICAL_REASONS.select { |code| seen.key?(code) }.freeze
        sorted_blockers = blockers.keys.sort_by { |target| identity_key(target) }.freeze
        Outcome.new(result: result, reasons: reasons, blockers: sorted_blockers)
      end

      # One edge's classification. Known blockers are recorded in the
      # blockers set; unknown evidence only in the reason set, so known
      # blockers are preserved alongside unknown evidence.
      def classify_edge(edge, context, seen, blockers)
        target = edge.target
        if target.nil?
          seen[REASON_UNRESOLVED_TARGET] = true
          return
        end

        target_issue = context[:observed][target]
        repo = target.repository
        in_scope = context[:scope_keys].include?([repo.host, repo.repository])
        if target_issue.nil? || !in_scope
          seen[REASON_OUT_OF_SCOPE_TARGET] = true
          return
        end

        if context[:cycle_members][target]
          seen[REASON_CYCLIC_PREREQUISITE] = true
          blockers[target] = true
          return
        end

        state = target_issue.state
        if state.nil?
          seen[REASON_MISSING_TARGET_STATE] = true
        elsif state == :closed
          reason = target_issue.state_reason
          if context[:completed_reasons].include?(reason)
            nil
          elsif NOT_COMPLETED_REASONS.include?(reason)
            seen[REASON_INCOMPLETE_PREREQUISITE] = true
            blockers[target] = true
          else
            seen[REASON_UNKNOWN_CLOSURE_REASON] = true
          end
        else
          seen[REASON_INCOMPLETE_PREREQUISITE] = true
          blockers[target] = true
        end
      end

      # Members of cyclic prerequisite subgraphs whose members are all
      # unresolved (not closed with a configured completion reason). A
      # cycle containing a complete member is not a cycle here and blocks
      # nothing. Membership means the issue can reach itself through
      # edges between unresolved nodes only. Mirrors the frozen record
      # fold (Selection::Record.unresolved_cycle_members).
      def unresolved_cycle_members(snapshot, observed, scope_keys, completed_reasons)
        # Scope checks precede cycle membership (docs §precedence): an
        # unobserved or out-of-scope identity is out_of_scope_target
        # UNKNOWN and never a blocker, so it cannot take part in an
        # unresolved cycle either — it is not a node in the graph.
        unresolved = lambda do |identity|
          issue = observed[identity]
          next false if issue.nil?

          repo = issue.identity.repository
          next false unless scope_keys.include?([repo.host, repo.repository])

          !complete_issue?(issue, scope_keys, completed_reasons)
        end
        adjacency = {}
        snapshot.dependencies.each do |edge|
          target = edge.target
          next if target.nil?
          next unless unresolved.call(edge.source) && unresolved.call(target)

          (adjacency[edge.source] ||= []) << target
        end
        members = {}
        adjacency.each_key do |start|
          seen = {}
          stack = adjacency[start].dup
          until stack.empty?
            node = stack.pop
            next if seen[node]
            seen[node] = true
            if node == start
              members[start] = true
              break
            end
            stack.concat(adjacency[node] || [])
          end
        end
        members.freeze
      end

      def complete_issue?(issue, scope_keys, completed_reasons)
        repo = issue.identity.repository
        return false unless scope_keys.include?([repo.host, repo.repository])

        issue.state == :closed && completed_reasons.include?(issue.state_reason)
      end

      def identity_key(identity)
        [identity.repository.host, identity.repository.repository, identity.issue]
      end
    end
  end
end
