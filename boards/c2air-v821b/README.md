# C2Air (Allwinner V821B, riscv32)

> **Roles and boards:** see the roles table in [docs/ocbm/01_ROLES_AND_MFI_SOURCE.md](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#three-roles).

The Carlinkit **C2Air**, a second adapter unrelated to the CPC200-CCPA. It runs the CCPA baseline structure
(recovery initramfs in the kernel image, read-only squashfs rootfs, OCBM overlay, `customer` persist archive) and
the complete OCBM set. Board reference, flash map, kernel work and test record:
[docs/boards/05_C2AIR_BASELINE.md](../../docs/boards/05_C2AIR_BASELINE.md).

| Property | Value |
|---|---|
| SoC | Allwinner V821B, 1x rv32imafdc (ilp32d hard float), 64 MiB DDR2 |
| Flash | 16 MiB SPI NOR; CCPA MTD names and numbers (mtd0 uboot, mtd1 env, mtd2 kernel, mtd3 rootfs, mtd4 customer, mtd5 bootstate) |
| Kernel | Linux 7.2.15 on the unit; the shared pin (`baseline/common/versions.env`) is 7.3.10, built and QEMU-tested, not flashed. Stock U-Boot kept |
| Radio | AIC8800D80: Wi-Fi on SDIO, Bluetooth on UART1 (500000, H4) |
| MFi | coprocessor 3.0 on `/dev/i2c-1` @0x11 |
| USB | USB-C device port only; OCBM identity `1f3a:ace2` (host apps key on it) |
| Projection | wireless CarPlay and wireless Android Auto; no open USB port for a phone, so no wired projection |

> [!IMPORTANT]
> Nothing here is cross-flashable with the CCPA: different SoC, different instruction set.

## Contents

| Path | Content |
|---|---|
| `overlay/` | board glue packed into the OCBM overlay: links to the CCPA's `bin/ocbmd-launch`, `etc/rc.ocbm`, `etc/hostapd.conf`, `etc/udhcpd.conf` |
| `btattach/` | Rust crate `c2air-btattach` (HCI UART attach); not part of the image, which attaches with `baseline/riscv-v821b/src/bt-attach.c` |

The kernel, device tree, board scripts and `board.env` are in `baseline/riscv-v821b/`.

## Build

```sh
baseline/build.sh BOARD=riscv-v821b          # boot.img + squashfs rootfs (variant nousb); calls kernel/build.sh
tools/build_fdk_aac_riscv32.sh               # riscv32 libfdk-aac for carplayd
./build.sh --target riscv32                   # the complete OCBM set, riscv32gc-unknown-linux-musl
tools/ocbm_overlay.sh --target riscv32        # the OCBM overlay image
```

Kernel host: a Linux VM with riscv64-linux-gnu-gcc; userspace/rootfs: the vendor riscv32-linux-musl GCC 10.4.0
(`CROSS_COMPILE`). Details: `baseline/riscv-v821b/README.md`.

## Flash

Over NCM with ssh/scp (bench key `baseline/keys/ocbm-bench-dev.pub`, also in the recovery):

- kernel: recovery `flash-kernel <image|host:port> <sha256>`, or `flashcp` + read-back from the rootfs;
- rootfs: recovery `flash-rootfs <image|host:port> <sha256>`;
- OCBM overlay: `ocbm-overlay write <img> <sha256>`, reboot. Always the complete set (Rule #1).

No USB stick (no host port); UART fallback: `baseline/common/tools/uart_xmodem_send.py` into the recovery's `rx`.
FEL (`xfel`, software flag or the hidden button) is the last resort; procedure in
[docs/boards/05_C2AIR_BASELINE.md](../../docs/boards/05_C2AIR_BASELINE.md) 2.10.

## Host apps

ocbm-host, the macOS app and the Android app write OUT unpaced (kernel patch 0016 fixed the musb OUT packet loss);
`OCBM_C2AIR_PACE=1` restores pacing in ocbm-host and the macOS app.
