#!/usr/bin/env bash
# Run both native listing benchmarks serially. Each creates and cleans up
# its own directory of 100,000 regular files in the system temp directory.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/build-macos.sh --release
FILEMAN_BENCH_LIST=1 swift test -c release --package-path apps/macos/Packages/FilemanCoreFFI
FILEMAN_BENCH_WINDOW=1 apps/macos/DerivedData/Build/Products/Release/Fileman.app/Contents/MacOS/Fileman --verify-local
