# frozen_string_literal: true

require_relative "../schema"
require_relative "freeze"
require_relative "results"
require_relative "identity"
require_relative "issue"
require_relative "dependency_edge"
require_relative "snapshot"
require_relative "rule_contract"

module Dan
  module Domain
    # Decodes decoded-JSON documents into immutable domain values.
    # Validation is fail-closed: structural violations and cross-field
    # inconsistencies raise Schema::Error; schema-valid documents with
    # absent facts produce values exposing missing_facts (INV-013).
    module Loader
      module_function

      def snapshot(data)
        Schema.assert_valid!(Snapshot.schema_id, data)
        data = Domain.deep_freeze(data)

        scope = data["scope"].map do |entry|
          RepositoryRef.new(host: entry["host"], repository: entry["repository"])
        end.freeze
        scope_keys = scope.map { |repo| [repo.host, repo.repository] }.freeze

        issues = []
        seen = {}
        data["issues"].each_with_index do |entry, index|
          ref = decode_issue_ref(entry)
          in_scope!(ref.identity.repository, scope_keys, ["issues", index])
          ident = ref.identity
          if seen[ident]
            raise Schema::Error.new(
              Schema::Violation.new(path: ["issues", index], code: "duplicate scoped identity", detail: ident.issue)
            )
          end
          seen[ident] = true
          issues << decode_issue(ref, entry)
        end
        issues = issues.freeze

        edges = data["dependencies"].each_with_index.map do |entry, index|
          source = decode_identity(entry["source"])
          target = entry["target"] && decode_identity(entry["target"])
          target_ref = entry["target_ref"]
          unless seen[source]
            raise Schema::Error.new(
              Schema::Violation.new(path: ["dependencies", index], code: "source is not an observed issue", detail: nil)
            )
          end
          if target.nil? && target_ref.nil?
            raise Schema::Error.new(
              Schema::Violation.new(path: ["dependencies", index], code: "neither target nor target_ref recorded", detail: nil)
            )
          end
          if target
            in_scope!(target.repository, scope_keys, ["dependencies", index, "target"])
            unless seen[target]
              raise Schema::Error.new(
                Schema::Violation.new(path: ["dependencies", index, "target"], code: "target is not an observed issue", detail: nil)
              )
            end
          end
          DependencyEdge.new(source: source, target: target, target_ref: target_ref, origin: entry["origin"])
        end.freeze

        coverage_h = data["coverage"]
        coverage = Coverage.new(
          issues: coverage_h["issues"].to_sym,
          dependencies: coverage_h["dependencies"].to_sym,
          in_flight: coverage_h["in_flight"].to_sym
        )
        # The snapshot-level flag must agree with the declared aspect
        # coverage in both directions: a contradictory pair is invalid
        # input, not something downstream stages may reinterpret.
        if data["complete"] && !coverage.complete?
          raise Schema::Error.new("complete: true requires every coverage aspect to be 'complete'")
        elsif !data["complete"] && coverage.complete?
          raise Schema::Error.new("complete: false contradicts every coverage aspect being 'complete'")
        end

        src = data["source"]
        Snapshot.new(
          observed_at: data["observed_at"],
          source: SourceInfo.new(adapter: src["adapter"], version: src["version"]),
          scope: scope,
          complete: data["complete"],
          issues: issues,
          dependencies: edges,
          coverage: coverage
        )
      end

      def rule_message(data)
        Schema.assert_valid!("dan.rule/v1", data)
        data = Domain.deep_freeze(data)
        rule = decode_rule_ref(data["rule"])

        case data["message"]
        when "request"
          ref = decode_issue_ref(data["issue"])
          RuleRequest.new(
            request_id: data["request_id"],
            rule: rule,
            issue: decode_issue(ref, data["issue"]),
            facts: data["facts"],
            config: data["config"]
          )
        when "response"
          RuleResponse.new(
            request_id: data["request_id"],
            rule: rule,
            result: Results.outcome(data["result"]),
            reason_code: data["reason_code"],
            reason: data["reason"],
            evidence: data["evidence"]
          )
        else
          raise Schema::Error.new("message: unrecognized dan.rule/v1 message")
        end
      end

      def record(data)
        Schema.assert_valid!("dan.selection-record/v1", data)
        Selection.decode_record(data)
      end

      def decode_repository(entry)
        RepositoryRef.new(host: entry["host"], repository: entry["repository"])
      end

      def decode_identity(entry)
        IssueIdentity.new(repository: decode_repository(entry["repository"]), issue: entry["issue"])
      end

      def decode_issue_ref(entry)
        IssueRef.new(identity: decode_identity(entry), display_number: entry["display_number"])
      end

      def decode_issue(ref, entry)
        Issue.new(
          ref: ref,
          revision: entry["revision"],
          content_digest: entry["content_digest"],
          title: entry["title"],
          body: entry["body"],
          labels: entry["labels"]&.freeze,
          milestone: entry["milestone"],
          state: entry["state"]&.to_sym,
          state_reason: entry["state_reason"],
          created_at: entry["created_at"],
          updated_at: entry["updated_at"],
          in_flight: entry["in_flight"]&.map do |fact|
            InFlightFact.new(kind: fact["kind"], ref: fact["ref"], state: fact["state"])
          end&.freeze
        )
      end

      def decode_rule_ref(entry)
        RuleRef.new(id: entry["id"], version: entry["version"])
      end

      def in_scope!(repo, scope_keys, path)
        return if scope_keys.include?([repo.host, repo.repository])

        raise Schema::Error.new(
          Schema::Violation.new(
            path: path, code: "outside declared scope", detail: [repo.host, repo.repository]
          )
        )
      end
    end
  end
end
