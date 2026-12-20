# frozen_string_literal: true

module Dan
  module Domain
    # Rule identity plus version (dan.rule/v1).
    RuleRef = Data.define(:id, :version)

    # One bounded request to an external custom-rule process: the
    # normalized issue projection plus declared facts and validated rule
    # configuration only — never credentials or unrelated issues.
    RuleRequest = Data.define(:request_id, :rule, :issue, :facts, :config)

    # One response: a closed result algebra value with reason and bounded
    # evidence. A malformed or oversized response is rejected at the
    # boundary and recorded as UNKNOWN upstream, never as PASS.
    RuleResponse = Data.define(
      :request_id, :rule, :result, :reason_code, :reason, :evidence
    )
  end
end
