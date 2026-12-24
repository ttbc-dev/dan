# frozen_string_literal: true

require_relative "../domain/freeze"
require_relative "../domain/identity"
require_relative "../domain/loader"
require_relative "../domain/results"
require_relative "../domain/snapshot"
require_relative "../eligibility"
require_relative "../readiness/engine"
require_relative "../dependency/resolver"
require_relative "../availability/evaluate"
require_relative "../priority/rank"
require_relative "../policy/loader"
require_relative "../policy/resolver"
require_relative "../schema"
require_relative "../schema/canonical_json"
require_relative "../version"
require_relative "record"

module Dan
  module Selection
    # The pure selection pipeline (technical-spec sections 2, 6, 9;
    # docs/selection-service-v1.md): composes eligibility, readiness,
    # dependency resolution, availability and priority over one retained
    # snapshot and effective policy, and emits a dan.selection-record/v1
    # record. No network, process, environment, clock or filesystem access:
    # operational metadata is caller-supplied and external rules run only
    # through the injected rule_host.
    module Service
      SELECTOR_ID = "dan"
      SELECTOR_VERSION = 1
      EFFECTIVE_POLICY_DIGEST_PREFIX = "dan.effective-policy/v1:"

      # The frozen dan.selection-record/v1 verification fold assumes the
      # default completion reason; a non-default policy is rejected
      # fail-closed (follow-up from issue #9).
      SUPPORTED_COMPLETED_STATE_REASONS = ["completed"].freeze

      # Result of a selection or replay: a Record on success, or a
      # top-level Failure (no record) for invocation failures.
      Result = Data.define(:record, :failure)
      Failure = Data.define(:reason_code, :detail)

      OPERATIONAL_KEYS = %w[started_at finished_at duration_ms request_ids environment].freeze
      ORIGIN_NAMES = %w[repository_policy profile invocation default].freeze
      ORIGIN_SYMBOLS = %i[repository_policy profile invocation default].freeze
      EMPTY_EXCLUSIONS = [].freeze
      EMPTY_FACTS = {}.freeze
      EMPTY_LIST = [].freeze
      UNSET = Policy::Resolver::UNSET

      MAX_CANDIDATES_MIN = 1
      MAX_CANDIDATES_MAX = 32
      # Bound on nodes (containers, object keys and scalar leaves) a single
      # copy_data call expands into: generous for real configs yet small
      # enough that every traversal downstream of the copy stays cheap.
      MAX_COPY_NODES = 1 << 16
      # The retained snapshot payload gets a larger bound: a schema-valid
      # dan.snapshot/v1 document legitimately reaches ~1.52M nodes including
      # every object key and scalar leaf (4096 issues with 64 labels and 32
      # in_flight facts, 8192 edges, 64 scope entries) and a record emitted
      # by a valid live run must replay. 1 << 22 leaves ~2.7x margin;
      # anything beyond schema max is a payload no valid snapshot projects
      # anyway, so the bound still fails closed.
      MAX_SNAPSHOT_COPY_NODES = 1 << 22
      # Shared String leaves are still copied per occurrence: cap the byte
      # excess beyond unique String objects so a small shared graph with a
      # large String leaf cannot expand copied memory past the node budget
      # (zero/small String occurrences are bounded by the per-node budget).
      MAX_SHARED_COPY_BYTES = 1 << 24

      module_function

      # Runs one selection over a validated snapshot and a dan.config/v1
      # document. Raises Schema::Error / ArgumentError for invalid input
      # (distinct from a valid empty selection); top-level invocation
      # failures (incomplete observation coverage, priority invocation
      # failure) return a Result with a Failure and no record.
      def run(snapshot:, config:, max_candidates:, profile: nil, filter: UNSET, priority: UNSET,
              exclusions: EMPTY_EXCLUSIONS, rule_host: nil, facts_by_issue: EMPTY_FACTS,
              operational: nil, policy_revision: nil, snapshot_ref: nil, retain_snapshot: true)
        validate_inputs!(snapshot, config, exclusions, facts_by_issue, max_candidates,
                         retain_snapshot, snapshot_ref, policy_revision, profile)
        operational_envelope = build_operational_envelope(operational)

        config_copy = copy_data(config)
        config_decoded = Policy::Loader.config(config_copy)
        filter_arg = filter.equal?(UNSET) ? UNSET : copy_data(filter)
        priority_arg = priority.equal?(UNSET) ? UNSET : copy_data(priority)
        effective = Policy::Resolver.resolve(
          config_decoded, profile_name: frozen_string(profile),
          filter: filter_arg, priority: priority_arg
        )
        check_completion_policy!(effective.repository_policy)
        exclusions_sorted = canonical_exclusions!(exclusions, snapshot)

        execute(
          snapshot: snapshot, effective: effective, config_doc: config_copy,
          exclusions: exclusions_sorted, max_candidates: max_candidates,
          rule_host: rule_host, facts_by_issue: facts_by_issue,
          operational: operational_envelope, policy_revision: policy_revision,
          snapshot_ref: snapshot_ref, retain_snapshot: retain_snapshot
        )
      end

      # Replays a retained record from its inline snapshot payload and
      # retained effective policy. External-rule results are reused from
      # the record (matched by request_id) and no process is spawned; the
      # recomputed semantic digest must equal the retained digest or the
      # result carries a replay_mismatch failure. `facts_by_issue` must
      # reproduce the facts of the original invocation so custom-rule
      # request ids match.
      def replay(record, facts_by_issue: EMPTY_FACTS)
        unless record.is_a?(Selection::Record)
          raise ArgumentError, "record must be a Selection::Record"
        end
        # Replay only dereferences retained components after checking
        # their decoded shapes: a hand-assembled record missing a
        # binding replay reads fails closed instead of crashing on a
        # nil or wrong-typed field.
        malformed_record! unless replayable_record_shape?(record)
        validate_facts_by_issue!(facts_by_issue)
        snapshot = record.snapshot.payload
        if snapshot.nil?
          raise ArgumentError, "replay requires the retained snapshot payload"
        end
        # The retained payload is caller-controlled like every other
        # retained field: copy_data bounds expansion first — the
        # downstream traversals do not memoize shared references, so a
        # shared-reference payload DAG would otherwise amplify
        # exponentially — then it is decoded through the same loader a
        # live snapshot passes. The wire form must satisfy the element
        # shapes, scoped-identity uniqueness, observed-edge endpoints
        # and coverage agreement the loader enforces, and execute runs
        # on the loaded domain values — never on a hand-assembled
        # object that merely projects a valid dan.snapshot/v1 document.
        snapshot_doc = copy_data(
          begin
            snapshot.to_h
          rescue StandardError
            malformed_record!
          end,
          0, {}, [MAX_SNAPSHOT_COPY_NODES]
        )
        snapshot =
          begin
            Domain::Loader.snapshot(snapshot_doc)
          rescue Schema::Error
            raise
          rescue StandardError
            malformed_record!
          end
        malformed_record! unless record.snapshot.digest == snapshot.digest

        effective_doc = record.policy.effective
        malformed_effective_policy! unless effective_doc.is_a?(Hash)
        config_copy = copy_data(effective_doc["config"])
        config_decoded = Policy::Loader.config(config_copy)
        effective = effective_policy_from_document(effective_doc, config_decoded)
        check_completion_policy!(effective.repository_policy)

        # The stored digest must bind this record's own semantic content
        # before it can bound the reproduction: a record tampered below
        # its digest field would otherwise pass on the strength of the
        # untouched digest and be silently replaced by the recomputed
        # one. Canonicalizing retained content is itself fail-closed —
        # a record that cannot serialize its semantic document is
        # malformed, whatever the underlying type error was.
        retained_digest =
          begin
            record.compute_digest
          rescue Schema::Error
            raise
          rescue StandardError
            malformed_record!
          end
        unless retained_digest == record.digest
          return Result.new(
            record: nil,
            failure: replay_mismatch(record, retained_digest)
          )
        end

        # Retained exclusions are untrusted input: they pass the same
        # scope and duplicate-identity gate run() applies, and come out
        # as service-owned refs.
        exclusions_sorted = canonical_exclusions!(record.exclusions, snapshot)

        # The retained operational envelope is echoed into the recomputed
        # record: rebuild it through the same bounded copy + freeze the
        # run path applies, so retained fields reach the trailing schema
        # validation as service-owned bounded trees and the caller's own
        # objects stay unfrozen.
        op = record.operational
        operational = build_operational_envelope(
          "started_at" => op.started_at,
          "finished_at" => op.finished_at,
          "duration_ms" => op.duration_ms,
          "request_ids" => op.request_ids,
          "environment" => op.environment
        )

        result = execute(
          snapshot: snapshot, effective: effective, config_doc: config_copy,
          exclusions: exclusions_sorted, max_candidates: record.limits.max_candidates,
          rule_host: ReplayHost.new(record, method(:copy_data)),
          facts_by_issue: facts_by_issue,
          operational: operational,
          policy_revision: record.policy.revision,
          snapshot_ref: record.snapshot.ref, retain_snapshot: true
        )
        if result.failure
          return Result.new(record: result.record, failure: replay_mismatch(record, result.record&.digest))
        end
        if result.record.digest != record.digest
          return Result.new(record: result.record, failure: replay_mismatch(record, result.record.digest))
        end

        result
      end

      def execute(snapshot:, effective:, config_doc:, exclusions:, max_candidates:, rule_host:,
                  facts_by_issue:, operational:, policy_revision:, snapshot_ref:, retain_snapshot:)
        unless snapshot.coverage.complete?
          return Result.new(
            record: nil,
            failure: Failure.new(
              reason_code: "incomplete_observation",
              detail: Domain.deep_freeze(
                {
                  "coverage" => {
                    "issues" => Domain::Results.lower(snapshot.coverage.issues),
                    "dependencies" => Domain::Results.lower(snapshot.coverage.dependencies),
                    "in_flight" => Domain::Results.lower(snapshot.coverage.in_flight)
                  }
                }
              )
            )
          )
        end

        repo_policy = effective.repository_policy
        observed = snapshot.issues.sort_by { |issue| identity_key(issue.identity) }
        dependency_outcomes = Dependency::Resolver.resolve_all(snapshot, repo_policy.dependencies)

        stage_data = {}
        observed.each do |issue|
          identity = issue.identity
          stage_data[identity] = {
            issue: issue,
            scope: Eligibility.evaluate(issue, effective),
            readiness: Readiness::Engine.evaluate(
              issue, repo_policy.readiness,
              custom_rules: repo_policy.custom_rules,
              facts: facts_for(identity, facts_by_issue),
              rule_host: rule_host
            ),
            dependency: dependency_outcomes[identity],
            availability: Availability.evaluate(
              issue, coverage: snapshot.coverage, exclusions: exclusions,
              policy: repo_policy.availability
            )
          }
        end

        selectable = observed.select do |issue|
          data = stage_data[issue.identity]
          data[:scope].result == :eligible &&
            data[:readiness].outcome == :ready &&
            data[:dependency].result == :resolved &&
            data[:availability].result == :available &&
            issue.proposal_bound?
        end

        ranking = Priority.rank(
          issues: selectable, policy: effective.priority, max_candidates: max_candidates
        )
        unless ranking.failure.nil?
          return Result.new(
            record: nil,
            failure: Failure.new(
              reason_code: ranking.failure.reason_code,
              detail: failure_detail(ranking.failure)
            )
          )
        end

        priority_by_identity = {}
        ranking.evaluations.each do |evaluation|
          priority_by_identity[evaluation.identity] = PriorityOutcome.new(
            tier: evaluation.tier, rule_index: evaluation.rule_index,
            predicate_unknown: evaluation.predicate_unknown
          )
        end
        selected_ids = {}
        ranking.selected.each { |evaluation| selected_ids[evaluation.identity] = true }

        # Selected evaluations come first in candidate rank order, then
        # the non-selected evaluations in canonical identity order; this
        # matches the frozen record verification (candidates are the
        # selected evaluations in order) and stays deterministic.
        evaluations = []
        ranking.selected.each do |evaluation|
          evaluations << build_evaluation(
            stage_data[evaluation.identity], priority_by_identity[evaluation.identity], true
          )
        end
        observed.each do |issue|
          identity = issue.identity
          next if selected_ids.key?(identity)

          evaluations << build_evaluation(
            stage_data[identity],
            priority_by_identity[identity] ||
              PriorityOutcome.new(tier: nil, rule_index: nil, predicate_unknown: false),
            false
          )
        end
        evaluations = evaluations.freeze

        candidates = ranking.selected.map do |evaluation|
          Candidate.new(issue: stage_data[evaluation.identity][:issue].ref, tier: evaluation.tier)
        end.freeze

        effective_doc = effective_policy_document(effective, config_doc)
        policy_binding = PolicyBinding.new(
          revision: frozen_string(policy_revision),
          profile: frozen_string(effective.profile),
          digest: Schema::CanonicalJson.digest(EFFECTIVE_POLICY_DIGEST_PREFIX, effective_doc),
          effective: effective_doc,
          origins: FieldOrigins.new(
            filter: effective.field_origins["filter"],
            priority: effective.field_origins["priority"]
          )
        )

        base = Record.new(
          selector: SelectorId.new(
            id: SELECTOR_ID, version: SELECTOR_VERSION, core_version: Dan::VERSION
          ),
          snapshot: SnapshotBinding.new(
            digest: snapshot.digest, ref: frozen_string(snapshot_ref),
            payload: retain_snapshot ? snapshot : nil
          ),
          policy: policy_binding,
          scope: snapshot.scope,
          coverage: snapshot.coverage,
          exclusions: exclusions,
          strategies: strategy_bindings(repo_policy),
          evaluations: evaluations,
          candidates: candidates,
          limits: Limits.new(max_candidates: max_candidates),
          digest: nil,
          operational: operational
        )
        record = Record.new(
          selector: base.selector, snapshot: base.snapshot, policy: base.policy,
          scope: base.scope, coverage: base.coverage, exclusions: base.exclusions,
          strategies: base.strategies, evaluations: base.evaluations,
          candidates: base.candidates, limits: base.limits,
          digest: base.compute_digest, operational: base.operational
        )
        Schema.assert_valid!("dan.selection-record/v1", record.to_h)
        Result.new(record: record, failure: nil)
      end

      def build_evaluation(data, priority_outcome, selected)
        issue = data[:issue]
        IssueEvaluation.new(
          issue: issue.ref,
          scope: StageResult.new(result: data[:scope].result, reasons: data[:scope].reasons),
          readiness: readiness_report(data[:readiness]),
          dependency: DependencyOutcome.new(
            result: data[:dependency].result,
            reasons: data[:dependency].reasons,
            blockers: data[:dependency].blockers
          ),
          availability: StageResult.new(
            result: data[:availability].result, reasons: data[:availability].reasons
          ),
          priority: priority_outcome,
          selected: selected
        )
      end

      def readiness_report(assessment)
        ReadinessReport.new(
          outcome: assessment.outcome,
          rules: assessment.rules.map { |outcome| rule_evaluation(outcome) }.freeze,
          empty_readiness_opt_in: assessment.empty_readiness_opt_in
        )
      end

      def rule_evaluation(outcome)
        RuleEvaluation.new(
          rule_id: outcome.rule_id,
          rule_version: outcome.rule_version,
          applicability: outcome.applicability,
          result: outcome.result,
          reason_code: outcome.reason_code,
          evidence: outcome.evidence,
          config: outcome.config,
          external: external_execution(outcome.external)
        )
      end

      def external_execution(external)
        return nil if external.nil?

        executable = external["executable"]
        ExternalExecution.new(
          executable: ExternalExecutable.new(
            id: executable["id"], version: executable["version"]
          ),
          argv_digest: external["argv_digest"],
          input_digest: external["input_digest"],
          response: external["response"],
          observation: external["observation"]
        )
      end

      # The retained effective policy document: the validated config
      # document plus the resolved profile, filter, priority and field
      # origins. Replay reconstructs the EffectivePolicy from it.
      def effective_policy_document(effective, config_doc)
        document = {
          "config" => config_doc,
          "profile" => effective.profile,
          "filter" => effective.filter,
          "priority" => effective.priority && priority_to_wire(effective.priority),
          "origins" => {
            "filter" => Domain::Results.lower(effective.field_origins["filter"]),
            "priority" => Domain::Results.lower(effective.field_origins["priority"])
          }
        }
        Domain.deep_freeze(document)
      end

      # Fail-closed rejection of a retained effective policy that does
      # not carry the document shape; run before any field of it is
      # dereferenced.
      def malformed_effective_policy!
        raise Schema::Error.new(
          Schema::Violation.new(
            path: ["policy", "effective"],
            code: "retained effective policy is malformed",
            detail: nil
          )
        )
      end

      def effective_policy_from_document(document, config)
        unless document.is_a?(Hash) && document["origins"].is_a?(Hash) &&
               valid_origin?(document["origins"]["filter"]) &&
               valid_origin?(document["origins"]["priority"])
          malformed_effective_policy!
        end
        origins = document["origins"]
        filter = document["filter"]
        unless filter.nil?
          # Copy before validating or dereferencing: schema checks and
          # the deep_freeze in effective_policy_document walk the value
          # without memoization, so the retained object must first be
          # expanded into a service-owned bounded tree — a shared-
          # reference condition DAG would otherwise amplify traversal
          # exponentially and freezing would mutate the caller's record.
          filter = copy_data(filter)
          Schema.assert_ref!("dan.config/v1#/$defs/condition", filter)
        end
        priority = nil
        unless document["priority"].nil?
          priority_copy = copy_data(document["priority"])
          Schema.assert_ref!("dan.config/v1#/$defs/priority", priority_copy)
          priority = Policy::Loader.decode_priority(priority_copy)
        end
        # Same contract as a live run: a non-null retained profile must
        # name a profile that exists in the retained config — a tampered
        # record naming an unknown profile fails closed, never verifies.
        profile = document["profile"]
        unless profile.nil? ||
               (profile.is_a?(String) && config.selection_profiles.key?(profile))
          raise Schema::Error.new(
            Schema::Violation.new(
              path: ["policy", "effective", "profile"],
              code: "unknown selection profile",
              detail: profile.is_a?(String) ? profile : nil
            )
          )
        end
        profile = frozen_string(profile)
        # The recorded field origins must be ones Policy::Resolver can
        # emit for the retained values: filter and priority resolve
        # from the invocation, the named profile or the default —
        # never repository_policy — and a profile origin carries the
        # named profile's own field. A redigested record whose origins
        # no live run could have produced fails closed.
        profile_entry = profile.nil? ? nil : config.selection_profiles[profile]
        profile_filter = profile_entry.nil? ? nil : profile_entry.filter
        profile_priority = profile_entry.nil? ? nil : profile_entry.priority
        check_retained_origin!("filter", origins["filter"], filter, profile_filter)
        check_retained_origin!("priority", origins["priority"], priority, profile_priority)
        Policy::EffectivePolicy.new(
          repository_policy: config.repository_policy,
          profile: profile,
          filter: filter,
          priority: priority,
          field_origins: config.repository_policy.origins.merge(
            "filter" => origins["filter"].to_sym,
            "priority" => origins["priority"].to_sym
          ).freeze
        )
      end

      def valid_origin?(value)
        value.is_a?(String) && ORIGIN_NAMES.include?(value)
      end

      # One retained field origin checked against the retained value
      # and the named profile's own field — the consistency a live
      # Policy::Resolver.resolve guarantees: an invocation field is
      # non-null, a profile field equals the profile's, a default is
      # null and the named profile carries no such field (a profile
      # that has one resolves :profile, never :default), and
      # repository_policy is never an origin for filter or priority
      # (only the resolved repository policy carries it).
      def check_retained_origin!(field, origin, value, profile_value)
        consistent =
          case origin
          when "invocation" then !value.nil?
          when "profile" then !profile_value.nil? && value == profile_value
          when "default" then value.nil? && profile_value.nil?
          else false
          end
        return if consistent

        raise Schema::Error.new(
          Schema::Violation.new(
            path: ["policy", "effective", "origins", field],
            code: "origin does not match the retained value",
            detail: origin
          )
        )
      end

      # The retained priority document must itself satisfy
      # dan.config/v1#/$defs/priority: an absent order_by stays absent —
      # a serialized null fails the schema and made the record
      # un-replayable.
      def priority_to_wire(policy)
        wire = {
          "rules" => policy.rules.map do |rule|
            { "when" => rule.when, "mandatory" => rule.mandatory == true }
          end
        }
        order = policy.order_by
        wire["order_by"] = {
          "field" => order_field_wire(order.field),
          "direction" => order_direction_wire(order.direction)
        } unless order.nil?
        wire
      end

      def order_field_wire(field)
        case field
        when :created_at then "created_at"
        when :identity then "identity"
        else raise ArgumentError, "unknown order_by field"
        end
      end

      def order_direction_wire(direction)
        case direction
        when :asc then "asc"
        when :desc then "desc"
        else raise ArgumentError, "unknown order_by direction"
        end
      end

      def strategy_bindings(repo_policy)
        repo_policy.dependencies.strategies.map do |strategy|
          id =
            case strategy.type
            when :github_native then "dependency-github-native"
            when :markdown_section then "dependency-markdown-section"
            else raise ArgumentError, "unknown dependency strategy type"
            end
          effective = {
            "type" => strategy_type_wire(strategy.type),
            "section" => strategy.section,
            "absent" => strategy_absent_wire(strategy.absent)
          }
          StrategyBinding.new(id: id, version: 1, effective: Domain.deep_freeze(effective))
        end.freeze
      end

      def strategy_type_wire(type)
        case type
        when :github_native then "github_native"
        when :markdown_section then "markdown_section"
        else raise ArgumentError, "unknown dependency strategy type"
        end
      end

      def strategy_absent_wire(absent)
        case absent
        when nil then nil
        when :empty then "empty"
        when :unknown then "unknown"
        else raise ArgumentError, "unknown dependency strategy absent contract"
        end
      end

      def check_completion_policy!(repo_policy)
        return if repo_policy.dependencies.completed_state_reasons == SUPPORTED_COMPLETED_STATE_REASONS

        raise Schema::Error.new(
          Schema::Violation.new(
            path: ["repository_policy", "dependencies", "completed_state_reasons"],
            code: "non-default completed_state_reasons are not supported by dan.selection-record/v1 verification",
            detail: nil
          )
        )
      end

      # Canonical UTF-8 identity String for exclusions/scope matching:
      # bytes valid UTF-8 under an ASCII-compatible tag (for example
      # ASCII-8BIT) are retagged to UTF-8 just like CanonicalJson emits
      # them, then frozen as a service-owned copy. Invalid/non-UTF-8
      # encoding tags fail closed with Schema::Error instead of leaking an
      # Encoding::CompatibilityError from comparison or sorting.
      def canonical_identity_string(value, path)
        unless value.is_a?(String) && value.encoding.ascii_compatible?
          raise Schema::Error.new(
            Schema::Violation.new(
              path: path, code: "identity must be a UTF-8 string", detail: nil
            )
          )
        end
        utf8 = if value.encoding == Encoding::UTF_8
                 value
               else
                 value.dup.force_encoding(Encoding::UTF_8)
               end
        unless utf8.valid_encoding?
          raise Schema::Error.new(
            Schema::Violation.new(
              path: path, code: "identity must be a UTF-8 string", detail: nil
            )
          )
        end
        utf8.dup.freeze
      end

      def canonical_exclusions!(exclusions, snapshot)
        scope_keys = snapshot.scope.map do |repo|
          [
            canonical_identity_string(repo.host, ["scope"]),
            canonical_identity_string(repo.repository, ["scope"])
          ]
        end
        seen = {}
        owned = exclusions.each_with_index.map do |ref, index|
          repo = ref.identity.repository
          path = ["exclusions", index]
          host = canonical_identity_string(repo.host, path)
          repository = canonical_identity_string(repo.repository, path)
          issue = canonical_identity_string(ref.identity.issue, path)
          identity = Domain::IssueIdentity.new(
            repository: Domain::RepositoryRef.new(
              host: host, repository: repository
            ),
            issue: issue
          )
          unless scope_keys.include?([host, repository])
            raise Schema::Error.new(
              Schema::Violation.new(
                path: path, code: "exclusion outside declared scope",
                detail: issue
              )
            )
          end
          if seen.key?(identity)
            raise Schema::Error.new(
              Schema::Violation.new(
                path: path, code: "duplicate scoped exclusion identity",
                detail: issue
              )
            )
          end
          seen[identity] = true
          Domain::IssueRef.new(identity: identity, display_number: ref.display_number)
        end
        owned.sort_by do |ref|
          [
            ref.identity.repository.host, ref.identity.repository.repository,
            ref.identity.issue,
            ref.display_number.nil? ? 0 : 1, ref.display_number || 0
          ]
        end.freeze
      end

      def validate_facts_by_issue!(facts_by_issue)
        unless facts_by_issue.is_a?(Hash) &&
               facts_by_issue.all? do |key, value|
                 key.is_a?(Domain::IssueIdentity) && value.is_a?(Hash)
               end
          raise ArgumentError, "facts_by_issue must map IssueIdentity to Hash values"
        end
      end

      def validate_inputs!(snapshot, config, exclusions, facts_by_issue, max_candidates,
                           retain_snapshot, snapshot_ref, policy_revision, profile)
        raise ArgumentError, "snapshot must be a Domain::Snapshot" unless snapshot.is_a?(Domain::Snapshot)
        raise ArgumentError, "config must be a Hash" unless config.is_a?(Hash)
        unless exclusions.is_a?(Array) && exclusions.all? { |ref| issue_ref?(ref) }
          raise ArgumentError, "exclusions must be an Array of IssueRef values"
        end
        validate_facts_by_issue!(facts_by_issue)
        unless max_candidates.is_a?(Integer) &&
               max_candidates >= MAX_CANDIDATES_MIN && max_candidates <= MAX_CANDIDATES_MAX
          raise ArgumentError, "max_candidates must be an Integer in 1..32"
        end
        unless retain_snapshot == true || retain_snapshot == false
          raise ArgumentError, "retain_snapshot must be a boolean"
        end
        if retain_snapshot == false && snapshot_ref.nil?
          raise ArgumentError, "retain_snapshot false requires a snapshot_ref"
        end
        unless snapshot_ref.nil? || snapshot_ref.is_a?(String)
          raise ArgumentError, "snapshot_ref must be a String or nil"
        end
        unless policy_revision.nil? || policy_revision.is_a?(String)
          raise ArgumentError, "policy_revision must be a String or nil"
        end
        unless profile.nil? || profile.is_a?(String)
          raise ArgumentError, "profile must be a String or nil"
        end
      end

      def build_operational_envelope(operational)
        if operational.nil?
          return OperationalEnvelope.new(
            started_at: nil, finished_at: nil, duration_ms: nil,
            request_ids: EMPTY_LIST, environment: nil
          )
        end
        unless operational.is_a?(Hash)
          raise ArgumentError, "operational must be a Hash or nil"
        end
        operational.each_key do |key|
          unless key.is_a?(String) && OPERATIONAL_KEYS.include?(key)
            raise ArgumentError, "unknown operational key"
          end
        end
        # The record is immutable end to end: the copies are deep-frozen
        # like every other retained field (the caller's own objects stay
        # unfrozen). operational is excluded from the digest, so a mutable
        # envelope would let callers mutate recorded metadata unchecked.
        wire = {
          "started_at" => copy_data(operational["started_at"]),
          "finished_at" => copy_data(operational["finished_at"]),
          "duration_ms" => copy_data(operational["duration_ms"]),
          # request_ids defaults to empty only when the caller omits the
          # key: an explicit nil or wrong type is malformed input —
          # silently coercing it would rewrite retained metadata the
          # digest does not cover.
          "request_ids" => copy_data(
            operational.key?("request_ids") ? operational["request_ids"] : EMPTY_LIST
          ),
          "environment" => copy_data(operational["environment"])
        }
        # Invalid value types fail closed here, not only at the trailing
        # record schema assertion: the incomplete_observation and
        # priority-failure paths return before that check, and the frozen
        # contract rejects invalid operational types on every path.
        Schema.assert_ref!("dan.selection-record/v1#/properties/operational", wire)
        OperationalEnvelope.new(
          started_at: Domain.deep_freeze(wire["started_at"]),
          finished_at: Domain.deep_freeze(wire["finished_at"]),
          duration_ms: Domain.deep_freeze(wire["duration_ms"]),
          request_ids: Domain.deep_freeze(wire["request_ids"]),
          environment: Domain.deep_freeze(wire["environment"])
        )
      end

      def facts_for(identity, facts_by_issue)
        facts_by_issue.fetch(identity, EMPTY_FACTS)
      end

      def failure_detail(failure)
        detail = {}
        detail["rule_index"] = failure.rule_index unless failure.rule_index.nil?
        unless failure.identity.nil?
          repo = failure.identity.repository
          detail["identity"] = {
            "repository" => { "host" => repo.host, "repository" => repo.repository },
            "issue" => failure.identity.issue
          }
        end
        Domain.deep_freeze(detail)
      end

      # expected_digest is the retained record's stored digest;
      # actual_digest is the digest derived from the evidence at hand —
      # the recomputed record's digest, or the retained record's own
      # content digest when the stored digest failed self-integrity.
      def replay_mismatch(record, actual_digest)
        Failure.new(
          reason_code: "replay_mismatch",
          detail: Domain.deep_freeze(
            {
              "expected_digest" => record.digest,
              "actual_digest" => actual_digest
            }
          )
        )
      end

      # Fail-closed rejection of a retained record whose components do
      # not carry the decoded shapes replay dereferences.
      def malformed_record!
        raise Schema::Error.new(
          Schema::Violation.new(
            path: [], code: "retained record is malformed", detail: nil
          )
        )
      end

      # Deep shapes replay dereferences inside a retained issue
      # reference: ReplayHost and availability both follow
      # identity.repository to name the issue, and canonical_exclusions!
      # sorts the identity fields — every field a comparison or
      # dereference reaches must carry its wire type (dan.snapshot/v1
      # $defs/issueRef), not just the right class.
      def issue_ref?(ref)
        ref.is_a?(Domain::IssueRef) &&
          ref.identity.is_a?(Domain::IssueIdentity) &&
          ref.identity.repository.is_a?(Domain::RepositoryRef) &&
          ref.identity.repository.host.is_a?(String) &&
          ref.identity.repository.repository.is_a?(String) &&
          ref.identity.issue.is_a?(String) &&
          (ref.display_number.nil? ||
           (ref.display_number.is_a?(Integer) &&
            ref.display_number >= 1 &&
            ref.display_number <= (2**64 - 1)))
      end

      # Retained binding and selector fields are wire-typed before replay
      # echoes them, canonicalizes them, or calls frozen_string on them:
      # a digest-consistent malformed binding is malformed retained data
      # (Schema::Error), never a TypeError or a replay_mismatch reported
      # as if only the semantic digest differed.
      def replayable_record_shape?(record)
        snapshot = record.snapshot
        policy = record.policy
        selector = record.selector
        selector.is_a?(SelectorId) &&
          schema_string?("dan.selection-record/v1#/$defs/adapter", selector.id) &&
          selector.version.is_a?(Integer) &&
          selector.version >= 1 && selector.version <= 4_294_967_295 &&
          schema_string?("dan.selection-record/v1#/$defs/id", selector.core_version) &&
          schema_string?("dan.selection-record/v1#/$defs/digest", record.digest) &&
          snapshot.is_a?(SnapshotBinding) &&
          schema_string?("dan.selection-record/v1#/$defs/digest", snapshot.digest) &&
          (snapshot.ref.nil? ||
           schema_string?("dan.selection-record/v1#/$defs/id", snapshot.ref)) &&
          (snapshot.payload.nil? || snapshot.payload.is_a?(Domain::Snapshot)) &&
          policy.is_a?(PolicyBinding) &&
          (policy.revision.nil? ||
           schema_string?("dan.selection-record/v1#/$defs/id", policy.revision)) &&
          (policy.profile.nil? ||
           schema_string?("dan.selection-record/v1#/$defs/id", policy.profile)) &&
          schema_string?("dan.selection-record/v1#/$defs/digest", policy.digest) &&
          policy.effective.is_a?(Hash) &&
          policy.origins.is_a?(FieldOrigins) &&
          valid_origin_symbol?(policy.origins.filter) &&
          valid_origin_symbol?(policy.origins.priority) &&
          record.exclusions.is_a?(Array) &&
          record.exclusions.all? { |ref| issue_ref?(ref) } &&
          record.evaluations.is_a?(Array) &&
          record.evaluations.all? { |entry| replayable_evaluation?(entry) } &&
          record.limits.is_a?(Limits) &&
          record.limits.max_candidates.is_a?(Integer) &&
          record.limits.max_candidates >= MAX_CANDIDATES_MIN &&
          record.limits.max_candidates <= MAX_CANDIDATES_MAX &&
          record.operational.is_a?(OperationalEnvelope)
      end

      def schema_string?(ref, value)
        value.is_a?(String) && Schema.check_ref(ref, value).empty?
      end

      def valid_origin_symbol?(value)
        value.is_a?(Symbol) && ORIGIN_SYMBOLS.include?(value)
      end

      # Deep shapes replay dereferences inside a retained issue
      # evaluation: ReplayHost reads the issue identity and walks
      # readiness rules, including each external execution's
      # executable.
      def replayable_evaluation?(entry)
        return false unless entry.is_a?(IssueEvaluation) && issue_ref?(entry.issue)

        readiness = entry.readiness
        return false unless readiness.is_a?(ReadinessReport) &&
                            readiness.rules.is_a?(Array)

        readiness.rules.all? do |rule|
          rule.is_a?(RuleEvaluation) &&
            (rule.external.nil? ||
             (rule.external.is_a?(ExternalExecution) &&
              rule.external.executable.is_a?(ExternalExecutable)))
        end
      end

      # Strings the record retains are service-owned frozen copies: a
      # caller mutating its own strings after the run can neither change
      # recorded content (digest invalidation) nor find its objects
      # frozen by the service.
      def frozen_string(value)
        value.nil? ? nil : value.dup.freeze
      end

      # Bounded deep copy of untrusted data into fresh containers, the
      # same gate the engine applies to injected data
      # (Readiness::Engine.copy_value): nesting past the validator's
      # data bound, a cyclic reference, or expansion past the node
      # budget fails closed with Schema::Error instead of recursing
      # without limit. Shared acyclic structure is expanded per
      # occurrence rather than preserved: the copy always comes out a
      # bounded tree, so the traversals downstream of it
      # (Schema.assert_valid!, Domain.deep_freeze, canonical digests)
      # can never amplify a small shared-reference DAG into exponential
      # work.
      def copy_data(node, depth = 0, active = {}, budget = [MAX_COPY_NODES], bound = budget[0],
                    string_state = nil)
        strings = string_state || { seen: {}, expanded: 0, unique: 0 }
        if node.is_a?(Hash) || node.is_a?(Array)
          if depth > Schema::Validator::MAX_DEPTH
            raise Schema::Error.new(
              Schema::Violation.new(
                path: ["$"], code: "exceeds maximum nesting depth",
                detail: Schema::Validator::MAX_DEPTH
              )
            )
          end
        end
        if (budget[0] -= 1) < 0
          raise Schema::Error.new(
            Schema::Violation.new(
              path: ["$"], code: "value expands past the copy bound",
              detail: bound
            )
          )
        end
        case node
        when Hash, Array
          id = node.object_id
          if active[id]
            raise Schema::Error.new(
              Schema::Violation.new(
                path: ["$"], code: "cyclic value cannot be copied", detail: nil
              )
            )
          end

          copy = node.is_a?(Hash) ? {} : []
          active[id] = true
          begin
            if node.is_a?(Hash)
              node.each do |key, value|
                copy[copy_data(key, depth + 1, active, budget, bound, strings)] =
                  copy_data(value, depth + 1, active, budget, bound, strings)
              end
            else
              node.each do |value|
                copy << copy_data(value, depth + 1, active, budget, bound, strings)
              end
            end
          ensure
            active.delete(id)
          end
          copy
        when String
          bytes = node.bytesize
          strings[:expanded] += bytes
          unless strings[:seen].key?(node.object_id)
            strings[:seen][node.object_id] = true
            strings[:unique] += bytes
          end
          if strings[:expanded] - strings[:unique] > MAX_SHARED_COPY_BYTES
            raise Schema::Error.new(
              Schema::Violation.new(
                path: ["$"], code: "value expands past the copy bound",
                detail: MAX_SHARED_COPY_BYTES
              )
            )
          end
          node.dup
        else
          node
        end
      end

      def identity_key(identity)
        [identity.repository.host, identity.repository.repository, identity.issue]
      end

      # Replay host: returns retained external-rule observations matched
      # by request_id and never spawns a process. The request id binds the
      # full dan.rule/v1 request (rule, issue projection, declared-input
      # facts and config), so only a retained response echoing a valid
      # engine-issued request id can be matched. A missing, opaque,
      # foreign or unverifiable retained observation yields a nil response
      # (UNKNOWN) and replay surfaces replay_mismatch — an unbound
      # retained outcome is never guessed from identity/rule/config.
      class ReplayHost
        # Retained rule config/evidence and external wire parts are
        # untrusted: they are copied through the service's bounded
        # copy_data before use, so hashing them or freezing echoed
        # metadata cannot amplify a shared-reference DAG into exponential
        # work or mutate the caller's record.
        def initialize(record, copier)
          observations = {}
          record.evaluations.each do |evaluation|
            evaluation.readiness.rules.each do |rule|
              copier.call(rule.config)
              copier.call(rule.evidence)
              external = rule.external
              next if external.nil?

              response = external.response
              request_id = response.is_a?(Hash) ? response["request_id"] : nil
              next unless request_id.is_a?(String) && request_id.start_with?("req-")
              next if observations.key?(request_id)

              external_wire = {
                "executable" => {
                  "id" => external.executable.id,
                  "version" => external.executable.version
                },
                "argv_digest" => external.argv_digest,
                "input_digest" => external.input_digest,
                "response" => copier.call(response),
                "observation" => copier.call(external.observation)
              }
              observations[request_id] = Readiness::Observation.new(
                response: external_wire["response"],
                external: external_wire
              )
            end
          end
          @observations = observations.freeze
        end

        def observe(request)
          if request.is_a?(Hash)
            retained = @observations[request["request_id"]]
            return retained unless retained.nil?
          end
          Readiness::Observation.new(response: nil, external: nil)
        end
      end
    end
  end
end
