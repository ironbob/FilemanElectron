#!/usr/bin/env bash
# Build the pinned LGPL client library for the standalone probe or the macOS app.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cache="$root/apps/macos/DerivedData/smb-deps"
version=7.0.0
digest=494c238c7b067781d5ceaa89bb588add88d3e6ad3733fb1f65d296ac23fc5590
archive="$cache/libsmb2-$version.tar.gz"
prefix="$root/core/vendor/libsmb2"
options=(-DCMAKE_OSX_DEPLOYMENT_TARGET=11.0)
case "${1:-}" in
  --universal)
    prefix="$cache/universal"
    options+=('-DCMAKE_OSX_ARCHITECTURES=arm64;x86_64')
    ;;
  --force|'') ;;
  *) echo "Usage: $0 [--force|--universal]" >&2; exit 2 ;;
esac
lib="$prefix/lib/libsmb2.7.dylib"

if [[ -f "$lib" && "${1:-}" != --force ]]; then
  if [[ "${1:-}" != --universal ]] || {
    [[ -f "$prefix/source.sha256" && "$(cat "$prefix/source.sha256")" == "$digest" ]] &&
    lipo "$lib" -verify_arch arm64 x86_64
  }; then
    echo "$lib"
    exit 0
  fi
fi

command -v cmake >/dev/null || { echo "cmake is required" >&2; exit 1; }
mkdir -p "$cache"
work=$(mktemp -d "$cache/build.XXXXXX")
trap 'rm -r "$work"' EXIT
if [[ ! -f "$archive" ]]; then
  curl -fsSL --max-time 120 \
    "https://codeload.github.com/sahlberg/libsmb2/tar.gz/refs/tags/libsmb2-$version" \
    -o "$work/source.tar.gz"
  echo "$digest  $work/source.tar.gz" | shasum -a 256 -c -
  mv "$work/source.tar.gz" "$archive"
fi
echo "$digest  $archive" | shasum -a 256 -c -
mkdir "$work/src"
tar -xzf "$archive" -C "$work/src" --strip-components=1
cmake -S "$work/src" -B "$work/build" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$prefix" \
  -DCMAKE_INSTALL_NAME_DIR=@rpath \
  -DBUILD_SHARED_LIBS=ON -DENABLE_UTILS=OFF -DENABLE_LIBDCERPC=OFF \
  -DENABLE_LIBKRB5=OFF -DENABLE_GSSAPI=OFF \
  "${options[@]}" >/dev/null
cmake --build "$work/build" -j4 >/dev/null
cmake --install "$work/build" >/dev/null
if [[ "${1:-}" == --universal ]]; then
  lipo "$lib" -verify_arch arm64 x86_64
fi
cp "$work/src/COPYING" "$work/src/LICENCE-LGPL-2.1.txt" "$prefix/"
echo "$digest" > "$prefix/source.sha256"
otool -L "$lib"
