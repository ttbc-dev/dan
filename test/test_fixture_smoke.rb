# frozen_string_literal: true

require_relative "test_helper"
require "json"

class TestFixtureSmoke < Minitest::Test
  FIXTURE = File.expand_path("fixtures/snapshot-minimal.json", __dir__)

  def test_snapshot_fixture_loads_and_has_required_shape
    data = JSON.parse(File.read(FIXTURE))
    assert_equal "dan.snapshot/v1", data.fetch("schema")
    assert_equal true, data.fetch("complete")
    %w[issues dependencies coverage scope source].each do |key|
      assert data.key?(key), "fixture missing #{key}"
    end
  end
end
