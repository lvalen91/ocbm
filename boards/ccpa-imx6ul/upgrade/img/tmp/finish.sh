#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# OCBM upgrade, stage 1: run by the stock /script/update_box.sh after once.sh succeeded and the (empty)
# copy step ran. Reboots with the stick still plugged in: U-Boot converts the staged kernel head, the
# baseline recovery boots and its usb-update installs ccpa-baseline/rootfs.img from the stick.
STICK=/mnt/UPAN
LOG=$STICK/ocbm-upgrade.log
[ -e /tmp/ocbm-upgrade.ok ] || exit 0
echo "$(date '+%Y-%m-%d %H:%M:%S' 2> /dev/null) finish.sh: rebooting into the OCBM baseline kernel (stage 2 runs from the stick)" >> "$LOG" 2> /dev/null
echo 2 > /tmp/update_status
echo 100 > /tmp/update_progress
sync
sleep 3
reboot
sleep 20
busybox reboot -f
