# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestPolicyLoader < Minitest::Test
  FIXTURES = File.expand_path("fixtures/config", __dir__)

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURES, name)))
  end

  def load(name)
    Dan::Policy::Loader.config(fixture(name))
  end

  def test_valid_full_config_decodes
    config = load("valid-full.json")
    repo = config.repository_policy

    assert_equal %w[status:blocked type:meta], repo.exclusions.labels
    assert_equal 1, repo.exclusions.issues.size
    assert_equal "I_kwDO_frozen", repo.exclusions.issues.first.issue

    assert_equal 4, repo.readiness.rules.size
    rule = repo.readiness.rules[3]
    assert_equal "custom/design-approved", rule.type
    assert_equal 2, rule.version
    assert_equal({ "label" => "type:feature" }, rule.when)
    assert_equal false, repo.readiness.allow_empty

    assert_equal %i[github_native markdown_section], repo.dependencies.strategies.map(&:type)
    assert_equal "Dependencies", repo.dependencies.strategies[1].section
    assert_equal :unknown, repo.dependencies.strategies[1].absent
    assert_equal ["completed"], repo.dependencies.completed_state_reasons
    assert_equal [:open], repo.availability.selectable_states

    custom = repo.custom_rules.first
    assert_equal "custom/design-approved", custom.id
    assert_equal ["/opt/rules/design-check", "--strict"], custom.argv
    assert_equal ["RULES_HOME"], custom.env_allowlist
    assert_equal 30_000, custom.limits.max_wall_ms

    assert_equal 3, config.selection_profiles.size
    milestone = config.selection_profiles.fetch("milestone")
    assert_equal({ "all" => [{ "milestone" => "v0.5" }] }, milestone.filter)
    assert_equal 2, milestone.priority.rules.size
    assert_equal :created_at, milestone.priority.order_by.field
    assert_nil config.selection_profiles.fetch("open-ended").filter
  end

  def test_valid_minimal_config_decodes_with_defaults
    config = load("valid-minimal.json")
    repo = config.repository_policy

    assert_empty repo.readiness.rules
    assert_equal true, repo.readiness.allow_empty
    assert_empty repo.exclusions.labels
    assert_empty repo.dependencies.strategies
    assert_equal ["completed"], repo.dependencies.completed_state_reasons
    assert_equal [:open], repo.availability.selectable_states
    assert_empty config.selection_profiles
  end

  def test_origins_track_declared_vs_default_fields
    full = load("valid-full.json").repository_policy.origins
    assert_equal :repository_policy, full["exclusions"]
    assert_equal :repository_policy, full["availability"]

    minimal = load("valid-minimal.json").repository_policy.origins
    assert_equal :default, minimal["exclusions"]
    assert_equal :default, minimal["availability"]
    assert_equal :repository_policy, minimal["readiness"]
  end

  def test_decoded_values_are_frozen
    config = load("valid-full.json")
    assert config.repository_policy.exclusions.labels.frozen?
    assert config.repository_policy.readiness.rules.frozen?
    assert config.selection_profiles.frozen?
    assert_raises(FrozenError) { config.repository_policy.exclusions.labels << "x" }
  end

  def test_invalid_fixtures_are_rejected
    expectations = {
      "unknown-key.json" => "unknown key",
      "empty-rules.json" => "empty readiness rules require explicit allow_empty",
      "unknown-builtin.json" => "unknown builtin rule",
      "bad-rule-version.json" => "unregistered rule version",
      "unregistered-custom.json" => "rule references an unregistered custom rule",
      "ambiguous-condition.json" => "matches no alternative, expected exactly one",
      "bad-param-type.json" => "rule param has wrong type",
      "bad-schema-id.json" => "expected constant value",
      "custom-argv-bare-name.json" => "violates pattern",
      "bad-section.json" => "matches no alternative, expected exactly one",
      "bad-section-empty.json" => "matches no alternative, expected exactly one"
    }
    expectations.each do |name, code|
      error = assert_raises(Dan::Schema::Error) { load(File.join("invalid", name)) }
      assert_includes error.violations.map(&:code), code,
                      "#{name}: expected violation #{code}, got #{error.violations.map(&:code)}"
    end
  end

  def test_builtin_rules_registry_is_deeply_frozen
    spec = Dan::Readiness::BUILTIN_RULES["builtin/required_section"]
    assert spec.frozen?
    assert spec["required"].frozen?
    assert spec["optional"].frozen?
    assert_raises(FrozenError) { spec["version"] = 99 }
    assert_raises(FrozenError) { spec["required"]["section"] = "integer" }
    assert_raises(FrozenError) { spec["optional"]["bogus"] = "string" }
  end

  def test_version_space_matches_rule_contract
    data = fixture("valid-full.json")
    data["repository_policy"]["custom_rules"].first["version"] = 4294967295
    data["repository_policy"]["readiness"]["rules"].each do |r|
      r["version"] = 4294967295 if r["type"] == "custom/design-approved"
    end
    config = Dan::Policy::Loader.config(data)
    assert_equal 4294967295, config.repository_policy.readiness.rules.last.version
  end

  def test_rule_with_missing_required_param_rejected
    data = fixture("valid-minimal.json")
    data["repository_policy"]["readiness"] = {
      "rules" => [
        { "type" => "builtin/required_section", "version" => 1, "params" => {}, "when" => nil }
      ],
      "allow_empty" => false
    }
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert_includes error.violations.map(&:code), "missing required rule param"
  end

  def test_rule_with_unknown_param_rejected
    data = fixture("valid-minimal.json")
    data["repository_policy"]["readiness"] = {
      "rules" => [
        {
          "type" => "builtin/required_section",
          "version" => 1,
          "params" => { "section" => "Objective", "bogus" => true },
          "when" => nil
        }
      ],
      "allow_empty" => false
    }
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert_includes error.violations.map(&:code), "unknown rule param"
  end

  def test_duplicate_custom_rule_registration_rejected
    data = fixture("valid-full.json")
    dup = data["repository_policy"]["custom_rules"].first.dup
    data["repository_policy"]["custom_rules"] << dup
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert_includes error.violations.map(&:code), "duplicate custom rule registration"
  end

  def test_custom_rule_version_mismatch_rejected
    data = fixture("valid-full.json")
    data["repository_policy"]["readiness"]["rules"][3]["version"] = 1
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert_includes error.violations.map(&:code), "rule references an unregistered custom rule"
  end

  def test_duplicate_markdown_sections_rejected
    data = fixture("valid-full.json")
    data["repository_policy"]["dependencies"]["strategies"] << {
      "type" => "markdown_section", "section" => "Dependencies", "absent" => "empty"
    }
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert_includes error.violations.map(&:code), "duplicate markdown_section strategy sections"
  end

  def test_bad_profile_name_rejected
    data = fixture("valid-minimal.json")
    data["selection_profiles"]["Bad Name"] = {}
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert error.violations.any? { |v| v.code == "violates pattern" }
  end

  def test_priority_rule_mandatory_defaults_false_and_decodes_true
    config = Dan::Policy::Loader.config(fixture("valid-full.json"))
    assert_equal [false, false], config.selection_profiles.fetch("milestone")
      .priority.rules.map(&:mandatory)

    data = fixture("valid-full.json")
    data["selection_profiles"]["milestone"]["priority"]["rules"][0]["mandatory"] = true
    config = Dan::Policy::Loader.config(data)
    assert_equal [true, false], config.selection_profiles.fetch("milestone")
      .priority.rules.map(&:mandatory)
  end

  def test_priority_rule_mandatory_must_be_boolean
    data = fixture("valid-full.json")
    data["selection_profiles"]["milestone"]["priority"]["rules"][0]["mandatory"] = "yes"
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert error.violations.any? { |v| v.path.join("/").include?("priority") }
  end
end
