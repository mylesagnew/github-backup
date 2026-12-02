#!/usr/bin/env bash
# lib/ui.sh — version, colours, logging, and interactive prompts
#
# Portable to bash 3.2 (stock macOS) and later: no mapfile, no associative
# arrays, and empty arrays are expanded with the ${a[@]+"${a[@]}"} idiom so
# `set -u` does not trip on older shells.

# shellcheck disable=SC2034  # read by the entrypoint scripts
GHB_VERSION="0.2.0"

# Colours only when stdout is a terminal and NO_COLOR (https://no-color.org)
# is unset. $'...' stores the real ESC bytes so printf can use plain %s.
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  BOLD=$'\033[1m'   DIM=$'\033[2m'    CYAN=$'\033[1;36m'  GREEN=$'\033[1;32m'
  YELLOW=$'\033[1;33m' RED=$'\033[1;31m' BLUE=$'\033[1;34m'  RESET=$'\033[0m'
else
  BOLD='' DIM='' CYAN='' GREEN='' YELLOW='' RED='' BLUE='' RESET=''
fi

# The entrypoint sets LOG_FILE once it knows where logs belong. Until then,
# file logging goes nowhere rather than failing.
LOG_FILE="${LOG_FILE:-/dev/null}"

_ts() { date '+%Y-%m-%d %H:%M:%S'; }

# log_file: timestamped line to the log file only.
log_file() { printf '[%s] %s\n' "$(_ts)" "$*" >>"$LOG_FILE"; }

# log: timestamped line to stdout and the log file (cron-friendly output).
log() { printf '[%s] %s\n' "$(_ts)" "$*" | tee -a "$LOG_FILE"; }

info()    { printf '%s  →  %s%s\n' "$CYAN"   "$RESET" "$*"; log_file "$*"; }
success() { printf '%s  ✔  %s%s\n' "$GREEN"  "$RESET" "$*"; log_file "$*"; }
warn()    { printf '%s  ⚠  %s%s\n' "$YELLOW" "$RESET" "$*" >&2; log_file "WARNING: $*"; }
err()     { printf '%s  ✖  %s%s\n' "$RED"    "$RESET" "$*" >&2; log_file "ERROR: $*"; }
die()     { err "$*"; exit 1; }

hr()     { printf '%s%s%s\n' "$DIM" "──────────────────────────────────────────────────" "$RESET"; }
prompt() { printf '%s%s?%s %s%s%s ' "$BOLD" "$BLUE" "$RESET" "$BOLD" "$*" "$RESET"; }
pause()  { local _; read -rp "$(printf '%s  Press Enter to continue...%s' "$DIM" "$RESET")" _ || true; }
clear_screen() { [[ -t 1 ]] && printf '\033[2J\033[H'; return 0; }

banner() {
  clear_screen
  printf '%s%s' "$CYAN" "$BOLD"
  cat <<'EOF'
  ┌─────────────────────────────────────────┐
  │        GitHub Backup — Restore          │
  └─────────────────────────────────────────┘
EOF
  printf '%s' "$RESET"
  printf '%s  Log: %s%s\n\n' "$DIM" "$LOG_FILE" "$RESET"
}

# Numbered menu — sets global CHOSEN_IDX (0-based).
# Usage: choose_from "Title" "Option A" "Option B" ...
# EOF on stdin (e.g. Ctrl-D) aborts rather than looping forever.
# shellcheck disable=SC2034  # read by sourcing scripts after choose_from returns
CHOSEN_IDX=0
choose_from() {
  local title="$1"; shift
  local items=("$@") i choice
  echo ""
  printf '%s  %s%s\n' "$BOLD" "$title" "$RESET"
  hr
  for i in "${!items[@]}"; do
    printf '%s  [%d]%s %s\n' "$CYAN" "$((i+1))" "$RESET" "${items[$i]}"
  done
  hr
  while true; do
    prompt "Enter choice [1-${#items[@]}]:"
    read -r choice || die "Input closed — aborting"
    if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#items[@]} )); then
      CHOSEN_IDX=$(( choice - 1 ))
      return
    fi
    warn "Invalid — enter a number between 1 and ${#items[@]}"
  done
}
