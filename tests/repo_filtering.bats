#!/usr/bin/env bats
# FILTER_REPOS behaviour in lib/restore_engine.sh (live mode, stubbed GitHub).

load helpers

setup() {
  load_libs
  PUSHED="${TEST_DIR}/pushed"; mkdir -p "$PUSHED"
  repo_exists_on_github() { return 1; }
  create_github_repo()    { :; }
  push_mirror()           { touch "${PUSHED}/$2"; }
  set_default_branch()    { :; }
  ARCHIVE="${TEST_DIR}/a.tar.gz"
  make_archive "$ARCHIVE" test-user__alpha test-user__beta acme__gamma
}
teardown() { teardown_test_dir; }

@test "empty FILTER_REPOS: all repos are pushed" {
  run run_restore "$ARCHIVE"
  [ "$status" -eq 0 ]
  [ "$(ls "$PUSHED" | tr '\n' ' ')" = "alpha beta gamma " ]
}

@test "FILTER_REPOS by repo name: only those repos are pushed" {
  FILTER_REPOS=(alpha gamma)
  run run_restore "$ARCHIVE"
  [ "$status" -eq 0 ]
  [ "$(ls "$PUSHED" | tr '\n' ' ')" = "alpha gamma " ]
}

@test "FILTER_REPOS by archive dir name (owner__repo) also matches" {
  FILTER_REPOS=(acme__gamma)
  run run_restore "$ARCHIVE"
  [ "$status" -eq 0 ]
  [ "$(ls "$PUSHED")" = "gamma" ]
}

@test "FILTER_REPOS with no match: nothing is pushed" {
  FILTER_REPOS=(does-not-exist)
  run run_restore "$ARCHIVE"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$PUSHED")" ]
}
