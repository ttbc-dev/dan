# frozen_string_literal: true

# Probe: file IO for config/snapshot reads and sidecar writes (technical-spec
# §3 gate). Read paths must surface errors and detect invalid UTF-8; write
# paths must use the tmp+rename pattern Dan will rely on for artifacts.

require "tmpdir"
require "digest"
require "json"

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

Dir.mktmpdir("dan-probe-fileio") do |dir|
  path = File.join(dir, "snapshot.json")
  payload = JSON.generate({ "schema" => "dan.snapshot/v1", "issues" => [1, 2] })
  File.write(path, payload)
  check("write_read_roundtrip", File.read(path) == payload, "bytes=#{File.size(path)}")

  v = try { File.read(File.join(dir, "missing.json")) }
  check("missing_raises", v.is_a?(Array) && v[0] == :error, v.is_a?(Array) ? v[1] : "no error")

  bad = File.join(dir, "bad-utf8.bin")
  File.binwrite(bad, "bad \xFF\xFE utf8")
  content = File.binread(bad)
  utf8 = content.dup.force_encoding(Encoding::UTF_8)
  check("invalid_utf8_detected", !utf8.valid_encoding?, "valid_encoding=#{utf8.valid_encoding?}")

  cap = 10
  v = try do
    File.open(path, "rb") do |f|
      buf = f.read(cap + 1)
      buf.bytesize > cap ? :over_cap : buf.bytesize
    end
  end
  check("bounded_read", v == :over_cap, v.to_s)

  final = File.join(dir, "record.json")
  tmp = File.join(dir, "record.json.tmp")
  File.write(final, "old")
  File.write(tmp, payload)
  File.rename(tmp, final)
  check("atomic_rename", File.read(final) == payload && !File.exist?(tmp), "replaced")

  bin_sha = Digest::SHA256.file(path).hexdigest
  str_sha = Digest::SHA256.hexdigest(File.binread(path))
  check("digest_file_matches", bin_sha == str_sha, bin_sha[0, 16])

  v = try { File.stat(path).size }
  check("stat_size", v == payload.bytesize, v.to_s)
end

puts "probe_result: #{$results.all? ? "PASS" : "FAIL"}"
exit($results.all? ? 0 : 1)
