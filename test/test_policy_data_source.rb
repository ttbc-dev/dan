# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestPolicyDataSource < Minitest::Test
  FIXTURES = File.expand_path("fixtures/config", __dir__)

  def yaml(name)
    Dan::Policy::DataSource.load_yaml(File.read(File.join(FIXTURES, name)))
  end

  def json(name)
    Dan::Policy::DataSource.load_json(File.read(File.join(FIXTURES, name)))
  end

  def test_yaml_scalars_resolve_typed
    doc = Dan::Policy::DataSource.load_yaml(<<~YAML)
      null_v:
      tilde: ~
      null_w: null
      true_v: true
      false_v: false
      int_v: 42
      neg_v: -7
      float_v: 1.5
      exp_v: 1.0e3
      quoted_int: "42"
      word: hello
      version: v0.1
    YAML

    assert_nil doc["null_v"]
    assert_nil doc["tilde"]
    assert_nil doc["null_w"]
    assert_equal true, doc["true_v"]
    assert_equal false, doc["false_v"]
    assert_equal 42, doc["int_v"]
    assert_equal(-7, doc["neg_v"])
    assert_equal 1.5, doc["float_v"]
    assert_equal 1000.0, doc["exp_v"]
    assert_equal "42", doc["quoted_int"]
    assert_equal "hello", doc["word"]
    assert_equal "v0.1", doc["version"]
  end

  def test_yaml_nested_structures_decode
    doc = Dan::Policy::DataSource.load_yaml(<<~YAML)
      schema: dan.config/v1
      list:
        - a
        - b
      nested:
        inner:
          - 1
          - 2
    YAML
    assert_equal "dan.config/v1", doc["schema"]
    assert_equal %w[a b], doc["list"]
    assert_equal [1, 2], doc["nested"]["inner"]
  end

  def test_yaml_quoted_scalars_stay_strings
    doc = Dan::Policy::DataSource.load_yaml("a: 'true'\nb: \"123\"\n")
    assert_equal "true", doc["a"]
    assert_equal "123", doc["b"]
  end

  def test_example_config_loads_and_validates
    doc = Dan::Policy::DataSource.load_yaml(
      File.read(File.expand_path("../docs/dan.config.example.yaml", __dir__))
    )
    config = Dan::Policy::Loader.config(doc)
    assert_equal 6, config.repository_policy.readiness.rules.size
    assert_equal 2, config.selection_profiles.size
  end

  def test_json_duplicate_keys_are_rejected_like_yaml
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_json('{"a": 1, "a": 2}')
    end
    assert_includes error.violations.map(&:code), "duplicate mapping key"
  end

  def test_json_scalars_and_structure
    doc = Dan::Policy::DataSource.load_json(
      '{"a": [1, -2.5, 1e3, true, false, null], "b": {"c": "x"}, "d": "é"}'
    )
    assert_equal [1, -2.5, 1000.0, true, false, nil], doc["a"]
    assert_equal({ "c" => "x" }, doc["b"])
    assert_equal "é", doc["d"]
  end

  def test_json_escape_and_surrogate_handling
    doc = Dan::Policy::DataSource.load_json('{"s": "a\nb\\\\é"}')
    assert_equal "a\nb\\é", doc["s"]

    assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_json("{\"s\": \"\xFF\"}")
    end
    assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_json('{"s": "\ud800"}')
    end
  end

  def test_json_rejects_malformed_forms
    ['{"a":}', '{"a" 1}', '[1,]', '{"a":1,}', 'NaN', '{]', '"x" "y"', '01', 'tru'].each do |src|
      assert_raises(Dan::Schema::Error, "expected rejection: #{src}") do
        Dan::Policy::DataSource.load_json(src)
      end
    end
  end

  def test_json_rejects_trailing_content_and_control_chars
    assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_json('{"a":1} x') }
    assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_json("{\"a\":\"x\ty\"}")
    end
  end

  def test_invalid_fixtures_rejected
    error = assert_raises(Dan::Schema::Error) { json("invalid/dup-json-key.json") }
    assert_includes error.violations.map(&:code), "duplicate mapping key"

    error = assert_raises(Dan::Schema::Error) { yaml("invalid/dup-yaml-key.yaml") }
    assert_includes error.violations.map(&:code), "duplicate mapping key"

    error = assert_raises(Dan::Schema::Error) { yaml("invalid/yaml-alias.yaml") }
    assert_includes error.violations.map(&:code), "YAML alias is not permitted"

    error = assert_raises(Dan::Schema::Error) { yaml("invalid/yaml-unsafe-tag.yaml") }
    assert_includes error.violations.map(&:code), "unsafe YAML tag"

    error = assert_raises(Dan::Schema::Error) { yaml("invalid/yaml-multi-doc.yaml") }
    assert_includes error.violations.map(&:code), "expected exactly one YAML document"

    error = assert_raises(Dan::Schema::Error) { yaml("invalid/yaml-tagged-scalar.yaml") }
    assert_includes error.violations.map(&:code), "invalid tagged integer"
  end

  def test_non_string_mapping_key_rejected
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("42: value\n")
    end
    assert_includes error.violations.map(&:code), "YAML mapping key must be a plain string"
  end

  def test_oversize_input_rejected
    big = "x: " + "a" * (Dan::Policy::DataSource::MAX_SOURCE_BYTES + 1)
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_yaml(big) }
    assert_includes error.violations.map(&:code), "exceeds byte bound"

    error = assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_json(big) }
    assert_includes error.violations.map(&:code), "exceeds byte bound"
  end

  def test_yaml_deep_nesting_rejected
    depth = Dan::Policy::DataSource::MAX_YAML_DEPTH + 1
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("- " * depth + "x")
    end
    assert_includes error.violations.map(&:code), "exceeds maximum nesting depth"

    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("{" + "a: {" * depth + "}" * depth + "}")
    end
    assert_includes error.violations.map(&:code), "exceeds maximum nesting depth"

    doc = Dan::Policy::DataSource.load_yaml("- " * Dan::Policy::DataSource::MAX_YAML_DEPTH + "x")
    refute_nil doc
  end

  def test_yaml_float_grammar_matches_json_forms
    doc = Dan::Policy::DataSource.load_yaml("a: 1e3\nb: !!float 1e3\nc: .5\nd: 1.\n")
    assert_equal 1000.0, doc["a"]
    assert_equal 1000.0, doc["b"]
    assert_equal ".5", doc["c"]
    assert_equal "1.", doc["d"]

    assert_equal 1000.0, Dan::Policy::DataSource.load_json('{"a": 1e3}')["a"]
  end

  def test_numeric_underscore_placement_is_strict
    doc = Dan::Policy::DataSource.load_yaml(
      "ok1: 1_2\nok2: 1_000.5\nbad1: 1_\nbad2: 1__2\nbad3: 1_.5\nbad4: 1._5\n"
    )
    assert_equal 12, doc["ok1"]
    assert_equal 1000.5, doc["ok2"]
    assert_equal "1_", doc["bad1"]
    assert_equal "1__2", doc["bad2"]
    assert_equal "1_.5", doc["bad3"]
    assert_equal "1._5", doc["bad4"]

    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("a: !!int 1_\n")
    end
    assert_includes error.violations.map(&:code), "invalid tagged integer"
  end

  def test_non_finite_numbers_rejected
    ["a: 1e9999\n", "a: 1.0e9999\n", "a: -1.0e9999\n", "a: !!float 1.0e9999\n"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "non-finite number"
    end

    ["1e9999", "-1e9999", "1.5e9999", "[1e9999]"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_json(src)
      end
      assert_includes error.violations.map(&:code), "non-finite number"
    end

    assert_equal 1.0e300, Dan::Policy::DataSource.load_yaml("a: 1.0e300\n")["a"]
    assert_equal 0.0, Dan::Policy::DataSource.load_json("1e-9999")
    assert_equal 10**30, Dan::Policy::DataSource.load_json("1" + "0" * 30)
  end

  def test_leading_zero_scalars_stay_strings
    doc = Dan::Policy::DataSource.load_yaml("a: 0123\nb: 0_1\nc: 01.5\nd: 0.5\ne: 0e3\n")
    assert_equal "0123", doc["a"]
    assert_equal "0_1", doc["b"]
    assert_equal "01.5", doc["c"]
    assert_equal 0.5, doc["d"]
    assert_equal 0.0, doc["e"]

    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("a: !!float 0123.0\n")
    end
    assert_includes error.violations.map(&:code), "invalid tagged float"
  end

  def test_tagged_null_validates_token
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("a: !!null garbage\n")
    end
    assert_includes error.violations.map(&:code), "invalid tagged null"

    assert_nil Dan::Policy::DataSource.load_yaml("a: !!null null\n")["a"]
    assert_nil Dan::Policy::DataSource.load_yaml("a: !!null ~\n")["a"]
    assert_nil Dan::Policy::DataSource.load_yaml("a: !!null \"\"\n")["a"]
  end

  def test_explicit_tags_apply_to_quoted_scalars
    assert_equal 1, Dan::Policy::DataSource.load_yaml("a: !!int \"1\"\n")["a"]
    assert_equal false, Dan::Policy::DataSource.load_yaml("a: !!bool \"false\"\n")["a"]
    assert_equal "1", Dan::Policy::DataSource.load_yaml("a: !!str 1\n")["a"]
    assert_equal "true", Dan::Policy::DataSource.load_yaml("a: \"true\"\n")["a"]

    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("a: !!int \"abc\"\n")
    end
    assert_includes error.violations.map(&:code), "invalid tagged integer"

    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("a: !!binary \"eA==\"\n")
    end
    assert_includes error.violations.map(&:code), "unsupported YAML scalar tag"
  end

  def test_yaml_parse_failure_covers_encoding_errors
    # The pure-Ruby parser must classify every encoding/parse failure by
    # outcome as Schema::Error ("invalid YAML"), never leak a specific
    # internal exception class; this contract is identical under CRuby and
    # Spinel (no Psych node API dependency).
    bad = +"a: \xFF\xFE\n"
    bad.force_encoding(Encoding::UTF_8)
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_yaml(bad) }
    assert_includes error.violations.map(&:code), "invalid YAML"

    binary_tag = +"a: b\xFF\n"
    binary_tag.force_encoding(Encoding::BINARY)
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_yaml(binary_tag) }
    assert_includes error.violations.map(&:code), "invalid YAML"

    error = assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_yaml("a: \"unterminated\n") }
    assert_includes error.violations.map(&:code), "invalid YAML"
  end

  def test_yaml_source_does_not_depend_on_psych_node_api
    parser = File.read(File.expand_path("../lib/dan/policy/yaml_parser.rb", __dir__))
    source = File.read(File.expand_path("../lib/dan/policy/data_source.rb", __dir__))
    [parser, source].each do |content|
      refute_includes content, "Psych.parse_stream"
      refute_includes content, "Psych::Nodes"
      refute_includes content, "require \"psych\""
    end
  end

  def test_json_string_mixes_raw_and_escaped_non_ascii
    assert_equal "éé", Dan::Policy::DataSource.load_json('"\u00e9é"')
    assert_equal "éé", Dan::Policy::DataSource.load_json('"é\u00e9"')
    assert_equal "é\u{1F600}", Dan::Policy::DataSource.load_json('"é\ud83d\ude00"')
  end

  def test_malformed_inputs_raise_schema_error
    assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_json("{") }
    assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_yaml("a: [unclosed") }
  end

  def test_empty_yaml_document_is_nil
    assert_nil Dan::Policy::DataSource.load_yaml("\n")
  end

  def test_yaml_flow_collections_and_document_markers
    doc = Dan::Policy::DataSource.load_yaml(<<~YAML)
      ---
      schema: dan.config/v1
      repository_policy:
        readiness: { rules: [], allow_empty: true }
        exclusions:
          labels: [one, "two", 'three']
      selection_profiles: {}
    YAML
    assert_equal "dan.config/v1", doc["schema"]
    assert_equal({ "rules" => [], "allow_empty" => true }, doc["repository_policy"]["readiness"])
    assert_equal %w[one two three], doc["repository_policy"]["exclusions"]["labels"]

    multi_line = Dan::Policy::DataSource.load_yaml(<<~YAML)
      a: [
        1,
        { b: "x" }
      ]
    YAML
    assert_equal [1, { "b" => "x" }], multi_line["a"]
  end

  def test_yaml_block_scalars_and_quoted_escapes
    doc = Dan::Policy::DataSource.load_yaml(<<~'YAML')
      literal: |
        line 1
        line 2
      folded: >
        one
        two
      escaped: "a\nb\u00e9"
      quoted: 'it''s ok # not a comment'
    YAML
    assert_equal "line 1\nline 2\n", doc["literal"]
    assert_equal "one two\n", doc["folded"]
    assert_equal "a\nbé", doc["escaped"]
    assert_equal "it's ok # not a comment", doc["quoted"]
  end

  # Review M08: literal/folded chomping matches YAML clip/keep/strip and
  # folded blank-line handling.
  def test_yaml_block_scalar_chomping_and_folding
    doc = Dan::Policy::DataSource.load_yaml(<<~YAML)
      clip: |
        x
      strip: |-
        x
      keep: |+
        x

      folded_blank: >
        one

        two
      folded_keep: >+
        one

    YAML
    assert_equal "x\n", doc["clip"]
    assert_equal "x", doc["strip"]
    assert_equal "x\n\n", doc["keep"]
    assert_equal "one\ntwo\n", doc["folded_blank"]
    assert_equal "one\n\n", doc["folded_keep"]
  end

  # Review M09: apostrophes inside plain scalars are not quote openers.
  def test_yaml_plain_scalar_apostrophe_does_not_hide_comments
    doc = Dan::Policy::DataSource.load_yaml("a: it's # comment\nb: foo's bar # c\n")
    assert_equal "it's", doc["a"]
    assert_equal "foo's bar", doc["b"]
  end

  # Review M11: malformed/trailing document markers fail closed.
  def test_yaml_invalid_document_markers_rejected
    ["... ignored: x\n", "a: 1\n... trailing\n", "---#foo\n", "--- a: 1\n"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "invalid YAML"
    end
  end

  # Review M28: flow plain scalars reject leading reserved indicators.
  def test_yaml_flow_plain_scalar_indicators_rejected
    ["a: [- item]\n", "a: [? item]\n", "a: [@foo]\n", "a: [`foo]\n"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "invalid YAML"
    end
    assert_equal ["--flag", "value"], Dan::Policy::DataSource.load_yaml("a: [--flag,value]\n")["a"]
    assert_equal ["http://x"], Dan::Policy::DataSource.load_yaml("a: [http://x]\n")["a"]
  end

  # Review M24/M30: block scalar values count as one node each (no
  # line-count guard against the node bound), so a single large block
  # scalar within the byte bound parses and the bound fires only when the
  # real node count exceeds it.
  def test_yaml_block_scalar_values_count_toward_node_bound
    body = (["k: |"] + Array.new(8200) { "  line" }).join("\n") + "\n"
    doc = Dan::Policy::DataSource.load_yaml(body)
    assert_equal 8200, doc["k"].lines.size

    lines = []
    4096.times { |i| lines << "k#{i}: |" << "  x" }
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml(lines.join("\n") + "\n")
    end
    assert_includes error.violations.map(&:code), "exceeds YAML node bound"

    lines_under = []
    4095.times { |i| lines_under << "k#{i}: |" << "  x" }
    under = Dan::Policy::DataSource.load_yaml(lines_under.join("\n") + "\n")
    assert_equal 4095, under.size
  end

  # Shadow review FIND: `...` between documents must not merge a stream
  # into one mapping; document count enforcement covers both markers.
  def test_yaml_document_end_marker_cannot_split_documents
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("schema: dan.config/v1\n...\nselection_profiles: {}\n")
    end
    assert_includes error.violations.map(&:code), "expected exactly one YAML document"

    assert_equal({ "a" => 1 }, Dan::Policy::DataSource.load_yaml("a: 1\n...\n"))
  end

  # Shadow review FIND: a bare tag URI prefix inside a plain scalar is
  # plain text, not an explicit YAML tag.
  def test_yaml_bare_tag_prefix_in_plain_scalar_stays_string
    doc = Dan::Policy::DataSource.load_yaml(
      "key: tag:yaml.org,2002:str hello\nother: tag:yaml.org,2002:null\n"
    )
    assert_equal "tag:yaml.org,2002:str hello", doc["key"]
    assert_equal "tag:yaml.org,2002:null", doc["other"]
  end

  # Shadow review FIND: malformed Unicode escapes (surrogates / out of
  # range) are bounded Schema::Error invalid YAML, never RangeError.
  def test_yaml_unicode_escape_rejects_surrogates_as_schema_error
    ['a: "\uD800"', 'a: "\uDFFF"', 'a: "\U0000D800"', 'a: "\U00110000"'].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "invalid YAML"
    end
    assert_equal "\u{1F600}", Dan::Policy::DataSource.load_yaml('a: "\U0001F600"')["a"]
  end

  # Shadow review FIND: flow punctuation in block-context plain scalars is
  # ordinary text, not a flow collection terminator.
  def test_yaml_block_plain_scalars_allow_flow_punctuation
    doc = Dan::Policy::DataSource.load_yaml(
      "section: Acceptance Criteria, Definition of Done\nlist:\n  - --flag,value\nflow: [--flag,value]\n"
    )
    assert_equal "Acceptance Criteria, Definition of Done", doc["section"]
    assert_equal ["--flag,value"], doc["list"]
    assert_equal %w[--flag value], doc["flow"]
  end

  # Prior review FIND-008: tabs are forbidden in indentation only; tabs in
  # quoted content or comments remain valid YAML data.
  def test_yaml_parser_allows_tab_in_indented_quoted_or_comment_content
    doc = Dan::Policy::DataSource.load_yaml(
      "x:\n  title_pattern: \"foo\tbar\"\n  # note\ttab\n  plain: a\tb\n"
    )
    assert_equal "foo\tbar", doc["x"]["title_pattern"]
    assert_equal "a\tb", doc["x"]["plain"]
  end

  # Prior review FIND-008: invalid nested mapping/sequence indicators in a
  # block plain scalar fail closed like the documented Psych decoder.
  def test_yaml_parser_rejects_nested_plain_mapping_colon
    ["key: a: b\n", "key: a:\n", "key: a:\tb\n"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "invalid YAML"
    end
    assert_equal "http://example.test/x", Dan::Policy::DataSource.load_yaml("key: http://example.test/x\n")["key"]
  end

  def test_yaml_parser_rejects_inline_sequence_indicator_after_colon
    ["key: - item\n", "key: ? item\n", "key: : item\n", "key: -\n"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "invalid YAML"
    end
  end

  # Final review FIND: tagged flow collections must reject trailing content
  # after the closing bracket/brace, not silently truncate it.
  def test_yaml_tagged_flow_rejects_trailing_content
    ['a: !!seq [1, 2] trailing\n', 'a: !!map {x: 1} trailing\n'].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "invalid YAML"
    end
    assert_equal [1, 2], Dan::Policy::DataSource.load_yaml("a: !!seq [1, 2]\n")["a"]
    assert_equal({ "x" => 1 }, Dan::Policy::DataSource.load_yaml("a: !!map {x: 1}\n")["a"])
  end

  # Shadow review M05: plain flow-mapping keys require whitespace or a
  # flow indicator after ':', while quoted keys keep JSON-style "k":v.
  def test_yaml_flow_mapping_plain_key_colon_requires_separator
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("readiness: {rules:[], allow_empty:true}\n")
    end
    assert_includes error.violations.map(&:code), "invalid YAML"
    assert_equal({ "rules" => [], "allow_empty" => true },
                 Dan::Policy::DataSource.load_yaml("readiness: {rules: [], allow_empty: true}\n")["readiness"])
    assert_equal({ "a" => 1 }, Dan::Policy::DataSource.load_yaml("{\"a\":1}"))
  end

  # Shadow review M06/M14: folded block scalars follow YAML folding
  # (more-indented and blank lines, leading blanks) and keep-chomp on an
  # empty body emits exactly the recorded blank lines.
  def test_yaml_folded_block_scalar_folding_and_keep_chomp_empty
    assert_equal "line1\n  line2\n",
                 Dan::Policy::DataSource.load_yaml("a: >\n  line1\n    line2\n")["a"]
    assert_equal "\nx\n", Dan::Policy::DataSource.load_yaml("a: >\n\n  x\n")["a"]
    assert_equal "\n\nx\n", Dan::Policy::DataSource.load_yaml("a: >\n\n\n  x\n")["a"]
    assert_equal "a\n\nb\n", Dan::Policy::DataSource.load_yaml("a: >\n  a\n\n\n  b\n")["a"]
    assert_equal "\n", Dan::Policy::DataSource.load_yaml("a: |+\n\n")["a"]
    assert_equal "\n\n", Dan::Policy::DataSource.load_yaml("a: |+\n\n\n")["a"]
    assert_equal "", Dan::Policy::DataSource.load_yaml("a: |+\n")["a"]
  end

  # Shadow review M07/M20/M21: valid sequence-item scalar forms are
  # accepted (multiline plain scalar, block scalar with trailing comment,
  # compact nested sequence with a block scalar).
  def test_yaml_sequence_item_scalar_forms
    assert_equal ["one two"], Dan::Policy::DataSource.load_yaml("- one\n  two\n")
    assert_equal ["one two three"], Dan::Policy::DataSource.load_yaml("- one\n  two\n  three\n")
    assert_equal ["x\n"], Dan::Policy::DataSource.load_yaml("- | # comment\n  x\n")
    assert_equal [["x\n"]], Dan::Policy::DataSource.load_yaml("- - |\n    x\n")
  end

  # Shadow review M08: leading plain-scalar c-indicators are rejected and
  # block scalar headers accept indentation/chomping in either order.
  def test_yaml_plain_scalar_leading_indicators_and_block_header_order
    ["a: |x\n", "a: >x\n", "a: %x\n", "a: ,x\n"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "invalid YAML"
    end
    assert_equal "x\n", Dan::Policy::DataSource.load_yaml("a: |2+\n  x\n")["a"]
    assert_equal "x\n", Dan::Policy::DataSource.load_yaml("a: |+2\n  x\n")["a"]
    assert_equal "x", Dan::Policy::DataSource.load_yaml("a: |1-\n x\n")["a"]
  end

  # Shadow review M22: tabs are allowed in flow continuation indentation.
  def test_yaml_flow_continuation_allows_tab_indentation
    assert_equal({ "a" => [1, 2] }, Dan::Policy::DataSource.load_yaml("a: [1,\n\t2]\n"))
  end

  # Shadow review M24/m06/m12: a long anchor name parses linearly, and
  # repeated anchors on one node are rejected within the byte bound.
  def test_yaml_anchor_prefixes_within_byte_bound
    long = "a: &" + ("x" * 100_000) + " 1\n"
    assert_operator long.bytesize, :<, Dan::Policy::DataSource::MAX_SOURCE_BYTES
    assert_equal({ "a" => 1 }, Dan::Policy::DataSource.load_yaml(long))

    src = "a: " + ("&x " * 20_000) + "1\n"
    assert_operator src.bytesize, :<, Dan::Policy::DataSource::MAX_SOURCE_BYTES
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_yaml(src) }
    assert_includes error.violations.map(&:code), "invalid YAML"
  end

  # Shadow review M03: blank lines inside a multiline plain scalar fold to
  # newlines (one per blank line), matching YAML/Psych.
  def test_yaml_plain_scalar_multiline_blank_lines_fold_to_newlines
    assert_equal({ "a" => "one\ntwo" }, Dan::Policy::DataSource.load_yaml("a: one\n\n  two\n"))
    assert_equal({ "a" => "one\n\ntwo" }, Dan::Policy::DataSource.load_yaml("a: one\n\n\n  two\n"))
  end

  # Shadow review M04: folded block scalars keep the break adjacent to a
  # more-indented line even when blank lines surround it.
  def test_yaml_folded_block_scalar_preserves_newline_around_more_indented_lines
    assert_equal({ "a" => "x\n\n  y\n" }, Dan::Policy::DataSource.load_yaml("a: >\n  x\n\n    y\n"))
    assert_equal({ "a" => "x\n  y\n\nz\n" }, Dan::Policy::DataSource.load_yaml("a: >\n  x\n    y\n\n  z\n"))
    assert_equal({ "a" => "x\n\n\n  y\n" }, Dan::Policy::DataSource.load_yaml("a: >\n  x\n\n\n    y\n"))
  end

  # Shadow review m03: merge keys are rejected (documented contract).
  def test_yaml_merge_keys_are_rejected
    ["<<: {b: 2}\n", "a: {<<: {b: 2}}\n", "a:\n  <<: {b: 2}\n"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "YAML merge key is not permitted"
    end
  end

  # Shadow review m06: a block sequence at the mapping key's indentation
  # still counts as a node against the node bound.
  def test_yaml_same_indent_block_sequence_counts_toward_node_bound
    src = (0...4095).map { |i| "k#{i}:\n- x\n" }.join
    assert_operator src.bytesize, :<, Dan::Policy::DataSource::MAX_SOURCE_BYTES
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml(src)
    end
    assert_includes error.violations.map(&:code), "exceeds YAML node bound"
  end

  # Shadow review m05: multibyte content is parsed by character-indexed
  # scans without quadratic behavior; values survive intact.
  def test_yaml_multibyte_scalars_and_quoted_values
    doc = Dan::Policy::DataSource.load_yaml(
      "plain: あいう\nquoted: \"えお\\u304b\"\nsingle: 'きく'\nflow: [あ, \"い\"]\n"
    )
    assert_equal "あいう", doc["plain"]
    assert_equal "えおか", doc["quoted"]
    assert_equal "きく", doc["single"]
    assert_equal ["あ", "い"], doc["flow"]
    long = "a: " + ("あ" * 32_000) + "\n"
    assert_operator long.bytesize, :<, Dan::Policy::DataSource::MAX_SOURCE_BYTES
    assert_equal 32_000, Dan::Policy::DataSource.load_yaml(long)["a"].length
  end

  # Shadow review M01/M02: quotes inside plain scalars are literal text, not
  # quoted-scalar starts; comments and flow delimiters after them still work.
  def test_yaml_quotes_inside_plain_scalars_are_literal
    assert_equal({ "section" => "Plan-'A" },
                 Dan::Policy::DataSource.load_yaml("section: Plan-'A # note\n"))
    assert_equal({ "a" => "foo \"bar" },
                 Dan::Policy::DataSource.load_yaml("a: foo \"bar # c\n"))
    assert_equal({ "a-'b" => 1 }, Dan::Policy::DataSource.load_yaml("a-'b: 1\n"))
    assert_equal({ "a" => { "b" => "x-'y" } },
                 Dan::Policy::DataSource.load_yaml("a: {b: x-'y}\n"))
    assert_equal({ "a" => ["x-'y"] }, Dan::Policy::DataSource.load_yaml("a: [x-'y]\n"))
    assert_equal({ "a" => "x:'y" }, Dan::Policy::DataSource.load_yaml("a: x:'y # c\n"))
  end

  # Shadow review M03: a mapping/sequence value on the following line accepts
  # plain-scalar continuation lines at that same indentation; top-level plain
  # scalars also fold continuation lines.
  def test_yaml_multiline_plain_scalar_at_same_value_indentation
    assert_equal({ "a" => "foo bar" }, Dan::Policy::DataSource.load_yaml("a:\n  foo\n  bar\n"))
    assert_equal ["foo bar"], Dan::Policy::DataSource.load_yaml("-\n  foo\n  bar\n")
    assert_equal "foo bar", Dan::Policy::DataSource.load_yaml("foo\nbar\n")
  end

  # Shadow review m05: C1 control characters are rejected like Psych/spec.
  def test_yaml_rejects_c1_control_characters
    ["a: \u0085\n", "a: \u009f\n"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      assert_includes error.violations.map(&:code), "invalid YAML"
    end
  end

  # Shadow review m06/m12: at most one tag/anchor per node and a single
  # document-end marker are enforced.
  def test_yaml_duplicate_properties_and_document_end_rejected
    ["a: !!str !!int 1\n", "a: [!!str !!int 1]\n", "a: &x &x\n", "a: &x &x 1\n",
     "...\n...\n"].each do |src|
      error = assert_raises(Dan::Schema::Error, "expected rejection: #{src.inspect}") do
        Dan::Policy::DataSource.load_yaml(src)
      end
      codes = error.violations.map(&:code)
      assert(codes.include?("invalid YAML") || codes.include?("expected exactly one YAML document"),
             "unexpected codes for #{src.inspect}: #{codes.inspect}")
    end
  end

  # Shadow review m08: a tab after block-scalar indentation is content.
  def test_yaml_block_scalar_tab_after_indentation_is_content
    assert_equal({ "a" => "\tx\n" }, Dan::Policy::DataSource.load_yaml("a: |\n  \tx\n"))
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("a: |\n\tx\n")
    end
    assert_includes error.violations.map(&:code), "invalid YAML"
  end

  # Shadow review n03: load_json type-checks input like load_yaml.
  def test_json_rejects_non_string_input_as_schema_error
    [nil, 42, []].each do |input|
      error = assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_json(input) }
      assert_includes error.violations.map(&:code), "invalid JSON"
    end
  end

  # Shadow review R1-01: block-context container tags and anchored/tagged
  # block scalars are supported, and flow tags stop before flow indicators.
  def test_yaml_block_container_tags_and_property_block_scalars
    assert_equal({ "a" => { "b" => 1 } }, Dan::Policy::DataSource.load_yaml("a: !!map\n  b: 1\n"))
    assert_equal({ "a" => [1] }, Dan::Policy::DataSource.load_yaml("a: !!seq\n  - 1\n"))
    assert_equal({ "a" => "text\n" }, Dan::Policy::DataSource.load_yaml("a: &x |\n  text\n"))
    assert_equal({ "a" => "text\n" }, Dan::Policy::DataSource.load_yaml("a: !!str |\n  text\n"))
    assert_equal({ "a" => "true" }, Dan::Policy::DataSource.load_yaml("a: !!str\n  true\n"))
    assert_equal({ "a" => 1 }, Dan::Policy::DataSource.load_yaml("a: !!int\n  1\n"))
    assert_equal [{ "a" => 1 }], Dan::Policy::DataSource.load_yaml("- !!map\n  a: 1\n")
    assert_equal ["text\n"], Dan::Policy::DataSource.load_yaml("- &x |\n  text\n")
    assert_equal({ "a" => ["x"] }, Dan::Policy::DataSource.load_yaml("a: [!!str x]\n"))
    error = assert_raises(Dan::Schema::Error) { Dan::Policy::DataSource.load_yaml("a: [!!str]\n") }
    assert_includes error.violations.map(&:code), "invalid YAML"
  end

  # Shadow review R1-02: a comment line ends a multiline plain scalar instead
  # of being silently dropped from the continuation.
  def test_yaml_comment_line_ends_plain_scalar_continuation
    error = assert_raises(Dan::Schema::Error) do
      Dan::Policy::DataSource.load_yaml("a: foo\n  # c\n  bar\n")
    end
    assert_includes error.violations.map(&:code), "invalid YAML"
  end

  # Shadow review R1-06: a block sequence item plain scalar accepts a
  # continuation line indented by one space (YAML node indent n+1).
  def test_yaml_sequence_item_plain_scalar_continuation_indent_one
    assert_equal ["foo bar"], Dan::Policy::DataSource.load_yaml("- foo\n bar\n")
  end
end
