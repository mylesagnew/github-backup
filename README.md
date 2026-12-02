# github-backup

![github-backup logo](github-backup.png)

[![CI](https://github.com/mylesagnew/github-backup/actions/workflows/ci.yml/badge.svg)](https://github.com/mylesagnew/github-backup/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/mylesagnew/github-backup)](https://github.com/mylesagnew/github-backup/releases/latest)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Bash 3.2+](https://img.shields.io/badge/bash-3.2%2B-4EAA25?logo=gnu-bash&logoColor=white)

**Point-in-time, offline copies of your GitHub repositories, made with two
plain Bash scripts you can read in one sitting.**

`github-backup.sh` mirrors every repository a token can see (all branches,
tags, and refs) into one timestamped, checksummed `.tar.gz`. `github-restore.sh`
checks that archive and pushes it back to GitHub or unpacks it to disk, either
through a wizard or non-interactively.

It's built for operators, MSPs, and small teams who want a backup that sits
outside GitHub, runs from cron on a box they control, and has no runtime
beyond `git`, `curl`, `jq`, and `tar`.

> **Scope:** this backs up **Git data only**: branches, tags, and refs. It
> does not capture issues, pull requests, releases and their assets, wikis,
> Actions workflows or secrets, branch protection, collaborators, or Git LFS
> objects. See [Threat model](#threat-model) for what it does and doesn't
> protect against.

---

## Contents

- [Quick start](#quick-start)
- [Requirements](#requirements)
- [Tokens and permissions](#tokens-and-permissions)
- [Backing up](#backing-up)
- [Restoring](#restoring)
- [Scheduling](#scheduling)
- [Security](#security)
- [Threat model](#threat-model)
- [Troubleshooting](#troubleshooting)
- [Development](#development)
- [License](#license)

---

## Quick start

```bash
git clone https://github.com/mylesagnew/github-backup.git
cd github-backup

# 1. Credentials in an owner-only file, never inline in history or crontab
cp github-backup.env.example ~/.github-backup.env
chmod 600 ~/.github-backup.env
$EDITOR ~/.github-backup.env

# 2. Check the token sees what you expect (no clone, no archive)
( source ~/.github-backup.env && ./github-backup.sh --list )

# 3. Back up
( source ~/.github-backup.env && ./github-backup.sh )

# 4. Prove you can restore: verify and unpack to disk, no GitHub writes
./github-restore.sh --verify -a ~/github-backups/github-backup-<user>-<timestamp>.tar.gz
./github-restore.sh --yes --mode local -a ~/github-backups/github-backup-<user>-<timestamp>.tar.gz
```

A backup you have never restored is a hope, not a backup. Step 4 is your
restore drill. Run it on a schedule too.

## Requirements

| | |
|---|---|
| Shell | Bash **3.2 or later**, so stock macOS works, as does any Linux |
| Tools | `git`, `curl`, `jq`, `tar`, `base64`, plus `sha256sum` or `shasum` |
| OS | Linux and macOS (GNU tar or bsdtar). CI tests both. |
| Privileges | None. Run it as an unprivileged user; never as root. |

## Tokens and permissions

Use **separate tokens** for backup and restore. The backup token runs
unattended, so make it read-only.

| Use | Fine-grained token (recommended) | Classic token |
|---|---|---|
| Backup | Repository access: *All repositories*. Permissions: **Contents: Read**, **Metadata: Read** | `repo` (no narrower option for private repos) |
| Restore (push) | **Contents: Read and write**, **Administration: Read and write** (to create repos), **Metadata: Read** | `repo` |

Fine-grained tokens belong to a single resource owner (your account *or*
one organisation). To back up an organisation, create a token whose resource
owner is that org and set `GITHUB_AFFILIATION=organization_member`. If the org
enforces SAML SSO, authorise the token for it, or the API returns 403.

Set an expiry and a calendar reminder to rotate. An expired token fails the
backup with a clear `HTTP 401` message and a non-zero exit, so your monitoring
will notice.

## Backing up

```bash
source ~/.github-backup.env
./github-backup.sh            # run a backup
./github-backup.sh --list     # list what would be backed up, then exit
./github-backup.sh --help
```

What a run does:

1. Validates all configuration before it touches the filesystem.
2. Lists repositories through the REST API, page by page. If any page fails,
   the whole run fails, so you never get an archive that silently holds only
   the first 100 repos.
3. Clones each repo with `git clone --mirror` in parallel.
4. Fails if any clone failed (unless `ALLOW_PARTIAL_BACKUP=true`).
5. Writes the archive under a temporary name and renames it once complete,
   then writes a `.sha256` next to it.
6. Prunes archives older than `RETENTION_DAYS`, and only after a successful
   run, so a broken run never eats your last good backups.

### Configuration

| Variable | Default | Description |
|---|---|---|
| `GITHUB_USER` | *(required)* | GitHub login; used in the archive name |
| `GITHUB_TOKEN` | *(required)* | Personal access token (see above) |
| `BACKUP_ROOT` | `~/github-backups` | Where archives and `backup.log` go; created `0700` |
| `GITHUB_AFFILIATION` | `owner` | Comma-separated `owner`, `collaborator`, `organization_member` |
| `RETENTION_DAYS` | `90` | Delete archives older than this; `0` keeps everything |
| `PARALLEL_JOBS` | `4` | Concurrent clones (1–999) |
| `ALLOW_PARTIAL_BACKUP` | `false` | `true` writes an archive even if some clones failed |
| `GITHUB_API_URL` | `https://api.github.com` | GitHub Enterprise Server: `https://ghe.example.com/api/v3` |
| `GITHUB_SERVER_URL` | `https://github.com` | GitHub Enterprise Server: `https://ghe.example.com` |

### Archive layout

```
~/github-backups/
├── backup.log
├── github-backup-myuser-2026-12-02T020001.tar.gz
├── github-backup-myuser-2026-12-02T020001.tar.gz.sha256
└── ...
```

Each archive holds one bare mirror per repository, named
`<owner>__<repo>.git` (the `/` becomes `__`), for example
`myuser__dotfiles.git` and `acme__api.git`. Any of them can be cloned
straight from the extracted directory with `git clone acme__api.git`.

The `.sha256` file uses the standard `<hash>  <filename>` format, so you can
also check it by hand: `cd ~/github-backups && sha256sum -c <archive>.sha256`.

### Exit status

`0` success · `1` failure (nothing archived, or partial without opt-in) · `2` usage error.

## Restoring

### Interactive wizard

```bash
source ~/.github-backup.env
./github-restore.sh
```

```
  [1] Set credentials       username + token (token input is hidden)
  [2] Select archive        newest first; verified archives show [✔ sha256]
  [3] Select repositories   all, or toggle individual repos
  [4] Set options           mode, target owner, force-push, dry-run
  [5] Review & run          full summary before anything changes
```

### Non-interactive (scripts, runbooks, restore drills)

```bash
# What's in this archive?
./github-restore.sh --list   -a backup.tar.gz

# Integrity + safety checks only
./github-restore.sh --verify -a backup.tar.gz

# Unpack two repos to disk (no token needed)
./github-restore.sh --yes --mode local -a backup.tar.gz -r api -r web

# Preview a push restore, then do it
./github-restore.sh --yes --dry-run -a backup.tar.gz
./github-restore.sh --yes           -a backup.tar.gz

# Disaster recovery: restore everything into a new org
./github-restore.sh --yes -a backup.tar.gz --owner acme-recovered
```

| Flag | Meaning |
|---|---|
| `-a, --archive PATH` | Archive to restore from |
| `-m, --mode MODE` | `push` (default), `local`, or `both` |
| `-r, --repo NAME` | Only this repo (repo name or `owner__repo`); repeatable |
| `-o, --owner OWNER` | Restore all repos into this user/org instead of their original owners |
| `-f, --force` | Overwrite repos that already exist (see below) |
| `-n, --dry-run` | Show what would happen; no GitHub or local writes |
| `-y, --yes` | Run without the wizard |
| `--list` / `--verify` | Inspect the archive and exit |

| Variable | Default | Description |
|---|---|---|
| `GITHUB_USER`, `GITHUB_TOKEN` | | Needed for `push` / `both` (token not needed with `--dry-run`) |
| `BACKUP_ROOT` | `~/github-backups` | Where the wizard looks for archives |
| `RESTORE_ROOT` | `~/github-restores` | Local mirrors and per-run logs |
| `REQUIRE_CHECKSUM` | `false` | `true` refuses archives that have no `.sha256` |

### How a push restore behaves

- **Safe by default.** A repo that already exists on GitHub is **skipped**.
- **Created private.** New repos are always private; a restore never widens
  visibility. Set public repos back to public by hand afterwards.
- **Correct owner.** `acme__api.git` goes back to `acme/api` (created through
  the org endpoint), not to your personal account. `--owner` overrides this.
- **Branches and tags only.** The push excludes `refs/pull/*`, because GitHub
  rejects those hidden refs and a plain `git push --mirror` would fail for any
  repo that ever had a PR.
- **Default branch.** For newly created repos, the default branch from the
  backup is restored.
- **`--force` is destructive.** It overwrites existing repos *and prunes*:
  branches and tags on GitHub that are not in the backup are deleted, so the
  remote matches the snapshot exactly. Run `--dry-run` first.

### Exit status

`0` every selected repo restored or deliberately skipped · `1` at least one
repo failed, or a check failed · `2` usage error.

## Scheduling

**cron** (Linux/macOS). `flock` stops a slow run from overlapping the next one:

```cron
0 2 * * * flock -n /tmp/github-backup.lock bash -c '. ~/.github-backup.env && /opt/github-backup/github-backup.sh' >/dev/null 2>&1 || echo "github-backup failed" | mail -s "github-backup FAILED" ops@example.com
```

**systemd timer** (Linux):

```ini
# /etc/systemd/system/github-backup.service
[Service]
Type=oneshot
User=backup
EnvironmentFile=/etc/github-backup.env      # chmod 600, owned by backup
ExecStart=/opt/github-backup/github-backup.sh
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ReadWritePaths=/srv/github-backups
ProtectHome=read-only

# /etc/systemd/system/github-backup.timer
[Timer]
OnCalendar=*-*-* 02:00:00
Persistent=true
[Install]
WantedBy=timers.target
```

With `EnvironmentFile`, write the file as plain `KEY=value` lines (no
`export`), and set `BACKUP_ROOT=/srv/github-backups`.

Alert on a **non-zero exit** and on **archive age** (no new archive in 26
hours). Exit codes alone won't catch a timer that has stopped firing.

## Security

| Concern | Mitigation |
|---|---|
| Token visible in `ps` / `/proc` | Never in argv. `curl` reads the header from a `0600` temp file; `git` reads a `0600` temp config via `GIT_CONFIG_GLOBAL`. Both files are removed on exit (including Ctrl-C). |
| Token sent to the wrong host | The git auth header is scoped to `GITHUB_SERVER_URL`. API and server URLs must be `https://`. |
| Git falling back to other credentials | Credential helpers are cleared and prompts disabled, so a failing token can't silently pick up a different identity from your keychain or hang cron. |
| Config injection through the token | The token must match `[A-Za-z0-9_]{20,255}` before it goes near a config file. |
| Archives readable by other users | `umask 077`: archives, checksums, logs, and restored mirrors are owner-only; a new `BACKUP_ROOT` is `0700`. |
| Truncated or partial backups | Atomic archive write; a failed API page or clone fails the run; pruning only after success. |
| Tampered or corrupt archive | sha256 verified before extraction; mismatch or unreadable archive aborts. |
| Malicious archive (zip-slip) | Rejected before extraction: absolute paths, `..`, symlinks, hard links, devices, FIFOs. Ownership/permissions from the archive are ignored. |
| Untrusted names in an archive | Owner/repo names must match GitHub's rules before use in an API path or URL. |
| Restore overwriting the wrong repo | Existing repos are skipped unless `--force`; a failed existence check is never treated as "safe to create"; two sources mapping to one target are refused. |

**Operational guidance**

- Archives contain the full history of every private repo, including any
  secret ever committed. Store them on **encrypted**, access-controlled
  storage. For offsite copies, encrypt first, for example
  `age -r <recipient> archive.tar.gz > archive.tar.gz.age`.
- The `.sha256` file detects corruption. It does **not** prove authenticity:
  anyone who can modify the archive can modify the checksum. If that matters,
  sign or encrypt archives with a key that the backup host cannot use to
  forge (e.g. `age` to an offline recipient, or `minisign`).
- Keep the env file at `chmod 600`, owned by the backup user.
- If the process is killed with `SIGKILL`, the two `ghb-*` temp files in
  `$TMPDIR` can survive. They are `0600`, but on a shared host point `TMPDIR`
  at a private directory.

Report vulnerabilities privately: see [SECURITY.md](SECURITY.md).

## Threat model

**Protects against:** accidental or malicious deletion of repos or branches
(including a force-push that rewrites history), account lockout or
compromise (restore to a new account/org with `--owner`), GitHub-side outages
or data loss, and needing a provable point-in-time copy for audit.

**Does not protect against:**

- Compromise of the backup host. It holds a token and every archive.
- Data outside Git: issues, PRs, releases, wikis, Actions, settings, LFS.
- Anything changed between snapshots. Recovery point = your schedule.
- An attacker who controls the archive storage *and* its checksum (see above).

**Trust boundaries:** the GitHub API is trusted for authentication but not for
input. Repo names it returns are validated before use in paths and URLs.
Archives are **untrusted input** at restore time, even your own.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `authentication failed (HTTP 401)` | Token expired, revoked, or mistyped |
| `HTTP 403 … Resource not accessible` | Token lacks a permission, or isn't SSO-authorised for the org |
| `No repositories found` | Token resource owner / repo access doesn't match `GITHUB_AFFILIATION` |
| Org repos missing | Default is `GITHUB_AFFILIATION=owner`; add `organization_member` |
| `N/M repos failed to clone` | Details are in `backup.log`. Often a repo the token can list but not read. |
| `Could not create acme/x` on restore | Token can't create repos in that org, or `acme` is a user, not an org |
| `Checksum mismatch` | Archive corrupted in transit or modified. Use another copy. |
| Rate limiting | Handled automatically. The script waits for the reset (max 1 hour). |

## Development

```
├── github-backup.sh          backup entrypoint
├── github-restore.sh         restore entrypoint (wizard + flags)
├── lib/
│   ├── ui.sh                 version, colours, logging, prompts
│   ├── github_api.sh         validation, credentials, REST API, push
│   ├── archive.sh            checksums, safety checks, extraction, copy
│   └── restore_engine.sh     restore loop
└── tests/
    ├── helpers.bash          per-test sandbox, fixtures, fake API helpers
    ├── fixtures/bin/curl     fake curl: canned API responses, no network
    └── *.bats                unit + end-to-end tests
```

```bash
# Lint (same as CI)
shellcheck github-backup.sh github-restore.sh lib/*.sh \
  tests/helpers.bash tests/fixtures/bin/curl tests/*.bats

# Test (macOS: brew install bats-core · Debian/Ubuntu: apt-get install bats)
bats tests/
```

The suite runs offline. The backup script is exercised end to end against a
fake `curl` and `file://` repositories, and restores push to real local bare
repos. CI runs ShellCheck, actionlint, and the suite on Ubuntu (bash 5, GNU
tar) and macOS (bash 3.2, bsdtar), and uploads ShellCheck results to code
scanning as SARIF. Actions are SHA-pinned and kept current by Dependabot.

See [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.

## License

[MIT](LICENSE) © 2026 Myles Agnew.
