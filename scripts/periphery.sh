#!/bin/bash
# periphery.sh — scan the package for unused code with Periphery, using the
# committed .periphery.yml.
#
# Usage: scripts/periphery.sh [periphery scan options]
#   e.g. scripts/periphery.sh --format csv --write-results /tmp/unused.csv
#
# Environment:
#   PERIPHERY=/path/to/periphery   Binary to use (default: `periphery` on PATH).
#   PERIPHERY_JOBS=N               Parallel jobs for the debug build (default 4).
#   PERIPHERY_SKIP_BUILD=1         Reuse the existing debug build and index.
#
# Install: `brew install periphery`, or unzip the release binary from
# https://github.com/peripheryapp/periphery/releases.
#
# The script builds the package itself (`swift build --build-tests`) and then
# scans with --index-store-path: Swift Build (the SwiftPM default since Swift
# 6.4) writes the index to .build/out, not to the .build/debug/index/store path
# Periphery's own build step expects. The report is advisory: never delete
# code only because Periphery flagged it.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PERIPHERY="${PERIPHERY:-$(command -v periphery || true)}"
if [ -z "$PERIPHERY" ] || [ ! -x "$PERIPHERY" ]; then
    echo "error: periphery not found. Install it (brew install periphery) or set PERIPHERY=/path/to/periphery." >&2
    exit 2
fi

cd "$PROJECT_DIR"
if [ -z "${PERIPHERY_SKIP_BUILD:-}" ]; then
    echo "==> swift build --build-tests -j ${PERIPHERY_JOBS:-4}" >&2
    swift build --build-tests -j "${PERIPHERY_JOBS:-4}" >&2
fi

# Swift Build keeps the index in .build/out; the legacy native build system
# (`--build-system native`) uses .build/debug/index/store.
INDEX_STORE=""
for candidate in .build/out .build/debug/index/store; do
    if [ -d "$candidate/v5/units" ]; then INDEX_STORE="$PROJECT_DIR/$candidate"; break; fi
done
if [ -z "$INDEX_STORE" ]; then
    echo "error: no index store under .build; run without PERIPHERY_SKIP_BUILD first." >&2
    exit 2
fi

exec "$PERIPHERY" scan --config "$PROJECT_DIR/.periphery.yml" --project-root "$PROJECT_DIR" \
    --index-store-path "$INDEX_STORE" "$@"
