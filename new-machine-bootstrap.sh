#!/usr/bin/env bash
set -euo pipefail

# Interactive privacy-first macOS bootstrap.
# Safe to rerun: installs are idempotent and script-owned config blocks are replaced in place.

ASSUME_YES="${BOOTSTRAP_ASSUME_YES:-0}"
INTERACTIVE=0
SUDO_KEEPALIVE_PID=""

if [ -t 0 ] && [ -t 1 ]; then
  INTERACTIVE=1
fi

usage() {
  cat <<'EOF'
Usage: ./bootstrap_optimized.sh [--yes]

Options:
  --yes    Accept default prompts for noninteractive/bootstrap runs.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --yes|-y)
      ASSUME_YES=1
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

log() {
  printf "\n==> %s\n" "$*"
}

warn() {
  printf "Warning: %s\n" "$*" >&2
}

confirm_step() {
  local prompt="$1"
  local default="${2:-Y}"
  local answer

  if [ "$ASSUME_YES" = "1" ]; then
    return 0
  fi

  if [ "$INTERACTIVE" != "1" ]; then
    return 1
  fi

  if [ "$default" = "Y" ]; then
    read -r -p "$prompt [Y/n] " answer
    case "$answer" in
      ""|[Yy]|[Yy][Ee][Ss]) return 0 ;;
      *) return 1 ;;
    esac
  else
    read -r -p "$prompt [y/N] " answer
    case "$answer" in
      [Yy]|[Yy][Ee][Ss]) return 0 ;;
      *) return 1 ;;
    esac
  fi
}

pause_for_user() {
  local prompt="${1:-Press Enter to continue.}"

  if [ "$ASSUME_YES" = "1" ] || [ "$INTERACTIVE" != "1" ]; then
    return 0
  fi

  read -r -p "$prompt " _
}

stop_sudo_keepalive() {
  if [ -n "$SUDO_KEEPALIVE_PID" ]; then
    kill "$SUDO_KEEPALIVE_PID" >/dev/null 2>&1 || true
  fi
}

trap stop_sudo_keepalive EXIT

require_sudo() {
  log "Requesting administrator authentication for installer steps that need it."
  sudo -v

  if [ -z "$SUDO_KEEPALIVE_PID" ]; then
    while true; do
      sudo -n true >/dev/null 2>&1 || exit
      sleep 60
    done &
    SUDO_KEEPALIVE_PID="$!"
  fi
}

ensure_parent_dir() {
  local file="$1"
  local dir

  dir="$(dirname "$file")"
  mkdir -p "$dir"
}

ensure_managed_block() {
  local file="$1"
  local marker="$2"
  local content="$3"
  local end_marker="# END $marker"
  local tmp_file

  ensure_parent_dir "$file"
  touch "$file"
  tmp_file="$(mktemp)"

  awk -v marker="$marker" -v end_marker="$end_marker" '
    $0 == marker { skip = 1; next }
    skip && $0 == end_marker { skip = 0; next }
    skip { next }
    { lines[++line_count] = $0 }
    END {
      first = 1
      while (first <= line_count && lines[first] == "") {
        first++
      }

      last = line_count
      while (last >= first && lines[last] == "") {
        last--
      }

      for (i = first; i <= last; i++) {
        print lines[i]
      }
    }
  ' "$file" > "$tmp_file"

  {
    if [ -s "$tmp_file" ]; then
      cat "$tmp_file"
      printf "\n"
    fi
    printf "%s\n" "$marker"
    printf "%s\n" "$content"
    printf "%s\n" "$end_marker"
  } > "$file"

  rm -f "$tmp_file"
}

load_homebrew() {
  local brew_path

  for brew_path in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    if [ -x "$brew_path" ]; then
      eval "$("$brew_path" shellenv)"
      return 0
    fi
  done

  return 1
}

remove_path() {
  local path="$1"

  if [ -e "$path" ] || [ -L "$path" ]; then
    echo "Removing unmanaged install artifact: $path"
    rm -rf "$path"
  fi
}

remove_unmanaged_command_paths() {
  local command_name path

  for command_name in "$@"; do
    while IFS= read -r path; do
      case "$path" in
        /bin/*|/sbin/*|/usr/bin/*|/usr/sbin/*)
          ;;
        "$BREW_PREFIX"/bin/*|"$BREW_PREFIX"/sbin/*)
          if [ "${REMOVE_CURRENT_BREW_BIN:-0}" = "1" ]; then
            remove_path "$path"
          fi
          ;;
        "$HOME"/.cargo/bin/*|"$HOME"/.local/bin/*|"$HOME"/bin/*|"$HOME"/.opencode/bin/*|"$HOME"/.codex/bin/*|"$HOME"/.gemini/bin/*|/opt/homebrew/bin/*|/usr/local/bin/*)
          remove_path "$path"
          ;;
      esac
    done < <(type -a -P "$command_name" 2>/dev/null || true)
  done
}

install_formula() {
  local formula="$1"
  local command_name="${2:-$formula}"
  local cleanup_function="${3:-}"

  if brew list --formula "$formula" >/dev/null 2>&1; then
    if [ -n "$cleanup_function" ]; then
      "$cleanup_function" "$command_name"
    fi
    echo "$formula is already installed via Homebrew; skipping."
    return 0
  fi

  if [ -n "$cleanup_function" ]; then
    REMOVE_CURRENT_BREW_BIN=1 "$cleanup_function" "$command_name"
  elif [ -n "$command_name" ]; then
    REMOVE_CURRENT_BREW_BIN=1 remove_unmanaged_command_paths "$command_name"
  fi

  brew install "$formula"
}

install_cask() {
  local cask="$1"

  if brew list --cask "$cask" >/dev/null 2>&1; then
    echo "$cask is already installed via Homebrew; skipping."
    return 0
  fi

  brew install --cask "$cask"
}

install_optional_cask() {
  local cask="$1"
  local label="${2:-$cask}"

  if brew list --cask "$cask" >/dev/null 2>&1; then
    echo "$label is already installed via Homebrew; skipping."
    return 0
  fi

  if brew install --cask "$cask"; then
    return 0
  fi

  warn "$label failed to install. Retrying once after Homebrew cleanup."
  brew cleanup "$cask" >/dev/null 2>&1 || true

  if brew install --cask "$cask"; then
    return 0
  fi

  warn "$label still failed to install; continuing because this cask is optional."
}

install_app_cask() {
  local cask="$1"
  local app_name="$2"

  if brew list --cask "$cask" >/dev/null 2>&1; then
    remove_path "$HOME/Applications/$app_name.app"
    echo "$app_name is already installed via Homebrew; skipping."
    return 0
  fi

  remove_path "/Applications/$app_name.app"
  remove_path "$HOME/Applications/$app_name.app"
  brew install --cask "$cask"
}

git_set_if_missing() {
  local key="$1"
  local value="$2"

  git config --global --get "$key" >/dev/null 2>&1 || git config --global "$key" "$value"
}

cleanup_formula_command() {
  remove_unmanaged_command_paths "$@"
}

cleanup_dura_install() {
  remove_unmanaged_command_paths dura
}

cleanup_uv_install() {
  remove_unmanaged_command_paths uv uvx
  remove_path "$HOME/.local/share/uv"
  remove_path "$HOME/.cache/uv"
}

cleanup_nvm_install() {
  remove_path "$HOME/.nvm/nvm.sh"
  remove_path "$HOME/.nvm/bash_completion"
  remove_path "$HOME/.nvm/nvm-exec"
  remove_path "$HOME/.nvm/install.sh"
}

remove_node_pkg_path() {
  local path="$1"

  if [ "$BREW_PREFIX" = /usr/local ] && brew list --formula node >/dev/null 2>&1; then
    return 0
  fi

  remove_path "$path"
}

cleanup_node_pkg_install() {
  remove_node_pkg_path /usr/local/bin/node
  remove_node_pkg_path /usr/local/bin/npm
  remove_node_pkg_path /usr/local/bin/npx
  remove_node_pkg_path /usr/local/bin/corepack
  remove_node_pkg_path /usr/local/include/node
  remove_node_pkg_path /usr/local/lib/node_modules/npm
  remove_node_pkg_path /usr/local/lib/node_modules/corepack
  remove_node_pkg_path /usr/local/share/doc/node
  remove_node_pkg_path /usr/local/share/man/man1/node.1
  remove_node_pkg_path /usr/local/share/systemtap/tapset/node.stp
}

cleanup_npm_global_ai_installs() {
  command -v npm >/dev/null 2>&1 || return 0

  npm uninstall -g @openai/codex @google/gemini-cli opencode-ai >/dev/null 2>&1 || true
}

install_pay_respects() {
  local bin_dir="$HOME/.local/bin"
  local installer
  local install_path

  mkdir -p "$bin_dir"
  case ":$PATH:" in
    *":$bin_dir:"*) ;;
    *) export PATH="$bin_dir:$PATH" ;;
  esac

  install_path="$(command -v pay-respects 2>/dev/null || true)"
  if [ "$install_path" = "$bin_dir/pay-respects" ] &&
    [ -x "$bin_dir/_pay-respects-module-100-runtime-rules" ] &&
    [ -x "$bin_dir/_pay-respects-fallback-100-request-ai" ]; then
    echo "pay-respects and modules are already installed in $bin_dir; skipping."
    return 0
  fi

  REMOVE_CURRENT_BREW_BIN=1 remove_unmanaged_command_paths \
    pay-respects \
    _pay-respects-module-100-runtime-rules \
    _pay-respects-fallback-100-request-ai

  installer="$(mktemp)"
  if ! curl -fsSL https://raw.githubusercontent.com/iffse/pay-respects/main/install.sh -o "$installer"; then
    rm -f "$installer"
    return 1
  fi

  if ! printf '\n' | sh "$installer" --bin-dir "$bin_dir"; then
    rm -f "$installer"
    return 1
  fi

  rm -f "$installer"
}

ensure_xcode_clt() {
  if xcode-select -p >/dev/null 2>&1; then
    echo "Xcode Command Line Tools are already installed; skipping."
    return 0
  fi

  warn "Xcode Command Line Tools are missing."
  if confirm_step "Open Apple's Command Line Tools installer now?" "Y"; then
    xcode-select --install >/dev/null 2>&1 || true
    pause_for_user "Finish or dismiss the installer, then press Enter to continue."
  else
    warn "Skipping Command Line Tools installer. Some Homebrew builds may fail until CLT is installed."
  fi
}

generate_completion_if_supported() {
  local command_name="$1"
  local base_name="$2"
  local target_dir="$HOME/.zsh/completions"
  local target="$target_dir/_$base_name"
  local tmp_file

  command -v "$command_name" >/dev/null 2>&1 || return 0
  mkdir -p "$target_dir"
  tmp_file="$(mktemp)"

  if "$command_name" completion zsh > "$tmp_file" 2>/dev/null; then
    mv "$tmp_file" "$target"
    return 0
  fi

  if "$command_name" completions zsh > "$tmp_file" 2>/dev/null; then
    mv "$tmp_file" "$target"
    return 0
  fi

  if "$command_name" --generate-completion zsh > "$tmp_file" 2>/dev/null; then
    mv "$tmp_file" "$target"
    return 0
  fi

  rm -f "$tmp_file"
  warn "$command_name does not appear to expose zsh completion generation; relying on Homebrew completions if provided."
}

merge_gemini_settings() {
  local settings="$HOME/.gemini/settings.json"

  mkdir -p "$HOME/.gemini"

  GEMINI_SETTINGS="$settings" node <<'NODE'
const fs = require("fs");
const path = process.env.GEMINI_SETTINGS;
let settings = {};

if (fs.existsSync(path)) {
  try {
    settings = JSON.parse(fs.readFileSync(path, "utf8"));
  } catch (error) {
    const backup = `${path}.invalid-${Date.now()}.bak`;
    fs.copyFileSync(path, backup);
    settings = {};
  }
}

settings.privacy = settings.privacy || {};
settings.telemetry = settings.telemetry || {};
settings.privacy.usageStatisticsEnabled = false;
settings.telemetry.enabled = false;
settings.telemetry.logPrompts = false;

fs.writeFileSync(path, `${JSON.stringify(settings, null, 2)}\n`);
NODE
}

merge_wave_settings() {
  local settings="$HOME/.config/waveterm/settings.json"

  mkdir -p "$HOME/.config/waveterm"

  WAVE_SETTINGS="$settings" node <<'NODE'
const fs = require("fs");
const path = process.env.WAVE_SETTINGS;
let settings = {};

if (fs.existsSync(path)) {
  try {
    settings = JSON.parse(fs.readFileSync(path, "utf8"));
  } catch (error) {
    const backup = `${path}.invalid-${Date.now()}.bak`;
    fs.copyFileSync(path, backup);
    settings = {};
  }
}

Object.assign(settings, {
  "term:fontfamily": "JetBrainsMono Nerd Font",
  "term:fontsize": 13,
  "term:cursor": "block",
  "term:cursorblink": false,
  "term:copyonselect": true,
  "term:bellsound": false,
  "term:bellindicator": false,
  "term:osc52": "always",
  "window:confirmclose": true,
  "app:confirmquit": true,
  "telemetry:enabled": false
});

fs.writeFileSync(path, `${JSON.stringify(settings, null, 2)}\n`);
NODE
}

open_privacy_settings() {
  log "macOS privacy permissions must be approved manually."
  echo "Recommended: add Wave Terminal, Codex, and OpenCode where appropriate."

  if confirm_step "Open Full Disk Access settings?" "Y"; then
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles" >/dev/null 2>&1 || true
  fi

  if confirm_step "Open Accessibility settings?" "Y"; then
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" >/dev/null 2>&1 || true
  fi

  pause_for_user "Approve anything you want in System Settings, then press Enter to continue."
}

HOMEBREW_SHELLENV="$(cat <<'ZSH'
# Homebrew
if [[ -z ${HOMEBREW_PREFIX:-} && -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -z ${HOMEBREW_PREFIX:-} && -x /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
fi
ZSH
)"

ZPROFILE_CUSTOM_ENV="$(cat <<'ZSH'
# Custom Env Vars
# User-local command installs
local_bin="$HOME/.local/bin"
case ":$PATH:" in
  *":$local_bin:"*) ;;
  *) export PATH="$local_bin:$PATH" ;;
esac
unset local_bin

# Use Wave as editor
export EDITOR='wsh editor'
export VISUAL=$EDITOR

# use bat for pagers like git log
export PAGER=less

# Make bat scrolling fast and colorful
export LESS=-NFRQ

# Enables colored output for many macOS/BSD command-line tools.
export CLICOLOR=1

# Sets what files fzf searches by default.
export FZF_DEFAULT_COMMAND='fd --hidden --strip-cwd-prefix --exclude .git'

# Makes Ctrl + T use that same smart file search.
export FZF_CTRL_T_COMMAND=$FZF_DEFAULT_COMMAND
ZSH
)"

ZSHRC_DEV_TOOLS="$(cat <<'ZSH'
# Homebrew
if [[ -z ${HOMEBREW_PREFIX:-} && -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -z ${HOMEBREW_PREFIX:-} && -x /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
fi

has() {
  command -v "$1" >/dev/null 2>&1
}

# User-local command installs
local_bin="$HOME/.local/bin"
case ":$PATH:" in
  *":$local_bin:"*) ;;
  *) export PATH="$local_bin:$PATH" ;;
esac
unset local_bin

# Completion support
mkdir -p "$HOME/.zsh/completions"
completion_dirs=("$HOME/.zsh/completions")
if [[ -n ${HOMEBREW_PREFIX:-} && -d $HOMEBREW_PREFIX/share/zsh/site-functions ]]; then
  completion_dirs+=("$HOMEBREW_PREFIX/share/zsh/site-functions")
fi

typeset -U fpath
fpath=("${completion_dirs[@]}" "${fpath[@]}")
unset completion_dirs

# Completion behavior
zstyle ':completion:*' completer _complete _correct _approximate
zstyle ':completion:*:approximate:*' max-errors 1 numeric
zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}'

autoload -Uz compinit
compinit -d "$HOME/.zcompdump"

# fzf shell integration
if has fzf && [[ -t 0 && -t 1 ]]; then
  source <(fzf --zsh)
fi

# fzf-tab
if [[ -t 0 && -t 1 && -n ${HOMEBREW_PREFIX:-} && -r $HOMEBREW_PREFIX/opt/fzf-tab/share/fzf-tab/fzf-tab.zsh ]]; then
  source "$HOMEBREW_PREFIX/opt/fzf-tab/share/fzf-tab/fzf-tab.zsh"
fi

# Privacy-first defaults
export DO_NOT_TRACK=1
export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
export DISABLE_TELEMETRY=1
export DISABLE_ERROR_REPORTING=1
export DISABLE_BUG_COMMAND=1
export GEMINI_TELEMETRY_ENABLED=false
export GEMINI_TELEMETRY_LOG_PROMPTS=false

# History and shell ergonomics
HISTFILE="$HOME/.zsh_history"
HISTSIZE=100000
SAVEHIST=100000
setopt append_history share_history hist_ignore_dups hist_ignore_space hist_reduce_blanks inc_append_history

# zoxide
if has zoxide; then
  eval "$(zoxide init zsh)"
fi

# atuin local shell history
if has atuin; then
  eval "$(atuin init zsh)"
fi

# direnv
# To use: 
# echo 'source .venv/bin/activate' > .envrc
# direnv allow
if has direnv; then
  eval "$(direnv hook zsh)"
fi

# nvm: lazy-loaded Node/npm version manager
export NVM_DIR="$HOME/.nvm"

__load_nvm() {
  unset -f nvm node npm npx corepack yarn pnpm __load_nvm 2>/dev/null || true

  local nvm_script=''

  if [[ -n ${HOMEBREW_PREFIX:-} && -s $HOMEBREW_PREFIX/opt/nvm/nvm.sh ]]; then
    nvm_script="$HOMEBREW_PREFIX/opt/nvm/nvm.sh"
  elif [[ -s $NVM_DIR/nvm.sh ]]; then
    nvm_script="$NVM_DIR/nvm.sh"
  fi

  if [[ -n $nvm_script ]]; then
    source "$nvm_script"
    nvm use default >/dev/null 2>&1 || true
  fi
}

nvm() { __load_nvm; nvm "$@"; }
node() { __load_nvm; node "$@"; }
npm() { __load_nvm; npm "$@"; }
npx() { __load_nvm; npx "$@"; }
corepack() { __load_nvm; corepack "$@"; }
yarn() { __load_nvm; yarn "$@"; }
pnpm() { __load_nvm; pnpm "$@"; }

# AI CLI completions
if has codex; then
  __codex_completion="$(codex completion zsh 2>/dev/null || true)"
  if [[ -n $__codex_completion ]]; then
    eval "$__codex_completion"
  fi
  unset __codex_completion
fi

# starship prompt
if has starship && [[ -t 1 ]]; then
  eval "$(starship init zsh)"
fi

# pay-respects: command suggestions on F key
# Installed by bootstrap with the official upstream installer.
if has pay-respects && [[ -t 0 && -t 1 ]]; then
  eval "$(pay-respects zsh --alias)"
fi

# zsh plugins: syntax highlighting should be the last sourced zsh plugin
if [[ -n ${HOMEBREW_PREFIX:-} ]]; then
  [[ -r $HOMEBREW_PREFIX/share/zsh-autosuggestions/zsh-autosuggestions.zsh ]] &&
    source "$HOMEBREW_PREFIX/share/zsh-autosuggestions/zsh-autosuggestions.zsh"
  [[ -r $HOMEBREW_PREFIX/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh ]] &&
    source "$HOMEBREW_PREFIX/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh"
fi
ZSH
)"

ZSHRC_ALIASES="$(cat <<'ZSH'
# Aliases
if has eza; then
  alias ls='eza --icons=auto --group-directories-first'
  alias ll='eza -lh --git --icons=auto --group-directories-first'
  alias la='eza -lah --git --icons=auto --group-directories-first'
  alias lbin='eza -lah --binary --icons=auto --group-directories-first'
else
  alias ll='ls -lh'
  alias la='ls -lah'
fi

if has bat; then
  alias cat='bat --paging=never'
  alias less='bat --paging=always'
fi

if has rg; then
  alias grep='rg'
fi

alias e='wsh edit'
alias v='wsh view .'
alias c='clear'
alias gs='git status'
alias gco='git checkout'
alias ga='git add'
alias gc='git commit'
alias glog='git log --graph --decorate --oneline --abbrev-commit --all --color'
alias gd='git diff'
alias reload='exec zsh -l'
alias ..='cd ..'
alias ...='cd ../..'
alias ....='cd ../../..'

mkcd() {
  mkdir -p -- "$1" && cd -- "$1"
}

unfunction has 2>/dev/null
ZSH
)"

SSH_CONFIG='Host *
  AddKeysToAgent yes
  UseKeychain yes
  IdentityFile ~/.ssh/id_ed25519'

log "macOS foundation"
ensure_xcode_clt

if confirm_step "Warm sudo now for app installs and permission prompts?" "Y"; then
  require_sudo
fi

log "Homebrew"
if ! load_homebrew; then
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  load_homebrew || {
    echo "Homebrew setup failed: brew is not available on PATH." >&2
    exit 1
  }
fi

BREW_PREFIX="$(brew --prefix)"
HOMEBREW_PREFIX="$BREW_PREFIX"
export HOMEBREW_PREFIX

brew analytics off >/dev/null 2>&1 || true
ensure_managed_block "$HOME/.zprofile" "# >>> bootstrap homebrew shellenv >>>" "$HOMEBREW_SHELLENV"
ensure_managed_block "$HOME/.zprofile" "# >>> bootstrap custom env vars >>>" "$ZPROFILE_CUSTOM_ENV"

log "Core formulae"
install_formula curl curl cleanup_formula_command
install_formula git git cleanup_formula_command
install_formula git-lfs git-lfs cleanup_formula_command
install_formula jq jq cleanup_formula_command
install_formula yq yq cleanup_formula_command
install_formula wget wget cleanup_formula_command
install_formula gnupg gpg cleanup_formula_command
install_formula pinentry-mac pinentry-mac cleanup_formula_command
install_formula age age cleanup_formula_command
install_formula ripgrep rg cleanup_formula_command
install_formula fd fd cleanup_formula_command
install_formula bat bat cleanup_formula_command
install_formula eza eza cleanup_formula_command
install_formula tree tree cleanup_formula_command
install_formula hyperfine hyperfine cleanup_formula_command
install_formula watch watch cleanup_formula_command
install_formula shellcheck shellcheck cleanup_formula_command
install_formula shfmt shfmt cleanup_formula_command
install_formula git-delta delta cleanup_formula_command
install_formula lazygit lazygit cleanup_formula_command
install_formula pre-commit pre-commit cleanup_formula_command
install_formula gitleaks gitleaks cleanup_formula_command
install_formula zstd zstd cleanup_formula_command

log "Shell formulae"
install_formula zsh-completions "" ""
install_formula zsh-autosuggestions "" ""
install_formula zsh-syntax-highlighting "" ""
install_formula starship starship cleanup_formula_command
install_formula fzf fzf cleanup_formula_command
install_formula fzf-tab "" ""
install_formula zoxide zoxide cleanup_formula_command
install_formula atuin atuin cleanup_formula_command
install_formula direnv direnv cleanup_formula_command
install_pay_respects

log "Dura"
install_formula dura dura cleanup_dura_install
brew services start dura
launchctl kickstart -kp "gui/$(id -u)/homebrew.mxcl.dura" >/dev/null 2>&1 || true

log "Python and Node"
install_formula uv uv cleanup_uv_install
install_formula nvm "" cleanup_nvm_install
cleanup_node_pkg_install

mkdir -p "$HOME/.nvm"
export NVM_DIR="$HOME/.nvm"

# Install Node LTS now; future shells lazy-load nvm.
# shellcheck source=/dev/null
. "$BREW_PREFIX/opt/nvm/nvm.sh"
nvm install --lts
nvm alias default 'lts/*'
nvm use default
corepack enable
cleanup_npm_global_ai_installs

log "AI tools"
install_formula opencode opencode cleanup_formula_command
install_formula gemini-cli gemini cleanup_formula_command
install_cask codex
install_app_cask codex-app "Codex"
install_app_cask opencode-desktop "OpenCode"

log "Apps"
install_app_cask wave "Wave"
install_optional_cask font-jetbrains-mono-nerd-font "JetBrains Mono Nerd Font"
install_app_cask cursor "Cursor"

log "SSH"
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

if [ ! -f "$HOME/.ssh/id_ed25519" ]; then
  ssh-keygen -t ed25519 -C "developer@example.com" -f "$HOME/.ssh/id_ed25519" -N ""
fi

if [ ! -f "$HOME/.ssh/id_ed25519.pub" ]; then
  ssh-keygen -y -f "$HOME/.ssh/id_ed25519" > "$HOME/.ssh/id_ed25519.pub"
fi

chmod 600 "$HOME/.ssh/id_ed25519"
chmod 644 "$HOME/.ssh/id_ed25519.pub"
ensure_managed_block "$HOME/.ssh/config" "# >>> bootstrap ssh config >>>" "$SSH_CONFIG"
chmod 600 "$HOME/.ssh/config"
ssh-add --apple-use-keychain "$HOME/.ssh/id_ed25519" >/dev/null 2>&1 || true

log "Git"
git_set_if_missing user.name "Example Developer"
git_set_if_missing user.email "developer@example.com"
git_set_if_missing init.defaultBranch main
git_set_if_missing pull.rebase true
git_set_if_missing rebase.autoStash true
git_set_if_missing fetch.prune true
git_set_if_missing push.default current
git_set_if_missing core.pager "delta"
git_set_if_missing interactive.diffFilter "delta --color-only"
git_set_if_missing delta.navigate true
git_set_if_missing delta.side-by-side true

log "Shell and app configuration"
brew completions link >/dev/null 2>&1 || true
ensure_managed_block "$HOME/.zshrc" "# >>> bootstrap dev tools >>>" "$ZSHRC_DEV_TOOLS"
ensure_managed_block "$HOME/.zshrc" "# >>> bootstrap aliases >>>" "$ZSHRC_ALIASES"
merge_gemini_settings
merge_wave_settings
generate_completion_if_supported opencode opencode
generate_completion_if_supported gemini gemini

if confirm_step "Open macOS Privacy & Security panes for manual app permissions?" "Y"; then
  open_privacy_settings
fi

cat <<'EOF'

Bootstrap complete.

Notes:
  1. Add this SSH public key to GitHub/GitLab/etc.:
     cat ~/.ssh/id_ed25519.pub

  2. For each repo you want Dura to protect:
     cd /path/to/repo && dura watch
     
  3. Sign in to OpenCode, Codex, Gemini, and editor apps manually when you choose.
     This script did not write API keys, OAuth tokens, provider IDs, or .env secrets.
EOF

# ---- zsh shell extensions / plugin load order ----
# 1. PATH/Homebrew first: make installed tools discoverable.
# 2. fpath before compinit: tell zsh where completion definitions live.
# 3. zstyle before compinit: configure completion behavior early.
# 4. compinit: initialize zsh completion engine/cache.
# 5. fzf-tab after compinit: replace Tab completion UI with fuzzy picker.
# 6. fzf shell integration: add Ctrl-R/Ctrl-T/Alt-C fuzzy keybindings.
# 7. shell hooks next: zoxide/atuin/direnv attach cd/history/env behavior.
# 8. prompt after hooks: starship renders prompt using final shell state.
# 9. command fixers after prompt ok: pay-respects adds command-not-found/f fixer.
# 10. visual zsh plugins last: autosuggestions, then syntax highlighting last.
