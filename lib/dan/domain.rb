# frozen_string_literal: true

module Dan
  # IssueRef, Issue, Snapshot, DependencyEdge, decisions (spec §2).
  module Domain
  end
end

require_relative "domain/freeze"
require_relative "domain/results"
require_relative "domain/identity"
require_relative "domain/issue"
require_relative "domain/dependency_edge"
require_relative "domain/snapshot"
require_relative "domain/rule_contract"
require_relative "domain/loader"
