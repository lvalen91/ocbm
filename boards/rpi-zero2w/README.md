# Pi Zero 2 W — bring-up platform for an alternative OCBM box

> **Roles and boards:** see the roles table in [docs/ocbm/01_ROLES_AND_MFI_SOURCE.md](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#three-roles).

Third adapter board in this repo after the CPC200-CCPA (`boards/ccpa-imx6ul/`, `box/`) and the C2Air (`boards/c2air-v821b/`).
**Raspberry Pi Zero 2 W**: BCM2710A1 (RP3A0), 4x Cortex-A53 @1 GHz, **512 MB**, CYW43438 radio,
one data-capable micro-USB (dwc2 OTG) plus one power-only micro-USB.

> [!IMPORTANT]
> This subtree is **bring-up only**; nothing here implements OCBM yet. Goals, before any port code:
> a minimal Linux, a control channel over the OTG port, and *measured* values for the six board facts
> the OCBM port depends on. Precedent: `boards/c2air-v821b/README.md`, where the port needed almost no
> board-specific Rust because three hardcoded board facts matched. On this board **they do not match**;
> the hardware report (`pizero_verify.sh`) establishes this, not an estimate.

## Where this board diverges from the CCPA (read before planning any port)

| Fact the daemons depend on | CCPA | C2Air | Pi Zero 2 W |
|---|---|---|---|
| MFi coprocessor | 2.0C at `/dev/i2c-1 @0x11` | 3.x at `/dev/i2c-1 @0x11` | **absent** |
| Host-facing bulk transport | `f_accessory` -> `/dev/usb_accessory` | `f_accessory` | **no `f_accessory` in mainline** — functionfs instead |
| USB gadget state | `/sys/class/android_usb*/android0/state` | same | **`/sys/class/udc/<udc>/state`** (configfs) |
| USB **device** controllers | 2 (phone + host) | 2 | **1** |
| Wi-Fi | 2.4 + 5 GHz | 2.4 + 5 GHz (AIC8800) | **2.4 GHz only** (CYW43438) |
| WLAN interface | per radio/driver (`mlan0` for IW416 on the mainline baseline) | `wlan0` | `wlan0` — no dependency: the daemons enumerate it (`box_common::net::wlan_iface()`) |
| Bluetooth | `ttymxc2`; protocol per radio (RTL8822CS: H5 via `hci_uart`/`btrtl`; IW416: `btnxpuart`) | `ttyS1` @500000 H4 | PL011 serdev, in-kernel attach — **no `btattach` equivalent needed** |

Four of those need work; two need none. In order of how much they constrain the design:

1. **No MFi coprocessor; no session without one.** Options, cheapest first:
   - **Wire a genuine MFi coprocessor (2.0 through 3.0) to I2C-1 (GPIO2/3) at `0x11`.** No Rust needed: that bus and address
     are already the hardcoded target in `box/iap2d` and `crates/vendor/wireless/src/mfi_local.rs`.
   - **`CARPLAY_MFI_ADDR` -> `box/mfid` on an attached CCPA**, as the Pi 4 / AAOS port did in light testing
     (`docs/boards/00_PI_AAOS_PORT.md` §1). Proven, but it needs an IP path to that CCPA, and on a
     one-controller board the USB port is already the OCBM link and `wlan0` is already the phone's AP.
   - **Neither OCBM channel solves this as written**, although both look like they should. `CH_MFI`
     serves the *host* from the *box's* chip (`handle_mfi` in `box/ocbmd/src/main.rs` reads `self.mfi`).
     `CH_IP` is a stream mux whose `OPEN` is handled by `ocbmd`, so relays are host-initiated. Both run
     the wrong way for a chipless box. Making either reversible is a small code change (not
     configuration) and would let the Pi borrow the Mac's attached CCPA over its existing link.

   `pizero_verify.sh` probes `0x11` to show which option applies.
2. **One USB device controller — this is what decides the board's role.** The "PWR IN" micro-USB
   has no data lines; the inner one marked "USB" is a full dwc2 OTG port, and it is the only one.
   The CCPA uses two controllers (`docs/wireless/00_WIRELESS_CARPLAY.md` §3-7, Topology):
   - the **host-facing gadget** carries OCBM to the macOS app; this leg never changes;
   - the **phone-facing OTG** is wired CarPlay only. It starts as a USB **host** to send the `0x51`
     vendor control transfer (`boards/ccpa-imx6ul/tools/iap_role_switch.c`), the iPhone becomes host, and the
     box flips to a **gadget** presenting `iap2,ncm` (`tools/projection_up.sh:59`).

   The phone leg needs a controller that is host-then-device; the host leg needs one that is always a
   device. One controller can do either, never both:

   *(Scope, 2026-11-27: this compares box roles that also feed a **separate OCBM host** over USB. It is not a limit on
   wired CarPlay on SBCs in general:
   [support and requirements](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#projection-support-and-hardware-requirements).)*

   | Role | Ports needed | Pi Zero 2 W |
   |---|---|---|
   | **Wireless-only accessory** | 1 (OCBM gadget; phone arrives over BT then Wi-Fi) | **fits** |
   | Wired CarPlay box with a separate USB OCBM host | 2 | no |
   | Dual-transport arbitration (`docs/wireless/00_WIRELESS_CARPLAY.md` §3-7, Arbitration) | 2 | no |

   **Wireless-only is the role this board can fill when it must also feed a separate USB OCBM host.**
   It is a full role: the transport the whole `crates/vendor/wireless` + `carplayd` stack was built for.
   The role describes what the board can do at run time, not what is installed. An OCBM install on this
   board is the complete set (`baseline/common/shared/ocbm-set`), wired parts included; those report
   themselves unsupported at run time. A Pi with only some OCBM parts installed is an INCOMPLETE install
   and must not be distributed.

   The *endpoint* budget on that one controller is not a second constraint, although it looks like one.
   `dwc2 3f980000.usb: EPs: 8, dedicated fifos, 4080 entries in SPRAM` reads like a pool of eight,
   but dwc2 keeps separate `eps_in[]`/`eps_out[]` arrays and the practical limit is TX FIFO space.
   **Measured 2026-08-22:** NCM (3) + ACM (3) + a bulk pair (2) — the same shape as NCM + ACM + an
   OCBM functionfs interface — bound together at high speed with `usb0` and `ttyGS0` both live.
3. **2.4 GHz only — a constraint, not a blocker.** `docs/wireless/00_WIRELESS_CARPLAY.md` §2.6 quotes
   WWDC 2017-717: 802.11ac / 5 GHz is **recommended**, not required. The vendor firmware ships
   `/etc/wifi_use_24G`, an on-box flag file that forces channel 6 (`docs/wireless/01_BT_AND_RADIO.md` §6c); the app
   pushes no channel or band. The cost of 2.4 GHz is in the same `docs/wireless/00_WIRELESS_CARPLAY.md` table: **BT must be
   off during an active session**, because the coexistence allowance for extra BT profiles only
   applies to a 5 GHz AP. That is acceptable here: BT is a bootstrap channel that carries the
   `0x5702`/`0x5703` handoff, after which wireless metadata rides the AirPlay DataStream (stream type
   130, `docs/carplay/05_METADATA_AND_CONTROLS.md`) rather than BT. Verify before relying on it: `pizero_verify.sh` dumps the `iw phy`
   band list, so the radio's measured capability decides, not the datasheet.
4. **`f_accessory` does not exist in mainline Linux** — it is an Android gadget patch. The OCBM
   transport would have to be re-presented over **functionfs**: one interface, class `0xFF`, two
   bulk endpoints, mps 512. This reproduces what `docs/carplay/00_ARCHITECTURE.md` records the CCPA
   presenting, and the host side already walks interface 0's endpoints instead of hard-coding them, so
   the host needs only the right VID/PID. `pizero_verify.sh` brings a
   real functionfs gadget up and reads back its descriptors, so the transport question is answered
   before any `ocbmd` backend is written.

No work needed: the daemons enumerate the WLAN interface (`box_common::net::wlan_iface()`) rather than
expecting `wlan0`, and Bluetooth attaches in-kernel via serdev, so there is no `btattach` to write.

## ADB, and why Debian's adbd cannot be used as shipped

Target function set: **ADB + OCBM**. Until OCBM exists the config is **ADB + NCM + ACM**, 8 endpoints
(the shape already measured to bind), so nothing is dropped early.

`adbd (34.0.5-12)` is a Debian Trixie package: an `apt install`, not an AOSP build. **Its systemd unit
cannot work on this board:**

    ExecStartPre=/usr/lib/android-sdk/platform-tools/adbd-usb-gadget setup

That helper builds its **own** gadget, `g1`, and then `activate` does `echo <udc> > g1/UDC`. On a
board with one controller that we already own, the write fails:

    adbd-usb-gadget[2909]: ...adbd-usb-gadget: 56: echo: echo: I/O error
    adbd.service: Control process exited, code=exited, status=1/FAILURE

adbd *itself* worked (it had already opened `/dev/usb-ffs/adb/ep0`); only the gadget half clashed.
Fix: a drop-in that clears all three of Debian's hooks and points them at `pizero-gadget`, which puts
`ffs.adb` in **our** config instead of building a rival gadget.

**functionfs forces the setup/activate split.** A gadget carrying an ffs function cannot bind to the
UDC until the daemon behind that function has written its descriptors to `ep0`. So `pizero-gadget`
has no single `start` in the service path:

| Step | Who | What |
|---|---|---|
| `setup` | `pizero-gadget.service` | create the gadget, mount functionfs at `/dev/usb-ffs/adb`, **no UDC write** |
| — | `adbd` | opens `ep0`, writes descriptors, waits |
| `activate` | `adbd.service` `ExecStartPost` | write the UDC — all three functions enumerate at once |

`activate()` falls back to binding **without** `ffs.adb` if the full bind fails, and a 60 s
`pizero-gadget-fallback.timer` binds anyway if adbd never starts. On a board whose other channels
are functions of the same gadget, a broken adbd must not cost the link.

Properties:

- **`adb shell` lands as uid 0.** The `adbd_auth` socket is absent on Debian (`socket unavailable,
  disabling user prompts`), so adbd runs unauthenticated and root. **Do not expose this board's USB
  port to anything untrusted.**
- **The endpoint budget is not a hard limit** (item 2: the practical limit is TX FIFO space), but ADB + NCM +
  ACM + OCBM is still 10 endpoints against a proven 8, so ACM is removed when OCBM arrives.

## Why NCM stayed, rather than ADB replacing it

ADB is the better *management* channel — it survives the UDC rebinds that OCBM bring-up causes on
every iteration, where NCM and ACM both drop — and it matches the rest of the bench, where the Pi 4
AAOS and Pi 5 AAOS are adb (the C2Air used ADB over functionfs on its stock-derived 5.4.220 image; its
bench unit now runs mainline Linux 7.2.13 with USB-NCM maintenance/rescue and UART). NCM still justifies its 3 endpoints:

- An outbound `CARPLAY_MFI_ADDR` needs a real IP link, as do `scp` and port-forwards.
- The repo's NCM conventions (`tools/ncm_base_install.sh`, `tools/boxsh.py`) transfer directly.
- Unlike the CCPA's monolithic gadget — where `docs/carplay/00_ARCHITECTURE.md` proved `accessory,adb` tears
  the transport down and never reaches CONFIGURED — dwc2 + configfs composites cleanly. **Measured
  here: `acm.gs0 ffs.adb ncm.usb0` bound simultaneously**; the whole plan depends on this.

**Addressing is `192.168.51.0/24`, not `.50.0/24`.** The CCPA sits at `192.168.50.2` and is the
likely MFi oracle for this board (item 1), so both must be attachable to the same host at once.

Access channels (the "Survives" column shows how independent each one is):

| Channel | Address | Survives | State 2026-08-22 |
|---|---|---|---|
| USB NCM + SSH | `192.168.51.2`, or `fe80::51:ff:fe00:2%<iface>` | a broken network config? **no** | live |
| USB ACM console | `/dev/cu.usbmodem*` @115200 | a broken *network* config, not a broken gadget | live |
| GPIO UART console | GPIO14/15 @115200 | a broken gadget, a broken boot, the firmware stage | **not wired** |

> [!WARNING]
> **NCM and ACM are not independent of each other.** They are two functions of one configfs gadget on
> the one controller: a failed `UDC` bind or a bad functionfs descriptor set takes both down at the
> same instant. Until the GPIO UART is physically wired, the board has *no* channel that survives a
> broken gadget, and every gadget experiment needs an unconditional dead-man revert: the pattern
> `tools/ocbm_install.sh` uses, and the only reason the endpoint trial above was safe.

Wiring the UART needs no configuration change: `console=ttyS0,115200` is already on the kernel
command line and `serial-getty@ttyS0` is already running. Three jumpers to a 3.3 V USB-serial cable,
with its 5 V left disconnected:

| Cable | Pi header |
|---|---|
| GND | pin 6 |
| RX  | pin 8  (GPIO14, Pi TX) |
| TX  | pin 10 (GPIO15, Pi RX) |

(The Zero 2 W ships with no header fitted, so this may be a soldering job.)

Device-tree routing is confirmed correct on this unit — `serial0 -> /soc/serial@7e215040` is the
mini-UART carrying the console, `serial1 -> /soc/serial@7e201000` is the PL011 held by Bluetooth.
`/dev/ttyAMA0` is deliberately absent: `hci_uart_bcm` binds the PL011 as a **serdev**, so there is no
tty node to find. `hci0` reports `B8:27:EB:D5:04:C7`: a real BD address means the firmware patchram
loaded, confirming the `miniuart-bt` misconfiguration was avoided.

> [!WARNING]
> **Never add `dtoverlay=miniuart-bt`.** On this SoC family it leaves a `bluetooth` node on both
> UARTs, `hci_uart_bcm` binds the PL011 that the overlay just routed to the GPIO header, and you
> lose the serial console *and* Bluetooth together: one line removes two of the three channels above.
> `enable_uart=1` alone is the correct setting: console on the mini-UART, BT stays on PL011.

## Usage

```sh
boards/rpi-zero2w/tools/pizero_flash.sh --disk diskN          # fetch, verify, write, customise the card
#   ... boot the Pi with the OTG ("USB") port cabled to this Mac ...
boards/rpi-zero2w/tools/pizero_link.sh                        # bring up the Mac side of the link, find the Pi
boards/rpi-zero2w/tools/pizero_gadget_install.sh              # replace g_ether with the configfs NCM+ACM gadget
boards/rpi-zero2w/tools/pizero_verify.sh                      # the hardware report -> boards/rpi-zero2w/evidence/
```

The repo has no `pizero_gadget_install.sh`: `pizero_flash.sh` installs the gadget script (`tools/pizero-gadget`)
and `pizero-gadget.service` through cloud-init on first boot, replacing `g_ether`.

`pizero_flash.sh` writes only to a removable disk, refuses one that already carries a Linux or
Android layout unless forced, and prints the partition table it is about to destroy first. The guard
protects the two other SD cards on this bench (the AAOS Pi 4 and Pi 5 images).
