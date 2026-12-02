# Contributing

Thanks for helping. This project stays small on purpose: two scripts, four
libraries, no runtime beyond `git`, `curl`, `jq`, and `tar`. Changes that keep
it that way are the easiest to accept.

## Before you start

- **Security issues:** don't open a public issue. See [SECURITY.md](SECURITY.md).
- **Larger changes or new features:** open an issue first so we can agree on
  scope. Backing up issues, PRs, or wikis is a deliberate non-goal for now.

## Ground rules

- **Bash 3.2 compatible.** It must run on stock macOS: no `mapfile` /
  `readarray`, no associative arrays, no `${var,,}`. Expand possibly empty
  arrays as `${arr[@]+"${arr[@]}"}`.
- **Portable tools.** Behave the same with GNU and BSD `tar`, `find`, `stat`,
  `sed`. No `sed -i`, no GNU-only flags in the scripts.
- **Secrets never in argv.** Nothing that carries a token may go on a command
  line. Use the helpers in `lib/github_api.sh`.
- **Validate before use.** Anything from the API, an archive, or the user that
  ends up in a path, URL, or API call goes through the `valid_*` helpers.
- **Fail closed.** If something unexpected happens, stop with a clear error
  and a non-zero exit rather than producing a partial result.
- **Comments explain *why*,** especially for security decisions. Skip comments
  that restate the code.

## Workflow

```bash
shellcheck github-backup.sh github-restore.sh lib/*.sh \
  tests/helpers.bash tests/fixtures/bin/curl tests/*.bats
bats tests/
```

Both must pass locally and in CI (Ubuntu + macOS). Every bug fix comes with a
test that fails without the fix. Tests must not touch the network: use
`use_fake_api` and `api_respond` from `tests/helpers.bash`.

Keep pull requests focused, describe the operator-visible change, and add a
line under **Unreleased** in [CHANGELOG.md](CHANGELOG.md).
