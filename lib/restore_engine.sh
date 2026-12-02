#!/usr/bin/env bash
# lib/restore_engine.sh — core restore loop
#
# Inputs (globals): GITHUB_USER, RESTORE_ROOT, MODE (push|local|both),
#   FORCE, DRY_RUN (true|false), FILTER_REPOS (array), RESTORE_OWNER
#   (optional), LOG_FILE.
# Needs the functions from ui.sh, archive.sh, and github_api.sh (the GitHub
# functions can be stubbed in tests). GitHub credentials must already be set
# up by the caller for live push/both runs.
#
# Sets RESTORE_WORK_DIR so the caller's EXIT trap can remove the temporary
# extraction if the run is interrupted.

RESTORE_WORK_DIR=""

# run_restore <archive>
# Returns 0 if every selected repo was restored (or skipped by design),
# 1 if any repo failed.
run_restore() {
  local archive="$1"
  local total=0 skipped=0 failed=0 done_ok=0
  local claimed=$'\n'   # newline-delimited owner/repo targets already used

  log "======================================================"
  log "Restore starting"
  log "Archive : ${archive}"
  log "Mode    : ${MODE}"
  log "Force   : ${FORCE}"
  log "Dry-run : ${DRY_RUN}"
  [[ -n "${RESTORE_OWNER:-}" ]] && log "Owner   : ${RESTORE_OWNER} (override)"
  log "======================================================"

  if [[ -n "${RESTORE_OWNER:-}" ]] && ! valid_owner "$RESTORE_OWNER"; then
    err "Invalid RESTORE_OWNER: '${RESTORE_OWNER}'"
    return 1
  fi

  mkdir -p "$RESTORE_ROOT"
  RESTORE_WORK_DIR=$(mktemp -d "${RESTORE_ROOT}/.restore-XXXXXX")

  # Always extract into the private temp dir — needed to enumerate repos. In
  # dry-run mode nothing is written to GitHub or to RESTORE_ROOT itself.
  extract_archive "$archive" "$RESTORE_WORK_DIR"
  $DRY_RUN && warn "DRY-RUN: no GitHub or local writes will occur"

  # The archive may wrap everything in one top-level directory
  local repos_dir="$RESTORE_WORK_DIR" d
  local subdirs=() repo_dirs=()
  while IFS= read -r -d '' d; do subdirs+=("$d"); done \
    < <(find "$RESTORE_WORK_DIR" -mindepth 1 -maxdepth 1 -type d ! -name '*.git' -print0)
  (( ${#subdirs[@]} == 1 )) && repos_dir="${subdirs[0]}"

  while IFS= read -r -d '' d; do repo_dirs+=("$d"); done \
    < <(find "$repos_dir" -mindepth 1 -maxdepth 1 -type d -name '*.git' -print0 | sort -z)
  if (( ${#repo_dirs[@]} == 0 )); then
    _restore_cleanup
    err "No bare repository directories found in archive"
    return 1
  fi

  info "Found ${#repo_dirs[@]} repo(s) in archive"

  local repo_dir dir_name repo_name target_owner target
  for repo_dir in "${repo_dirs[@]}"; do
    dir_name=$(basename "$repo_dir" .git)

    # github-backup.sh writes "<owner>__<repo>.git". Older archives may hold
    # plain "<repo>.git", which restores into GITHUB_USER.
    if [[ "$dir_name" == *__* ]]; then
      target_owner="${dir_name%%__*}"
      repo_name="${dir_name#*__}"
    else
      target_owner="$GITHUB_USER"
      repo_name="$dir_name"
    fi
    [[ -n "${RESTORE_OWNER:-}" ]] && target_owner="$RESTORE_OWNER"

    if ! _selected "$repo_name" "$dir_name"; then
      log_file "Skipping ${dir_name} (not selected)"
      skipped=$(( skipped + 1 ))
      continue
    fi

    total=$(( total + 1 ))
    printf '\n%s  ── %s %s(%d)%s\n' "$BOLD" "$dir_name" "$DIM" "$total" "$RESET"

    # Directory names come from an untrusted archive and end up in API paths
    # and URLs, so they must match GitHub's naming rules.
    if ! valid_repo_name "$repo_name" || { [[ "$MODE" != local ]] && ! valid_owner "$target_owner"; }; then
      err "Skipping '${dir_name}': not a valid GitHub owner/repository name"
      failed=$(( failed + 1 ))
      continue
    fi

    # With RESTORE_OWNER, two source repos can map to one target; never let
    # the second silently overwrite the first.
    target="${target_owner}/${repo_name}"
    if [[ "$MODE" != local && "$claimed" == *$'\n'"${target}"$'\n'* ]]; then
      err "Skipping '${dir_name}': ${target} was already restored from another repo in this run"
      failed=$(( failed + 1 ))
      continue
    fi
    claimed+="${target}"$'\n'

    if $DRY_RUN; then
      case "$MODE" in
        local) warn "[DRY-RUN] would copy ${dir_name} → ${RESTORE_ROOT}/${dir_name}.git" ;;
        push)  warn "[DRY-RUN] would push ${dir_name} → ${target}" ;;
        both)  warn "[DRY-RUN] would push ${dir_name} → ${target} and copy locally" ;;
      esac
      done_ok=$(( done_ok + 1 ))
      continue
    fi

    if [[ "$MODE" == local ]]; then
      if _save_local "$dir_name" "$repo_dir"; then
        done_ok=$(( done_ok + 1 ))
      else
        failed=$(( failed + 1 ))
      fi
      continue
    fi

    # ── push / both ──────────────────────────────────────────────────────────
    local exists_rc=0 created=false
    repo_exists_on_github "$target_owner" "$repo_name" || exists_rc=$?
    case "$exists_rc" in
      0)
        if ! $FORCE; then
          warn "${target} already exists on GitHub — skipping (use force to overwrite)"
          skipped=$(( skipped + 1 ))
          [[ "$MODE" == both ]] && { _save_local "$dir_name" "$repo_dir" || failed=$(( failed + 1 )); }
          continue
        fi
        warn "${target} already exists — force-pushing (remote branches/tags not in the backup will be deleted)"
        ;;
      1)
        if ! create_github_repo "$target_owner" "$repo_name"; then
          failed=$(( failed + 1 ))
          continue
        fi
        created=true
        ;;
      *)
        err "Could not check whether ${target} exists — skipping"
        failed=$(( failed + 1 ))
        continue
        ;;
    esac

    if push_mirror "$target_owner" "$repo_name" "$repo_dir" "$FORCE"; then
      success "Pushed ${target}"
      $created && set_default_branch "$target_owner" "$repo_name" "$repo_dir"
      done_ok=$(( done_ok + 1 ))
    else
      err "Push failed for ${target} — see ${LOG_FILE}"
      failed=$(( failed + 1 ))
    fi

    [[ "$MODE" == both ]] && { _save_local "$dir_name" "$repo_dir" || failed=$(( failed + 1 )); }
  done

  _restore_cleanup
  _print_summary "$total" "$done_ok" "$skipped" "$failed"
  log "Restore complete — processed=${total} ok=${done_ok} skipped=${skipped} failed=${failed}"
  (( failed == 0 ))
}

# _selected <repo_name> <dir_name> — true when FILTER_REPOS is empty or
# contains either name.
_selected() {
  (( ${#FILTER_REPOS[@]} == 0 )) && return 0
  local f
  for f in ${FILTER_REPOS[@]+"${FILTER_REPOS[@]}"}; do
    [[ "$f" == "$1" || "$f" == "$2" ]] && return 0
  done
  return 1
}

_save_local() {
  local dir_name="$1" repo_dir="$2" dest
  dest="${RESTORE_ROOT}/${dir_name}.git"
  copy_mirror "$repo_dir" "$dest" || return 1
  success "Bare mirror saved to ${dest}"
  info "Clone with: git clone ${dest}"
}

_restore_cleanup() {
  [[ -n "$RESTORE_WORK_DIR" ]] && rm -rf "$RESTORE_WORK_DIR"
  RESTORE_WORK_DIR=""
}

_print_summary() {
  local total="$1" ok="$2" skipped="$3" failed="$4"
  echo ""
  hr
  printf '%s  Restore Complete%s\n\n' "$BOLD" "$RESET"
  printf '  %sTotal processed :%s %d\n' "$DIM"    "$RESET" "$total"
  printf '  %sRestored        :%s %d\n' "$GREEN"  "$RESET" "$ok"
  printf '  %sSkipped         :%s %d\n' "$YELLOW" "$RESET" "$skipped"
  if (( failed > 0 )); then
    printf '  %sFailed          :%s %d\n' "$RED" "$RESET" "$failed"
  else
    printf '  %sFailed          :%s 0\n' "$DIM" "$RESET"
  fi
  printf '  %sLog             :%s %s\n' "$DIM" "$RESET" "$LOG_FILE"
  hr
}
