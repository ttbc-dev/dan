# frozen_string_literal: true

require_relative "adapters/rule_host"

module Dan
  # Explicit IO boundary adapters (technical-spec sections 2, 7.1). Core
  # stays pure; only adapters spawn processes, read the environment or
  # perform network/process I/O.
  module Adapters
  end
end

require_relative "adapters/github/mapping"
require_relative "adapters/github/pagination"
require_relative "adapters/github/http"
require_relative "adapters/github/source"
require_relative "adapters/snapshot_file"
require_relative "adapters/taisan_selector"
