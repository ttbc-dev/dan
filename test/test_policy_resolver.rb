# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestPolicyResolver < Minitest::Test
  FIXTURE = File.expand_path("fixtures/config/valid-full.json", __dir__)

  def config
    Dan::Policy::Loader.config(JSON.parse(File.read(FIXTURE)))
  end

  def test_bare_resolution_uses_defaults_only
    effective = Dan::Policy::Resolver.resolve(config)

    assert_nil effective.profile
    assert_nil effective.filter
    assert_nil effective.priority
    assert_equal :default, effective.field_origins["filter"]
    assert_equal :default, effective.field_origins["priority"]
    assert_equal :repository_policy, effective.field_origins["readiness"]
  end

  def test_named_profile_supplies_filter_and_priority
    effective = Dan::Policy::Resolver.resolve(config, profile_name: "milestone")

    assert_equal "milestone", effective.profile
    assert_equal({ "all" => [{ "milestone" => "v0.5" }] }, effective.filter)
    assert_equal :created_at, effective.priority.order_by.field
    assert_equal :profile, effective.field_origins["filter"]
    assert_equal :profile, effective.field_origins["priority"]
  end

  def test_profile_with_null_fields_falls_back_to_default
    effective = Dan::Policy::Resolver.resolve(config, profile_name: "open-ended")

    assert_equal "open-ended", effective.profile
    assert_nil effective.filter
    assert_nil effective.priority
    assert_equal :default, effective.field_origins["filter"]
    assert_equal :default, effective.field_origins["priority"]
  end

  def test_invocation_filter_overrides_profile_wholesale
    widen = { "all" => [] }
    effective = Dan::Policy::Resolver.resolve(
      config, profile_name: "bug-fix", filter: widen
    )

    # The explicit empty filter replaces the profile filter entirely —
    # scope widens to repository-policy scope, never past it.
    assert_equal({ "all" => [] }, effective.filter)
    assert_equal :invocation, effective.field_origins["filter"]
    # Priority is untouched by a filter override.
    assert_equal :profile, effective.field_origins["priority"]
    refute_nil effective.priority
  end

  def test_invocation_priority_overrides_profile
    priority = {
      "rules" => [{ "when" => { "label" => "severity:blocker" } }],
      "order_by" => { "field" => "identity", "direction" => "desc" }
    }
    effective = Dan::Policy::Resolver.resolve(
      config, profile_name: "bug-fix", priority: priority
    )

    assert_equal :identity, effective.priority.order_by.field
    assert_equal :desc, effective.priority.order_by.direction
    assert_equal 1, effective.priority.rules.size
    assert_equal :invocation, effective.field_origins["priority"]
    assert_equal :profile, effective.field_origins["filter"]
  end

  def test_invocation_override_without_profile
    effective = Dan::Policy::Resolver.resolve(
      config, filter: { "label" => "type:bug" }
    )
    assert_equal({ "label" => "type:bug" }, effective.filter)
    assert_equal :invocation, effective.field_origins["filter"]
  end

  def test_unknown_profile_is_an_error
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::Resolver.resolve(config, profile_name: "nope")
    end
    assert_includes error.violations.map(&:code), "unknown selection profile"
  end

  def test_invalid_invocation_filter_is_rejected
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::Resolver.resolve(config, filter: { "bogus" => [] })
    end
    refute_empty error.violations
  end

  def test_invalid_invocation_priority_is_rejected
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::Resolver.resolve(
        config, priority: { "order_by" => { "field" => "magic" } }
      )
    end
    refute_empty error.violations
  end

  def test_repository_policy_is_never_overridable
    effective = Dan::Policy::Resolver.resolve(
      config,
      profile_name: "milestone",
      filter: { "all" => [] },
      priority: { "rules" => [], "order_by" => { "field" => "created_at", "direction" => "desc" } }
    )
    # Standing exclusions and readiness survive any override.
    assert_equal %w[status:blocked type:meta], effective.repository_policy.exclusions.labels
    assert_equal 4, effective.repository_policy.readiness.rules.size
    assert_equal :repository_policy, effective.field_origins["exclusions"]
    assert_equal :repository_policy, effective.field_origins["readiness"]
  end
end
