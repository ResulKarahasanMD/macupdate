# macupdate

One command that updates and maintains a macOS developer machine: system updates, Mac App Store,
Homebrew, language toolchains (Node, Python, Rust, Ruby, Go and more), editors, optional cleanup,
and a health report. A single Bash script with a real `--dry-run`, per-module status, JSON output
and conservative defaults.

## What it does

A single Bash script. Modules are split into groups; a default run only runs the `core` group.

| Group | Modules | How to enable |
|---|---|---|
| `doctor` | installation, permission and health checks | `--doctor` |
| `core` | softwareupdate, mas, brew, node, python, rust, ruby, go, docker, cache, brew-services | default |
| `extended` | deno, flutter, haskell, composer, asdf, mise, swift, gcloud, aws, az, heroku, dotnet, pyenv, krew, helm | `--extended` |
| `editors` | vscode, vscode-insiders, cursor, windsurf, neovim, tmux, omz, fzf | `--editors` |
| `deep-clean` | browser-cache, app-cache, mail-downloads, ios-backups, system-logs | `--deep-clean` (asks for confirmation) |
| `ollama` | ollama | `--ollama-update` |
| `repos` | `fetch` and fast-forward only in repositories | `--repos [path]` |
| `audit` | audit-unmanaged, audit-broken-casks, audit-duplicates, audit-orphans | `--audit` |
| `inventory` | inventory | `--inventory [path]` |

Modules for tools that are not installed are skipped.

## Installation

Requirements: macOS and Bash 4.3 or later (`brew install bash`; if the script is started with the system's 3.2,
it relaunches itself with Homebrew's Bash).

```bash
install -m 755 macupdate /usr/local/bin/macupdate   # or another directory on your PATH
macupdate --init-config                              # ~/.config/macupdate/config.sh
```

## Usage

```bash
macupdate                      # safe core updates
macupdate --report             # report without updating
macupdate --dry-run            # shows the commands it would run, runs none of them
macupdate --only brew,node     # selected modules
macupdate --list-modules
macupdate --all                # extended + editors + maintenance (deep-clean not included)
macupdate --json               # human summary + JSON file
```

All options are in the comment at the top of the script. The log and JSON are written under `~/.cache/macupdate/`.

Exit codes: `0` all good, `1` at least one module failed, `2` at least one module was left partial or a restart
is required, `64` usage error, `69` not macOS, `75` another macupdate is running.

## Safety principles

- `--dry-run` never runs a command that changes anything; it only runs read-only queries. The only things it writes are
  its own run records: under `~/.cache/macupdate/`, the log for that run, the `latest.log` link, and the lock that is
  removed when the run ends. Old logs are not deleted in a dry run.
- A default run does not delete caches; that requires `--maintenance` or `--aggressive-clean`.
- `deep-clean` asks for confirmation before deleting; without a terminal it does not delete unless `--yes` is given.
- conda is never touched; no `sudo gem` and no `chown`.
- `--repos` only does `git merge --ff-only`; it does not touch a repository that has changes, has no remote branch, or has diverged.

## Adapting it to your setup

Settings live in `~/.config/macupdate/config.sh` (`macupdate --init-config` writes a sample file):

- `GREEDY_EXCLUDE`: casks that are not updated even with `--greedy`. Empty by default; to add your own list, write
  a line such as `GREEDY_EXCLUDE+=(zoom slack)`.
- `MAS_SKIP_IDS`: Mac App Store app IDs to skip, for example `MAS_SKIP_IDS+=(1569813296)`.
- `BREW_NPM_GLOBALS`: when another manager's npm (Volta, nvm, fnm, asdf, mise) comes first on `PATH`, the `node`
  module also updates the global packages of Homebrew's `node` formula, using Homebrew's own npm and node. npm and
  corepack are left to `brew upgrade node`. On by default; `BREW_NPM_GLOBALS=0` turns it off.
- `REPOS_DIR` and `REPOS_BUCKETS`: which repositories `--repos` looks at. The default is the author's directory layout:
  the direct child repositories of the `public`, `private` and `clones` directories under `~/projects`. If the root has no
  subdirectories with these names, the root's direct child repositories are used; the root can also be given with `--repos <path>`.

## Tests

```bash
brew install bats-core
bats tests/macupdate.bats
```

Each test uses an isolated `HOME` and a `PATH` made up only of stub commands; it never touches the real system.

## License

[MIT](LICENSE).
