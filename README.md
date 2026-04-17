# claude-sbx

Run Claude Code inside a Docker [`sbx`](https://docs.docker.com/reference/cli/docker/sandbox/) microVM with an egress allowlist. Makes `--dangerously-skip-permissions` a lot less scary: the agent has a disposable VM to work in and a hostname allowlist limits what it can reach.

## Why

- `--dangerously-skip-permissions` is useful — without it, alert fatigue kicks in and you end up approving everything anyway. With it and no isolation, the agent has pretty free rein on your machine. A VM closes that gap
- Egress filtering reduces the exfiltration surface. The agent can reach the Anthropic API and whatever registries you explicitly allow, not arbitrary hosts
- Disposable sandbox: if the agent wrecks it, rebuild. Host files aren't touched except through the one bind-mount you control

## How it works

- `sbx create shell <workspace-dir>` creates a microVM with `<workspace-dir>` bind-mounted at the same path inside the VM
- Agent edits in the workspace land on host in real time via the bind-mount — **no GitHub auth needed inside the sandbox**. Host owns `git push` / `gh pr create`
- `sbx policy` applies the allowlist as L7 HTTP filtering
- `start` seeds `~/.claude` + `~/.claude.json` into the sandbox so your CLAUDE.md, skills, agents, memory, and MCP config are there when Claude launches. Anything else the agent needs at run-time, it installs in-sandbox (`apt`, `pip`, `npm`)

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

Applies egress policy, creates the sandbox, installs Claude Code (pinned to work around the `/login` paste bug), writes non-secret env (`NO_PROXY`, `unset ANTHROPIC_API_KEY`) to `/etc/profile.d/claude-sbx.sh`, and seeds your `~/.claude` + `~/.claude.json` (with a memory-path fixup and MCP trim). Claude is ready to work when this finishes.

If you change `~/.claude` on host and want the sandbox to pick it up mid-run:

```bash
./claude-sbx.sh sync-config
```

### Work in it

```bash
# drop into a bash shell
./claude-sbx.sh shell

# or launch Claude Code directly with configured model + flags
./claude-sbx.sh run
```

Agent edits land in `$WORKSPACE_HOST` on host in real time via the bind-mount. `git push` / `gh pr create` happen from host afterward (the sandbox has no GitHub auth).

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

| Command            | What it does                                                          |
| ------------------ | --------------------------------------------------------------------- |
| `start`            | Provision Claude-ready sandbox (policy + VM + Claude Code + ~/.claude) |
| `stop`             | Destroy sandbox                                                       |
| `shell`            | Drop into bash inside the sandbox                                     |
| `run`              | Launch Claude Code inside the sandbox                                 |
| `sync-config`      | Re-copy `~/.claude` + `~/.claude.json` into the sandbox               |
| `reload-allowlist` | Re-apply `config/allowlist.txt` to `sbx policy`                       |
| `status`           | Show sandbox + policy state                                           |

## Layout

- `config/config.sh` — defaults (VM name, workspace path, COPY_TARGETS, Claude Code version, model, MCP keep list)
- `config/config.local.sh` — .gitignored overrides, takes precedence
- `config/allowlist.txt` — egress allowlist

## Known limitations

- `sbx` bind-mounts one directory at VM create time (the `<path>` arg) and has no `cp` subcommand. The orchestrator uses a `.claude-sbx-staging/` dir inside the workspace to get files into the VM (since it's visible at the same path on both sides).
- Claude Code is pinned to `2.1.104` to work around the `/login` paste bug in newer versions. Override via `CLAUDE_CODE_PIN_VERSION` in `config.local.sh` if [anthropics/claude-code#47669](https://github.com/anthropics/claude-code/issues/47669) has a fix that suits you.
