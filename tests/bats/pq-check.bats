#!/usr/bin/env bats

@test "pq-check passes a TLS 1.3 hybrid endpoint and fails legacy, classical, plain and untrusted ones" {
  command -v node >/dev/null || skip "node is not installed"
  command -v openssl >/dev/null || skip "openssl is not installed"
  node -e "require('node:tls').createSecureContext({ecdhCurve: 'X25519MLKEM768'})" 2>/dev/null \
    || skip "this node cannot offer the hybrid group (needs OpenSSL 3.5 or newer)"
  run node "$BLUEPRINT_ROOT/tests/node/test_pq_check.js"
  echo "$output"
  [ "$status" -eq 0 ]
}
