#!/usr/bin/env bats
# lib/archive.sh — list_archive_repos()

load helpers

setup()    { load_libs; }
teardown() { teardown_test_dir; }

@test "list_archive_repos returns all repo names from a valid archive" {
  make_archive "${TEST_DIR}/a.tar.gz" alpha beta gamma
  run list_archive_repos "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  [ "$output" = $'alpha\nbeta\ngamma' ]
}

@test "list_archive_repos strips the .git suffix and keeps owner prefixes" {
  make_archive "${TEST_DIR}/a.tar.gz" acme__tool
  run list_archive_repos "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  [ "$output" = "acme__tool" ]
}

@test "list_archive_repos output is sorted" {
  make_archive "${TEST_DIR}/a.tar.gz" zebra apple mango
  run list_archive_repos "${TEST_DIR}/a.tar.gz"
  [ "$output" = $'apple\nmango\nzebra' ]
}

@test "list_archive_repos finds repos inside one wrapper directory" {
  local tmp="${TEST_DIR}/wrap"
  mkdir -p "${tmp}/backup"
  git init --bare --quiet "${tmp}/backup/inner.git"
  tar -czf "${TEST_DIR}/a.tar.gz" -C "$tmp" backup
  run list_archive_repos "${TEST_DIR}/a.tar.gz"
  [ "$output" = "inner" ]
}

@test "list_archive_repos returns nothing for an empty archive" {
  mkdir "${TEST_DIR}/empty"
  tar -czf "${TEST_DIR}/a.tar.gz" -C "${TEST_DIR}/empty" .
  run list_archive_repos "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "list_archive_repos fails on an unreadable archive" {
  echo "not an archive" >"${TEST_DIR}/bad.tar.gz"
  run list_archive_repos "${TEST_DIR}/bad.tar.gz"
  [ "$status" -ne 0 ]
}
