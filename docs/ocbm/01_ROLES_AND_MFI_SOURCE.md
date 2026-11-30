# 01 — Roles, boards and MFi source

> **STATUS:** CURRENT

Vocabulary: **CCPA** means only the Carlinkit CPC200-CCPA box family (every unit an NXP i.MX SoC, ARMv7, differing
Wi-Fi/BT radios). **C2Air** is a different box (Allwinner V821, rv32; one unit). Neither is a variant of the other,
and the Pi / Orange Pi ports are not CCPA variants.

## Projection support and hardware requirements

This section owns the support statement. Other documents link here; a limit stated elsewhere for one board, image or app
applies only to that board, image or app.

**Full stack.** A box (CCPA or SBC) terminates the phone side, including Bluetooth, WLAN and MFi, and the
host app decodes and renders. The two are linked by OCBM over a USB bulk tunnel.

**Partial use.** Where the host hardware (a PC or another SBC) lacks only some of this, the box can supply just that
part: MFi, Bluetooth, or both. The host does the rest itself.

| Arrangement | The box supplies | Implementation recorded in this repo |
|---|---|---|
| Full stack | the whole phone side; the host renders | macOS app, `CarlinkAndroid` `:app` |
| MFi and Bluetooth | MFi and the Bluetooth radio, over OCBM; media bypasses the box | `host/gm_ccpa`'s default mode (`AppMode.OCBM`) |
| MFi only | MFi, over `mfid` (TCP on USB-NCM, not OCBM) | Pi 4 AAOS and Linux workstation (light testing) |
| MFi only, over OCBM | MFi, through `CH_MFI` | `ocbm-host mfi` probes it; `gm_ccpa` uses `CH_MFI` as part of its default MFi-and-Bluetooth mode |
| Bluetooth only | the Bluetooth radio | none identified (supported role per the owner, 2026-11-27) |
| None: the host drives its own Bluetooth and does MFi itself | nothing | `host/gm_ccpa`'s second, selectable mode (`AppMode.BT_DIRECT`, marked experimental/testing in its UI): the host uses the vehicle radio's own Bluetooth adapter (RFCOMM/SDP listeners on the real iAP2 UUIDs) and a bundled native signer for MFi; no CCPA, no OCBM, no `CH_MFI`. Device-proven reaching a full CarPlay session with a self-generated test credential. See [`host/gm_ccpa/docs/04_SYSTEM_MODEL.md`](../../host/gm_ccpa/docs/04_SYSTEM_MODEL.md) and [`host/gm_ccpa/docs/14_GM_BT_OPEN_TEST.md`](../../host/gm_ccpa/docs/14_GM_BT_OPEN_TEST.md) |

**The full OCBM stack supports wired and wireless CarPlay and Android Auto.** With a box running that stack, the macOS
and `CarlinkAndroid` (AAOS) host apps support wired and wireless CarPlay. Android Auto also needs a head-unit engine in the host
app: the macOS app has one. **In the in-tree `host/CarlinkAndroid` `:app` it is still unimplemented** (code check
2026-11-27: no AA engine; it only names the AA projection modes and pushes `android_auto: false`;
[open item](../ops/04_OPEN_ITEMS.md)). `:app` has been tested on the full stack but is not the primary test environment
(owner, 2026-11-27), so it may lag the macOS app and need code updates. The protocol covers both connection methods and most of the
main features of both projection types. It also supports AirPlay mirroring, given a host app that implements it. The
hosting hardware (CCPA, SBC, PC or similar) sets the limits:

| Mode | The phone-facing hardware needs |
|---|---|
| Wired CarPlay | a USB port that can switch roles (host, then device/gadget), and MFi |
| Wired Android Auto | a USB host port for the AOAP accessory switch; no MFi |
| Wireless CarPlay | MFi, Bluetooth and WLAN |
| Wireless Android Auto | Bluetooth and WLAN; no MFi |
| AirPlay mirroring ([experimental](02_AIRPLAY_ONLY_MODE.md)) | WLAN (the box's AP) and MFi; no Bluetooth. Host support today: the macOS AirPlay Test Host and `ocbm-host airplay` |

Bluetooth, WLAN and MFi can be split between devices in some setups: `host/gm_ccpa` uses the vehicle's hotspot, and a
chipless SBC can use a CCPA's chip ([MFi source](#mfi-source-a-documentation-model-not-a-config-key-that-code-reads)).
`gm_ccpa` is deliberately wireless CarPlay only; that is the app's scope, not a limit of OCBM. Within that scope its
feature support is similar to or on par with the other hosts, bounded by what AAOS on the GM radio (gminfo) allows
(owner, 2026-11-27).

### Wired CarPlay on a CCPA, SBC or Pi

The USB role order is the same on a CCPA and on an SBC/Pi (owner, 2026-11-27: tested on SBC/Pi):

1. The accessory's phone-facing port starts as USB **host**; the iPhone is the **device**.
2. The accessory sends Apple's `0x51` role-switch request to the iPhone.
3. The iPhone becomes USB **host**, and the accessory switches that port to **device (gadget)** mode, presenting
   its iAP2 and NCM functions (on the CCPA, the vendor Android gadget's `iap2,ncm`).

The port must therefore be able to change role at run time; a port fixed in one role is not enough. The exact commands in
[../carplay/07_PHONE_SIDE.md](../carplay/07_PHONE_SIDE.md) are the CCPA's (`ci_hdrc.0`, vendor Android gadget,
`/dev/android_iap2`). Do not assume they carry over to another kernel. The SBC/Pi port-switching method, kernel and
device-tree settings, tested models and `iap2d` transport are not yet recorded here
([open item](../ops/04_OPEN_ITEMS.md)).

**SBC/Pi power.** On many boards the gadget-capable port is also the usual power input. With that port connected to the
iPhone, power the board another way, such as through the GPIO header.

**Number of data ports.** The requirement above is for the phone-facing port. A box that also serves a separate OCBM
host over USB needs a second, device-mode port for that link, as the CCPA has.

## Three roles

| Role | What runs where | Hardware today | Code that serves it |
|---|---|---|---|
| **R1. Replacement-firmware box** | Full OCBM stack as the box's own userspace (and, with `baseline/`, its own mainline kernel/rootfs) | CCPA family; C2Air V821 (rv32, one unit, personal reference) | box daemons + a board directory + `baseline/` (CCPA only) |
| **R2. CCPA as peripheral** | The CCPA supplies MFi (for `host/gm_ccpa` also the Bluetooth radio); the session runs on another computer | Pi 4 AAOS and a Linux workstation (MFi from a CCPA via `mfid`, own radios); GM radio AAOS (`host/gm_ccpa`) | `mfid`, `mfi-wire`, `ocbmd` `CH_MFI` / `btd` on the CCPA; the SBC or app on the other side |
| **R3. Host apps and clients** | Decode/render, UI, vehicle profile; speak OCBM to a box | macOS app, Android/AAOS app suite, gm_ccpa app, CLI tools | `host/**` |

R1 on a non-Carlinkit SBC is less developed in this repository (the Pi Zero 2 W record here is bring-up only; see
[projection support](#projection-support-and-hardware-requirements) for what the owner has tested), with or without a local MFi
I2C chip, MFi version not assumed. Adding a board should be a directory plus a `board.env`, not a restructure.

## Boards

`ccpa-imx6ul`, `c2air-v821b`, `rpi4-aaos`, `rpi-zero2w`; later `opi-*`. `baseline/arm-imx6ul/board.env` is the first
real `board.env` (key `BOARD=arm-imx6ul` is not renamed). Board directories and their paths are listed in the table below.

| Board | Directory | SoC | Status |
|---|---|---|---|
| CCPA (i.MX6UL class) | `boards/ccpa-imx6ul/` (`rootfs/`, `overlay/`, `tools/`; the stock dumps are in `stock/`); the board-independent daemons are in `box/` | NXP i.MX, ARMv7 | production target |
| C2Air V821B | `boards/c2air-v821b/` | Allwinner V821, rv32 | separate box, one unit |
| Raspberry Pi 4 + AAOS | `boards/rpi4-aaos/` | BCM2711 | light testing, CCPA as MFi source |
| Raspberry Pi Zero 2 W | `boards/rpi-zero2w/` | BCM2710A1 | bring-up only |

MFi chip version is not assumed (CCPA 2.0C, C2Air 3.x, future SBCs 3.0).

## MFi source (a documentation model, not a config key that code reads)

| Value | Meaning |
|---|---|
| `local-i2c` | chip on `/dev/i2c-1@0x11`, serialised on `/tmp/carplay_mfi.lock` (`iap2d`, `mfi_local.rs`, `LocalMfiSigner`, `mfi-i2c-local`, ocbmd `CH_MFI`) |
| `remote-mfid` | TCP `MFI1` to `mfid` on a chip-bearing CCPA via `CARPLAY_MFI_ADDR` |
| `host-provided` | the host app relays cert/sign over OCBM `CH_MFI` (gm_ccpa uses this arrangement from the app side) |
| `none` | not implemented. With `CARPLAY_MFI_ADDR` unset the daemons attempt local I2C and fail if no chip is present; there is no explicit refusal state (`crates/mfi-wire/src/lib.rs` `ADDR_ENV`, `crates/vendor/wireless/src/mfi_local.rs` `REMOTE_ADDR_ENV`) |

The only runtime selector in code is the `CARPLAY_MFI_ADDR` environment variable (set: remote `mfid`; unset: local
`/dev/i2c-1`). The keys `OCBM_ROLES`, `MFI_SOURCE`, `MFI_CHIP` and `TARGET_TRIPLE` in `baseline/arm-imx6ul/board.env`
(decided 2026-11-02) are **declarative metadata**: no daemon, script or installer reads them; the only consumer is
the value check in `baseline/common/tools/selftest.sh`, so a typo cannot go unnoticed.

The MFi chip version is not a setting at all: OCBM and the MFi chain support MFi 2.0 through 3.0 and are not specific to
one variant. Measured so far: CCPA bench unit 2.0C (945 B certificate, 128-byte RSA signature); C2Air 3.x (608 B
certificate, 64-byte ECDSA signature); future SBCs expected 3.0. Whether a 3.x chip accepts the 20-byte SHA-1
digest the MFi-SAP paths produce, and whether it uses the 2.0C register map, is **unverified**. This selection is
configuration, not new box code (owner, 2026-08-10 "dumb box" directive).

### Chip users

Five code paths drive the chip: wired `box/iap2d`; `btd`'s `crates/vendor/wireless/src/mfi_local.rs`;
`crates/vendor/mfi-i2c-local/` (the receiver's AirPlay-tunnel handshake); carplayd's `LocalMfiSigner`
(`box/carplayd/src/main.rs`); and ocbmd's `CH_MFI` handler (`box/ocbmd/src/main.rs`, `fn handle_mfi`), which serves
cert/sign to the host app over OCBM. `box/mfid` also opens the chip, to serve remote hosts. `LocalMfiSigner` is the
box implementation of the `MfiSigner` trait (`crates/vendor/mfi/src/auth_client.rs`) that the MFi-SAP server
(`crates/vendor/mfi/src/sap.rs`) calls; gm_ccpa's `RemoteMfiSigner` (`host/gm_ccpa/native/carplay-jni/src/lib.rs`)
implements it by relaying to ocbmd `CH_MFI`. Every path forwards the phone's challenge to the coprocessor and returns
the chip's own signed response; none implements the crypto. Every cert/sign transaction serialises on
`/tmp/carplay_mfi.lock`. No path calls Carlinkit's `ncm_carplayd` auth service; there is no client for it and no
`mfi.rs`.

**Hardware protocol detection (2026-11-27).** Local chip clients read the authentication
protocol major at register `0x02`. Major 2 uses a 20-byte SHA-1 digest and an RSA response.
Major 3 uses a 32-byte SHA-256 digest, fixed challenge length and a 64-byte P-256 response.
The local signer rejects other major versions and incompatible digest lengths. `CH_MFI`
keeps its existing request and response framing. MFi-SAP v1 selects the transcript hash
using the compact certificate format (up to 640 bytes), as observed in Xcode's CarPlay
Simulator. Its X25519 exchange and AES derivation are unchanged.

**AuthV3 test signer (`OCBM_MFI_TEST_SIGNER`).** Set the variable in the environment of
each daemon under test to the absolute path of the executable. `ocbmd` uses it for
`CH_MFI`, `btd` for Bluetooth iAP2, `carplayd` for MFi-SAP and its iAP2 tunnel, and
`airplayd` for AirPlay-only MFi-SAP. For a wireless CarPlay test set the same signer for
`btd` and `carplayd` so both present the same identity. The executable implements
`cert` and `sign <64 hex characters>` and returns raw PKCS#7 bytes and a 64-byte
P-256 signature. MFi-SAP requires a compact certificate. Unset the variable to use the
normal hardware path. The MFI1 remote transport continues to support its existing
20-byte requests. On 2026-11-27 a fresh wireless CarPlay pairing on the CCPA with the macOS
Host app verified the AuthV3 executable. The iPhone accepted Bluetooth iAP2 and tunneled
iAP2 authentication, AirPlay MFi-SAP completed, and the app received its first video frame.
End-to-end tests with a physical 3.x coprocessor and AirPlay-only mode remain open.

In the macOS Host app, use **Settings → Adapter → MFi Authentication → Use AuthV3 test signer**
and save. The app waits for `CAP_MFI_TEST_SIGNER` from the adapter before requesting the
binary. The selection applies to `CH_MFI` and projection daemons for that subscription.
Leave the toggle off for hardware. A saved change during active CarPlay applies after
reconnect. The box reads the executable from `/opt/ocbm/bin/authv3-sign`. A direct
push lasts until reboot. The bench box restores its locally provisioned signer from
its flash-backed overlay. See the [signer build and installation guide](../../box/software-authv3/README.md)
for temporary and persistent installation.
With the app closed, `ocbm-host mfi 1314 2d00 --test-signer` checks the staged
binary through `CH_MFI` and clears its subscription after the probe.

The [GM head-unit app](../../host/gm_ccpa/README.md) uses the external-AP bridge
role. Its receiver and iAP2 tunnel use the box over `CH_MFI` while the head unit
owns Wi-Fi and projection. Its AuthV3 selection is for a signer installed on the
box, with hardware MFi as the default.

`gm_ccpa`'s second, selectable mode (`AppMode.BT_DIRECT`, experimental) is a different, unrelated use of the
same `box/software-authv3/rust-signer` project: that mode's signer is a PIE binary (the `android-x86_64`
target) bundled *inside the APK itself* and invoked as a local subprocess (`cert`, `sign <64 hex>`); no box,
no OCBM, no `CARPLAY_MFI_ADDR` and no `/opt/ocbm/bin/authv3-sign` are involved. Do not conflate the two: one
is a box-installed test signer reached over `CH_MFI` for the app's default mode, the other is an
app-bundled signer for its no-box mode. See `host/gm_ccpa/docs/04_SYSTEM_MODEL.md` and
`host/gm_ccpa/docs/14_GM_BT_OPEN_TEST.md`.
An arm64 Android Automotive emulator with the CCPA passed USB claim, subscription,
hardware MFi and AuthV3 certificate/signature probes, and Bluetooth Wi-Fi
configuration replies. A fresh iPhone pair with AuthV3 selected also reached
Bluetooth iAP2 `AuthenticationSucceeded` before the box returned Wi-Fi
configuration. The emulator used placeholder hotspot configuration and the test
stopped at handoff. GM hotspot association and receiver authentication after
handoff require a head-unit test.

**Remote path (`CARPLAY_MFI_ADDR`).** Opt-in, for the light-tested non-CCPA hosts of R2. When it is set, three chip
users (`mfi_local.rs`, `LocalMfiSigner`, `mfi-i2c-local`) send cert/sign over TCP (`MFI1`) to `box/mfid` on a
chip-bearing CCPA instead of touching local I2C; `iap2d` and ocbmd `CH_MFI` stay local. The session host then has no
coprocessor of its own and the CCPA is an MFi oracle over USB-NCM. `crates/mfi-wire` (the `MFI1` framing and the
blocking client) is therefore a shared library linked into production crates, not a test artifact. `box/mfid` is
staged to `/tmp` and installed by nothing (`tools/run_mfid.sh`); `host/mfi-probe` is its host-side exerciser. With
`CARPLAY_MFI_ADDR` unset the local-I2C path is byte-for-byte unchanged: the remote path is additive.
