#!/usr/bin/env bats
# lib/redact-literal.sh: the one place that turns the secrets file into sed
# rules. Both redact-transcript and redact-sessions source it.

bats_require_minimum_version 1.5.0

setup() {
  : "${BLUEPRINT_ROOT:?unset, run via tests/bats/run.sh}"
  LIB="$BLUEPRINT_ROOT/lib/redact-literal.sh"
  TMPDIR=$(mktemp -d)
  export HOME="$TMPDIR"
  mkdir -p "$HOME/.aicodingsetup"
  SECRETS="$HOME/.aicodingsetup/.secrets.env"
  . "$LIB"
}

teardown() { case "${TMPDIR:-}" in */tmp.*) rm -rf "$TMPDIR" ;; esac }

V="abcdefghijklmnopqrstuvwxyz"

@test "b64 core, offset 0: full encoding minus the mixed last char" {
  # 26 bytes, 26 % 3 == 2, so the last char carries padding bits.
  run redact_literal_b64_core "$V" 0
  [ "$output" = "YWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eX" ]
}

@test "b64 core, offset 1: drops two leading chars, ends on a byte boundary" {
  run redact_literal_b64_core "$V" 1
  [ "$output" = "FiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6" ]
  [[ "$(printf 'X%sY' "$V" | base64 -w0)" == *"$output"* ]]
}

@test "b64 core, offset 2: drops three leading chars and the mixed last char" {
  run redact_literal_b64_core "$V" 2
  [[ "$(printf 'XX%sYZ' "$V" | base64 -w0)" == *"$output"* ]]
  [ "${#output}" -ge 12 ]
}

@test "transcript mode: raw and json variants, anonymous marker" {
  printf 'GH_TOKEN=abc"def\\ghijklmno\n' > "$SECRETS"
  run redact_literal_rules transcript "$SECRETS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'[REDACTED]/g'* ]]
  [[ "$output" != *'[REDACTED:'* ]]
  [ "$(printf '%s\n' "$output" | grep -c '^s/')" -eq 2 ]
}

@test "sessions mode: named marker, raw, and one rule per distinct base64 core" {
  printf 'GH_TOKEN=%s\n' "$V" > "$SECRETS"
  run redact_literal_rules sessions "$SECRETS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'[REDACTED:GH_TOKEN]/g'* ]]
  # raw + 3 b64 cores. The URL-safe variants of an alphabet-only core are
  # identical to the standard ones and fold away, as does the JSON variant.
  [ "$(printf '%s\n' "$output" | grep -c '^s/')" -eq 4 ]
}

@test "sessions mode: a value of 8 to 11 chars gets literal rules but no base64" {
  printf 'SHORT=abcdefgh\n' > "$SECRETS"
  run redact_literal_rules sessions "$SECRETS"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^s/')" -eq 1 ]
}

@test "sessions rules redact a value planted at every base64 alignment" {
  printf 'GH_TOKEN=%s\n' "$V" > "$SECRETS"
  local script; script="$(redact_literal_rules sessions "$SECRETS")"
  local blob0 blob1 blob2
  blob0="$(printf '%s' "$V" | base64 -w0)"
  blob1="$(printf 'X%sYZ' "$V" | base64 -w0)"
  blob2="$(printf 'XX%sY' "$V" | base64 -w0)"
  run sed -E -f <(printf '%s' "$script") <<EOF
plain $V here
b0 $blob0
b1 $blob1
b2 $blob2
EOF
  [[ "$output" != *"$V"* ]]
  [[ "$output" != *"$blob0"* ]]
  [[ "$output" != *"$blob1"* ]]
  [[ "$output" != *"$blob2"* ]]
  [ "$(printf '%s\n' "$output" | grep -c 'REDACTED:GH_TOKEN')" -eq 4 ]
}

@test "urlsafe base64 of the value is redacted too" {
  printf 'GH_TOKEN=%s\n' "$V" > "$SECRETS"
  local script; script="$(redact_literal_rules sessions "$SECRETS")"
  local blob; blob="$(printf '~~%s??' "$V" | base64 -w0 | tr '+/' '-_')"
  run sed -E -f <(printf '%s' "$script") <<< "u $blob"
  [[ "$output" != *"$blob"* ]]
}

@test "an unrelated base64 blob survives" {
  printf 'GH_TOKEN=%s\n' "$V" > "$SECRETS"
  local script; script="$(redact_literal_rules sessions "$SECRETS")"
  local other; other="$(printf 'the quick brown fox jumps over the lazy dog' | base64 -w0)"
  run sed -E -f <(printf '%s' "$script") <<< "keep $other"
  [ "$output" = "keep $other" ]
}

@test "absent file: exit 0, empty script" {
  run redact_literal_rules sessions "$SECRETS"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "unreadable file: exit 1, empty script" {
  if [ "$(id -u)" -eq 0 ]; then skip "root can read a chmod 000 file"; fi
  printf 'GH_TOKEN=%s\n' "$V" > "$SECRETS"; chmod 000 "$SECRETS"
  run redact_literal_rules sessions "$SECRETS"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "unknown mode: exit 1" {
  printf 'GH_TOKEN=%s\n' "$V" > "$SECRETS"
  run redact_literal_rules bogus "$SECRETS"
  [ "$status" -eq 1 ]
}

@test "comments, blanks, export prefix and quotes are handled" {
  cat > "$SECRETS" <<'EOF'
# comment

export A="abcdefghijkl"
B='mnopqrstuvwx'
C=
EOF
  run redact_literal_rules sessions "$SECRETS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'[REDACTED:A]'* ]]
  [[ "$output" == *'[REDACTED:B]'* ]]
  [[ "$output" != *'"'* ]]
}

@test "two keys sharing one value fold into one marker naming both" {
  printf 'A=%s\nB=%s\nC=zzzzzzzzzzzzzz\n' "$V" "$V" > "$SECRETS"
  run redact_literal_rules sessions "$SECRETS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'[REDACTED:A,B]/g'* ]]
  [[ "$output" == *'[REDACTED:C]/g'* ]]
  [[ "$output" != *'[REDACTED:A]/g'* ]]
}

@test "a value that is a prefix of another: both keys reported, longer wins" {
  printf 'A=abcdefgh\nB=abcdefgh1234\n' > "$SECRETS"
  local script; script="$(redact_literal_rules sessions "$SECRETS")"
  run sed -E -f <(printf '%s' "$script") <<< "x abcdefgh1234 y abcdefgh z"
  # B contains A, so whoever saw B saw A: B's marker names both.
  [ "$output" = "x [REDACTED:A,B] y [REDACTED:A] z" ]
}

@test "a value starting with a quote: the JSON-escaped form is replaced cleanly" {
  printf 'Q="\"quoted-secret-value"\n' > "$SECRETS"
  local script; script="$(redact_literal_rules sessions "$SECRETS")"
  run sed -E -f <(printf '%s' "$script") <<< '{"t":"say \"quoted-secret-value now"}'
  [ "$output" = '{"t":"say [REDACTED:Q] now"}' ]
}

@test "a non-ASCII value: base64 alignment uses byte length" {
  local u="pässwörd-ünïcode-secret"
  printf 'U=%s\n' "$u" > "$SECRETS"
  local script; script="$(redact_literal_rules sessions "$SECRETS")"
  local b0 b1 b2
  b0="$(printf '%s' "$u" | base64 -w0)"
  b1="$(printf 'X%sYZ' "$u" | base64 -w0)"
  b2="$(printf 'XX%sY' "$u" | base64 -w0)"
  run sed -E -f <(printf '%s' "$script") <<< "$b0 $b1 $b2"
  [[ "$output" != *"$b0"* ]]
  [[ "$output" != *"$b1"* ]]
  [[ "$output" != *"$b2"* ]]
}

@test "distinct values sharing a base64 core: the shared rule names both keys" {
  # 'A' (0x41) and 'Q' (0x51) share their low nibble, so the offset-1 cores
  # of these two values are identical.
  printf 'K1=Aabcdefghijk\nK2=Qabcdefghijk\n' > "$SECRETS"
  local script; script="$(redact_literal_rules sessions "$SECRETS")"
  local blob; blob="$(printf 'xQabcdefghijk' | base64 -w0)"
  run sed -E -f <(printf '%s' "$script") <<< "$blob"
  [[ "$output" == *"REDACTED:K1,K2"* ]]
  [[ "$output" != *"$blob"* ]]
}

@test "base64 floor counts bytes: an 8-char two-byte-per-char value gets base64 rules" {
  printf 'W=ääääääää\n' > "$SECRETS"
  run redact_literal_rules sessions "$SECRETS"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^s/')" -gt 1 ]
}

@test "a short multibyte value that is 8+ bytes does not trip the fail-closed count" {
  printf 'M=ääää\n' > "$SECRETS"
  run redact_literal_rules sessions "$SECRETS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'[REDACTED:M]'* ]]
}

@test "pairs mode: hex pattern and marker per line, same set and order as sessions" {
  printf 'A_KEY=%s\nB_KEY=%s\n' "$V" 'has"quote_and_more' > "$SECRETS"
  run redact_literal_rules pairs "$SECRETS"
  [ "$status" -eq 0 ]
  while IFS=' ' read -r hex marker; do
    [[ "$hex" =~ ^([0-9a-f][0-9a-f])+$ ]]
    [[ "$marker" =~ ^\[REDACTED:[A-Z_,]+\]$ ]]
  done <<< "$output"
  # the first line is the longest pattern; decoded, it is a pattern the sessions script also carries
  local first; first="$(head -1 <<< "$output" | cut -d' ' -f1 | python3 -c 'import sys; sys.stdout.write(bytes.fromhex(sys.stdin.read().strip()).decode())')"
  run redact_literal_rules sessions "$SECRETS"
  [[ "$output" == *"$(redact_literal_ere_escape "$first")"* ]]
  # the JSON-escaped form of the quoted value is present, verbatim hex
  run redact_literal_rules pairs "$SECRETS"
  [[ "$output" == *"$(printf '%s' 'has\"quote_and_more' | od -An -v -tx1 | tr -d ' \n') [REDACTED:B_KEY]"* ]]
  [[ "$output" != *"$V"* ]]
}

@test "pairs mode: same line count as sessions mode, shared value names both keys" {
  printf 'A_KEY=%s\nB_KEY=%s\n' "$V" "$V" > "$SECRETS"
  local a b
  a="$(redact_literal_rules sessions "$SECRETS" | wc -l)"
  b="$(redact_literal_rules pairs "$SECRETS" | wc -l)"
  [ "$a" -eq "$b" ]
  redact_literal_rules pairs "$SECRETS" | grep -q ' \[REDACTED:A_KEY,B_KEY\]$'
}

@test "HTML-escaped and doubly JSON-escaped forms are covered, transcript mode is unchanged" {
  local v='p&ss<wo>rd"x\y'
  printf 'GH_TOKEN=%s\n' "$v" > "$SECRETS"
  python3 - "$v" > "$TMPDIR/forms" <<'EOF'
import json, sys
v = sys.argv[1]
html = lambda t: t.replace("&", "\\u0026").replace("<", "\\u003c").replace(">", "\\u003e")
esc = lambda t: json.dumps(t)[1:-1]
for f in (v, esc(v), esc(esc(v)), html(esc(v)), esc(html(esc(v))), html(esc(esc(v)))):
    print(f)
EOF
  [ "$(sort -u "$TMPDIR/forms" | wc -l)" -eq 6 ]
  redact_literal_rules sessions "$SECRETS" > "$TMPDIR/rules"
  [ "$(sed -E -f "$TMPDIR/rules" "$TMPDIR/forms" | sort -u)" = "[REDACTED:GH_TOKEN]" ]
  local f
  while IFS= read -r f; do
    redact_literal_rules pairs "$SECRETS" | grep -c "^$(printf '%s' "$f" | od -An -v -tx1 | tr -d ' \n') " >/dev/null
  done < "$TMPDIR/forms"
  [ "$(redact_literal_rules transcript "$SECRETS" | wc -l)" -eq 2 ]
}
