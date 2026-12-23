#!/usr/bin/env bats

@test "aiyes saves only complete fresh pictures and keeps the camera password private" {
  run python3 "$BLUEPRINT_ROOT/tests/python/test_aiyes.py"
  [ "$status" -eq 0 ]
}
