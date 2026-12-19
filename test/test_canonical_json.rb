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
end
