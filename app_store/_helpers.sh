#!/bin/bash
# Shared helper functions for app_store scripts.
# Requires APP_STORE_DIR to be set by the calling wrapper script.

if [ -z "$APP_STORE_DIR" ]; then
  echo "Error: APP_STORE_DIR must be set before sourcing _helpers.sh"
  exit 1
fi

WORKFLOWS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$WORKFLOWS_DIR"
# The project the store data belongs to. Three layouts are supported:
#   <project>/app_store            classic: the app is the parent folder
#   <repo>/app_store + <repo>/rn   combined repo: the React Native app is rn/
#   PROJECT_DIR preset by caller   anything else (e.g. a nested second product)
if [ -n "${PROJECT_DIR:-}" ]; then
  PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd)"
elif [ ! -f "$APP_STORE_DIR/../package.json" ] && [ -f "$APP_STORE_DIR/../rn/package.json" ]; then
  PROJECT_DIR="$(cd "$APP_STORE_DIR/../rn" && pwd)"
else
  PROJECT_DIR="$(cd "$APP_STORE_DIR/.." && pwd)"
fi

SCREENS_JSON="$APP_STORE_DIR/screens.json"
INFO_JSON="$APP_STORE_DIR/info.json"
LANGUAGES_JSON="$APP_STORE_DIR/languages.json"
PATHS_JSON="$APP_STORE_DIR/paths.json"
BUILDS_DIR="$APP_STORE_DIR/builds"

SCHEME=$(jq -r '.app.scheme' "$INFO_JSON")
BUNDLE_ID=$(jq -r '.app.bundleId' "$INFO_JSON")

# Build config from info.json (with defaults)
IOS_APP_NAME=$(jq -r '.build.ios.appName // .app.name' "$INFO_JSON")
IOS_WORKSPACE=$(jq -r '.build.ios.workspace // (.build.ios.appName // .app.name) + ".xcworkspace"' "$INFO_JSON")
IOS_SCHEME=$(jq -r '.build.ios.scheme // .build.ios.appName // .app.name' "$INFO_JSON")

MACOS_APP_NAME=$(jq -r '.build.macos.appName // .build.ios.appName // .app.name' "$INFO_JSON")
MACOS_PROCESS_NAME=$(jq -r '.build.macos.processName // .build.macos.appName // .build.ios.appName // .app.name' "$INFO_JSON")
MACOS_WORKSPACE=$(jq -r '.build.macos.workspace // .build.ios.workspace // (.build.ios.appName // .app.name) + ".xcworkspace"' "$INFO_JSON")
MACOS_SCHEME=$(jq -r '.build.macos.scheme // empty' "$INFO_JSON")

IOS_PROJECT=$(jq -r '.build.ios.project // empty' "$INFO_JSON")

# Android project layout. RN apps keep the Gradle project under android/ with an
# app/ module; a standalone Android app may have the Gradle root at the project
# root (dir ".") and/or a different module name.
ANDROID_DIR=$(jq -r '.build.android.dir // "android"' "$INFO_JSON")
ANDROID_MODULE=$(jq -r '.build.android.module // "app"' "$INFO_JSON")

# Detect project type: React Native (has package.json) vs native Xcode project.
# RN is the default to preserve existing behavior for apps like sudojo.
# A project can force it with info.json .build.projectType — a standalone Android
# or Windows app (no RN, no Xcode) sets "native" so the version comes from
# info.json and the RN env-merge/pbxproj steps are skipped.
FORCED_PROJECT_TYPE=$(jq -r '.build.projectType // empty' "$INFO_JSON")
if [ -n "$FORCED_PROJECT_TYPE" ]; then
  PROJECT_TYPE="$FORCED_PROJECT_TYPE"
elif [ -f "$PROJECT_DIR/package.json" ]; then
  PROJECT_TYPE="rn"
elif [ -n "$IOS_PROJECT" ] || ls "$PROJECT_DIR"/*.xcodeproj >/dev/null 2>&1; then
  PROJECT_TYPE="native"
else
  PROJECT_TYPE="rn"
fi

ANDROID_EMULATOR="${ANDROID_HOME:-$HOME/Library/Android/sdk}/emulator/emulator"
ADB="${ANDROID_HOME:-$HOME/Library/Android/sdk}/platform-tools/adb"

# ── Dependency check ─────────────────────────────────────────────────────────

require_jq() {
  if ! command -v jq &>/dev/null; then
    echo "Error: jq is required. Install with: brew install jq"
    exit 1
  fi
}

# ── Device resolution ────────────────────────────────────────────────────────

# Given a device key (e.g. iphone_6_9), find its platform and simulator/emulator name.
# Sets: DEVICE_PLATFORM, DEVICE_TYPE ("simulator" or "emulator"), DEVICE_NAME
resolve_device_key() {
  local key="$1"

  for platform in $(jq -r 'keys[]' "$SCREENS_JSON"); do
    local type
    case "$platform" in
      ios|ipados) type="simulator" ;;
      android)    type="emulator" ;;
      macos)      type="native" ;;
      *)          continue ;;
    esac

    # Check if this device key exists under this platform
    local device_exists
    device_exists=$(jq -r --arg p "$platform" --arg d "$key" '.[$p][$d] // empty' "$SCREENS_JSON" 2>/dev/null)
    [ -z "$device_exists" ] && continue

    if [ "$type" = "native" ]; then
      # macOS native app — no simulator/emulator name needed
      local app_field
      app_field=$(jq -r --arg p "$platform" --arg d "$key" '.[$p][$d].app // empty' "$SCREENS_JSON" 2>/dev/null)
      if [ "$app_field" = "native" ]; then
        DEVICE_PLATFORM="$platform"
        DEVICE_TYPE="native"
        DEVICE_NAME="macOS"
        return 0
      fi
    else
      local name
      name=$(jq -r --arg p "$platform" --arg d "$key" '.[$p][$d].'"$type"' // empty' "$SCREENS_JSON" 2>/dev/null)

      if [ -n "$name" ] && [ "$name" != "null" ]; then
        DEVICE_PLATFORM="$platform"
        DEVICE_TYPE="$type"
        DEVICE_NAME="$name"
        return 0
      fi
    fi
  done

  echo "Error: Device key '$key' not found in screens.json (or has null simulator/emulator)."
  return 1
}

# ── iOS / iPadOS helpers ─────────────────────────────────────────────────────

find_simulator_udid() {
  local name="$1"
  xcrun simctl list devices -j 2>/dev/null | jq -r --arg name "$name" '
    .devices | to_entries[] | .value[] |
    select(.name == $name and .isAvailable == true) | .udid
  ' | head -1
}

is_simulator_booted() {
  local udid="$1"
  local state
  state=$(xcrun simctl list devices -j 2>/dev/null | jq -r --arg udid "$udid" '
    .devices | to_entries[] | .value[] |
    select(.udid == $udid) | .state
  ')
  [ "$state" = "Booted" ]
}

# Pick which display to screenshot on a (possibly multi-display) simulator.
# Echoes a value for `--display` — a stable screen device name such as
# "primary-1" — or nothing when a single default display exists (no flag
# needed). Simulators like a dual-screen "Duo" expose several displays, and
# `simctl ... screenshot` then refuses to pick one, so we choose here:
# the display matching $2 ("WxH" from screens.json), else the largest.
#   $1 = udid   $2 = desired resolution "WxH" (optional)
resolve_display_flag() {
  local udid="$1" want="$2" tmp probe rc
  tmp=$(mktemp -t simdisp)
  # A single-display sim screenshots fine with no flag — probe once.
  probe=$(xcrun simctl io "$udid" screenshot --type=png "$tmp.png" 2>&1) && rc=0 || rc=$?
  rm -f "$tmp" "$tmp.png"
  [ "$rc" -eq 0 ] && return 0

  # Multi-display: parse the "--display=<id>  <Name> (<devname>) <W>x<H>" list
  # that simctl prints when it can't choose, matching on the screen device name.
  local line dev w h area best_dev="" best_area=0
  while IFS= read -r line; do
    case "$line" in *--display=*) ;; *) continue ;; esac
    dev=$(printf '%s\n' "$line" | sed -nE 's/.*\(([^)]+)\).*/\1/p')
    w=$(printf '%s\n' "$line" | sed -nE 's/.*[^0-9]([0-9]+)x([0-9]+).*/\1/p')
    h=$(printf '%s\n' "$line" | sed -nE 's/.*[^0-9]([0-9]+)x([0-9]+).*/\2/p')
    [ -z "$dev" ] && continue
    if [ -n "$want" ] && { [ "${w}x${h}" = "$want" ] || [ "${h}x${w}" = "$want" ]; }; then
      printf '%s' "$dev"; return 0
    fi
    area=$(( ${w:-0} * ${h:-0} ))
    if [ "$area" -gt "$best_area" ]; then best_area=$area; best_dev=$dev; fi
  done <<EOF
$probe
EOF
  printf '%s' "$best_dev"
}

shutdown_simulator() {
  local udid="$1"
  echo "Shutting down simulator $udid..."
  xcrun simctl shutdown "$udid" 2>/dev/null || true
}

# ── macOS helpers ───────────────────────────────────────────────────────────

# Find the macOS .app build in DerivedData or builds dir.
# macOS app bundles have Contents/MacOS/ (unlike iOS .app bundles).
find_macos_app() {
  # Check builds dir first (named with -macOS suffix to avoid collision with iOS)
  local builds_app="$BUILDS_DIR/debug/${MACOS_APP_NAME}-macOS.app"
  if [ -d "$builds_app/Contents/MacOS" ]; then
    echo "$builds_app"
    return 0
  fi
  # Fall back to DerivedData — find only macOS app bundles (have Contents/MacOS)
  local app
  while IFS= read -r app; do
    if [ -d "$app/Contents/MacOS" ]; then
      echo "$app"
      return 0
    fi
  done < <(find "$HOME/Library/Developer/Xcode/DerivedData" \
    -name "${MACOS_APP_NAME}.app" -path "*/Debug/*" -not -path "*/Index.noindex/*" -maxdepth 6 2>/dev/null)
  return 1
}

# Check if the macOS app is running
is_macos_app_running() {
  pgrep -xq "$MACOS_APP_NAME"
}

# Launch the macOS app
launch_macos_app() {
  local app_path
  app_path=$(find_macos_app) || { echo "Error: macOS app not found."; return 1; }
  open "$app_path"
}

# Kill the macOS app
kill_macos_app() {
  pkill -x "$MACOS_APP_NAME" 2>/dev/null || true
}

# Capture a screenshot of the macOS app window
capture_macos_screenshot() {
  local output="$1"
  # Bring app to front before capturing
  osascript -e 'tell application "'"$MACOS_PROCESS_NAME"'" to activate' 2>/dev/null || true
  sleep 1
  # Get the CGWindowID via CoreGraphics (screencapture -l requires this, not the System Events window ID)
  local wid
  wid=$(swift -e '
    import CoreGraphics
    let wl = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as! [[String: Any]]
    for w in wl {
      if let n = w["kCGWindowOwnerName"] as? String, n == "'"$MACOS_PROCESS_NAME"'",
         let l = w["kCGWindowLayer"] as? Int, l == 0 {
        print(w["kCGWindowNumber"] as! Int)
        break
      }
    }
  ' 2>/dev/null) || true

  if [ -n "$wid" ]; then
    screencapture -o -l "$wid" "$output"
  else
    screencapture -o -x "$output"
  fi
}

# Open a deep link URL on macOS
open_macos_deeplink() {
  local url="$1"
  open "$url"
}

# ── Android helpers ──────────────────────────────────────────────────────────

avd_exists() {
  local avd="$1"
  "$ANDROID_EMULATOR" -list-avds 2>/dev/null | grep -qx "$avd"
}

get_emulator_serials() {
  "$ADB" devices 2>/dev/null | grep "^emulator-" | awk '{print $1}' || true
}

get_avd_for_serial() {
  local serial="$1"
  "$ADB" -s "$serial" emu avd name 2>/dev/null | head -1 | tr -d '\r'
}

find_running_avd_serial() {
  local target_avd="$1"
  for serial in $(get_emulator_serials); do
    local avd
    avd=$(get_avd_for_serial "$serial")
    if [ "$avd" = "$target_avd" ]; then
      echo "$serial"
      return 0
    fi
  done
  return 1
}

shutdown_emulator() {
  local serial="$1"
  echo "Shutting down Android emulator ($serial)..."
  "$ADB" -s "$serial" emu kill 2>/dev/null || true
}

# ── Port forwarding ──────────────────────────────────────────────────────────

setup_adb_reverse() {
  local serial="$1"
  local ports="$METRO_PORT"

  # All localhost ports from .env
  if [ -f "$PROJECT_DIR/.env" ]; then
    local env_ports
    env_ports=$(grep -oE 'localhost:[0-9]+' "$PROJECT_DIR/.env" 2>/dev/null | sed 's/localhost://' || true)
    [ -n "$env_ports" ] && ports="$ports"$'\n'"$env_ports"
  fi

  # All localhost ports from .env.merged
  if [ -f "$PROJECT_DIR/.env.merged" ]; then
    local merged_ports
    merged_ports=$(grep -oE 'localhost:[0-9]+' "$PROJECT_DIR/.env.merged" 2>/dev/null | sed 's/localhost://' || true)
    [ -n "$merged_ports" ] && ports="$ports"$'\n'"$merged_ports"
  fi

  # All localhost ports from paths.json (URL-encoded or plain)
  if [ -f "$PATHS_JSON" ]; then
    local path_ports
    path_ports=$(jq -r '.[] | if type == "string" then . else .path end' "$PATHS_JSON" 2>/dev/null | grep -oE 'localhost(%3A|:)[0-9]+' | grep -oE '[0-9]+$' || true)
    [ -n "$path_ports" ] && ports="$ports"$'\n'"$path_ports"
  fi

  # Deduplicate and forward
  local unique_ports
  unique_ports=$(echo "$ports" | sort -u)
  while IFS= read -r port; do
    [ -z "$port" ] && continue
    "$ADB" -s "$serial" reverse tcp:"$port" tcp:"$port" &>/dev/null && \
      echo "  Forwarded port $port on $serial" || \
      echo "  Warning: Failed to forward port $port on $serial"
  done <<< "$unique_ports"
}

# ── Metro bundler ────────────────────────────────────────────────────────────

METRO_PORT=$(jq -r '.build.metroPort // 8081' "$INFO_JSON")
METRO_PID_FILE="$APP_STORE_DIR/.metro.pid"

is_metro_running() {
  if [ -f "$METRO_PID_FILE" ]; then
    local pid
    pid=$(cat "$METRO_PID_FILE")
    if kill -0 "$pid" 2>/dev/null; then
      return 0
    fi
    # Stale PID file
    rm -f "$METRO_PID_FILE"
  fi
  # Also check if something is listening on the port
  lsof -ti tcp:"$METRO_PORT" &>/dev/null
}

start_metro() {
  if is_metro_running; then
    echo "Metro bundler already running on port $METRO_PORT."
    return 0
  fi

  echo "Starting Metro bundler on port $METRO_PORT..."
  (cd "$PROJECT_DIR" && node scripts/merge-env.js 2>/dev/null || true)

  (cd "$PROJECT_DIR" && ENVFILE=.env.merged npx react-native start --port "$METRO_PORT") \
    &>"$APP_STORE_DIR/.metro.log" &
  local metro_pid=$!
  echo "$metro_pid" > "$METRO_PID_FILE"

  # Wait for Metro to be ready (check port)
  local retries=0
  while ! lsof -ti tcp:"$METRO_PORT" &>/dev/null; do
    retries=$((retries + 1))
    if [ $retries -ge 30 ]; then
      echo "Warning: Metro may not have started within 30s. Check $APP_STORE_DIR/.metro.log"
      return 1
    fi
    sleep 1
  done
  echo "Metro bundler started (PID $metro_pid)."
}

# Wait for Metro to report "packager-status:running" (port open is not enough)
wait_for_metro_ready() {
  local retries=0
  echo "Waiting for Metro status check..."
  while ! curl -sf "http://localhost:$METRO_PORT/status" 2>/dev/null | grep -q "packager-status:running"; do
    retries=$((retries + 1))
    if [ $retries -ge 60 ]; then
      echo "Warning: Metro status check timed out after 60s."
      return 1
    fi
    sleep 1
  done
  echo "Metro status: running."
}

# Pre-compile the JS bundle so the first device doesn't see "Bundling X%..."
wait_for_bundle_compiled() {
  local platform="$1"  # ios or android
  local retries=0
  local max_retries=180
  echo "Pre-compiling $platform bundle (this may take a while on first run)..."
  while ! curl -sf -o /dev/null "http://localhost:$METRO_PORT/index.bundle?platform=$platform&dev=true&minify=false" 2>/dev/null; do
    retries=$((retries + 1))
    if [ $retries -ge $max_retries ]; then
      echo "Warning: $platform bundle compilation timed out after ${max_retries}s."
      return 1
    fi
    sleep 2
  done
  echo "$platform bundle compiled and ready."
}

stop_metro() {
  if [ -f "$METRO_PID_FILE" ]; then
    local pid
    pid=$(cat "$METRO_PID_FILE")
    if kill -0 "$pid" 2>/dev/null; then
      echo "Stopping Metro bundler (PID $pid)..."
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
    rm -f "$METRO_PID_FILE"
  fi
  # Kill anything else on the port
  local pids
  pids=$(lsof -ti tcp:"$METRO_PORT" 2>/dev/null || true)
  if [ -n "$pids" ]; then
    echo "Killing remaining processes on port $METRO_PORT..."
    echo "$pids" | xargs kill 2>/dev/null || true
  fi
  echo "Metro bundler stopped."
}

# ── Locale helpers ───────────────────────────────────────────────────────────

# Map a short language code to an Apple locale (e.g. "es" → "es_ES", "en" → "en_US")
lang_to_apple_locale() {
  local lang="$1"
  case "$lang" in
    en)      echo "en_US" ;;
    es)      echo "es_ES" ;;
    zh)      echo "zh_CN" ;;
    zh-Hant) echo "zh_TW" ;;
    ja)      echo "ja_JP" ;;
    ko)      echo "ko_KR" ;;
    fr)      echo "fr_FR" ;;
    de)      echo "de_DE" ;;
    pt)      echo "pt_BR" ;;
    it)      echo "it_IT" ;;
    ru)      echo "ru_RU" ;;
    ar)      echo "ar_SA" ;;
    sv)      echo "sv_SE" ;;
    th)      echo "th_TH" ;;
    uk)      echo "uk_UA" ;;
    vi)      echo "vi_VN" ;;
    *)       echo "${lang}_${lang^^}" ;;
  esac
}

# Map a short language code to an Android locale (e.g. "es" → "es-ES")
lang_to_android_locale() {
  local lang="$1"
  local apple
  apple=$(lang_to_apple_locale "$lang")
  echo "${apple/_/-}"
}

# Set iOS simulator locale and restart the app
set_simulator_locale() {
  local udid="$1" lang="$2"
  local locale
  locale=$(lang_to_apple_locale "$lang")
  # Handle language codes with hyphens (e.g. zh-Hant → zh-Hant)
  local apple_lang="$lang"

  echo "  Setting simulator locale to $lang ($locale)..."
  xcrun simctl spawn "$udid" defaults write .GlobalPreferences AppleLanguages -array "$apple_lang"
  xcrun simctl spawn "$udid" defaults write .GlobalPreferences AppleLocale -string "$locale"

  # Restart the app to pick up the new locale
  xcrun simctl terminate "$udid" "$BUNDLE_ID" 2>/dev/null || true
  sleep 3
  xcrun simctl launch "$udid" "$BUNDLE_ID" 2>/dev/null || true
  sleep 10
}

# Set Android emulator locale and restart the app
set_emulator_locale() {
  local serial="$1" lang="$2"
  local locale
  locale=$(lang_to_android_locale "$lang")

  echo "  Setting emulator locale to $lang ($locale)..."
  "$ADB" -s "$serial" shell "setprop persist.sys.locale $locale; setprop persist.sys.language ${lang%%-*}; setprop persist.sys.country ${locale##*-}; settings put system system_locales $locale" 2>/dev/null
  "$ADB" -s "$serial" shell am broadcast -a android.intent.action.LOCALE_CHANGED 2>/dev/null || true

  # Restart the app to pick up the new locale
  "$ADB" -s "$serial" shell am force-stop "$BUNDLE_ID" 2>/dev/null || true
  sleep 5
  "$ADB" -s "$serial" shell am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -n "${BUNDLE_ID}/.MainActivity" &>/dev/null || true
  sleep 30
}

# ── Orientation helpers ──────────────────────────────────────────────────────

# Returns 0 if the device key represents a tablet (iPad or Android tablet)
is_tablet_device() {
  local key="$1"
  case "$key" in
    ipad_*|*_tablet*) return 0 ;;
    *)                return 1 ;;
  esac
}

# Rotate iOS simulator to landscape via Cmd+Left keystroke
set_simulator_landscape() {
  echo "Rotating simulator to landscape..."
  open -a Simulator 2>/dev/null
  sleep 2
  "$SCRIPT_DIR/sim_rotate" landscape
}

# Rotate iOS simulator back to portrait via Cmd+Right keystroke
set_simulator_portrait() {
  echo "Rotating simulator to portrait..."
  "$SCRIPT_DIR/sim_rotate" portrait
}

# Set Android emulator orientation
# user_rotation: 0=portrait, 1=landscape
set_emulator_orientation() {
  local serial="$1" orientation="$2"
  local rotation=0
  [ "$orientation" = "landscape" ] && rotation=1
  echo "Setting emulator to $orientation..."
  "$ADB" -s "$serial" shell settings put system accelerometer_rotation 0 2>/dev/null
  "$ADB" -s "$serial" shell settings put system user_rotation "$rotation" 2>/dev/null
}

# Rotate a screenshot PNG 90° clockwise (for landscape screenshots from portrait framebuffer)
rotate_screenshot_landscape() {
  local file="$1"
  sips -r 90 "$file" --out "$file" &>/dev/null
}

# ── Platform filter helpers ──────────────────────────────────────────────────

platform_selected() {
  local platform="$1"
  shift
  local -a platforms=("$@")
  if [ ${#platforms[@]} -eq 0 ]; then
    return 0
  fi
  for p in "${platforms[@]}"; do
    [ "$p" = "$platform" ] && return 0
  done
  return 1
}

device_selected() {
  local key="$1"
  shift
  local -a devices=("$@")
  if [ ${#devices[@]} -eq 0 ]; then
    return 0
  fi
  for d in "${devices[@]}"; do
    [ "$d" = "$key" ] && return 0
  done
  return 1
}
