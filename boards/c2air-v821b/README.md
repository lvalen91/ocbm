# C2Air (Allwinner V821, riscv32) — OCBM port

> **Roles and boards:** see the roles table in [docs/ocbm/01_ROLES_AND_MFI_SOURCE.md](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#three-roles).

Board-specific material for the **C2Air**, a second adapter unrelated to the CPC200-CCPA.

| Property | Value |
|---|---|
| SoC | **Allwinner V821, 32-bit RISC-V** (`rv32imafdc`, `sun300i_riscv32`) |
| Kernel / libc | 5.4.220, musl (stock-derived image); the bench unit runs mainline Linux 7.2.13 |
| RAM | 58 MB |
| Flash | 16 MiB SPI NOR |
| USB id | `1f3a:ace2` |
| Control channel | **ADB over functionfs**, not USB-NCM (stock-derived image); mainline 7.2.13: OCBM functionfs gadget `1f3a:ace2`, NCM maintenance/rescue, UART |

> [!IMPORTANT]
> Nothing here is cross-flashable with the CCPA: different SoC, different instruction set.

> [!NOTE]
> The sections from [The headline](#the-headline-ocbm-needs-almost-no-c2air-specific-rust) onward document
> the stock-derived Linux 5.4.220 port from August 2026. The sections before it cover the mainline product
> boot and macOS validation. The Linux 7.2.x kernel, NCM rescue, and FEL recovery are maintained in the
> separate C2Air research repo.

### Mainline product boot

**Refuses until the C2Air has the complete OCBM set (Rule #1).** `c2air_stage_product.sh`,
`c2air_product_ocbm.sh` (product boot: falls back to NCM maintenance), `c2air_stack.sh`, `c2air_supervisor.sh`
and `c2air_ocbm_install.sh push|trial` all exit with a Rule #1 refusal; the installer's `preflight`, `build`,
`postmortem`, `revert` and `docs` verbs still run.

The procedure below applies once a complete riscv32 set exists. With one, the Linux 7.2.13 bench unit boots its
JFFS2 product root and launches OCBM automatically. The C2Air installer stages the init, maintenance command, USB
bridge launcher, and radio supervisor without arming boot:

```sh
sh /path/to/c2air_stage_product.sh /path/to/product-script-directory
```

1. Install and hash the RV32 archive under `/mnt/root/var/lib/ocbm`. The archive must carry the complete
   OCBM set (`baseline/common/shared/ocbm-set`); an archive missing any part of it is an INCOMPLETE install
   and must not be distributed.
2. Run `c2air_stage_product.sh` (above). The script directory holds the C2Air product and supervisor
   scripts from `tools/` and a copy of `baseline/common/shared/usb-primer`.
3. Verify the rootfs prerequisites.
4. Write `/mnt/root/etc/c2air-release`, sync, and reboot.

The initramfs offers a two-second UART window to stay in rescue before switching root.

Product boot:
- Verifies the bundle in JFFS2, extracts it into RAM under `/opt/ocbm`, and exposes USB `1f3a:ace2`. The
  macOS app and CLI pace large OUT writes for this USB identity.
- Stays radio-idle until it has host presence and a committed configuration.
- A STOP removes the active wireless session.

Maintenance: `ocbm-host ncm 1f3a ace2` enters product maintenance. From UART or the NCM shell,
`/sbin/c2air-ocbm-maintenance ocbm && reboot` returns to product. Both directions were verified. The
partition table, kernel, and U-Boot were not changed.

Radio trials: temporary mainline radio trials streamed CarPlay on HE20 and HE40 with an existing pairing.
Six alternating Bluetooth Fast Connectable trials showed no benefit for adapter-initiated reconnect. The box
returned to HT20 with Fast Connectable off. See the [radio test results and remaining
validation](../../docs/wireless/01_BT_AND_RADIO.md#c2air-radio-tests).

macOS validation (fresh iPhone pair) verified hardware MFi 3.0, Bluetooth iAP2, Wi-Fi handoff, `RECORD`,
first video frame, and media audio format negotiation. Not covered: the AAC-ELD microphone uplink (absent
from this RV32 build) and standalone AirPlay (not exercised).

MFi signer timing: seven USB `CH_MFI` requests of each type on the same box, median round trip.

| Signer | Certificate | Sign |
|---|---|---|
| Hardware | 18.86 ms | 286.02 ms |
| Locally provisioned RV32 AuthV3 signer | 10.94 ms | 27.48 ms |

- Both returned 64-byte signatures for 32-byte challenges.
- The software signer also reached Bluetooth iAP2 authentication, `RECORD`, and first video on a bonded
  reconnect.
- These observations do not establish a first-frame speedup.
- Microphone uplink was not tested: macOS had already authorized microphone access, but the RV32 build lacks
  the wireless AAC-ELD encoder.

### GM AAOS USB admission (MTP primer)

GM AAOS 14 (VCU, VCUUM-470.3) denies the OCBM identity `1f3a:ace2` before any app can see it ("This USB
device is not supported"). The shared `/usr/sbin/usb-primer` (`baseline/common/shared/usb-primer`, started
by `c2air-ocbm-start`) handles admission:

1. Presents `1f3a:ace3`, class 0/0/0 with one MTP 6/1/1 interface written through FunctionFS, under the
   box's per-unit serial (`C2A` + 14 hex, created once in `/var/lib/ocbm/usb_serial`).
2. Once the host has configured it, holds 2 s, drops, waits 2 s and binds OCBM with the same serial. GM
   admits it as a reconnected phone or tablet.
3. By default the watcher primes again only after the UDC has been neither configured nor suspended for 3 s
   (`LOSS`); a nonzero `IDLE` also re-primes a link left configured with no OCBM session.

Controls:
- Touch `/var/lib/ocbm/no_usb_primer` to bind OCBM directly.
- Per-box timing: `/var/lib/ocbm/usb-primer.conf` (`PRE=3` and `IDLE=20` on a QEMU VM bench).

Rule, evidence and limits:
[GM AAOS 14 USB admission gate](../../docs/host/01_ANDROID_AND_AAOS.md#gm-aaos-14-usb-admission-gate-vcu--vcuum-4703-and-the-mtp-primer).
Verified 2026-11-29 from a cold boot in the GM 470.3 realk VM through to wireless CarPlay video.

### Mainline bench preflight

Record of 2026-11-28. No boot or flash changes were made during this preflight.

- The connected C2Air identified as `carlinkit,c2air` and `allwinner,sun300i-v821b`, running Linux 7.2.13
  in the rescue initramfs.
- NCM and the rescue shell were working. UART at 115200 8N1 returned a root shell on this kernel.
- UART0 pads, from the PCB edge toward the CPU: GND, board RX (PL5), board TX (PL4). Cross RX and TX to a
  3.3 V TTL adapter and connect ground.
- The mounted JFFS2 is a radio test rootfs: AIC8800 modules and firmware present, radio idle.
- The rescue `usb-mode ocbm` currently launches `ffs-desc`, which only supplies test descriptors.
- A current RV32 hard-float build succeeded for the shared OCBM daemons, the C2Air Bluetooth attach helper,
  and the FunctionFS-to-accessory bridge.
- The I²C coprocessor at `/dev/i2c-1` address `0x11` returned `07 01 03 00` from registers `0x00` through
  `0x03`: MFi authentication protocol 3.0 on this unit. See the
  [live radio capability probe](../../docs/wireless/01_BT_AND_RADIO.md).

Before writing a boot integration:
1. Stage the complete OCBM set in RAM.
2. Wire the bridge to the gadget; verify host enumeration and `HELLO_ACK`.
3. Hook the C2Air radio helpers into configured session startup.
4. Validate hardware MFi 3.x and wireless operation.

Keep rescue NCM and UART available for recovery.

### Installed rescue-mode OCBM trial

The 7.2.13 test rootfs holds a checksum-verified RV32 bundle at `/mnt/root/var/lib/ocbm/overlay.tgz` (path
as seen from rescue), using about 2.6 MiB of JFFS2 space. The partition map and rescue boot default are
unchanged. Start a trial from UART or the NCM shell:

```sh
sh /mnt/root/var/lib/ocbm/start-trial
```

The launcher verifies the bundle and extracts it into RAM. The trial switches to the OCBM USB interface for
100 seconds, then restores NCM. After a reboot back into rescue, a trial started from the stored bundle
verified `HELLO_ACK`, a 608-byte hardware MFi certificate, and a 64-byte signature.

This launcher exercises the USB control plane and hardware MFi from rescue. It is a bench trial, not an
install: no complete riscv32 OCBM set exists yet, so this bundle is INCOMPLETE and must not be distributed.

Open issue, large host-to-device frames:
- The macOS host app recognized the trial accessory and received `HELLO_ACK`. Its 36,312-byte subscription
  did not commit.
- A CLI probe with a synthetic configuration of the same size reproduced the failure and got `HOST_PRESENT`
  with 16 bytes.
- The FunctionFS bridge observed only part of the large transfer at both 512-byte and 4096-byte OUT reads.
  Increasing the request size is not a verified fix.
- Validate large host-to-device frames before integrating the radio supervisor.

## The headline: OCBM needs almost no C2Air-specific Rust

Established by building and running, not by estimate: **the three daemons below compile for riscv32 from
the shared box sources**, and `ocbmd` runs on the hardware with every OCBM channel working. The C2Air still
installs the complete OCBM set (`baseline/common/shared/ocbm-set`) like every target; the table covers only
the porting question:

| Daemon | C2Air-specific code required |
|---|---|
| `ocbmd` | **none** — builds byte-for-byte from the shared source |
| `iap2d` | **none** — only the shared `portable-atomic` fix (see below) |
| `carplayd` | **none** — shared fix + `--no-default-features` to drop the fdk-aac ELD uplink |

Verified live on hardware 2026-08-17 with `ocbm-host … 1f3a ace2`:

```
HELLO_ACK: box v1 caps=0x0000003f mode=0        <- identical caps to armv7
MFI cert: 608 bytes  first8=3082025c06092a86    <- genuine DER cert from the on-board coprocessor
MFI sign: 64-byte signature  first8=fdfc15130c5c5a11
[ocbmd] CONSOLE attached (root)
```

### Why the divergence is this small

The three hardcoded board facts that normally break a port are identical on both boards. This is a
coincidence of the hardware, not a design choice:

| Fact | CCPA | C2Air |
|---|---|---|
| MFi coprocessor | `/dev/i2c-1 @0x11` (2.0C, 128-byte RSA) | `/dev/i2c-1` (`LY_MFI_I2C_BUS=1`), same bus and address, but MFi 3.x (64-byte ECDSA) |
| USB gadget state | `/sys/class/android_usb/android0/state` | present, same path, reports `CONFIGURED` |
| WLAN interface | `wlan0` | `wlan0` (AIC8800, driver in-kernel) |

The Bluetooth UART differs (C2Air `/dev/ttyS1` @ 500000 H4 vs the CCPA's `ttymxc2` @ 115200 H5) but costs
no Rust: the Rust speaks `AF_BLUETOOTH` sockets, and the line-discipline attach happens outside it.

The daemons were already written against interfaces rather than the CCPA's specific radios, following
`docs/wireless/01_BT_AND_RADIO.md`'s rule against hardcoding a chipset. That is what kept this port small.

### The two real changes belong in SHARED code, not here

Both are **riscv32 fixes, not C2Air fixes**: they benefit any 32-bit target and must not be forked into this
folder.

1. **`portable-atomic`** — rv32 has no 64-bit LR/SC, so `core` provides no `AtomicU64`/`AtomicI64`.
   8 files, ~26 references (`receiver/session.rs` 10, `receiver/levers.rs` 3, `mfid` 3, `carplayd` 3,
   `receiver/uplink.rs` 2, `receiver/datastream.rs` 2, `iap2-core/metadata.rs` 2, `receiver/relay.rs`
   1). `portable_atomic::AtomicU64` is a drop-in with a `const` constructor, so the `static` uses keep
   working. **Not narrowed to `AtomicU32`**: some sites are throwaway counters where that would be harmless,
   but `receiver/session.rs` holds timestamps and sequence numbers where truncation is a bug. **Verified no
   armv7 regression**: every `build.sh` artifact of the time (9) still built, `carplayd` included.
2. **`musl32_time64`** — a build-config change, not a code change; without it the box crashes. See
   [`musl32_time64`](#musl32_time64--the-single-most-important-thing-on-this-page).

## What actually lives here

```
boards/c2air-v821b/
  btattach/    the ONLY C2Air-specific Rust crate (lib + thin bin)
  tools/       c2air_ocbm_install.sh — preflight | build | push | trial | postmortem | revert | docs
  docs/        port notes
```

`tools/` also holds the mainline product scripts (`c2air_stage_product.sh`, `c2air_product_init.sh`,
`c2air_product_ocbm.sh`, `c2air_product_maintenance.sh`, `c2air_mainline_supervisor.sh`) and the 5.4-port
`c2air_stack.sh`, `c2air_supervisor.sh`, `c2air_ap_up.sh` and `c2air_blackbox.sh`; there is no `docs/` directory.

`c2air_ocbm_install.sh` `push` and `trial` refuse (Rule #1): they handled only `ocbmd`, and a unit carrying
only that part is INCOMPLETE and must not be distributed.

### `btattach` — and why it is legitimately board-specific

The C2Air ships **no Bluetooth userspace**: the vendor's `btapp` lived in the `customer` partition that the
OCBM baseline absorbed, and it needs `liblylinkmw.so.1`, so it cannot run standalone. The kernel side is
complete and the AIC8800 firmware patch loads **in-kernel**, so `/lib/firmware` is empty and unnecessary.
Only the line-discipline attach was missing.

Why this is not a violation of the chipset rule in `docs/wireless/01_BT_AND_RADIO.md`:
- On the CCPA, each unit's **own** vendor helper performs that step, dispatched by `init_bluetooth_wifi.sh`.
  It must never be replaced by a chipset-specific reimplementation, because only one chip's driver set is
  present in any given rootfs.
- **The C2Air has no such helper to dispatch.** `btattach` provides a bring-up path where the vendor
  provides none, confined to a crate no CCPA build links.

It is a **library** first: `HCIUARTSETPROTO` binds the tty to the HCI stack for exactly as long as the
descriptor lives, so the Bluetooth owner must hold the fd. On this box that owner is OCBM. Verified both
directions on hardware:

```
[btattach] attached as hci0 — /dev/ttyS1 @500000 (fd 3)
1: uart:SUNXI mmio:0x42500400 irq:135 tx:424 rx:665 RTS|CTS|DTR
```

- `tx:424 rx:665` matches **byte-for-byte what the resources repo recorded for the reference C
  `hciattach`**, independent confirmation that this reproduces it.
- `RTS|CTS` confirms hardware flow control; the kernel agrees (`bt uart baud: 500000, flowctrl: 1`).
- Killing the process removed `hci0`, confirming the fd binding.
- Per `docs/wireless/01_BT_AND_RADIO.md`, `hci0` existing proves nothing: the moved tty counters are the
  evidence, not the sysfs node.

Board facts come from the environment (`LY_BT_UART`, `LY_BT_BDRATE`, exported by the baseline's
`/etc/profile`), never from constants in the source. A non-login `adb shell` does not source the profile, so
the built-in defaults are a documented fallback, not the primary path.

`sunxi:uart-ng-uart-ng1:[INFO]: uart1, baud 500000 beyond rance` in dmesg is **advisory**: the resources repo
established that the caller discards `sunxi_uart_check_baudset()`'s return value, so it gates nothing. The
kernel applies 500000 regardless, as the counters show.

## Building

`riscv32gc-unknown-linux-musl` is a **Tier 3** target: `rustup target add` fails on stable *and* nightly, so
`std` must be built from source.

```sh
boards/c2air-v821b/tools/c2air_ocbm_install.sh build     # ocbmd; asserts arch AND hard-float ABI
```

It builds `ocbmd`, `iap2d`, `carplayd`, `btd` and `c2air-btattach`, not the complete OCBM set, so its
output alone is not an installable OCBM.

Build details:

- `rustup run nightly cargo … -Z build-std=std,panic_abort` with the `rust-src` component. ~22 s warm.
- Linker is **zig** (0.16; 0.13 cannot build the riscv32 musl CRT).
- **Assert the float ABI, not just the triple.** The board is `rv32imafdc` = hard-float `ilp32d`; a
  soft-float binary loads and then traps.
- Homebrew's `cargo`/`rustc` shadow rustup's on `PATH` and do not understand `+nightly`, hence
  `rustup run`. The same shadowing makes a bare `cargo build --target armv7…` fail with "can't find
  crate for `std`" even though rustup has that target installed.
- `ocbmd`/`btattach` have no C dependencies, so they do not need the vendor GCC. For anything **with** C,
  prefer the vendor GCC 10.4.0: per `build-rv32.sh`, a zig-built busybox passed every applet-presence
  check and then segfaulted in `awk`.
- `carplayd` with its default features needs a **riscv32 `libfdk-aac`** for `FDK_AAC_PREFIX`; only
  armv7, android-x86_64 and android-arm64 prefixes exist today. Until one is cross-built, use
  `--no-default-features`, which drops the wireless AAC-ELD mic uplink.

## `musl32_time64` — the single most important thing on this page

Without this cfg, riscv32 daemons crash.

**riscv32 Linux is time64-only**, and musl's riscv32 port has had a 64-bit `time_t` since it was added. The
`libc` crate's build.rs force-enables `musl_v1_2_3` (hence `musl32_time64`) only for loongarch64, hexagon,
ohos and pauthtest. riscv32 is missing, so 32-bit musl falls back to the pre-1.2 `time_t = c_long`. Measured
on the box **without** the flag:

    time_t = 4 bytes,  timespec = 8 bytes,  timeval = 8 bytes      (kernel wants 8 / 16 / 16)

Every symptom below has that one mismatch as its cause:

| Symptom | Real cause |
|---|---|
| `btd` SIGSEGV at startup (`sepc: 0`, null jump) | first daemon to spawn a *sleeping* thread |
| `std::thread::sleep` panics | `nanosleep` returns EINVAL; std asserts the errno can only be EINTR |
| `ocbmd` CT_SETTIME rejected | `settimeofday`/`clock_settime` get a mis-sized struct → EINVAL |
| wireless socket timeouts wrong | every `SO_RCVTIMEO`/`SO_SNDTIMEO` passed a mis-sized `timeval` |

`ocbmd` survived only because it is a single-threaded poll loop that never sleeps on a timespec. "ocbmd
works" is therefore not evidence that the toolchain is sound.

**Fix:** `.cargo/config.toml`'s `[target.riscv32gc-unknown-linux-musl] rustflags = ["--cfg",
"libc_unstable_musl_v1_2_3"]`, scoped to this target so armv7 keeps its 32-bit `time_t`.
**It requires libc >= 0.2.189**: the machinery does not exist in 0.2.186, which `Cargo.lock` had pinned, so
the flag had no effect until the lockfile was bumped.

Traps:

* A standalone probe crate resolved 0.2.189 and behaved correctly while the workspace did not. The
  difference was the **lockfile**, not the config.
* `rm -rf target/<triple>` does **not** invalidate the libc build script: build scripts run on the host, in
  `target/release/build/libc-*`, and a stale one keeps emitting the old cfg set.

**Verify with the compiler, not by inspection.** Under `not(musl32_time64)`, `libc::time_t` is
`#[deprecated]`, so any build referencing it warns. armv7 *should* warn; riscv32 should not:

```sh
# armv7 -> 1 (32-bit time_t, correct for the CCPA);  riscv32 -> 0 (time64, correct for the C2Air)
grep -c 'deprecated type alias'
```

Under the cfg these types gain **private padding fields**, so `libc::timeval { .. }` struct literals no
longer compile. Use `zeroed()` + field assignment, which works on every target; the 10 sites in the wireless
crate were converted this way rather than cfg'd apart.

Device-verified after the fix: `[ocbm] box clock set to 1787013468 (unix)`, and the box's own `date` read
back real wall time.

## Wireless CarPlay — no `hciconfig` needed, and no new binary

The C2Air has **no BlueZ userspace**. `btd` shells out to `hciconfig` for class/name/EIR/scan only on the
BlueZ path. `crates/bt-common/src/hci.rs` implements every one of those operations natively with
ioctls + raw HCI command packets (written for the Android/Pi port, which also lacks BlueZ). Select it with
one env var:

```sh
BT_HCI_BACKEND=native
```

Nothing needs to be written or cross-compiled to control Bluetooth here. Device-verified 2026-08-17, with
`c2air-btattach` holding `hci0`:

```
[hci] native backend selected — not using hciconfig
[wireless] discoverable as "CarLink-b486" -- waiting for pairing or preempt
[sdp] serving 'Wireless iAPv2' (handle 0x00010000, RFCOMM ch 1) on L2CAP PSM 0x0001
[ssp-agent] SET_POWERED=1 / SET_BONDABLE=1 / SET_CONNECTABLE=1 / SET_SSP=1 / SET_IO_CAPABILITY: ok
[ssp-agent] pairing mode: Just-Works (NoInputNoOutput) — auto-accept pairing agent running
```

- ttyS1 counters moved 424/665 → **1371/1379**: the class/name/EIR/scan writes and the mgmt setup reached
  the chip.
- `killall: hcid/bluetoothDaemon/sdpd: no process killed` is expected: `stop_conflicting_daemons()` runs
  before the backend check, and there is no BlueZ here.
- The crate's other shell-outs (`pkill`, `pgrep`, `killall`) are all present as busybox applets.
  `/usr/bin/true` is absent but used only in a `#[cfg(test)]` unit test.

## macOS app

`host/MacHost/carlink_macOS/USB/USBDeviceManager.swift` matches against a hardcoded `kSupportedDevices`
table; `1f3a:ace2` is in it, so the app claims this box. The C2Air keeps its own ids rather than the CCPA's
`1314:2d00`: OCBM requires no particular VID/PID (`ocbm-host` takes them as positional arguments), and
sharing the CCPA's would make the two boxes indistinguishable to that table.

## Operating the box

The header of `tools/c2air_ocbm_install.sh` has the full rationale. Two rules prevent lockouts:

**The accessory switch must REPLACE the gadget config, not extend it.** `rc.preboot` builds a configfs
composite (`g1` = `acm.0` + `ffs.adb`), but accessory cannot coexist with ADB: linking `accessory.gs0` into
the live `c.1` alongside `ffs.adb` and rebinding dropped the box off the USB bus entirely (gone from `ioreg`,
not only from ADB). AOA needs a single-function accessory gadget, like `functions=accessory` on the CCPA's
`ci_hdrc.1`. Working sequence: `unbind UDC → rm c.1/{acm.0,ffs.adb} → ln accessory.gs0 → rebind`. ADB is
unavailable for the duration; that is the transport, not a bug.

**`ocbmd` needs a respawner and must be started before the switch.** `/dev/usb_accessory` appears as soon as
the *function* is instantiated, before a host enumerates, so the first attempt takes `POLLHUP` and exits.
Wait for CONFIGURED, not the device node (the same trap as in `tools/ocbm_install.sh`; it caused a lockout
here too). This box has no `::respawn:` inittab entry, so the trial supplies a detached restart loop.

### Failsafes, in order — OCBM itself beats any timer

1. **`CH_CONSOLE`.** `caps=0x3f` includes a root shell over the accessory link, so the box is reachable
   while `ocbmd` lives:
   `printf 'sync; /sbin/reboot -f\n' | ocbm-host console 1f3a ace2`. This recovered the 2026-08-17 trial.
2. **A `setsid` timer script**: **not reliable**. It fired as designed in isolation (+45 s to the
   centisecond) but did **not** fire during the trial. Cause unestablished. Not SIGHUP: detached processes
   survive an adb session close here, unlike ssh/telnet on the CCPA.
3. **Unplug/replug.** Always works; see below.

## THE WATCHDOG RESETS THE BOX AT ~430 s FROM EVERY BOOT — AND THE FEEDER IS THE CAUSE

Five measured resets: **427 s, 430 s, ~431 s with the full CarPlay stack, ~431 s on a bare idle box with
nothing running, and one predicted in advance to the second.** The interval is anchored to **boot**, not to
any workload. An early "stack start + 300 s" correlation was coincidence: one run started its stack at
80.7 s and still reset at ~430 s, and two runs had no stack at all.

**Not starvation.** `rc.preboot`'s feeder was measured at a 20.008 s cadence from 3.4 s uptime to
423.58 s. The last feed lands 4–7 s *before* the reset, and the `sleep 20` PID advanced throughout. The
feeder never misses.

**The feeder is the trigger.** The stock vendor rootfs never opens `/dev/watchdog`; the 20 s feeder was
added by this project's OCBM baseline `rc.preboot`. Best fit for all five resets (inference; the one-command
proof is below): the first open at 3.4 s **arms** the sunxi hardware watchdog, the later pings do not
restart the silicon counter, and the period actually programmed is ~427 s, not the 300 s the driver prints.
3.4 + ~427 ≈ 430, every boot.

**Fix:** stop feeding and disarm. `nowayout=0`, so the magic close is permitted.

1. Kill the feeder subshell *first*; otherwise its next `echo 1 > /dev/watchdog` re-arms the timer.
2. `echo V > /dev/watchdog`.

`boards/c2air-v821b/tools/c2air_stack.sh` does this as its first bring-up step (the script refuses under Rule #1
until a complete riscv32 set exists). Permanent fix: drop the feeder
line from `rc.preboot` in the next squashfs build.

**Proof still outstanding (one command, needs hardware):** on a fresh boot, run `echo V > /dev/watchdog`
and nothing else. Surviving past 431 s confirms the mechanism. A UART capture across the 431 s mark would
separate a hardware reset (silence → BROM banner) from a kernel-initiated reboot.

> [!WARNING]
> `watchdog: watchdog0: watchdog did not stop!` means the watchdog **stayed armed** after userspace closed
> the node. An earlier version of this section read it the other way (the kernel's `[watchdogd]` keeps
> petting the device, so "leave the feeder alone"); that advice kept the ~430 s reset in place through five
> debugging sessions, and several conclusions drawn during those sessions were corrupted by resets landing mid-experiment.

### Why experiments here are cheap

**The rootfs is a read-only squashfs and the gadget is rebuilt at every boot**, so all state is volatile:
staging goes to `/tmp` (tmpfs, 28 MB), configfs is tmpfs-backed. Any reboot is a total revert to a
known-good ADB box in ~4 s.

There is therefore **no `finalize` verb**. Persistence is not a file copy: it needs a rebuilt squashfs
flashed to **mtd2** via FEL (hidden button at power-on) or an SPI programmer. You cannot `flashcp` the
squashfs you are executing from, since its pages are read on demand.

> [!WARNING]
> **Never stage on `/mnt/UDISK`**: 316 KB free of 512 KB, and it holds the per-unit `carplay.key`.

## Reference

Full baseline documentation (partition layout, GPT rewrite traps, boot timing, the vendor toolchain, and
the OCBM dependency matrix) is in the resources repo at
`flash_dumps/c2air_v821_2026-08-17_ocbm_baseline/README.md`.
