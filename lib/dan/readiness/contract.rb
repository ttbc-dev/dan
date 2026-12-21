# frozen_string_literal: true

module Dan
  module Readiness
    # What an in-process (built-in) rule evaluator returns: a closed rule
    # algebra value, a bounded reason code and bounded evidence (spec
    # section 7). result is one of :pass, :fail, :unknown, :skip.
    RuleResult = Data.define(:result, :reason_code, :evidence)

    # What an injected external rule host returns for one dan.rule/v1
    # request: the wire response hash (or nil when no observation was
    # produced) plus optional external-execution metadata in the
    # dan.selection-record/v1 externalExecution shape. The engine
    # validates both before trusting either.
    Observation = Data.define(:response, :external)
  end
end
