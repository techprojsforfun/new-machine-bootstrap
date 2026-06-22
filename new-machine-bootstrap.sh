#!/usr/bin/env bash
set -euo pipefail

# Interactive privacy-first macOS bootstrap.
# Default safe mode avoids deleting/replacing existing custom installs or config.
# Unsafe reset mode converges the machine by removing overlapping unmanaged state.

ASSUME_YES="${BOOTSTRAP_ASSUME_YES:-0}"
BOOTSTRAP_MODE="${BOOTSTRAP_MODE:-safe}"
INTERACTIVE=0
SUDO_KEEPALIVE_PID=""

if [ -t 0 ] && [ -t 1 ]; then
  INTERACTIVE=1
fi

usage() {
  cat <<'EOF'
Usage: ./new-machine-bootstrap.sh [--safe|--unsafe] [--yes]

Options:
  --safe     Non-destructive/default mode. Skip existing custom installs/config.
  --unsafe   Destructive reset mode. Remove/replace overlapping unmanaged state.
  --reset    Alias for --unsafe.
  --yes      Accept default prompts for noninteractive/bootstrap runs.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --safe)
      BOOTSTRAP_MODE="safe"
      ;;
    --unsafe|--reset)
      BOOTSTRAP_MODE="unsafe"
      ;;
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

case "$BOOTSTRAP_MODE" in
  safe|unsafe)
    ;;
  *)
    echo "Invalid BOOTSTRAP_MODE: $BOOTSTRAP_MODE" >&2
    usage >&2
    exit 2
    ;;
esac

log() {
  printf "\n==> %s\n" "$*"
}

warn() {
  printf "Warning: %s\n" "$*" >&2
}

is_safe_mode() {
  [ "$BOOTSTRAP_MODE" = "safe" ]
}

is_unsafe_mode() {
  [ "$BOOTSTRAP_MODE" = "unsafe" ]
}

safe_skip() {
  echo "Safe mode: $*"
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
  local file_had_content=0
  local tmp_file

  ensure_parent_dir "$file"
  touch "$file"

  if is_safe_mode; then
    if grep -Fqx "$marker" "$file" || grep -Fqx "$end_marker" "$file"; then
      safe_skip "$file already has bootstrap markers for '$marker'; leaving that block unchanged."
      return 0
    fi

    if [ -s "$file" ]; then
      file_had_content=1
    fi

    {
      if [ "$file_had_content" = "1" ]; then
        printf "\n"
      fi
      printf "%s\n" "$marker"
      printf "%s\n" "$content"
      printf "%s\n" "$end_marker"
    } >> "$file"
    return 0
  fi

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
    if is_safe_mode; then
      safe_skip "would remove $path; leaving it in place."
      return 0
    fi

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
  local existing_command

  if brew list --formula "$formula" >/dev/null 2>&1; then
    if is_unsafe_mode && [ -n "$cleanup_function" ]; then
      "$cleanup_function" "$command_name"
      echo "$formula is already installed via Homebrew; reinstalling for unsafe reset mode."
      brew reinstall "$formula"
      return 0
    fi

    if is_unsafe_mode; then
      echo "$formula is already installed via Homebrew; reinstalling for unsafe reset mode."
      brew reinstall "$formula"
      return 0
    fi

    echo "$formula is already installed via Homebrew; skipping."
    return 0
  fi

  if is_safe_mode && [ -n "$command_name" ]; then
    existing_command="$(command -v "$command_name" 2>/dev/null || true)"
    if [ -n "$existing_command" ]; then
      safe_skip "$command_name already exists at $existing_command; not installing Homebrew formula $formula over it."
      return 0
    fi
  fi

  if is_unsafe_mode; then
    if [ -n "$cleanup_function" ]; then
      REMOVE_CURRENT_BREW_BIN=1 "$cleanup_function" "$command_name"
    elif [ -n "$command_name" ]; then
      REMOVE_CURRENT_BREW_BIN=1 remove_unmanaged_command_paths "$command_name"
    fi
  fi

  brew install "$formula"
}

install_cask() {
  local cask="$1"
  local existing_command

  if brew list --cask "$cask" >/dev/null 2>&1; then
    if is_unsafe_mode; then
      echo "$cask is already installed via Homebrew; reinstalling for unsafe reset mode."
      brew reinstall --cask "$cask"
      return 0
    fi

    echo "$cask is already installed via Homebrew; skipping."
    return 0
  fi

  if is_safe_mode; then
    existing_command="$(command -v "$cask" 2>/dev/null || true)"
    if [ -n "$existing_command" ]; then
      safe_skip "$cask already exists at $existing_command; not installing Homebrew cask $cask over it."
      return 0
    fi
  fi

  brew install --cask "$cask"
}

jetbrains_mono_nerd_font_exists() {
  compgen -G "$HOME/Library/Fonts/*JetBrains*Mono*Nerd*Font*" >/dev/null ||
    compgen -G "/Library/Fonts/*JetBrains*Mono*Nerd*Font*" >/dev/null
}

install_optional_cask() {
  local cask="$1"
  local label="${2:-$cask}"

  if brew list --cask "$cask" >/dev/null 2>&1; then
    if is_unsafe_mode; then
      if brew reinstall --cask "$cask"; then
        return 0
      fi

      warn "$label failed to reinstall; continuing because this cask is optional."
      return 0
    fi

    echo "$label is already installed via Homebrew; skipping."
    return 0
  fi

  if is_safe_mode && [ "$cask" = "font-jetbrains-mono-nerd-font" ] && jetbrains_mono_nerd_font_exists; then
    safe_skip "$label appears to be installed outside Homebrew cask tracking; not installing over it."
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
    if is_unsafe_mode; then
      remove_path "$HOME/Applications/$app_name.app"
      echo "$app_name is already installed via Homebrew; reinstalling for unsafe reset mode."
      brew reinstall --cask "$cask"
      return 0
    fi

    echo "$app_name is already installed via Homebrew; skipping."
    return 0
  fi

  if is_safe_mode &&
    { [ -e "/Applications/$app_name.app" ] || [ -L "/Applications/$app_name.app" ] ||
      [ -e "$HOME/Applications/$app_name.app" ] || [ -L "$HOME/Applications/$app_name.app" ]; }; then
    safe_skip "$app_name.app already exists outside Homebrew cask tracking; not replacing it."
    return 0
  fi

  remove_path "/Applications/$app_name.app"
  remove_path "$HOME/Applications/$app_name.app"
  brew install --cask "$cask"
}

brew_formula_installed() {
  brew list --formula "$1" >/dev/null 2>&1
}

brew_cask_installed() {
  brew list --cask "$1" >/dev/null 2>&1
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
  if is_safe_mode; then
    safe_skip "not uninstalling npm global AI CLIs."
    return 0
  fi

  command -v npm >/dev/null 2>&1 || return 0

  npm uninstall -g @openai/codex @google/gemini-cli opencode-ai >/dev/null 2>&1 || true
}

docker_desktop_cask_token() {
  if brew_cask_installed docker-desktop; then
    printf '%s\n' docker-desktop
    return 0
  fi

  if brew_cask_installed docker; then
    printf '%s\n' docker
    return 0
  fi

  return 1
}

run_with_timeout() {
  local seconds="$1"
  shift

  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
    return $?
  fi

  perl -e '
    my $seconds = shift @ARGV;
    eval {
      local $SIG{ALRM} = sub { die "timeout\n" };
      alarm $seconds;
      system @ARGV;
      my $status = $?;
      alarm 0;
      exit($status == -1 ? 127 : $status >> 8);
    };
    exit 124 if $@ eq "timeout\n";
    die $@ if $@;
  ' "$seconds" "$@"
}

check_docker_desktop_readiness() {
  local docker_cli="/Applications/Docker.app/Contents/Resources/bin/docker"
  local compose_plugin="/Applications/Docker.app/Contents/Resources/cli-plugins/docker-compose"
  local artifacts_ok=1
  local info_output

  if [ -x "$docker_cli" ]; then
    echo "Docker Desktop CLI artifact is installed."
  else
    artifacts_ok=0
    warn "Docker Desktop CLI artifact is missing: $docker_cli"
  fi

  if [ -x "$compose_plugin" ]; then
    echo "Docker Compose plugin artifact is installed."
  else
    artifacts_ok=0
    warn "Docker Compose plugin artifact is missing: $compose_plugin"
  fi

  if [ "$artifacts_ok" != "1" ]; then
    if is_safe_mode; then
      warn "Docker Desktop artifacts are incomplete, but safe mode will not reinstall the cask."
      return 0
    fi

    return 1
  fi

  if ! command -v docker >/dev/null 2>&1; then
    warn "docker is not on PATH yet. Open a new shell after Homebrew cask linking, or use $docker_cli directly."
    return 0
  fi

  info_output="$(run_with_timeout 10 docker info 2>&1 >/dev/null)" && {
    echo "Docker daemon is ready."
    return 0
  }

  warn "Docker Desktop is installed, but the Docker daemon is not ready yet."
  if [ -n "$info_output" ]; then
    printf "%s\n" "$info_output" | sed 's/^/  docker info: /' >&2
  fi
  warn "Open Docker Desktop once, accept any terms/setup prompts, then rerun this script or run: docker info"
}

cleanup_docker_cli_formula_installs() {
  local remove_command_paths="${1:-0}"
  local formula

  if is_safe_mode; then
    safe_skip "not uninstalling standalone Docker formulae or removing Docker command paths."
    return 0
  fi

  # Docker Desktop ships the matching docker CLI and Compose v2 plugin.
  # Remove standalone formulae so the GUI app remains the source of truth.
  for formula in docker docker-completion docker-compose docker-compose-completion docker-buildx; do
    if brew_formula_installed "$formula"; then
      echo "Removing standalone Homebrew formula: $formula"
      brew uninstall --formula "$formula" >/dev/null 2>&1 || warn "Could not uninstall $formula; continuing."
    fi
  done

  if [ "$remove_command_paths" != "1" ]; then
    return 0
  fi

  REMOVE_CURRENT_BREW_BIN=1 remove_unmanaged_command_paths \
    docker \
    docker-compose \
    docker-buildx \
    docker-credential-desktop \
    docker-credential-ecr-login \
    docker-credential-osxkeychain

  remove_path /usr/local/cli-plugins/docker-compose
}

install_docker_desktop() {
  local cask="docker-desktop"
  local installed_cask
  local remove_command_paths=1
  local existing_docker
  local existing_compose

  installed_cask="$(docker_desktop_cask_token || true)"
  if [ -n "$installed_cask" ]; then
    remove_command_paths=0
  fi

  cleanup_docker_cli_formula_installs "$remove_command_paths"

  if [ -n "$installed_cask" ]; then
    if is_unsafe_mode; then
      remove_path "$HOME/Applications/Docker.app"
      echo "Docker Desktop is already installed via Homebrew; reinstalling for unsafe reset mode."
      brew reinstall --cask "$installed_cask"
    else
      echo "Docker Desktop is already installed via Homebrew; skipping."
    fi
  else
    if is_safe_mode &&
      { [ -e /Applications/Docker.app ] || [ -L /Applications/Docker.app ] ||
        [ -e "$HOME/Applications/Docker.app" ] || [ -L "$HOME/Applications/Docker.app" ]; }; then
      safe_skip "Docker.app already exists outside Homebrew cask tracking; not replacing it."
      return 0
    fi

    if is_safe_mode; then
      existing_docker="$(command -v docker 2>/dev/null || true)"
      existing_compose="$(command -v docker-compose 2>/dev/null || true)"
      if [ -n "$existing_docker" ] || [ -n "$existing_compose" ]; then
        safe_skip "Docker CLI/Compose already exists outside Docker Desktop cask tracking; not installing Docker Desktop over it."
        return 0
      fi
    fi

    remove_path /Applications/Docker.app
    remove_path "$HOME/Applications/Docker.app"
    brew install --cask "$cask"
    installed_cask="$cask"
  fi

  if ! check_docker_desktop_readiness; then
    warn "Docker Desktop CLI artifacts are missing. Reinstalling the cask to restore them."
    brew reinstall --cask "$installed_cask"
    check_docker_desktop_readiness
  fi
}

configure_docker_desktop_quiet_defaults() {
  local settings_dir="$HOME/Library/Group Containers/group.com.docker"
  local settings_file="$settings_dir/settings-store.json"
  local legacy_settings_file="$settings_dir/settings.json"
  local file_to_write="$settings_file"

  if is_safe_mode &&
    ! docker_desktop_cask_token >/dev/null 2>&1 &&
    [ ! -e /Applications/Docker.app ] &&
    [ ! -L /Applications/Docker.app ] &&
    [ ! -e "$HOME/Applications/Docker.app" ] &&
    [ ! -L "$HOME/Applications/Docker.app" ]; then
    safe_skip "Docker Desktop is not installed; not creating Docker Desktop settings."
    return 0
  fi

  # Docker Desktop's current macOS settings store is settings-store.json. Older
  # versions used settings.json, so preserve that path if it already exists.
  if [ ! -e "$settings_file" ] && [ -e "$legacy_settings_file" ]; then
    file_to_write="$legacy_settings_file"
  fi

  mkdir -p "$settings_dir"

  DOCKER_DESKTOP_SETTINGS="$file_to_write" \
    DOCKER_DESKTOP_SAFE_MODE="$([ "$BOOTSTRAP_MODE" = "safe" ] && printf true || printf false)" \
    node <<'NODE'
const fs = require("fs");
const path = process.env.DOCKER_DESKTOP_SETTINGS;
const safeMode = process.env.DOCKER_DESKTOP_SAFE_MODE === "true";

let settings = {};

if (fs.existsSync(path)) {
  try {
    settings = JSON.parse(fs.readFileSync(path, "utf8"));
  } catch (error) {
    if (safeMode) {
      console.log(`Safe mode: ${path} is not valid JSON; not rewriting Docker Desktop settings.`);
      process.exit(0);
    }

    const backup = `${path}.invalid-${Date.now()}.bak`;
    fs.copyFileSync(path, backup);
    settings = {};
  }
}

const quietDefaults = {
  // Avoid background network/update/analysis work unless the user opts in.
  // Startup-at-login is handled separately through macOS login items and
  // user LaunchAgents because Docker does not document that as a settings key.
  analyticsEnabled: false,
  silentModulesUpdate: false,
  disableUpdate: true
};

let changed = false;

for (const [key, value] of Object.entries(quietDefaults)) {
  if (safeMode && Object.prototype.hasOwnProperty.call(settings, key)) {
    continue;
  }

  if (settings[key] !== value) {
    settings[key] = value;
    changed = true;
  }
}

if (!changed && fs.existsSync(path)) {
  console.log("Docker Desktop quiet defaults are already present; skipping.");
  process.exit(0);
}

fs.writeFileSync(path, `${JSON.stringify(settings, null, 2)}\n`);
console.log(`${safeMode ? "Ensured missing" : "Enforced"} Docker Desktop quiet defaults in ${path}.`);
NODE

  if is_unsafe_mode; then
    osascript <<'APPLESCRIPT' >/dev/null 2>&1 || true
tell application "System Events"
  repeat with itemName in {"Docker", "Docker Desktop"}
    if exists login item itemName then
      delete login item itemName
    end if
  end repeat
end tell
APPLESCRIPT

    while IFS= read -r launch_agent; do
      launchctl bootout "gui/$(id -u)" "$launch_agent" >/dev/null 2>&1 || true
      remove_path "$launch_agent"
    done < <(find "$HOME/Library/LaunchAgents" -maxdepth 1 \( -iname '*docker*' -o -iname '*com.docker*' \) -print 2>/dev/null || true)
  else
    safe_skip "not removing Docker login items or user LaunchAgents."
  fi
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

  if is_safe_mode && [ -n "$install_path" ]; then
    safe_skip "pay-respects already exists at $install_path; not replacing it with the upstream installer."
    return 0
  fi

  if is_safe_mode &&
    { [ -e "$bin_dir/pay-respects" ] ||
      [ -e "$bin_dir/_pay-respects-module-100-runtime-rules" ] ||
      [ -e "$bin_dir/_pay-respects-fallback-100-request-ai" ]; }; then
    safe_skip "partial pay-respects files already exist in $bin_dir; not overwriting them."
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

load_nvm_for_script() {
  if [ -s "$BREW_PREFIX/opt/nvm/nvm.sh" ]; then
    # shellcheck source=/dev/null
    . "$BREW_PREFIX/opt/nvm/nvm.sh"
    return 0
  fi

  if [ -s "$HOME/.nvm/nvm.sh" ]; then
    # shellcheck source=/dev/null
    . "$HOME/.nvm/nvm.sh"
    return 0
  fi

  return 1
}

generate_completion_if_supported() {
  local command_name="$1"
  local base_name="$2"
  local target_dir="$HOME/.zsh/completions"
  local target="$target_dir/_$base_name"
  local tmp_file

  command -v "$command_name" >/dev/null 2>&1 || return 0
  mkdir -p "$target_dir"

  if is_safe_mode && [ -e "$target" ]; then
    safe_skip "$target already exists; not overwriting generated completion."
    return 0
  fi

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

  if is_safe_mode && [ -e "$settings" ]; then
    safe_skip "$settings already exists; not rewriting Gemini settings."
    return 0
  fi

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

  if is_safe_mode && [ -e "$settings" ]; then
    safe_skip "$settings already exists; not rewriting Wave settings."
    return 0
  fi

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

read -r -d '' HOMEBREW_SHELLENV <<'ZSH' || true
# Homebrew
if [[ -z ${HOMEBREW_PREFIX:-} && -x /opt/homebrew/bin/brew ]]; then
  eval "$(/opt/homebrew/bin/brew shellenv)"
elif [[ -z ${HOMEBREW_PREFIX:-} && -x /usr/local/bin/brew ]]; then
  eval "$(/usr/local/bin/brew shellenv)"
fi
ZSH

read -r -d '' ZPROFILE_CUSTOM_ENV <<'ZSH' || true
# Custom Env Vars
# User-local command installs
local_bin="$HOME/.local/bin"
case ":$PATH:" in
  *":$local_bin:"*) ;;
  *) export PATH="$local_bin:$PATH" ;;
esac
unset local_bin

# Use vim as editor
export EDITOR='vim'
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

read -r -d '' ZSHRC_DEV_TOOLS <<'ZSH' || true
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

read -r -d '' ZSHRC_ALIASES <<'ZSH' || true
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

SSH_CONFIG='Host *
  AddKeysToAgent yes
  UseKeychain yes
  IdentityFile ~/.ssh/id_ed25519'

log "Bootstrap mode: $BOOTSTRAP_MODE"
if is_unsafe_mode; then
  warn "Unsafe reset mode can remove or replace overlapping command paths, apps, caches, npm globals, and managed config blocks."
  if ! confirm_step "Continue with unsafe reset mode?" "N"; then
    echo "Aborted before making reset-mode changes."
    exit 1
  fi
fi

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

if is_unsafe_mode; then
  brew analytics off >/dev/null 2>&1 || true
else
  safe_skip "not changing Homebrew analytics setting."
fi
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
_dura_was_installed=0
if brew_formula_installed dura; then
  _dura_was_installed=1
fi
install_formula dura dura cleanup_dura_install
if is_unsafe_mode || [ "$_dura_was_installed" = "0" ]; then
  brew services start dura
  launchctl kickstart -kp "gui/$(id -u)/homebrew.mxcl.dura" >/dev/null 2>&1 || true
else
  safe_skip "dura was already installed; not changing its launchd service state."
fi
unset _dura_was_installed

log "Python and Node"
install_formula uv uv cleanup_uv_install
_nvm_preexisting=0
if brew_formula_installed nvm || [ -s "$HOME/.nvm/nvm.sh" ]; then
  _nvm_preexisting=1
fi

if is_safe_mode && [ ! -s "$BREW_PREFIX/opt/nvm/nvm.sh" ] && [ -s "$HOME/.nvm/nvm.sh" ]; then
  safe_skip "existing upstream nvm found at $HOME/.nvm/nvm.sh; not installing Homebrew nvm over it."
else
  install_formula nvm "" cleanup_nvm_install
fi

if is_unsafe_mode; then
  cleanup_node_pkg_install
else
  safe_skip "not removing pkg-installer Node/npm artifacts from /usr/local."
fi

mkdir -p "$HOME/.nvm"
export NVM_DIR="$HOME/.nvm"

if load_nvm_for_script; then
  if is_safe_mode && [ "$_nvm_preexisting" = "1" ]; then
    safe_skip "nvm was already present; not changing Node versions, default alias, or Corepack state."
    nvm use default >/dev/null 2>&1 || true
  else
    # Install Node LTS now; future shells lazy-load nvm.
    nvm install --lts
    nvm alias default 'lts/*'
    nvm use default
    corepack enable
  fi
else
  warn "nvm is not available after install step; skipping Node LTS setup."
fi
unset _nvm_preexisting
cleanup_npm_global_ai_installs

log "Containers"
install_docker_desktop
configure_docker_desktop_quiet_defaults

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
_ssh_dir_existed=0
_ssh_key_existed=0
_ssh_pub_existed=0
_ssh_config_existed=0

if [ -d "$HOME/.ssh" ]; then
  _ssh_dir_existed=1
fi
if [ -f "$HOME/.ssh/id_ed25519" ]; then
  _ssh_key_existed=1
fi
if [ -f "$HOME/.ssh/id_ed25519.pub" ]; then
  _ssh_pub_existed=1
fi
if [ -f "$HOME/.ssh/config" ]; then
  _ssh_config_existed=1
fi

mkdir -p "$HOME/.ssh"
if is_unsafe_mode || [ "$_ssh_dir_existed" = "0" ]; then
  chmod 700 "$HOME/.ssh"
else
  safe_skip "$HOME/.ssh already exists; not changing directory permissions."
fi

if [ ! -f "$HOME/.ssh/id_ed25519" ]; then
  ssh-keygen -t ed25519 -C "developer@example.com" -f "$HOME/.ssh/id_ed25519" -N ""
fi

if [ ! -f "$HOME/.ssh/id_ed25519.pub" ]; then
  ssh-keygen -y -f "$HOME/.ssh/id_ed25519" > "$HOME/.ssh/id_ed25519.pub"
fi

if is_unsafe_mode || [ "$_ssh_key_existed" = "0" ]; then
  chmod 600 "$HOME/.ssh/id_ed25519"
else
  safe_skip "$HOME/.ssh/id_ed25519 already exists; not changing private-key permissions."
fi

if is_unsafe_mode || [ "$_ssh_pub_existed" = "0" ]; then
  chmod 644 "$HOME/.ssh/id_ed25519.pub"
else
  safe_skip "$HOME/.ssh/id_ed25519.pub already exists; not changing public-key permissions."
fi

ensure_managed_block "$HOME/.ssh/config" "# >>> bootstrap ssh config >>>" "$SSH_CONFIG"
if is_unsafe_mode || [ "$_ssh_config_existed" = "0" ]; then
  chmod 600 "$HOME/.ssh/config"
else
  safe_skip "$HOME/.ssh/config already exists; not changing config permissions."
fi

if is_unsafe_mode || [ "$_ssh_key_existed" = "0" ]; then
  ssh-add --apple-use-keychain "$HOME/.ssh/id_ed25519" >/dev/null 2>&1 || true
else
  safe_skip "$HOME/.ssh/id_ed25519 already existed; not adding it to ssh-agent/keychain."
fi

unset _ssh_dir_existed _ssh_key_existed _ssh_pub_existed _ssh_config_existed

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
if is_unsafe_mode; then
  brew completions link >/dev/null 2>&1 || true
else
  safe_skip "not creating/updating Homebrew completion symlinks."
fi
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

# ---- rerun/idempotency and customized-machine impact notes ----
# This script has two intentionally different modes.
#
# Safe mode is the default: ./new-machine-bootstrap.sh or
# ./new-machine-bootstrap.sh --safe
# - Goal: install missing bootstrap pieces without deleting, replacing, or
#   "repairing" an existing customized setup.
# - Existing Homebrew formulae and casks are skipped.
# - If a formula's command already exists through another install channel, the
#   Homebrew formula is skipped rather than taking over that command name.
# - If a generic cask command name already exists, that cask is skipped rather
#   than taking over that command name.
# - Existing app bundles for Codex.app, OpenCode.app, Wave.app, Cursor.app, or
#   Docker.app that are not tracked by Homebrew are left alone and the matching
#   cask install is skipped.
# - Existing JetBrains Mono Nerd Font files in ~/Library/Fonts or
#   /Library/Fonts cause the optional font cask to be skipped.
# - Existing managed config blocks in ~/.zprofile, ~/.zshrc, and ~/.ssh/config
#   are left unchanged. Missing blocks are appended to the end of the file.
# - Existing Gemini and Wave JSON settings files are left unchanged. Defaults
#   are written only when the file is absent.
# - Existing generated completions in ~/.zsh/completions are left unchanged.
# - Existing ~/.ssh permissions, private/public keys, config permissions, and
#   ssh-agent/keychain state are left unchanged. Missing SSH pieces are created.
# - Existing nvm installs are left unchanged, and Node versions, default aliases,
#   and Corepack state are not changed for an existing Node setup.
# - Existing Dura launchd service state is left unchanged on rerun.
# - Homebrew analytics and Homebrew completion symlinks are not modified.
# - Standalone Docker formulae, docker command paths, npm globals, uv caches,
#   nvm scripts, pkg-installer Node files, app bundles, and user-local command
#   paths are not removed.
# - Docker Desktop quiet settings are created or filled in only for missing
#   documented keys. Existing Docker Desktop settings, login items, and
#   LaunchAgents are not removed or overwritten.
# - Docker readiness is checked with a bounded docker info call. If Docker
#   Desktop has not completed first-run setup, safe mode prints manual launch
#   instructions and does not open Docker automatically.
#
# Unsafe reset mode: ./new-machine-bootstrap.sh --unsafe
# Alias: ./new-machine-bootstrap.sh --reset
# - Goal: aggressively converge this Mac onto the bootstrap-owned setup.
# - Prompts once before reset behavior unless --yes or BOOTSTRAP_ASSUME_YES=1
#   is used.
# - Reinstalls Homebrew formulae and casks managed by this script when they are
#   already installed.
# - Removes overlapping unmanaged command paths so Homebrew formulae/casks win.
# - Replaces managed blocks in ~/.zprofile, ~/.zshrc, and ~/.ssh/config.
# - Rewrites Gemini and Wave settings, backing up invalid JSON first.
# - Overwrites generated opencode/gemini zsh completions.
# - Normalizes SSH permissions and adds the key to ssh-agent/keychain.
# - Restarts/kickstarts the Dura launchd service.
# - Turns Homebrew analytics off and links Homebrew completions.
# - Enforces Docker Desktop quiet settings and removes Docker login items or
#   user LaunchAgents that would start Docker in the background at login.
#
# Generally no-op or low-impact in both modes:
# - Xcode Command Line Tools are skipped when xcode-select already has a path.
# - Homebrew is loaded from /opt/homebrew or /usr/local when present; installed
#   only when neither path contains brew.
# - Git config keys are only written when missing. Existing user.name,
#   user.email, init.defaultBranch, pull.rebase, rebase.autoStash, fetch.prune,
#   push.default, core.pager, interactive.diffFilter, delta.navigate, and
#   delta.side-by-side values are preserved.
# - Existing ~/.ssh/id_ed25519 and ~/.ssh/id_ed25519.pub files are never
#   deleted by this script.
# - The script does not write API keys, OAuth tokens, provider IDs, .env files,
#   Docker contexts, Docker images, Docker volumes, or repo-level project files.
#
# Formulae managed by the script:
# - curl, git, git-lfs, jq, yq, wget, gnupg, pinentry-mac, age, ripgrep, fd,
#   bat, eza, tree, hyperfine, watch, ShellCheck, shfmt, git-delta, lazygit,
#   pre-commit, gitleaks, zstd, zsh-completions, zsh-autosuggestions,
#   zsh-syntax-highlighting, starship, fzf, fzf-tab, zoxide, atuin, direnv,
#   dura, uv, nvm, opencode, and gemini-cli.
#
# Casks managed by the script:
# - codex, docker-desktop, codex-app, opencode-desktop, wave, cursor, and
#   font-jetbrains-mono-nerd-font.
#
# Unsafe reset command/path removals:
# - remove_unmanaged_command_paths checks every executable found by type -a -P
#   for a managed command name. It skips /bin, /sbin, /usr/bin, and /usr/sbin.
# - It can remove matching command paths under ~/.cargo/bin, ~/.local/bin,
#   ~/bin, ~/.opencode/bin, ~/.codex/bin, ~/.gemini/bin, /opt/homebrew/bin,
#   and /usr/local/bin.
# - When REMOVE_CURRENT_BREW_BIN=1 is set, it can also remove matching commands
#   from the current Homebrew prefix's bin/sbin before reinstalling/installing
#   the intended formula.
# - Practically, unsafe mode can remove custom or manually installed commands
#   named curl, git, gpg, rg, fd, bat, eza, delta, lazygit, pre-commit,
#   gitleaks, starship, fzf, zoxide, atuin, direnv, dura, uv, uvx, opencode,
#   gemini, pay-respects, docker, docker-compose, docker-buildx, or Docker
#   credential helpers when they live in those paths.
#
# Unsafe reset formula-specific effects:
# - uv: removes unmanaged uv/uvx command paths and deletes ~/.local/share/uv
#   and ~/.cache/uv. This can clear uv-managed state, caches, downloaded
#   interpreters, or project speedups.
# - nvm: removes ~/.nvm/nvm.sh, ~/.nvm/bash_completion, ~/.nvm/nvm-exec, and
#   ~/.nvm/install.sh. Existing Node versions under ~/.nvm/versions are not
#   directly removed, but manual/upstream nvm shims can be replaced by the
#   Homebrew nvm flow.
# - Node/npm: on Apple Silicon or any setup where Homebrew prefix is not
#   /usr/local, removes common macOS pkg-installer Node artifacts under
#   /usr/local/bin, /usr/local/include, /usr/local/lib/node_modules,
#   /usr/local/share/doc, /usr/local/share/man, and /usr/local/share/systemtap.
#   On Intel Homebrew at /usr/local with brew node installed, those removals are
#   skipped. The script then installs/uses current Node LTS via nvm and enables
#   Corepack.
# - npm globals: @openai/codex, @google/gemini-cli, and opencode-ai are
#   uninstalled from the active global npm environment if npm is available.
# - Dura: brew services start dura and launchctl kickstart are run.
# - pay-respects: matching command paths are removed unless the expected
#   ~/.local/bin command and module executables are already complete.
#
# Unsafe reset cask/app effects:
# - install_app_cask removes ~/Applications/<App>.app for already tracked casks
#   and removes /Applications/<App>.app plus ~/Applications/<App>.app before a
#   first Homebrew cask install. This affects Codex.app, OpenCode.app, Wave.app,
#   and Cursor.app.
# - Existing Homebrew-managed casks are reinstalled in unsafe mode. This can
#   replace app bundles while generally leaving app support data outside the app
#   bundle alone.
# - The JetBrains Mono Nerd Font cask is optional: install/reinstall failures
#   are warned about without stopping the script.
# - Docker Desktop is treated as the source of truth for docker and Docker
#   Compose v2. Unsafe mode uninstalls standalone brew formulae named docker,
#   docker-completion, docker-compose, docker-compose-completion, and
#   docker-buildx, removes matching unmanaged Docker command paths, removes
#   /usr/local/cli-plugins/docker-compose, and reinstalls Docker Desktop when it
#   is already tracked by Homebrew.
# - Homebrew cask installs Docker Desktop and its CLI/Compose links, but first
#   launch may still be required to accept Docker terms, initialize settings,
#   choose CLI/socket setup, and start the daemon. The script checks runtime
#   readiness with a bounded docker info call and prints first-run instructions
#   when the daemon is not ready. It does not auto-launch Docker Desktop.
# - Docker Desktop settings are written to
#   ~/Library/Group Containers/group.com.docker/settings-store.json, or the
#   older settings.json path if that already exists. The bootstrap only writes
#   documented Docker Desktop settings keys: analyticsEnabled false,
#   silentModulesUpdate false, and disableUpdate true. Startup-at-login is
#   handled in unsafe mode by removing macOS login items and user LaunchAgents,
#   not by inventing undocumented Docker settings. The script intentionally does
#   not configure Kubernetes, extensions, Docker AI/model runner, MCP Toolkit,
#   SBOM/background indexing, or Docker terminal settings, and it does not
#   delete Docker containers, images, volumes, contexts, or the privileged
#   helper com.docker.vmnetd. It also intentionally avoids Docker's raw
#   Docker.app/Contents/MacOS/install --user=<user> path while Homebrew cask is
#   the installation source of truth.
#
# Shell/session behavior after any mode that appends or replaces shell blocks:
# - ~/.local/bin is prepended in managed zprofile/zshrc blocks, which can make
#   bootstrap-installed user-local commands win over later PATH entries.
# - EDITOR and VISUAL are set to vim, PAGER is set to less, LESS
#   is set to -NFRQ, CLICOLOR is enabled, and fzf defaults are set to fd.
# - The zshrc block initializes fzf, fzf-tab, zoxide, atuin, direnv, nvm lazy
#   loading, Codex completion, starship, pay-respects, zsh-autosuggestions, and
#   zsh-syntax-highlighting when available.
# - Aliases for ls/ll/la/lbin, cat, less, grep, e, v, c, git shortcuts,
#   reload, and parent-directory navigation are written inside the managed
#   aliases block.
# - Telemetry/privacy environment variables are exported in the managed zshrc
#   block. This can affect tools beyond this script when they honor DO_NOT_TRACK
#   or the DISABLE_* variables.
#
# Operational gotchas:
# - Because the script uses set -euo pipefail, most unexpected command failures
#   stop the run. Optional cask install failures and some launchctl/open/ssh-add
#   calls are intentionally tolerated.
# - In noninteractive mode without --yes, confirm_step returns "no" for prompts;
#   this can skip sudo warming, Xcode CLT prompting, Privacy pane opening, and
#   unsafe reset confirmation. With --yes or BOOTSTRAP_ASSUME_YES=1, default
#   prompts are accepted.
# - Safe mode is conservative, not magical: installing a missing Homebrew
#   formula or cask can still add new files and may fail if Homebrew itself sees
#   conflicts. The script avoids known destructive cleanup/replacement paths in
#   safe mode and logs each intentional skip.
