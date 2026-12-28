#!/usr/bin/env bash
# Exercise a matching native build against isolated local DAV/SFTP/ADB and optional Samba fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
base="$PWD/apps/macos"
case "${1:---debug}" in
  --debug) configuration=Debug ;;
  --release|--dmg) configuration=Release ;;
  *) echo "Usage: $0 [--debug|--release|--dmg]" >&2; exit 2 ;;
esac
app="$base/DerivedData/Build/Products/$configuration/Fileman.app/Contents/MacOS/Fileman"
if [[ ! -x "$app" ]]; then
  echo "Build $configuration first with scripts/build-macos.sh" >&2
  exit 1
fi
python="$base/DerivedData/device-venv/bin/python"
if [[ ! -x "$python" ]]; then
  uv venv --python 3.13 "$base/DerivedData/device-venv"
fi
if ! "$python" -c 'import asyncssh' 2>/dev/null; then
  uv pip install --python "$python" asyncssh==2.25.0
fi
logs=$(mktemp -d "$base/DerivedData/device-check.XXXXXX")
mounted=false
cleanup_check() {
  if [[ "$mounted" == true ]]; then
    hdiutil detach -quiet "$logs/volume" || return 1
  fi
  rm -r "$logs"
}
trap cleanup_check EXIT
export MACOSX_DEPLOYMENT_TARGET=26.0
if [[ "${1:-}" == --dmg ]]; then
  version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$(dirname "$app")/../Info.plist")"
  image="$base/build/Fileman-Native-$version-local-universal.dmg"
  hdiutil verify -quiet "$image"
  mkdir "$logs/volume"
  hdiutil attach -readonly -nobrowse -noautoopen -quiet -mountpoint "$logs/volume" "$image"
  mounted=true
  preview="$logs/volume/Fileman Native.app"
  codesign --verify --deep --strict "$preview"
  cmp "$app" "$preview/Contents/MacOS/Fileman"
  cmp "$(dirname "$app")/../Helpers/rg" "$preview/Contents/Helpers/rg"
  "$preview/Contents/Helpers/rg" --version
  cmp "$(dirname "$app")/../Helpers/ffmpeg" "$preview/Contents/Helpers/ffmpeg"
  lipo "$preview/Contents/Helpers/ffmpeg" -verify_arch arm64 x86_64
  diff -qr scripts/webp-notices "$preview/Contents/Resources/libwebp"
  diff -qr "$base/DerivedData/video-deps/VideoTools" "$preview/Contents/Resources/VideoTools"
  cmp "$(dirname "$app")/../Helpers/7zz" "$preview/Contents/Helpers/7zz"
  cmp "$(dirname "$app")/../Frameworks/libsmb2.7.dylib" "$preview/Contents/Frameworks/libsmb2.7.dylib"
  for lib in "$base/DerivedData/ios-deps/staged/"*.dylib; do
    filename="$(basename "$lib")"
    cmp "$(dirname "$app")/../Frameworks/$filename" "$preview/Contents/Frameworks/$filename"
  done
  for tool in Helpers/hdc Helpers/adb Frameworks/libusb_shared.dylib; do
    if [[ -e "$(dirname "$app")/../$tool" ]]; then
      cmp "$(dirname "$app")/../$tool" "$preview/Contents/$tool"
    fi
  done
  if [[ -x "$preview/Contents/Helpers/adb" ]]; then
    "$preview/Contents/Helpers/adb" version
  fi
  if [[ -x "$preview/Contents/Helpers/hdc" && "$(uname -m)" == arm64 ]]; then
    "$preview/Contents/Helpers/hdc" -v
  fi
  app="$preview/Contents/MacOS/Fileman"
  lipo "$app" -verify_arch arm64 x86_64
  shasum -a 256 "$image"
else
  FILEMAN_LARGE_TRANSFER=0 "$python" scripts/verify-devices.py | tee "$logs/core"
  if [[ -n "${FILEMAN_TEST_SMBD:-}" ]]; then
    grep -q FILEMAN_SMB_PASS "$logs/core"
  fi
  grep -q FILEMAN_STRUCTURED_PASS "$logs/core"
  grep -q FILEMAN_INSPECT_PASS "$logs/core"
  grep -q FILEMAN_INSPECT_DEVICE_PASS "$logs/core"
  grep -q FILEMAN_COMPARE_PASS "$logs/core"
  grep -q FILEMAN_LOG_PASS "$logs/core"
  for name in iPhone WebDAV SSH Android HarmonyOS; do
    grep -q "FILEMAN_COMPARE_DEVICE_PASS $name" "$logs/core"
    grep -q "FILEMAN_LOG_DEVICE_PASS $name" "$logs/core"
  done
  if [[ -n "${FILEMAN_TEST_SMBD:-}" ]]; then
    grep -q "FILEMAN_COMPARE_DEVICE_PASS SMB" "$logs/core"
    grep -q "FILEMAN_LOG_DEVICE_PASS SMB" "$logs/core"
  fi
  grep -q FILEMAN_GREP_CORE_PASS "$logs/core"
  grep -q FILEMAN_GREP_DEVICE_PASS "$logs/core"
  grep -q FILEMAN_IOS_PASS "$logs/core"
  grep -q "FILEMAN_THUMB_DEVICE_PASS iPhone" "$logs/core"
  grep -q "FILEMAN_THUMB_DEVICE_PASS HarmonyOS" "$logs/core"
  grep -q FILEMAN_HAP_PASS "$logs/core"
  grep -q FILEMAN_OHOS_PASS "$logs/core"
  grep -q FILEMAN_IMAGE_QUEUE_PASS "$logs/core"
  grep -q FILEMAN_TRANSFER_CONFLICT_PASS "$logs/core"
  grep -q FILEMAN_INSTALL_PASS "$logs/core"
  grep -q FILEMAN_DEVICES_PASS "$logs/core"
  grep -q FILEMAN_REMOTE_EXPORT_PASS "$logs/core"
  grep -q FILEMAN_ZIP_EXPORT_PASS "$logs/core"
  grep -q FILEMAN_7ZZ_PASS "$logs/core"
fi
FILEMAN_BENCH_WINDOW=0 "$python" scripts/verify-devices.py "$app" --verify-local | tee "$logs/app"
if [[ -n "${FILEMAN_TEST_SMBD:-}" ]]; then
  grep -q FILEMAN_SMB_UI_PASS "$logs/app"
  grep -q 'FILEMAN_PROMISE_PASS .*SMB drop' "$logs/app"
  if [[ "${FILEMAN_LARGE_TRANSFER:-0}" == 1 ]]; then
    grep -q FILEMAN_SMB_1GIB_MATCH "$logs/app"
  fi
fi
grep -q FILEMAN_IOS_LIBRARY_PASS "$logs/app"
grep -q FILEMAN_MOBILE_FORM_PASS "$logs/app"
grep -q FILEMAN_SMB_LIBRARY_PASS "$logs/app"
grep -q FILEMAN_7ZZ_UI_PASS "$logs/app"
grep -q FILEMAN_HAP_UI_PASS "$logs/app"
grep -q FILEMAN_DEVICE_UI_PASS "$logs/app"
grep -q FILEMAN_LOCAL_PASS "$logs/app"
grep -q FILEMAN_STRUCTURED_UI_PASS "$logs/app"
grep -q FILEMAN_SPACE_UI_PASS "$logs/app"
grep -q FILEMAN_HEX_UI_PASS "$logs/app"
grep -q FILEMAN_INSPECT_REMOTE_UI_PASS "$logs/app"
grep -q FILEMAN_COMPARE_UI_PASS "$logs/app"
grep -q FILEMAN_COMPARE_FILTER_PASS "$logs/app"
grep -q FILEMAN_COMPARE_DROP_PASS "$logs/app"
grep -q FILEMAN_COMPARE_TEXT_PASS "$logs/app"
grep -q FILEMAN_COMPARE_HISTORY_PASS "$logs/app"
grep -q FILEMAN_COMPARE_IMAGE_PASS "$logs/app"
grep -q FILEMAN_COMPARE_PATCH_PASS "$logs/app"
grep -q FILEMAN_LOG_UI_PASS "$logs/app"
grep -q FILEMAN_GIT_PALETTE_UI_PASS "$logs/app"
grep -q FILEMAN_COLUMNS_PASS "$logs/app"
grep -q FILEMAN_GIT_VIEWS_PASS "$logs/app"
grep -q FILEMAN_PICTURE_RENDER_PASS "$logs/app"
grep -q FILEMAN_PICTURE_REPLACE_PASS "$logs/app"
grep -q FILEMAN_PICTURE_UI_PASS "$logs/app"
if [[ "$mounted" == true ]]; then
  # Check isolation support before passing any extra flags to older builds.
  grep -q "FILEMAN_VERIFICATION_PASS isolated zh-Hans light" "$logs/app"
  otool -arch all -L "$app" > "$logs/dependencies"
  if grep -iE '/lib(webp|sharpyuv)[^/]*[.]dylib' "$logs/dependencies"; then
    echo 'Unexpected dynamic WebP dependency' >&2
    exit 1
  fi
  env -u FILEMAN_INSPECTION_SHOTS FILEMAN_VERIFY_PICTURES_ONLY=1 "$app" --verify-local --language en --appearance dark \
    | tee "$logs/picture-dark"
  grep -q "FILEMAN_VERIFICATION_PASS isolated en dark" "$logs/picture-dark"
  grep -q FILEMAN_PICTURE_RENDER_PASS "$logs/picture-dark"
  grep -q FILEMAN_PICTURE_REPLACE_PASS "$logs/picture-dark"
  grep -q FILEMAN_PICTURE_UI_PASS "$logs/picture-dark"
fi
grep -q FILEMAN_VIDEO_UI_PASS "$logs/app"
grep -q FILEMAN_TRANSFER_CONFLICT_UI_PASS "$logs/app"
grep -q FILEMAN_INSTALL_UI_PASS "$logs/app"
grep -q FILEMAN_MOBILE_THUMB_PASS "$logs/app"
grep -q "FILEMAN_INSTALL_REMOTE_UI_PASS WebDAV" "$logs/app"
grep -q "FILEMAN_INSTALL_REMOTE_UI_PASS SFTP" "$logs/app"
if [[ -n "${FILEMAN_TEST_SMBD:-}" ]]; then grep -q "FILEMAN_INSTALL_REMOTE_UI_PASS SMB" "$logs/app"; fi
if [[ -n "${FILEMAN_APK_FIXTURE:-}" ]]; then
  grep -q FILEMAN_APK_INFO_PASS "$logs/app"
fi
grep -q FILEMAN_COMPARE_REMOTE_UI_PASS "$logs/app"
grep -q FILEMAN_LOG_REMOTE_UI_PASS "$logs/app"
grep -q FILEMAN_GREP_UI_PASS "$logs/app"
grep -q FILEMAN_GREP_REMOTE_UI_PASS "$logs/app"
grep -q FILEMAN_DUPLICATE_UI_PASS "$logs/app"
grep -q FILEMAN_DUPLICATE_REMOTE_UI_PASS "$logs/app"
grep -q FILEMAN_CLIPBOARD_PASS "$logs/app"
grep -q FILEMAN_SIDEBAR_PASS "$logs/app"
grep -q 'FILEMAN_PROMISE_PASS .*ZIP drop' "$logs/app"
grep -q 'FILEMAN_PROMISE_PASS .*DAV drop' "$logs/app"
grep -q FILEMAN_MARQUEE_PASS "$logs/app"
grep -q FILEMAN_TABS_PASS "$logs/app"
if [[ "${FILEMAN_LARGE_TRANSFER:-0}" == 1 ]]; then
  grep -q FILEMAN_1GIB_MATCH "$logs/app"
fi
if [[ "${FILEMAN_FRESH_TRANSFER:-0}" == 1 ]]; then
  FILEMAN_BENCH_WINDOW=0 FILEMAN_LARGE_TRANSFER=1 FILEMAN_TRANSFER_ONLY=1 \
    "$python" scripts/verify-devices.py "$app" --verify-local | tee "$logs/fresh" | sed 's/^/FRESH /'
  grep -q FILEMAN_TRANSFER_ONLY_PASS "$logs/fresh"
  grep -q FILEMAN_1GIB_MATCH "$logs/fresh"
  if [[ -n "${FILEMAN_TEST_SMBD:-}" ]]; then
    grep -q FILEMAN_SMB_1GIB_MATCH "$logs/fresh"
  fi
fi
if [[ "${FILEMAN_BENCH_WINDOW:-0}" == 1 ]]; then
  FILEMAN_LOG_BENCH=1 "$app" --verify-local | tee "$logs/log-window"
  grep -q FILEMAN_LOG_BENCH_PASS "$logs/log-window"
  "$app" --verify-local | tee "$logs/window"
  grep -q 'FILEMAN_BENCH_WINDOW iteration=3' "$logs/window"
  grep -q FILEMAN_LOCAL_PASS "$logs/window"
fi
