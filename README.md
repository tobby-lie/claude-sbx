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
- `start` seeds `/home/agent/.claude` with just the paths listed in `CLAUDE_COPY_PATHS` (CLAUDE.md, skills, agents, commands, settings.json by default) so your own config + skills are there when Claude launches. Nothing else copies over — the sandbox agent starts clean otherwise
- The default allowlist is minimal (Anthropic API + telemetry). Add what you need (`apt`, `pip`, `npm`, `github.com`, etc.) to `config/allowlist.txt` per workflow, then `./claude-sbx.sh reload-allowlist`

## Architecture

![claude-sbx architecture](docs/architecture.png)

`~/.claude` (selected paths only — see [What gets copied](#what-gets-copied-from-claude)) is copied into the VM as `/home/agent/.claude`. Your `~/work/` is bind-mounted at the same path inside. Anything the VM sends out is routed through `sbx proxy`, which enforces `config/allowlist.txt` — traffic to anything not listed is blocked. Host owns `git push` / `gh pr create`; the sandbox has no GitHub credentials.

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
# edit config.local.sh if you want non-default paths or a different copy list
```

## Usage

### Put code in the workspace (one-time per experiment)

```bash
mkdir -p ~/work
cd ~/work
git clone <your repo>   # uses host GitHub auth
cd <your repo>
git checkout -b my-feature-branch
```

### Boot the sandbox

```bash
./claude-sbx.sh start
```

Applies egress policy, creates the sandbox, installs Claude Code (pinned via `npm pack` to work around the `/login` paste bug), writes non-secret env (`NO_PROXY`, `unset ANTHROPIC_API_KEY`) to `/etc/profile.d/claude-sbx.sh`, and seeds `/home/agent/.claude` from your host `CLAUDE_COPY_PATHS`. Claude is ready to work when this finishes.

If you change `~/.claude` on host and want the sandbox to pick it up:

```bash
./claude-sbx.sh sync-config
```

### Work in it

```bash
./claude-sbx.sh shell
```

Inside, `start` prints the claude launch line — copy-paste:

```bash
cd $WORKSPACE_HOST && claude --model 'claude-opus-4-7[1m]' --dangerously-skip-permissions
```

Agent edits land in `$WORKSPACE_HOST` on host in real time via the bind-mount. `git push` / `gh pr create` happen from host afterward (the sandbox has no GitHub auth).

### When you're done

```bash
./claude-sbx.sh stop
```

## What gets copied from ~/.claude

By default, only the paths in `CLAUDE_COPY_PATHS`:

- `CLAUDE.md`
- `skills/`
- `agents/`
- `commands/`

Everything else is left on host — sessions, history, caches, plugins, MCP config, project memory, **and `settings.json`**.

**Why settings.json is excluded**: it commonly contains hooks, and any hook whose output is valid JSON (e.g. emitting `{"systemMessage": "..."}`) can be read by the sandboxed agent as a new instruction. A host Stop hook that fires inside the sandbox can cause an infinite stop-restart loop. Leaving settings.json out by default is safer. Your `permissions.*` rules don't matter inside the sandbox anyway — `--dangerously-skip-permissions` is set in `CLAUDE_FLAGS`.

If you want settings.json inside the sandbox and you've verified it has no hooks (or you've stripped them), append it in `config.local.sh`:

```bash
CLAUDE_COPY_PATHS+=(settings.json)
```

## Allowlist

One domain per line in `config/allowlist.txt`, `#` for comments. After editing:

```bash
./claude-sbx.sh reload-allowlist
```

## Commands

| Command            | What it does                                                             |
| ------------------ | ------------------------------------------------------------------------ |
| `start`            | Provision Claude-ready sandbox (policy + VM + Claude Code + seed config) |
| `stop`             | Destroy sandbox                                                          |
| `shell`            | Drop into bash inside the sandbox (launch `claude` yourself)             |
| `sync-config`      | Re-copy selected paths from `~/.claude` into the sandbox                 |
| `reload-allowlist` | Re-apply `config/allowlist.txt` to `sbx policy`                          |
| `status`           | Show sandbox + policy state                                              |

## Layout

- `config/config.sh` — defaults (VM name, workspace path, `CLAUDE_COPY_PATHS`, Claude Code version, model)
- `config/config.local.sh` — .gitignored overrides, takes precedence
- `config/allowlist.txt` — egress allowlist

## Known limitations

- `sbx` bind-mounts one directory at VM create time (the `<path>` arg) and has no `cp` subcommand. The orchestrator uses a `.claude-sbx-staging/` dir inside the workspace to get files into the VM (same path visible on both sides). Cleaned up after each `start` / `sync-config`.
- `CLAUDE_CODE_VERSION` defaults to `latest` (resolved at install time). Pin in `config.local.sh` if you hit the `/login` paste bug or want reproducibility. See [anthropics/claude-code#47669](https://github.com/anthropics/claude-code/issues/47669).
- Anything Claude writes to its in-sandbox `~/.claude` is thrown away on `stop` — it's copy-in, not bind-mounted. If you need persistent memory across sessions, this tool isn't it today.
