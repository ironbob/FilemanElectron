#!/usr/bin/env bash
# Produce an ad-hoc signed local preview. No Developer ID or network submission.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
scripts/build-macos.sh --release
cd apps/macos
app="$PWD/DerivedData/Build/Products/Release/Fileman.app"
out="$PWD/build"
mkdir -p "$out"
work="$(mktemp -d "$out/preview.XXXXXX")"
mounted=false
cleanup_preview() {
  if [[ "$mounted" == true ]]; then
    hdiutil detach -quiet "$work/check" || return 1
  fi
  /bin/rm -r "$work"
}
trap cleanup_preview EXIT
mkdir "$work/disk"
ditto "$app" "$work/disk/Fileman Native.app"
ln -s /Applications "$work/disk/Applications"
codesign --verify --deep --strict "$work/disk/Fileman Native.app"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
name="Fileman-Native-$version-local-universal.dmg"
hdiutil create -quiet -volname 'Fileman Native Preview' -srcfolder "$work/disk" -format UDZO "$work/$name"
hdiutil verify -quiet "$work/$name"
mkdir "$work/check"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$work/check" "$work/$name"
mounted=true
preview="$work/check/Fileman Native.app"
codesign --verify --deep --strict "$preview"
"$preview/Contents/MacOS/Fileman" --verify-local
hdiutil detach -quiet "$work/check"
mounted=false
mv "$work/$name" "$out/$name"
shasum -a 256 "$out/$name"
