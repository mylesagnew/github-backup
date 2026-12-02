#!/usr/bin/env bash
# github-restore.sh — restore github-backup archives to GitHub or to disk,
# through an interactive wizard or non-interactively with flags.
# https://github.com/mylesagnew/github-backup
set -euo pipefail

# Restored mirrors and logs contain private source code: owner-only.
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
# shellcheck source=lib/restore_engine.sh
source "${LIB_DIR}/restore_engine.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

With no options, starts the interactive restore wizard.

Non-interactive:
  -a, --archive PATH   Archive to restore from
  -m, --mode MODE      push | local | both                (default: push)
  -r, --repo NAME      Restore only NAME; repeat for more  (default: all)
  -o, --owner OWNER    Restore every repo into OWNER instead of its
                       original owner (user or org)
  -f, --force          Overwrite repos that already exist on GitHub.
                       DESTRUCTIVE: remote branches/tags not in the backup
                       are deleted
  -n, --dry-run        Show what would happen; no GitHub or local writes
  -y, --yes            Run without the wizard (requires --archive)
      --list           List repositories in the archive and exit
      --verify         Verify checksum and archive safety, then exit
  -h, --help           Show this help
  -V, --version        Show the version

Environment: GITHUB_USER, GITHUB_TOKEN (push/both modes), BACKUP_ROOT,
RESTORE_ROOT, REQUIRE_CHECKSUM=true, GITHUB_API_URL, GITHUB_SERVER_URL.

Exit status: 0 success, 1 failure, 2 usage error.
EOF
}

usage_error() { echo "ERROR: $*" >&2; echo "Run with --help for usage." >&2; exit 2; }

# ── Configuration and runtime state ──────────────────────────────────────────
GITHUB_USER="${GITHUB_USER:-}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
BACKUP_ROOT="${BACKUP_ROOT:-$HOME/github-backups}"
RESTORE_ROOT="${RESTORE_ROOT:-$HOME/github-restores}"
RESTORE_OWNER="${RESTORE_OWNER:-}"
MODE="push"
FORCE=false
DRY_RUN=false
ARCHIVE=""
FILTER_REPOS=()
ACTION=""          # "" = wizard, run, list, verify

# ── Argument parsing ─────────────────────────────────────────────────────────
need_arg() { [[ $# -ge 2 && -n "$2" ]] || usage_error "$1 needs a value"; }
while (( $# > 0 )); do
  case "$1" in
    -a|--archive) need_arg "$@"; ARCHIVE="$2"; shift ;;
    -m|--mode)    need_arg "$@"; MODE="$2"; shift ;;
    -r|--repo)    need_arg "$@"; FILTER_REPOS+=("$2"); shift ;;
    -o|--owner)   need_arg "$@"; RESTORE_OWNER="$2"; shift ;;
    -f|--force)   FORCE=true ;;
    -n|--dry-run) DRY_RUN=true ;;
    -y|--yes)     ACTION="${ACTION:-run}" ;;
    --list)       ACTION="list" ;;
    --verify)     ACTION="verify" ;;
    -h|--help)    usage; exit 0 ;;
    -V|--version) echo "github-restore ${GHB_VERSION}"; exit 0 ;;
    *)            usage_error "Unknown option: $1" ;;
  esac
  shift
done

case "$MODE" in push|local|both) ;; *) usage_error "--mode must be push, local, or both" ;; esac
[[ -z "$RESTORE_OWNER" ]] || valid_owner "$RESTORE_OWNER" \
  || usage_error "Invalid --owner '${RESTORE_OWNER}'"
if [[ -n "$ACTION" ]]; then
  [[ -n "$ARCHIVE" ]] || usage_error "--archive is required with --yes, --list, or --verify"
  [[ -f "$ARCHIVE" ]] || usage_error "Archive not found: ${ARCHIVE}"
elif [[ ! -t 0 ]]; then
  usage_error "The wizard needs an interactive terminal; use --yes with --archive for scripted restores"
fi

for cmd in git tar jq; do
  command -v "$cmd" >/dev/null 2>&1 || die "'$cmd' is required but not installed"
done
mkdir -p "$RESTORE_ROOT"
LOG_FILE="${RESTORE_ROOT}/restore-$(date +%Y%m%d-%H%M%S).log"
touch "$LOG_FILE"

# One EXIT trap for everything: temp credentials and any partial extraction.
on_exit() {
  cleanup_github_auth
  [[ -n "$RESTORE_WORK_DIR" ]] && rm -rf "$RESTORE_WORK_DIR"
  return 0
}
trap on_exit EXIT
trap 'exit 130' INT TERM

# ── Shared: validate settings, set up credentials, run ───────────────────────
start_restore() {
  [[ -f "$ARCHIVE" ]] || die "Archive not found: ${ARCHIVE}"

  if [[ "$MODE" != local ]]; then
    [[ -n "$GITHUB_USER" ]] || die "GITHUB_USER is not set"
    valid_owner "$GITHUB_USER" || die "Invalid GITHUB_USER '${GITHUB_USER}'"
    if ! $DRY_RUN; then
      [[ -n "$GITHUB_TOKEN" ]] || die "GITHUB_TOKEN is not set (needed for mode '${MODE}')"
      command -v curl >/dev/null 2>&1 || die "'curl' is required for mode '${MODE}'"
      setup_github_auth
    fi
  fi

  local rc=0
  run_restore "$ARCHIVE" || rc=$?
  cleanup_github_auth
  return "$rc"
}

# ═════════════════════════════════════════════════════════════════════════════
# NON-INTERACTIVE ACTIONS
# ═════════════════════════════════════════════════════════════════════════════
case "$ACTION" in
  list)
    list_archive_repos "$ARCHIVE" || die "Cannot read archive: ${ARCHIVE}"
    exit 0 ;;
  verify)
    verify_checksum "$ARCHIVE" || exit 1
    validate_archive "$ARCHIVE" || exit 1
    exit 0 ;;
  run)
    start_restore
    exit $? ;;
esac

# ═════════════════════════════════════════════════════════════════════════════
# INTERACTIVE WIZARD
# ═════════════════════════════════════════════════════════════════════════════
show_settings() {
  local archive_label user_label token_label mode_label repos_label owner_label

  if [[ -n "$ARCHIVE" ]]; then archive_label="$(basename "$ARCHIVE")"; else archive_label="${DIM}(not selected)${RESET}"; fi
  if [[ -n "$GITHUB_USER" ]]; then user_label="$GITHUB_USER"; else user_label="${DIM}(not set)${RESET}"; fi
  if [[ -n "$GITHUB_TOKEN" ]]; then token_label="${GREEN}set${RESET}"; else token_label="${DIM}not set${RESET}"; fi
  if [[ -n "$RESTORE_OWNER" ]]; then owner_label="$RESTORE_OWNER"; else owner_label="original owners"; fi

  case "$MODE" in
    push)  mode_label="Push to GitHub only" ;;
    local) mode_label="Extract locally only" ;;
    both)  mode_label="Push to GitHub + save locally" ;;
  esac

  if (( ${#FILTER_REPOS[@]} == 0 )); then
    repos_label="All repos"
  else
    repos_label="${#FILTER_REPOS[@]} selected: ${FILTER_REPOS[*]}"
  fi

  printf '  %sArchive     :%s %s\n' "$DIM" "$RESET" "$archive_label"
  printf '  %sGitHub User :%s %s\n' "$DIM" "$RESET" "$user_label"
  printf '  %sToken       :%s %s\n' "$DIM" "$RESET" "$token_label"
  printf '  %sMode        :%s %s\n' "$DIM" "$RESET" "$mode_label"
  printf '  %sRestore into:%s %s\n' "$DIM" "$RESET" "$owner_label"
  printf '  %sForce-push  :%s %s\n' "$DIM" "$RESET" "$($FORCE && echo yes || echo no)"
  printf '  %sDry-run     :%s %s\n' "$DIM" "$RESET" "$($DRY_RUN && echo yes || echo no)"
  printf '  %sRepos       :%s %s\n' "$DIM" "$RESET" "$repos_label"
  printf '  %sBackup dir  :%s %s\n' "$DIM" "$RESET" "$BACKUP_ROOT"
  printf '  %sRestore dir :%s %s\n' "$DIM" "$RESET" "$RESTORE_ROOT"
}

step() { printf '%s  Step %s of 5 — %s%s\n\n' "$BOLD" "$1" "$2" "$RESET"; }

# ── Step 1: Credentials ──────────────────────────────────────────────────────
menu_credentials() {
  banner
  step 1 "GitHub Credentials"

  if [[ -n "$GITHUB_USER" && -n "$GITHUB_TOKEN" ]]; then
    printf '  Credentials already set for %s\n' "$GITHUB_USER"
    choose_from "Keep or update?" "Keep existing credentials" "Enter new credentials"
    (( CHOSEN_IDX == 0 )) && return
  fi

  local user token
  while true; do
    prompt "GitHub username:"
    read -r user || die "Input closed — aborting"
    valid_owner "$user" && break
    warn "Not a valid GitHub login"
  done
  while true; do
    prompt "GitHub personal access token (input hidden):"
    read -rs token || die "Input closed — aborting"
    echo ""
    valid_token "$token" && break
    warn "That does not look like a GitHub token"
  done
  GITHUB_USER="$user" GITHUB_TOKEN="$token"
  success "Credentials saved for this session (not written to disk)"
}

# ── Step 2: Select archive ───────────────────────────────────────────────────
prompt_archive_path() {
  local path
  prompt "Enter full path to archive:"
  read -r path || die "Input closed — aborting"
  if [[ -f "$path" ]]; then ARCHIVE="$path"; else warn "File not found: ${path}"; fi
}

menu_select_archive() {
  banner
  step 2 "Select Backup Archive"

  local archives=() labels=() a size chk
  while IFS= read -r a; do archives+=("$a"); done \
    < <(find "$BACKUP_ROOT" -maxdepth 1 -type f -name '*.tar.gz' 2>/dev/null | sort -r)

  if (( ${#archives[@]} == 0 )); then
    warn "No .tar.gz archives found in ${BACKUP_ROOT}"
    prompt_archive_path
    return
  fi

  for a in "${archives[@]}"; do
    size=$(du -sh "$a" 2>/dev/null | cut -f1)
    chk=""
    [[ -f "${a}.sha256" ]] && chk=" ${GREEN}[✔ sha256]${RESET}"
    labels+=("$(basename "$a")  ${DIM}(${size})${RESET}${chk}")
  done
  labels+=("Enter path manually")

  choose_from "Available backups (newest first):" "${labels[@]}"
  if (( CHOSEN_IDX == ${#archives[@]} )); then
    prompt_archive_path
  else
    ARCHIVE="${archives[$CHOSEN_IDX]}"
  fi
  [[ -n "$ARCHIVE" ]] && success "Selected: $(basename "$ARCHIVE")"
  FILTER_REPOS=()   # a previous selection does not apply to a new archive
}

# ── Step 3: Select repos ─────────────────────────────────────────────────────
menu_select_repos() {
  banner
  step 3 "Select Repositories"

  info "Reading archive contents ..."
  local repo_names=() selected=() r i sel idx
  while IFS= read -r r; do repo_names+=("$r"); done < <(list_archive_repos "$ARCHIVE")

  if (( ${#repo_names[@]} == 0 )); then
    warn "Could not list repos from archive — will attempt to restore all"
    pause
    return
  fi

  choose_from "What would you like to restore?" \
    "All repositories  (${#repo_names[@]} total)" \
    "Choose specific repositories"

  if (( CHOSEN_IDX == 0 )); then
    FILTER_REPOS=()
    success "Will restore all ${#repo_names[@]} repos"
    return
  fi

  for _ in "${repo_names[@]}"; do selected+=(false); done

  while true; do
    banner
    step 3 "Select Repositories"
    printf '  %sToggle repos, then press d when done%s\n\n' "$DIM" "$RESET"
    hr
    for i in "${!repo_names[@]}"; do
      if ${selected[$i]}; then
        printf '  %s[✔] [%d]%s %s\n' "$GREEN" "$((i+1))" "$RESET" "${repo_names[$i]}"
      else
        printf '      [%d]  %s\n' "$((i+1))" "${repo_names[$i]}"
      fi
    done
    hr
    printf '  %s[a]%s Select all    %s[c]%s Clear all    %s[d]%s Done\n\n' \
      "$CYAN" "$RESET" "$CYAN" "$RESET" "$CYAN" "$RESET"
    prompt "Toggle repo number, or [a/c/d]:"
    read -r sel || die "Input closed — aborting"

    case "$sel" in
      a) for i in "${!selected[@]}"; do selected[i]=true;  done ;;
      c) for i in "${!selected[@]}"; do selected[i]=false; done ;;
      d) break ;;
      ''|*[!0-9]*) warn "Enter a number, a, c, or d" ;;
      *)
        if (( sel >= 1 && sel <= ${#repo_names[@]} )); then
          idx=$(( sel - 1 ))
          if ${selected[$idx]}; then selected[idx]=false; else selected[idx]=true; fi
        else
          warn "Number out of range"
        fi
        ;;
    esac
  done

  FILTER_REPOS=()
  for i in "${!selected[@]}"; do
    ${selected[$i]} && FILTER_REPOS+=("${repo_names[$i]}")
  done

  if (( ${#FILTER_REPOS[@]} == 0 )); then
    warn "Nothing selected — will restore all"
  else
    success "Selected ${#FILTER_REPOS[@]} repo(s): ${FILTER_REPOS[*]}"
  fi
}

# ── Step 4: Options ──────────────────────────────────────────────────────────
menu_options() {
  banner
  step 4 "Restore Options"

  choose_from "Restore mode:" \
    "Push to GitHub  (re-create repos, push all branches/tags)" \
    "Extract locally  (save bare mirrors to ${RESTORE_ROOT})" \
    "Both  (push to GitHub AND save bare mirrors locally)"
  case $CHOSEN_IDX in
    0) MODE="push"  ;;
    1) MODE="local" ;;
    2) MODE="both"  ;;
  esac

  if [[ "$MODE" != local ]]; then
    choose_from "Restore into:" \
      "Original owners recorded in the backup" \
      "A different user or organisation"
    if (( CHOSEN_IDX == 1 )); then
      local owner
      while true; do
        prompt "Target user or org:"
        read -r owner || die "Input closed — aborting"
        valid_owner "$owner" && break
        warn "Not a valid GitHub login"
      done
      RESTORE_OWNER="$owner"
    else
      RESTORE_OWNER=""
    fi

    choose_from "If a repo already exists on GitHub:" \
      "Skip it  (safe default)" \
      "Force-push  (overwrites remote history; deletes branches not in the backup)"
    if (( CHOSEN_IDX == 1 )); then FORCE=true; else FORCE=false; fi
  fi

  choose_from "Run mode:" \
    "Live run  (make actual changes)" \
    "Dry-run   (preview actions without changing anything)"
  if (( CHOSEN_IDX == 1 )); then DRY_RUN=true; else DRY_RUN=false; fi

  success "Options saved"
}

# ── Step 5: Confirm & run ────────────────────────────────────────────────────
menu_confirm_and_run() {
  banner
  step 5 "Review & Run"
  show_settings
  echo ""
  hr
  $DRY_RUN && printf '  %sDRY-RUN mode — no changes will be made%s\n\n' "$YELLOW" "$RESET"
  if $FORCE && ! $DRY_RUN && [[ "$MODE" != local ]]; then
    printf '  %sFORCE is on — existing GitHub repos will be overwritten%s\n\n' "$RED" "$RESET"
  fi

  choose_from "Proceed?" "Start restore" "Return to main menu" "Abort"
  case $CHOSEN_IDX in
    0) ;;
    1) return 0 ;;
    2) echo "Aborted."; exit 0 ;;
  esac

  start_restore || warn "Restore finished with failures — see ${LOG_FILE}"
}

main_menu() {
  local choice
  while true; do
    banner
    show_settings
    echo ""
    hr
    printf '  %s[1]%s Set credentials\n'      "$CYAN" "$RESET"
    printf '  %s[2]%s Select archive\n'       "$CYAN" "$RESET"
    printf '  %s[3]%s Select repositories\n'  "$CYAN" "$RESET"
    printf '  %s[4]%s Set options\n'          "$CYAN" "$RESET"
    printf '  %s[5]%s Review & run restore\n' "$CYAN" "$RESET"
    printf '  %s[q]%s Quit\n'                 "$CYAN" "$RESET"
    hr
    echo ""
    prompt "Choice:"
    read -r choice || { echo ""; exit 0; }

    case "$choice" in
      1) menu_credentials ;;
      2) menu_select_archive ;;
      3|5)
        if [[ -z "$ARCHIVE" ]]; then warn "Select an archive first (option 2)"; pause; continue; fi
        if [[ "$choice" == 3 ]]; then menu_select_repos; else menu_confirm_and_run; pause; fi
        ;;
      4) menu_options ;;
      q|Q) echo "Goodbye."; exit 0 ;;
      *) warn "Invalid choice" ;;
    esac
  done
}

main_menu
