# Shared helpers loaded by every test file via `load helpers`.
# Every test gets its own TEST_DIR, so tests never see each other's files.

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
LIB_DIR="${REPO_ROOT}/lib"
FIXTURE_BIN="${REPO_ROOT}/tests/fixtures/bin"

# Fake token in the right format. Never a real credential.
TEST_TOKEN="ghp_TESTONLY0123456789abcdefghijklmnopqr"

# Hermetic git: ignore the developer's own git configuration.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export NO_COLOR=1

setup_test_dir() {
  TEST_DIR="$(cd "$(mktemp -d "${BATS_TMPDIR}/ghb.XXXXXX")" && pwd -P)"
  export TEST_DIR
  export LOG_FILE="${TEST_DIR}/test.log"
  export RESTORE_ROOT="${TEST_DIR}/restores"
  export BACKUP_ROOT="${TEST_DIR}/backups"
  export GITHUB_USER="test-user"
  export GITHUB_TOKEN="$TEST_TOKEN"
  mkdir -p "$RESTORE_ROOT" "$BACKUP_ROOT"
  touch "$LOG_FILE"
}

# Source every library. Tests stub GitHub functions by redefining them AFTER
# calling this.
load_libs() {
  setup_test_dir
  MODE="push" FORCE=false DRY_RUN=false RESTORE_OWNER=""
  FILTER_REPOS=()
  # shellcheck source=../lib/ui.sh
  source "${LIB_DIR}/ui.sh"
  # shellcheck source=../lib/github_api.sh
  source "${LIB_DIR}/github_api.sh"
  # shellcheck source=../lib/archive.sh
  source "${LIB_DIR}/archive.sh"
  # shellcheck source=../lib/restore_engine.sh
  source "${LIB_DIR}/restore_engine.sh"
  # load_libs replaces LOG_FILE default from ui.sh
  LOG_FILE="${TEST_DIR}/test.log"
}

teardown_test_dir() {
  [[ -n "${TEST_DIR:-}" && -d "$TEST_DIR" ]] && rm -rf "$TEST_DIR"
  return 0
}

# make_archive <output> <dirname> [dirname ...]
# Archive of empty bare repos named <dirname>.git, laid out like
# github-backup.sh output ("./<dirname>.git/...").
make_archive() {
  local out="$1"; shift
  local tmp r
  tmp=$(mktemp -d "${TEST_DIR}/arc.XXXXXX")
  for r in "$@"; do
    git init --bare --quiet "${tmp}/${r}.git"
  done
  tar -czf "$out" -C "$tmp" .
  rm -rf "$tmp"
}

# make_source_repo <bare repo path>
# A bare repo with real history: branches main + feature, tag v1, and a
# refs/pull/1/head ref like GitHub adds for pull requests.
make_source_repo() {
  local dest="$1" work
  work=$(mktemp -d "${TEST_DIR}/work.XXXXXX")
  git init --quiet -b main "$work"
  echo "hello" >"${work}/README"
  git -C "$work" add README
  git -C "$work" commit --quiet -m "initial"
  git -C "$work" tag v1
  git -C "$work" branch feature
  git -C "$work" update-ref refs/pull/1/head HEAD
  mkdir -p "$(dirname "$dest")"
  git clone --quiet --mirror "$work" "$dest"
  rm -rf "$work"
}

# mode_of <path> — permission bits like "600", portable across GNU/BSD stat.
mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# ── Fake GitHub API (see tests/fixtures/bin/curl) ────────────────────────────
# api_respond <METHOD> <path?query> <status> [body]
api_respond() {
  local slug
  slug=$(api_slug "$1" "$2")
  printf '%s' "$3" >"${FAKE_API_DIR}/${slug}.status"
  printf '%s' "${4:-}" >"${FAKE_API_DIR}/${slug}.json"
}
api_slug() { printf '%s_%s' "$1" "$2" | tr -c 'A-Za-z0-9\n' '_'; }

use_fake_api() {
  export FAKE_API_DIR="${TEST_DIR}/api"
  mkdir -p "$FAKE_API_DIR"
  export GITHUB_API_URL="https://api.example.test"
  export GITHUB_SERVER_URL="file://${TEST_DIR}/server"
  export PATH="${FIXTURE_BIN}:${PATH}"
  export GH_RETRY_DELAY=0
}

# refute <command...> — fail if the command succeeds. (A bare `! cmd` line
# does not fail a Bats test, because bash's errexit ignores negated commands.)
refute() { if "$@"; then echo "expected failure: $*" >&2; return 1; fi; }
