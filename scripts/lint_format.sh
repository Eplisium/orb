#!/bin/bash
# lint_format.sh — report swift-format lint findings without changing files.
#
# Usage: scripts/lint_format.sh [--summary] [--strict] [--log FILE] [paths...]
#   (default paths: Sources Tests)
#
# Prints the number of findings on the first line of stdout.
#   --summary    Also print the findings per rule.
#   --strict     Exit 1 when there is at least one finding (default: exit 0).
#   --log FILE   Keep the full swift-format output in FILE.
#
# Uses the repository's .swift-format configuration. CI runs this as an
# advisory (non-blocking) step; fix findings with scripts/format.sh.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SUMMARY=0
STRICT=0
LOG=""
PATHS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --summary) SUMMARY=1 ;;
        --strict) STRICT=1 ;;
        --log)
            [ $# -ge 2 ] || { echo "error: --log needs a file" >&2; exit 2; }
            LOG="$2"; shift ;;
        -h|--help) awk 'NR > 1 && !/^#/ { exit } NR > 1' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) echo "error: unknown option $1" >&2; exit 2 ;;
        *) PATHS+=("$1") ;;
    esac
    shift
done
if [ ${#PATHS[@]} -eq 0 ]; then PATHS=(Sources Tests); fi

cd "$PROJECT_DIR"
OUTPUT="$(mktemp)"
trap 'rm -f "$OUTPUT"' EXIT
# swift-format exits non-zero only for unreadable/unparsable input.
if ! swift format lint --configuration "$PROJECT_DIR/.swift-format" --recursive --parallel "${PATHS[@]}" \
    > "$OUTPUT" 2>&1; then
    cat "$OUTPUT" >&2
    echo "error: swift format lint failed" >&2
    exit 2
fi
[ -z "$LOG" ] || cp "$OUTPUT" "$LOG"

COUNT="$(grep -c ': warning: \[' "$OUTPUT" || true)"
echo "$COUNT"
if [ "$SUMMARY" = 1 ] && [ "$COUNT" -gt 0 ]; then
    echo "--- findings per rule ---"
    grep -o ': warning: \[[A-Za-z]*\]' "$OUTPUT" | sed 's/.*\[//; s/\]//' | sort | uniq -c | sort -rn
fi
if [ "$STRICT" = 1 ] && [ "$COUNT" -gt 0 ]; then exit 1; fi
exit 0
