# Homebrew upgrade helpers for macOS (sourced by runcoms/zshrc).
#
# Provides:
#   - brew-up:       Updates Homebrew, upgrades formulae, autoremoves, cleans up, and runs doctor.
#   - brew-up-casks: Upgrades outdated unpinned casks sequentially and clears cache per app to save disk space.

# default upgrade commands, leave casks alone
alias brew-up='brew update && brew upgrade -y --formula && brew autoremove && brew cleanup && brew doctor'

# Upgrades casks one by one & clears cache per app to prevent running out of disk space
brew-up-casks() {
  setopt localtraps
  unsetopt monitor
  unsetopt bg_nice

  local interrupted=0
  TRAPINT() {
    interrupted=1
    echo -e "\n🛑 Aborted by user."
    return 130
  }

  local pinned=($(brew list --pinned 2>/dev/null))
  local raw_casks=($(brew outdated --cask | awk '{print $1}'))
  local casks=(${raw_casks:|pinned})

  if [[ ${#casks[@]} -eq 0 ]]; then
    echo -e "\n✨ No unpinned casks to upgrade."
    return 0
  fi

  echo -e "\n📋 Outdated Unpinned Casks (${#casks[@]} total):"
  printf '  • %s\n' "${casks[@]}"

  # Set up temporary SUDO_ASKPASS helper so Homebrew subprocesses don't prompt for password
  local passfile=$(mktemp "${TMPDIR:-/tmp}/brew_up_pass.XXXXXX")
  local askpass=$(mktemp "${TMPDIR:-/tmp}/brew_up_askpass.XXXXXX")
  chmod 600 "$passfile"
  chmod 700 "$askpass"

  trap 'rm -f "$passfile" "$askpass" 2>/dev/null; kill "$sudo_pid" 2>/dev/null; unset SUDO_ASKPASS' EXIT

  read -r -s "?🔐 Enter sudo password for upgrades: " pass_input
  echo ""

  if [[ -z "$pass_input" ]]; then
    echo "❌ Password cannot be empty."
    return 1
  fi

  printf '%s' "$pass_input" >| "$passfile"
  printf '#!/bin/sh\ncat "%s"\n' "$passfile" >| "$askpass"
  chmod +x "$askpass"
  export SUDO_ASKPASS="$askpass"

  # Validate password upfront
  if ! sudo -A -v 2>/dev/null; then
    echo "❌ Incorrect sudo password."
    return 1
  fi

  # Keep timestamp refreshed in background
  while true; do sudo -A -n true 2>/dev/null; sleep 50; done 2>/dev/null &
  local sudo_pid=$!

  echo -e "\n🚀 Upgrading ${#casks[@]} unpinned cask(s) sequentially..."
  for cask in "${casks[@]}"; do
    if [[ $interrupted -eq 1 ]]; then
      return 130
    fi

    # Refresh sudo timestamp before upgrading each cask
    sudo -A -n true 2>/dev/null

    brew upgrade --cask --force "$cask"
    local exit_code=$?

    # Stop immediately if interrupted by user (Ctrl+C / SIGINT)
    if [[ $interrupted -eq 1 || $exit_code -eq 130 || $exit_code -gt 128 ]]; then
      echo -e "\n🛑 Aborted by user."
      return 130
    fi

    brew cleanup --prune=all
  done
}
