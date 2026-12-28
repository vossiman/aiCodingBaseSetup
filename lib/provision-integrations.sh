# lib/provision-integrations.sh - user-facing CLI links and optional tool
# integrations installed by install.sh. Relies on install.sh globals and
# provision-system.sh environment detection; sourced only.

# --- Claude onboarding state ---
# Without these flags ~/.claude.json, the CLI treats every session as a fresh
# install and prompts for login even when ~/.claude/.credentials.json holds
# valid OAuth tokens (the case in containers that mount creds from the host).
ensure_claude_onboarding_state() {
  header "Claude onboarding state"
  local f="$HOME/.claude.json"
  [[ -f "$f" ]] || echo '{}' > "$f"
  local tmp
  tmp="$(mktemp)"
  jq '. + {hasCompletedOnboarding: true, installMethod: "native"}' "$f" > "$tmp" && mv "$tmp" "$f"
  ok "hasCompletedOnboarding=true, installMethod=native"
}

# --- GitHub SSH host key ---
# Containers start with an empty ~/.ssh/known_hosts, so the first git-over-SSH to
# seed_github_known_host lives in lib/sync.sh (canonical; also used on boot).

# --- aicoding-sync CLI symlink ---
install_aicoding_sync_symlink() {
  header "aicoding-sync CLI"
  local src="$SCRIPT_DIR/bin/aicoding-sync"
  local dest="$HOME/.local/bin/aicoding-sync"
  if [[ ! -f "$src" ]]; then
    warn "bin/aicoding-sync not found in blueprint — skipping symlink"
    return
  fi
  mkdir -p "$HOME/.local/bin"
  if grep -qF '# Managed by aicoding immutable runtime.' "$dest" 2>/dev/null; then
    ok "aicoding-sync durable launcher already installed"
    return
  fi
  ln -sf "$src" "$dest"
  chmod +x "$src"
  ok "aicoding-sync installed at $dest -> $src"
}

# --- aicoding-install CLI symlink ---
install_aicoding_install_symlink() {
  header "aicoding-install CLI"
  local src="$SCRIPT_DIR/bin/aicoding-install"
  local dest="$HOME/.local/bin/aicoding-install"
  if [[ ! -f "$src" ]]; then
    warn "bin/aicoding-install not found in blueprint — skipping symlink"
    return
  fi
  if grep -qF '# Managed by aicoding immutable runtime.' "$dest" 2>/dev/null; then
    ok "aicoding-install durable launcher already installed"
    return
  fi
  mkdir -p "$HOME/.local/bin"
  ln -sf "$src" "$dest"
  chmod +x "$src"
  ok "aicoding-install installed at $dest -> $src"
}

install_update_status_symlink() {
  header "aicoding-status CLI"
  local src="$SCRIPT_DIR/bin/aicoding-status" dest="$HOME/.local/bin/aicoding-status"
  [[ -f "$src" ]] || { warn "bin/aicoding-status not found — skipping"; return; }
  if grep -qF '# Managed by aicoding immutable runtime.' "$dest" 2>/dev/null; then
    ok "aicoding-status durable launcher already installed"
    return
  fi
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"; ln -sf "$src" "$dest"
  ok "aicoding-status installed at $dest -> $src"
}

install_aicoding_auto_update_symlink() {
  header "aicoding automatic updater"
  local src="$SCRIPT_DIR/bin/aicoding-auto-update" dest="$HOME/.local/bin/aicoding-auto-update"
  [[ -f "$src" ]] || { warn "bin/aicoding-auto-update not found — skipping"; return; }
  if grep -qF '# Managed by aicoding immutable runtime.' "$dest" 2>/dev/null; then
    ok "aicoding-auto-update durable launcher already installed"
    return
  fi
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"; ln -sf "$src" "$dest"
  ok "aicoding-auto-update installed at $dest -> $src"
}

ensure_aicoding_auto_update() {
  header "aicoding automatic update schedule"
  local command="$HOME/.local/bin/aicoding-auto-update"
  [ -x "$command" ] || { warn "aicoding-auto-update unavailable — scheduler not enrolled"; return 1; }
  if [ "${AICODINGSETUP_SKIP_NETWORK:-0}" = 1 ]; then
    info "Skipping scheduler start (AICODINGSETUP_SKIP_NETWORK)"
    return 0
  fi
  # Launchers installed before the scheduler cleared these itself would pass
  # the calling sync's handoff to the detached scheduler and pin its passes.
  env -u AICODING_SYNC_REEXECED -u AICODING_SELECTED_AICODING_SHA -u _SYNC_REFRESHED \
    -u AICODING_BLUEPRINT_CLONE -u AICODING_BLUEPRINT_LOCAL -u AICODING_SYNC_MODE \
    -u AICODING_REQUIRE_UPDATE_RECEIPT \
    "$command" --ensure </dev/null || { warn "could not ensure automatic updater"; return 1; }
  ok "automatic updater enrollment requested"
}

# --- agent-notify CLI symlink ---
# Flags a waiting tmux window. Called by
# Claude Code's Notification hook, codex's notify hook, and tmux alert hooks.
install_agent_notify_symlink() {
  header "agent-notify CLI"
  local src="$SCRIPT_DIR/bin/agent-notify" dest="$HOME/.local/bin/agent-notify"
  [[ -f "$src" ]] || { warn "bin/agent-notify not found — skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"; ln -sf "$src" "$dest"
  ok "agent-notify installed at $dest -> $src"
}

# --- dvw-probe CLI symlink ---
# One exec, one JSON document: the dvw catalog service runs `dvw-probe`
# inside each workspace container through its docker proxy, which allows
# exactly that command. Lives here (not in the image) so a running
# container gets it on the next boot sync without a rebuild.
install_dvw_probe_symlink() {
  header "dvw-probe CLI"
  local src="$SCRIPT_DIR/bin/dvw-probe" dest="$HOME/.local/bin/dvw-probe"
  [[ -f "$src" ]] || { warn "bin/dvw-probe not found, skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"; ln -sf "$src" "$dest"
  ok "dvw-probe installed at $dest -> $src"
}

# --- clipboard-bridge shims (container only) ---
# Fake xclip/wl-paste that answer agent CLIs' image-paste reads from the dvw
# clipboard bridge socket (/tmp/dvw-clip.sock, reverse-forwarded to the
# client's dvw-clipd). Containers have no real clipboard tools, so shadowing
# the names is safe; NEVER install these on a host profile — hosts have real
# clipboards and real tools.
install_clip_shim_symlinks() {
  header "clipboard-bridge shims (xclip, wl-paste)"
  local src="$SCRIPT_DIR/bin/clip-shim" name
  [[ -f "$src" ]] || { warn "bin/clip-shim not found — skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  for name in xclip wl-paste; do
    ln -sf "$src" "$HOME/.local/bin/$name"
  done
  ok "clip shims installed at ~/.local/bin/{xclip,wl-paste} -> $src"
}

# Native lifecycle bridge shared by every supported agent client. It stores
# only local identifiers and reads the board credential in process.
install_kanban_work_symlink() {
  header "kanban native work bridge"
  local src="$SCRIPT_DIR/bin/kanban-work"
  [[ -f "$src" ]] || { warn "bin/kanban-work not found — skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/kanban-work"
  ok "kanban-work installed at ~/.local/bin/kanban-work -> $src"
}

# --- T3 Code per workspace (container only) ---
# Opt-in per workspace; nothing runs until the owner uses t3-setup or
# t3-adopt and then t3-start. See docs/t3.md.
install_t3_symlinks() {
  header "T3 Code commands"
  local name src
  mkdir -p "$HOME/.local/bin"
  for name in t3-setup t3-adopt t3-start t3-stop t3-update t3-auto t3-status t3-migrate t3-projects; do
    src="$SCRIPT_DIR/bin/$name"
    [[ -f "$src" ]] || { warn "bin/$name not found, skipping"; continue; }
    chmod +x "$src"
    ln -sf "$src" "$HOME/.local/bin/$name"
  done
  ok "t3 commands installed in ~/.local/bin"
}

# --- Dokploy panel and Uptime Kuma clients ---
# Same pattern as kanban-work: the panel's API token and Kuma's admin login
# live in the shared secrets store, an agent may not expand them, so each
# helper reads its own credential in-process and scrubs it from everything
# it prints. kuma-admin is a uv script (python-socketio); uv is provisioned
# by provision-system.sh.
install_dokploy_api_symlink() {
  header "dokploy panel client"
  local src="$SCRIPT_DIR/bin/dokploy-api"
  [[ -f "$src" ]] || { warn "bin/dokploy-api not found — skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/dokploy-api"
  ok "dokploy-api installed at ~/.local/bin/dokploy-api -> $src"
}

install_bugsink_api_symlink() {
  header "bugsink API client"
  local src="$SCRIPT_DIR/bin/bugsink-api"
  [[ -f "$src" ]] || { warn "bin/bugsink-api not found — skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/bugsink-api"
  ok "bugsink-api installed at ~/.local/bin/bugsink-api -> $src"
}

install_leaniptv_diag_symlink() {
  header "lean-iptv diagnostics reader"
  local src="$SCRIPT_DIR/bin/leaniptv-diag"
  [[ -f "$src" ]] || { warn "bin/leaniptv-diag not found; skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/leaniptv-diag"
  ok "leaniptv-diag installed at ~/.local/bin/leaniptv-diag -> $src"
}

install_footy_games_symlink() {
  header "footyBattles games reader"
  local src="$SCRIPT_DIR/bin/footy-games"
  [[ -f "$src" ]] || { warn "bin/footy-games not found; skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/footy-games"
  ok "footy-games installed at ~/.local/bin/footy-games -> $src"
}

# Checks a TLS endpoint against the estate crypto baseline. Needs a node
# built on OpenSSL 3.5 or newer; it says so itself on an older one.
install_pq_check_symlink() {
  header "post-quantum TLS check"
  local src="$SCRIPT_DIR/bin/pq-check"
  [[ -f "$src" ]] || { warn "bin/pq-check not found; skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/pq-check"
  ok "pq-check installed at ~/.local/bin/pq-check -> $src"
}

# Reads a Reddit post through the Arctic Shift archive and prints it as quoted,
# untrusted text. No credential; python3 standard library only.
install_reddit_read_symlink() {
  header "reddit reader"
  local src="$SCRIPT_DIR/bin/reddit-read"
  [[ -f "$src" ]] || { warn "bin/reddit-read not found; skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/reddit-read"
  ok "reddit-read installed at ~/.local/bin/reddit-read -> $src"
}

# Takes a picture with the owner's desk camera. Reads AIYES_CAMERA_PASSWORD from
# the secrets file itself; python3 standard library and ssh, plus ffmpeg when present.
install_aiyes_symlink() {
  header "desk camera"
  local src="$SCRIPT_DIR/bin/aiyes"
  [[ -f "$src" ]] || { warn "bin/aiyes not found; skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/aiyes"
  ok "aiyes installed at ~/.local/bin/aiyes -> $src"
}

install_aicoding_root_install_symlink() {
  header "aicoding root runner installer"
  local src="$SCRIPT_DIR/bin/aicoding-root-install"
  [[ -f "$src" ]] || { warn "bin/aicoding-root-install not found; skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/aicoding-root-install"
  ok "aicoding-root-install installed at ~/.local/bin/aicoding-root-install -> $src"
}

install_kuma_admin_symlink() {
  header "uptime kuma client"
  local src="$SCRIPT_DIR/bin/kuma-admin"
  [[ -f "$src" ]] || { warn "bin/kuma-admin not found — skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/kuma-admin"
  ok "kuma-admin installed at ~/.local/bin/kuma-admin -> $src"
}

# --- transcript redactor ---
# The one scrubber for transcript material that leaves a machine: the
# distiller hook's slice tee and the memory-lanes transcript harvester both
# call it. Deployed as a symlink so hooks and scripts find one implementation.
install_redact_transcript_symlink() {
  header "transcript redactor"
  local src="$SCRIPT_DIR/bin/redact-transcript"
  [[ -f "$src" ]] || { warn "bin/redact-transcript not found — skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/redact-transcript"
  ok "redact-transcript installed at ~/.local/bin/redact-transcript -> $src"
}

# --- transcript scrubber ---
# redact-sessions sweeps persisted transcripts for secrets-file values;
# codex-turn-done is codex's notify target that triggers it. Symlinked so
# hooks and the codex config find one implementation.
install_redact_sessions_symlinks() {
  header "transcript scrubber"
  local name src
  for name in redact-sessions codex-turn-done; do
    src="$SCRIPT_DIR/bin/$name"
    [[ -f "$src" ]] || { warn "bin/$name not found, skipping"; continue; }
    mkdir -p "$HOME/.local/bin"; chmod +x "$src"
    ln -sf "$src" "$HOME/.local/bin/$name"
    ok "$name installed at ~/.local/bin/$name -> $src"
  done
}

# --- memory-lanes measurement client ---
# Starts, watches and cancels memory-lanes measurement runs on vossisrv over a
# command=-restricted SSH key in ~/.aicodingsetup. The key path is denied to
# agents by the secrets hook, so the helper holds it, the way kanban-work
# holds its token. Without the key installed the helper refuses politely.
install_measure_remote_symlink() {
  header "memory-lanes measurement client"
  local src="$SCRIPT_DIR/bin/measure-remote"
  [[ -f "$src" ]] || { warn "bin/measure-remote not found — skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src"
  ln -sf "$src" "$HOME/.local/bin/measure-remote"
  ok "measure-remote installed at ~/.local/bin/measure-remote -> $src"
}

# --- clipboard-bridge X11 half (container only) ---
# Selection-owner daemon that makes codex (arboard, direct X11) paste work
# against the dvw clipboard bridge. Deploy-only symlink; the daemon is
# ensured by the boot sync (_sync_plumbing), same split as the ssh-agent
# watcher. bin/clip-x11-bridge.py resolves relative to the real script, so
# one symlink suffices.
install_clip_x11_bridge_symlink() {
  header "clipboard-bridge X11 daemon (clip-x11-bridge)"
  local src="$SCRIPT_DIR/bin/clip-x11-bridge" dest="$HOME/.local/bin/clip-x11-bridge"
  [[ -f "$src" ]] || { warn "bin/clip-x11-bridge not found — skipping"; return; }
  mkdir -p "$HOME/.local/bin"; chmod +x "$src" "$SCRIPT_DIR/bin/clip-x11-bridge.py" 2>/dev/null || true
  ln -sf "$src" "$dest"
  ok "clip-x11-bridge installed at $dest -> $src"
}

# --- SSH agent socket self-heal watcher (container only) ---
# Deploys the watcher onto PATH. We only DEPLOY here (a pure symlink); the
  # daemon is *started* by on-start.sh on each container start — that keeps full
# install.sh runs (and the bats suite, which run install.sh end-to-end) free of
# a lingering background process. The watcher keeps ~/.ssh/agent.sock pointed at
# the live forwarded ssh-agent for non-interactive processes; the bashrc snippet
# (configs/bash/ssh-auth-sock.sh) covers interactive shells.
install_ssh_agent_watch_symlink() {
  header "SSH agent socket watcher"
  if [[ "$ENV_TYPE" != "container" ]]; then
    info "Skipping (host manages its own ssh-agent)"
    return
  fi
  local src="$SCRIPT_DIR/bin/aicoding-ssh-agent-watch"
  local dest="$HOME/.local/bin/aicoding-ssh-agent-watch"
  if [[ ! -f "$src" ]]; then
    warn "bin/aicoding-ssh-agent-watch not found in blueprint — skipping"
    return
  fi
  mkdir -p "$HOME/.local/bin"
  chmod +x "$src"
  ln -sf "$src" "$dest"
  ok "aicoding-ssh-agent-watch installed at $dest -> $src (started by on-start.sh)"
}

# --- tmux plugins (TPM) ---
# Container-only: bootstraps Tmux Plugin Manager and installs every plugin
# declared in configs/tmux/tmux.conf (sensible, catppuccin, fzf, thumbs).
# Without this, the trailing `run '~/.tmux/plugins/tpm/tpm'` in tmux.conf
# exits 127 and the theme + fzf/thumbs bindings are all dead. Idempotent:
# re-running just updates clones in place. Note TPM sources only *declared*
# plugins, so dropping a @plugin line is enough to disable it — an orphaned
# ~/.tmux/plugins dir is inert (prune it with prefix + Alt-u).
install_tmux_plugins() {
  header "tmux plugins (TPM)"

  # Network provisioning disabled (test suite) — TPM + each plugin is a github
  # clone, slow and hang-prone offline. See AICODINGSETUP_SKIP_NETWORK in run.sh.
  if [[ "${AICODINGSETUP_SKIP_NETWORK:-}" == "1" ]]; then
    info "Skipping TPM install (AICODINGSETUP_SKIP_NETWORK)"
    return
  fi

  if [[ "$ENV_TYPE" != "container" ]]; then
    info "Skipping TPM install (host manages its own tmux plugins)"
    return
  fi

  if ! command -v git &>/dev/null; then
    warn "git not found — skipping TPM install"
    return
  fi

  local tpm_dir="$HOME/.tmux/plugins/tpm"
  if [[ ! -d "$tpm_dir" ]]; then
    git clone --quiet --depth=1 https://github.com/tmux-plugins/tpm "$tpm_dir"
    ok "TPM cloned to $tpm_dir"
  else
    ok "TPM already present at $tpm_dir"
  fi

  # Headless plugin install. Reads `set -g @plugin '...'` lines from
  # ~/.tmux.conf; skips already-cloned plugins. Output is left visible —
  # TPM is verbose on success ("Installing X / download success") and any
  # failure surfaces inline rather than disappearing into /dev/null.
  if [[ -x "$tpm_dir/bin/install_plugins" ]]; then
    if "$tpm_dir/bin/install_plugins"; then
      ok "tmux plugins installed/updated"
    else
      warn "TPM install_plugins exited non-zero (see output above)"
    fi
  else
    warn "$tpm_dir/bin/install_plugins missing or not executable"
  fi
}

# --- bubblewrap (bw-AICode) ---
_provision_bw_has_managed_launcher() {
  local name
  for name in claude-bw opencode-bw pi-bw bw-docker-guard; do
    grep -Fxq '# Managed by aicoding immutable runtime.' "$HOME/.local/bin/$name" 2>/dev/null && return 0
  done
  return 1
}

install_bubblewrap() {
  header "bubblewrap (bw-AICode)"

  # Network provisioning disabled (test suite) — this clones/pulls bw-AICode from
  # github and runs its installer. See AICODINGSETUP_SKIP_NETWORK in run.sh.
  if [[ "${AICODINGSETUP_SKIP_NETWORK:-}" == "1" ]]; then
    info "Skipping bw-AICode (AICODINGSETUP_SKIP_NETWORK)"
    return
  fi

  # Enrollment already owns these launchers through the immutable runtime.
  # The legacy vendor installer replaces them with source-checkout symlinks
  # and builds its guard directly over the managed launcher. Use the same
  # staged, verified adapter as subsequent automatic updates instead.
  if [[ "${AICODING_PERSISTENT_ENROLLMENT:-0}" == 1 ]] || _provision_bw_has_managed_launcher; then
    _provision_ensure_update_components || return 1
    local AICODING_COMPONENT_ATTEMPT_DISPOSITION=
    if aicoding_update_bw; then
      ok "bw-AICode managed runtime installed"
      return 0
    elif _aicoding_component_attempt_deferred bw-AICode; then
      warn "bw-AICode managed runtime deferred — see update results"
      _AICODING_GUARDED_PROVISION_DEFERRED=1
      _provision_deferred
      return $?
    else
      warn "bw-AICode managed runtime installation failed — see update results"
      return 1
    fi
  fi

  # NOT under $SCRIPT_DIR. bw's installer symlinks ~/.local/bin/{claude,pi,
  # opencode}-bw straight into this checkout, and in a container $SCRIPT_DIR is
  # /tmp/aicoding — so a /tmp wipe left three dangling wrappers that only a
  # full `aicoding-install` could restore (found 2026-08-28: all three broken
  # in a running container). A durable location outside /tmp keeps them
  # working, and matches install-host.sh's own $HOME/.local/share/aicoding
  # convention for state that must outlive a blueprint refresh.
  local vendor_root="${AICODING_VENDOR_DIR:-$HOME/.local/share/aicoding/vendor}"
  local vendor_dir="$vendor_root/bw-AICode"

  if [[ -d "$vendor_dir/.git" ]]; then
    info "Updating bw-AICode..."
    git -C "$vendor_dir" pull --ff-only 2>/dev/null && \
      ok "bw-AICode updated" || warn "bw-AICode update failed — check manually"
  else
    info "Cloning bw-AICode..."
    mkdir -p "$vendor_root"
    git clone https://github.com/vossiman/bw-AICode.git "$vendor_dir" 2>/dev/null && \
      ok "bw-AICode cloned" || { err "Failed to clone bw-AICode"; return; }
  fi

  # Run bw-AICode's own installer (bw CLI / sandbox tooling).
  #
  # It also installs a deny hook (~/.claude/hooks/bw-deny-files.sh) and a pi
  # extension (~/.pi/agent/extensions/bw-deny-files.ts) at paths this
  # blueprint owns — see managed_inventory_overwrite. Its versions are
  # sandbox-scoped: they no-op unless BW_DENY_PATTERNS_FILE is set. Ours
  # enforce always and read that variable only for EXTRA patterns.
  #
  # This step runs after the managed-file deploy in both install.sh and
  # install-host.sh, so until bw-AICode PR #2 those copies won and the
  # secrets deny hook was off until the next sync reconcile — found
  # 2026-08-28 via twelve identical bw-deny-files.sh.bak.* files, each one a
  # sync undoing an install. (An earlier comment here asserted "bw's copy is
  # the same content"; it was not, and that is what let it sit unnoticed.)
  #
  # bw-AICode now installs those two only when the path is absent, so the
  # deploy-then-bw order is what keeps ours in place. tests/bats/
  # bw-installer-clobber.bats is the tripwire: vendor/ is re-pulled from
  # bw-AICode main on every run, so a regression there lands here silently.
  if [[ -f "$vendor_dir/install.sh" ]]; then
    info "Running bw-AICode installer..."
    bash "$vendor_dir/install.sh" && \
      ok "bw-AICode installed" || warn "bw-AICode installer had issues — check output above"
  else
    err "bw-AICode install.sh not found"
  fi
}

# --- infra-audit ---
install_infra_audit() {
  header "infra-audit (python-infra-audit-cc)"

  # infra-audit has its own install mechanism via the repo
  if [[ -f "$CLAUDE_DIR/infra-audit-manifest.json" ]]; then
    info "infra-audit already installed — run /infra-update in Claude Code to update"
  else
    info "infra-audit not installed"
    info "To install, clone https://github.com/vossiman/python-infra-audit-cc and follow its README"
  fi
}

# --- Playwright check ---
check_playwright() {
  header "Playwright"
  # Resolving the MCP version can contact npm; keep offline installs offline.
  [[ -z "${AICODINGSETUP_SKIP_NETWORK:-}" ]] || return 0

  local bin missing rc=0
  bin="$(playwright_chromium_bin)" || {
    warn "The Chromium revision required by Playwright MCP is unavailable"
    info "Run: playwright-mcp install-browser --no-remove chromium"
    return 0
  }
  ok "Playwright MCP's Chromium revision is installed"

  # A downloaded browser is not a working browser — report unresolved system
  # libraries here too, so a Chromium that can't launch can't pass as a green
  # check (helpers live in lib/provision-system.sh).
  missing="$(playwright_missing_libs "$bin")" || rc=$?
  if [[ $rc -ne 0 ]]; then
    warn "Playwright chromium present but unreadable — ldd failed (truncated download?)"
    info "Run: playwright-mcp install-browser --no-remove chromium"
  elif [[ -n "$missing" ]]; then
    warn "Playwright system libraries missing: $(tr '\n' ' ' <<<"$missing")"
    info "Rebuild the container or run the exact staged playwright-core install-deps command"
  else
    ok "Playwright system libraries present"
  fi
}

# ensure_homelab_wiki — host-profile step: agents expect ~/homelab-wiki
# (global CLAUDE.md tells them to consult it). Clone if missing; fail-open
# (agents clone on demand per their own instructions).
ensure_homelab_wiki() {
  header "homelab-wiki"
  if [[ -d "$HOME/homelab-wiki/.git" ]]; then
    ok "~/homelab-wiki already present"
    return 0
  fi
  if [[ "${AICODINGSETUP_SKIP_NETWORK:-}" == "1" ]]; then
    info "Skipping homelab-wiki clone (network provisioning disabled)"
    return 0
  fi
  # Capture into a var and branch on `if out=$(...)`, not a piped `git clone
  # | tail -1` with a separate PIPESTATUS check: under install-host.sh's
  # `set -euo pipefail` + ERR trap, a failing command left of a pipe still
  # aborts the whole installer before the PIPESTATUS check ever runs. `if
  # out=$(...)` puts the failing command directly in the `if` condition,
  # which is the one place errexit is suspended for it.
  # GIT_TERMINAL_PROMPT=0: with no usable credential helper this must fail
  # into the warn path below, never hang on an interactive username prompt.
  local out
  if out=$(GIT_TERMINAL_PROMPT=0 git clone https://github.com/vossiman/homelab-wiki "$HOME/homelab-wiki" 2>&1); then
    ok "cloned ~/homelab-wiki"
  else
    printf '%s\n' "$out" | tail -1
    warn "homelab-wiki clone failed — agents will clone on demand"
  fi
  return 0
}
