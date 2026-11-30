#!/bin/sh
# File-backed OCBM bundle and single-function USB composition for C2Air only.
set -eu
# Rule #1 gate (owner, 2026-11-30): refuse until this target has the complete OCBM set.
# Refusing makes /init fall back to NCM maintenance, so the unit stays reachable.
echo 'REFUSED (Rule #1): no complete OCBM set exists for the C2Air (riscv32) yet. OCBM installs and runs only as the full baseline/common/shared/ocbm-set; anything less is INCOMPLETE and must not be distributed.' >/dev/console 2>/dev/null || echo 'REFUSED (Rule #1): no complete OCBM set exists for the C2Air (riscv32) yet. OCBM installs and runs only as the full baseline/common/shared/ocbm-set; anything less is INCOMPLETE and must not be distributed.' >&2
exit 1

O=${OCBM_HOME:-/opt/ocbm}
P=/var/lib/ocbm
G=/sys/kernel/config/usb_gadget/c2air
S=$G/configs/c.1
F=/dev/ffs-ocbm
B=/run/log/ocbm-accessory.log

want=$(cat "$P/overlay.sha256")
actual=$(sha256sum "$P/overlay.tgz" | cut -d' ' -f1)
[ "$actual" = "$want" ] || { echo 'C2Air: OCBM bundle SHA-256 mismatch'; exit 1; }
mount -t tmpfs -o size=24m tmpfs "$O"
mkdir -p "$O/bin" "$O/etc" /run/ocbm
tar -xzf "$P/overlay.tgz" -C "$O/bin"
for exe in ocbm-accessory ocbmd iap2d carplayd btd aa-bridge airplayd iap_role_switch; do test -x "$O/bin/$exe"; done
test -x /sbin/c2air-ocbm-supervisor
printf 'content_id=%s\n' "$actual" >"$O/etc/BUNDLE"
printf 'ok\n' >/run/ocbm/bundle.state

UDC=$(ls /sys/class/udc | sed -n '1p')
test -n "$UDC"
mkdir -p "$G/strings/0x409" "$S/strings/0x409" "$G/functions/ffs.ocbm" "$F"
# Preserve the C2Air host match so its USB pacing is independent of CCPA.
echo 0x1f3a >"$G/idVendor"
echo 0xace2 >"$G/idProduct"
echo 'Carlinkit' >"$G/strings/0x409/manufacturer"
echo 'C2Air OCBM' >"$G/strings/0x409/product"
echo 'OCBM' >"$S/strings/0x409/configuration"
mount -t functionfs ocbm "$F"
ln -s "$G/functions/ffs.ocbm" "$S/"
export OCBM_ENTER_NCM_CMD='/sbin/c2air-ocbm-maintenance'
export OCBM_MIC_HOST_ELD=1
"$O/bin/ocbm-accessory" -f "$F" -p /run/ocbm-accessory.pid \
    -l /tmp/box.log -- "$O/bin/ocbmd" >>"$B" 2>&1 &
bridge=$!
cleanup() {
    kill "$bridge" 2>/dev/null || :
    wait "$bridge" 2>/dev/null || :
    umount "$F" 2>/dev/null || :
}
trap cleanup EXIT
for i in 1 2 3 4 5; do [ -e "$F/ep1" ] && break; sleep 1; done
test -e "$F/ep1"
# Per-unit USB serial, made once (the V821 exposes no readable chip ID). GM AAOS 14 admits this identity
# only after an MTP primer with the same serial: the shared usb-primer (baseline/common/shared) presents it
# and then binds the UDC itself, or binds directly where it does not apply.
SER=$(cat "$P/usb_serial" 2>/dev/null || :)
if ! printf '%s\n' "$SER" | grep -qx 'C2A[0-9A-F]\{14\}'; then
    SER=C2A$(od -A n -N 7 -t x1 /dev/urandom | tr -d ' \n' | tr a-f A-F)
    printf '%s\n' "$SER" >"$P/usb_serial.tmp" && mv "$P/usb_serial.tmp" "$P/usb_serial" && sync
fi
echo "$SER" >"$G/strings/0x409/serialnumber"
setsid /usr/sbin/usb-primer watch "$G" "$UDC" </dev/null >/run/log/usb-primer.log 2>&1 &
setsid /sbin/c2air-ocbm-supervisor </dev/null >/tmp/ocbm-supervisor.log 2>&1 &
trap - EXIT
