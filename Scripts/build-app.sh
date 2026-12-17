#!/bin/bash
# Builds build/DewPoint.app from project.yml, sandboxed and signed to run on this Mac.
# Fails on any compiler warning. Debug builds have a Run Now button and Open Log.
# Usage: Scripts/build-app.sh [debug|release]
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-debug}" in
    debug) CONFIG=Debug ;;
    release) CONFIG=Release ;;
    *) echo "Usage: $0 [debug|release]" >&2; exit 64 ;;
esac
xcodegen generate --quiet
LOG="$(mktemp)"
trap 'rm -f "$LOG"' EXIT
if ! xcodebuild -project DewPoint.xcodeproj -scheme "DewPoint App" -configuration "$CONFIG" \
    -destination 'platform=macOS' -derivedDataPath build/DerivedData build >"$LOG" 2>&1; then
    grep -E "error:|warning:" "$LOG" | sort -u || tail -40 "$LOG"
    echo "Build failed (full log: rerun without the redirect)." >&2
    exit 1
fi
# Xcode notes, for every app without App Intents, that it skipped their metadata: not a
# warning about this code, so it is the one line let through.
if grep -E "warning:" "$LOG" | grep -v "Metadata extraction skipped. No AppIntents.framework dependency found." \
    | sort -u | grep .; then
    echo "Build has warnings." >&2
    exit 1
fi
rm -rf build/DewPoint.app
ditto "build/DerivedData/Build/Products/$CONFIG/DewPoint.app" build/DewPoint.app
codesign --verify --strict build/DewPoint.app
echo "Built $PWD/build/DewPoint.app ($CONFIG)"
