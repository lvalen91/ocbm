> **Not a description of the live box.** This file describes the 2026-07-08 stock archive in this
> directory. On a live unit OCBM is the boot default (`/script/ncm_only` **or** `/script/ncm_wifi`
> selects NCM instead), and radio bring-up goes through the chipset-neutral seam
> `radio_detect.sh` / `radio_hal.sh` / `radio_ap_up.sh`, not the IW416-only `wlan_on`/`bt_on` path. See
> `../README.md`, `../../../docs/wireless/01_BT_AND_RADIO.md` and `../../../tools/ocbm_install.sh`.

# CPC200-CCPA Starting Baseline
The clean owned base rootfs that OCBM is built on.

State: **BASELINE**.
- Stock projection stack (riddleBox) removed; CarlinkBt/latent-trigger scripts deleted.
- All remaining scripts owned, dead-code-free and syntax-clean (`sh -n` all pass, zero dead references,
  zero dangling refs).
- Early self-respawning UART console (`::sysinit` before rcS, 115200).
- Radios on-demand (IW416 wlan_on/bt_on, slim scripts); NCM always-on.
- No backup files in rootfs.

Device: A15W "carlink", NXP i.MX6UL, kernel 3.14.52, sw 2025.10.15.1127, iAP2 `serialNumber`
2025.02.25.1521626a (a firmware build string, not a device serial; CPC200-CCPA_resources
`documentation/01_Firmware_Architecture/version_comparison.md`).

## Files
- CPC200-CCPA_full_nor_16MB.bin : complete 16MB SPI NOR image (flash @ 0x000000), mtd0+mtd1+mtd2 — **kept local, not in this repo** (see below)
- mtd0.bin (uboot,  256K)  @ 0x000000
- mtd1.bin (kernel, 3328K) @ 0x040000
- mtd2.bin (rootfs, 12800K)@ 0x380000 — **kept local, not in this repo**
- rootfs.tar.gz : live jffs2 rootfs contents (top-level dirs; excludes /proc /sys /dev /tmp) — **kept local, not in this repo**
- rootfs.files.txt : the file list of rootfs.tar.gz (`tar tzf | sed 's|^\./||' | grep -v '/$' | sort`), names only; lets `tools/ncm_base_install.sh` baselinediff work without the tarball
- manifest.txt  : device state at backup time (process list, /script, /usr/sbin, gadget/radios)
- SHA256SUMS

**The three local-only files embed device credentials** (dropbear private host keys, root password
hash, Wi-Fi configs) and are not in the repo. Earlier commits still contain them, the publication
mirror still carries them (`tools/sync_mirror.sh` protects them there), and the same bytes were
published as CPC200-CCPA_resources `flash_dumps/CCPA_stripped/` (since removed). Byte-identical local copies, same sha256 (also listed in `SHA256SUMS`):

| File | sha256 | Local copy |
|---|---|---|
| `CPC200-CCPA_full_nor_16MB.bin` | `edd024536c6f71d8038aa1c9be7fe6379610ba9486636e655fe058300c9fc761` | the maintainer's CCPA backup archive |
| `mtd2.bin` | `4250029cdf1edac27e47e101fd06aacec7ff2b5b2658ccb78a50cdd9ea1e32ea` | same archive |
| `rootfs.tar.gz` | `32b48dc174e0b1cbaa2bf5680a99271afc8a75f502cf738e7d5407d2b7ea7800` | same archive |

The original 07-08 backup (`20260708_042628_vanilla_state`) is in the same archive.
A restore uses the local copies; only `mtd0.bin`/`mtd1.bin` are in this folder.

## Notes
- mtd0 (uboot) and mtd1 (kernel) are **bit-identical** to prior backups, verified by sha256. This pass
  touched neither the HAB-signed U-Boot nor the stock kernel. The kernel can be replaced through
  U-Boot's staging path (`../../../baseline/README.md`).
- mtd2 (rootfs) is the vanilla owned base (this pass's endpoint).
- Changes from stock:
  - Removed check_mfg_mode/check_log_size/init_bluetooth_wifi/close_bluetooth_wifi/start_iap2_ncm
    from `/script`. The inert `/etc/riddle.conf` is still in `rootfs.tar.gz`; nothing reads it with
    the riddleBox stack gone.
  - Slimmed attach_bluetooth (IW416-only) and start_bluetooth_wifi (AP-only, wlan0-DHCP bug fixed).
  - Rewrote start_main_service (242 -> 72 lines, 50 of them non-comment; all projection/vendor
    launches removed).
  - Added early_console.sh (Lever 1).
  - Ownership headers + dead-line removal across the retained scripts.

## SPI programmer restore (Macronix, runtime-detected `mx25l12805d`, JEDEC c22018, 16 MiB SOP8)
**These dumps are from one unit. Restore another unit only from its own backup.** The first three
64 KiB kernel blocks are DCP-encrypted per chip, so this `mtd1.bin` or full image on another unit is
expected to leave it with no bootable kernel (inferred, not tested). The full image also carries this
unit's credentials. A programmer restore is untested.

- Full image: write CPC200-CCPA_full_nor_16MB.bin to chip offset 0x000000 (full-chip erase+program+verify).
- Per region: mtd0->0x0, mtd1->0x40000, mtd2->0x380000.

Both use the local copies above (`CPC200-CCPA_full_nor_16MB.bin`, `mtd2.bin`).
