#!/bin/bash
# Build ExportAAF.dylib and install the plugin with its Python helper + vendored pyaaf2.
#   ./install.sh        build + install (FCP may stay open; plugin loads on next launch)
#   ./install.sh build  build only
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$ROOT/build/release"
DYLIB="$BUILD/ExportAAF.dylib"

mkdir -p "$BUILD"

echo "[ExportAAF] Building $DYLIB"
/usr/bin/xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -dynamiclib \
  -fobjc-arc -O2 \
  -framework Foundation -framework AppKit -framework CoreMedia \
  -Wl,-undefined,dynamic_lookup -install_name @rpath/ExportAAF.dylib \
  -o "$DYLIB" "$ROOT/ExportAAF.m"
codesign --force -s - "$DYLIB" >/dev/null 2>&1 || true
nm -gU "$DYLIB" | grep -q "SpliceKitPlugin_init" || { echo "missing SpliceKitPlugin_init" >&2; exit 1; }
echo "[ExportAAF] Built $DYLIB"

if [ "${1:-}" = "build" ]; then
  exit 0
fi

PLUGIN_ROOT="$HOME/Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins"
if [ ! -d "$PLUGIN_ROOT" ]; then
  PLUGIN_ROOT="$HOME/Library/Application Support/SpliceKit/plugins"
fi
DEST="$PLUGIN_ROOT/com.pavel.export-aaf"
mkdir -p "$DEST/vendor"
rm -rf "$DEST/vendor/aaf2"
cp "$ROOT/plugin.json" "$DEST/plugin.json"
cp "$DYLIB" "$DEST/ExportAAF.dylib"
cp "$ROOT/export_aaf.py" "$DEST/export_aaf.py"
chmod 755 "$DEST/export_aaf.py"
cp -R "$ROOT/vendor/aaf2" "$DEST/vendor/aaf2"
[ -d "$ROOT/vendor/pyaaf2-1.7.1.dist-info" ] && cp -R "$ROOT/vendor/pyaaf2-1.7.1.dist-info" "$DEST/vendor/"
echo "[ExportAAF] Installed to $DEST"
echo "[ExportAAF] Restart Final Cut Pro to load the menu item: Splices ▸ Export AAF…"
