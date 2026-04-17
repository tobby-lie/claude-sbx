#!/usr/bin/env bash
# claude-sbx configuration
# Defaults. Override any of these in config/config.local.sh (gitignored).

# --- Sandbox identity ---
SANDBOX_NAME="claude-sbx"

# --- Resolve real user home ---
REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="${HOME}"

# --- Paths ---
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME_DIR="${REPO_ROOT}/run"

# Where code lives on host (bind-mounted into the VM at /workspace)
WORKSPACE_HOST="${WORKSPACE_HOST:-$REAL_HOME/work}"

# Host config to copy into the VM. One per line: "TAG:host_path:guest_path"
# Copy-in, not bind-mount -- agent can mutate its copy, host originals untouched.
# Set COPY_TARGETS to empty in config.local.sh to skip everything.
COPY_TARGETS=(
  "CLAUDE_CONFIG:$REAL_HOME/.claude:/home/agent/.claude"
  "CLAUDE_JSON:$REAL_HOME/.claude.json:/home/agent/.claude.json"
  "VAULT:$REAL_HOME/Documents/Obsidian/science-cloud:/home/agent/Documents/Obsidian/science-cloud"
)

# --- Claude Code version ---
# Pinned for the /login paste-bug workaround. Issue anthropics/claude-code#47669
# was closed 2026-04-16; unclear whether a fix shipped or it was duplicated.
# Override in config.local.sh to try a newer version:
#   CLAUDE_CODE_PIN_VERSION="2.1.110"
CLAUDE_CODE_PIN_VERSION="2.1.104"

# --- Launch config ---
CLAUDE_MODEL="claude-opus-4-7[1m]"
CLAUDE_FLAGS="--dangerously-skip-permissions"

# --- MCP servers to keep in ~/.claude.json after copy-in ---
# Others get stripped so they don't try to reach unreachable backends.
# Set to () to disable all MCP.
MCP_KEEP=(notion)

# --- Memory path translation ---
# Claude Code encodes the project cwd into the memory directory name.
# We copy memory from the host-cwd-encoded path to the guest-cwd-encoded path
# so auto-memory still works inside the VM.
HOST_MEMORY_ENCODED="${HOST_MEMORY_ENCODED:-}"
GUEST_MEMORY_ENCODED="${GUEST_MEMORY_ENCODED:-}"

# --- Vault symlink target (inside VM) ---
# If the vault has a context/memory symlink pointing at the host memory path,
# we'll replace it with one pointing at the translated path.
VAULT_MEMORY_SYMLINK_SOURCE="${VAULT_MEMORY_SYMLINK_SOURCE:-}"

# --- Allowlist + packages ---
ALLOWLIST_FILE="${REPO_ROOT}/config/allowlist.txt"
PACKAGES_FILE="${REPO_ROOT}/config/packages.txt"

# --- Local overrides (gitignored) ---
if [ -f "${REPO_ROOT}/config/config.local.sh" ]; then
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/config/config.local.sh"
fi
