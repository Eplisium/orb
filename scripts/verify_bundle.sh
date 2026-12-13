#!/bin/bash
# verify_bundle.sh — sanity-check a packaged ORB.app (Info.plist keys, version,
# signature) and, when present, its dSYM. Used by CI and the release workflow
# after build_app.sh.
#
# Usage: scripts/verify_bundle.sh path/to/ORB.app [path/to/ORB.app.dSYM]
#
# The dSYM defaults to the sibling ORB.app.dSYM when it exists. With a dSYM,
# the executable's UUIDs must match the dSYM's, the dSYM must contain DWARF,
# and the executable must be stripped (no debug map left in it).
set -euo pipefail

APP="${1:?usage: verify_bundle.sh path/to/ORB.app [path/to/ORB.app.dSYM]}"
APP="${APP%/}"
DSYM="${2:-}"
if [ -z "$DSYM" ] && [ -d "$APP.dSYM" ]; then DSYM="$APP.dSYM"; fi
PLIST="$APP/Contents/Info.plist"
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
[ -f "$PLIST" ] || { echo "error: $PLIST not found" >&2; exit 1; }

plutil -lint "$PLIST" >/dev/null

status=0
for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion CFBundleExecutable \
           CFBundleDevelopmentRegion LSApplicationCategoryType LSMinimumSystemVersion \
           NSHumanReadableCopyright NSAppleEventsUsageDescription; do
    if ! value="$(plutil -extract "$key" raw -o - "$PLIST" 2>/dev/null)" || [ -z "$value" ]; then
        echo "error: Info.plist is missing $key" >&2
        status=1
    fi
done

expected_version="$(tr -d '[:space:]' < "$PROJECT_DIR/VERSION")"
actual_version="$(plutil -extract CFBundleShortVersionString raw -o - "$PLIST" 2>/dev/null || true)"
if [ "$actual_version" != "$expected_version" ]; then
    echo "error: CFBundleShortVersionString is '$actual_version', VERSION is '$expected_version'" >&2
    status=1
fi

executable="$(plutil -extract CFBundleExecutable raw -o - "$PLIST" 2>/dev/null || true)"
if [ ! -x "$APP/Contents/MacOS/$executable" ]; then
    echo "error: executable Contents/MacOS/$executable is missing" >&2
    status=1
fi

# Don't let a dev checkout's SwiftPM bundle mask a missing release asset.
marks="$APP/Contents/Resources/ORB_ORB.bundle/Contents/Resources/ProviderMarks"
for asset in "$PROJECT_DIR/Sources/ORB/ProviderMarks/"*.svg "$PROJECT_DIR/Sources/ORB/ProviderMarks/NOTICE.md"; do
    if ! cmp -s "$asset" "$marks/$(basename "$asset")"; then
        echo "error: missing or stale provider resource $(basename "$asset")" >&2
        status=1
    fi
done

codesign --verify --deep --strict "$APP"

if [ -n "$DSYM" ]; then
    binary="$APP/Contents/MacOS/$executable"
    dsym_dwarf="$DSYM/Contents/Resources/DWARF/$executable"
    if [ ! -f "$dsym_dwarf" ]; then
        echo "error: $dsym_dwarf not found" >&2
        status=1
    else
        uuids() { dwarfdump --uuid "$1" | awk '{ print $2, $3 }' | sort; }
        binary_uuids="$(uuids "$binary")"
        dsym_uuids="$(uuids "$dsym_dwarf")"
        if [ -z "$binary_uuids" ] || [ "$binary_uuids" != "$dsym_uuids" ]; then
            echo "error: dSYM UUIDs do not match the executable" >&2
            echo "  executable: $binary_uuids" >&2
            echo "  dSYM:       $dsym_uuids" >&2
            status=1
        fi
        if ! dwarfdump --show-section-sizes "$dsym_dwarf" | grep -Eq '^__debug_info +[1-9]'; then
            echo "error: $DSYM has no DWARF debug info (did dsymutil find the object files?)" >&2
            status=1
        fi
    fi
    # A stripped executable keeps no debug map (N_OSO stab entries).
    if [ "$(nm -ap "$binary" | grep -c ' OSO ' || true)" -ne 0 ]; then
        echo "error: $binary still has debug-map symbols; expected a stripped executable" >&2
        status=1
    fi
    [ "$status" -eq 0 ] && echo "dSYM OK: $DSYM ($binary_uuids)"
fi

[ "$status" -eq 0 ] && echo "Bundle OK: $APP ($actual_version)"
exit "$status"
