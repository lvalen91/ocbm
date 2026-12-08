#!/bin/sh
# Host simulation of img/tmp/once.sh + finish.sh under a given shell (dash, bash --posix, busybox sh):
# the stock paths are rewritten into a temp dir, ocbm-stage is a stub with scripted exit codes, the radio is
# a stand-in /sys/bus/sdio. Checks ordering (no install call before the bundle is verified), exit codes,
# the stick contents and the log for each scenario. No device, no root.
#   test/sim_once.sh SHELL PAYLOAD_TMP_DIR      (PAYLOAD_TMP_DIR = an extracted .img's tmp/)
# shellcheck disable=SC2016,SC2034 # the checks are eval'd strings; RC/FRC/RSHA are read inside them
set -u
SRC=$2
# absolute path of the shell: the scenarios put a stand-in `busybox` (for finish.sh's `busybox reboot -f`) first in PATH
# shellcheck disable=SC2086
set -- $1
SHELL_UNDER_TEST="$(command -v "$1") $(shift; echo "$*")"
fails=0
pass() { printf '  %-72s ok\n' "$1"; }
bad() { printf '  %-72s FAIL\n' "$1"; fails=$((fails + 1)); }
t() { if eval "$2"; then pass "$1"; else bad "$1"; fi; }

# scenario NAME SDIO_IDS SELFTEST CHECK DRY INSTALL [setup-command]
run() {
    T=$(mktemp -d "${TMPDIR:-/tmp}/ocbm-sim.XXXXXX")
    mkdir -p "$T/update" "$T/UPAN" "$T/sdio" "$T/bin"
    cp -R "$SRC" "$T/update/tmp"
    # stub ocbm-stage: records calls, exit codes from the scenario; MANIFEST entry updated for it
    cat > "$T/update/tmp/ocbm/ocbm-stage" << EOF
#!/bin/sh
echo "\$*" >> "$T/calls"
case "\$1" in
    --self-test) exit $3 ;;
    --check-stock) exit $4 ;;
    --dry-run) exit $5 ;;
    *) [ -f "$T/UPAN/ccpa-baseline/rootfs.img" ] && echo bundle-present-at-install >> "$T/calls"; exit $6 ;;
esac
EOF
    chmod 755 "$T/update/tmp/ocbm/ocbm-stage"
    h=$(sha256sum "$T/update/tmp/ocbm/ocbm-stage" | cut -d' ' -f1)
    grep -v '  ocbm/ocbm-stage$' "$T/update/tmp/ocbm/MANIFEST" > "$T/m" && echo "$h  ocbm/ocbm-stage" >> "$T/m" && mv "$T/m" "$T/update/tmp/ocbm/MANIFEST"
    i=0
    for id in $2; do
        i=$((i + 1)); mkdir -p "$T/sdio/mmc0:0001:$i"
        echo "${id%:*}" > "$T/sdio/mmc0:0001:$i/vendor"; echo "${id#*:}" > "$T/sdio/mmc0:0001:$i/device"
    done
    echo "/dev/sda1 $T/UPAN vfat rw,relatime 0 0" > "$T/mounts"
    printf '#!/bin/sh\necho "$0 $*" >> %s/calls\n' "$T" > "$T/bin/reboot"; cp "$T/bin/reboot" "$T/bin/busybox"
    printf '#!/bin/sh\nexit 0\n' > "$T/bin/sleep"
    chmod 755 "$T/bin/"*
    for f in once.sh finish.sh; do
        sed -e "s|/tmp/update|$T/update|g" -e "s|/mnt/UPAN|$T/UPAN|g" -e "s|/proc/mounts|$T/mounts|g" \
            -e "s|/sys/bus/sdio/devices|$T/sdio|g" -e "s|/proc/sys/vm/drop_caches|$T/drop_caches|g" \
            -e "s|/dev/console|$T/console|g" -e "s|/tmp/ocbm-upgrade.ok|$T/ok|g" "$T/update/tmp/$f" > "$T/$f"
    done
    [ $# -ge 7 ] && eval "$7"
    (cd "$T" && PATH="$T/bin:$PATH" $SHELL_UNDER_TEST "$T/once.sh" > /dev/null 2>&1)
    RC=$?
    FRC=-
    if [ "$RC" = 0 ]; then
        (cd "$T" && PATH="$T/bin:$PATH" $SHELL_UNDER_TEST "$T/finish.sh" > /dev/null 2>&1)
        FRC=$?
    fi
}
done_run() { rm -rf "$T"; }

echo "sim_once.sh under: $SHELL_UNDER_TEST"
RSHA=$(cut -d' ' -f1 < "$SRC/ocbm/ccpa-baseline/rootfs.img.sha256")

run ok "0x02df:0x9159 0x02df:0x9159" 0 0 0 0
t "success: once.sh exit 0, finish.sh exit 0" '[ "$RC" = 0 ] && [ "$FRC" = 0 ]'
t "success: calls in order self-test, check-stock, dry-run, install" '[ "$(cut -d" " -f1 "$T/calls" | tr "\n" " ")" = "--self-test --check-stock --dry-run --stick bundle-present-at-install $T/bin/reboot $T/bin/busybox " ]'
t "success: iw416 DTB and its sha256 passed to ocbm-stage" 'grep -q "dtb/iw416.dtb --expect-sha256 $(grep " iw416$" "$SRC/ocbm/kernel.sha256" | cut -d" " -f1)" "$T/calls"'
t "success: stick holds ccpa-baseline/rootfs.img with the payload sha256" '[ "$(sha256sum "$T/UPAN/ccpa-baseline/rootfs.img" | cut -d" " -f1)" = "$RSHA" ] && [ "$(cut -d" " -f1 "$T/UPAN/ccpa-baseline/rootfs.img.sha256")" = "$RSHA" ]'
t "success: payload removed from /tmp/update/tmp, finish.sh kept" '[ ! -e "$T/update/tmp/ocbm" ] && [ -e "$T/update/tmp/finish.sh" ]'
t "success: log says stage 1 done; finish.sh set status 2 and rebooted" 'grep -q "stage 1 done" "$T/UPAN/ocbm-upgrade.log" && [ "$(cat "$T/update_status")" = 2 ] && grep -q "/bin/reboot" "$T/calls"'
done_run

run already "0x024c:0xc822" 0 0 3 3
t "already staged (3): success path, rtl8822cs selected" '[ "$RC" = 0 ] && grep -q "dtb/rtl8822cs.dtb" "$T/calls"'
done_run

run refused "0x02df:0x9159" 0 0 0 4
t "install refused (4): once.sh exit 1, no ok mark, no reboot" '[ "$RC" = 1 ] && [ ! -e "$T/ok" ] && ! grep -q reboot "$T/calls" && grep -q "refused (exit 4)" "$T/UPAN/ocbm-upgrade.log"'
done_run

run restored "0x02df:0x9159" 0 0 0 1
t "install failed + restored (1): once.sh exit 1, log says RESTORED" '[ "$RC" = 1 ] && grep -q RESTORED "$T/UPAN/ocbm-upgrade.log"'
done_run

run critical "0x02df:0x9159" 0 0 0 5
t "install failed, restore failed (5): exit 1, status 3, CRITICAL logged" '[ "$RC" = 1 ] && [ "$(cat "$T/update_status")" = 3 ] && grep -q CRITICAL "$T/UPAN/ocbm-upgrade.log"'
done_run

run notstock "0x02df:0x9159" 0 4 0 0
t "check-stock refused: exit 1, no dry-run/install, no bundle on the stick" '[ "$RC" = 1 ] && [ "$(wc -l < "$T/calls" | tr -d " ")" = 2 ] && [ ! -e "$T/UPAN/ccpa-baseline" ]'
done_run

run selftest "0x02df:0x9159" 1 0 0 0
t "self-test failure: exit 1 after one call" '[ "$RC" = 1 ] && [ "$(wc -l < "$T/calls" | tr -d " ")" = 1 ]'
done_run

run unknown "0x02d0:0x4354" 0 0 0 0
t "unknown SDIO id (bcm): refused before dry-run" '[ "$RC" = 1 ] && ! grep -q -- "--dry-run" "$T/calls" && grep -q "not one the baseline supports" "$T/UPAN/ocbm-upgrade.log"'
done_run

run two "0x02df:0x9159 0x024c:0xc822" 0 0 0 0
t "two different SDIO ids: refused" '[ "$RC" = 1 ] && ! grep -q -- "--dry-run" "$T/calls"'
done_run

run none "" 0 0 0 0
t "no SDIO function: refused" '[ "$RC" = 1 ] && ! grep -q -- "--dry-run" "$T/calls"'
done_run

run tampered "0x02df:0x9159" 0 0 0 0 'printf x >> "$T/update/tmp/ocbm/zImage"'
t "payload file changed after MANIFEST: refused before any ocbm-stage call" '[ "$RC" = 1 ] && [ ! -e "$T/calls" ]'
done_run

run nostick "0x02df:0x9159" 0 0 0 0 ': > "$T/mounts"'
t "stick not mounted: exit 1, nothing run" '[ "$RC" = 1 ] && [ ! -e "$T/calls" ]'
done_run

run kpart "0x02df:0x9159" 0 0 0 0 'mkdir -p "$T/UPAN/ccpa-baseline" && echo x > "$T/UPAN/ccpa-baseline/kernel-part.img"'
t "an existing ccpa-baseline/kernel-part.img is moved aside" '[ "$RC" = 0 ] && [ ! -e "$T/UPAN/ccpa-baseline/kernel-part.img" ] && [ -e "$T/UPAN/ccpa-baseline/kernel-part.img.moved-by-ocbm-upgrade" ]'
done_run

run reuse "0x02df:0x9159" 0 0 0 0 'mkdir -p "$T/UPAN/ccpa-baseline" && cp "$SRC/ocbm/ccpa-baseline/rootfs.img" "$T/UPAN/ccpa-baseline/"'
t "bundle already on the stick: kept, success" '[ "$RC" = 0 ] && grep -q "verified: ccpa-baseline/rootfs.img" "$T/UPAN/ocbm-upgrade.log"'
done_run

run stalebundle "0x02df:0x9159" 0 0 0 0 'mkdir -p "$T/UPAN/ccpa-baseline" && echo stale > "$T/UPAN/ccpa-baseline/rootfs.img"'
t "stale rootfs.img on the stick is replaced" '[ "$RC" = 0 ] && [ "$(sha256sum "$T/UPAN/ccpa-baseline/rootfs.img" | cut -d" " -f1)" = "$RSHA" ]'
done_run

run finishonly "0x02df:0x9159" 0 0 0 4
(cd "$T" && PATH="$T/bin:$PATH" $SHELL_UNDER_TEST "$T/finish.sh" > /dev/null 2>&1)
FR=$?
t "finish.sh without the ok mark: no reboot" '[ "$FR" = 0 ] && ! grep -q reboot "$T/calls"'
done_run

echo "sim_once.sh: $([ $fails = 0 ] && echo PASS || echo "FAIL ($fails)")"
[ $fails = 0 ]
