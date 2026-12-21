# frozen_string_literal: true

require_relative "results"

module Dan
  module Domain
    # An observed linked-PR / in-flight fact. A nil state means the fact
    # could not be resolved, which is recorded as unknown, never dropped.
    InFlightFact = Data.define(:kind, :ref, :state)

    # A normalized issue observation (dan.snapshot/v1). Nullable members
    # record unobserved facts explicitly: nil is distinct from false or an
    # empty list and surfaces via missing_facts instead of being coerced.
    Issue = Data.define(
      :ref, :revision, :content_digest, :title, :body, :labels,
      :milestone, :state, :state_reason, :created_at, :updated_at,
      :in_flight
    ) do
      # Facts whose nil means "required but unobserved". milestone and
      # display_number are legitimately absent metadata, and state_reason
      # only counts as missing when the issue is closed — a closure with
      # unknown reason is Unknown per the dependency contract.
      FACT_FIELDS = %i[
        revision content_digest title body labels state state_reason
        created_at updated_at in_flight
      ].freeze

      def identity = ref.identity

      def display_number = ref.display_number

      # An issue can be proposed only when both halves of the source
      # binding are observed; otherwise it is recorded as UNKNOWN.
      def proposal_bound?
        !revision.nil? && !content_digest.nil?
      end

      # Names of required facts that were not observed. A missing-fact
      # snapshot is valid; these entries become UNKNOWN evidence later.
      def missing_facts
        FACT_FIELDS.select { |field| fact_missing?(field) }.freeze
      end

      # Wire projection in the dan.snapshot/v1 observedIssue shape. Used
      # by the snapshot digest document and by dan.rule/v1 requests so the
      # external rule contract receives exactly the normalized projection.
      def to_h
        {
          "repository" => {
            "host" => identity.repository.host,
            "repository" => identity.repository.repository
          },
          "issue" => identity.issue,
          "display_number" => display_number,
          "revision" => revision,
          "content_digest" => content_digest,
          "title" => title,
          "body" => body,
          "labels" => labels,
          "milestone" => milestone,
          "state" => state && Results.lower(state),
          "state_reason" => state_reason,
          "created_at" => created_at,
          "updated_at" => updated_at,
          "in_flight" => in_flight&.map do |fact|
            { "kind" => fact.kind, "ref" => fact.ref, "state" => fact.state }
          end
        }
      end

      private

      def fact_missing?(field)
        case field
        when :revision then revision.nil?
        when :content_digest then content_digest.nil?
        when :title then title.nil?
        when :body then body.nil?
        when :labels then labels.nil?
        when :state then state.nil?
        when :state_reason then state == :closed && state_reason.nil?
        when :created_at then created_at.nil?
        when :updated_at then updated_at.nil?
        when :in_flight then in_flight.nil?
        else false
        end
      end
    end
  end
end
