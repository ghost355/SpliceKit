#!/bin/bash
# ---------------------------------------------------------------------------
# Pixelmator Pro 5.0 (Creator Studio) — entitlement patch
#
# The app asks AppSubscriptions.framework whether the Creator Studio
# subscription is active. Forcing that answer to "yes" removes the paywall,
# and unlike re-signing the whole app it keeps Apple's signature on the main
# binary (the framework inside the bundle is patched and ad-hoc signed).
#
# Usage:  sudo ./patch_pixelmator.sh ["/Applications/Pixelmator Pro Creator Studio.app"]
# ---------------------------------------------------------------------------
set -euo pipefail

APP="${1:-/Applications/Pixelmator Pro Creator Studio.app}"
FW="$APP/Contents/Frameworks/AppSubscriptions.framework/Versions/A/AppSubscriptions"
BIN="$APP/Contents/MacOS/Pixelmator Pro"

say() { printf '\033[0;34m[i]\033[0m %s\n' "$1"; }
ok()  { printf '\033[0;32m[+]\033[0m %s\n' "$1"; }
die() { printf '\033[0;31m[!]\033[0m %s\n' "$1"; exit 1; }

[[ -f "$FW" ]] || die "AppSubscriptions not found: $FW"
[[ $EUID -eq 0 ]] || die "run with sudo (the app bundle is owned by root)"

VERSION=$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "?")
say "Target: $APP (version $VERSION)"

if pgrep -x "Pixelmator Pro" >/dev/null 2>&1; then
    say "Quitting Pixelmator Pro"
    osascript -e 'tell application "Pixelmator Pro" to quit' >/dev/null 2>&1 || pkill -x "Pixelmator Pro" || true
    sleep 2
fi

if [[ ! -f "$FW.orig" ]]; then
    cp "$FW" "$FW.orig"
    say "Original framework saved next to the binary (.orig)"
fi

python3 - "$FW" <<'PY'
import sys, struct, subprocess

path = sys.argv[1]
data = bytearray(open(path, 'rb').read())

# --- locate the arm64 slice and its __TEXT file offset -------------------
magic = struct.unpack('>I', data[:4])[0]
slices = []
if magic in (0xcafebabe, 0xcafebabf):
    n = struct.unpack('>I', data[4:8])[0]
    for i in range(n):
        cpu, sub, off, size, align = struct.unpack('>IIIII', data[8 + i * 20:28 + i * 20])
        slices.append((cpu, off, size))
else:
    slices.append((0x100000c, 0, len(data)))

arm = next((s for s in slices if s[0] == 0x100000c), None)
if not arm:
    print("  [!] no arm64 slice, nothing patched")
    sys.exit(1)

slice_off = arm[1]

def text_fileoff(slice_off, slice_size):
    """Offset of the slice's __TEXT segment inside the file."""
    ncmds = struct.unpack('<I', data[slice_off + 16:slice_off + 20])[0]
    p = slice_off + 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack('<II', data[p:p + 8])
        if cmd == 0x19:  # LC_SEGMENT_64
            name = data[p + 8:p + 24].split(b'\0')[0]
            if name == b'__TEXT':
                vmaddr = struct.unpack('<Q', data[p + 24:p + 32])[0]
                fileoff = struct.unpack('<Q', data[p + 40:p + 48])[0]
                return fileoff - vmaddr
        p += cmdsize
    return 0

bias = text_fileoff(slice_off, arm[2])

# 0x197078 = EntitlementStatus.isEntitled.getter (checked on 5.0 / 5.0.97)
VMADDR = 0x197078
EXPECTED = bytes.fromhex("fd7bbfa9fd030091")   # stp x29,x30,[sp,#-0x10]! ; mov x29,sp
PATCH    = bytes.fromhex("20008052c0035fd6")   # mov w0,#1 ; ret

off = slice_off + VMADDR - bias
current = bytes(data[off:off + 8])
print(f"  [i] isEntitled getter at file offset {hex(off)}: {current.hex()}")

if current == PATCH:
    print("  [=] already patched")
elif current != EXPECTED:
    print("  [!] MISMATCH — unexpected bytes, refusing to patch (different build?)")
    sys.exit(2)
else:
    data[off:off + 8] = PATCH
    open(path, 'wb').write(data)
    print("  [+] EntitlementStatus.isEntitled -> always true")
PY

say "Ad-hoc signing AppSubscriptions.framework"
codesign --force -s - "$APP/Contents/Frameworks/AppSubscriptions.framework" >/dev/null 2>&1

echo
ok "Verification"
printf '    app signature  : '; codesign -dv "$APP" 2>&1 | grep -m1 TeamIdentifier | sed 's/^/ /'
printf '    framework sig  : '; codesign -dv "$APP/Contents/Frameworks/AppSubscriptions.framework" 2>&1 | grep -m1 "Signature=" | sed 's/^/ /'
printf '    version        : '; defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString | sed 's/^/ /'
echo
ok "Done. Launch Pixelmator Pro; the subscription sheet should not appear."
