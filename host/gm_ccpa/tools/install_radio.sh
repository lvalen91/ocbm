#!/bin/bash
# Install the newest built APK on the locally attached ADB radio, then run every adb grant the app needs.
# For a radio on this machine's own USB/ADB (no network hop). Procedures this automates: docs/06 §4.
#
# Usage: tools/install_radio.sh [--fresh] [--bt-profiles] [APK]
#   APK            default: the newest apk/gmccpa-debug-*.apk (build output of tools/build_apk.sh)
#   --fresh        uninstall first (wipes app data: hotspot, mode, remembered iPhone), wait 30 s, then install
#   --bt-profiles  also set bluetooth_disabled_profiles=67584 (radio HFP client + A2DP sink off) and restart the
#                  radio's Bluetooth (svc bluetooth, no reboot). GLOBAL: every phone on the radio loses them.
# Env: ADB_SERIAL picks the device when more than one is attached (else the single one is used).
#
# Install flags: -i com.android.vending -r -g --user <current user>. Then, for that user: launch once (registers
# the CarPlay call account), runtime permissions, READ_LOGS, display-over-apps appop, ASSISTANT + DIALER roles,
# and the carplay-call account enable. Never reboots anything.
set -euo pipefail

GM_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
ADB="$(command -v adb || echo "$SDK/platform-tools/adb")"
[ -x "$ADB" ] || { echo "FATAL: adb not found (PATH or $SDK/platform-tools)" >&2; exit 2; }

FRESH=0; BTPROF=0; APK=""
for a in "$@"; do
    case "$a" in
        --fresh) FRESH=1 ;;
        --bt-profiles) BTPROF=1 ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        -*) echo "FATAL: unknown option $a" >&2; exit 2 ;;
        *) APK="$a" ;;
    esac
done

# ---- APK -------------------------------------------------------------------------------------------
if [ -z "$APK" ]; then
    APK="$(ls -t "$GM_ROOT"/apk/gmccpa-debug-*.apk 2>/dev/null | head -1 || true)"
    [ -n "$APK" ] || { echo "FATAL: no apk/gmccpa-debug-*.apk — run tools/build_apk.sh first" >&2; exit 2; }
fi
[ -f "$APK" ] || { echo "FATAL: APK not found: $APK" >&2; exit 2; }
# The package comes from the APK itself (x86_64 builds install as android.car.usb.handler, arm64 as zeno.gmccpa).
AAPT2="$(ls -d "$SDK"/build-tools/*/aapt2 2>/dev/null | sort -V | tail -1 || true)"
PKG=""
[ -n "$AAPT2" ] && PKG="$("$AAPT2" dump packagename "$APK" 2>/dev/null || true)"
if [ -z "$PKG" ]; then case "$APK" in *-arm64-v8a*) PKG=zeno.gmccpa ;; *) PKG=android.car.usb.handler ;; esac; fi

# ---- device ----------------------------------------------------------------------------------------
if [ -z "${ADB_SERIAL:-}" ]; then
    DEVS="$("$ADB" devices | awk 'NR>1 && $2=="device" {print $1}')"
    N="$(printf '%s\n' "$DEVS" | grep -c . || true)"
    [ "$N" != 0 ] || { echo "FATAL: no ADB device attached (check the USB cable and that adb is authorized)" >&2; exit 2; }
    [ "$N" = 1 ] || { echo "FATAL: $N ADB devices attached — set ADB_SERIAL to pick one:" >&2; "$ADB" devices -l >&2; exit 2; }
    ADB_SERIAL="$DEVS"
fi
A() { "$ADB" -s "$ADB_SERIAL" "$@"; }
sh_() { A shell "$@" | tr -d '\r'; }
U="$(sh_ am get-current-user)"
case "$U" in ''|*[!0-9]*) echo "FATAL: could not read the current Android user (got '$U')" >&2; exit 2 ;; esac
echo "[radio] model=$(sh_ getprop ro.product.model) android=$(sh_ getprop ro.build.version.release) user=$U"
echo "[apk]   $(basename "$APK")  package=$PKG"

# ---- install ---------------------------------------------------------------------------------------
if [ "$FRESH" = 1 ]; then
    echo "[fresh] uninstalling $PKG (app data and grants are wiped)"
    A uninstall "$PKG" || echo "        (not installed)"
    echo "[fresh] waiting 30 s before reinstalling (docs/06 §4)"; sleep 30
fi
A install -i com.android.vending -r -g --user "$U" "$APK"

# ---- launch once: registers the CarPlay call account the enable below needs -----------------------
sh_ am start --user "$U" -n "$PKG/zeno.gmccpa.MainActivity" >/dev/null
for _ in $(seq 1 15); do [ -n "$(sh_ pidof "$PKG")" ] && break; sleep 1; done
sleep 3

# ---- grants ----------------------------------------------------------------------------------------
ok() { echo "[grant] $1: ok"; }
bad() { echo "[grant] $1: FAILED" >&2; FAIL=1; }
FAIL=0
for p in BLUETOOTH_CONNECT BLUETOOTH_SCAN BLUETOOTH_ADVERTISE RECORD_AUDIO READ_LOGS; do
    if A shell pm grant --user "$U" "$PKG" "android.permission.$p" >/dev/null 2>&1; then ok "$p"; else bad "$p"; fi
done
if A shell appops set --user "$U" "$PKG" SYSTEM_ALERT_WINDOW allow >/dev/null 2>&1; then ok SYSTEM_ALERT_WINDOW; else bad SYSTEM_ALERT_WINDOW; fi
for r in ASSISTANT DIALER; do
    if A shell cmd role add-role-holder --user "$U" "android.app.role.$r" "$PKG" >/dev/null 2>&1; then ok "role $r"; else bad "role $r"; fi
done
ACCT="$PKG/zeno.gmccpa.telecom.CarPlayConnectionService"
ENABLED=0
for _ in $(seq 1 10); do   # the account exists once the app has registered it at startup
    if sh_ telecom set-phone-account-enabled "$ACCT" carplay-call "$U" | grep -q "enabled"; then ENABLED=1; break; fi
    sleep 1
done
if [ "$ENABLED" = 1 ]; then ok "carplay-call account"; else bad "carplay-call account (not registered yet? open the app, re-run)"; fi

# ---- optional: the radio's own Bluetooth profiles (global) -----------------------------------------
if [ "$BTPROF" = 1 ]; then
    echo "[bt]    bluetooth_disabled_profiles: $(sh_ settings get global bluetooth_disabled_profiles) -> 67584"
    A shell settings put global bluetooth_disabled_profiles 67584
    A shell svc bluetooth disable; sleep 3; A shell svc bluetooth enable; sleep 5
fi

# ---- verify ----------------------------------------------------------------------------------------
echo "[check] version:    $(sh_ dumpsys package "$PKG" | sed -n 's/^ *versionName=//p' | head -1)"
echo "[check] dialer:     $(sh_ telecom get-default-dialer)"
echo "[check] assistant:  $(sh_ settings --user "$U" get secure voice_interaction_service)"
echo "[check] bt profiles disabled: $(sh_ settings get global bluetooth_disabled_profiles) (67584 = HFP client + A2DP sink)"
echo "[check] active bt profiles:   $(sh_ dumpsys bluetooth_manager | sed -n 's/^ *Profile: //p' | tr '\n' ' ')"
[ "$FAIL" = 0 ] && echo "[done]  installed and granted" || { echo "[done]  installed; some grants FAILED (above)" >&2; exit 1; }
