# frozen_string_literal: true

require_relative "../schema"
require_relative "../domain/freeze"
require_relative "config"
require_relative "loader"

module Dan
  module Policy
    # Resolves the effective policy for one invocation (technical-spec
    # section 5): repository policy is non-overridable, then at most one
    # named profile supplies selection policy, then whole-field
    # invocation overrides replace the profile's Filter/Priority
    # entirely. Every resolved field's origin is recorded.
    #
    # `filter`/`priority` keyword arguments take decoded condition /
    # priority hashes, or UNSET to mean "not provided". An explicitly
    # provided empty Filter — the all-of-nothing condition — is a real
    # override: it replaces the profile's Filter and widens the scope
    # back to repository-policy scope; it cannot bypass standing
    # exclusions. A resolution failure raises Schema::Error: invalid
    # configuration produces no candidates.
    module Resolver
      UNSET = Object.new.freeze

      module_function

      def resolve(config, profile_name: nil, filter: UNSET, priority: UNSET)
        unless filter.equal?(UNSET)
          Schema.assert_ref!("dan.config/v1#/$defs/condition", filter)
          filter = Domain.deep_freeze(filter)
        end
        unless priority.equal?(UNSET)
          Schema.assert_ref!("dan.config/v1#/$defs/priority", priority)
          priority = Domain.deep_freeze(priority)
        end

        profile = nil
        if profile_name
          profile = config.selection_profiles[profile_name]
          unless profile
            raise Schema::Error.new(
              Schema::Violation.new(
                path: ["selection_profiles"],
                code: "unknown selection profile",
                detail: profile_name
              )
            )
          end
        end

        # Avoid `profile&.filter` / `profile&.priority` on this Spinel pin:
        # D-01 mis-dispatches the blockless-Enumerator names `filter` and
        # `priority` through safe navigation. Explicit branches preserve the
        # same CRuby semantics (docs/spinel-upstream-tracker.md D-01).
        profile_filter = profile.nil? ? nil : profile.filter
        profile_priority = profile.nil? ? nil : profile.priority

        resolved_filter, filter_origin =
          if !filter.equal?(UNSET)
            [filter, :invocation]
          elsif profile_filter
            [profile_filter, :profile]
          else
            [nil, :default]
          end

        resolved_priority, priority_origin =
          if !priority.equal?(UNSET)
            [priority, :invocation]
          elsif profile_priority
            [profile_priority, :profile]
          else
            [nil, :default]
          end

        EffectivePolicy.new(
          repository_policy: config.repository_policy,
          profile: profile_name,
          filter: resolved_filter,
          priority: resolved_priority && Loader.decode_priority(resolved_priority),
          field_origins: config.repository_policy.origins.merge(
            "filter" => filter_origin,
            "priority" => priority_origin
          ).freeze
        )
      end
    end
  end
end
