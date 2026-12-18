# frozen_string_literal: true

# Probe: YAML safe-data parsing for dan.config/v1 (technical-spec §5, D-04).
# Asserts the bounded safe-load semantics Dan requires, and records parser
# behaviors (duplicate keys, merge keys, timestamps) the config validator
# must own because the parser will not.

require "yaml"

$results = []

def check(id, pass, detail)
  $results << pass
  puts "check #{id}: #{pass ? "PASS" : "FAIL"} — #{detail}"
end

def try(&blk)
  blk.call
rescue StandardError => e
  [:error, e.class.to_s]
end

# Rejection checks pass only for the recorded expected class(es): an
# unrelated parser error must not satisfy them. invalid UTF-8 diverges by
# runtime (Psych::SyntaxError on CRuby, Encoding::CompatibilityError on
# Spinel psych — docs/adapter-boundary-notes.md §3).
def rejected?(v, *classes)
  v.is_a?(Array) && v[0] == :error && classes.include?(v[1])
end

plain = <<~YAML
  schema: dan.config/v1
  repository_policy:
    exclusions: [blocked, wontfix]
    readiness:
      - type: required_section
        version: 1
YAML
v = try { YAML.safe_load(plain) }
check("plain_config", v.is_a?(Hash) && v["schema"] == "dan.config/v1" && v["repository_policy"]["readiness"][0]["type"] == "required_section",
      v.is_a?(Array) ? v[1] : v.class.to_s)

v = try { YAML.safe_load("a: &x 1\nb: *x\n") }
check("alias_rejected_default", rejected?(v, "Psych::AliasesNotEnabled"), v.is_a?(Array) ? v[1] : "no error")

v = try { YAML.safe_load("a: &x 1\nb: *x\n", aliases: true) }
check("aliases_opt_in", v.is_a?(Hash) && v["b"] == 1, v.is_a?(Array) ? v[1] : v.to_s)

v = try { YAML.safe_load("base: &b {k: 1}\nmerged:\n  <<: *b\n  j: 2\n", aliases: true) }
check("merge_key_with_alias", v.is_a?(Hash) && v["merged"] == { "k" => 1, "j" => 2 },
      v.is_a?(Array) ? v[1] : v.to_s)

v = try { YAML.safe_load("--- !ruby/object:OpenStruct {}\n") }
check("object_tag_rejected", rejected?(v, "Psych::DisallowedClass"), v.is_a?(Array) ? v[1] : "no error")

v = try { YAML.safe_load("--- !ruby/symbol admin\n") }
check("symbol_tag_rejected", rejected?(v, "Psych::DisallowedClass"), v.is_a?(Array) ? v[1] : "no error")

v = try { YAML.safe_load("--- :admin\n") }
check("bare_symbol_rejected", rejected?(v, "Psych::DisallowedClass"), v.is_a?(Array) ? v[1] : v.to_s)

v = try { YAML.safe_load("a: 1\na: 2\n") }
dup_detail = v.is_a?(Array) ? v[1] : "last-wins a=#{v["a"]}"
check("duplicate_key_observed", v.is_a?(Hash) && v["a"] == 2, dup_detail)

v = try { YAML.safe_load("--- a: 1\n--- b: 2\n") }
check("multidoc_observed", v.is_a?(Array) || v == { "a" => 1 },
      v.is_a?(Array) ? "rejected: #{v[1]}" : "first-doc-only: #{v}")

v = try { YAML.safe_load("n: 2026-01-15\n") }
check("date_scalar_observed", v.is_a?(Array) || v["n"].is_a?(String),
      v.is_a?(Array) ? "rejected: #{v[1]}" : "n=#{v["n"].class}")

v = try { YAML.safe_load("f: 1.5\nnan: .nan\ninf: -.inf\n") }
if v.is_a?(Hash)
  detail = v.map { |k, x| "#{k}=#{x.class}" }.join(",")
  check("scalar_typing_observed", v["f"] == 1.5, detail)
else
  check("scalar_typing_observed", false, v[1])
end

v = try { YAML.safe_load("k: \xFF\xFE\n".dup.force_encoding(Encoding::UTF_8)) }
check("invalid_utf8_rejected", rejected?(v, "Psych::SyntaxError", "Encoding::CompatibilityError"), v.is_a?(Array) ? v[1] : "no error")

v = try { YAML.safe_load("日本語: 値\n") }
check("utf8_content", v.is_a?(Hash) && v["日本語"] == "値", v.is_a?(Array) ? v[1] : v.to_s)

fixture = ENV["DAN_PROBE_DIR"] ? File.join(ENV["DAN_PROBE_DIR"], "probes", "fixtures", "config.yml") : File.join(File.dirname(__FILE__), "fixtures", "config.yml")
v = try { YAML.safe_load_file(fixture) }
check("safe_load_file", v.is_a?(Hash) && v["schema"] == "dan.config/v1", v.is_a?(Array) ? v[1] : v.to_s)

puts "probe_result: #{$results.all? ? "PASS" : "FAIL"}"
exit($results.all? ? 0 : 1)
