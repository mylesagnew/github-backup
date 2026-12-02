#!/usr/bin/env bash
# github-backup.sh — mirror every GitHub repository a token can see into a
# timestamped, checksummed archive.
# https://github.com/mylesagnew/github-backup
set -euo pipefail

# Archives hold the full history of private repositories: everything this
# script creates (archives, checksums, logs, temp files) is owner-only.
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/lib"
[[ -d "$LIB_DIR" ]] || { echo "ERROR: lib/ directory not found at ${LIB_DIR}" >&2; exit 1; }

# shellcheck source=lib/ui.sh
source "${LIB_DIR}/ui.sh"
# shellcheck source=lib/github_api.sh
source "${LIB_DIR}/github_api.sh"
# shellcheck source=lib/archive.sh
source "${LIB_DIR}/archive.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--list] [--help] [--version]

Mirror every repository the token can see (all branches, tags, and refs)
into BACKUP_ROOT/github-backup-<user>-<timestamp>.tar.gz plus a .sha256 file.

Options:
  --list        List the repositories that would be backed up, then exit.
                Useful for checking a token's scope before the first run.
  -h, --help    Show this help.
  -V, --version Show the version.

Configuration (environment variables):
  GITHUB_USER           GitHub login the archive is named after   (required)
  GITHUB_TOKEN          Personal access token                     (required)
  BACKUP_ROOT           Archive directory        (default: ~/github-backups)
  GITHUB_AFFILIATION    owner | collaborator | organization_member, comma-
                        separated                         (default: owner)
  RETENTION_DAYS        Prune archives older than N days; 0 = keep all
                                                          (default: 90)
  PARALLEL_JOBS         Concurrent clones                 (default: 4)
  ALLOW_PARTIAL_BACKUP  true = archive even if some clones fail (default: false)
  GITHUB_API_URL        API base URL      (default: https://api.github.com)
  GITHUB_SERVER_URL     Git base URL      (default: https://github.com)

Exit status: 0 success, 1 failure, 2 usage error.
EOF
}

LIST_ONLY=false
while (( $# > 0 )); do
  case "$1" in
    --list)       LIST_ONLY=true ;;
    -h|--help)    usage; exit 0 ;;
    -V|--version) echo "github-backup ${GHB_VERSION}"; exit 0 ;;
    *)            echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# ── Configuration (overridable via env) ──────────────────────────────────────
GITHUB_USER="${GITHUB_USER:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/github-backups}"
GITHUB_AFFILIATION="${GITHUB_AFFILIATION:-owner}"
RETENTION_DAYS="${RETENTION_DAYS:-90}"
PARALLEL_JOBS="${PARALLEL_JOBS:-4}"
ALLOW_PARTIAL_BACKUP="${ALLOW_PARTIAL_BACKUP:-false}"

# ── Preflight: validate everything before touching the filesystem ────────────
[[ -n "$GITHUB_USER" ]]  || die "GITHUB_USER is not set"
[[ -n "$GITHUB_TOKEN" ]] || die "GITHUB_TOKEN is not set"
valid_owner "$GITHUB_USER" \
  || die "Invalid GITHUB_USER '${GITHUB_USER}' — expected a GitHub login"
valid_token "$GITHUB_TOKEN" \
  || die "GITHUB_TOKEN has an unexpected format (expected 20+ letters, digits, or underscores)"
[[ "$GITHUB_AFFILIATION" =~ ^(owner|collaborator|organization_member)(,(owner|collaborator|organization_member))*$ ]] \
  || die "GITHUB_AFFILIATION must be a comma-separated list of owner, collaborator, organization_member"
[[ "$PARALLEL_JOBS" =~ ^[1-9][0-9]{0,2}$ ]] \
  || die "PARALLEL_JOBS must be an integer from 1 to 999 (got: '${PARALLEL_JOBS}')"
[[ "$RETENTION_DAYS" =~ ^[0-9]{1,5}$ ]] \
  || die "RETENTION_DAYS must be a non-negative integer (got: '${RETENTION_DAYS}')"
[[ "$ALLOW_PARTIAL_BACKUP" == true || "$ALLOW_PARTIAL_BACKUP" == false ]] \
  || die "ALLOW_PARTIAL_BACKUP must be 'true' or 'false'"
check_github_urls

for cmd in git curl jq tar base64; do
  command -v "$cmd" >/dev/null 2>&1 || die "'${cmd}' is required but not installed"
done

# ── Filesystem setup ─────────────────────────────────────────────────────────
if [[ ! -d "$BACKUP_ROOT" ]]; then
  mkdir -p "$BACKUP_ROOT"
  chmod 700 "$BACKUP_ROOT"
fi
[[ -w "$BACKUP_ROOT" ]] || die "BACKUP_ROOT is not writable: ${BACKUP_ROOT}"
LOG_FILE="${BACKUP_ROOT}/backup.log"
touch "$LOG_FILE"

# Work dir lives next to the archives, not in /tmp: on many systems /tmp is a
# small RAM-backed tmpfs, and mirrors of large repos would exhaust it.
WORK_DIR="$(mktemp -d "${BACKUP_ROOT}/.work-XXXXXX")"
ARCHIVE_TMP=""
cleanup() {
  cleanup_github_auth
  rm -rf "$WORK_DIR"
  [[ -n "$ARCHIVE_TMP" ]] && rm -f "$ARCHIVE_TMP"
  return 0
}
trap cleanup EXIT
trap 'exit 130' INT TERM

setup_github_auth

# ── Enumerate repositories ───────────────────────────────────────────────────
# Writes one "owner/repo" per line to $1. Runs in the current shell (not a
# pipe or process substitution) so a failed page aborts the backup instead of
# silently producing a partial repository list.
fetch_repos() {
  local out="$1" page=1 per_page=100 response count
  : >"$out"
  while true; do
    response=$(github_get \
      "${GITHUB_API_URL}/user/repos?affiliation=${GITHUB_AFFILIATION}&per_page=${per_page}&page=${page}") \
      || return 1
    jq -r '.[].full_name' <<<"$response" >>"$out" || return 1
    count=$(jq 'length' <<<"$response") || return 1
    (( count < per_page )) && break
    page=$(( page + 1 ))
  done
  return 0
}

REPO_LIST="${WORK_DIR}/.repos"
fetch_repos "$REPO_LIST" || die "Could not list repositories — see errors above"

# Validate every name before it is used in a URL or a path
REPOS=()
while IFS= read -r full_name; do
  [[ -z "$full_name" ]] && continue
  owner="${full_name%%/*}" repo="${full_name#*/}"
  if [[ "$full_name" != */* ]] || ! valid_owner "$owner" || ! valid_repo_name "$repo"; then
    die "GitHub API returned an unexpected repository name: '${full_name}'"
  fi
  REPOS+=("$full_name")
done <"$REPO_LIST"

TOTAL=${#REPOS[@]}
(( TOTAL > 0 )) || die "No repositories found (check the token's access and GITHUB_AFFILIATION)"

if $LIST_ONLY; then
  printf '%s\n' "${REPOS[@]}"
  echo "${TOTAL} repositories (affiliation: ${GITHUB_AFFILIATION})" >&2
  exit 0
fi

TIMESTAMP=$(date +%Y-%m-%dT%H%M%S)
ARCHIVE_NAME="github-backup-${GITHUB_USER}-${TIMESTAMP}.tar.gz"
ARCHIVE_PATH="${BACKUP_ROOT}/${ARCHIVE_NAME}"

log "──────────────────────────────────────────────────"
log "github-backup ${GHB_VERSION} — starting backup for ${GITHUB_USER}"
log "Archive : ${ARCHIVE_PATH}"
log "Repos   : ${TOTAL} (affiliation: ${GITHUB_AFFILIATION})"
log "Workers : ${PARALLEL_JOBS}"

# ── Clone each repo as a bare mirror (parallel) ──────────────────────────────
# Runs in xargs child shells, so it and log() are exported. Credentials come
# from GIT_CONFIG_GLOBAL (exported by setup_github_auth), never from argv.
# Dir name: owner/repo → owner__repo.git (slash is not filesystem-safe).
clone_repo() {
  local full_name="$1" safe_name
  safe_name="${full_name//\//__}"
  if git clone --mirror --quiet "${GITHUB_SERVER_URL}/${full_name}.git" \
       "${WORK_DIR}/${safe_name}.git" 2>>"$LOG_FILE"; then
    log "  ✓ ${full_name}"
  else
    log "  ✗ ${full_name} — clone failed (details in ${LOG_FILE})"
    touch "${WORK_DIR}/.fail.${safe_name}"
  fi
}
export -f clone_repo log _ts
export WORK_DIR LOG_FILE GITHUB_SERVER_URL

# shellcheck disable=SC2016  # $1 is expanded by the child bash, not here
printf '%s\n' "${REPOS[@]}" \
  | xargs -P "$PARALLEL_JOBS" -I{} bash -c 'clone_repo "$1"' _ {}

FAIL_NAMES=()
while IFS= read -r -d '' flag; do
  FAIL_NAMES+=("${flag##*/.fail.}")
done < <(find "$WORK_DIR" -maxdepth 1 -name '.fail.*' -print0)
FAILED=${#FAIL_NAMES[@]}

log "Clone phase complete — failed: ${FAILED}/${TOTAL}"
(( FAILED > 0 )) && log "  Failed: ${FAIL_NAMES[*]}"

if (( FAILED > 0 )) && [[ "$ALLOW_PARTIAL_BACKUP" != true ]]; then
  die "${FAILED}/${TOTAL} repos failed to clone; no archive written. Set ALLOW_PARTIAL_BACKUP=true to archive the partial result anyway."
fi

# ── Create archive ───────────────────────────────────────────────────────────
# Written under a temporary name and renamed when complete, so a crash or full
# disk can never leave a truncated archive that looks like a valid backup.
rm -f "$WORK_DIR"/.fail.* "$REPO_LIST"   # bookkeeping files stay out of the archive
ARCHIVE_TMP="${ARCHIVE_PATH}.partial"
log "Creating archive ${ARCHIVE_NAME} ..."
tar -czf "$ARCHIVE_TMP" -C "$WORK_DIR" . \
  || die "Failed to create archive (disk full?)"
mv "$ARCHIVE_TMP" "$ARCHIVE_PATH"
ARCHIVE_TMP=""
ARCHIVE_SIZE=$(du -sh "$ARCHIVE_PATH" | cut -f1)
log "Archive created: ${ARCHIVE_PATH} (${ARCHIVE_SIZE})"

if write_checksum "$ARCHIVE_PATH"; then
  log "Checksum written: ${ARCHIVE_PATH}.sha256"
else
  warn "No sha256sum/shasum found — archive has no checksum file"
fi

# ── Prune old archives ───────────────────────────────────────────────────────
# Only runs after a successful backup, so a broken run can never delete the
# last good archives. RETENTION_DAYS=0 disables pruning.
if (( RETENTION_DAYS > 0 )); then
  log "Pruning archives older than ${RETENTION_DAYS} days ..."
  find "$BACKUP_ROOT" -maxdepth 1 -type f \
    \( -name 'github-backup-*.tar.gz' -o -name 'github-backup-*.tar.gz.sha256' \) \
    ! -name "${ARCHIVE_NAME}*" -mtime "+${RETENTION_DAYS}" -print 2>>"$LOG_FILE" \
    | while IFS= read -r f; do rm -f "$f" && log "  Deleted: ${f##*/}"; done
fi

log "Backup complete — repos: ${TOTAL}, failed: ${FAILED}, size: ${ARCHIVE_SIZE}"
