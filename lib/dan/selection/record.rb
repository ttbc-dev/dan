# frozen_string_literal: true

require_relative "../domain"
require_relative "../schema"
require_relative "../availability/evaluate"

module Dan
  module Selection
    # Selector identity: adapter id, selection-semantics version and the
    # Core version string that produced the record.
    SelectorId = Data.define(:id, :version, :core_version)

    # Binding to the retained observation: semantic digest plus a retained
    # reference and/or the inline dan.snapshot/v1 payload needed for
    # faithful replay. A digest alone is not a replay artifact.
    SnapshotBinding = Data.define(:digest, :ref, :payload)

    # Strategy identity retained for replay: adapter-style id, version
    # and the effective configuration it ran with (product-spec section
    # 9: "Strategy identities, versions, effective configuration").
    StrategyBinding = Data.define(:id, :version, :effective)

    # Which layer resolved each selection-policy field (spec section 5).
    FieldOrigins = Data.define(:filter, :priority)

    # Effective policy bound to the selection: opaque versioned config
    # (dan.config/v1 belongs to the policy issue) plus its digest and the
    # recorded field origins.
    PolicyBinding = Data.define(:revision, :profile, :digest, :effective, :origins)

    # Retained execution metadata for an externally executed rule (spec
    # section 7.1): executable identity/version, argv and input digests,
    # and the recorded response/observation metadata. Absent for rules
    # evaluated in-process.
    ExternalExecutable = Data.define(:id, :version)
    ExternalExecution = Data.define(
      :executable, :argv_digest, :input_digest, :response, :observation
    )

    # One rule's recorded evaluation: applicability decided separately
    # from the rule outcome (spec section 7). config retains the rule's
    # effective configuration for faithful reproduction (product-spec
    # section 9).
    RuleEvaluation = Data.define(
      :rule_id, :rule_version, :applicability, :result, :reason_code, :evidence,
      :config, :external
    )

    # A stage outcome plus ordered reason codes.
    StageResult = Data.define(:result, :reasons)

    DependencyOutcome = Data.define(:result, :reasons, :blockers)

    ReadinessReport = Data.define(:outcome, :rules, :empty_readiness_opt_in)

    # Priority evidence: matched tier, first matching rule index (nil for
    # the default tier) and whether a predicate evaluated UNKNOWN.
    PriorityOutcome = Data.define(:tier, :rule_index, :predicate_unknown)

    # Every evaluated issue's complete per-stage outcome, selected or not
    # (spec section 9). issue is an IssueRef: identity plus display_number
    # metadata.
    IssueEvaluation = Data.define(
      :issue, :scope, :readiness, :dependency, :availability, :priority,
      :selected
    )

    Candidate = Data.define(:issue, :tier)

    Limits = Data.define(:max_candidates)

    # Operational envelope: timestamps, request ids, duration and the
    # environment fingerprint. Excluded from the selection digest.
    OperationalEnvelope = Data.define(
      :started_at, :finished_at, :duration_ms, :request_ids, :environment
    )

    # Versioned decision evidence (dan.selection-record/v1). The record is
    # semantic (digests, outcomes, retained inputs) with a separate
    # operational envelope.
    Record = Data.define(
      :selector, :snapshot, :policy, :scope, :coverage, :exclusions,
      :strategies, :evaluations, :candidates, :limits, :digest, :operational
    ) do
      def self.schema_id = "dan.selection-record/v1"
      def self.digest_prefix = "dan.selection-record/v1:"

      # Canonical semantic document: the record minus the declared digest,
      # the operational envelope and the embedded snapshot payload bytes
      # (the payload is bound semantically through snapshot.digest).
      # Retained replay inputs — exclusions, strategies and per-rule
      # config — stay in the document: spec section 9 binds the selection
      # digest to every semantic field, and replay requires them.
      def semantic_h
        doc = to_h
        doc.delete("digest")
        doc.delete("operational")
        doc["snapshot"] = doc["snapshot"].reject { |key, _| key == "payload" }
        doc
      end

      def compute_digest
        Schema::CanonicalJson.digest(self.class.digest_prefix, semantic_h)
      end

      def to_h
        {
          "schema" => self.class.schema_id,
          "selector" => {
            "id" => selector.id,
            "version" => selector.version,
            "core_version" => selector.core_version
          },
          "snapshot" => {
            "digest" => snapshot.digest,
            "ref" => snapshot.ref,
            "payload" => snapshot.payload&.to_h
          },
          "policy" => {
            "revision" => policy.revision,
            "profile" => policy.profile,
            "digest" => policy.digest,
            "effective" => policy.effective,
            "origins" => {
              "filter" => Domain::Results.lower(policy.origins.filter),
              "priority" => Domain::Results.lower(policy.origins.priority)
            }
          },
          "scope" => scope.map { |r| { "host" => r.host, "repository" => r.repository } },
          "coverage" => {
            "issues" => Domain::Results.lower(coverage.issues),
            "dependencies" => Domain::Results.lower(coverage.dependencies),
            "in_flight" => Domain::Results.lower(coverage.in_flight)
          },
          "exclusions" => exclusions.map { |ref| ref_h(ref) },
          "strategies" => strategies.map do |strategy|
            {
              "id" => strategy.id,
              "version" => strategy.version,
              "effective" => strategy.effective
            }
          end,
          "evaluations" => evaluations.map { |entry| evaluation_h(entry) },
          "candidates" => candidates.map do |candidate|
            ref_h(candidate.issue).merge("tier" => candidate.tier)
          end,
          "limits" => { "max_candidates" => limits.max_candidates },
          "digest" => digest,
          "operational" => {
            "started_at" => operational.started_at,
            "finished_at" => operational.finished_at,
            "duration_ms" => operational.duration_ms,
            "request_ids" => operational.request_ids,
            "environment" => operational.environment
          }
        }
      end

      private

      def evaluation_h(entry)
        {
          "issue" => ref_h(entry.issue),
          "scope" => stage_h(entry.scope),
          "readiness" => begin
            h = {
              "outcome" => Domain::Results.wire(entry.readiness.outcome),
              "rules" => entry.readiness.rules.map do |rule|
                rh = {
                  "rule_id" => rule.rule_id,
                  "rule_version" => rule.rule_version,
                  "applicability" => Domain::Results.wire(rule.applicability),
                  "result" => Domain::Results.wire(rule.result),
                  "reason_code" => rule.reason_code,
                  "evidence" => rule.evidence,
                  "config" => rule.config
                }
                if rule.external
                  rh["external"] = {
                    "executable" => {
                      "id" => rule.external.executable.id,
                      "version" => rule.external.executable.version
                    },
                    "argv_digest" => rule.external.argv_digest,
                    "input_digest" => rule.external.input_digest,
                    "response" => rule.external.response,
                    "observation" => rule.external.observation
                  }
                end
                rh
              end
            }
            h["empty_readiness_opt_in"] = entry.readiness.empty_readiness_opt_in
            h
          end,
          "dependency" => {
            "result" => Domain::Results.wire(entry.dependency.result),
            "reasons" => entry.dependency.reasons,
            "blockers" => entry.dependency.blockers.map { |id| identity_h(id) }
          },
          "availability" => stage_h(entry.availability),
          "priority" => {
            "tier" => entry.priority.tier,
            "rule_index" => entry.priority.rule_index,
            "predicate_unknown" => entry.priority.predicate_unknown
          },
          "selected" => entry.selected
        }
      end

      def stage_h(stage)
        { "result" => Domain::Results.wire(stage.result), "reasons" => stage.reasons }
      end

      def ref_h(ref)
        {
          "repository" => repository_h(ref.identity.repository),
          "issue" => ref.identity.issue,
          "display_number" => ref.display_number
        }
      end

      def identity_h(identity)
        {
          "repository" => repository_h(identity.repository),
          "issue" => identity.issue
        }
      end

      def repository_h(repo)
        { "host" => repo.host, "repository" => repo.repository }
      end
    end

    # Decodes a validated dan.selection-record/v1 document. The input is
    # deep-frozen first so every nested hash and array reachable from
    # the returned record — policy effective config, rule config and
    # evidence, reason lists — is immutable after verification, on this
    # entry point too, not only via Loader.record. Verifies the embedded
    # snapshot payload against its declared digest and the declared
    # selection digest against the semantic content; also checks that
    # evaluations are identity-unique, cover every observed issue, and
    # that candidates are exactly the selected evaluations in order.
    def self.decode_record(data)
      data = Domain.deep_freeze(data)
      scope = data["scope"].map { |entry| Domain::Loader.decode_repository(entry) }.freeze
      scope_keys = scope.map { |repo| [repo.host, repo.repository] }.freeze
      cov = data["coverage"]
      coverage = Domain::Coverage.new(
        issues: cov["issues"].to_sym,
        dependencies: cov["dependencies"].to_sym,
        in_flight: cov["in_flight"].to_sym
      )

      snap = data["snapshot"]
      if snap["ref"].nil? && snap["payload"].nil?
        raise Schema::Error.new(
          Schema::Violation.new(path: ["snapshot"], code: "neither snapshot ref nor payload retained", detail: nil)
        )
      end
      payload = snap["payload"] && Domain::Loader.snapshot(snap["payload"])
      if payload && payload.digest != snap["digest"]
        raise Schema::Error.new("snapshot.digest does not match embedded payload")
      end
      if payload
        payload_repos = payload.scope.map { |repo| [repo.host, repo.repository] }
        unless payload_repos.sort == scope_keys.sort
          raise Schema::Error.new("snapshot payload scope does not match declared record scope")
        end
        unless payload.coverage == coverage
          raise Schema::Error.new("snapshot payload coverage does not match declared record coverage")
        end
      end
      observed = {}
      payload&.issues&.each { |issue| observed[issue.identity] = issue }
      observed.freeze
      cycle_members = payload && unresolved_cycle_members(payload, observed)

      exclusions = data["exclusions"].each_with_index.map do |entry, index|
        ref = Domain::Loader.decode_issue_ref(entry)
        Domain::Loader.in_scope!(ref.identity.repository, scope_keys, ["exclusions", index])
        ref
      end.freeze

      strategies = data["strategies"].map do |entry|
        StrategyBinding.new(
          id: entry["id"], version: entry["version"], effective: entry["effective"]
        )
      end.freeze

      pol = data["policy"]
      origins = pol["origins"]
      policy = PolicyBinding.new(
        revision: pol["revision"],
        profile: pol["profile"],
        digest: pol["digest"],
        effective: pol["effective"],
        origins: FieldOrigins.new(
          filter: origins["filter"].to_sym,
          priority: origins["priority"].to_sym
        )
      )

      evaluations = []
      seen = {}
      selected_keys = {}
      data["evaluations"].each_with_index do |entry, index|
        issue_ref = Domain::Loader.decode_issue_ref(entry["issue"])
        ident = issue_ref.identity
        Domain::Loader.in_scope!(ident.repository, scope_keys, ["evaluations", index, "issue"])
        if seen[ident]
          raise Schema::Error.new(
            Schema::Violation.new(path: ["evaluations", index], code: "duplicate scoped identity", detail: ident.issue)
          )
        end
        seen[ident] = true
        selected_keys[ident] = true if entry["selected"]

        if payload
          observed_issue = observed[ident]
          if observed_issue.nil?
            raise Schema::Error.new(
              Schema::Violation.new(path: ["evaluations", index, "issue"], code: "not an observed issue", detail: ident.issue)
            )
          end
          if issue_ref.display_number != observed_issue.display_number
            raise Schema::Error.new(
              Schema::Violation.new(path: ["evaluations", index, "issue"], code: "display_number does not match observation", detail: ident.issue)
            )
          end
        end

        dep = entry["dependency"]
        pri = entry["priority"]
        evaluations << IssueEvaluation.new(
          issue: issue_ref,
          scope: StageResult.new(
            result: Domain::Results.outcome(entry["scope"]["result"]),
            reasons: entry["scope"]["reasons"]
          ),
          readiness: ReadinessReport.new(
            outcome: Domain::Results.outcome(entry["readiness"]["outcome"]),
            rules: entry["readiness"]["rules"].map { |rule| decode_rule_evaluation(rule) }.freeze,
            empty_readiness_opt_in: entry["readiness"]["empty_readiness_opt_in"] == true
          ),
          dependency: DependencyOutcome.new(
            result: Domain::Results.outcome(dep["result"]),
            reasons: dep["reasons"],
            blockers: dep["blockers"].each_with_index.map do |b, blocker_index|
              blocker = Domain::Loader.decode_identity(b)
              Domain::Loader.in_scope!(
                blocker.repository, scope_keys,
                ["evaluations", index, "dependency", "blockers", blocker_index]
              )
              blocker
            end.freeze
          ),
          availability: StageResult.new(
            result: Domain::Results.outcome(entry["availability"]["result"]),
            reasons: entry["availability"]["reasons"]
          ),
          priority: PriorityOutcome.new(
            tier: pri["tier"],
            rule_index: pri["rule_index"],
            predicate_unknown: pri["predicate_unknown"]
          ),
          selected: entry["selected"]
        )
        evaluation = evaluations.last
        if evaluation.selected
          unless evaluation.scope.result == :eligible &&
                 evaluation.readiness.outcome == :ready &&
                 evaluation.dependency.result == :resolved &&
                 evaluation.availability.result == :available
            raise Schema::Error.new(
              Schema::Violation.new(path: ["evaluations", index, "selected"], code: "selected outcome is not selectable", detail: nil)
            )
          end
          # An uncompleted required read fails the entire live selection
          # (spec section 6), so no record can legitimately name a
          # selected issue under an incomplete observation.
          unless coverage.complete?
            raise Schema::Error.new(
              Schema::Violation.new(path: ["evaluations", index, "selected"], code: "selected outcome recorded under incomplete observation coverage", detail: nil)
            )
          end
          if payload && !observed[ident].proposal_bound?
            raise Schema::Error.new(
              Schema::Violation.new(path: ["evaluations", index, "selected"], code: "selected issue lacks retained revision/content_digest", detail: ident.issue)
            )
          end
        end
        # First-match wins, and an UNKNOWN predicate never matches: a
        # recorded rule_index requires a tier and forbids
        # predicate_unknown; predicate_unknown forbids a matched rule
        # (spec section 6/9).
        if evaluation.priority.rule_index && evaluation.priority.tier.nil?
          raise Schema::Error.new(
            Schema::Violation.new(path: ["evaluations", index, "priority"], code: "matched rule without an assigned tier", detail: nil)
          )
        end
        if evaluation.priority.rule_index && evaluation.priority.predicate_unknown
          raise Schema::Error.new(
            Schema::Violation.new(path: ["evaluations", index, "priority"], code: "matched rule recorded for an unknown predicate", detail: nil)
          )
        end
        # Taisan excluded_sources always block, regardless of rank —
        # matched by scoped identity or by a non-null display_number in
        # the same repository (spec section 8). An excluded issue can
        # only be recorded BLOCKED. The match itself is the frozen
        # Availability.exclusion_match helper so record verification and
        # availability evaluation cannot diverge (availability-v1).
        excluded = Availability.exclusion_match(issue_ref, exclusions).excluded?
        if excluded && evaluation.availability.result != :blocked
          raise Schema::Error.new(
            Schema::Violation.new(path: ["evaluations", index, "availability"], code: "caller exclusion not reflected as blocked", detail: ident.issue)
          )
        end
        if evaluation.readiness.outcome != readiness_aggregate(
          evaluation.readiness.rules, evaluation.readiness.empty_readiness_opt_in
        )
          raise Schema::Error.new(
            Schema::Violation.new(path: ["evaluations", index, "readiness"], code: "outcome does not match recorded rule results", detail: nil)
          )
        end
        if evaluation.dependency.result == :resolved && !evaluation.dependency.blockers.empty?
          raise Schema::Error.new(
            Schema::Violation.new(path: ["evaluations", index, "dependency"], code: "resolved outcome recorded with known blockers", detail: nil)
          )
        end
        if payload && evaluation.dependency.result != dependency_aggregate(ident, payload, observed, cycle_members)
          raise Schema::Error.new(
            Schema::Violation.new(path: ["evaluations", index, "dependency"], code: "result does not match observed edges", detail: nil)
          )
        end
        if payload
          expected = dependency_blockers(ident, payload, observed, cycle_members)
          recorded = evaluation.dependency.blockers
          recorded_sorted = recorded.sort do |a, b|
            [a.repository.host, a.repository.repository, a.issue] <=>
              [b.repository.host, b.repository.repository, b.issue]
          end
          expected_sorted = expected.sort do |a, b|
            [a.repository.host, a.repository.repository, a.issue] <=>
              [b.repository.host, b.repository.repository, b.issue]
          end
          unless recorded_sorted == expected_sorted
            raise Schema::Error.new(
              Schema::Violation.new(path: ["evaluations", index, "dependency", "blockers"], code: "blockers do not match observed edges", detail: nil)
            )
          end
        end
        if payload && evaluation.availability.result != availability_aggregate(observed[ident], payload.coverage, excluded)
          raise Schema::Error.new(
            Schema::Violation.new(path: ["evaluations", index, "availability"], code: "result does not match observed state", detail: nil)
          )
        end
      end
      evaluations = evaluations.freeze

      # Every issue the retained snapshot observed must appear in
      # evaluations — the record accounts for every evaluated issue,
      # selected or not (spec sections 4, 9). An evaluation is already
      # required to name an observed issue, so the two sets must match:
      # an observed issue absent from evaluations is hidden evidence,
      # not an unevaluated one.
      if payload
        missing = observed.each_key.find { |ident| !seen[ident] }
        if missing
          raise Schema::Error.new(
            Schema::Violation.new(
              path: ["evaluations"], code: "observed issue missing from evaluations", detail: missing.issue
            )
          )
        end
      end

      candidates = data["candidates"].each_with_index.map do |entry, index|
        issue_ref = Domain::Loader.decode_issue_ref(entry)
        unless selected_keys[issue_ref.identity]
          raise Schema::Error.new(
            Schema::Violation.new(path: ["candidates", index], code: "not a selected evaluation", detail: nil)
          )
        end
        Candidate.new(issue: issue_ref, tier: entry["tier"])
      end.freeze

      selected = evaluations.select(&:selected).map do |entry|
        [entry.issue.identity, entry.issue.display_number, entry.priority.tier]
      end
      if candidates.map { |c| [c.issue.identity, c.issue.display_number, c.tier] } != selected
        raise Schema::Error.new("candidates are not the selected evaluations in order")
      end

      # Rank order is tier-ascending (spec section 9); a later candidate
      # on an earlier tier contradicts the recorded ranking rationale.
      # Within-tier order is the configured stable sort — decidable only
      # from the retained policy, so it is not re-verified here.
      if candidates.each_cons(2).any? { |before, after| after.tier < before.tier }
        raise Schema::Error.new("candidates are not in ascending tier order")
      end

      if candidates.size > data["limits"]["max_candidates"]
        raise Schema::Error.new("candidates exceed declared max_candidates")
      end

      sel = data["selector"]
      op = data["operational"]
      record = Record.new(
        selector: SelectorId.new(
          id: sel["id"], version: sel["version"], core_version: sel["core_version"]
        ),
        snapshot: SnapshotBinding.new(
          digest: snap["digest"], ref: snap["ref"], payload: payload
        ),
        policy: policy,
        scope: scope,
        coverage: coverage,
        exclusions: exclusions,
        strategies: strategies,
        evaluations: evaluations,
        candidates: candidates,
        limits: Limits.new(max_candidates: data["limits"]["max_candidates"]),
        digest: data["digest"],
        operational: OperationalEnvelope.new(
          started_at: op["started_at"],
          finished_at: op["finished_at"],
          duration_ms: op["duration_ms"],
          request_ids: op["request_ids"],
          environment: op["environment"]
        )
      )

      if record.compute_digest != record.digest
        raise Schema::Error.new("digest does not match semantic record content")
      end

      record
    end

    # Deterministic readiness fold (spec section 7): a definite FAIL wins
    # NOT_READY, otherwise any UNKNOWN wins UNKNOWN, otherwise READY.
    # Non-applicable rules are excluded; an unknown applicability or an
    # inconclusive result on an applicable mandatory rule is UNKNOWN.
    # Zero applicable mandatory rules folds to UNKNOWN unless the record
    # declares the policy's explicit empty-readiness opt-in — readiness is
    # never an implicit PASS without an established mandatory check (spec
    # section 6/9). The flag is a retained claim bound by policy digest;
    # the wire cannot prove the configured policy opted in.
    def self.readiness_aggregate(rules, empty_readiness_opt_in)
      contributions = rules.filter_map do |rule|
        if rule.applicability == :not_applicable
          # SKIP means proved not applicable; any other recorded result
          # on a non-applicable rule is contradictory evidence.
          rule.result == :skip ? nil : :unknown
        elsif rule.applicability != :applicable || (rule.result != :pass && rule.result != :fail)
          :unknown
        else
          rule.result
        end
      end
      if contributions.include?(:fail)
        :not_ready
      elsif contributions.empty?
        empty_readiness_opt_in ? :ready : :unknown
      elsif contributions.include?(:unknown)
        :unknown
      else
        :ready
      end
    end

    # Deterministic dependency fold over the retained observation (spec
    # section 8): a known incomplete prerequisite — open, or closed with
    # a not_planned/duplicate reason, or a member of a cyclic
    # prerequisite subgraph among unresolved members — is BLOCKED; an
    # unresolvable target, missing state or unknown closure reason is
    # UNKNOWN; only all-complete fully observed dependencies yield
    # RESOLVED.
    def self.dependency_aggregate(ident, payload, observed, cycle_members)
      outcomes = payload.dependencies.filter_map do |edge|
        next unless edge.source == ident
        dependency_edge_outcome(edge, observed, cycle_members)
      end
      if outcomes.include?(:blocked)
        :blocked
      elsif outcomes.include?(:unknown) || payload.coverage.dependencies != :complete
        :unknown
      else
        :resolved
      end
    end

    # The known incomplete prerequisites (spec section 8) for one issue,
    # recomputed from the retained edges: every edge target whose fold is
    # :blocked. Recorded blockers must equal this set.
    def self.dependency_blockers(ident, payload, observed, cycle_members)
      payload.dependencies.filter_map do |edge|
        next unless edge.source == ident
        edge.target if dependency_edge_outcome(edge, observed, cycle_members) == :blocked
      end.uniq # blockers are a set — duplicate edges name one prerequisite
    end

    # Issues on a cyclic prerequisite subgraph whose members are all
    # unresolved — anything not closed/completed (spec section 8). Such
    # a cycle is itself a known incomplete prerequisite and folds to
    # BLOCKED; a cycle containing a complete member blocks nothing.
    # Membership means the issue can reach itself through edges between
    # unresolved nodes only.
    def self.unresolved_cycle_members(payload, observed)
      scope_keys = payload.scope.map { |repo| [repo.host, repo.repository] }
      unresolved = lambda do |ident|
        issue = observed[ident]
        next false if issue.nil?

        repo = issue.identity.repository
        next false unless scope_keys.include?([repo.host, repo.repository])

        issue.state != :closed || issue.state_reason != "completed"
      end
      adjacency = {}
      payload.dependencies.each do |edge|
        next if edge.target.nil?
        next unless unresolved.call(edge.source) && unresolved.call(edge.target)

        (adjacency[edge.source] ||= []) << edge.target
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
      members
    end

    # One edge's fold: nil for a complete prerequisite, :blocked for a
    # known incomplete one (including an unresolved-cycle member),
    # :unknown for anything unproven.
    def self.dependency_edge_outcome(edge, observed, cycle_members)
      return :unknown if edge.target.nil?
      return :blocked if cycle_members[edge.target]

      target_issue = observed[edge.target]
      if target_issue.state == :closed
        case target_issue.state_reason
        when "completed" then nil
        when "not_planned", "duplicate" then :blocked
        else :unknown
        end
      elsif target_issue.state.nil?
        :unknown
      else
        :blocked
      end
    end

    # Deterministic availability fold over the retained observation
    # (spec section 8): a caller exclusion or an open/draft in-flight
    # fact or a non-open issue is BLOCKED — exclusions are definite
    # caller facts that block regardless of missing observations;
    # unobserved in-flight facts, a fact state that cannot be proven
    # inactive, missing issue state or incomplete in-flight coverage is
    # UNKNOWN; only an open issue with proven no-active-work and
    # complete coverage yields AVAILABLE.
    def self.availability_aggregate(issue, coverage, excluded)
      return :blocked if excluded

      outcomes = if issue.in_flight.nil?
                   [:unknown]
                 else
                   issue.in_flight.map do |fact|
                     case fact.state
                     when "open", "draft" then :blocked
                     when "closed", "merged" then nil
                     else :unknown
                     end
                   end
                 end
      if issue.state.nil?
        outcomes << :unknown
      elsif issue.state != :open
        outcomes << :blocked
      end
      outcomes << :unknown unless coverage.in_flight == :complete
      if outcomes.include?(:blocked)
        :blocked
      elsif outcomes.include?(:unknown)
        :unknown
      else
        :available
      end
    end

    def self.decode_rule_evaluation(entry)
      ext = entry["external"]
      external = ext && ExternalExecution.new(
        executable: ExternalExecutable.new(
          id: ext["executable"]["id"], version: ext["executable"]["version"]
        ),
        argv_digest: ext["argv_digest"],
        input_digest: ext["input_digest"],
        response: ext["response"],
        observation: ext["observation"]
      )
      RuleEvaluation.new(
        rule_id: entry["rule_id"],
        rule_version: entry["rule_version"],
        applicability: Domain::Results.outcome(entry["applicability"]),
        result: Domain::Results.outcome(entry["result"]),
        reason_code: entry["reason_code"],
        evidence: entry["evidence"],
        config: entry["config"],
        external: external
      )
    end
  end
end
