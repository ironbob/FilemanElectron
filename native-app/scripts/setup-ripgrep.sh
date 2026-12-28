#!/bin/bash
# Build the universal helper from pinned official macOS release archives.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$root/apps/macos/DerivedData/rg-deps"
cd "$root/apps/macos/DerivedData/rg-deps"
version=15.2.0
extract() {
  local dir="ripgrep-$version-$1-apple-darwin"
  local archive="$dir.tar.gz"
  if ! echo "$2  $archive" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl --retry 2 --max-time 120 -fsSL "https://github.com/BurntSushi/ripgrep/releases/download/$version/$archive" -o "$archive.partial"
    echo "$2  $archive.partial" | shasum -a 256 -c -
    mv "$archive.partial" "$archive"
  fi
  tar -xzf "$archive" "$dir/rg" "$dir/COPYING" "$dir/LICENSE-MIT" "$dir/UNLICENSE"
}
extract aarch64 3750b2e93f37e0c692657da574d7019a101c0084da05a790c83fd335bad973e4
extract x86_64 af7825fcc69a2afc7a7aea55fc9af90e26421d8f20fe59df32e233c0b8a231c1
arm="ripgrep-$version-aarch64-apple-darwin"
lipo -create "$arm/rg" "ripgrep-$version-x86_64-apple-darwin/rg" -output rg
lipo rg -verify_arch arm64 x86_64
mkdir -p licenses
cp "$arm"/{COPYING,LICENSE-MIT,UNLICENSE} licenses/
codesign --force --sign - --timestamp=none rg
./rg --version
