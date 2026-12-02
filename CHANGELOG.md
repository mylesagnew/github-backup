# Changelog

All notable changes are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.2.0] - 2026-12-02

### Fixed
- **Restore push mode never authenticated.** `github-restore.sh` did not set up
  credentials, so every API call and push in `push`/`both` mode failed.
- **Restoring repos that had pull requests failed.** `git push --mirror` sent
  GitHub's hidden `refs/pull/*`, which GitHub rejects. Restore now pushes
  branches and tags.
- **Org repos were checked and created under `GITHUB_USER`** but pushed to the
  org. Existence checks and creation now use the real owner (org endpoint).
- **A failing API page after the first could produce a "successful" partial
  backup.** Repository listing errors now abort the run.
- Per-repo clone results were never logged (`log` was not exported to workers).
- Checksum files stored an absolute path, so archives failed verification once
  copied elsewhere. New files store the basename; verification compares the
  hash only, so old files still work.
- Neither script ran on stock macOS (bash 3.2 `mapfile`, GNU-only tar flag).
- Every message was printed twice in the restore wizard.
- A non-rate-limit `403` (missing permission, SSO) was retried with up to an
  hour of sleeping. It now fails immediately with the API's message.
- A corrupt archive could pass the safety check (tar errors were ignored).
- The restore temp extraction was only removed at exit, and a second restore
  in the same session leaked the first one.

### Security
- `umask 077` in both scripts: archives, checksums, logs, and restored mirrors
  are now owner-only (were world-readable with a default umask). A new
  `BACKUP_ROOT` is created `0700`.
- The token's format is validated before it is written into the temporary git
  config, which rules out config injection.
- Git credential helpers are cleared and prompts disabled, so a bad token
  cannot fall back to keychain credentials or hang cron.
- Git uses Basic `x-access-token` auth scoped to `GITHUB_SERVER_URL`.
- API and server URLs must be `https://`.
- Archive validation now also rejects device files and FIFOs.
- Owner and repo names from the API and from archive directory names are
  validated against GitHub's rules before use in paths, URLs, or API calls.
- A failed "does this repo exist?" check is no longer treated as "safe to
  create". With `--owner`, two source repos mapping to one target are refused.
- Archives are written under a `.partial` name and renamed when complete.
- Pruning skips the archive just written; `RETENTION_DAYS=0` disables pruning.

### Added
- Non-interactive restore: `--archive`, `--mode`, `--repo`, `--owner`,
  `--force`, `--dry-run`, `--yes`, `--list`, `--verify`, with exit codes.
- `--owner` / `RESTORE_OWNER` to restore into a different user or org.
- Restored repos get their original default branch.
- `github-backup.sh --list`, `--help`, `--version`.
- `GITHUB_AFFILIATION` (include org or collaborator repos).
- `GITHUB_API_URL` / `GITHUB_SERVER_URL` for GitHub Enterprise Server.
- `REQUIRE_CHECKSUM=true` to refuse archives without a checksum.
- Request timeouts, stalled-transfer abort, and `Retry-After` handling.
- `NO_COLOR` support.
- `github-backup.env.example`, `CONTRIBUTING.md`, this changelog.

### Changed
- `rsync` is no longer used or needed.
- The backup work directory lives under `BACKUP_ROOT` instead of `/tmp`
  (often a small RAM-backed tmpfs).
- CI: ShellCheck over scripts, tests and fixtures; actionlint; Bats on Ubuntu
  **and** macOS; ShellCheck SARIF upload to code scanning; Dependabot for
  SHA-pinned actions. Workflow renamed `shellcheck.yml` → `ci.yml`.
- Test suite grew from 22 to 70 tests, including end-to-end backup runs
  against a fake API and real pushes to local bare repos.

## [0.1.0] - 2026-10-13

First release.

[Unreleased]: https://github.com/mylesagnew/github-backup/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/mylesagnew/github-backup/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/mylesagnew/github-backup/releases/tag/v0.1.0
