#!/bin/sh
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"

if command -v xcodegen >/dev/null 2>&1; then
    XCODEGEN="$(command -v xcodegen)"
elif [ -x /opt/homebrew/bin/xcodegen ]; then
    XCODEGEN=/opt/homebrew/bin/xcodegen
elif [ -x /usr/local/bin/xcodegen ]; then
    XCODEGEN=/usr/local/bin/xcodegen
else
    echo "xcodegen was not found" >&2
    exit 1
fi

"$XCODEGEN" generate
xcodebuild -scheme Brewer -configuration Release \
    -destination 'platform=macOS' \
    -derivedDataPath "$ROOT/DerivedData" build

APP="$ROOT/DerivedData/Build/Products/Release/Brewer.app"
if [ -d "$APP" ]; then
    rm -rf /Applications/Brewer.app
else
    echo "Built app not found: $APP" >&2
    exit 1
fi
ditto "$APP" /Applications/Brewer.app
