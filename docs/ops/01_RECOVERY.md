# Recovery

> **STATUS:** CURRENT · single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs 04; the originals are in git history and in the 2026-08-31 backup. Correct this file in place; do not add a sibling.

How to recover a bricked or wedged box without touching the signed U-Boot.

- **Scope:** the CCPA (NXP i.MX6UL/ULL; three flash parts: uboot, kernel, rootfs).
- **CCPA limits:** no FEL and no U-Boot console. A firmware brick is permanent unless a SPI programmer is used
  (untested here) or a kernel-initramfs recovery boot is present (Tier 1b below).
- **C2Air (Allwinner V821) differs:** a button held at power-on enters FEL, and the whole SPI NOR is rewritable
  over USB, so risky C2Air work has a recovery path the CCPA lacks (boards/c2air-v821b/README.md).

## Recovery procedures

<!-- absorbed: ../ops/01_RECOVERY.md -->

### Recovery tiers (most robust first)

| Tier | Channel | Survives | Needs |
|---|---|---|---|
| 1 | **SPI programmer** (hardware) | any state (untested: no programmer restore has been run) | physical flash access |
| 1b | **Baseline recovery boot** (kernel + built-in initramfs, `baseline/`) | a bad rootfs; a failed write with power still on | the baseline kernel installed and bootable; NOT available on a stock-firmware unit |
| 2 | **UART console** (`ttymxc0`, TX1/RX1 pads) | dead userspace, wedged gadget, hung projection | kernel alive |
| 3 | **OCBM `CONSOLE` mode** (this project) | any failure *downstream of the mode branch* — MFi/WiFi/iAP2/receiver | OCBM daemon + accessory gadget alive |
| 4 | NCM telnet (no login) / NCM SSH (no password) / the same two over the Wi-Fi AP | least | gadget + netdev + DHCP + daemon, or hostapd + radio |

Each lower tier rescues cases the tiers above it cannot. OCBM `CONSOLE` survives more failures than NCM/Wi-Fi:
it does not use the network stack and runs on the primary transport. It does not replace UART (kernel level) or
the programmer (hardware): it shares fate with the gadget and the daemon.

### Baseline recovery boot (Tier 1b)

Source: `baseline/README.md` section 2.2 (Recovery, inside the kernel image) and section 5 (Install flow).
The mainline kernel carries a recovery initramfs.

- **Ways in:** the UART shell (respawned); on NCM 192.168.50.2, telnet :23 (unauthenticated) and SSH :22 (SSH,
  SCP, SFTP).
- **USB-stick flashing:** `usb-update` mounts the first suitable FAT/exFAT partition. If the stick has
  `ccpa-baseline/{rootfs.img,kernel-part.img}` plus `.sha256`, it runs the flash helpers.

  **WARNING: in the default build (`RECOVERY_USB=1`) this is automatic.** Every recovery boot starts `usb-update`
  in the background. With a bundle on the stick it writes the rootfs, then the kernel (skipped if the rootfs step
  failed), unattended, and reboots if it wrote anything. Power loss during a kernel write can need a SPI
  programmer. **Remove the stick unless you intend to install.** Installing from a stick is untested on hardware
  (`baseline/README.md` section 2.2).
- **Flash helpers:** `flash-rootfs` and `flash-kernel` refuse without a matching sha256. An interrupted rootfs
  write is repairable. `reboot-recovery` from the rootfs works (README section 7.5).
- **Limit:** recovery cannot repair an interrupted write of its own kernel. Power loss between the kernel write
  and the env erase leaves no bootable kernel; a SPI programmer is then needed (README section 2.2). U-Boot is
  never written; only its 64 KB env block is erased.
- **Hardware status:** proven on the IW416 unit since 2026-10-20; it runs revision 14 (Linux 7.3.10, the complete set from one commit) since 2026-12-22
  (README Status, which keeps each unit's current state, and sections 7.4, 7.5, 7.0c, 7.0h). An RTL8822CS unit booted the baseline on 2026-11-28
  (`docs/wireless/01_BT_AND_RADIO.md`).
- **Install flow from vendor firmware** (README section 5):
  1. The image is staged on the host with `stage_kernel.py`.
  2. The kernel partition is written by hand from a root shell.
  3. U-Boot converts the staged head at the next boot.
  4. The new kernel's recovery installs the rootfs with `flash-rootfs` (or boots straight to a baseline squashfs
     already there).

### OCBM `CONSOLE` mode

A host-selected state, not a background channel (see [`../ocbm/00_PROTOCOL.md`](../ocbm/00_PROTOCOL.md)
§ Modes). At connect the host sends `MODE_SELECT { CONSOLE }`; the box branches **before any
projection machinery** and wires the accessory pipe straight to a root PTY (`/bin/sh`, root; the
daemon already runs as root). The early branch keeps dependencies minimal, so the console survives more failures.

It covers the two target scenarios:
- **"NCM won't activate"** — no `ncm0`, no DHCP, no netdev, no `dropbear`. It uses the accessory
  gadget the box already presents.
- **"Wi-Fi AP won't come online"** — no `hostapd`, no radio.

Rescue tool: **`ocbm-host console`**, a subcommand of the one host client (`mode_console` in
`host/ocbm-host/src/main.rs`); there is no separate `ocbm-rescue` binary. It claims the accessory interface, sends
`MODE_SELECT { CONSOLE }`, and bridges the PTY to your terminal (raw mode). It works even if the main host app is
broken, and `tools/ocbm_install.sh finalize` uses it for the first-boot dead-man confirm. Its log lines still
carry the historical `[ocbm-rescue]` tag in `mode_console`.

Not implemented: a `resize` TLV (window size/`TERM`) and multiple sessions via a session id in the CONSOLE
payload. There is no `streamId` field anywhere in OCBM (see docs/ocbm/00_PROTOCOL.md §Self-describing streams).

#### Access model (matches the stock firmware's existing open-access posture)

The console mode adds no authentication. The stock vendor firmware already provides open local access: an
SSH/telnet login with no password set, a root serial console, a read-write rootfs, and field-reflashability.
Local physical access therefore already implies full control by design, and a console over the accessory link
uses the same physical-USB trust boundary. Real protection would require deep encryption, which is out of scope
(HAB on U-Boot sits below all of it; the kernel is replaceable through U-Boot staging, `baseline/`).
`MODE_SELECT` prevents accidental entry: the default is `PROJECTION`; only our host requests `CONSOLE`.

### Install / deploy models

Installing the open userspace needs **no credential**: the access model above is the install model. The unit
ships a single account (root) with no password set, and `rcS` re-arms both shell servers on every boot. This is
the standing configuration, not a bootstrap window.

1. **Live overlay** — take a root shell over USB-NCM, then run `tools/ocbm_install.sh`, which copies the whole
   OCBM set (`baseline/common/shared/ocbm-set`, every line, no options) onto the read-write jffs2 rootfs.
   - Transport: both installers use SSH with the unset root password by default (real exit status,
     single-`cat` transfers); the unauthenticated telnet shell is the fallback and rescue path
     (`tools/ncm_base_install.sh --via telnet`). **No keys or certificates are involved on either side.**
   - No programmer required. Best for iteration.
   - Hand-copying a few binaries is not an install or update. It is a manual step taken only with the owner's
     direct authorization; a unit with hand-copied parts is INCOMPLETE and must not be distributed.
   - The optional Wi-Fi-AP backstop is the one place a credential exists, and only at the link layer: a
     device-derived WPA2 PSK. The shell behind it is the same open login.
2. **Flashed `mtd2`** — bake the whole OCBM set into a custom jffs2 rootfs image and program it with the SPI
   programmer. Reproducible image; best for release. No tool in this repository builds that image yet. On a
   stock-firmware unit the SPI programmer is the only recovery from a bad write, and it has not been exercised here.
3. **Baseline OCBM overlay** — on a unit running the baseline kernel and rootfs, `tools/ocbm_overlay.sh` packs the
   whole OCBM set into one overlay image, written on the unit with `ocbm-overlay write` and unpacked into RAM at
   boot (`baseline/README.md` §2.8, §5 step 7).

On the stock 3.14.52 kernel the partition layout is fixed by the vendor kernel/U-Boot (`mtd0` 256 K uboot /
`mtd1` 3328 K kernel / `mtd2` 12800 K rootfs); you control everything inside `mtd2`. The baseline's DTS defines
its own map (`baseline/arm-imx6ul/dts/imx6ull-ccpa-baseline.dts`, `fixed-partitions`; in recovery the env
is `/dev/mtd1` and the kernel `/dev/mtd2`, `baseline/README.md`), so do not reuse these mtd numbers there. See
[`../ops/00_BUILD_AND_DEPLOY.md`](../ops/00_BUILD_AND_DEPLOY.md).

#### Persistent FHS install — the layout that ships

**Commission and update a unit with `tools/ncm_base_install.sh` then `tools/ocbm_install.sh`.** The latter's
`manifest()` is the authoritative file set: the platform boot glue plus every line of
`baseline/common/shared/ocbm-set`. It always installs the whole set; no option, profile or condition
installs less. The former `tools/install_fhs.sh`, `tools/ocbm_push.sh` and `tools/usb_install.sh` each
installed only part of the set and have been removed. A unit refreshed by any of them is an INCOMPLETE
install, not a supported configuration, and must not be distributed; reinstall it with
`tools/ocbm_install.sh`.

The rootfs is **jffs2 (rw)**, so the open userspace persists across reboots. `tools/ocbm_install.sh`
lays it out FHS-style (not binaries-in-`/script`) and repoints the boot hook:

- **daemons → `/usr/sbin/`** — `ocbmd`, `iap2d`, `carplayd`, `btd`, `aa-bridge`, `airplayd`;
- **tools → `/usr/bin/`** — `iap_role_switch`;
- **scripts → `/script/`** — every script of the set: `session_supervisor.sh` (the lifecycle actor),
  `projection_up.sh` (IDLE→projection bring-up), `phone_reset.sh`, `peer_store.sh`, `carplay-status.sh`,
  `airplay_mode.sh` and the radio seam `radio_detect.sh` / `radio_hal.sh` / `radio_ap_up.sh`; plus the
  stock layout's boot glue, `ocbm_boot.sh` (boot hook, launches ocbmd + `session_supervisor.sh`) and the
  PID-1 respawn wrappers `run_ocbmd.sh` / `run_supervisor.sh`. `ocbm-set` and `manifest()` are the
  authoritative list.

The installer is ETXTBSY-safe and never drops exec bits. Once installed, a **cold boot comes up with a
live OCBM link and no bootstrapping** (reboot-proven: the Mac gets `HELLO_ACK` with no UART base64
deploy). The box `/tmp` is tmpfs (lost on reboot); only the FHS-installed files survive.

#### Boot chain (turnkey — how the box reaches a live OCBM link)

`busybox init` → `/etc/inittab` → **`::sysinit /script/early_console.sh`** (UART root console, FIRST —
the Tier-2 recovery path) + `/etc/init.d/rcS` (mounts, dropbear/telnetd, mdev, network) →
**`/script/start_main_service.sh &`** → (no `ncm_only`/`ncm_wifi` flag ⇒ OCBM appliance default)
**`/script/ocbm_boot.sh`** → arms the host-facing `accessory` gadget (bDeviceClass=0, PID `0x2d00`) →
launches **`/usr/sbin/ocbmd`** + `session_supervisor.sh` (idle-waiting on `/tmp/host_present`).

- `ocbm_boot.sh` backgrounds and `exit 0`s so it can never block boot.
- PID 1 keeps both daemons alive independently of that launch: `/etc/inittab` carries
  `::respawn:/script/run_ocbmd.sh` and `::respawn:/script/run_supervisor.sh` (task #28). The wrappers relaunch
  only a *dead* daemon, so a crash or OOM costs a restart, not a reboot.
- `tools/ocbm_install.sh finalize` appends them, and it refuses to touch `inittab` unless
  `/script/run_ocbmd.sh` is present and executable.
- On-demand pieces (iap2d cold-start via `projection_up.sh`, carplayd via the supervisor) are **not** started at
  boot. The box boots to IDLE and projects only when a host app SUBSCRIBEs (see
  [`../carplay/02_SESSION_LIFECYCLE.md`](../carplay/02_SESSION_LIFECYCLE.md) and
  [`../carplay/07_PHONE_SIDE.md`](../carplay/07_PHONE_SIDE.md)).

### UART console reference

- **Pads:** **TX1/RX1** (+ GND) = i.MX6UL UART1 = `ttymxc0`, 3.3 V logic. Always-on root serial console shell
  (physical-pad access only).
- **Settings: 115200 8N1.** `/script/early_console.sh` `stty`s `ttymxc0` to 115200 unconditionally inside its
  respawn loop before the login shell, and every host-side tool assumes it (`host/uart_cmd.sh`,
  `tools/uart_push.sh`). There is no 9600 state on a converted box: this repo has shipped `early_console.sh`
  since the 2026-07-25 baseline.
- **Boot output:** U-Boot 2015.04 is silenced on the pins (`console=ttyLogFile0`), so nothing prints during
  boot; only the post-boot Linux shell appears.
- **Independence from rcS:** `/script/early_console.sh` runs as the **first** `::sysinit` in `/etc/inittab`
  (before `rcS`), so the UART shell is available even if `rcS` itself is broken (e.g. a script that lost its
  exec bit). This is the Tier-2 floor for when the gadget/daemon itself is dead.
