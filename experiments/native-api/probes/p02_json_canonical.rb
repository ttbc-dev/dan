# frozen_string_literal: true

# Probe: canonical JSON encoding + SHA256 digest parity (technical-spec §9,
# D-09). The canonical form Dan needs: recursive object-key sort, UTF-8,
# deterministic escaping, explicit types — never Hash#inspect. The printed
# digests are the parity evidence: identical bytes across CRuby 3.4.13,
# CRuby 4.0.10, the frozen-string oracle and Spinel-native on both OSes.

require "json"
require "digest"

$results = []

def check(id, pass, detail)
  $results << pass
  puts "check #{id}: #{pass ? "PASS" : "FAIL"} — #{detail}"
end

def canonical(obj)
  case obj
  when Hash
    pairs = obj.map { |k, v| [k.to_s, canonical(v)] }.sort_by { |p| p[0] }
    "{" + pairs.map { |k, v| JSON.generate(k) + ":" + v }.join(",") + "}"
  when Array
    "[" + obj.map { |e| canonical(e) }.join(",") + "]"
  else
    JSON.generate(obj)
  end
end

def digest(obj)
  Digest::SHA256.hexdigest(canonical(obj))
end

h1 = { "b" => 2, "a" => { "y" => [1, 2], "x" => "日本語" } }
h2 = { "a" => { "x" => "日本語", "y" => [1, 2] }, "b" => 2 }
check("insertion_order_independent", digest(h1) == digest(h2), digest(h1)[0, 16])

d = digest({ "a" => { "x" => "日本語", "y" => [1, 2] }, "b" => 2 })
check("golden_digest_utf8", d == "62bb49cbf76d4062f28e07a7cb1fed0d152c193fd3c3ea65da116945b516fd97", "sha256=#{d}")

arr1 = digest({ "v" => [[1, 2], [3]] })
arr2 = digest({ "v" => [[3], [1, 2]] })
check("array_order_significant", arr1 != arr2, "arrays differ")

ctrl = JSON.generate("x\x01y\t")
check("control_escape", ctrl == "\"x\\u0001y\\t\"", ctrl)

floats = JSON.generate({ "a" => 1.0, "b" => -0.5, "c" => 1.5e10 })
check("float_format", floats == '{"a":1.0,"b":-0.5,"c":15000000000.0}', floats)

nested = canonical({ "z" => [{ "b" => 1, "a" => "é" }], "a" => true })
check("golden_canonical_string", nested == '{"a":true,"z":[{"a":"é","b":1}]}', nested)

round = JSON.parse(nested)
check("roundtrip_parse", round["z"][0]["a"] == "é", "ok")

big = digest({ "n" => 9_007_199_254_740_993, "neg" => -42 })
check("integer_digest", big == "f5de85b1e0e324343b5f206651dbd3be06c5d8258c35d69652ed929bde68273f", "sha256=#{big}")

puts "probe_result: #{$results.all? ? "PASS" : "FAIL"}"
exit($results.all? ? 0 : 1)
