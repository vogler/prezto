# Homebrew upgrade helpers for macOS (sourced by runcoms/zshrc).
#
# Provides:
#   - brew-up:       Updates Homebrew, upgrades formulae, autoremoves, cleans up, and runs doctor.
#   - brew-up-casks: Upgrades outdated unpinned casks sequentially with --no-quit (so running apps
#                    aren't killed mid-session), clears cache after each cask to save disk space,
#                    and offers an fzf multi-select picker afterward to gracefully restart any
#                    upgraded apps that were running.

# Default upgrade command, leaving casks alone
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

  local -a pinned=($(brew list --pinned --cask 2>/dev/null))
  local -a raw_casks=($(brew outdated --cask | awk '{print $1}'))
  local -a casks=(${raw_casks:|pinned})

  if [[ ${#casks[@]} -eq 0 ]]; then
    echo -e "\n✨ No unpinned casks to upgrade."
    return 0
  fi

  echo -e "\n📋 Outdated Unpinned Casks (${#casks[@]} total):"
  printf '  • %s\n' "${casks[@]}"

  # Map each queued cask to its installed .app path(s) upfront to track running apps
  local -A cask_apps=()
  local app_token app_entry app_path
  while IFS=$'\t' read -r app_token app_entry; do
    [[ -z "$app_token" || -z "$app_entry" ]] && continue
    if [[ "$app_entry" == /* ]]; then
      app_path="$app_entry"
    else
      app_path="/Applications/${app_entry:t}"
    fi
    if [[ -n "${cask_apps[$app_token]:-}" ]]; then
      cask_apps[$app_token]+=$'\n'"$app_path"
    else
      cask_apps[$app_token]="$app_path"
    fi
  done < <(brew info --json=v2 --cask "${casks[@]}" 2>/dev/null \
    | jq -r '
      .casks[] | .token as $t |
      .artifacts[]? | select(.app?) | .app |
      ((map(select(type == "object" and .target) | .target) | first) //
       (map(select(type == "string")) | first)) as $a |
      select($a != null) | "\($t)\t\($a)"
    ')

  # Set up temporary SUDO_ASKPASS helper so Homebrew subprocesses don't prompt for password
  local passfile=$(mktemp "${TMPDIR:-/tmp}/brew_up_pass.XXXXXX")
  local askpass=$(mktemp "${TMPDIR:-/tmp}/brew_up_askpass.XXXXXX")
  local sudo_pid=""
  chmod 600 "$passfile"
  chmod 700 "$askpass"

  trap 'rm -f "$passfile" "$askpass" 2>/dev/null; [[ -n "$sudo_pid" ]] && kill "$sudo_pid" 2>/dev/null; unset SUDO_ASKPASS' EXIT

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
  sudo_pid=$!

  local -a upgraded_running_apps=()
  local -a running_before=()
  local cask exit_code ap bid

  echo -e "\n🚀 Upgrading ${#casks[@]} unpinned cask(s) sequentially (--no-quit)..."
  for cask in "${casks[@]}"; do
    if [[ $interrupted -eq 1 ]]; then
      [[ ${#upgraded_running_apps[@]} -gt 0 ]] && _brew_up_casks_restart_apps --list-only "${upgraded_running_apps[@]}"
      return 130
    fi

    # Refresh sudo timestamp before upgrading each cask
    sudo -A -n true 2>/dev/null

    # Check which of this cask's .app bundles are running before upgrade
    running_before=()
    if [[ -n "${cask_apps[$cask]:-}" ]]; then
      while IFS= read -r ap; do
        [[ -n "$ap" && -n "$(lsappinfo find bundlepath="$ap" 2>/dev/null)" ]] && running_before+=("$ap")
      done <<< "${cask_apps[$cask]}"
    fi

    brew upgrade --cask --no-quit --force "$cask"
    exit_code=$?

    if [[ $exit_code -eq 0 && ${#running_before[@]} -gt 0 ]]; then
      for ap in "${running_before[@]}"; do
        bid=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$ap/Contents/Info.plist" 2>/dev/null || true)
        upgraded_running_apps+=("$cask"$'\t'"$ap"$'\t'"$bid")
      done
    fi

    # Stop immediately if interrupted by user (Ctrl+C / SIGINT)
    if [[ $interrupted -eq 1 || $exit_code -eq 130 || $exit_code -gt 128 ]]; then
      echo -e "\n🛑 Aborted by user."
      [[ ${#upgraded_running_apps[@]} -gt 0 ]] && _brew_up_casks_restart_apps --list-only "${upgraded_running_apps[@]}"
      return 130
    fi

    brew cleanup --prune=all
  done

  [[ ${#upgraded_running_apps[@]} -gt 0 ]] && _brew_up_casks_restart_apps "${upgraded_running_apps[@]}"
}

# Lists running apps upgraded with --no-quit and offers fzf multi-select to gracefully restart them
_brew_up_casks_restart_apps() {
  local list_only=0
  if [[ "${1:-}" == "--list-only" ]]; then
    list_only=1
    shift
  fi
  [[ $# -eq 0 ]] && return 0

  local active_term_bid=""
  case "${TERM_PROGRAM:-}" in
    ghostty) active_term_bid="com.mitchellh.ghostty" ;;
    iTerm.app) active_term_bid="com.googlecode.iterm2" ;;
    WezTerm) active_term_bid="com.github.wez.wezterm" ;;
    WarpTerminal) active_term_bid="dev.warp.Warp-Stable" ;;
  esac
  [[ -z "$active_term_bid" && -n "${KITTY_WINDOW_ID:-}" ]] && active_term_bid="net.kovidgoyal.kitty"
  [[ -z "$active_term_bid" && -n "${ALACRITTY_WINDOW_ID:-}" ]] && active_term_bid="org.alacritty"

  local -a rows=()
  local entry cask app_path bid label
  for entry in "$@"; do
    IFS=$'\t' read -r cask app_path bid <<< "$entry"
    label="${app_path:t} ($cask)"
    [[ -n "$active_term_bid" && "$bid" == "$active_term_bid" ]] && label+=" [active terminal]"
    rows+=("$label"$'\t'"$cask"$'\t'"$app_path"$'\t'"$bid")
  done

  echo -e "\n🔄 Upgraded apps that were running (restart to apply the new version):"
  for entry in "${rows[@]}"; do
    echo "  • ${entry%%$'\t'*}"
  done

  if [[ $list_only -eq 1 ]] || ! (( $+commands[fzf] )) || [[ ! -t 0 || ! -t 1 ]]; then
    return 0
  fi

  local selected
  selected=$(printf '%s\n' "${rows[@]}" | fzf -m \
    --height=40% --layout=reverse --border \
    --delimiter=$'\t' --with-nth=1 \
    --prompt='Restart apps> ' \
    --header='Tab: toggle • Ctrl-A: select all • Enter: restart selected • Esc: skip' \
    --bind='ctrl-a:select-all') || return 0

  [[ -z "$selected" ]] && return 0

  local lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  local deferred_term=""
  local line waited
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    IFS=$'\t' read -r label cask app_path bid <<< "$line"
    if [[ -n "$active_term_bid" && "$bid" == "$active_term_bid" ]]; then
      deferred_term="$line"
      continue
    fi

    echo "🔄 Restarting ${app_path:t}..."
    if [[ -n "$bid" ]]; then
      osascript -e "tell application id \"$bid\" to quit" 2>/dev/null
      waited=0
      while [[ $waited -lt 32 ]] && [[ -n "$(lsappinfo find CFBundleIdentifier="$bid" 2>/dev/null)" ]]; do
        sleep 0.25
        (( waited++ ))
      done
      if [[ -n "$(lsappinfo find CFBundleIdentifier="$bid" 2>/dev/null)" ]]; then
        echo "⚠️  ${app_path:t} did not quit (may have unsaved changes); please restart it manually."
        continue
      fi
      [[ -x "$lsregister" ]] && "$lsregister" -f "$app_path" 2>/dev/null
      open -b "$bid"
    else
      open -a "$app_path"
    fi
  done <<< "$selected"

  # Restart active terminal last in a detached subshell so it survives quitting
  if [[ -n "$deferred_term" ]]; then
    IFS=$'\t' read -r label cask app_path bid <<< "$deferred_term"
    echo "🔄 Restarting active terminal (${app_path:t})..."
    nohup sh -c '
      sleep 0.5
      osascript -e "tell application id \"$1\" to quit" 2>/dev/null
      i=0
      while [ $i -lt 32 ] && [ -n "$(lsappinfo find CFBundleIdentifier="$1" 2>/dev/null)" ]; do
        sleep 0.25
        i=$((i + 1))
      done
      if [ -z "$(lsappinfo find CFBundleIdentifier="$1" 2>/dev/null)" ]; then
        [ -x "$3" ] && "$3" -f "$2" 2>/dev/null
        open -b "$1"
      fi
    ' _ "$bid" "$app_path" "$lsregister" >/dev/null 2>&1 &!
  fi
}
