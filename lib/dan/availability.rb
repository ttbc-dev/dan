# frozen_string_literal: true

require_relative "availability/evaluate"

module Dan
  # Closed/in-flight/caller exclusion checks (spec §2, §8, §10). Pure:
  # no access to any Taisan execution store and no IO. Frozen contract:
  # docs/availability-v1.md.
  module Availability
  end
end
