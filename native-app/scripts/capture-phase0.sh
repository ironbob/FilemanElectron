#!/usr/bin/env bash
# Captures the Phase 0 visual QA matrix from the real running macOS app.
# Usage: native-app/scripts/capture-phase0.sh [--build]
set -euo pipefail

NATIVE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${FILEMAN_APP:-$NATIVE_ROOT/apps/macos/DerivedData/Build/Products/Debug/Fileman.app}"
OUT="$NATIVE_ROOT/docs/phase0-screenshots"
REPORTS="$NATIVE_ROOT/docs/phase0-reports"
mkdir -p "$OUT" "$REPORTS"

if [[ "${1:-}" == "--build" ]]; then
  echo "→ Building Fileman (Debug, ad-hoc)..."
  "$NATIVE_ROOT/scripts/build-macos.sh" --dev > "$REPORTS/xcodebuild.log" 2>&1
fi

[[ -x "$APP/Contents/MacOS/Fileman" ]] || { echo "Fileman.app not found at $APP (run with --build)" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/fileman-phase0.XXXXXX")"
WINDOW_INFO="$WORK/window_info"
swiftc -O "$NATIVE_ROOT/scripts/helpers/window_info.swift" -o "$WINDOW_INFO" 2>/dev/null

front_app() {
  lsappinfo info -only name "$(lsappinfo front 2>/dev/null)" 2>/dev/null | sed -n 's/.*="\(.*\)"/\1/p'
}

kill_fileman() {
  if [[ -s "$WORK/pid" ]]; then
    local pid
    pid="$(cat "$WORK/pid")"
    if [[ "$(ps -p "$pid" -o command= || true)" == "$APP/Contents/MacOS/Fileman --mock "*"--ready-file $WORK/"* ]]; then
      kill "$pid" 2>/dev/null || true
    fi
    : > "$WORK/pid"
  fi
  sleep 0.35
}

trap kill_fileman EXIT

wait_ready() {
  local file="$1" attempts="${2:-200}"
  for ((i = 0; i < attempts; i++)); do
    [[ -s "$file" ]] && return 0
    sleep 0.2
  done
  return 1
}

activate_fileman() {
  open -a "$APP" >/dev/null 2>&1 || true
  for _ in {1..50}; do
    [[ "$(front_app)" == "Fileman" ]] && return 0
    sleep 0.15
  done
  echo "  ! Fileman did not become frontmost (front=$(front_app))" >&2
  return 1
}

capture_window() { # window-id output-path
  screencapture -l "$1" -x -o "$2"
}

launch_and_wait() { # ready-file args...
  local ready="$1"
  shift
  rm -f "$ready"
  "$APP/Contents/MacOS/Fileman" --mock "$@" --ready-file "$ready" > "$WORK/app.log" 2>&1 &
  echo "$!" > "$WORK/pid"
  wait_ready "$ready" || { echo "Timed out waiting for $ready" >&2; exit 1; }
  cat "$ready"
}

shot_main() { # output-file args...
  local out="$1"
  shift
  kill_fileman
  local ready="$WORK/ready-$RANDOM"
  local wid
  wid="$(launch_and_wait "$ready" "$@")"
  activate_fileman || true
  sleep 1.9
  capture_window "$wid" "$OUT/$out"
  echo "  ✓ $out (window $wid)"
}

echo "→ Capturing light / dark / accent / locale / layout variants..."
shot_main 01-light.png --language zh-Hans --appearance light --select-name "Package.swift"
shot_main 02-dark.png --language zh-Hans --appearance dark --select-name "Package.swift"
shot_main 03-accent-purple.png -AppleAccentColor 5 --language zh-Hans --appearance light --select-name "Package.swift"
shot_main 04-accent-green.png -AppleAccentColor 3 --language zh-Hans --appearance light --select-name "Package.swift"
shot_main 05-accent-orange.png -AppleAccentColor 1 --language zh-Hans --appearance light --select-name "Package.swift"
shot_main 09-grid-view.png --language zh-Hans --appearance light --grid --select-name "brand-hero.png"
shot_main 10-multi-tab.png --language zh-Hans --appearance light --tabs 2 --select-name "Package.swift"
shot_main 12-english.png --language en --appearance light --select-name "Package.swift"

echo "→ Capturing focus-lost state..."
kill_fileman
READY="$WORK/ready-focus"
WID="$(launch_and_wait "$READY" --language zh-Hans --appearance light --select-name "Package.swift")"
activate_fileman || true
sleep 1.2
open -a Finder >/dev/null 2>&1 || true
for _ in {1..40}; do
  [[ "$(front_app)" != "Fileman" ]] && break
  sleep 0.15
done
sleep 0.9
capture_window "$WID" "$OUT/06-focus-lost.png"
echo "  ✓ 06-focus-lost.png (front=$(front_app))"
kill_fileman

echo "→ Capturing MPVKit playback state (4K HEVC MKV, paused at 4.6s)..."
kill_fileman
READY="$WORK/ready-media"
WID="$(launch_and_wait "$READY" --language zh-Hans --appearance dark --open-media --media-paused --media-time 4.6)"
activate_fileman || true
sleep 1.5
capture_window "$WID" "$OUT/07-mpvkit-playback.png"
echo "  ✓ 07-mpvkit-playback.png (window $WID)"
kill_fileman

echo "→ Capturing 50 MB log POC + benchmark..."
rm -f "$REPORTS/log-poc.txt"
kill_fileman
READY="$WORK/ready-log"
WID="$(launch_and_wait "$READY" --language zh-Hans --appearance dark --open-log --metrics-file "$REPORTS/log-poc.txt")"
activate_fileman || true
sleep 1.1
capture_window "$WID" "$OUT/08-log-50mb.png"
echo "  ✓ 08-log-50mb.png (window $WID)"
kill_fileman

echo "→ Capturing 100,000-file stress directory + benchmark..."
rm -f "$REPORTS/stress-poc.txt"
kill_fileman
READY="$WORK/ready-stress"
WID="$(launch_and_wait "$READY" --language zh-Hans --appearance dark --open-stress --metrics-file "$REPORTS/stress-poc.txt")"
activate_fileman || true
sleep 1.8
capture_window "$WID" "$OUT/11-stress-100k.png"
echo "  ✓ 11-stress-100k.png (window $WID)"
kill_fileman

echo "→ Capturing Settings window (⌘, standard menu destination)..."
kill_fileman
READY="$WORK/ready-settings"
WID="$(launch_and_wait "$READY" --language zh-Hans --appearance light --open-settings)"
sleep 0.8
SETTINGS_WID="$("$WINDOW_INFO" | awk -F '\t' -v main="$WID" '$2==0 && $1 != main {print $1; exit}')"
if [[ -n "$SETTINGS_WID" ]]; then
  capture_window "$SETTINGS_WID" "$OUT/14-settings.png"
  echo "  ✓ 14-settings.png (window $SETTINGS_WID)"
else
  echo "  ! Settings window not found" >&2
fi
kill_fileman

echo "→ Capturing QuickJump Liquid Glass palette..."
kill_fileman
READY="$WORK/ready-quickjump"
WID="$(launch_and_wait "$READY" --language zh-Hans --appearance light --quickjump)"
sleep 0.35
activate_fileman || true
sleep 0.5
# The QA palette stays visible while the main window is reactivated; capture the
# composited screen region so the live glass refraction is preserved.
MAIN_LINE="$("$WINDOW_INFO" | awk -F '\t' '$2==0 {print; exit}')"
if [[ -n "$MAIN_LINE" ]]; then
  IFS=$'\t' read -r _id _layer mx my mw mh <<< "$MAIN_LINE"
  screencapture -R "$mx,$my,$mw,$mh" -x "$OUT/13-quickjump.png"
  echo "  ✓ 13-quickjump.png (region $mx,$my,$mw,$mh)"
else
  echo "  ! QuickJump panel/window not found; capturing main only" >&2
  capture_window "$WID" "$OUT/13-quickjump.png"
fi
kill_fileman

{
  echo "# Fileman Native Phase 0 — captured $(date '+%Y-%m-%d %H:%M:%S %z')"
  echo "# Build: Debug (ad-hoc), macOS $(sw_vers -productVersion), display: $(system_profiler SPDisplaysDataType 2>/dev/null | awk -F': ' '/Resolution|UI Looks like/ {print $2; exit}')"
  echo
  echo "[log-poc]"
  cat "$REPORTS/log-poc.txt" 2>/dev/null || echo "(missing)"
  echo
  echo "[stress-poc]"
  cat "$REPORTS/stress-poc.txt" 2>/dev/null || echo "(missing)"
} > "$REPORTS/metrics.txt"

echo "Done. Screenshots: $OUT"
echo "Metrics: $REPORTS/metrics.txt"
rm -rf "$WORK"
