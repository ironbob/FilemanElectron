#!/usr/bin/env bash
# Keep the macOS helper and its distribution notices together. The archive
# contains the same universal 7zz as the repository's Electron tool cache.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cache="$root/apps/macos/DerivedData/sevenzip-deps"
version=26.02
name="7z${version//./}-mac.tar.xz"
archive="$cache/$name"
digest=1cf6760579502f87e591ff5c73a005ec50b3e4d6f507e8b038382d563c3175b9
binary=9c56cf3379a0d8544e9244958b96fdc7c17f9ce70f5a160eb2b41f5f3df96d8c
mkdir -p "$cache"
work=$(mktemp -d "$cache/unpack.XXXXXX")
trap 'rm -r "$work"' EXIT
if [[ ! -f "$archive" ]]; then
  curl -fsSL --max-time 120 "https://github.com/ip7z/7zip/releases/download/$version/$name" \
    -o "$work/$name"
  echo "$digest  $work/$name" | shasum -a 256 -c -
  mv "$work/$name" "$archive"
fi
echo "$digest  $archive" | shasum -a 256 -c -
tar -xJf "$archive" -C "$work" 7zz License.txt
echo "$binary  $work/7zz" | shasum -a 256 -c -
lipo "$work/7zz" -verify_arch arm64 x86_64
test -s "$work/License.txt"
for file in 7zz License.txt; do
  if ! cmp -s "$work/$file" "$cache/$file"; then
    mv "$work/$file" "$cache/$file"
  fi
done
echo "$cache/7zz"
