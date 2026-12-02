#!/usr/bin/env bash
# lib/github_api.sh — input validation, GitHub REST API, and Git credentials
#
# Token handling (why it is done this way):
#   curl — the Authorization header is read from a 0600 temp file (-H @file),
#          so the token never appears in argv, where any local user can read
#          it with `ps` or /proc/<pid>/cmdline.
#   git  — GIT_CONFIG_GLOBAL points at a 0600 temp config that sets
#          http.<server>/.extraheader. The header is scoped to the GitHub
#          server URL, so git will not send it to any other host. Credential
#          helpers are cleared and prompts disabled so git can neither hang in
#          cron nor silently fall back to a different identity from a keychain.
#
# Call setup_github_auth once credentials are known; call cleanup_github_auth
# from the EXIT trap.

GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"
GITHUB_SERVER_URL="${GITHUB_SERVER_URL:-https://github.com}"
GITHUB_API_URL="${GITHUB_API_URL%/}"
GITHUB_SERVER_URL="${GITHUB_SERVER_URL%/}"

GH_CONNECT_TIMEOUT="${GH_CONNECT_TIMEOUT:-15}"   # seconds
GH_MAX_TIME="${GH_MAX_TIME:-120}"                # seconds per API request
GH_RETRY_DELAY="${GH_RETRY_DELAY:-5}"            # base backoff, seconds
GH_MAX_RATELIMIT_WAIT=3600                       # never sleep longer than this

_GITHUB_HEADER_FILE=""
_GIT_CONFIG_FILE=""

# ── Input validation ─────────────────────────────────────────────────────────
# Everything that ends up in a URL, an API path, or a filesystem path is
# checked against GitHub's own character rules first. Names come from the API
# (backup) or from directory names inside an archive (restore) — the latter is
# untrusted input.
_RE_OWNER='^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$'   # users, orgs, EMU "_short" suffix
_RE_REPO='^[A-Za-z0-9._-]{1,100}$'
_RE_TOKEN='^[A-Za-z0-9_]{20,255}$'             # ghp_, github_pat_, ghs_, legacy hex
_RE_HTTPS_URL='^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'

valid_owner() { [[ "$1" =~ $_RE_OWNER ]]; }
valid_repo_name() {
  [[ "$1" =~ $_RE_REPO && "$1" != "." && "$1" != ".." ]]
}
valid_token() { [[ "$1" =~ $_RE_TOKEN ]]; }

# Only https:// is accepted, so a typo can never send the token in clear text.
# file:// is accepted for the server URL only (local mirrors and the test
# suite); no credentials are ever sent over it.
valid_api_url()    { [[ "$1" =~ $_RE_HTTPS_URL ]]; }
valid_server_url() { [[ "$1" =~ $_RE_HTTPS_URL || "$1" == file:///* ]]; }

check_github_urls() {
  valid_api_url "$GITHUB_API_URL" \
    || die "GITHUB_API_URL must be an https:// URL (got: '${GITHUB_API_URL}')"
  valid_server_url "$GITHUB_SERVER_URL" \
    || die "GITHUB_SERVER_URL must be an https:// URL (got: '${GITHUB_SERVER_URL}')"
}

# ── Credentials ──────────────────────────────────────────────────────────────
setup_github_auth() {
  # Rejecting anything but [A-Za-z0-9_] also rules out newline / bracket
  # injection into the generated git config below.
  valid_token "$GITHUB_TOKEN" \
    || die "GITHUB_TOKEN has an unexpected format (expected 20+ letters, digits, or underscores)"
  check_github_urls

  local tmp="${TMPDIR:-/tmp}" basic
  _GITHUB_HEADER_FILE=$(mktemp "${tmp%/}/ghb-auth.XXXXXX")
  _GIT_CONFIG_FILE=$(mktemp "${tmp%/}/ghb-git.XXXXXX")
  chmod 600 "$_GITHUB_HEADER_FILE" "$_GIT_CONFIG_FILE"

  printf 'Authorization: Bearer %s\n' "$GITHUB_TOKEN" >"$_GITHUB_HEADER_FILE"

  # Git over HTTPS uses Basic auth with x-access-token as the user name — the
  # same scheme actions/checkout uses; it works for classic, fine-grained, and
  # GitHub App tokens. The token reaches base64 on stdin, not in argv.
  basic=$(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 | tr -d '\n')

  {
    printf '[http "%s/"]\n' "$GITHUB_SERVER_URL"
    printf '\textraheader = Authorization: Basic %s\n' "$basic"
    printf '[credential]\n\thelper =\n'
    # Abort transfers that stall below 1 KB/s for 5 minutes instead of hanging
    printf '[http]\n\tlowSpeedLimit = 1000\n\tlowSpeedTime = 300\n'
  } >"$_GIT_CONFIG_FILE"

  export GIT_CONFIG_GLOBAL="$_GIT_CONFIG_FILE"
  export GIT_TERMINAL_PROMPT=0
  export GIT_ASKPASS=/bin/false SSH_ASKPASS=/bin/false
}

cleanup_github_auth() {
  rm -f "${_GITHUB_HEADER_FILE:-}" "${_GIT_CONFIG_FILE:-}"
  _GITHUB_HEADER_FILE="" _GIT_CONFIG_FILE=""
  unset GIT_CONFIG_GLOBAL
}

# ── Rate-limit handling ──────────────────────────────────────────────────────
_header() {   # _header <file> <name> — last value of a response header
  awk -F': *' -v h="$2" 'tolower($1) == h { v = $2 } END { print v }' "$1" | tr -d '\r'
}

# Prints the number of seconds to wait if the response is a rate limit, or
# returns 1 if it is an ordinary 403 (missing permission, SSO not authorised).
_ratelimit_wait() {
  local hdr="$1" retry_after remaining reset wait
  retry_after=$(_header "$hdr" retry-after)
  remaining=$(_header "$hdr" x-ratelimit-remaining)
  reset=$(_header "$hdr" x-ratelimit-reset)

  if [[ "$retry_after" =~ ^[0-9]+$ ]]; then
    wait=$retry_after
  elif [[ "$remaining" == "0" && "$reset" =~ ^[0-9]+$ ]]; then
    wait=$(( reset - $(date +%s) + 5 ))
  else
    return 1
  fi
  (( wait < 1 )) && wait=1
  (( wait > GH_MAX_RATELIMIT_WAIT )) && wait=$GH_MAX_RATELIMIT_WAIT
  printf '%s' "$wait"
}

# ── Core request ─────────────────────────────────────────────────────────────
# _gh_request METHOD URL [JSON]
# Prints the response body on stdout.
# Returns: 0 on 2xx, 4 on 404, 1 on any other failure. Transient failures
# (network, 5xx, rate limits) are retried. A 401 is fatal for the whole run.
#
# Callers usually run this inside $(...), where `die` only ends the subshell,
# so every caller must check the return status.
_gh_request() {
  local method="$1" url="$2" data="${3:-}"
  local hdr body code attempt wait msg

  [[ -n "$_GITHUB_HEADER_FILE" && -f "$_GITHUB_HEADER_FILE" ]] \
    || { err "internal: setup_github_auth was not called"; return 1; }

  hdr=$(mktemp "${TMPDIR:-/tmp}/ghb-hdr.XXXXXX")
  body=$(mktemp "${TMPDIR:-/tmp}/ghb-body.XXXXXX")

  for attempt in 1 2 3 4; do
    local args=(-sS -o "$body" -D "$hdr" -w '%{http_code}'
      --connect-timeout "$GH_CONNECT_TIMEOUT" --max-time "$GH_MAX_TIME"
      -X "$method"
      -H "Accept: application/vnd.github+json"
      -H "X-GitHub-Api-Version: 2022-11-28"
      -H @"$_GITHUB_HEADER_FILE")
    [[ -n "$data" ]] && args+=(-H "Content-Type: application/json" --data-binary "$data")

    code=$(curl "${args[@]}" "$url" 2>>"$LOG_FILE") || code="000"

    case "$code" in
      2??)
        cat "$body"; rm -f "$hdr" "$body"; return 0 ;;
      401)
        rm -f "$hdr" "$body"
        die "GitHub API: authentication failed (HTTP 401) — check GITHUB_TOKEN is valid and not expired" ;;
      404)
        rm -f "$hdr" "$body"; return 4 ;;
      403|429)
        if wait=$(_ratelimit_wait "$hdr"); then
          warn "GitHub rate limit reached; waiting ${wait}s (attempt ${attempt}/4)"
          sleep "$wait"
          continue
        fi
        msg=$(jq -r '.message // empty' <"$body" 2>/dev/null || true)
        rm -f "$hdr" "$body"
        err "GitHub API refused ${method} ${url} (HTTP ${code}): ${msg:-no message}"
        err "Check the token's permissions, expiry, and SSO authorisation for the org"
        return 1 ;;
      000|5??)
        warn "GitHub API ${method} ${url}: HTTP ${code} (attempt ${attempt}/4); retrying"
        sleep $(( GH_RETRY_DELAY * attempt )) ;;
      *)
        msg=$(jq -r '.message // empty' <"$body" 2>/dev/null || true)
        rm -f "$hdr" "$body"
        err "GitHub API ${method} ${url} failed (HTTP ${code}): ${msg:-no message}"
        return 1 ;;
    esac
  done
  rm -f "$hdr" "$body"
  err "GitHub API ${method} ${url} failed after 4 attempts"
  return 1
}

# github_get <full URL>
github_get() { _gh_request GET "$1"; }

# github_api <METHOD> <path relative to GITHUB_API_URL> [JSON]
github_api() { _gh_request "$1" "${GITHUB_API_URL}/$2" "${3:-}"; }

# ── Restore helpers ──────────────────────────────────────────────────────────

# repo_exists_on_github <owner> <repo>
# Returns 0 if it exists, 1 if it does not, 2 if the check itself failed —
# so a network error is never mistaken for "safe to create".
repo_exists_on_github() {
  local owner="$1" repo="$2" rc=0
  github_api GET "repos/${owner}/${repo}" >/dev/null || rc=$?
  case "$rc" in
    0) return 0 ;;
    4) return 1 ;;
    *) return 2 ;;
  esac
}

# create_github_repo <owner> <repo>
# Repos are always created private: a restore must never widen visibility.
# Owners other than GITHUB_USER are treated as organisations.
create_github_repo() {
  local owner="$1" repo="$2" endpoint payload
  if [[ "$owner" == "$GITHUB_USER" ]]; then
    endpoint="user/repos"
  else
    endpoint="orgs/${owner}/repos"
  fi
  info "Creating private GitHub repo: ${owner}/${repo}"
  payload=$(jq -n --arg name "$repo" '{name: $name, private: true, auto_init: false}')
  if ! github_api POST "$endpoint" "$payload" >/dev/null; then
    err "Could not create ${owner}/${repo} (is '${owner}' an org you can create repos in?)"
    return 1
  fi
}

# set_default_branch <owner> <repo> <bare repo dir>
# A freshly pushed repo's default branch is whatever GitHub picks; restore the
# one recorded in the mirror's HEAD instead. Best effort — a failure only warns.
set_default_branch() {
  local owner="$1" repo="$2" repo_dir="$3" branch payload
  branch=$(git -C "$repo_dir" symbolic-ref --short HEAD 2>/dev/null) || return 0
  git -C "$repo_dir" show-ref --verify --quiet "refs/heads/${branch}" || return 0
  payload=$(jq -n --arg b "$branch" '{default_branch: $b}')
  github_api PATCH "repos/${owner}/${repo}" "$payload" >/dev/null \
    || warn "Could not set default branch of ${owner}/${repo} to ${branch}"
}

# push_mirror <owner> <repo> <bare repo dir> [force=true|false]
# Pushes branches and tags only. A plain `git push --mirror` would also send
# refs/pull/*, which GitHub rejects as hidden refs, failing the whole push for
# any repo that ever had a pull request.
# With force=true, --prune also deletes remote branches/tags that are not in
# the backup, making the remote match the snapshot exactly.
push_mirror() {
  local owner="$1" repo="$2" repo_dir="$3" force="${4:-false}"
  local remote_url="${GITHUB_SERVER_URL}/${owner}/${repo}.git"
  local args=(push --quiet)
  [[ "$force" == true ]] && args+=(--prune)

  info "Pushing branches and tags to ${owner}/${repo} ..."
  git -C "$repo_dir" "${args[@]}" "$remote_url" \
    '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*' 2>>"$LOG_FILE"
}
