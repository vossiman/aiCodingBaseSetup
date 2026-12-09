#!/usr/bin/env bats

@test "reddit-read quotes Reddit text as untrusted data and only talks to its two hosts" {
  run python3 "$BLUEPRINT_ROOT/tests/python/test_reddit_read.py"
  [ "$status" -eq 0 ]
}
