# claude-sbx

A macOS/Windows counterpart to [askldjd/claude-sandbox](https://github.com/askldjd/claude-sandbox), built on Docker [`sbx`](https://docs.docker.com/reference/cli/docker/sandbox/) instead of cloud-hypervisor + nftables. Same mental model, different plumbing.

Runs Claude Code inside a microVM with an egress allowlist, so you can use `--dangerously-skip-permissions` without giving the agent full access to your machine.

## Why

Same reasons as Alan's project (see his README for the full argument):

- `--dangerously-skip-permissions` is much less scary inside a VM
- Egress filtering reduces exfiltration surface
- Disposable sandbox: if the agent wrecks it, rebuild

Platform note: `sbx` runs on macOS and Windows. If you're on Linux with KVM, use Alan's version instead — it's the reference.

## How it works

- `sbx create shell <workspace-dir>` creates a microVM with `<workspace-dir>` bind-mounted at `/workspace`
- Agent commits land on host in real time via the bind-mount — **no GitHub auth needed inside the sandbox**. Host handles `git push` and `gh pr create` afterward using its existing auth
- `sbx policy` applies the allowlist as L7 HTTP filtering
- `~/.claude` and (optionally) your Obsidian vault are copy-ins (sbx can't bind-mount arbitrary additional paths, so we accept the compromise) — agent reads host-like config but any mutations stay inside the VM

## Prerequisites

- macOS or Windows, with Docker Desktop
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

One command. Applies egress policy, creates the sandbox, installs Claude Code (pinned version for the auth paste-bug workaround), installs the tool belt (terraform, ruff, tflint, etc.), copies in `~/.claude` and the Obsidian vault, translates the memory path, trims MCP config.

### Work in it

```bash
# drop into a bash shell
./claude-sbx.sh shell

# or launch Claude Code directly with configured model + flags
./claude-sbx.sh run
# first message to the agent: /effort max
```

The agent's branch + commits land in `~/work/science-cloud` on your host in real time.

### Push the work from host

When the agent is done:

```bash
cd ~/work/science-cloud
git push origin tl/scp-1702-account-json-schema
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

| Command            | What it does                                                  |
| ------------------ | ------------------------------------------------------------- |
| `start`            | Create sandbox, install tools, copy host config, apply policy |
| `stop`             | Destroy sandbox                                               |
| `shell`            | Drop into bash inside the sandbox                             |
| `run`              | Launch Claude Code inside the sandbox                         |
| `reload-allowlist` | Re-apply `config/allowlist.txt` to `sbx policy`               |
| `status`           | Show sandbox + policy state                                   |

## Config

- `config/config.sh` — defaults (VM name, workspace path, mounts, Claude Code version, model, MCP set)
- `config/config.local.sh` — .gitignored overrides, takes precedence
- `config/allowlist.txt` — egress allowlist
- `config/packages.txt` — apt/pip/npm tool belt

## Known limitations

- sbx only bind-mounts one directory at VM create time (the `<path>` arg). Additional host paths are copy-ins, which is mutable inside the VM (host originals aren't touched — but the agent could write anywhere inside its copy)
- The pinned Claude Code version (`2.1.104`) is a workaround for the paste bug in `/login` on newer versions. Once [anthropics/claude-code#47669](https://github.com/anthropics/claude-code/issues/47669) is resolved, remove the pin
- No Linux support. Use [askldjd/claude-sandbox](https://github.com/askldjd/claude-sandbox)

## Acknowledgements

Design mirrors Alan Ning's [askldjd/claude-sandbox](https://github.com/askldjd/claude-sandbox) — the interface, the `config.sh` / `allowlist.txt` / subcommand layout, the read-only-ish host config pattern. His Linux-native version is the real reference; this is just a macOS translation.
