#!/bin/sh
# Run from the C2Air rescue shell with the product scripts already in a staging directory.
# This stages files but leaves the initramfs boot selection unchanged.
set -eu
# Rule #1 gate (owner, 2026-11-30): refuse until this target has the complete OCBM set.
echo 'REFUSED (Rule #1): no complete OCBM set exists for the C2Air (riscv32) yet. OCBM installs and runs only as the full baseline/common/shared/ocbm-set; anything less is INCOMPLETE and must not be distributed.' >&2
exit 1

umask 077
S=${1:?pass the product script directory}
R=/mnt/root
P=$R/var/lib/ocbm

grep -q '^mtd:rootfs /mnt/root jffs2 rw' /proc/mounts || {
    echo 'C2Air JFFS2 is not mounted writable' >&2
    exit 1
}
test -x "$R/bin/busybox"
test -x "$R/usr/sbin/hostapd"
test -x "$R/usr/sbin/hostapd_cli"
test -s "$P/overlay.tgz"
test ! -e "$R/etc/c2air-release" || { echo 'product boot is already armed' >&2; exit 1; }
test "$(sha256sum "$P/overlay.tgz" | cut -d' ' -f1)" = "$(cat "$P/overlay.sha256")"

mkdir -p "$R/dev" "$R/proc" "$R/sys" "$R/run" "$R/tmp" "$R/sbin" "$R/etc" "$R/opt/ocbm" "$R/usr/local/bin"
for applet in $("$R/bin/busybox" --list); do
    target="$R/bin/$applet"
    if [ ! -e "$target" ] && [ ! -L "$target" ]; then ln -s busybox "$target"; fi
done
for h in radio-up radio-down radio-id radio-status bt-attach net-up net-down; do
    test -x "/sbin/$h"
    cp -L "/sbin/$h" "$R/sbin/$h"
done
for f in usb.conf ncm.sh radio.conf; do
    test -r "/etc/$f"
    cp -L "/etc/$f" "$R/etc/$f"
done
for h in c2air_product_init c2air_product_ocbm c2air_product_maintenance c2air_mainline_supervisor; do
    sh -n "$S/$h.sh"
done
sh -n "$S/usb-primer"   # copy baseline/common/shared/usb-primer into the script directory too
cp "$S/c2air_product_init.sh" "$R/init"
cp "$S/c2air_product_ocbm.sh" "$R/sbin/c2air-ocbm-start"
cp "$S/c2air_product_maintenance.sh" "$R/sbin/c2air-ocbm-maintenance"
cp "$S/c2air_mainline_supervisor.sh" "$R/sbin/c2air-ocbm-supervisor"
mkdir -p "$R/usr/sbin"
cp "$S/usb-primer" "$R/usr/sbin/usb-primer"   # baseline/common/shared/usb-primer
cat >"$R/sbin/reboot" <<'REBOOT'
#!/bin/sh
sync
exec /bin/busybox reboot -f
REBOOT
chmod 755 "$R/init" "$R/sbin/c2air-ocbm-start" "$R/sbin/c2air-ocbm-maintenance" \
    "$R/sbin/c2air-ocbm-supervisor" "$R/usr/sbin/usb-primer" "$R/sbin/reboot"
sync
echo 'C2Air product root staged; boot selection remains unchanged'
