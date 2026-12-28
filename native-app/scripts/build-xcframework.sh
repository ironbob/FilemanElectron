#!/usr/bin/env bash
# Builds fm-ffi and generates Swift UniFFI bindings + FilemanCoreFFI.xcframework.
#
#   --dev      arm64 only (fast incremental, debug profile)
#   --release  aarch64-apple-darwin + x86_64-apple-darwin, lipo universal, release profile
#
# Output (consumed by the macOS app target in Phase 1):
#   apps/macos/Packages/FilemanCoreFFI/Generated/Swift/fm_ffi.swift
#   apps/macos/Packages/FilemanCoreFFI/Generated/include/{fm_ffiFFI.h,module.modulemap}
#   apps/macos/Packages/FilemanCoreFFI/Generated/FilemanCoreFFI.xcframework
set -euo pipefail

# Match the AppKit deployment target in Rust and C dependencies.
export MACOSX_DEPLOYMENT_TARGET=26.0

MODE="dev"
case "${1:---dev}" in
  --dev) MODE="dev" ;;
  --release) MODE="release" ;;
  -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
  *) echo "usage: $0 [--dev|--release]" >&2; exit 2 ;;
esac

NATIVE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE="$NATIVE_ROOT/core"
OUT_ROOT="$NATIVE_ROOT/apps/macos/Packages/FilemanCoreFFI/Generated"
SWIFT_DIR="$OUT_ROOT/Swift"
INCLUDE_DIR="$OUT_ROOT/include"
XCFRAMEWORK="$OUT_ROOT/FilemanCoreFFI.xcframework"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/fileman-ffi-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Optional local proxy override for restricted environments (cargo does not read git proxy).
if [[ -n "${FILEMAN_CARGO_PROXY:-}" ]]; then
  export CARGO_HTTP_PROXY="$FILEMAN_CARGO_PROXY"
fi

mkdir -p "$SWIFT_DIR" "$INCLUDE_DIR"
START=$(date +%s)

build_arch() { # target-triple profile profile-dir
  local target="$1" profile="$2" profile_dir="$3"
  if [[ "$target" == "host" ]]; then
    cargo build --locked --manifest-path "$CORE/Cargo.toml" -p fm-ffi --lib --profile "$profile" >&2
    echo "$CORE/target/$profile_dir/libfm_ffi"
  else
    cargo build --locked --manifest-path "$CORE/Cargo.toml" -p fm-ffi --lib --profile "$profile" --target "$target" >&2
    echo "$CORE/target/$target/$profile_dir/libfm_ffi"
  fi
}

# MPVKit also embeds Rust (Libdovi). Localize the Rust runtime inside a
# relocatable object so only our UniFFI C ABI is visible to the final linker.
isolate_rust() {
  local base="$1" arch="$2" dir="$WORK/$2"
  mkdir -p "$dir"
  xcrun nm -gjU "$base.dylib" | grep -E '^_(ffi|uniffi)_fm_ffi_' > "$dir/exports"
  local roots=()
  while IFS= read -r symbol; do roots+=(-u "$symbol"); done < "$dir/exports"
  xcrun ld -r -arch "$arch" -platform_version macos 26.0 "$(xcrun --show-sdk-version)" \
    "${roots[@]}" "$base.a" -o "$dir/combined.o"
  xcrun nmedit -s "$dir/exports" -o "$dir/core.o" "$dir/combined.o"
  xcrun libtool -static -o "$dir/libfm_ffi.a" "$dir/core.o"
}

if [[ "$MODE" == "dev" ]]; then
  LIB_BASE="$(build_arch host dev debug)"
  DYLIB="$LIB_BASE.dylib"
  isolate_rust "$LIB_BASE" "$(uname -m)"
  STATIC="$WORK/$(uname -m)/libfm_ffi.a"
else
  ARM_BASE="$(build_arch aarch64-apple-darwin release release)"
  X86_BASE="$(build_arch x86_64-apple-darwin release release)"
  DYLIB="$ARM_BASE.dylib"
  isolate_rust "$ARM_BASE" arm64
  isolate_rust "$X86_BASE" x86_64
  lipo -create "$WORK/arm64/libfm_ffi.a" "$WORK/x86_64/libfm_ffi.a" -output "$WORK/libfm_ffi.a"
  STATIC="$WORK/libfm_ffi.a"
fi

if [[ ! -f "$DYLIB" || ! -f "$STATIC" ]]; then
  echo "build outputs missing: $DYLIB / $STATIC" >&2
  exit 1
fi

# Generate Swift + C header/modulemap from the compiled library metadata.
(cd "$CORE" && cargo run --locked --quiet -p fm-ffi --bin uniffi-bindgen -- \
  generate --library "$DYLIB" --language swift --no-format --out-dir "$WORK/bindgen" >&2)
cp "$WORK/bindgen/fm_ffi.swift" "$SWIFT_DIR/fm_ffi.swift"
cp "$WORK/bindgen/fm_ffiFFI.h" "$INCLUDE_DIR/fm_ffiFFI.h"
cp "$WORK/bindgen/fm_ffiFFI.modulemap" "$INCLUDE_DIR/module.modulemap"

rm -rf "$XCFRAMEWORK"
mkdir -p "$WORK/headers"
cp "$INCLUDE_DIR/fm_ffiFFI.h" "$INCLUDE_DIR/module.modulemap" "$WORK/headers/"
xcodebuild -create-xcframework -library "$STATIC" -headers "$WORK/headers" -output "$XCFRAMEWORK" >&2

ELAPSED=$(( $(date +%s) - START ))
echo "Built FilemanCoreFFI.xcframework ($MODE) in ${ELAPSED}s"
echo "  Swift:       $SWIFT_DIR/fm_ffi.swift"
echo "  XCFramework: $XCFRAMEWORK"
find "$XCFRAMEWORK" -maxdepth 3 -type f | sed "s#$OUT_ROOT/##" | sort
