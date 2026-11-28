#!/bin/sh
# PID 1 on the C2Air JFFS2 product root. The kernel initramfs still owns rescue.
export PATH=/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
umask 077

for dir in /proc /sys /run /tmp /dev/pts /opt/ocbm /usr/local/bin; do
    /bin/busybox mkdir -p "$dir"
done
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sysfs /sys
/bin/busybox mount -t tmpfs tmpfs /run
/bin/busybox mount -t tmpfs tmpfs /tmp
/bin/busybox mount -t configfs configfs /sys/kernel/config
/bin/busybox mount -t devpts devpts /dev/pts
/bin/busybox mkdir -p /run/log /var/run /var/lib/misc
/bin/busybox ip link set lo up

# UART remains available in product and maintenance modes.
(
    while :; do
        /bin/busybox setsid /bin/busybox cttyhack /bin/sh </dev/ttyS0 >/dev/ttyS0 2>&1
        /bin/busybox sleep 1
    done
) &

export OCBM_HOME=/opt/ocbm
if [ -e /var/lib/ocbm/maintenance ] || ! /sbin/c2air-ocbm-start; then
    echo 'C2Air OCBM: NCM maintenance' >/dev/console
    /sbin/net-down >/run/log/net-down.log 2>&1
    /sbin/net-up >/run/log/net-up.log 2>&1
fi
# PID 1 must stay alive and reap children even if USB is unplugged.
while :; do /bin/busybox sleep 3600; done
