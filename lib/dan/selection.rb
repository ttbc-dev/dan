# frozen_string_literal: true

module Dan
  # Immutable pipeline and records (spec §2, §6, §9). Service composes
  # the stages over one snapshot and effective policy and emits a
  # dan.selection-record/v1 record (docs/selection-service-v1.md).
  module Selection
  end
end

require_relative "selection/record"
require_relative "selection/service"
