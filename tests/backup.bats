#!/usr/bin/env bats
# End-to-end tests for github-backup.sh against a fake GitHub API
# (tests/fixtures/bin/curl) and file:// "server" repos. No network access.

load helpers

setup() {
  setup_test_dir
  use_fake_api
  unset RETENTION_DAYS PARALLEL_JOBS ALLOW_PARTIAL_BACKUP GITHUB_AFFILIATION
  make_source_repo "${TEST_DIR}/server/test-user/app.git"
  make_source_repo "${TEST_DIR}/server/acme/tool.git"
  REPOS_PAGE1='GET user/repos?affiliation=owner&per_page=100&page=1'
}
teardown() { teardown_test_dir; }

backup() { run "${REPO_ROOT}/github-backup.sh" "$@"; }
archive_path() { find "$BACKUP_ROOT" -maxdepth 1 -name 'github-backup-test-user-*.tar.gz' | head -1; }

ok_listing() {
  api_respond GET "${REPOS_PAGE1#GET }" 200 \
    '[{"full_name":"test-user/app"},{"full_name":"acme/tool"}]'
}

@test "--help prints usage and exits 0" {
  backup --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"Usage:"*"GITHUB_TOKEN"* ]]
}

@test "unknown option exits 2" {
  backup --bogus
  [ "$status" -eq 2 ]
}

@test "missing GITHUB_USER fails before touching the filesystem" {
  rm -rf "$BACKUP_ROOT"
  GITHUB_USER="" backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"GITHUB_USER is not set"* ]]
  [ ! -e "$BACKUP_ROOT" ]
}

@test "malformed token is rejected (prevents git config injection)" {
  GITHUB_TOKEN=$'ghp_aaaaaaaaaaaaaaaaaaaa\n[core]' backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"unexpected format"* ]]
}

@test "invalid PARALLEL_JOBS, RETENTION_DAYS and GITHUB_AFFILIATION are rejected" {
  PARALLEL_JOBS=0 backup;              [ "$status" -eq 1 ]
  RETENTION_DAYS=-1 backup;            [ "$status" -eq 1 ]
  GITHUB_AFFILIATION='owner&x=1' backup; [ "$status" -eq 1 ]
}

@test "plain http:// API URL is refused" {
  GITHUB_API_URL=http://api.example.test backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"https://"* ]]
}

@test "full backup: archive with every repo, all refs, owner-only permissions" {
  ok_listing
  backup
  [ "$status" -eq 0 ]
  local archive; archive=$(archive_path)
  [ -f "$archive" ]
  [ "$(mode_of "$archive")" = "600" ]
  [ "$(mode_of "${archive}.sha256")" = "600" ]

  source "${LIB_DIR}/ui.sh"; source "${LIB_DIR}/archive.sh"
  verify_checksum "$archive"
  [ "$(list_archive_repos "$archive" | tr '\n' ' ')" = "acme__tool test-user__app " ]

  mkdir "${TEST_DIR}/x"; tar -xzf "$archive" -C "${TEST_DIR}/x"
  git -C "${TEST_DIR}/x/test-user__app.git" rev-parse --verify -q refs/tags/v1
  git -C "${TEST_DIR}/x/acme__tool.git" rev-parse --verify -q refs/heads/feature
  # Work dir and bookkeeping files are cleaned up
  [ -z "$(find "$BACKUP_ROOT" -maxdepth 1 -name '.work-*')" ]
  [ ! -e "${TEST_DIR}/x/.repos" ]
}

@test "clone results are logged per repo" {
  ok_listing
  backup
  [ "$status" -eq 0 ]
  grep -q "✓ test-user/app" "$BACKUP_ROOT/backup.log"
  grep -q "✓ acme/tool" "$BACKUP_ROOT/backup.log"
}

@test "token never appears in argv, logs, or the archive" {
  ok_listing
  backup
  [ "$status" -eq 0 ]
  refute grep -q "argv-leak" "${FAKE_API_DIR}/requests.log"
  grep -q "auth=ok" "${FAKE_API_DIR}/requests.log"
  refute grep -rq "$TEST_TOKEN" "$BACKUP_ROOT/backup.log"
  mkdir "${TEST_DIR}/x"; tar -xzf "$(archive_path)" -C "${TEST_DIR}/x"
  refute grep -rq "$TEST_TOKEN" "${TEST_DIR}/x"
}

@test "HTTP 401 fails clearly and writes no archive" {
  api_respond GET "${REPOS_PAGE1#GET }" 401 '{"message":"Bad credentials"}'
  backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"authentication failed"* ]]
  [ -z "$(archive_path)" ]
}

@test "403 without rate-limit headers fails fast (permission problem)" {
  api_respond GET "${REPOS_PAGE1#GET }" 403 '{"message":"Resource not accessible"}'
  backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"Resource not accessible"* ]]
}

@test "a failing second page aborts the backup instead of archiving a partial list" {
  local page1='[' i
  for i in $(seq 1 100); do page1+="{\"full_name\":\"test-user/r${i}\"},"; done
  page1="${page1%,}]"
  api_respond GET "user/repos?affiliation=owner&per_page=100&page=1" 200 "$page1"
  api_respond GET "user/repos?affiliation=owner&per_page=100&page=2" 422 '{"message":"boom"}'
  backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not list repositories"* ]]
  [ -z "$(archive_path)" ]
}

@test "unexpected repository names from the API are refused" {
  api_respond GET "${REPOS_PAGE1#GET }" 200 '[{"full_name":"test-user/../../etc"}]'
  backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"unexpected repository name"* ]]
}

@test "a failed clone fails the run unless ALLOW_PARTIAL_BACKUP=true" {
  api_respond GET "${REPOS_PAGE1#GET }" 200 \
    '[{"full_name":"test-user/app"},{"full_name":"test-user/missing"}]'
  backup
  [ "$status" -eq 1 ]
  [[ "$output" == *"1/2 repos failed"* ]]
  [ -z "$(archive_path)" ]

  ALLOW_PARTIAL_BACKUP=true backup
  [ "$status" -eq 0 ]
  [ -n "$(archive_path)" ]
}

@test "--list prints repositories and writes no archive" {
  ok_listing
  backup --list
  [ "$status" -eq 0 ]
  [[ "$output" == *"test-user/app"*"acme/tool"* ]]
  [ -z "$(archive_path)" ]
}

@test "retention prunes old archives but keeps recent ones" {
  ok_listing
  local old="${BACKUP_ROOT}/github-backup-test-user-2020-01-01T000000.tar.gz"
  local unrelated="${BACKUP_ROOT}/notes.tar.gz"
  touch "$old" "${old}.sha256" "$unrelated"
  touch -t 202001010000 "$old" "${old}.sha256" "$unrelated"
  RETENTION_DAYS=30 backup
  [ "$status" -eq 0 ]
  [ ! -e "$old" ]
  [ ! -e "${old}.sha256" ]
  [ -e "$unrelated" ]
  [ -n "$(archive_path)" ]
}

@test "RETENTION_DAYS=0 disables pruning" {
  ok_listing
  local old="${BACKUP_ROOT}/github-backup-test-user-2020-01-01T000000.tar.gz"
  touch "$old"; touch -t 202001010000 "$old"
  RETENTION_DAYS=0 backup
  [ "$status" -eq 0 ]
  [ -e "$old" ]
}
