#!/usr/bin/env bats
# Owner handling, safety checks, and real git pushes in lib/restore_engine.sh.
# GitHub API calls are stubbed; pushes go to file:// "server" repos.

load helpers

setup() {
  load_libs
  CALLS="${TEST_DIR}/calls.log"; : >"$CALLS"
  export GITHUB_SERVER_URL="file://${TEST_DIR}/server"
  repo_exists_on_github() { echo "exists $1/$2" >>"$CALLS"; [[ -d "${TEST_DIR}/server/$1/$2.git" ]]; }
  create_github_repo()    { echo "create $1/$2" >>"$CALLS"; git init --bare --quiet "${TEST_DIR}/server/$1/$2.git"; }
  set_default_branch()    { echo "default-branch $1/$2" >>"$CALLS"; }
}
teardown() { teardown_test_dir; }

# Build an archive the way github-backup.sh does, from real repos.
backup_archive() {
  local stage="${TEST_DIR}/stage" name
  mkdir -p "$stage"
  for name in "$@"; do make_source_repo "${stage}/${name}.git"; done
  tar -czf "${TEST_DIR}/a.tar.gz" -C "$stage" .
  rm -rf "$stage"
}

@test "org repos are checked, created, and pushed under the org, not GITHUB_USER" {
  backup_archive acme__tool test-user__app
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  grep -qx "exists acme/tool" "$CALLS"
  grep -qx "create acme/tool" "$CALLS"
  grep -qx "create test-user/app" "$CALLS"
  git -C "${TEST_DIR}/server/acme/tool.git" rev-parse --verify -q refs/heads/main
}

@test "push sends branches and tags but not GitHub's hidden refs/pull/*" {
  backup_archive test-user__app
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  local remote="${TEST_DIR}/server/test-user/app.git"
  git -C "$remote" rev-parse --verify -q refs/heads/main
  git -C "$remote" rev-parse --verify -q refs/heads/feature
  git -C "$remote" rev-parse --verify -q refs/tags/v1
  refute git -C "$remote" rev-parse --verify -q refs/pull/1/head
}

@test "default branch is set only for newly created repos" {
  backup_archive test-user__app
  run run_restore "${TEST_DIR}/a.tar.gz"
  grep -qx "default-branch test-user/app" "$CALLS"
}

@test "existing repo is skipped without force and left untouched" {
  backup_archive test-user__app
  local remote="${TEST_DIR}/server/test-user/app.git"
  make_source_repo "$remote"
  git -C "$remote" update-ref refs/heads/keep-me refs/heads/main
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  [[ "$output" == *"already exists"*"skipping"* ]]
  git -C "$remote" rev-parse --verify -q refs/heads/keep-me
  refute grep -q "^create" "$CALLS"
}

@test "force makes the remote match the backup, pruning extra branches" {
  backup_archive test-user__app
  local remote="${TEST_DIR}/server/test-user/app.git"
  make_source_repo "$remote"
  git -C "$remote" update-ref refs/heads/stale refs/heads/main
  FORCE=true
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  refute git -C "$remote" rev-parse --verify -q refs/heads/stale
  git -C "$remote" rev-parse --verify -q refs/heads/main
}

@test "RESTORE_OWNER sends every repo to the override owner" {
  backup_archive acme__tool test-user__app
  RESTORE_OWNER=new-org
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  grep -qx "create new-org/tool" "$CALLS"
  grep -qx "create new-org/app" "$CALLS"
}

@test "RESTORE_OWNER refuses to restore two repos onto the same target" {
  backup_archive acme__tool other__tool
  RESTORE_OWNER=new-org FORCE=true
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
  [[ "$output" == *"already restored from another repo"* ]]
  [ "$(grep -c '^create new-org/tool' "$CALLS")" -eq 1 ]
}

@test "archive dir names that are not valid GitHub names are rejected" {
  make_archive "${TEST_DIR}/a.tar.gz" 'test-user__bad;name' test-user__good
  push_mirror() { echo "push $1/$2" >>"$CALLS"; }
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a valid GitHub owner/repository name"* ]]
  grep -qx "push test-user/good" "$CALLS"
  refute grep -q "bad;name" "$CALLS"
}

@test "a failed existence check is never treated as 'safe to create'" {
  make_archive "${TEST_DIR}/a.tar.gz" test-user__app
  repo_exists_on_github() { return 2; }
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
  refute grep -q "^create" "$CALLS"
}

@test "push failure makes run_restore return non-zero" {
  make_archive "${TEST_DIR}/a.tar.gz" test-user__app
  push_mirror() { return 1; }
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Failed          : 1"* ]]
}

@test "local mode copies bare mirrors into RESTORE_ROOT and cleans its temp dir" {
  backup_archive acme__tool
  MODE=local
  run run_restore "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  git -C "${RESTORE_ROOT}/acme__tool.git" rev-parse --verify -q refs/tags/v1
  [ -z "$(find "$RESTORE_ROOT" -maxdepth 1 -name '.restore-*')" ]
  [ ! -s "$CALLS" ]
}
