#!/usr/bin/env bash
# Generate Rust bindings before SwiftPM resolves the local binary target.
set -euo pipefail
export MACOSX_DEPLOYMENT_TARGET=26.0
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
case "${1:---dev}" in
  --dev|--test) mode=--dev; configuration=Debug; destination="platform=macOS,arch=$(uname -m)" ;;
  --release) mode=--release; configuration=Release; destination='generic/platform=macOS' ;;
  *) echo 'Usage: build-macos.sh [--dev|--test|--release]' >&2; exit 2 ;;
esac
scripts/setup-libsmb2.sh --universal
scripts/setup-7zz.sh
scripts/setup-ripgrep.sh
scripts/setup-video-tools.sh
export FILEMAN_TEST_FFMPEG="$ROOT/apps/macos/DerivedData/video-deps/ffmpeg"
export FILEMAN_TEST_RG="$ROOT/apps/macos/DerivedData/rg-deps/rg"
python3 scripts/setup-ios.py
export FILEMAN_TEST_IOS_LIB="$ROOT/apps/macos/DerivedData/ios-deps/staged/libimobiledevice-1.0.6.dylib"
export FILEMAN_TEST_7ZZ="$ROOT/apps/macos/DerivedData/sevenzip-deps/7zz"
scripts/build-xcframework.sh "$mode"
source_icon=apps/macos/Artwork/Fileman.png
icon=apps/macos/Resources/Fileman.icns
if [[ ! -f "$icon" || "$source_icon" -nt "$icon" ]]; then
  mkdir -p apps/macos/DerivedData
  icons=$(mktemp -d apps/macos/DerivedData/icons.XXXXXX)/Fileman.iconset
  mkdir "$icons"
  for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" "$source_icon" --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -s format png -z "$((size * 2))" "$((size * 2))" "$source_icon" --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil --convert icns "$icons" -o "$icon"
  /bin/rm -r "$(dirname "$icons")"
fi
if [[ "${1:-}" == --test ]]; then
  python3 scripts/verify-7zz.py
  if [[ "${FILEMAN_TEST_APK:-0}" == 1 ]]; then
    FILEMAN_APK_FIXTURE="$(python3 scripts/setup-apk-fixture.py)"
    export FILEMAN_APK_FIXTURE
  fi
  node scripts/migrate-locales.mjs --check
  node scripts/migrate-file-kinds.mjs --check
  node scripts/log-analysis-fixtures.mjs --check
  cargo test --locked --manifest-path core/Cargo.toml --workspace
  python3 scripts/verify-video.py
fi
cd apps/macos
options=(ONLY_ACTIVE_ARCH=YES)
if [[ "$configuration" == Release ]]; then
  options=('ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO ENABLE_HARDENED_RUNTIME=YES)
fi
DISABLE_SWIFTLINT=1 xcodebuild -quiet -project Fileman.xcodeproj -scheme Fileman \
  -configuration "$configuration" -destination "$destination" \
  -derivedDataPath DerivedData -clonedSourcePackagesDirPath DerivedData/SourcePackages \
  -onlyUsePackageVersionsFromResolvedFile -skipPackagePluginValidation -skipMacroValidation \
  "${options[@]}" build
app="$PWD/DerivedData/Build/Products/$configuration/Fileman.app"
lipo "$app/Contents/Frameworks/libsmb2.7.dylib" -verify_arch arm64 x86_64
test -s "$app/Contents/Resources/libsmb2/LICENCE-LGPL-2.1.txt"
diff -qr "$ROOT/scripts/webp-notices" "$app/Contents/Resources/libwebp"
lipo "$app/Contents/Helpers/ffmpeg" -verify_arch arm64 x86_64
codesign --verify --strict "$app/Contents/Helpers/ffmpeg"
diff -qr "$ROOT/apps/macos/DerivedData/video-deps/VideoTools" "$app/Contents/Resources/VideoTools"
lipo "$app/Contents/Helpers/rg" -verify_arch arm64 x86_64
test -s "$app/Contents/Resources/ripgrep/LICENSE-MIT"
codesign --verify --strict "$app/Contents/Helpers/rg"
"$app/Contents/Helpers/rg" --version
lipo "$app/Contents/Helpers/7zz" -verify_arch arm64 x86_64
test -s "$app/Contents/Resources/7zip/License.txt"
if [[ -x "$app/Contents/Helpers/adb" ]]; then
  lipo "$app/Contents/Helpers/adb" -verify_arch arm64 x86_64
  "$app/Contents/Helpers/adb" version
fi
if [[ -x "$app/Contents/Helpers/hdc" && "$(uname -m)" == arm64 ]]; then
  "$app/Contents/Helpers/hdc" -v
fi
# An ad-hoc signature has no Team ID. Only the local preview needs this
# entitlement. Never re-sign a build that uses a real signing identity.
# Read the complete output first. An early grep exit can give codesign
# SIGPIPE and silently skip this branch when pipefail is enabled.
signature="$(codesign -dv "$app" 2>&1)"
if [[ "$configuration" == Release ]] && grep -Fxq 'Signature=adhoc' <<< "$signature"; then
  codesign --force --sign - --options runtime --timestamp=none \
    --entitlements "$ROOT/scripts/local-preview.entitlements" "$app"
fi
codesign --verify --deep --strict "$app"
if [[ "$configuration" == Release ]]; then
  lipo "$app/Contents/MacOS/Fileman" -verify_arch arm64 x86_64
  for framework in "$app"/Contents/Frameworks/*.framework; do
    [[ -d "$framework" ]] || continue
    lipo "$framework/$(basename "$framework" .framework)" -verify_arch arm64 x86_64
  done
fi
if [[ "$configuration" == Release || "${1:-}" == --test ]]; then
  "$app/Contents/MacOS/Fileman" --verify-themes
  "$app/Contents/MacOS/Fileman" --verify-local
fi
printf 'Built %s\n' "$app"
