#!/bin/bash
# Renders the App Store screenshots (2880x1800) into AppStore/Screenshots from the app's
# own views, in demo mode (made-up destinations and counts; see Sources/ArchiveApp/Demo.swift
# and DemoShots.swift). The views are drawn offscreen, so nothing on the screen is captured.
#
# Safe beside a DewPoint already running: the demo build goes to its own folders (not
# build/DewPoint.app), runs as a copy with its own bundle id, reads no ledger or settings,
# touches no destination, and keeps its files in a temporary folder. It quits by itself;
# if it hangs, it is stopped by its process id, never by name.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
APP="$WORK/DewPoint Demo.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
cleanup() {
    # macOS may have registered the temporary copy; forget it before it's deleted.
    [ -d "$APP" ] && "$LSREGISTER" -u "$APP" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

cd "$ROOT"
xcodegen generate --quiet
if ! xcodebuild -project DewPoint.xcodeproj -scheme "DewPoint App" -configuration Debug \
    -destination 'platform=macOS' -derivedDataPath build/screenshots/DerivedData build >"$WORK/build.log" 2>&1; then
    grep -E "error:" "$WORK/build.log" | sort -u || tail -40 "$WORK/build.log"
    echo "Build failed." >&2
    exit 1
fi
ditto build/screenshots/DerivedData/Build/Products/Debug/DewPoint.app "$APP"
# A bundle id of its own, so it shares no preferences or registration with the real app,
# and signed ad hoc without the sandbox, so it may write the pictures into this folder.
plutil -replace CFBundleIdentifier -string app.gvdb.DewPoint.Demo "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" 2>/dev/null

# Drawn into a temporary folder first; AppStore/Screenshots is replaced only once all four are made.
SHOTS="$WORK/Screenshots"
"$APP/Contents/MacOS/DewPoint" -demo -demo-shots "$SHOTS" -demo-dark &
PID=$!
for _ in $(seq 120); do
    kill -0 "$PID" 2>/dev/null || break
    sleep 1
done
if kill -0 "$PID" 2>/dev/null; then
    kill "$PID"
    echo "The demo app didn't finish in two minutes; stopped it (pid $PID)." >&2
    exit 1
fi
wait "$PID"
for name in 1-every-copy-checked 2-no-password 3-waits 4-problems; do
    if [ ! -s "$SHOTS/$name.png" ]; then
        echo "$name.png wasn't made; AppStore/Screenshots is unchanged." >&2
        exit 1
    fi
done
# The single windows, light and dark, are for checking the look, not for the App Store.
CHECK="$ROOT/build/screenshots/check"
rm -rf "$CHECK"
mkdir -p "$CHECK"
find "$SHOTS" -maxdepth 1 \( -name 'dark-*.png' -o -name 'check-*.png' \) -exec mv {} "$CHECK" \;
missing=0
for prefix in check dark check-contrast check-contrast-dark; do
    names="panel settings-sources settings-destinations settings-schedule settings-general"
    case "$prefix" in check|dark) names="$names problems problems-empty setup pro-offer" ;; esac
    for name in $names; do
        if [ ! -s "$CHECK/$prefix-$name.png" ]; then
            echo "$prefix-$name.png wasn't made." >&2
            missing=1
        fi
    done
done
if [ "$missing" = 1 ]; then
    echo "Some pictures for checking are missing; AppStore/Screenshots is unchanged." >&2
    exit 1
fi
rm -rf "$ROOT/AppStore/Screenshots"
mkdir -p "$ROOT/AppStore"
mv "$SHOTS" "$ROOT/AppStore/Screenshots"
ls "$ROOT/AppStore/Screenshots"
echo "Light and dark windows for checking: $CHECK"
