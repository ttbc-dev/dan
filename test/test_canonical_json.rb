# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestCanonicalJson < Minitest::Test
  FIXTURES = File.expand_path("fixtures", __dir__)

  def test_sorted_keys_and_compact_form
    doc = { "b" => 1, "a" => { "z" => nil, "y" => [true, "x"] } }
    assert_equal '{"a":{"y":[true,"x"],"z":null},"b":1}',
                 Dan::Schema::CanonicalJson.emit(doc)
  end

def test_string_escaping
  # JSON.generate shares the escaping contract: \", \\, short escapes for
  # standard controls, control chars under 0x20, raw UTF-8 above.
  [
    "a\nb\tc\"d\\e",
    "",
    "日本語",
    "plain",
    ""
  ].each do |str|
    assert_equal JSON.generate(str), Dan::Schema::CanonicalJson.emit(str)
  end
end

  def test_array_order_is_preserved
    assert_equal "[3,1,2]", Dan::Schema::CanonicalJson.emit([3, 1, 2])
  end

  def test_digest_ignores_key_order_and_observed_at
    snap_a = Dan::Domain::Loader.snapshot(
      JSON.parse(File.read(File.join(FIXTURES, "snapshot-complete.json")))
    )
    reordered = JSON.parse(File.read(File.join(FIXTURES, "snapshot-complete.json")))
    reordered["observed_at"] = "2031-01-01T00:00:00Z"
    shuffled = {}
    reordered.keys.shuffle.each { |k| shuffled[k] = reordered[k] }
    snap_b = Dan::Domain::Loader.snapshot(shuffled)

    assert_equal snap_a.digest, snap_b.digest
    refute_equal snap_a, snap_b
    assert_equal 64, snap_a.digest.length
    assert_match(/\A[0-9a-f]{64}\z/, snap_a.digest)
  end

  def test_digest_changes_with_semantic_content
    base = JSON.parse(File.read(File.join(FIXTURES, "snapshot-complete.json")))
    snap_a = Dan::Domain::Loader.snapshot(base)

    changed = JSON.parse(File.read(File.join(FIXTURES, "snapshot-complete.json")))
    changed["issues"][0]["title"] = "Different title"
    snap_c = Dan::Domain::Loader.snapshot(changed)

    refute_equal snap_a.digest, snap_c.digest
  end

  def test_mislabeled_utf8_string_is_emitted_as_utf8
    # Valid UTF-8 bytes under a non-UTF-8 tag must still serialize to
    # identical canonical output — the tag is not part of the value.
    mislabeled = "日本語".dup.force_encoding(Encoding::ASCII_8BIT)
    assert_equal '"日本語"', Dan::Schema::CanonicalJson.emit(mislabeled)
    assert_equal JSON.generate("日本語"), Dan::Schema::CanonicalJson.emit(mislabeled)
  end

  def test_undecodable_bytes_cannot_be_serialized
    # Broken bytes have no canonical UTF-8 form; serializing one —
    # directly or nested — must fail rather than emit corrupt output.
    bad = "ab\xff".b
    assert_raises(Dan::Schema::Error) { Dan::Schema::CanonicalJson.emit(bad) }
    assert_raises(Dan::Schema::Error) { Dan::Schema::CanonicalJson.emit({ "k" => bad }) }
  end

  def test_digest_matches_taisan_prefix_convention
    digest = Dan::Schema::CanonicalJson.digest("proposal-v1:", { "schema" => "proposal-v1" })
    require "digest"
    expected = Digest::SHA256.hexdigest('proposal-v1:{"schema":"proposal-v1"}')
    assert_equal expected, digest
  end

  def test_bounded_size_matches_emitted_size_within_limit
    doc = {
      "b" => 1,
      "a" => { "z" => nil, "y" => [true, "x"] },
      "esc" => "a\nb\t\"\\",
      "multi" => "日本語",
      "float" => 1.5,
      "list" => [1, -23, false, nil]
    }
    exact = Dan::Schema::CanonicalJson.emit(doc).bytesize
    assert_equal exact, Dan::Schema::CanonicalJson.bounded_size(doc, exact, 32)
    # One byte under the exact size reports only a lower bound.
    assert_operator Dan::Schema::CanonicalJson.bounded_size(doc, exact - 1, 32), :>, exact - 1
  end

  def test_bounded_size_stops_past_the_limit
    # Measuring an over-bound input must not consume the whole
    # subtree — the returned lower bound clears the limit without ever
    # approaching the full serialized size.
    doc = { "k#{'x' * 5000}" => "v", "rest" => ["y" * 5000] }
    full = Dan::Schema::CanonicalJson.emit(doc).bytesize
    partial = Dan::Schema::CanonicalJson.bounded_size(doc, 64, 32)
    assert_operator partial, :>, 64
    assert_operator partial, :<, full
  end

  def test_bounded_size_reports_overdepth
    nested = "leaf"
    40.times { nested = { "a" => nested } }
    assert_equal :too_deep, Dan::Schema::CanonicalJson.bounded_size(nested, 1024 * 1024, 32)

    shallow = { "a" => { "b" => "leaf" } }
    assert_equal Dan::Schema::CanonicalJson.emit(shallow).bytesize,
                 Dan::Schema::CanonicalJson.bounded_size(shallow, 1024, 32)
  end

  def test_bounded_size_bounds_oversized_string_and_bignum_work
    # Measurement must stay within the limit-sized budget even for a
    # string or integer whose full form is far larger than the limit.
    huge = "x" * 1_000_000
    assert_operator Dan::Schema::CanonicalJson.bounded_size(huge, 64, 32), :>, 64

    bignum = 1 << 1_000_000
    assert_operator Dan::Schema::CanonicalJson.bounded_size(bignum, 64, 32), :>, 64
  end

  def test_bounded_size_rejects_undecodable_bytes
    bad = "ab\xff".b
    assert_raises(Dan::Schema::Error) do
      Dan::Schema::CanonicalJson.bounded_size({ "k" => bad }, 1024, 32)
    end
  end

  # The depth bound applies to scalar children too: a scalar at depth
  # MAX_DEPTH + 1 is rejected by bounded_size, so emit must reject the
  # same document instead of serializing it off by one.
  def test_emit_depth_guard_covers_scalar_children
    at_bound = "leaf"
    Dan::Schema::Validator::MAX_DEPTH.times { at_bound = { "a" => at_bound } }
    assert_equal '{"a":' * Dan::Schema::Validator::MAX_DEPTH + '"leaf"' +
                 "}" * Dan::Schema::Validator::MAX_DEPTH,
                 Dan::Schema::CanonicalJson.emit(at_bound)

    over_depth = { "a" => at_bound }
    assert_equal :too_deep,
                 Dan::Schema::CanonicalJson.bounded_size(
                   over_depth, 1 << 20, Dan::Schema::Validator::MAX_DEPTH
                 )
    assert_raises(Dan::Schema::Error) { Dan::Schema::CanonicalJson.emit(over_depth) }
  end

  # The node budget must admit the largest semantic document a
  # schema-valid dan.selection-record/v1 can carry. Derive the item and
  # byte bounds from the schema itself so the check cannot drift from
  # the frozen contract.
  def test_emit_node_budget_covers_schema_record_maximum
    schema = Dan::Schema.document("dan.selection-record/v1")
    defs = schema["$defs"]
    bounded_nodes = defs["boundedJson"]["x-maxBytes"] / 2 # container emits >= 2 bytes
    evidence_nodes = 1 + defs["evidence"]["maxProperties"]
    max_rules = defs["evaluation"]["properties"]["readiness"]["properties"]["rules"]["maxItems"]
    max_evals = schema["properties"]["evaluations"]["maxItems"]
    max_scope = schema["properties"]["scope"]["maxItems"]
    max_exclusions = schema["properties"]["exclusions"]["maxItems"]
    max_strategies = schema["properties"]["strategies"]["maxItems"]
    max_candidates = schema["properties"]["candidates"]["maxItems"]

    per_rule = 1 + bounded_nodes + evidence_nodes + 2 + (2 * bounded_nodes)
    per_evaluation = (max_rules * per_rule) + 523
    top_level = 1 + 1 + 1 + (1 + bounded_nodes + 1) + (max_scope + 1) + 1 +
                (max_exclusions * 2 + 1) +
                (max_strategies * (1 + bounded_nodes) + 1) +
                (max_candidates * 2 + 1) + 1 + 1
    needed = (max_evals * per_evaluation) + top_level

    assert_operator Dan::Schema::CanonicalJson::MAX_EMIT_NODES, :>=, needed
  end

  # emit is a bounded traversal like bounded_size: a cyclic or
  # over-deep document fails with Error at the depth bound instead of
  # overflowing the stack, and a shared-reference DAG expands per
  # occurrence until the node budget rejects it.
  def test_emit_bounds_depth_cycles_and_expansion
    cyclic = {}
    cyclic["self"] = cyclic
    assert_raises(Dan::Schema::Error) { Dan::Schema::CanonicalJson.emit(cyclic) }

    deep = "leaf"
    40.times { deep = { "a" => deep } }
    assert_raises(Dan::Schema::Error) { Dan::Schema::CanonicalJson.emit(deep) }

    shared = { "v" => 1 }
    dag = { "a" => shared, "b" => shared }
    assert_raises(Dan::Schema::Error) do
      Dan::Schema::CanonicalJson.emit(dag, 0, [2])
    end
    assert_equal '{"a":{"v":1},"b":{"v":1}}', Dan::Schema::CanonicalJson.emit(dag)

    # A small shared DAG whose expansion exceeds the default bound is
    # rejected by the memoized preflight without walking the expansion.
    huge = { "v" => 1 }
    22.times { huge = { "a" => [huge, huge, huge] } }
    assert_raises(Dan::Schema::Error) { Dan::Schema::CanonicalJson.emit(huge) }

    # Even below MAX_EMIT_NODES, shared-reference expansion is capped so
    # a small DAG cannot materialize billions of repeated nodes first.
    large = { "v" => 1 }
    20.times { large = { "a" => [large, large, large] } }
    assert_raises(Dan::Schema::Error) { Dan::Schema::CanonicalJson.emit(large) }
  end
end
