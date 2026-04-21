#!/usr/bin/env bash
# claude-sbx configuration
# Defaults. Override any of these in config/config.local.sh (gitignored).
# shellcheck disable=SC2034  # sourced by claude-sbx.sh, vars used there

# --- Sandbox identity ---
SANDBOX_NAME="claude-sbx"

# --- Resolve real user home ---
REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME="${HOME}"

# --- Paths ---
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME_DIR="${REPO_ROOT}/run"

# Where code lives on host (bind-mounted into the VM at the same path)
WORKSPACE_HOST="${WORKSPACE_HOST:-$REAL_HOME/work}"

# Paths (relative to ~/.claude) to copy into the sandbox at /home/agent/.claude.
# Copy-in, not bind-mount -- the agent can mutate its copy, host is untouched.
# Keep this list tight: durable config only (behavior, skills, prompts).
# Ephemeral state (sessions, history, caches) is intentionally excluded.
CLAUDE_COPY_PATHS=(
  CLAUDE.md
  settings.json
  skills
  agents
  commands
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

# --- Allowlist ---
ALLOWLIST_FILE="${REPO_ROOT}/config/allowlist.txt"

# --- Local overrides (gitignored) ---
if [ -f "${REPO_ROOT}/config/config.local.sh" ]; then
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/config/config.local.sh"
fi
