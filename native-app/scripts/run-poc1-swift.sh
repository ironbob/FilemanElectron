#!/usr/bin/env bash
# Builds the release universal XCFramework, compiles the Swift probe against the generated
# bindings, and runs POC 1 (throttled callbacks, cancel latency, 100k list_dir+sort timing).
set -euo pipefail

NATIVE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GEN="$NATIVE_ROOT/apps/macos/Packages/FilemanCoreFFI/Generated"
REPORT="$NATIVE_ROOT/docs/phase0-reports/poc1-swift.txt"
OUT_BIN="${TMPDIR:-/tmp}/fileman-poc1-swift"
OUT_DIR="${TMPDIR:-/tmp}/fileman-poc1-swift-build"
mkdir -p "$(dirname "$REPORT")" "$OUT_DIR"

"$NATIVE_ROOT/scripts/build-xcframework.sh" --release >/dev/null

LIB="$GEN/FilemanCoreFFI.xcframework/macos-arm64_x86_64/libfm_ffi.a"
[[ -f "$LIB" ]] || { echo "missing release xcframework lib: $LIB" >&2; exit 1; }
[[ -f "$GEN/Swift/fm_ffi.swift" ]] || { echo "missing generated Swift binding" >&2; exit 1; }

echo "→ Compiling Swift probe against generated UniFFI bindings (release)..."
swiftc -O -swift-version 5 -parse-as-library \
  "$NATIVE_ROOT/core/poc/swift_probe/Probe.swift" \
  "$GEN/Swift/fm_ffi.swift" \
  -I "$GEN/include" \
  "$LIB" \
  -liconv -lsqlite3 -framework CoreServices -framework Foundation \
  -o "$OUT_BIN"

echo "→ Running POC 1 Swift probe..."
"$OUT_BIN" | tee "$REPORT"
