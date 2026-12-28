#!/bin/bash
# Xcode build phase. Work only on copies in the app, never edit the original SDK.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
sources="$root/../build/tools"
contents="${TARGET_BUILD_DIR:?}/${CONTENTS_FOLDER_PATH:?}"
helpers="$contents/Helpers"
frameworks="$contents/Frameworks"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
mkdir -p "$helpers" "$frameworks"
rm -f "$helpers/adb" "$helpers/hdc" "$frameworks/libusb_shared.dylib"

notices="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/libwebp"
mkdir -p "$notices"
cp "$root/scripts/webp-notices/"* "$notices/"

video="$root/apps/macos/DerivedData/video-deps"
lipo "$video/ffmpeg" -verify_arch arm64 x86_64
install -m 755 "$video/ffmpeg" "$helpers/ffmpeg"
codesign --force --options runtime --sign "$identity" --timestamp=none "$helpers/ffmpeg"
notices="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/VideoTools"
mkdir -p "$notices"
cp "$video/VideoTools/"* "$notices/"

rg="$root/apps/macos/DerivedData/rg-deps"
install -m 755 "$rg/rg" "$helpers/rg"
codesign --force --options runtime --sign "$identity" --timestamp=none "$helpers/rg"
notices="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/ripgrep"
mkdir -p "$notices"
cp "$rg/licenses/"* "$notices/"

adb="$sources/adb"
if [[ ! -x "$adb" ]]; then
  adb="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}/platform-tools/adb"
fi
if [[ -x "$adb" ]]; then
  lipo "$adb" -verify_arch arm64 x86_64
  install -m 755 "$adb" "$helpers/adb"
  codesign --force --options runtime --sign "$identity" --timestamp=none "$helpers/adb"
else
  echo "warning: Install Android SDK platform-tools to include the Start ADB button's helper."
fi

hdc="$sources/hdc"
if [[ ! -x "$hdc/hdc" ]]; then
  hdc="${FILEMAN_HDC_DIR:-/Applications/DevEco-Studio.app/Contents/sdk/default/openharmony/toolchains}"
fi
if [[ -x "$hdc/hdc" && -f "$hdc/libusb_shared.dylib" ]]; then
  lipo "$hdc/hdc" -verify_arch arm64
  lipo "$hdc/libusb_shared.dylib" -verify_arch arm64
  install -m 755 "$hdc/libusb_shared.dylib" "$frameworks/libusb_shared.dylib"
  install -m 755 "$hdc/hdc" "$helpers/hdc"
  codesign --remove-signature "$helpers/hdc"
  install_name_tool -change @rpath/libusb_shared.dylib @executable_path/../Frameworks/libusb_shared.dylib "$helpers/hdc"
  codesign --force --sign "$identity" --timestamp=none "$frameworks/libusb_shared.dylib"
  options=(--options runtime)
  if [[ "$identity" == "-" ]]; then
    options+=(--entitlements "$root/scripts/local-preview.entitlements")
  fi
  codesign --force --sign "$identity" --timestamp=none "${options[@]}" "$helpers/hdc"
else
  echo "warning: Set FILEMAN_HDC_DIR to an OpenHarmony SDK toolchains directory to embed hdc."
fi

# The loader resolves libimobiledevice and usbmuxd only from Frameworks.
ios="$root/apps/macos/DerivedData/ios-deps/staged"
licenses="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/iOS"
mkdir -p "$licenses"
cp "$ios/Licenses/"* "$licenses/"
for library in "$ios/"*.dylib; do
  dest="$frameworks/$(basename "$library")"
  install -m 755 "$library" "$dest"
  codesign --force --sign "$identity" --timestamp=none "$dest"
done
