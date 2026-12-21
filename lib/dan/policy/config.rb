# frozen_string_literal: true

module Dan
  module Policy
    # Standing exclusions: labels and scoped identities that are never
    # selectable regardless of profile or invocation.
    Exclusions = Data.define(:labels, :issues)

    # One configured readiness rule. `when` is the decoded condition hash
    # or nil — nil applies the rule to every issue in scope.
    RuleEntry = Data.define(:type, :version, :params, :when)

    # The mandatory readiness policy. allow_empty is the explicit opt-in
    # that makes an empty rule list — and the runtime zero-applicable
    # case — legal instead of invalid/UNKNOWN.
    ReadinessPolicy = Data.define(:rules, :allow_empty)

    # One dependency extraction strategy. `section` and `absent` are nil
    # for :github_native; absent is :empty or :unknown for
    # :markdown_section (what an absent optional section means under
    # complete observation).
    DependencyStrategy = Data.define(:type, :section, :absent)

    # Dependency policy: extraction strategies plus the closed-state
    # reasons that count as completion (default ["completed"]).
    DependencyPolicy = Data.define(:strategies, :completed_state_reasons)

    # Availability policy: which issue states are selectable; v0.1
    # freezes this to [:open].
    AvailabilityPolicy = Data.define(:selectable_states)

    # Hard limits for one external-process rule (spec section 7.1).
    RuleLimits = Data.define(
      :max_request_bytes, :max_response_bytes, :max_wall_ms,
      :max_stderr_bytes
    )

    # Registration of one custom rule: explicit argv, allowlisted
    # environment variable names (never values), declared input names and
    # hard limits.
    CustomRule = Data.define(:id, :version, :argv, :env_allowlist, :inputs, :limits)

    # The non-overridable standing policy. No invocation or profile may
    # relax any part of it. origins records per-field provenance:
    # :repository_policy when declared, :default when the loader filled
    # the built-in default.
    RepositoryPolicy = Data.define(
      :exclusions, :readiness, :dependencies, :availability, :custom_rules,
      :origins
    )

    # One ordered priority rule: the first rule whose condition matches
    # assigns the tier. mandatory marks the predicate as required for a
    # reliable order: an UNKNOWN evaluation then fails the invocation
    # top-level instead of falling back to the default tier.
    PriorityRule = Data.define(:when, :mandatory)

    # Within-tier stable sort; scoped identity ascending is always the
    # final tiebreaker after it.
    OrderBy = Data.define(:field, :direction)

    # Priority policy: ordered first-match rules plus the within-tier
    # sort. rules may be empty — every candidate lands in the default
    # tier.
    PriorityPolicy = Data.define(:rules, :order_by)

    # A named reusable selection policy: filter and priority only.
    Profile = Data.define(:name, :filter, :priority)

    # A validated dan.config/v1 document as immutable values.
    Config = Data.define(:repository_policy, :selection_profiles)

    # The effective policy for one invocation: repository policy merged
    # with at most one named profile plus whole-field invocation
    # overrides. field_origins maps each resolved field name to its
    # Results::POLICY_ORIGIN source.
    EffectivePolicy = Data.define(
      :repository_policy, :profile, :filter, :priority, :field_origins
    )
  end
end
