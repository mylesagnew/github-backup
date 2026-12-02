#!/usr/bin/env bats
# Dry-run mode: no GitHub calls and no writes outside the temp workspace.
# Stubs write marker files because `run` executes in a subshell.

load helpers

setup() {
  load_libs
  MARKERS="${TEST_DIR}/markers"; mkdir -p "$MARKERS"
  repo_exists_on_github() { touch "${MARKERS}/exists"; return 1; }
  create_github_repo()    { touch "${MARKERS}/create"; }
  push_mirror()           { touch "${MARKERS}/push"; }
  set_default_branch()    { touch "${MARKERS}/branch"; }
  DRY_RUN=true
  ARCHIVE="${TEST_DIR}/a.tar.gz"
  make_archive "$ARCHIVE" test-user__repo-one acme__repo-two
}
teardown() { teardown_test_dir; }

@test "dry-run push: no GitHub function is called" {
  run run_restore "$ARCHIVE"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$MARKERS")" ]
}

@test "dry-run push: reports each target, including the org owner" {
  run run_restore "$ARCHIVE"
  [[ "$output" == *"DRY-RUN"*"would push test-user__repo-one → test-user/repo-one"* ]]
  [[ "$output" == *"would push acme__repo-two → acme/repo-two"* ]]
}

@test "dry-run: nothing left behind in RESTORE_ROOT" {
  run run_restore "$ARCHIVE"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$RESTORE_ROOT")" ]
}

@test "dry-run local mode: no mirrors copied" {
  MODE=local
  run run_restore "$ARCHIVE"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$RESTORE_ROOT")" ]
}

@test "dry-run both mode with force: still no GitHub calls" {
  MODE=both FORCE=true
  run run_restore "$ARCHIVE"
  [ "$status" -eq 0 ]
  [ -z "$(ls -A "$MARKERS")" ]
}
