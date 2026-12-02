#!/usr/bin/env bats
# lib/archive.sh — validate_archive(), checksums, extract_archive(), copy_mirror()

load helpers

setup()    { load_libs; }
teardown() { teardown_test_dir; }

# ── validate_archive ─────────────────────────────────────────────────────────

@test "validate_archive passes a clean archive" {
  make_archive "${TEST_DIR}/a.tar.gz" repo-a repo-b
  run validate_archive "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
}

@test "validate_archive rejects a path traversal entry" {
  local tmp="${TEST_DIR}/t"
  mkdir -p "${tmp}/a/b"
  echo x >"${tmp}/a/payload"
  # "b/../payload" is stored verbatim by both GNU tar and bsdtar
  tar -czf "${TEST_DIR}/a.tar.gz" -C "${tmp}/a" b/../payload 2>/dev/null \
    || skip "tar refused to create a .. entry"
  tar -tzf "${TEST_DIR}/a.tar.gz" | grep -q '\.\.' || skip "tar normalised the .. entry"
  run validate_archive "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unsafe paths"* ]]
}

@test "validate_archive rejects an absolute path entry" {
  local raw="${TEST_DIR}/abs.tar"
  echo x >"${TEST_DIR}/f"
  if tar --version 2>/dev/null | grep -q 'GNU tar'; then
    tar -cf "$raw" --absolute-names "${TEST_DIR}/f"
  else
    tar -cPf "$raw" "${TEST_DIR}/f"
  fi
  gzip -c "$raw" >"${TEST_DIR}/a.tar.gz"
  tar -tzf "${TEST_DIR}/a.tar.gz" | grep -q '^/' || skip "tar stripped the leading /"
  run validate_archive "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
}

@test "validate_archive rejects symlinks" {
  local tmp="${TEST_DIR}/s"
  mkdir -p "${tmp}/repo.git"
  ln -s /etc/passwd "${tmp}/repo.git/config"
  tar -czf "${TEST_DIR}/a.tar.gz" -C "$tmp" .
  run validate_archive "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
  [[ "$output" == *"links or special files"* ]]
}

@test "validate_archive rejects hard links" {
  local tmp="${TEST_DIR}/h"
  mkdir -p "${tmp}/repo.git"
  echo x >"${tmp}/repo.git/a"
  ln "${tmp}/repo.git/a" "${tmp}/repo.git/b"
  tar -czf "${TEST_DIR}/a.tar.gz" -C "$tmp" .
  run validate_archive "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
}

@test "validate_archive rejects FIFOs" {
  local tmp="${TEST_DIR}/p"
  mkdir -p "${tmp}/repo.git"
  mkfifo "${tmp}/repo.git/pipe"
  tar -czf "${TEST_DIR}/a.tar.gz" -C "$tmp" .
  run validate_archive "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
}

@test "validate_archive fails on a corrupt archive instead of passing it" {
  make_archive "${TEST_DIR}/good.tar.gz" repo
  head -c 40 "${TEST_DIR}/good.tar.gz" >"${TEST_DIR}/a.tar.gz"
  run validate_archive "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
}

# ── checksums ────────────────────────────────────────────────────────────────

@test "write_checksum stores the basename, not the absolute path" {
  make_archive "${TEST_DIR}/a.tar.gz" repo
  write_checksum "${TEST_DIR}/a.tar.gz"
  run cat "${TEST_DIR}/a.tar.gz.sha256"
  [[ "$output" =~ ^[0-9a-f]{64}\ \ a\.tar\.gz$ ]]
}

@test "verify_checksum passes when sha256 matches" {
  make_archive "${TEST_DIR}/a.tar.gz" repo
  write_checksum "${TEST_DIR}/a.tar.gz"
  run verify_checksum "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
}

@test "verify_checksum still passes after the archive is moved elsewhere" {
  make_archive "${TEST_DIR}/a.tar.gz" repo
  write_checksum "${TEST_DIR}/a.tar.gz"
  mkdir "${TEST_DIR}/offsite"
  mv "${TEST_DIR}/a.tar.gz" "${TEST_DIR}/a.tar.gz.sha256" "${TEST_DIR}/offsite/"
  run verify_checksum "${TEST_DIR}/offsite/a.tar.gz"
  [ "$status" -eq 0 ]
}

@test "verify_checksum accepts legacy checksum files with an absolute path" {
  make_archive "${TEST_DIR}/a.tar.gz" repo
  printf '%s  /old/host/path/a.tar.gz\n' "$(sha256_of "${TEST_DIR}/a.tar.gz")" \
    >"${TEST_DIR}/a.tar.gz.sha256"
  run verify_checksum "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
}

@test "verify_checksum fails when sha256 does not match" {
  make_archive "${TEST_DIR}/a.tar.gz" repo
  printf '%064d  a.tar.gz\n' 0 >"${TEST_DIR}/a.tar.gz.sha256"
  run verify_checksum "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
  [[ "$output" == *"mismatch"* ]]
}

@test "verify_checksum fails on a malformed checksum file" {
  make_archive "${TEST_DIR}/a.tar.gz" repo
  echo "garbage" >"${TEST_DIR}/a.tar.gz.sha256"
  run verify_checksum "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
}

@test "verify_checksum warns but passes when no .sha256 file exists" {
  make_archive "${TEST_DIR}/a.tar.gz" repo
  run verify_checksum "${TEST_DIR}/a.tar.gz"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No checksum file"* ]]
}

@test "verify_checksum fails without a .sha256 file when REQUIRE_CHECKSUM=true" {
  make_archive "${TEST_DIR}/a.tar.gz" repo
  REQUIRE_CHECKSUM=true run verify_checksum "${TEST_DIR}/a.tar.gz"
  [ "$status" -ne 0 ]
}

# ── extract / copy ───────────────────────────────────────────────────────────

@test "extract_archive refuses a tampered archive and writes nothing" {
  make_archive "${TEST_DIR}/a.tar.gz" repo
  printf '%064d  a.tar.gz\n' 0 >"${TEST_DIR}/a.tar.gz.sha256"
  mkdir "${TEST_DIR}/out"
  run extract_archive "${TEST_DIR}/a.tar.gz" "${TEST_DIR}/out"
  [ "$status" -ne 0 ]
  [ -z "$(ls -A "${TEST_DIR}/out")" ]
}

@test "copy_mirror replaces an existing destination" {
  git init --bare --quiet "${TEST_DIR}/src.git"
  mkdir -p "${TEST_DIR}/dest.git"
  echo stale >"${TEST_DIR}/dest.git/stale-file"
  copy_mirror "${TEST_DIR}/src.git" "${TEST_DIR}/dest.git"
  [ -f "${TEST_DIR}/dest.git/HEAD" ]
  [ ! -e "${TEST_DIR}/dest.git/stale-file" ]
  [ -z "$(find "$TEST_DIR" -maxdepth 1 -name '.mirror-tmp-*')" ]
}
