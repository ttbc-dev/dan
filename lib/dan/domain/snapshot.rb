# frozen_string_literal: true

module Dan
  module Domain
    # Which adapter produced the observation.
    SourceInfo = Data.define(:adapter, :version)

    # Explicit per-aspect observation coverage: :complete, :incomplete or
    # :unknown. A partial read is recorded, never reported as success.
    Coverage = Data.define(:issues, :dependencies, :in_flight) do
      def complete?
        issues == :complete && dependencies == :complete && in_flight == :complete
      end
    end

    # An immutable normalized observation (dan.snapshot/v1). The semantic
    # digest covers every field except observed_at: observation timing is
    # volatile and is not part of semantic identity.
    Snapshot = Data.define(
      :observed_at, :source, :scope, :complete, :issues, :dependencies,
      :coverage
    ) do
      def self.schema_id = "dan.snapshot/v1"
      def self.digest_prefix = "dan.snapshot/v1:"

      def to_h
        {
          "schema" => self.class.schema_id,
          "observed_at" => observed_at,
          "source" => { "adapter" => source.adapter, "version" => source.version },
          "scope" => scope.map { |r| { "host" => r.host, "repository" => r.repository } },
          "complete" => complete,
          "issues" => issues.map { |issue| issue_h(issue) },
          "dependencies" => dependencies.map { |edge| edge_h(edge) },
          "coverage" => {
            "issues" => Results.lower(coverage.issues),
            "dependencies" => Results.lower(coverage.dependencies),
            "in_flight" => Results.lower(coverage.in_flight)
          }
        }
      end

      # Canonical semantic document: the full observation minus the
      # volatile observed_at timestamp.
      def semantic_h
        to_h.reject { |key, _| key == "observed_at" }
      end

      def digest
        Schema::CanonicalJson.digest(self.class.digest_prefix, semantic_h)
      end

      private

      def issue_h(issue)
        {
          "repository" => repository_h(issue.identity.repository),
          "issue" => issue.identity.issue,
          "display_number" => issue.display_number,
          "revision" => issue.revision,
          "content_digest" => issue.content_digest,
          "title" => issue.title,
          "body" => issue.body,
          "labels" => issue.labels,
          "milestone" => issue.milestone,
          "state" => issue.state && Results.lower(issue.state),
          "state_reason" => issue.state_reason,
          "created_at" => issue.created_at,
          "updated_at" => issue.updated_at,
          "in_flight" => issue.in_flight&.map do |fact|
            { "kind" => fact.kind, "ref" => fact.ref, "state" => fact.state }
          end
        }
      end

      def edge_h(edge)
        {
          "source" => identity_h(edge.source),
          "target" => edge.target && identity_h(edge.target),
          "target_ref" => edge.target_ref,
          "origin" => edge.origin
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
  end
end
