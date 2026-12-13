#!/bin/bash
# ---------------------------------------------------------------------------
# Motion 7 (Creator Studio) — снятие проверки подписки без переподписи приложения.
#
# В отличие от FCP-патчера главный бинарник не трогается вообще: dylib
# внедряется в Flexo.framework внутри бандла, подпись Apple (и entitlements,
# от которых зависит CloudContent/AppsGen) остаётся целой.
#
#   +[Flexo isSPVEnabled]                        -> NO
#   +[FFSubscriptionUtils hasActiveLicense_FCP]  -> YES
#   +[FFSubscriptionUtils isActionDisabled_FCP:] -> NO
#
# Запуск:  sudo ./patch_motion.sh ["/Applications/Motion Creator Studio.app"]
# ---------------------------------------------------------------------------
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP="${1:-/Applications/Motion Creator Studio.app}"
FW="$APP/Contents/Frameworks/Flexo.framework"
FWBIN="$FW/Versions/A/Flexo"
DYLIB_SRC="$HERE/MotionUnlock.dylib"
DYLIB_DST="$FW/Versions/A/MotionUnlock.dylib"
LOAD="@executable_path/../Frameworks/Flexo.framework/Versions/A/MotionUnlock.dylib"
INSERT_DYLIB="/tmp/splicekit_insert_dylib"

say() { printf '\033[0;34m[i]\033[0m %s\n' "$1"; }
ok()  { printf '\033[0;32m[+]\033[0m %s\n' "$1"; }
die() { printf '\033[0;31m[!]\033[0m %s\n' "$1"; exit 1; }

[[ -d "$APP" ]] || die "приложение не найдено: $APP"
[[ -f "$DYLIB_SRC" ]] || die "нет $DYLIB_SRC — соберите: clang -dynamiclib -fobjc-arc -framework Foundation -arch arm64 -arch x86_64 MotionUnlock.m -o MotionUnlock.dylib"
[[ $EUID -eq 0 ]] || die "нужен sudo (бандл принадлежит root)"

VERSION=$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "?")
say "Motion $VERSION: $APP"

if pgrep -x Motion >/dev/null 2>&1; then
    say "закрываю Motion"
    osascript -e 'tell application "Motion" to quit' >/dev/null 2>&1 || pkill -x Motion || true
    sleep 3
fi

[[ -f "$FWBIN.orig" ]] || { cp "$FWBIN" "$FWBIN.orig"; say "сохранён оригинал Flexo (.orig)"; }

cp "$DYLIB_SRC" "$DYLIB_DST"
chmod 755 "$DYLIB_DST"

if otool -L "$FWBIN" 2>/dev/null | awk '{print $1}' | grep -qx "$LOAD"; then
    ok "dylib уже подключён"
else
    if [[ ! -x "$INSERT_DYLIB" ]]; then
        say "собираю insert_dylib"
        TMP=$(mktemp -d)
        git clone --quiet https://github.com/tyilo/insert_dylib.git "$TMP/i" || die "не удалось скачать insert_dylib"
        clang -o "$INSERT_DYLIB" "$TMP/i/insert_dylib/main.c" -framework Foundation || die "не удалось собрать insert_dylib"
        rm -rf "$TMP"
    fi
    "$INSERT_DYLIB" --inplace --all-yes "$LOAD" "$FWBIN" >/dev/null || die "insert_dylib failed"
    ok "LC_LOAD_DYLIB добавлен в Flexo"
fi

codesign --force -s - "$DYLIB_DST" >/dev/null 2>&1
codesign --force -s - "$FW" >/dev/null 2>&1

echo
ok "Проверка"
printf '    подпись приложения : '; codesign -dv "$APP" 2>&1 | grep -m1 TeamIdentifier
printf '    ссылок в Flexo    : '; otool -L "$FWBIN" | grep -c MotionUnlock
printf '    ссылок в бинарнике: '; otool -L "$APP/Contents/MacOS/Motion" | grep -c MotionUnlock
echo
ok "Готово. Запускайте Motion; лог патча: /tmp/motion_unlock.log"
