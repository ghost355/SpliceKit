#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$ROOT/build/release"
DYLIB="$BUILD/ArchiveConsolidate.dylib"
mkdir -p "$BUILD"
echo "[ArchiveConsolidate] Building $DYLIB"
/usr/bin/xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=14.0 -dynamiclib -fobjc-arc -O2 \
  -framework Foundation -framework AppKit -Wl,-undefined,dynamic_lookup -install_name @rpath/ArchiveConsolidate.dylib \
  -o "$DYLIB" "$ROOT/ArchiveConsolidate.m"
codesign --force -s - "$DYLIB" >/dev/null 2>&1 || true
nm -gU "$DYLIB" | grep -q "SpliceKitPlugin_init" || { echo "missing SpliceKitPlugin_init" >&2; exit 1; }
echo "[ArchiveConsolidate] Built $DYLIB"
if [ "${1:-}" = "build" ]; then exit 0; fi
PLUGIN_ROOT="$HOME/Library/Containers/com.apple.FinalCutApp/Data/Library/Application Support/SpliceKit/plugins"
[ -d "$PLUGIN_ROOT" ] || PLUGIN_ROOT="$HOME/Library/Application Support/SpliceKit/plugins"
DEST="$PLUGIN_ROOT/com.pavel.archive-consolidate"
mkdir -p "$DEST"
cp "$ROOT/plugin.json" "$DEST/plugin.json"
cp "$DYLIB" "$DEST/ArchiveConsolidate.dylib"
cp "$ROOT/archive_consolidate.py" "$DEST/archive_consolidate.py"
chmod +x "$DEST/archive_consolidate.py"
echo "[ArchiveConsolidate] Installed to $DEST"
echo "[ArchiveConsolidate] Restart Final Cut Pro to load: Splices ▸ Archive / Consolidate…"
