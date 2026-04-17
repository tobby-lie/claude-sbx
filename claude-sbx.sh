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
  start              Create sandbox, install Claude Code, apply egress policy
  stop               Destroy sandbox
  shell              Drop into bash inside the sandbox
  run                Launch Claude Code inside the sandbox (cd \$WORKSPACE_HOST first)
  wrap               Summarize workspace state after an agent session (for host-side follow-up)
  reload-allowlist   Re-apply config/allowlist.txt to sbx policy
  status             Show sandbox + policy state

Optional (run after start when you need more than the minimal image):
  install-tools      Install apt/pip/npm packages from config/packages.txt (+ terraform)
  sync-config        Copy ~/.claude + ~/.claude.json + vault into the sandbox

Briefs:      briefs/*.md              (templates to paste into the agent)
Config:      config/config.sh         (override in config/config.local.sh)
Allowlist:   config/allowlist.txt
Packages:    config/packages.txt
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
  sbx policy reset --force >/dev/null 2>&1 || true
  sbx policy set-default deny-all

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
# Claude Code install (pinned for paste-bug workaround)
#############################################
install_claude_code() {
  local pkg_dir="/tmp"
  local pack_name="anthropic-ai-claude-code-${CLAUDE_CODE_PIN_VERSION}.tgz"
  local tarball="${pkg_dir}/${pack_name}"

  if [ ! -f "$tarball" ]; then
    log "packing claude-code@${CLAUDE_CODE_PIN_VERSION} on host..."
    (cd "$pkg_dir" && npm pack "@anthropic-ai/claude-code@${CLAUDE_CODE_PIN_VERSION}" >/dev/null)
  fi

  log "installing claude-code@${CLAUDE_CODE_PIN_VERSION} in sandbox..."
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
EOF
chmod +x /etc/profile.d/claude-sbx.sh"
}

#############################################
# Tool belt bootstrap
#############################################
render_bootstrap() {
  local script="${RUNTIME_DIR}/bootstrap.sh"
  # Parse [apt] / [pip] / [npm] sections from packages.txt
  local apt_pkgs pip_pkgs npm_pkgs
  apt_pkgs=$(awk '/^\[apt\]/{f=1;next} /^\[/{f=0} f && NF && !/^#/' "$PACKAGES_FILE" | tr '\n' ' ')
  pip_pkgs=$(awk '/^\[pip\]/{f=1;next} /^\[/{f=0} f && NF && !/^#/' "$PACKAGES_FILE" | tr '\n' ' ')
  npm_pkgs=$(awk '/^\[npm\]/{f=1;next} /^\[/{f=0} f && NF && !/^#/' "$PACKAGES_FILE" | tr '\n' ' ')

  cat > "$script" <<BOOTSTRAP
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "[bootstrap] apt update + install..."
apt-get update -qq
apt-get install -y -qq ${apt_pkgs}

echo "[bootstrap] terraform 1.10.0..."
if ! command -v terraform >/dev/null; then
  apt-get install -y -qq unzip
  curl -fsSL -o /tmp/tf.zip https://releases.hashicorp.com/terraform/1.10.0/terraform_1.10.0_linux_amd64.zip
  unzip -o /tmp/tf.zip -d /usr/local/bin/ >/dev/null
fi

echo "[bootstrap] pip packages: ${pip_pkgs:-(none)}..."
if [ -n "${pip_pkgs}" ]; then
  pip3 install --break-system-packages ${pip_pkgs} 2>/dev/null || pip3 install ${pip_pkgs} || true
fi

echo "[bootstrap] npm packages: ${npm_pkgs:-(none)}..."
if [ -n "${npm_pkgs}" ]; then
  npm install -g ${npm_pkgs}
fi

echo "[bootstrap] done"
BOOTSTRAP
  echo "$script"
}

install_tools() {
  local script guest_script
  script=$(render_bootstrap)
  guest_script=$(_stage_file "$script")
  _sbx_exec -u root "$SANDBOX_NAME" -- bash "$guest_script"
}

#############################################
# Copy host config / vault into sandbox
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
  fix_vault_memory_symlink
  trim_mcp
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
# Vault symlink fix
#############################################
fix_vault_memory_symlink() {
  if [ -z "${VAULT_MEMORY_SYMLINK_SOURCE}" ] || [ -z "${GUEST_MEMORY_ENCODED}" ]; then
    return 0
  fi
  log "fixing vault memory symlink: ${VAULT_MEMORY_SYMLINK_SOURCE}"
  _sbx_exec -u root "$SANDBOX_NAME" -- bash -c "
    rm -f '${VAULT_MEMORY_SYMLINK_SOURCE}'
    ln -s /home/agent/.claude/projects/${GUEST_MEMORY_ENCODED}/memory '${VAULT_MEMORY_SYMLINK_SOURCE}' 2>/dev/null || true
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
  _sbx_exec -u root "$SANDBOX_NAME" -- python3 - "$keep_json" <<'PY'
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
}

#############################################
# Subcommands
#############################################
cmd_start() {
  require_tools
  ensure_workspace

  log "--- [1/4] egress policy"
  apply_policy

  log "--- [2/4] create sandbox (workspace bind-mounted: ${WORKSPACE_HOST})"
  if sandbox_exists; then
    log "sandbox '${SANDBOX_NAME}' already exists, skipping create"
  else
    sbx create shell "$WORKSPACE_HOST" --name "$SANDBOX_NAME"
  fi

  log "--- [3/4] install Claude Code ${CLAUDE_CODE_PIN_VERSION}"
  install_claude_code

  log "--- [4/4] persistent env"
  install_persistent_env

  _stage_cleanup

  cat <<EOF

Sandbox '${SANDBOX_NAME}' ready.

  shell:  $(basename "$0") shell
  run:    $(basename "$0") run
  status: $(basename "$0") status
  stop:   $(basename "$0") stop

Workspace (bind-mounted, live on host): ${WORKSPACE_HOST}  <->  ${WORKSPACE_HOST} (same path inside VM)

Base Ubuntu image comes with git + curl + python3 + make + jq. If the agent
needs more, it can install in-sandbox, or you can run one of:

  $(basename "$0") install-tools   # terraform + packages.txt
  $(basename "$0") sync-config     # ~/.claude + vault copy-in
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

cmd_run() {
  require_tools
  sandbox_exists || die "sandbox '${SANDBOX_NAME}' not running. Run: $(basename "$0") start"
  cat <<EOF
Launching Claude Code inside '${SANDBOX_NAME}'.
Model: ${CLAUDE_MODEL}
Flags: ${CLAUDE_FLAGS}

Tip: first message should be "/effort max" for max capability.
If nothing is cloned into ${WORKSPACE_HOST} yet, Claude will start in an empty /workspace.

EOF
  exec sbx run "$SANDBOX_NAME" -- bash -lc "cd '${WORKSPACE_HOST}' && exec claude --model '${CLAUDE_MODEL}' ${CLAUDE_FLAGS}"
}

cmd_reload_allowlist() {
  require_tools
  apply_policy
}

cmd_install_tools() {
  require_tools
  sandbox_exists || die "sandbox '${SANDBOX_NAME}' not running. Run: $(basename "$0") start"
  install_tools
  _stage_cleanup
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

#############################################
# State handoff: report workspace state for host-side follow-up
#############################################
_find_repos() {
  local repos=()
  if [ -d "$WORKSPACE_HOST/.git" ]; then
    repos+=("$WORKSPACE_HOST")
  fi
  while IFS= read -r -d '' git_dir; do
    repos+=("$(dirname "$git_dir")")
  done < <(find "$WORKSPACE_HOST" -mindepth 2 -maxdepth 2 -name ".git" -type d -print0 2>/dev/null)
  printf '%s\n' "${repos[@]}"
}

_report_repo() {
  local repo="$1"
  local rel="${repo#$WORKSPACE_HOST/}"
  [ "$rel" = "$repo" ] && rel="$(basename "$repo")"

  local branch default_base base
  branch="$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '<detached>')"

  # Figure out a reasonable base to diff against (origin/<branch> if tracked,
  # else main, else master). Empty string means "skip the diff section."
  base=""
  if git -C "$repo" rev-parse --verify --quiet "origin/${branch}" >/dev/null 2>&1; then
    base="origin/${branch}"
  elif git -C "$repo" rev-parse --verify --quiet "origin/main" >/dev/null 2>&1; then
    base="origin/main"
  elif git -C "$repo" rev-parse --verify --quiet "main" >/dev/null 2>&1; then
    base="main"
  elif git -C "$repo" rev-parse --verify --quiet "master" >/dev/null 2>&1; then
    base="master"
  fi

  echo "================================================================="
  echo "repo:   ${rel}"
  echo "path:   ${repo}"
  echo "branch: ${branch}"
  [ -n "$base" ] && echo "base:   ${base}"
  echo "================================================================="
  echo ""
  echo "--- working tree (uncommitted) ---"
  git -C "$repo" status -s || true
  echo ""

  if [ -n "$base" ]; then
    local ahead
    ahead="$(git -C "$repo" rev-list --count "${base}..HEAD" 2>/dev/null || echo 0)"
    if [ "$ahead" -gt 0 ]; then
      echo "--- commits since ${base} (${ahead}) ---"
      git -C "$repo" log --oneline "${base}..HEAD" || true
      echo ""
      echo "--- diff stat since ${base} ---"
      git -C "$repo" diff --stat "${base}...HEAD" || true
      echo ""
    fi
  fi

  if [ -f "${repo}/SBX-REPORT.md" ]; then
    echo "--- SBX-REPORT.md ---"
    cat "${repo}/SBX-REPORT.md"
    echo ""
  else
    echo "(no SBX-REPORT.md at repo root -- agent didn't leave a summary)"
    echo ""
  fi
}

cmd_wrap() {
  if [ ! -d "$WORKSPACE_HOST" ]; then
    die "workspace not found: ${WORKSPACE_HOST}"
  fi

  # macOS ships bash 3.2, no `mapfile`. Use a plain while-read loop.
  local repos=()
  while IFS= read -r line; do
    [ -n "$line" ] && repos+=("$line")
  done < <(_find_repos)

  if [ ${#repos[@]} -eq 0 ]; then
    warn "no git repos found at depth<=1 under ${WORKSPACE_HOST}"
    return 0
  fi

  echo ""
  echo "######  claude-sbx wrap  ######"
  echo "workspace: ${WORKSPACE_HOST}"
  echo "repos:     ${#repos[@]}"
  echo ""

  for repo in "${repos[@]}"; do
    _report_repo "$repo"
  done

  cat <<EOF
######  host-side next steps  ######

Review the diff, then commit with intent. Typical flow:
  cd <repo>
  git diff
  # run formatters/linters now (host):
  #   make format, ruff format, prettier --write, etc.
  git add -p
  git commit -m "..."
  git push
  gh pr create ...

Tear down when done:
  $(basename "$0") stop
EOF
}

main() {
  local cmd="${1:-}"
  [ -n "${1:-}" ] && shift
  case "$cmd" in
    start)             cmd_start "$@" ;;
    stop)              cmd_stop "$@" ;;
    shell)             cmd_shell "$@" ;;
    run)               cmd_run "$@" ;;
    wrap)              cmd_wrap "$@" ;;
    reload-allowlist)  cmd_reload_allowlist "$@" ;;
    install-tools)     cmd_install_tools "$@" ;;
    sync-config)       cmd_sync_config "$@" ;;
    status)            cmd_status "$@" ;;
    ""|-h|--help)      usage ;;
    *)                 echo "Unknown command: $cmd" >&2; usage; exit 1 ;;
  esac
}

main "$@"
