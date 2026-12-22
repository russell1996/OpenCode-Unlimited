#!/usr/bin/env bash
set -e

NO_PATH=0
WITH_PLUGIN=0

for arg in "$@"; do
  case "$arg" in
    --no-path)
      NO_PATH=1
      ;;
    --with-plugin)
      WITH_PLUGIN=1
      ;;
    *)
      ;;
  esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN="$ROOT/bin"
ENTRY="$BIN/opencode-unlimited"
PLUGIN_SRC="$ROOT/plugins/unlimited-shield.js"

CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
PLUGIN_DIR="$CONFIG_DIR/plugins"
PLUGIN_DST="$PLUGIN_DIR/unlimited-shield.js"

ok() { echo -e "  \033[32m[+]\033[0m $1"; }
bad() { echo -e "  \033[31m[x]\033[0m $1"; exit 1; }
warn() { echo -e "  \033[33m[!]\033[0m $1"; }
info() { echo -e "      \033[90m$1\033[0m"; }

echo "==> opencode-unlimited install"

# Check required files
for file in \
  "$ENTRY" \
  "$ROOT/lib/proxy-bridge.js" \
  "$ROOT/lib/oc-info.js" \
  "$ROOT/lib/db-tools.js" \
  "$ROOT/lib/session-reid.js" \
  "$ROOT/lib/identity.js" \
  "$ROOT/lib/egress.js" \
  "$ROOT/lib/model-switch.js"; do
  if [ ! -f "$file" ]; then
    bad "missing required file: $file"
  fi
done
ok "files present"

# Ensure binary is executable
chmod +x "$ENTRY"

# Check Node.js
if ! command -v node >/dev/null 2>&1; then
  bad "node not found: session tools and identity helpers require Node.js 22.5+"
fi

NODE_VER=$(node -e 'const [maj, min] = process.versions.node.split(".").map(Number); if (maj < 22 || (maj === 22 && min < 5)) { process.exit(1); } console.log(process.versions.node);' 2>/dev/null || true)
if [ -z "$NODE_VER" ]; then
  bad "Node.js 22.5 or newer is required (found $(node -v 2>/dev/null || echo 'none'))"
fi
ok "node v$NODE_VER"

# Plugin handling
if [ "$WITH_PLUGIN" -eq 1 ]; then
  if [ ! -f "$PLUGIN_SRC" ]; then
    bad "missing plugin: $PLUGIN_SRC"
  fi
  mkdir -p "$PLUGIN_DIR"
  cp "$PLUGIN_SRC" "$PLUGIN_DST"
  ok "plugin deployed: $PLUGIN_DST"
elif [ -f "$PLUGIN_DST" ]; then
  warn "an old plugin copy is present: $PLUGIN_DST"
  info "it rewrites request headers and does not change the quota"
  info "remove it with: opencode-unlimited off"
else
  ok "plugin not installed (it does not change the quota)"
fi

# PATH configuration
add_path_to_rc() {
  local rc_file="$1"
  local line="export PATH=\"$BIN:\$PATH\""
  local dir
  dir="$(dirname "$rc_file")"
  mkdir -p "$dir"
  if [ ! -f "$rc_file" ]; then
    touch "$rc_file"
  fi
  if ! grep -Fq "$BIN" "$rc_file" 2>/dev/null; then
    echo "" >> "$rc_file"
    echo "# opencode-unlimited" >> "$rc_file"
    echo "$line" >> "$rc_file"
    ok "added to PATH in $rc_file"
  else
    info "already referenced in $rc_file"
  fi
}

install_fish_path() {
  local fish_dir="${XDG_CONFIG_HOME:-$HOME/.config}/fish/conf.d"
  local fish_conf="$fish_dir/opencode-unlimited.fish"
  mkdir -p "$fish_dir"
  cat > "$fish_conf" <<EOF
# opencode-unlimited
if test -d "$BIN"
    if type -q fish_add_path
        fish_add_path -g "$BIN"
    else if not contains "$BIN" \$PATH
        set -gx PATH "$BIN" \$PATH
    end
end
EOF
  ok "added to PATH in $fish_conf"
}

if [ "$NO_PATH" -eq 0 ]; then
  OS_NAME="$(uname -s 2>/dev/null || echo unknown)"
  USER_SHELL="${SHELL##*/}"

  # Symlink into standard user/system bin directories when available
  LOCAL_BIN="$HOME/.local/bin"
  if mkdir -p "$LOCAL_BIN" 2>/dev/null && ln -sf "$ENTRY" "$LOCAL_BIN/opencode-unlimited" 2>/dev/null; then
    ok "linked: $LOCAL_BIN/opencode-unlimited"
  fi
  for sys_bin in /opt/homebrew/bin /usr/local/bin; do
    if [ -d "$sys_bin" ] && [ -w "$sys_bin" ]; then
      if ln -sf "$ENTRY" "$sys_bin/opencode-unlimited" 2>/dev/null; then
        ok "linked: $sys_bin/opencode-unlimited"
      fi
    fi
  done

  # Update zsh config (macOS default shell may have no ~/.zshrc yet)
  if [ "$OS_NAME" = "Darwin" ] || [ "$USER_SHELL" = "zsh" ] || [ -f "$HOME/.zshrc" ] || command -v zsh >/dev/null 2>&1; then
    add_path_to_rc "$HOME/.zshrc"
  fi

  # Update bash configs (macOS login bash reads ~/.bash_profile)
  if [ "$USER_SHELL" = "bash" ] || [ -f "$HOME/.bashrc" ] || command -v bash >/dev/null 2>&1; then
    if [ -f "$HOME/.bashrc" ] || [ "$USER_SHELL" = "bash" ]; then
      add_path_to_rc "$HOME/.bashrc"
    fi
    if [ "$OS_NAME" = "Darwin" ] || [ -f "$HOME/.bash_profile" ]; then
      add_path_to_rc "$HOME/.bash_profile"
    fi
  fi

  if [ -f "$HOME/.profile" ]; then
    add_path_to_rc "$HOME/.profile"
  fi

  # Update fish config via conf.d snippet
  if [ "$USER_SHELL" = "fish" ] || command -v fish >/dev/null 2>&1 || [ -d "${XDG_CONFIG_HOME:-$HOME/.config}/fish" ]; then
    install_fish_path
  fi

  export PATH="$BIN:$PATH"
fi

# Run install command for slash commands and config
"$ENTRY" install

echo ""
echo -e "  \033[36mnext:\033[0m"
info "opencode-unlimited version    tool plus the detected opencode version"
info "opencode-unlimited usage      what the meter is doing today"
info "opencode-unlimited reset .    new device id, new session ids, nothing lost"
info "opencode-unlimited model      providers you can switch to"
info "opencode-unlimited status     runtime, identity, network, ledger"
info "opencode-unlimited proxy set socks5://127.0.0.1:1080   optional IP path"
echo ""
ok "installed"
