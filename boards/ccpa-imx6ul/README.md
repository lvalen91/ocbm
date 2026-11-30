# boards/ccpa-imx6ul — CCPA (NXP i.MX6UL class, ARMv7) board material

> **Classification:** CCPA board material. `rootfs/` and `overlay/` live here; `tools/` holds the
> CCPA-only `iap_role_switch.c` (built to `iap_role_switch.armv7`, the set's `iap_role_switch` part). Board-independent daemons: [`../../box/`](../../box/README.md). Stock
> `mtd0`/`mtd1` dumps, checksums and manifests: [`stock/`](stock/README.md). Roles: [docs/ocbm/01_ROLES_AND_MFI_SOURCE.md](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#three-roles).

The CCPA runs on the fixed vendor floor:

- **U-Boot:** HAB-signed, never written (env-block erase only).
- **Kernel:** stock 3.14.52, unmodified by this userspace and not part of the frozen floor. A mainline
  kernel can replace it through U-Boot's staging path (separate track: `../../baseline/`).

See [`../../docs/carplay/00_ARCHITECTURE.md`](../../docs/carplay/00_ARCHITECTURE.md).

## `rootfs/` — the box-side script overlay (source of truth for the OWNED files)

Mirrors on-box paths. **Deploying is not a blanket copy of this tree.** The installers copy named
files from it:

- `tools/ncm_base_install.sh bootpath`: the owned boot path.
- `tools/ocbm_install.sh place`: always installs the whole OCBM set (`baseline/common/shared/ocbm-set`,
  radio seam scripts included) plus the boot glue (`ocbm_boot.sh`, `run_ocbmd.sh`, `run_supervisor.sh`).

Six files below are **never** installed on any box: `wlan_on.sh`/`wlan_off.sh`, `bt_on.sh`/`bt_off.sh`,
`attach_bluetooth.sh` and `start_bluetooth_wifi.sh`. They carry the **IW416 baseline's** chipset-specific
bring-up; a CCPA ships only its own chip's drivers (at least six WLAN/BT parts exist, with no fallback
set). Each unit keeps its own vendor copies.

- **Placement:** the install lists govern what is placed; no installer pushes those six.
- **Deletion:** `is_radio()` in `ncm_base_install.sh` shields every radio file from the STRIP phase
  (`SKIP (WLAN/BT guard)`).
- **`etc/inittab`:** reference copy. Both installers *derive* the on-box inittab from the unit's
  existing one instead of overwriting it.

Read [`../../docs/wireless/01_BT_AND_RADIO.md`](../../docs/wireless/01_BT_AND_RADIO.md) and
`../../CLAUDE.md` before pushing any radio file by hand.

Owned, vanilla-stripped, dead-code-free scripts (audit 2026-07-08; radio seam added 2026-08-15). All
are `sh -n` clean with no dead references.

| File | Purpose |
|---|---|
| `etc/inittab` | boot table — **reference copy; the installers DERIVE the on-box file.** `::sysinit:/script/early_console.sh` (before rcS), `console::sysinit:/etc/init.d/rcS`, the two OCBM `::respawn` wrappers (`run_ocbmd.sh`, `run_supervisor.sh` — the task-#28 respawn protection, appended on-box by `ocbm_install.sh`), askfirst/restart/ctrlaltdel, `::shutdown:/script/after_shutdown.sh` |
| `etc/init.d/rcS` | boot: mount, dropbear/telnetd, mdev, sysctls, → `start_main_service` |
| `etc/mdev/usb_mount.sh` | the one mdev USB-storage hook (both sd rules, add + remove): vfat at `/mnt/UPAN`, idempotent, unmounts only its own device, `flock`-serialised. Replaced the stock `udisk_insert.sh`/`udisk_hotplug.sh` 2026-10-19; `ncm_base_install.sh bootpath` rewires `/etc/mdev.conf`, `strip` deletes the stock hooks |
| `script/early_console.sh` | **Lever 1** — earliest self-respawning 115200 UART root console |
| `script/custom_init.sh` | early CDC-NCM arm (primary NCM bring-up) |
| `script/start_main_service.sh` | minimal boot orchestrator (79 lines) — dispatches to `ocbm_boot.sh` when neither NCM flag is set |
| `script/start_ncm.sh` | ncm0 addr/mtu |
| `script/radio_detect.sh` | **chipset-neutral seam** — read-only detection of THIS unit's WLAN/BT platform → `/tmp/radio_caps` |
| `script/radio_hal.sh` | **chipset-neutral seam** — the radio verbs everything above calls: `probe`, `status`, `wifi_ap_on`, `wifi_ap_off`, `bt_on`, `bt_off`, `sco_on`. `session_supervisor.sh` uses the AP and BT on/off verbs, not the scripts below; `btd` calls `sco_on` after each controller bring-up (`bt_bringup::restore_sco_setup`) |
| `script/radio_ap_up.sh` | **chipset-neutral seam** — the owned SoftAP layer, deliberately NOT named `start_bluetooth_wifi.sh` (every unit already ships a *vendor* file at that path) |
| `script/wlan_on.sh` / `wlan_off.sh` | IW416-only WiFi AP up/down — **reference only, never installed**; reached only as `radio_hal.sh`'s `backend=owned` path on a unit that already has them |
| `script/bt_on.sh` / `bt_off.sh` | IW416-only BT up/down — **reference only, never installed** (same `backend=owned` path) |
| `script/attach_bluetooth.sh` | IW416-only BT HCI attach (slim) — **reference only, never installed** |
| `script/start_bluetooth_wifi.sh` | IW416-only AP bring-up (slim; wlan0-DHCP bug fixed) — **reference only, never installed**; `radio_hal.sh` refuses to fall back to this path. Still invoked by `custom_init.sh`'s `ncm_wifi` backstop |
| `script/ocbm_boot.sh` | OCBM appliance boot: pure-accessory gadget + `ocbmd` + session supervisor, plus the first-boot dead-man (`/script/ocbm_trial`) and the opt-in NCM failover watchdog (`/script/ocbm_failover`). Installed by `tools/ocbm_install.sh` |
| `script/run_ocbmd.sh` | inittab `::respawn` wrapper for `ocbmd` (+ a temporary deploy dead-man). **See the note under the table** |
| `script/init_gpio.sh` | BT-reset + quick-charge GPIO |
| `script/copy_to_tmp.sh` | stages gadget kernel modules (`ko.tar.gz`) to /tmp. Extracts EVERY member, so the Apple-gadget members are filtered out of the archive itself (2026-10-19; see `script/ko.tar.gz`) |
| `script/mount_usb.sh` | manual USB-stick mount + staging area |
| `script/after_shutdown.sh` | shutdown: sync + unmount |
| `script/sync_box_time.sh` | NTP time sync (US IP servers) |
| `script/uart_console.sh` | (superseded by `early_console.sh`; retained) |
| `script/ko.tar.gz` | gadget kernel modules — binary artifact, members `g_android_accessory.ko` + `storage_common.ko`. **Reference only, never installed:** the bundle is built against each unit's own kernel (vermagic). Filtering: see the `ko.tar.gz` note below the table |

> **`script/ko.tar.gz` filtering (owner decision 2026-10-19; this is an OCBM board):**
>
> - `tools/ncm_base_install.sh strip` FILTERS the unit's own `/script/ko.tar.gz` in place. It drops
>   HeWei's Apple-gadget members `g_iphone.ko`, `f_ptp.ko`, `f_ptp_appledev.ko`, `f_ptp_appledev2.ko`
>   (and their `/tmp` copies) and keeps every other member byte-identical (stock also carries
>   `cdc_ncm.ko` and the `snd-soc-*` codec modules).
> - It refuses, leaving the original untouched, unless the result lists cleanly and still carries both
>   members above. The original stays as `ko.tar.gz.pre` until `tidy`.
> - OCBM never used the dropped members: the phone-facing gadget is the built-in `g_android`
>   (`android0`, `iap2,ncm`) — docs/carplay/07_PHONE_SIDE.md.
> - `tools/audit_scripts.sh` flags any script still naming `g_iphone`/`f_ptp`. This overlay copy
>   contains none of the four.

Runtime triggers (not committed):

- `/script/ncm_only` **or** `/script/ncm_wifi` selects an NCM boot.
- With **neither** present, the box boots the OCBM appliance.
- Always test `[ -e /script/ncm_only ] || [ -e /script/ncm_wifi ]` — never `ncm_only` alone.
  `ncm_base_install.sh --wifi-backstop` leaves only `ncm_wifi`; `box/mfid/src/main.rs` (`NCM_FLAGS`)
  and `tools/run_mfid.sh` both flag this trap.

> **`script/run_ocbmd.sh` divergence (noted 2026-08-16):** `tools/ocbm_install.sh` installs
> `tools/run_ocbmd.sh`, **not** this overlay copy. The two have diverged: the overlay copy gained a
> deploy dead-man on 2026-08-15 that no installer ships. `ocbm_boot.sh` is the reverse case: the
> overlay copy is the one installed; there is no `tools/` duplicate.

## Requirements

- A genuine **Carlinkit CPC200-CCPA** adapter (runtime-detected SoC i.MX6ULZ (`soc_id`) and i.MX6UL (kernel log), MemTotal 124,552–124,600 kB, jffs2 rootfs, on-board MFi 2.0C
  coprocessor).
- The C2Air is a separate box (MFi 3.x). Its OCBM install paths refuse until a complete OCBM set exists
  for its new baseline (Rule #1) — see `boards/c2air-v821b/`.
- OCBM is MFi-version agnostic by intent; see the MFi-version note in
  [`docs/carplay/00_ARCHITECTURE.md`](../../docs/carplay/00_ARCHITECTURE.md).

## Getting started

| Step | Where |
|---|---|
| Commission a fresh adapter | `tools/ncm_base_install.sh`, then `tools/ocbm_install.sh` — its `manifest()` is the authoritative file set |
| Recover a wedged or bricked box | [`docs/ops/01_RECOVERY.md`](../../docs/ops/01_RECOVERY.md) |

## The one hard constraint (the vendor floor)

- **U-Boot is fixed platform firmware.** The i.MX6UL boot ROM enforces HAB signature verification on
  U-Boot, so it is never written here (env-block erase only).
- **The kernel is not signature-checked.** Only its first 192 KB are per-chip DCP-encrypted, and the
  vendor U-Boot's own staging path can replace it (`baseline/`).
- **The OCBM userspace targets the stock 3.14.52 kernel**, the default on production units. All CCPA
  behavior is userspace, and all userspace in this project is open.
- **Stock-kernel constraint:** no configfs/gadgetfs/functionfs, so development uses the kernel's
  existing USB-gadget functions (`f_accessory` bulk + `f_ncm`).

Architecture and transport: [`docs/carplay/00_ARCHITECTURE.md`](../../docs/carplay/00_ARCHITECTURE.md).

## Reproducibility bar

Install needs one of:

- **A root shell over USB-NCM.** The stock firmware leaves it open (telnet/SSH login with no password
  set, as shipped; no keys or certificates involved), so access is bounded by the local USB link, not
  a credential.
- **An SPI flash programmer**, for the offline recovery path.

The CCPA has no FEL, no U-Boot console and no other recovery. A firmware brick is permanent without a
programmer (untested here) or a recovery-initramfs kernel (`baseline/`). This bar is lower and less
invasive than any field alternative (no phone modification, no soldered chip). See
[`docs/ops/01_RECOVERY.md`](../../docs/ops/01_RECOVERY.md).
