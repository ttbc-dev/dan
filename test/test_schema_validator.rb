# frozen_string_literal: true

require_relative "test_helper"

class TestSchemaValidator < Minitest::Test
  def validate(schema, data)
    Dan::Schema::Validator.new(schema).errors_for(data)
  end

  def valid?(schema, data)
    validate(schema, data).empty?
  end

  def test_integer_rejects_float
    schema = { "type" => "integer", "minimum" => 1 }
    assert valid?(schema, 3)
    refute valid?(schema, 3.0)
    refute valid?(schema, 1e3)
    refute valid?(schema, "3")
  end

  def test_prefix_items_validates_leading_elements
    schema = {
      "type" => "array",
      "prefixItems" => [{ "type" => "string", "pattern" => "/" }],
      "items" => { "type" => "string" }
    }
    assert valid?(schema, ["/opt/tool", "arg", "arg2"])
    refute valid?(schema, ["ruby", "arg"])          # argv[0] must carry a path
    refute valid?(schema, ["/opt/tool", 42])        # items still applies past the prefix
    refute valid?(schema, [42, "/opt/tool"])        # prefix position is not a suggestion
    errors = validate(schema, ["ruby"])
    assert errors.any? { |v| v.code == "violates pattern" },
      "expected a pattern violation, got #{errors.inspect}"
  end

  def test_byte_bound_independent_of_char_bound
    schema = { "type" => "string", "maxLength" => 8, "x-maxBytes" => 4 }
    assert valid?(schema, "abcd")
    refute valid?(schema, "あい") # 2 chars, 6 bytes
    assert valid?(schema, "あ")    # 1 char, 3 bytes
  end

  def test_x_max_bytes_rejects_deeply_nested_node
    # A node's subtree can be arbitrarily deep regardless of its own
    # schema-path depth; measuring its serialized size must not recurse
    # into a stack overflow.
    nested = "leaf"
    (Dan::Schema::Validator::MAX_DEPTH + 2).times { nested = { "a" => nested } }
    errors = validate({ "x-maxBytes" => 1024 }, nested)
    assert errors.any? { |v| v.code == "exceeds maximum nesting depth" },
      "expected a depth violation, got #{errors.inspect}"
  end

  def test_required_and_nullable_are_distinct
    schema = {
      "type" => "object",
      "additionalProperties" => false,
      "required" => %w[a b],
      "properties" => {
        "a" => { "anyOf" => [{ "type" => "null" }, { "type" => "string" }] },
        "b" => { "type" => "string" }
      }
    }
    assert valid?(schema, { "a" => nil, "b" => "x" })
    refute valid?(schema, { "a" => nil })
    refute valid?(schema, { "a" => nil, "b" => "x", "c" => 1 })
    refute valid?(schema, { "a" => 0, "b" => "x" })
  end

  def test_null_not_coerced_to_false
    schema = { "type" => "boolean" }
    refute valid?(schema, nil)
    refute valid?(schema, 0)
    assert valid?(schema, false)
  end

  def test_unique_items
    schema = { "type" => "array", "uniqueItems" => true }
    assert valid?(schema, [1, 2, 3])
    refute valid?(schema, [1, 1])
    refute valid?(schema, [{ "a" => 1 }, { "a" => 1 }])
  end

  def test_pattern_with_unicode_escapes
    schema = { "type" => "string", "pattern" => "^[^\\u0000-\\u001f\\u007f-\\u009f]+$" }
    assert valid?(schema, "plain-text_123")
    refute valid?(schema, "has\u0001control")
    refute valid?(schema, "has\u007fdel")
  end

  def test_pattern_anchors_match_whole_string
    schema = { "type" => "string", "pattern" => "^[^\\u0000-\\u001f]+$" }
    assert valid?(schema, "abc")
    refute valid?(schema, "abc\n")
    refute valid?(schema, "\nabc")
    refute valid?(schema, "abc\ndef")
  end

  def test_pattern_negated_class_caret_keeps_class_meaning
    schema = { "type" => "string", "pattern" => "^[^a-z]+$" }
    assert valid?(schema, "ABC-123")
    refute valid?(schema, "abc")
    refute valid?(schema, "aBc")
  end

  def test_pattern_escaped_anchors_stay_literal
    schema = { "type" => "string", "pattern" => "^\\d+\\$$" }
    assert valid?(schema, "42$")
    refute valid?(schema, "42")
    refute valid?(schema, "42$\n")
  end

  def test_unanchored_pattern_still_partial_matches
    schema = { "type" => "string", "pattern" => "[a-z]+" }
    assert valid?(schema, "123abc456")
    refute valid?(schema, "123")
  end

  def test_pattern_escaped_backslash_keeps_literal_u_text
    schema = { "type" => "string", "pattern" => "^\\\\u0041$" }
    assert valid?(schema, "\\u0041")
    refute valid?(schema, "A")
    refute valid?(schema, "\\" + ("u" * 41))
  end

  def test_pattern_empty_class_follows_ecma_semantics
    # ECMA-262: "[]" is an empty class that never matches; Ruby would
    # read the ']' as a literal member, so the two must not conflate.
    empty = { "type" => "string", "pattern" => "^[]a]+$" }
    refute valid?(empty, "a]")
    refute valid?(empty, "]a")

    # "[^]" is a negated empty class — it matches any single character,
    # including a line terminator and "]" itself.
    negated = { "type" => "string", "pattern" => "^[^]$" }
    assert valid?(negated, "x")
    assert valid?(negated, "]")
    assert valid?(negated, "\n")
    refute valid?(negated, "ab")

    # After "[^]" closes, a following "]" is an outside literal.
    followed = { "type" => "string", "pattern" => "^[^]]$" }
    assert valid?(followed, "a]")
    assert valid?(followed, "]]")
    refute valid?(followed, "a")

    # A "]" deeper inside a class body still closes normally.
    body = { "type" => "string", "pattern" => "^[^a]$" }
    refute valid?(body, "a")
    assert valid?(body, "b")
    assert valid?(body, "]")
  end

  def test_unique_items_error_count_is_bounded
    schema = { "type" => "array", "uniqueItems" => true }
    errors = validate(schema, ["x"] * 200)
    refute_empty errors
    assert_operator errors.size, :<=, 64
  end

  def test_unique_items_not_scanned_after_max_items_violation
    schema = { "type" => "array", "uniqueItems" => true, "maxItems" => 2 }
    errors = validate(schema, %w[a a a a a a])
    assert_equal 1, errors.size
    assert_equal "above maximum item count", errors[0].code
  end

  def test_items_not_validated_after_max_items_violation
    # An over-bounds collection is already invalid; its members must not
    # be traversed — the resource bound would be void otherwise.
    schema = { "type" => "array", "maxItems" => 2, "items" => { "type" => "integer" } }
    errors = validate(schema, [1, 2, "x", "y", "z"])
    assert_equal 1, errors.size
    assert_equal "above maximum item count", errors[0].code
  end

  def test_properties_not_scanned_after_max_properties_violation
    schema = {
      "type" => "object",
      "maxProperties" => 1,
      "properties" => { "a" => { "type" => "integer" } },
      "additionalProperties" => false
    }
    errors = validate(schema, { "a" => "x", "b" => 1, "c" => 2 })
    assert_equal 1, errors.size
    assert_equal "exceeds maximum property count", errors[0].code
  end

  def test_non_utf8_labelled_strings_are_checked_as_utf8
    schema = { "type" => "string", "minLength" => 2, "maxLength" => 2, "pattern" => "^日本$" }
    assert valid?(schema, "日本".dup.force_encoding(Encoding::ASCII_8BIT))
    refute valid?(schema, "日本a".dup.force_encoding(Encoding::ASCII_8BIT))

    errors = validate(schema, "ab\xff".dup.force_encoding(Encoding::ASCII_8BIT))
    assert errors.any? { |v| v.code.include?("UTF-8") }
  end

  def test_date_time_format
    schema = { "type" => "string", "format" => "date-time",
               "pattern" => "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$" }
    assert valid?(schema, "2026-12-19T00:00:00Z")
    refute valid?(schema, "2026-02-30T00:00:00Z")
    refute valid?(schema, "2026-12-19T00:00:00+09:00")
    refute valid?(schema, "not-a-time")
  end

  def test_date_time_uses_gregorian_calendar
    # RFC3339 is proleptic Gregorian — a Julian leap day before the
    # Gregorian reform must not validate.
    schema = { "type" => "string", "format" => "date-time" }
    assert valid?(schema, "2000-02-29T00:00:00Z")
    refute valid?(schema, "1900-02-29T00:00:00Z")
    refute valid?(schema, "1500-02-29T00:00:00Z")
  end

  def test_ref_siblings_still_apply
    schema = {
      "$defs" => { "num" => { "type" => "number" } },
      "$ref" => "#/$defs/num",
      "minimum" => 10
    }
    assert valid?(schema, 15)
    refute valid?(schema, 5)
    refute valid?(schema, "x")
  end

  def test_anyof_and_refs
    schema = {
      "anyOf" => [{ "$ref" => "#/$defs/a" }, { "type" => "null" }],
      "$defs" => { "a" => { "type" => "integer" } }
    }
    assert valid?(schema, 5)
    assert valid?(schema, nil)
    refute valid?(schema, "x")
  end

  def test_external_ref_resolution
    other = { "$defs" => { "thing" => { "type" => "integer" } } }
    schema = { "type" => "object", "properties" => { "x" => { "$ref" => "other#/$defs/thing" } } }
    validator = Dan::Schema::Validator.new(schema) { |id| id == "other" ? other : nil }
    assert_empty validator.errors_for({ "x" => 4 })
    refute_empty validator.errors_for({ "x" => "no" })

    missing = { "type" => "object", "properties" => { "x" => { "$ref" => "absent#/$defs/thing" } } }
    errors = Dan::Schema::Validator.new(missing) { nil }.errors_for({ "x" => 1 })
    assert errors.any? { |v| v.code.include?("unresolvable") }
  end

  def test_enum_rejects_unknown_values
    schema = { "enum" => %w[PASS FAIL UNKNOWN SKIP] }
    assert valid?(schema, "PASS")
    refute valid?(schema, "MAYBE")
    refute valid?(schema, "pass")
  end

  def test_bounded_object_depth_and_size
    schema = {
      "type" => "object",
      "additionalProperties" => {
        "anyOf" => [
          { "type" => "string" },
          { "type" => "object", "additionalProperties" => { "type" => "string" } }
        ]
      },
      "maxProperties" => 2
    }
    assert valid?(schema, { "a" => "x", "b" => { "c" => "y" } })
    refute valid?(schema, { "a" => "x", "b" => "y", "c" => "z" })
    refute valid?(schema, { "a" => { "b" => { "c" => 1 } } })
  end

  def test_external_ref_documents_are_resolved_once
    calls = Hash.new(0)
    other = { "$defs" => { "thing" => { "type" => "integer" } } }
    schema = {
      "type" => "object",
      "properties" => { "x" => { "$ref" => "other#/$defs/thing" } },
      "additionalProperties" => { "$ref" => "other" }
    }
    validator = Dan::Schema::Validator.new(schema) do |id|
      calls[id] += 1
      id == "other" ? other : nil
    end
    data = { "x" => 1, "a" => 2, "b" => 3, "c" => 4 }
    assert_empty validator.errors_for(data)
    assert_equal 1, calls["other"]
  end

  def test_depth_counts_data_nesting_not_schema_hops
    schema = {
      "$defs" => {
        "node" => {
          "anyOf" => [
            { "type" => "string" },
            { "type" => "array", "items" => { "$ref" => "#/$defs/node" }, "maxItems" => 4 }
          ]
        }
      },
      "$ref" => "#/$defs/node"
    }
    deep = "leaf"
    20.times { deep = [deep] }
    assert valid?(schema, deep)

    too_deep = "leaf"
    (Dan::Schema::Validator::MAX_DEPTH + 1).times { too_deep = [too_deep] }
    refute valid?(schema, too_deep)
  end

  def test_cyclic_schema_reference_is_bounded
    schema = {
      "$defs" => {
        "a" => { "$ref" => "#/$defs/b" },
        "b" => { "$ref" => "#/$defs/a" }
      },
      "$ref" => "#/$defs/a"
    }
    errors = validate(schema, 1)
    assert errors.any? { |v| v.code == "schema reference chain too deep" },
      "expected a bounded reference-cycle violation, got #{errors.inspect}"
  end

  def test_anyof_failures_respect_error_cap
    branch = {
      "type" => "object",
      "required" => (1..100).map { |i| "k#{i}" },
      "additionalProperties" => false
    }
    errors = validate({ "anyOf" => [branch, branch] }, {})
    refute_empty errors
    assert_operator errors.size, :<=, Dan::Schema::Validator::MAX_ERRORS
  end

  def test_missing_required_keys_respect_error_cap
    schema = {
      "type" => "object",
      "required" => (1..100).map { |i| "k#{i}" }
    }
    errors = validate(schema, {})
    refute_empty errors
    assert errors.all? { |v| v.code == "missing required key" }
    assert_operator errors.size, :<=, Dan::Schema::Validator::MAX_ERRORS
  end

  def test_max_errors_is_absolute_cap_across_keywords
    # Earlier keyword failures filling the cap must not let later
    # keywords at the same node append past it.
    schema = {
      "allOf" => [{ "const" => 0 }] * (Dan::Schema::Validator::MAX_ERRORS + 10),
      "enum" => [-1],
      "oneOf" => [{ "const" => 1 }, { "const" => 2 }],
      "type" => "object"
    }
    errors = validate(schema, 5)
    refute_empty errors
    assert_operator errors.size, :<=, Dan::Schema::Validator::MAX_ERRORS
  end

  def test_ref_result_respects_error_cap
    # A $ref target that fills the error cap must not let sibling
    # keywords at the referencing node append past it.
    schema = {
      "$defs" => { "fail_all" => { "items" => { "const" => "zz" } } },
      "$ref" => "#/$defs/fail_all",
      "const" => ["x"]
    }
    errors = validate(schema, ["a"] * (Dan::Schema::Validator::MAX_ERRORS + 10))
    refute_empty errors
    assert_operator errors.size, :<=, Dan::Schema::Validator::MAX_ERRORS
  end

  def test_x_max_bytes_surfaces_undecodable_subtree_as_violation
    # CanonicalJson.emit rejects undecodable bytes; inside validation
    # that must surface as a violation, not an escaping exception.
    bad = "ab\xff".b
    errors = validate({ "x-maxBytes" => 1024 }, { "k" => bad })
    assert errors.any? { |v| v.code == "not valid UTF-8" },
      "expected a UTF-8 violation, got #{errors.inspect}"
  end

  def test_x_max_bytes_short_circuits_child_validation
    # Once the node exceeds its declared byte bound, validating its
    # children would multiply work past the bound; the violation is
    # final for the subtree.
    schema = {
      "type" => "object",
      "x-maxBytes" => 32,
      "properties" => { "n" => { "type" => "integer" } }
    }
    errors = validate(schema, { "n" => "not an integer", "pad" => "x" * 100 })
    assert_equal ["exceeds byte bound"], errors.map(&:code)
  end

  def test_x_max_bytes_bounds_measurement_work
    # An over-bound subtree must not be serialized in full: the
    # violation is reported from a bounded measure, so member count
    # and member size far beyond the limit cannot amplify the work —
    # same shape as the maxItems/maxProperties early rejections.
    schema = {
      "type" => "object",
      "x-maxBytes" => 64,
      "maxProperties" => 4,
      "additionalProperties" => { "type" => "string", "maxLength" => 8 }
    }
    oversized = (1..500).to_h { |i| ["key#{i}", "value#{i}"] }
    errors = validate(schema, oversized)
    assert errors.any? { |v| v.code == "exceeds byte bound" },
      "expected a byte-bound violation, got #{errors.inspect}"
  end
end
