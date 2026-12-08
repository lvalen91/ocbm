#!/bin/sh
# Host tests of the stock -> OCBM upgrade (no device): syntax/shellcheck, ocbm-stage unit tests and
# --self-test (host build; the armv7 build under qemu-arm when present), the cross-check against
# baseline/arm-imx6ul/tools/stage_kernel.py, a builder round trip (tools/ocbm_upgrade_img.sh) with synthetic
# inputs and its refusals, and the once.sh/finish.sh simulation under every available POSIX shell.
#   boards/ccpa-imx6ul/upgrade/test/host_test.sh
# Optional: OCBM_REAL_ZIMG=<ccpa-baseline-<radio>.zimg> adds a cross-check case on a real image.
# Outputs only under $OCBM_CACHE (default ${TMPDIR:-/tmp}/ocbm-cache).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
UP=$(cd "$HERE/.." && pwd)
REPO=$(cd "$UP/../../.." && pwd)
export PATH="$HOME/.cargo/bin:$PATH"
: "${OCBM_CACHE:=${TMPDIR:-/tmp}/ocbm-cache}"
export OCBM_CACHE
HOST_TARGET="$OCBM_CACHE/cargo-ocbm-stage-host"
W=$(mktemp -d "$OCBM_CACHE/ocbm-upgrade-test.XXXXXX" 2> /dev/null || { mkdir -p "$OCBM_CACHE" && mktemp -d "$OCBM_CACHE/ocbm-upgrade-test.XXXXXX"; })
trap 'rm -rf "$W"' EXIT
fails=0
step() { echo "=== $1"; }
res() { if [ "$1" = 0 ]; then echo "--- ok: $2"; else echo "--- FAIL: $2"; fails=$((fails + 1)); fi; }

step "syntax"
rc=0
for f in "$UP/img/tmp/once.sh" "$UP/img/tmp/finish.sh" "$UP/build.sh" "$HERE/sim_once.sh" "$HERE/host_test.sh"; do
    for sh in "sh -n" "dash -n" "bash --posix -n"; do
        command -v "${sh%% *}" > /dev/null || continue
        $sh "$f" || { echo "$sh $f failed"; rc=1; }
    done
done
bash -n "$REPO/tools/ocbm_upgrade_img.sh" || rc=1
res $rc "sh -n / dash -n / bash -n"
if command -v shellcheck > /dev/null; then
    shellcheck -s sh "$UP/img/tmp/once.sh" "$UP/img/tmp/finish.sh" "$UP/build.sh" "$HERE/sim_once.sh" "$HERE/host_test.sh" \
        && shellcheck -s bash "$REPO/tools/ocbm_upgrade_img.sh"
    res $? "shellcheck"
else
    echo "--- skipped: shellcheck not installed"
fi

step "ocbm-stage unit tests (host)"
(cd "$UP/ocbm-stage" && CARGO_TARGET_DIR="$HOST_TARGET" cargo test --offline --locked -q 2>&1 | tail -4)
res $? "cargo test"
(cd "$UP/ocbm-stage" && CARGO_TARGET_DIR="$HOST_TARGET" cargo build --offline --locked -q)
HOSTBIN="$HOST_TARGET/debug/ocbm-stage"
"$HOSTBIN" --self-test > "$W/selftest.txt"
res $? "ocbm-stage --self-test (host): $(tail -1 "$W/selftest.txt")"
python3 -I "$REPO/baseline/arm-imx6ul/tools/stage_kernel.py" --self-test > "$W/sk.txt"
res $? "stage_kernel.py --self-test: $(tail -1 "$W/sk.txt")"

step "cross-check ocbm-stage plan vs stage_kernel.py"
python3 -I "$HERE/crosscheck.py" "$HOSTBIN" ${OCBM_REAL_ZIMG:+--real-zimg "$OCBM_REAL_ZIMG"}
res $? "crosscheck"

step "armv7 build (boards/ccpa-imx6ul/upgrade/build.sh)"
sh "$UP/build.sh" > "$W/build.txt" 2>&1
res $? "$(tail -1 "$W/build.txt")"
ARMBIN="${CARGO_TARGET_DIR:-$OCBM_CACHE/cargo-ocbm-stage}/armv7-unknown-linux-musleabihf/release/ocbm-stage"
if command -v qemu-arm > /dev/null; then
    qemu-arm "$ARMBIN" --self-test > "$W/st-arm.txt"
    res $? "armv7 --self-test under qemu-arm: $(tail -1 "$W/st-arm.txt")"
else
    echo "--- skipped: qemu-arm not installed (armv7 --self-test)"
fi

step "builder round trip (synthetic inputs)"
python3 -I "$HERE/make_synthetic.py" "$W/in"
B="$REPO/tools/ocbm_upgrade_img.sh"
"$B" --rootfs "$W/in/rootfs.img" --overlay "$W/in/overlay.img" --zimg-dir "$W/in/zimg" --stage "$ARMBIN" --out "$W/out" > "$W/b.txt" 2>&1
res $? "build: $(tail -1 "$W/b.txt")"
"$B" --verify "$W/out/stick/A15W_Update.img" > "$W/v.txt" 2>&1
res $? "--verify: $(tail -1 "$W/v.txt")"
# independent decrypt (stock format: AES-128-CBC key = IV = AutoPlay9uPT4n17, len%16 tail in the clear)
K=4175746f506c617939755054346e3137
I="$W/out/stick/A15W_Update.img"
SZ=$(wc -c < "$I" | tr -d ' ')
head -c $((SZ - SZ % 16)) "$I" | openssl enc -d -aes-128-cbc -nopad -K $K -iv $K > "$W/u.tgz"
[ $((SZ % 16)) -eq 0 ] || tail -c $((SZ % 16)) "$I" >> "$W/u.tgz"
gzip -t "$W/u.tgz" && ! tar -tzf "$W/u.tgz" | grep -q -v -E '^\./tmp(/|$)'
res $? "openssl decrypt -> gzip; every tar member under ./tmp/"
mkdir "$W/x" && tar -xzf "$W/u.tgz" -C "$W/x"
python3 -I "$UP/tools/upgrade_checks.py" composite "$W/x/tmp/ocbm/ccpa-baseline/rootfs.img" "$W/x/tmp/ocbm/ccpa-baseline/rootfs.img.sha256"
res $? "composed rootfs.img: flash-rootfs checks (hsqs, %4096, sha256) + overlay valid at +OVERLAY_OFFSET"
n=0
for neg in "overlay-partial:--rootfs $W/in/rootfs.img --overlay $W/in/overlay-partial.img --zimg-dir $W/in/zimg" \
           "rootfs over OVERLAY_OFFSET:--rootfs $W/in/rootfs-big.img --overlay $W/in/overlay.img --zimg-dir $W/in/zimg" \
           "radio images with different zImages:--rootfs $W/in/rootfs.img --overlay $W/in/overlay.img --zimg-dir $W/in/zimg-mixed" \
           "output inside the tree:--rootfs $W/in/rootfs.img --overlay $W/in/overlay.img --zimg-dir $W/in/zimg --out $REPO/scratchpad/ocbm-upgrade-test-must-not-exist"; do
    n=$((n + 1))
    out="--out $W/neg$n"
    case $neg in *--out*) out= ;; esac
    # shellcheck disable=SC2086 # word-split argument lists on purpose (paths without blanks)
    if "$B" ${neg#*:} --stage "$ARMBIN" $out > "$W/n.txt" 2>&1; then res 1 "builder refuses: ${neg%%:*}"; else res 0 "builder refuses: ${neg%%:*} ($(tail -1 "$W/n.txt"))"; fi
done
rc=0; [ ! -e "$REPO/scratchpad/ocbm-upgrade-test-must-not-exist" ] || rc=1
res $rc "nothing written inside the tree"

step "once.sh / finish.sh simulation"
for sh in dash "bash --posix" "busybox sh"; do
    command -v "${sh%% *}" > /dev/null || { echo "--- skipped: $sh"; continue; }
    TMPDIR="$W" sh "$HERE/sim_once.sh" "$sh" "$W/x/tmp" > "$W/sim.txt" 2>&1
    rc=$?
    grep -E 'FAIL' "$W/sim.txt"
    res $rc "sim under $sh: $(tail -1 "$W/sim.txt")"
done

echo "host_test: $([ $fails = 0 ] && echo PASS || echo "FAIL ($fails)")"
[ $fails = 0 ]
