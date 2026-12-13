#!/bin/bash
# ---------------------------------------------------------------------------
# SpliceKit injection for Final Cut Pro 13 (framework-injection route)
#
# Why not the classic patcher: re-signing the whole app strips Apple's iCloud
# entitlements, and FCP 13 then traps in CloudKit at startup (EXC_BREAKPOINT).
# Here the App Store signature and its entitlements stay untouched — only
# SpliceKit.framework is added and Flexo gets one LC_LOAD_DYLIB, then both are
# ad-hoc signed. macOS accepts that when SIP is disabled.
#
# Usage:  sudo ./patcher/inject13.sh ["/Applications/Final Cut Pro.app"]
# ---------------------------------------------------------------------------
set -euo pipefail

APP="${1:-/Applications/Final Cut Pro.app}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DYLIB="$REPO/build/SpliceKit"
FW="$APP/Contents/Frameworks/SpliceKit.framework"
FLEXO="$APP/Contents/Frameworks/Flexo.framework/Versions/A/Flexo"
INSTALL_NAME="@executable_path/../Frameworks/SpliceKit.framework/Versions/A/SpliceKit"

say() { printf '\033[0;34m[i]\033[0m %s\n' "$1"; }
ok()  { printf '\033[0;32m[+]\033[0m %s\n' "$1"; }
die() { printf '\033[0;31m[!]\033[0m %s\n' "$1"; exit 1; }

[[ $EUID -eq 0 ]] || die "run with sudo (the app bundle is owned by root)"
[[ -d "$APP" ]] || die "app not found: $APP"
[[ -f "$DYLIB" ]] || die "dylib missing: $DYLIB (run 'make all' first)"

VERSION=$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "?")
say "Target: $APP (FCP $VERSION)"
[[ "$VERSION" == 13.* ]] || say "warning: this route is verified on 13.x only"

if pgrep -x "Final Cut Pro" >/dev/null 2>&1; then
    say "Quitting Final Cut Pro"
    osascript -e 'tell application "Final Cut Pro" to quit' >/dev/null 2>&1 || pkill -x "Final Cut Pro" || true
    sleep 3
fi

say "Installing SpliceKit.framework"
rm -rf "$FW"
mkdir -p "$FW/Versions/A/Resources"
cp "$DYLIB" "$FW/Versions/A/SpliceKit"
cat > "$FW/Versions/A/Resources/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>com.splicekit.framework</string>
    <key>CFBundleName</key><string>SpliceKit</string>
    <key>CFBundleExecutable</key><string>SpliceKit</string>
    <key>CFBundlePackageType</key><string>FMWK</string>
    <key>CFBundleVersion</key><string>3.3.9</string>
    <key>CFBundleShortVersionString</key><string>3.3.9</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
ln -sfn A "$FW/Versions/Current"
ln -sfn Versions/Current/SpliceKit "$FW/SpliceKit"
ln -sfn Versions/Current/Resources "$FW/Resources"

if otool -L "$FLEXO" 2>/dev/null | grep -q "SpliceKit.framework/Versions/A/SpliceKit"; then
    ok "LC_LOAD_DYLIB already present in Flexo"
else
    say "Injecting LC_LOAD_DYLIB into Flexo"
    TOOL="${TMPDIR:-/tmp}/splicekit_insert_dylib"
    if [[ ! -x "$TOOL" ]]; then
        say "Building insert_dylib"
        WORK=$(mktemp -d)
        git clone --quiet https://github.com/tyilo/insert_dylib.git "$WORK/src" \
            || die "could not fetch insert_dylib"
        clang -o "$TOOL" "$WORK/src/insert_dylib/main.c" -framework Foundation \
            || die "could not build insert_dylib"
        rm -rf "$WORK"
    fi
    "$TOOL" --inplace --all-yes "$INSTALL_NAME" "$FLEXO" >/dev/null
    ok "Injected into Flexo (both slices)"
fi

say "Ad-hoc signing the modified nested code"
codesign --force -s - "$FW" >/dev/null 2>&1
codesign --force -s - "$APP/Contents/Frameworks/Flexo.framework" >/dev/null 2>&1

echo
ok "Verification"
printf '    app signature : '; codesign -dv "$APP" 2>&1 | grep -m1 TeamIdentifier | sed 's/^/ /'
printf '    main binary   : '; otool -L "$APP/Contents/MacOS/Final Cut Pro" | grep -c SpliceKit | sed 's/^/ splicekit refs in main binary: /'
printf '    Flexo         : '; otool -L "$FLEXO" | grep -c SpliceKit | sed 's/^/ splicekit refs: /'
printf '    Sip status    : '; csrutil status | sed 's/^/ /'
echo
ok "Done. Launch Final Cut Pro normally; the bridge listens on 127.0.0.1:9876."
