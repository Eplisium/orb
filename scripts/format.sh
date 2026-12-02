#!/bin/bash
# format.sh — rewrite Swift sources in place with swift-format, using the
# repository's .swift-format configuration.
#
# Usage: scripts/format.sh [paths...]     (default: Sources Tests)
#
# swift-format ships with the Swift toolchain (`swift format`). Format only the
# files you are changing in a feature PR (pass their paths); a whole-tree
# reformat belongs in its own commit so it doesn't bury real changes.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
if [ $# -eq 0 ]; then set -- Sources Tests; fi
swift format format --configuration "$PROJECT_DIR/.swift-format" --in-place --recursive --parallel "$@"
