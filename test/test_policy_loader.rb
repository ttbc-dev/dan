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

  def test_rule_params_must_fit_the_recorded_contract
    # ruleEntry.params bounds only top-level size/property count; the
    # recorded outcome config must satisfy the tighter boundedJson
    # contract (scalar strings <=1024 chars, <=256 array items/object
    # props). A config violating it loads yet deterministically
    # evaluates to UNKNOWN/malformed_rule_config — reject at load.
    data = fixture("valid-minimal.json")
    data["repository_policy"]["readiness"] = {
      "rules" => [
        {
          "type" => "builtin/required_section",
          "version" => 1,
          "params" => { "section" => "x" * 2000 },
          "when" => nil
        }
      ],
      "allow_empty" => false
    }
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert_includes error.violations.map(&:code), "rule params exceed the recorded config bound"
    violation = error.violations.find { |v| v.code == "rule params exceed the recorded config bound" }
    assert_equal ["repository_policy", "readiness", "rules", 0, "params"], violation.path
    assert_includes violation.detail, "longer than maximum length"

    # Custom rules have no registry param contract — the recorded bound
    # is the only param shape check, so it applies there too.
    data = fixture("valid-full.json")
    data["repository_policy"]["readiness"]["rules"][3]["params"] = { "blob" => "x" * 2000 }
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert_includes error.violations.map(&:code), "rule params exceed the recorded config bound"

    # An over-bounded container inside params is rejected the same way.
    data = fixture("valid-full.json")
    data["repository_policy"]["readiness"]["rules"][3]["params"] = { "items" => Array.new(300, "a") }
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert_includes error.violations.map(&:code), "rule params exceed the recorded config bound"
  end

  def test_rule_when_must_fit_the_engine_condition_bound
    # The condition AST has no byte bound in the config schema; the
    # engine bounds it at CONDITION_MAX_BYTES. A `when` past that bound
    # would load yet deterministically evaluate to
    # UNKNOWN/malformed_rule_config on every issue — an invalid
    # configuration, rejected at load like the params bound.
    leaf = { "label" => "x" * 100 }
    inner = { "all" => [leaf] * 32 }
    over = { "all" => [inner] * 5 }
    over_size = Dan::Schema::CanonicalJson.bounded_size(over, 1 << 20, Dan::Schema::Validator::MAX_DEPTH)
    assert_operator over_size, :>, Dan::Readiness::Engine::CONDITION_MAX_BYTES

    data = fixture("valid-minimal.json")
    data["repository_policy"]["readiness"] = {
      "rules" => [
        {
          "type" => "builtin/required_section",
          "version" => 1,
          "params" => { "section" => "Objective" },
          "when" => over
        }
      ],
      "allow_empty" => false
    }
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(data) }
    assert_includes error.violations.map(&:code), "rule when exceeds the engine condition bound"
    violation = error.violations.find { |v| v.code == "rule when exceeds the engine condition bound" }
    assert_equal ["repository_policy", "readiness", "rules", 0, "when"], violation.path

    # At or under the engine bound the same rule loads. (Loader.config
    # deep-freezes its input, so the accepted case needs a fresh
    # document.)
    under = { "all" => [inner] * 4 }
    under_size = Dan::Schema::CanonicalJson.bounded_size(under, 1 << 20, Dan::Schema::Validator::MAX_DEPTH)
    assert_operator under_size, :<=, Dan::Readiness::Engine::CONDITION_MAX_BYTES
    data = fixture("valid-minimal.json")
    data["repository_policy"]["readiness"] = {
      "rules" => [
        {
          "type" => "builtin/required_section",
          "version" => 1,
          "params" => { "section" => "Objective" },
          "when" => under
        }
      ],
      "allow_empty" => false
    }
    config = Dan::Policy::Loader.config(data)
    assert_equal under, config.repository_policy.readiness.rules.first.when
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

  # The edge origin "markdown_section:<section>" must fit the
  # dan.snapshot/v1 id bound (512 bytes); a section name past it is
  # rejected at load rather than producing unloadable edges.
  def test_markdown_section_origin_must_fit_the_snapshot_id_bound
    base = fixture("valid-minimal.json")
    strategies = ->(section) do
      [
        { "type" => "github_native" },
        { "type" => "markdown_section", "section" => section, "absent" => "empty" }
      ]
    end

    # "markdown_section:" is 17 bytes, so 495 ASCII characters fit.
    ok = JSON.generate(base)
    doc = JSON.parse(ok)
    doc["repository_policy"]["dependencies"] = { "strategies" => strategies.call("S" * 495) }
    config = Dan::Policy::Loader.config(doc)
    assert_equal "S" * 495, config.repository_policy.dependencies.strategies[1].section

    doc = JSON.parse(ok)
    doc["repository_policy"]["dependencies"] = { "strategies" => strategies.call("S" * 496) }
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(doc) }
    assert_includes error.violations.map(&:code), "markdown_section origin exceeds the snapshot id bound"
    violation = error.violations.find { |v| v.code == "markdown_section origin exceeds the snapshot id bound" }
    assert_equal ["repository_policy", "dependencies", "strategies", 1, "section"], violation.path

    # The bound is bytes, not characters: 200 three-byte characters fit
    # the 1024-character sectionName grammar but exceed 512 bytes.
    doc = JSON.parse(ok)
    doc["repository_policy"]["dependencies"] = { "strategies" => strategies.call("\u3042" * 200) }
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::Loader.config(doc) }
    assert_includes error.violations.map(&:code), "markdown_section origin exceeds the snapshot id bound"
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

  # Each readiness rule pays its per-rule checks once: the same
  # check_condition!/check_recorded_params! pair must not run a second
  # time after the type/registration branch.
  def test_each_readiness_rule_checked_once
    condition = Dan::Policy::Loader.method(:check_condition!)
    recorded = Dan::Policy::Loader.method(:check_recorded_params!)
    data = fixture("valid-full.json")
    rules = data["repository_policy"]["readiness"]["rules"]

    counts = { condition: 0, params: 0 }
    Dan::Policy::Loader.define_singleton_method(:check_condition!) do |*args|
      counts[:condition] += 1
      condition.call(*args)
    end
    Dan::Policy::Loader.define_singleton_method(:check_recorded_params!) do |*args|
      counts[:params] += 1
      recorded.call(*args)
    end
    Dan::Policy::Loader.config(data)

    assert_equal rules.length, counts[:condition]
    assert_equal rules.length, counts[:params]
  ensure
    Dan::Policy::Loader.define_singleton_method(:check_condition!, condition) if condition
    Dan::Policy::Loader.define_singleton_method(:check_recorded_params!, recorded) if recorded
  end
end
