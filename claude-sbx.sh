#!/usr/bin/env bash
# claude-sbx -- run Claude Code inside a Docker sbx microVM with an egress allowlist.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config/config.sh
source "${REPO_ROOT}/config/config.sh"

mkdir -p "$RUNTIME_DIR"

usage() {
  cat <<EOF
Usage: $(basename "$0") <command>

Commands:
  start              Provision Claude-ready sandbox (policy + VM + Claude Code + seed ~/.claude)
  stop               Destroy sandbox
  shell              Drop into bash inside the sandbox (launch claude yourself)
  sync-config        Re-copy ~/.claude + ~/.claude.json into the sandbox
  reload-allowlist   Re-apply config/allowlist.txt to sbx policy
  status             Show sandbox + policy state

Config:      config/config.sh  (override in config/config.local.sh)
Allowlist:   config/allowlist.txt
EOF
}

log()  { echo "[claude-sbx] $*"; }
warn() { echo "[claude-sbx] WARN: $*" >&2; }
die()  { echo "[claude-sbx] ERROR: $*" >&2; exit 1; }

require_tools() {
  command -v sbx >/dev/null || die "sbx not installed. brew install docker/tap/sbx"
  command -v npm >/dev/null || die "npm not installed on host (needed to pack Claude Code tarball)"
}

sandbox_exists() {
  sbx ls 2>/dev/null | awk 'NR>1 {print $1}' | grep -Fxq "$SANDBOX_NAME"
}

# sbx has no `cp` subcommand. sbx bind-mounts the workspace at the SAME path
# inside the VM as on host, so copying into ${WORKSPACE_HOST}/.claude-sbx-staging/
# makes the file visible inside the VM at the identical path.
STAGING="${WORKSPACE_HOST}/.claude-sbx-staging"

_stage_file() {
  local src="$1"
  mkdir -p "$STAGING"
  local base
  base="$(basename "$src")"
  cp "$src" "$STAGING/$base"
  echo "$STAGING/$base"
}

_stage_cleanup() {
  rm -rf "$STAGING" 2>/dev/null || true
}

# sbx exec starts the container if stopped and appears to stop it again when
# the command finishes. Back-to-back execs race each other. Wrap each exec
# with a tiny settle + retry.
_sbx_exec() {
  local tries=0 max=4
  while :; do
    if sbx exec "$@"; then
      return 0
    fi
    tries=$((tries + 1))
    [ "$tries" -ge "$max" ] && return 1
    sleep 3
  done
}

#############################################
# Egress policy
#############################################
apply_policy() {
  log "applying egress policy from $ALLOWLIST_FILE"
  # Set default to deny-all. Errors "default policy is already set" on
  # repeat runs -- safe to ignore; we only need deny-all to be the baseline.
  # NOTE: we intentionally do NOT run `sbx policy reset --force` here -- it
  # restarts the daemon and unsets the default, then every sbx command hangs
  # on an interactive TUI. Reset manually + re-pick Locked Down if you need
  # to wipe stale rules.
  sbx policy set-default deny-all 2>/dev/null || true

  local domains=()
  while IFS= read -r line; do
    line="${line%%#*}"
    line="$(echo "$line" | tr -d '[:space:]')"
    [ -z "$line" ] && continue
    # If the line already has a port suffix keep it as-is, otherwise leave
    # unbounded (sbx: "optional port suffixes" -- no port = any port allowed).
    domains+=("${line}")
  done < "$ALLOWLIST_FILE"

  if [ ${#domains[@]} -gt 0 ]; then
    local joined
    joined="$(IFS=,; echo "${domains[*]}")"
    sbx policy allow network "$joined"
  fi
  log "  ${#domains[@]} domains allowed"
}

#############################################
# Workspace
#############################################
ensure_workspace() {
  if [ ! -d "$WORKSPACE_HOST" ]; then
    log "creating workspace dir: $WORKSPACE_HOST"
    mkdir -p "$WORKSPACE_HOST"
  fi
}

#############################################
# Claude Code install
#############################################
install_claude_code() {
  local version="${CLAUDE_CODE_VERSION}"
  if [ "$version" = "latest" ]; then
    log "resolving latest claude-code version from npm..."
    version=$(npm view @anthropic-ai/claude-code version 2>/dev/null)
    [ -z "$version" ] && die "couldn't resolve latest claude-code version"
    log "  → ${version}"
  fi

  local pkg_dir="/tmp"
  local tarball="${pkg_dir}/anthropic-ai-claude-code-${version}.tgz"

  if [ ! -f "$tarball" ]; then
    log "packing claude-code@${version} on host..."
    (cd "$pkg_dir" && npm pack "@anthropic-ai/claude-code@${version}" >/dev/null)
  fi

  log "installing claude-code@${version} in sandbox..."
  local guest_tgz
  guest_tgz=$(_stage_file "$tarball")
  _sbx_exec -u root "$SANDBOX_NAME" -- bash -lc "
    set -e
    npm install -g '${guest_tgz}'
    rm -f /home/agent/.local/bin/claude 2>/dev/null || true
    mkdir -p /home/agent/.local/bin
    ln -sf /usr/local/share/npm-global/bin/claude /home/agent/.local/bin/claude 2>/dev/null || true
    chown -h agent:agent /home/agent/.local/bin/claude 2>/dev/null || true
    claude --version
  "
}

#############################################
# Persistent env (non-secret only)
#############################################
# /etc/profile.d/*.sh is the canonical spot for bash -l login env on Linux --
# guaranteed to be sourced by `sbx run ... bash -lc` in cmd_run / cmd_shell.
install_persistent_env() {
  log "writing /etc/profile.d/claude-sbx.sh (non-secret)..."
  _sbx_exec -u root "$SANDBOX_NAME" -- bash -c "cat > /etc/profile.d/claude-sbx.sh <<'EOF'
# non-secret sandbox env -- no tokens, no keys
unset ANTHROPIC_API_KEY
export NO_PROXY=\"localhost,127.0.0.1,::1,api.anthropic.com,auth.anthropic.com,claude.ai,statsig.anthropic.com,sentry.io\"
export no_proxy=\$NO_PROXY

# Override TERM if the host propagated a value the sandbox's terminfo
# database doesn't know (Kitty, WezTerm, Alacritty direct modes, etc.).
# xterm-256color is almost universally recognized and renders fine.
if ! infocmp \"\${TERM:-}\" >/dev/null 2>&1; then
  export TERM=xterm-256color
fi
EOF
chmod +x /etc/profile.d/claude-sbx.sh"
}

#############################################
# Copy host Claude config into sandbox
#############################################
copy_host_config() {
  local staging="${RUNTIME_DIR}/staging"
  rm -rf "$staging"
  mkdir -p "$staging"

  for target in "${COPY_TARGETS[@]}"; do
    IFS=':' read -r tag host_path guest_path <<< "$target"

    if [ ! -e "$host_path" ]; then
      warn "skip $tag -- not on host: $host_path"
      continue
    fi

    local tgz="${staging}/${tag}.tgz"
    log "packing $tag ($host_path)..."

    local parent base
    parent="$(dirname "$host_path")"
    base="$(basename "$host_path")"

    if [ -d "$host_path" ]; then
      tar -czf "$tgz" -C "$parent" "$base" \
        --exclude="${base}/projects/*/tool-results" \
        --exclude="${base}/projects/*/output" \
        --exclude="${base}/todos" \
        --exclude="${base}/shell-snapshots" \
        --exclude="${base}/statsig" \
        --exclude="${base}/ide" \
        --exclude="${base}/.obsidian/workspace*" \
        --exclude="${base}/.trash" 2>/dev/null || \
      tar -czf "$tgz" -C "$parent" "$base"
    else
      tar -czf "$tgz" -C "$parent" "$base"
    fi

    log "staging $tag into sandbox..."
    local guest_tgz
    guest_tgz=$(_stage_file "$tgz")

    _sbx_exec -u root "$SANDBOX_NAME" -- bash -c "
      set -e
      mkdir -p \"\$(dirname '${guest_path}')\"
      rm -rf '${guest_path}'
      tar -xzf '${guest_tgz}' -C /tmp/
      if [ -e '/tmp/${base}' ]; then
        mv '/tmp/${base}' '${guest_path}'
      fi
      chown -R agent:agent '${guest_path}' 2>/dev/null || true
    "
  done

  translate_memory_path
  trim_mcp
  strip_hooks
}

#############################################
# Memory path translation
#############################################
translate_memory_path() {
  if [ -z "${HOST_MEMORY_ENCODED}" ] || [ -z "${GUEST_MEMORY_ENCODED}" ]; then
    log "memory path translation: skipped (HOST_MEMORY_ENCODED/GUEST_MEMORY_ENCODED unset)"
    return 0
  fi
  log "translating memory: ${HOST_MEMORY_ENCODED} -> ${GUEST_MEMORY_ENCODED}"
  _sbx_exec -u root "$SANDBOX_NAME" -- bash -c "
    set -e
    src=/home/agent/.claude/projects/${HOST_MEMORY_ENCODED}
    dst=/home/agent/.claude/projects/${GUEST_MEMORY_ENCODED}
    if [ -d \"\$src\" ] && [ ! -d \"\$dst\" ]; then
      cp -r \"\$src\" \"\$dst\"
      chown -R agent:agent \"\$dst\" 2>/dev/null || true
    fi
  "
}

#############################################
# Trim MCP servers in ~/.claude.json
#############################################
trim_mcp() {
  local keep_json="[]"
  if [ ${#MCP_KEEP[@]} -gt 0 ]; then
    local parts=()
    for m in "${MCP_KEEP[@]}"; do parts+=("\"${m}\""); done
    keep_json="[$(IFS=,; echo "${parts[*]}")]"
  fi
  log "trimming MCP servers (keeping: ${MCP_KEEP[*]:-none})"

  # Write the script to a file so _sbx_exec's retry loop has input to re-read.
  # Stdin-via-heredoc gets consumed by the first attempt; retries would see empty input.
  local script="${RUNTIME_DIR}/trim-mcp.py"
  cat > "$script" <<'PY'
import json, pathlib, sys
keep = set(json.loads(sys.argv[1]))
p = pathlib.Path('/home/agent/.claude.json')
if not p.exists():
    print('  .claude.json not present, skipping'); sys.exit(0)
data = json.loads(p.read_text())
before = list(data.get('mcpServers', {}).keys())
data['mcpServers'] = {k: v for k, v in data.get('mcpServers', {}).items() if k in keep}
p.write_text(json.dumps(data, indent=2))
print(f'  kept: {list(data["mcpServers"].keys())} (was: {before})')
PY
  local guest_script
  guest_script=$(_stage_file "$script")

  # Non-fatal: MCP trim is a nice-to-have. If it fails, the agent just sees
  # some MCPs that can't reach their backends (loud but harmless). User can
  # re-run sync-config later.
  if ! _sbx_exec -u root "$SANDBOX_NAME" -- python3 "$guest_script" "$keep_json"; then
    warn "MCP trim failed; continuing. Re-run 'sync-config' to retry."
  fi
}

#############################################
# Strip hooks from copied settings.json
#############################################
# Host hooks (stop-hook, pre-tool-use, etc.) are session-management plumbing
# that assumes host paths + host git state. Inside the sbx they either fail
# silently or (worse) emit systemMessages that Claude reads as new
# instructions, producing infinite stop-restart loops. Strip them.
strip_hooks() {
  log "stripping hooks from copied settings.json..."
  local script="${RUNTIME_DIR}/strip-hooks.py"
  cat > "$script" <<'PY'
import json, pathlib
changed = False
for name in ('settings.json', 'settings.local.json'):
    p = pathlib.Path('/home/agent/.claude') / name
    if not p.exists():
        continue
    try:
        data = json.loads(p.read_text())
    except Exception as e:
        print(f'  {name}: parse failed, skipping ({e})'); continue
    if 'hooks' in data:
        removed = list(data['hooks'].keys())
        del data['hooks']
        p.write_text(json.dumps(data, indent=2))
        print(f'  {name}: removed hooks ({removed})')
        changed = True
    else:
        print(f'  {name}: no hooks to strip')
if not changed:
    print('  nothing changed')
PY
  local guest_script
  guest_script=$(_stage_file "$script")
  if ! _sbx_exec -u root "$SANDBOX_NAME" -- python3 "$guest_script"; then
    warn "hook strip failed; continuing. Re-run 'sync-config' to retry."
  fi
}

#############################################
# Subcommands
#############################################
cmd_start() {
  require_tools
  ensure_workspace

  log "--- [1/5] egress policy"
  apply_policy

  log "--- [2/5] create sandbox (workspace bind-mounted: ${WORKSPACE_HOST})"
  if sandbox_exists; then
    log "sandbox '${SANDBOX_NAME}' already exists, skipping create"
  else
    sbx create shell "$WORKSPACE_HOST" --name "$SANDBOX_NAME"
  fi

  log "--- [3/5] install Claude Code (${CLAUDE_CODE_VERSION})"
  install_claude_code

  log "--- [4/5] persistent env"
  install_persistent_env

  log "--- [5/5] seed Claude config (~/.claude + ~/.claude.json)"
  copy_host_config

  _stage_cleanup

  cat <<EOF

Sandbox '${SANDBOX_NAME}' ready.

Enter the sandbox:
  $(basename "$0") shell

Inside, launch Claude (copy-paste):
  cd ${WORKSPACE_HOST} && claude --model '${CLAUDE_MODEL}' ${CLAUDE_FLAGS}

Workspace (bind-mounted, live on host): ${WORKSPACE_HOST}  <->  ${WORKSPACE_HOST} (same path inside VM)

Other ops:
  $(basename "$0") sync-config       # refresh ~/.claude inside the VM
  $(basename "$0") reload-allowlist  # re-apply egress policy
  $(basename "$0") status / stop
EOF
}

cmd_stop() {
  require_tools
  if sandbox_exists; then
    log "destroying sandbox '${SANDBOX_NAME}'..."
    sbx rm "$SANDBOX_NAME"
  else
    log "sandbox '${SANDBOX_NAME}' not present"
  fi
}

cmd_shell() {
  require_tools
  sandbox_exists || die "sandbox '${SANDBOX_NAME}' not running. Run: $(basename "$0") start"
  exec sbx run "$SANDBOX_NAME"
}

cmd_reload_allowlist() {
  require_tools
  apply_policy
}

cmd_sync_config() {
  require_tools
  sandbox_exists || die "sandbox '${SANDBOX_NAME}' not running. Run: $(basename "$0") start"
  copy_host_config
  _stage_cleanup
}

cmd_status() {
  require_tools
  echo "--- sandboxes ---"
  sbx ls 2>&1 || true
  echo ""
  echo "--- policy ---"
  sbx policy ls 2>&1 || true
}

main() {
  local cmd="${1:-}"
  [ -n "${1:-}" ] && shift
  case "$cmd" in
    start)             cmd_start "$@" ;;
    stop)              cmd_stop "$@" ;;
    shell)             cmd_shell "$@" ;;
    reload-allowlist)  cmd_reload_allowlist "$@" ;;
    sync-config)       cmd_sync_config "$@" ;;
    status)            cmd_status "$@" ;;
    ""|-h|--help)      usage ;;
    *)                 echo "Unknown command: $cmd" >&2; usage; exit 1 ;;
  esac
}

main "$@"
