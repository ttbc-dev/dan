# frozen_string_literal: true

require_relative "priority/rank"

module Dan
  # Ordered priority rules and deterministic ranking (spec §2, §6, §9).
  # Pure: it ranks exactly the candidate set that passed the gates and
  # never evaluates or bypasses a gate. Frozen contract:
  # docs/priority-ranking-v1.md.
  module Priority
  end
end
