# CCPA stock -> OCBM baseline upgrade (one-file USB stick)

Converts a CPC200-CCPA on **stock** Carlinkit firmware (kernel 3.14.52, vendor HAB U-Boot, vendor MTD map) to the
OCBM baseline (mainline kernel with recovery initramfs, baseline rootfs, OCBM overlay = the complete OCBM set).
The user gets `A15W_Update.img`, copies it to the root of a FAT32 stick and plugs the stick into the unit.
The HAB-signed U-Boot is never written. Flash writes: the kernel partition (mtd1) and the 64 KiB env block
(mtd0 + 0x30000), both by `ocbm-stage` in stage 1; the rootfs MTD by the baseline recovery in stage 2.

## Files

| Path | What |
|---|---|
| `ocbm-stage/` | on-unit tool (Rust, static armv7 musl, own workspace). Port of `baseline/arm-imx6ul/tools/stage_kernel.py` (`plan`, `kernel_partition`, `layout`, `read_env`) + unit identification, backup, block writer, rollback |
| `img/tmp/once.sh`, `img/tmp/finish.sh` | run by the stock updater |
| `radio-map` | SDIO `vendor device` -> radio DTB (from `baseline/README.md` §2.5) |
| `tools/upgrade_checks.py` | host: rootfs + overlay composition, overlay/complete-set checks, zImage/DTB split |
| `build.sh` | builds `ocbm-stage` the way `./build.sh` builds box binaries (nightly, `-Z build-std`, cargo-zigbuild) |
| `test/host_test.sh` | all host tests (no device) |
| `../../../tools/ocbm_upgrade_img.sh` | builds / `--verify`s `A15W_Update.img` |

Build: `boards/ccpa-imx6ul/upgrade/build.sh`, then
`tools/ocbm_upgrade_img.sh --rootfs rootfs.img --overlay ocbm-overlay-<stamp>.img --zimg-dir <dir with the four ccpa-baseline-<radio>.zimg>`.
Output: `$OCBM_CACHE/ocbm-upgrade/<stamp>/stick/A15W_Update.img`. The builder refuses an overlay that is not the complete
set (every `ocbm-set` line, `bin/ocbmd-launch`, `etc/rc.ocbm`, matching `etc/MANIFEST`) or that carries an AuthV3 signer.

## .img contents (tar members, all under `tmp/`)

`once.sh finish.sh ocbm/{ocbm-stage, zImage, dtb/<radio>.dtb (none iw416 rtl8822cs rtl8822bs), kernel.sha256,
radio-map, ccpa-baseline/rootfs.img(.sha256), version, MANIFEST}`. `rootfs.img` = squashfs, 0xFF up to
`OVERLAY_OFFSET` (0x800000), the overlay image, 0xFF to a 4 KiB multiple (<= 0xc60000). All radio images must share
one zImage; `kernel.sha256` holds the sha256 of zImage + each DTB (= the `.zimg`). No `upg`, no `AutoBox.img`,
nothing outside `tmp/`: the stock copy step (`quickly_update.sh` / `cp -r /tmp/update/* /`) writes only into `/tmp`.

## Stick layout

| When | Contents |
|---|---|
| user prepares | `A15W_Update.img` (FAT32, MBR, first partition or unpartitioned) |
| after stage 1 | + `ocbm-upgrade.log`, `ocbm-backup/<uuid>/{mtd0.bin, mtd1.bin, mtd2.bin, unit_info.txt, SHA256SUMS}`, `ccpa-baseline/{rootfs.img, rootfs.img.sha256}` (an existing `ccpa-baseline/kernel-part.img*` is renamed `*.moved-by-ocbm-upgrade`) |

`<uuid>` is the unit's UpgKey text (`%08x` x4 of OCOTP CFG0 CFG1 MAC0 MAC1). `unit_info.txt` holds the four words,
`mtd2.bin` the stock rootfs including its credentials and Wi-Fi settings: the stick is private to that unit's owner.

## Flow

Stock side (`/etc/mdev/udisk_insert.sh` mounts the stick at `/mnt/UPAN` and runs `/script/update_box.sh`, which copies
the .img to `/tmp`, decrypts it with `ARMimg_maker`, extracts it to `/tmp/update` and runs `tmp/once.sh`;
`once.sh` exit != 0 -> status 3, nothing copied; exit 0 -> copy step, then `tmp/finish.sh`):

1. `once.sh`: stick must be a mounted rw vfat at `/mnt/UPAN`; every payload file against `MANIFEST`.
2. `ocbm-stage --self-test` (AES/CBC/SHA-256/CRC/inflate vectors, env/layout/plan cases).
3. `ocbm-stage --check-stock`: kernel 3.14.x; DT compatible `fsl,imx6ul`/`fsl,imx6ull`; `/proc/mtd` exactly the vendor
   map; `/proc/cmdline` has `mtdparts=21e0000.qspi:256k(uboot),3328K(kernel),12800K(rootfs)`; MEMGETINFO of mtd0-2
   (NOR, sizes, 64 KiB erase, writeable); `/sys/fsl_otp/HW_OCOTP_{CFG0,CFG1,MAC0,MAC1}`; mtd0 read twice equal; the
   update env (mtd0 + 0x20000) decrypts with this UpgKey, gunzips, both CRCs; `layout()` from `norboot`/`heweiencrypt`.
4. Radio selection (isolated in `once.sh` `select_radio`): exactly one distinct SDIO `vendor device` under
   `/sys/bus/sdio/devices/*/`, looked up in `radio-map`. None, several, or unlisted (e.g. Broadcom, SD8987): refused.
5. `ocbm-stage --dry-run`: all of the install checks below without backup or writes.
6. `ccpa-baseline/rootfs.img` + `.sha256` copied to the stick, `sync`, page cache dropped, sha256 re-read from the stick.
7. `ocbm-stage` install:
   - image = zImage + DTB, sha256 = `kernel.sha256` entry; complete appended DTB ending at the image end; size <= the
     unit's `kernel_len`.
   - stick: rw vfat in `/proc/mounts`, free space (17 MiB unless a backup exists), probe write/read.
   - plan = `stage_kernel.py` plan; self-checks: staged blocks decrypt to the image head, head kept, body equal, plan is
     a fixed point.
   - exit 3, nothing written: partition already converted (all but the first 192 KiB equal), or already staged with the
     env block erased. Env erased while the partition differs: refused.
   - backup: each of mtd0, mtd1, mtd2 streamed to the stick and read twice (equal sha256, up to 3 attempts), `fsync`,
     `SHA256SUMS`, then every file re-read from the stick after dropping the page cache. An existing complete backup of
     the same unit is verified (files vs `SHA256SUMS`, mtd0/mtd1 vs flash now) and kept; a damaged one is refused.
   - writes (only blocks whose 64 KiB differ; each: MEMERASE, read back 0xFF, pwrite, read back equal, one retry):
     **phase A** blocks reaching past `kernel_len` (staging), with the stock bytes below `kernel_len` kept, so the
     stock kernel still boots; verify `[0, kernel_len)` unchanged. **Phase B** kernel body blocks (from here the unit
     does not boot until the env erase); whole partition read back, sha256 = plan. **Env**: MEMERASE mtd0 0x30000
     (1 block, up to 3 attempts), read back all 0xFF, mtd0 outside the env block unchanged, partition re-read = plan.
8. `finish.sh` (only if `once.sh` completed): status 2, `sync`, `reboot` with the stick still plugged in.

Next boot: U-Boot finds no valid env, runs `heweiencrypt` (staged head -> DCP head, env rewritten), boots the baseline
kernel. The rootfs MTD holds no baseline squashfs, so the recovery runs; its `usb-update` mounts the stick at
`/mnt/usb`, `flash-rootfs --if-changed ccpa-baseline/rootfs.img` (squashfs + overlay, one image), reboots into the
baseline rootfs, which loads the overlay. Stick removed before that boot: plug it in and power-cycle (one-shot scan).

## Failure behaviour

| `ocbm-stage` exit | Meaning | Flash | `once.sh` |
|---|---|---|---|
| 0 | staged | mtd1 + env block written, verified | success |
| 3 | already staged / installed | nothing | success |
| 4 | refused | nothing | exit 1 |
| 1 | a write or verify failed; the touched blocks were rewritten from the pre-write copy and the whole partition verified equal to stock | stock again (env untouched, or erased: a restored partition carries its own staged head, U-Boot re-converts it) | exit 1 |
| 5 | failed and the restore failed | not bootable | exit 1, `CRITICAL` in the log |

`once.sh` exit 1: the stock updater writes `3` to `/tmp/update_status` and copies nothing; the unit keeps running
stock; reason in `ocbm-upgrade.log` on the stick. All flash writes come after every check, the backup and the bundle copy.

Unrecoverable window: phase B start until the env erase completes (body blocks + full read-back + env erase). A power
loss there leaves the old DCP head on the new body: no kernel, no USB. Recovery then needs an SPI-NOR programmer:
write the stick's `ocbm-backup/<uuid>/mtd0.bin` at 0x0, `mtd1.bin` at 0x40000, `mtd2.bin` at 0x380000 (that unit's own
backup only; the kernel head is per-chip). A programmer restore has not been run.

## Tests (host, `test/host_test.sh`)

`sh -n`/`dash -n`/`bash --posix -n`, shellcheck when installed; `cargo test` (14: NOR model with fault injection,
rollback, env-erase failure, refusals, backups, idempotence); `ocbm-stage --self-test`; `stage_kernel.py --self-test`;
`test/crosscheck.py` (byte-identical plans vs `stage_kernel.py` on zlib-compressed synthetic envs, 0x302fd8 and
0x303080 layouts, split zImage/DTB, optional real `.zimg` via `OCBM_REAL_ZIMG`, refusal parity); armv7 build (+ qemu-arm
self-test when present); builder round trip + `--verify` + independent openssl decrypt + composite checks + refusals;
`test/sim_once.sh` (once.sh/finish.sh with rewritten paths and a stub `ocbm-stage`, 21 checks) under dash, bash --posix,
busybox sh.

## Verified vs UNVERIFIED

| Item | Status |
|---|---|
| Updater path (`udisk_insert.sh` -> `update_box.sh` -> `once.sh`, `/mnt/UPAN`, `/tmp/update`, exit != 0 stops the copy, `finish.sh $result`, status 1/2/3) | `update_box.sh`, `quickly_update.sh`, `udisk_insert.sh` byte-identical in the 2025.02.25.1521 and 2025.10.15.1127 images; that the running rootfs uses these copies, and older stock versions: UNVERIFIED; never run with this .img |
| Stick mount: only `/mnt/UPAN`, vfat; `update_box.sh` triggered at boot with the stick already in (mdev coldplug) | UNVERIFIED |
| LED: `/tmp/update_status` -> colorLightDaemon `Upgrading`/`UpdateSuccess`/`Fault` | UNVERIFIED (no documented link) |
| Stock busybox applets used by `once.sh` (`sha256sum cut awk df wc mv cp grep date sync uname`) | present in `boards/ccpa-imx6ul/stock/rootfs.files.txt` (a modified rootfs, not genuine stock); UNVERIFIED on genuine stock; `once.sh` tested under busybox 1.37 ash only |
| `/proc/mtd` text, erasesize 0x10000, MTD flags 0xc00, cmdline `mtdparts` | from documentation + `dmesg_boot.txt`; exact `/proc/mtd` text UNVERIFIED |
| `/sys/fsl_otp/HW_OCOTP_{CFG0,CFG1,MAC0,MAC1}` names | names in the stock kernel's strings; output format (`0x%x`) UNVERIFIED (parser takes 1-8 hex digits) |
| `/proc/device-tree/compatible` on 3.14 | UNVERIFIED (fallback `/sys/firmware/devicetree/base/compatible`) |
| MEMGETINFO/MEMERASE + pwrite on 3.14 mtdchar | ioctl numbers checked at compile time; UNVERIFIED on the unit (no MTD in the test VM) |
| Staging plan = `stage_kernel.py` | VERIFIED on host (cross-check); `stage_kernel.py` staging VERIFIED on hardware from the baseline recovery (baseline/README.md §1), not from stock userspace |
| Phase A keeps the stock kernel bootable | INFERRED from `norboot` reading exactly `kernel_len` bytes |
| Rollback to stock after an env erase (U-Boot re-converts the restored partition's own staging) | INFERRED (stock round trip with unchanged kernel VERIFIED in kernel_encryption.md) |
| Unrecoverable-window duration | UNMEASURED |
| RAM: 9 MB .img + 9 MB tar.gz, then ~13.6 MB unpacked in `/tmp` tmpfs | UNVERIFIED on the unit |
| Stage 2 (recovery `usb-update` flashes the composite rootfs, overlay loads) | the helpers are VERIFIED on the IW416 unit separately; the composite-from-stick path UNVERIFIED |
| Radio selection by SDIO id | from `baseline/README.md` §2.5 and stock `once.sh`'s `sdioCardID` use; UNVERIFIED on RTL8822BS/CS units from stock |
