#!/usr/bin/env bash
# lib/archive.sh — checksums, archive validation, extraction, and copy helpers
#
# Works with GNU tar (Linux) and bsdtar (macOS, *BSD).

# ── Checksums ────────────────────────────────────────────────────────────────
# sha256_of <file> — prints the lowercase hex digest, or returns 1 if no
# sha256 tool is installed.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    return 1
  fi
}

# write_checksum <archive> — writes <archive>.sha256 in the standard
# "<hash>  <basename>" format. Storing the basename (not the absolute path)
# keeps the file valid after the archive is copied to another host or
# directory; `sha256sum -c` works from the archive's own directory.
write_checksum() {
  local archive="$1" hash
  hash=$(sha256_of "$archive") || return 1
  printf '%s  %s\n' "$hash" "$(basename "$archive")" >"${archive}.sha256"
}

# verify_checksum <archive>
# Compares the archive's digest with the first field of <archive>.sha256,
# ignoring the stored file name (older releases stored an absolute path).
# A missing checksum file only warns, unless REQUIRE_CHECKSUM=true.
verify_checksum() {
  local archive="$1" checksum_file="${1}.sha256" expected actual

  if [[ ! -f "$checksum_file" ]]; then
    if [[ "${REQUIRE_CHECKSUM:-false}" == true ]]; then
      err "No checksum file found (${checksum_file}) and REQUIRE_CHECKSUM=true"
      return 1
    fi
    warn "No checksum file found — skipping integrity check"
    return 0
  fi

  info "Verifying checksum ..."
  expected=$(awk 'NR == 1 { print tolower($1) }' "$checksum_file")
  if [[ ! "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    err "Checksum file is malformed: ${checksum_file}"
    return 1
  fi

  if ! actual=$(sha256_of "$archive"); then
    if [[ "${REQUIRE_CHECKSUM:-false}" == true ]]; then
      err "No sha256sum/shasum available and REQUIRE_CHECKSUM=true"
      return 1
    fi
    warn "No sha256sum/shasum found — skipping checksum verification"
    return 0
  fi

  if [[ "$actual" == "$expected" ]]; then
    success "Checksum OK"
  else
    err "Checksum mismatch — archive is corrupted or has been modified"
    return 1
  fi
}

# ── Content validation ───────────────────────────────────────────────────────
# A backup archive only ever contains plain directories and regular files
# (git mirrors have no symlinks, hard links, or device nodes). Anything else
# indicates corruption or a crafted archive, so it is rejected before a single
# byte is extracted.
validate_archive() {
  local archive="$1" names verbose bad

  info "Validating archive safety ..."

  if ! names=$(tar -tzf "$archive" 2>>"$LOG_FILE"); then
    err "Cannot read archive (corrupt, truncated, or not a .tar.gz): ${archive}"
    return 1
  fi

  # Absolute paths and any ".." component could write outside the target dir
  bad=$(grep -E '(^|/)\.\.(/|$)|^/' <<<"$names" || true)
  if [[ -n "$bad" ]]; then
    err "Unsafe paths detected in archive:"
    while IFS= read -r p; do err "  ${p}"; done <<<"$bad"
    return 1
  fi

  if ! verbose=$(tar -tvzf "$archive" 2>>"$LOG_FILE"); then
    err "Cannot read archive listing: ${archive}"
    return 1
  fi

  # First character of a long listing is the entry type: '-' file, 'd' dir.
  # Reject everything else: l (symlink), h (hard link), c/b (devices), p (fifo)
  bad=$(awk 'NF && substr($0, 1, 1) !~ /[-d]/' <<<"$verbose" || true)
  if [[ -n "$bad" ]]; then
    err "Archive contains links or special files (never present in git mirror archives):"
    while IFS= read -r p; do err "  ${p}"; done <<<"$bad"
    return 1
  fi

  success "Archive passed safety validation"
}

# ── Safe extraction ──────────────────────────────────────────────────────────
# Integrity and safety checks always run first. Ownership and permission bits
# from the archive are ignored; the current umask applies instead.
extract_archive() {
  local archive="$1" dest="$2"

  verify_checksum "$archive"  || die "Aborting: checksum verification failed"
  validate_archive "$archive" || die "Aborting: archive failed safety check"

  info "Extracting archive to ${dest} ..."
  tar -xzf "$archive" -C "$dest" --no-same-owner --no-same-permissions 2>>"$LOG_FILE" \
    || die "Extraction failed — see ${LOG_FILE}"
  success "Extraction complete"
}

# ── List bare repo names inside an archive ───────────────────────────────────
# Prints one name per line (without .git), sorted. Matches "x.git/" and
# "./x.git/" entries, or the same one directory level down.
list_archive_repos() {
  local archive="$1" listing line name

  listing=$(tar -tzf "$archive" 2>>"$LOG_FILE") || return 1
  while IFS= read -r line; do
    line="${line%/}"
    name="${line##*/}"
    name="${name%.git}"
    [[ -n "$name" ]] && printf '%s\n' "$name"
  done < <(grep -E '^(\./)?([^/]+/)?[^/]+\.git/?$' <<<"$listing" | sed 's|/$||' | sort -u)
  return 0
}

# ── Atomic local mirror copy ─────────────────────────────────────────────────
# Copies src to a sibling temp dir, then swaps it into place, so an
# interrupted copy can never leave a half-written mirror at dest. A leftover
# .mirror-tmp-* dir from an interrupted run is safe to delete.
copy_mirror() {
  local src="$1" dest="$2" parent tmp old
  parent=$(dirname "$dest")
  mkdir -p "$parent"
  tmp=$(mktemp -d "${parent}/.mirror-tmp-XXXXXX")

  if ! cp -Rp "${src}/." "${tmp}/" 2>>"$LOG_FILE"; then
    rm -rf "$tmp"
    err "Copy failed: ${src} → ${dest}"
    return 1
  fi

  if [[ -e "$dest" ]]; then
    old="${dest}.old.$$"
    mv "$dest" "$old"
    mv "$tmp" "$dest"
    rm -rf "$old"
  else
    mv "$tmp" "$dest"
  fi
}
