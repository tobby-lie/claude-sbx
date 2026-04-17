# claude-sbx

Run Claude Code inside a Docker [`sbx`](https://docs.docker.com/reference/cli/docker/sandbox/) microVM with an egress allowlist. Makes `--dangerously-skip-permissions` a lot less scary: the agent has a disposable VM to work in and a hostname allowlist limits what it can reach.

## Why

- `--dangerously-skip-permissions` is useful — without it, alert fatigue kicks in and you end up approving everything anyway. With it and no isolation, the agent has pretty free rein on your machine. A VM closes that gap
- Egress filtering reduces the exfiltration surface. The agent can reach the Anthropic API and whatever registries you explicitly allow, not arbitrary hosts
- Disposable sandbox: if the agent wrecks it, rebuild. Host files aren't touched except through the one bind-mount you control

## How it works

- `sbx create shell <workspace-dir>` creates a microVM with `<workspace-dir>` bind-mounted at the same path inside the VM
- Agent edits land on host in real time via the bind-mount — **no GitHub auth needed inside the sandbox**. Host handles `git push` and `gh pr create` afterward using its existing auth
- `sbx policy` applies the allowlist as L7 HTTP filtering
- Default start is deliberately minimal: just Claude Code + a near-vanilla Ubuntu image. The agent installs what it needs (`apt`, `pip`, `npm`) inside the sandbox. Formatters and linters run on host after the session, not inside the VM

## The narrow slice

The sandbox captures **substance work** — writing code, running tests, iterating on logic. Anything that touches shared state happens on the host with your eyes on it:

- `git commit` / `git push` / `gh pr create` → host
- `make format` / `ruff format` / `prettier --write` → host
- Approving changes → host

When the agent stops, `./claude-sbx.sh wrap` prints the workspace state and any `SBX-REPORT.md` the agent left, so you pick up the handoff cleanly.

## Prerequisites

- Docker Desktop on macOS
- `sbx` CLI:
  ```bash
  brew install docker/tap/sbx
  sbx login
  ```
- Node + npm on host (to fetch the pinned Claude Code tarball)
- A workspace dir on host (default `~/work`, override in `config.local.sh`). Clone whatever repo the agent will work on into it before `start`

## Setup

```bash
git clone https://github.com/tobby-lie/claude-sbx ~/Documents/claude-sbx
cd ~/Documents/claude-sbx
cp config/config.local.sh.example config/config.local.sh  # optional overrides
# edit config.local.sh if you want non-default paths or MCP set
```

## Usage

### Put code in the workspace (one-time per experiment)

```bash
mkdir -p ~/work
cd ~/work
git clone https://github.com/manifoldai/science-cloud.git   # uses host GitHub auth
cd science-cloud
git checkout -b tl/scp-1702-account-json-schema
```

### Boot the sandbox

```bash
./claude-sbx.sh start
```

Applies egress policy, creates the sandbox, installs Claude Code (pinned to work around the `/login` paste bug), writes the non-secret env (`NO_PROXY`, `unset ANTHROPIC_API_KEY`) to `/etc/profile.d/claude-sbx.sh`. That's it.

### Brief the agent

Copy a brief from `briefs/` and paste it as the first message after `/effort max`:

```bash
./claude-sbx.sh run
# first message:  /effort max
# second message: <paste from briefs/handoff.md.example with SCOPE filled in>
```

The brief tells the agent the rules for this run (no commits, no formatters, leave `SBX-REPORT.md` at the end).

### Work in it

```bash
# drop into a bash shell
./claude-sbx.sh shell

# or launch Claude Code directly with configured model + flags
./claude-sbx.sh run
```

Agent edits land in `~/work/<repo>` on host in real time.

### Wrap the session (handoff to host)

When the agent stops, ask the host for the state summary:

```bash
./claude-sbx.sh wrap
```

Prints, for every git repo under `$WORKSPACE_HOST`:

- Current branch + any tracking base
- `git status` (uncommitted changes)
- Commits since base + diff stat
- Contents of `SBX-REPORT.md` if the agent left one

Use that as the input for your host-side pass: review, format, commit, push, PR.

### Push the work from host

```bash
cd ~/work/<repo>
# host-side: format, lint, review
make format
git diff
git add -p
git commit -m "..."
git push
gh pr create ...
```

### When you're done

```bash
./claude-sbx.sh stop
```

## Allowlist

One domain per line in `config/allowlist.txt`, `#` for comments. **GitHub is intentionally excluded** — host handles git remote ops. After editing:

```bash
./claude-sbx.sh reload-allowlist
```

## Commands

| Command            | What it does                                             |
| ------------------ | -------------------------------------------------------- |
| `start`            | Create sandbox, install Claude Code, apply egress policy |
| `stop`             | Destroy sandbox                                          |
| `shell`            | Drop into bash inside the sandbox                        |
| `run`              | Launch Claude Code inside the sandbox                    |
| `wrap`             | Summarize workspace state for host-side follow-up        |
| `reload-allowlist` | Re-apply `config/allowlist.txt` to `sbx policy`          |
| `status`           | Show sandbox + policy state                              |

Optional (run after `start` only when you need more than the minimal image):

| Command         | What it does                                                 |
| --------------- | ------------------------------------------------------------ |
| `install-tools` | Install `terraform` + apt/pip/npm packages from packages.txt |
| `sync-config`   | Copy `~/.claude` + `~/.claude.json` + vault into the sandbox |

## Layout

- `config/config.sh` — defaults (VM name, workspace path, Claude Code version, model)
- `config/config.local.sh` — .gitignored overrides, takes precedence
- `config/allowlist.txt` — egress allowlist
- `config/packages.txt` — minimal apt/pip/npm list (agent installs more as needed)
- `briefs/*.md` — agent brief templates (copy into the session as first message)

## Known limitations

- `sbx` bind-mounts one directory at VM create time (the `<path>` arg) and has no `cp` subcommand. The orchestrator uses a `.claude-sbx-staging/` dir inside the workspace to get files into the VM (since it's visible at the same path on both sides).
- Claude Code is pinned to `2.1.104` to work around the `/login` paste bug in newer versions. Override via `CLAUDE_CODE_PIN_VERSION` in `config.local.sh` if [anthropics/claude-code#47669](https://github.com/anthropics/claude-code/issues/47669) has a fix that suits you.
