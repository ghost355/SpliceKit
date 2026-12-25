#!/bin/bash
# Build BrowserIconColor.dylib and install the SpliceKit plugin.
#   ./install.sh        build + install
#   ./install.sh build  build only
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$ROOT/build/release"
DYLIB="$BUILD/BrowserIconColor.dylib"

mkdir -p "$BUILD"
echo "[BrowserIconColor] Building $DYLIB"
/usr/bin/xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -dynamiclib \
  -fobjc-arc -O2 \
  -framework Foundation -framework AppKit -framework CoreGraphics \
  -Wl,-undefined,dynamic_lookup -install_name @rpath/BrowserIconColor.dylib \
  -o "$DYLIB" "$ROOT/BrowserIconColor.m"
codesign --force -s - "$DYLIB" >/dev/null 2>&1 || true
nm -gU "$DYLIB" | grep -q "SpliceKitPlugin_init" || { echo "missing SpliceKitPlugin_init" >&2; exit 1; }
echo "[BrowserIconColor] Built $DYLIB"

if [ "${1:-}" = "build" ]; then exit 0; fi

PLUGIN_ROOT="$HOME/Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins"
if [ ! -d "$PLUGIN_ROOT" ]; then
  PLUGIN_ROOT="$HOME/Library/Application Support/SpliceKit/plugins"
fi
DEST="$PLUGIN_ROOT/com.pavel.browser-icon-color"
mkdir -p "$DEST"
cp "$ROOT/plugin.json" "$DEST/plugin.json"
cp "$DYLIB" "$DEST/BrowserIconColor.dylib"
echo "[BrowserIconColor] Installed to $DEST"
echo "[BrowserIconColor] Restart Final Cut Pro to load the plugin."
