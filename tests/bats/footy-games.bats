#!/usr/bin/env bats

@test "footy-games mirrors the stored runs without leaking the token" {
  run python3 "$BLUEPRINT_ROOT/tests/python/test_footy_games.py"
  [ "$status" -eq 0 ]
}
