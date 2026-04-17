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
# Default: just the Claude config. Set COPY_TARGETS=() in config.local.sh
# for a vanilla sandbox, or append your own paths.
COPY_TARGETS=(
  "CLAUDE_CONFIG:$REAL_HOME/.claude:/home/agent/.claude"
  "CLAUDE_JSON:$REAL_HOME/.claude.json:/home/agent/.claude.json"
)

# --- Claude Code version ---
# "latest" resolves to npm's latest tag at install time. Pin to a specific
# version in config.local.sh if you hit the /login paste bug (fixed in newer
# versions per anthropics/claude-code#47669) or want reproducibility:
#   CLAUDE_CODE_VERSION="2.1.104"
CLAUDE_CODE_VERSION="latest"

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

# --- Allowlist ---
ALLOWLIST_FILE="${REPO_ROOT}/config/allowlist.txt"

# --- Local overrides (gitignored) ---
if [ -f "${REPO_ROOT}/config/config.local.sh" ]; then
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/config/config.local.sh"
fi
