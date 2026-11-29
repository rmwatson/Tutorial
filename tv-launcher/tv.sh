#!/usr/bin/env bash
# My Home TV launcher helper for Mac and Linux.
#
#   ./tv.sh backup     Save a snapshot of the TV's apps and settings (changes nothing)
#   ./tv.sh install    Back up, then install My Home and switch on its Home-button service
#   ./tv.sh revert     Put the TV back how it was: switch the service off and uninstall My Home
#   ./tv.sh status     Show what's installed and switched on right now
#   ./tv.sh audit      List every app installed and running on the TV (changes nothing)
#   ./tv.sh remove <app> [app…]
#                      Back up, then switch off apps for your profile (restorable)
#   ./tv.sh restore-apps [app…]
#                      Bring back apps removed with 'remove' (all of them, or just those named)
#   ./tv.sh restore-home
#                      Make sure Google's home screen is switched on and the default
#   ./tv.sh ha-setup <address> <token>
#                      Connect My Home to Home Assistant (e.g. 192.168.1.5:8123 and a long-lived token)
#
# Settings (optional):  TV=192.168.1.42  PORT=5555  APK=/path/to/MyHome.apk
set -euo pipefail

TV="${TV:-192.168.1.42}"
PORT="${PORT:-5555}"
PKG="com.myhome.tvlauncher"
SERVICE="$PKG/$PKG.HomeButtonService"
APK_URL="https://github.com/rmwatson/Tutorial/releases/download/my-home-latest/MyHome.apk"
DIR="$(cd "$(dirname "$0")" && pwd)"
BACKUP="$DIR/tv-backup"
ADB=""
SERIAL="$TV:$PORT"

say() { printf '\n\033[1m%s\033[0m\n' "$*"; }

find_adb() {
  if command -v adb >/dev/null 2>&1; then ADB="$(command -v adb)"; return; fi
  if [ -x "$DIR/platform-tools/adb" ]; then ADB="$DIR/platform-tools/adb"; return; fi
  say "Downloading Google's Android platform tools (adb)…"
  case "$(uname -s)" in
    Darwin) os=darwin ;;
    *) os=linux ;;
  esac
  curl -fL -o "$DIR/platform-tools.zip" "https://dl.google.com/android/repository/platform-tools-latest-$os.zip"
  unzip -q -o "$DIR/platform-tools.zip" -d "$DIR"
  rm -f "$DIR/platform-tools.zip"
  ADB="$DIR/platform-tools/adb"
}

tvsh() { "$ADB" -s "$SERIAL" shell "$@" | tr -d '\r'; }

connect() {
  find_adb
  say "Connecting to the TV at $SERIAL…"
  "$ADB" connect "$SERIAL" >/dev/null || true
  local waits=0 told=""
  for _ in $(seq 1 60); do
    state="$("$ADB" -s "$SERIAL" get-state 2>&1 || true)"
    case "$state" in
      *unauthorized*)
        [ -z "$told" ] && echo "Look at the TV: choose 'Always allow from this computer' and press OK. Waiting…"
        told=1
        waits=$((waits + 1))
        if [ $((waits % 10)) -eq 0 ]; then
          # No answer after ~20 s: the prompt was probably missed, so make the TV ask again.
          echo "No answer yet – asking the TV again…"
          "$ADB" disconnect "$SERIAL" >/dev/null 2>&1 || true
          "$ADB" kill-server >/dev/null 2>&1 || true
          "$ADB" connect "$SERIAL" >/dev/null 2>&1 || true
        fi
        ;;
      device) echo "Connected."; return ;;
      *) "$ADB" connect "$SERIAL" >/dev/null 2>&1 || true ;;
    esac
    sleep 2
  done
  echo "Couldn't connect to $SERIAL."
  if [ -n "$told" ]; then
    echo "The TV never approved this computer. On the TV: Settings > System > Developer options >"
    echo "'Revoke USB debugging authorisations', switch USB debugging off and on, then run this again."
    echo "Tip: turn on 'Disable adb authorization timeout' there so the TV doesn't forget this computer."
  fi
  echo "Check: same Wi-Fi, TV switched on, Settings > System > Developer options > USB debugging is ON."
  echo "If the TV shows 'Wireless debugging' with its own port, run e.g.:  PORT=37123 ./tv.sh $1"
  exit 1
}

take_snapshot() {
  local out="$1"
  mkdir -p "$out"
  tvsh getprop ro.product.model > "$out/model.txt"
  tvsh getprop ro.build.fingerprint >> "$out/model.txt"
  tvsh pm list packages -f > "$out/packages.txt"
  tvsh pm list packages -d > "$out/packages-disabled.txt"
  tvsh settings list system > "$out/settings-system.txt"
  tvsh settings list secure > "$out/settings-secure.txt"
  tvsh settings list global > "$out/settings-global.txt"
  tvsh settings get secure enabled_accessibility_services > "$out/enabled_accessibility_services.txt"
  tvsh settings get secure accessibility_enabled > "$out/accessibility_enabled.txt"
  tvsh cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME \
    > "$out/home-app.txt" 2>&1 || true
}

backup() {
  local stamp; stamp="$(date +%Y%m%d-%H%M%S)"
  say "Backing up the TV to tv-backup/$stamp …"
  take_snapshot "$BACKUP/$stamp"
  # The very first snapshot is kept forever as "original": revert always goes back to it.
  if [ ! -d "$BACKUP/original" ]; then
    if grep -q "[:=]$PKG\$" "$BACKUP/$stamp/packages.txt"; then
      # Running from a second computer: the TV has already been changed, so this isn't its original state.
      echo "Note: My Home is already on the TV, so this isn't the TV's original state."
      echo "      The real original backup is in tv-backup/original on the computer you first set this up"
      echo "      from. Copy that tv-backup folder into this folder to use 'revert' from here."
    else
      cp -R "$BACKUP/$stamp" "$BACKUP/original"
      echo "Saved as the original state too (tv-backup/original)."
    fi
  fi
  echo "Model: $(head -1 "$BACKUP/$stamp/model.txt")"
  echo "Apps installed: $(wc -l < "$BACKUP/$stamp/packages.txt" | tr -d ' ')"
}

install() {
  backup
  local apk="${APK:-$DIR/MyHome.apk}"
  if [ -z "${APK:-}" ]; then
    say "Downloading the newest My Home build…"
    curl -fL -o "$apk" "$APK_URL"
  fi
  say "Installing My Home…"
  "$ADB" -s "$SERIAL" install -r "$apk"

  say "Switching on the Home-button service…"
  local cur; cur="$(tvsh settings get secure enabled_accessibility_services)"
  if [ -z "$cur" ] || [ "$cur" = "null" ]; then
    tvsh settings put secure enabled_accessibility_services "$SERVICE"
  elif [[ ":$cur:" != *":$SERVICE:"* ]]; then
    tvsh settings put secure enabled_accessibility_services "$cur:$SERVICE"
  else
    # Already on: switch it off and on so the updated service (and its Home-button catching) loads.
    local others
    others="$(printf '%s' "$cur" | tr ':' '\n' | grep -v -x -F "$SERVICE" | paste -sd: - || true)"
    if [ -z "$others" ]; then
      tvsh settings delete secure enabled_accessibility_services >/dev/null || true
      sleep 1
      tvsh settings put secure enabled_accessibility_services "$SERVICE"
    else
      tvsh settings put secure enabled_accessibility_services "$others"
      sleep 1
      tvsh settings put secure enabled_accessibility_services "$others:$SERVICE"
    fi
  fi
  tvsh settings put secure accessibility_enabled 1

  tvsh am start -n "$PKG/.MainActivity" >/dev/null
  say "Done! My Home is open on the TV. Press Home on the remote to try it."
  echo "To undo everything:  ./tv.sh revert"
}

revert() {
  say "Putting the TV back how it was…"
  restore_home
  restore_apps
  local cur new
  cur="$(tvsh settings get secure enabled_accessibility_services)"
  # Remove only our service, keeping anything else that's switched on.
  new="$(printf '%s' "$cur" | tr ':' '\n' | grep -v -x -F "$SERVICE" | grep -v -x 'null' | paste -sd: - || true)"
  if [ -z "$new" ]; then
    tvsh settings delete secure enabled_accessibility_services >/dev/null || true
  else
    tvsh settings put secure enabled_accessibility_services "$new"
  fi
  if [ -f "$BACKUP/original/accessibility_enabled.txt" ]; then
    local orig; orig="$(cat "$BACKUP/original/accessibility_enabled.txt")"
    if [ "$orig" = "null" ] || [ -z "$orig" ]; then
      tvsh settings delete secure accessibility_enabled >/dev/null || true
    else
      tvsh settings put secure accessibility_enabled "$orig"
    fi
  fi
  if tvsh pm list packages | grep -q -x "package:$PKG"; then
    "$ADB" -s "$SERIAL" uninstall "$PKG"
  fi
  tvsh input keyevent KEYCODE_HOME

  if [ -d "$BACKUP/original" ]; then
    local now="$BACKUP/after-revert-$(date +%Y%m%d-%H%M%S)"
    take_snapshot "$now"
    say "Compared with the original backup:"
    if diff <(sort "$BACKUP/original/packages.txt") <(sort "$now/packages.txt") >/dev/null \
      && diff "$BACKUP/original/enabled_accessibility_services.txt" "$now/enabled_accessibility_services.txt" >/dev/null; then
      echo "Apps and accessibility settings match the original. The TV is back to how it was."
    else
      echo "Differences (lines with < were there originally, > are there now):"
      diff <(sort "$BACKUP/original/packages.txt") <(sort "$now/packages.txt") || true
      diff "$BACKUP/original/enabled_accessibility_services.txt" "$now/enabled_accessibility_services.txt" || true
    fi
  fi
}

audit() {
  local out="$BACKUP/audit-$(date +%Y%m%d-%H%M%S).txt"
  mkdir -p "$BACKUP"
  {
    echo "== TV"; tvsh getprop ro.product.model; tvsh getprop ro.build.version.release
    echo; echo "== Apps you installed (package, installer)"; tvsh pm list packages -3 -i | sort
    echo; echo "== Built-in apps"; tvsh pm list packages -s | sort
    echo; echo "== Already switched off"; tvsh pm list packages -d | sort
    echo; echo "== Removed for this profile earlier"; [ -f "$BACKUP/removed-apps.txt" ] && cat "$BACKUP/removed-apps.txt" || echo "(none)"
    echo; echo "== Running right now"; tvsh ps -A -o USER,NAME | awk '$1 ~ /^u0_a/ {print $2}' | sort -u
    echo; echo "== Accessibility services"; tvsh settings get secure enabled_accessibility_services
    echo; echo "== Notification listeners"; tvsh settings get secure enabled_notification_listeners
    echo; echo "== Keyboard"; tvsh settings get secure default_input_method
    echo; echo "== Device admins"; tvsh dumpsys device_policy | grep -E '^ *Admin|ComponentInfo' | sed 's/^ *//' | sort -u || true
    echo; echo "== Allowed to draw over other apps"; tvsh cmd appops query-op SYSTEM_ALERT_WINDOW allow 2>/dev/null || true
    echo; echo "== Allowed to install other apps"; tvsh cmd appops query-op REQUEST_INSTALL_PACKAGES allow 2>/dev/null || true
  } | tee "$out"
  say "Saved to ${out#$DIR/}"
}

remove_apps() {
  if [ $# -eq 0 ]; then echo "Usage: ./tv.sh remove <package> [package…]"; exit 1; fi
  backup
  say "Removing for your profile (restore any time with: ./tv.sh restore-apps)…"
  local pkg
  for pkg in "$@"; do
    if [ "$pkg" = "$PKG" ] || [ "$pkg" = "com.google.android.apps.tv.launcherx" ] || [ "$pkg" = "com.google.android.tvlauncher" ]; then
      echo "  skipped $pkg (needed by My Home or the TV)"; continue
    fi
    if ! tvsh pm list packages | grep -q -x "package:$pkg"; then
      echo "  $pkg is not installed – skipped"; continue
    fi
    if tvsh pm uninstall -k --user 0 "$pkg" | grep -q Success; then
      echo "$pkg" >> "$BACKUP/removed-apps.txt"
      echo "  removed $pkg"
    else
      echo "  couldn't remove $pkg – left as it was"
    fi
  done
}

restore_apps() {
  local pkg left="" wanted
  if [ $# -gt 0 ]; then
    # Just the named apps; keep the rest on the removed list.
    wanted="$(printf '%s\n' "$@")"
  else
    if [ ! -s "$BACKUP/removed-apps.txt" ]; then echo "No removed apps to restore."; return; fi
    wanted="$(sort -u "$BACKUP/removed-apps.txt")"
  fi
  say "Bringing back apps…"
  while read -r pkg; do
    [ -z "$pkg" ] && continue
    if tvsh cmd package install-existing "$pkg" | grep -q -i "installed\|success"; then
      echo "  restored $pkg"
    else
      echo "  couldn't restore $pkg"; left="$left$pkg"$'\n'
    fi
  done <<< "$wanted"
  if [ -f "$BACKUP/removed-apps.txt" ]; then
    # Anything restored comes off the removed list; failures stay on it.
    { grep -v -x -F -f <(printf '%s\n' "$wanted") "$BACKUP/removed-apps.txt" || true; printf '%s' "$left"; } \
      | sort -u | sed '/^$/d' > "$BACKUP/removed-apps.tmp"
    mv "$BACKUP/removed-apps.tmp" "$BACKUP/removed-apps.txt"
  fi
}

GOOGLE_HOME="com.google.android.apps.tv.launcherx"

current_home() {
  tvsh cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME | tail -1
}

restore_home() {
  say "Making Google's home screen the default again…"
  if tvsh pm list packages -d | grep -q -x "package:$GOOGLE_HOME"; then
    tvsh pm enable --user 0 "$GOOGLE_HOME" >/dev/null
    echo "  switched Google's home screen back on"
  fi
  if [ -f "$BACKUP/disabled-apps.txt" ]; then
    grep -v -x "$GOOGLE_HOME" "$BACKUP/disabled-apps.txt" > "$BACKUP/disabled-apps.tmp" || true
    mv "$BACKUP/disabled-apps.tmp" "$BACKUP/disabled-apps.txt"
  fi
  tvsh cmd role add-role-holder --user 0 android.app.role.HOME "$GOOGLE_HOME" >/dev/null 2>&1 || true
  tvsh cmd role remove-role-holder --user 0 android.app.role.HOME "$PKG" >/dev/null 2>&1 || true
  echo "Home screen now: $(current_home)"
}

ha_setup() {
  local url="${1:-}" token="${2:-}"
  if [ -z "$url" ] || [ -z "$token" ]; then
    echo "Usage: ./tv.sh ha-setup <address> <token>"
    echo "  address: how you open Home Assistant, e.g. 192.168.1.5:8123"
    echo "  token:   Home Assistant > your profile > Security > Long-lived access tokens > Create token"
    exit 1
  fi
  say "Sending the Home Assistant address and token to My Home…"
  tvsh am start -n "$PKG/.MainActivity" --es ha_url "$url" --es ha_token "$token" >/dev/null
  echo "Done. The TV should say 'Home Assistant connected', and a Home button appears at the top."
}

status() {
  say "TV: $(tvsh getprop ro.product.model)"
  if tvsh pm list packages | grep -q -x "package:$PKG"; then
    echo "My Home: installed ($(tvsh dumpsys package "$PKG" | grep -m1 versionName | tr -d ' '))"
  else
    echo "My Home: not installed"
  fi
  echo "Accessibility services on: $(tvsh settings get secure enabled_accessibility_services)"
}

cmd="${1:-}"
case "$cmd" in
  backup|install|revert|status) connect "$cmd"; "$cmd" ;;
  ha-setup) connect "$cmd"; ha_setup "${2:-}" "${3:-}" ;;
  audit) connect "$cmd"; audit ;;
  restore-home) connect "$cmd"; restore_home ;;
  remove) connect "$cmd"; shift; remove_apps "$@" ;;
  restore-apps) connect "$cmd"; shift; restore_apps "$@" ;;
  *) sed -n '2,19p' "$0"; exit 1 ;;
esac
