#!/usr/bin/env bats
# Non-interactive flags of github-restore.sh.

load helpers

setup() {
  setup_test_dir
  ARCHIVE="${TEST_DIR}/a.tar.gz"
  local stage="${TEST_DIR}/stage"
  make_source_repo "${stage}/test-user__app.git"
  make_source_repo "${stage}/acme__tool.git"
  tar -czf "$ARCHIVE" -C "$stage" .
  rm -rf "$stage"
  source "${LIB_DIR}/ui.sh"; source "${LIB_DIR}/archive.sh"
  write_checksum "$ARCHIVE"
}
teardown() { teardown_test_dir; }

restore() { run "${REPO_ROOT}/github-restore.sh" "$@" </dev/null; }

@test "--help exits 0" {
  restore --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"--archive"* ]]
}

@test "--version prints the version" {
  restore --version
  [[ "$output" =~ ^github-restore\ [0-9]+\.[0-9]+\.[0-9]+$ ]]
}

@test "without a terminal or --yes, the wizard refuses to start" {
  restore
  [ "$status" -eq 2 ]
  [[ "$output" == *"interactive terminal"* ]]
}

@test "--yes without --archive is a usage error" {
  restore --yes
  [ "$status" -eq 2 ]
}

@test "invalid --mode is a usage error" {
  restore --yes -a "$ARCHIVE" --mode sideways
  [ "$status" -eq 2 ]
}

@test "--list prints repos in the archive" {
  restore --list -a "$ARCHIVE"
  [ "$status" -eq 0 ]
  [ "$output" = $'acme__tool\ntest-user__app' ]
}

@test "--verify passes a good archive and fails a tampered one" {
  restore --verify -a "$ARCHIVE"
  [ "$status" -eq 0 ]
  echo junk >>"$ARCHIVE"
  restore --verify -a "$ARCHIVE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"mismatch"* ]]
}

@test "--yes --mode local restores selected repos to RESTORE_ROOT" {
  restore --yes -a "$ARCHIVE" --mode local --repo tool
  [ "$status" -eq 0 ]
  git -C "${RESTORE_ROOT}/acme__tool.git" rev-parse --verify -q refs/heads/main
  [ ! -e "${RESTORE_ROOT}/test-user__app.git" ]
  [ "$(mode_of "${RESTORE_ROOT}/acme__tool.git")" = "700" ]
}

@test "--yes push mode without a token fails before any work" {
  GITHUB_TOKEN="" restore --yes -a "$ARCHIVE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"GITHUB_TOKEN is not set"* ]]
}

@test "--yes --dry-run push mode needs no token and makes no changes" {
  GITHUB_TOKEN="" restore --yes --dry-run -a "$ARCHIVE"
  [ "$status" -eq 0 ]
  [[ "$output" == *"would push acme__tool → acme/tool"* ]]
  [ -z "$(find "$RESTORE_ROOT" -name '*.git')" ]
}
