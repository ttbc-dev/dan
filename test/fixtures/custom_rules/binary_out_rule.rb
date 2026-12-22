# frozen_string_literal: true

$stdin.read
# Bytes that cannot decode as UTF-8 — the response contract is exactly
# one UTF-8 JSON object, so this must fail closed.
$stdout.write([0x7B, 0xFF, 0xFE, 0x7D].pack("C*"))
