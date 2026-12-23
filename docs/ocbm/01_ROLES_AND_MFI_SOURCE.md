# 01 — Roles, boards and MFi source

> **STATUS:** CURRENT

Vocabulary: **CCPA** means only the Carlinkit CPC200-CCPA box family (every unit an NXP i.MX SoC, ARMv7, differing
Wi-Fi/BT radios). **C2Air** is a different box (Allwinner V821, rv32; one unit). Neither is a variant of the other,
and the Pi / Orange Pi ports are not CCPA variants.

## Projection support and hardware requirements

This section owns the support statement. Other documents link here. A limit stated elsewhere for one board, image or
app applies only to that board, image or app.

**Full stack.** A box (CCPA or SBC) terminates the phone side, including Bluetooth, WLAN and MFi. The host app decodes
and renders. OCBM links the two over a USB bulk tunnel.

**Partial use.** Where the host hardware (a PC or another SBC) lacks only some of this, the host uses only that part
of the box (MFi, Bluetooth, or both) and does the rest itself. This is a run-time choice of what the host uses, not of
what is installed. In every arrangement below the box carries the complete OCBM set
(`baseline/common/shared/ocbm-set`). A box with only some OCBM parts installed is INCOMPLETE and must not be
distributed.

| Arrangement | The box supplies | Implementation recorded in this repo |
|---|---|---|
| Full stack | the whole phone side; the host renders | macOS app, `CarlinkAndroid` `:app` |
| MFi and Bluetooth | MFi and the Bluetooth radio, over OCBM; media bypasses the box | `host/gm_ccpa`'s default mode (`AppMode.OCBM`) |
| MFi only | MFi, over `mfid` (TCP on USB-NCM, not OCBM) | Pi 4 AAOS and Linux workstation (light testing; the Pi 4 AAOS run path now refuses, see [Boards](#boards)) |
| MFi only, over OCBM | MFi, through `CH_MFI` | `ocbm-host mfi` probes it; `gm_ccpa` uses `CH_MFI` as part of its default MFi-and-Bluetooth mode |
| Bluetooth only | the Bluetooth radio | none identified (supported role per the owner, 2026-11-27) |
| None: the host drives its own Bluetooth and does MFi itself | nothing | `host/gm_ccpa`'s second, selectable mode (`AppMode.BT_DIRECT`, marked experimental/testing in its UI): the host uses the vehicle radio's own Bluetooth adapter (RFCOMM/SDP listeners on the real iAP2 UUIDs) and a bundled native signer for MFi; no CCPA, no OCBM, no `CH_MFI`. Device-proven reaching a full CarPlay session with a self-generated test credential. See [`host/gm_ccpa/docs/04_SYSTEM_MODEL.md`](../../host/gm_ccpa/docs/04_SYSTEM_MODEL.md) and [`host/gm_ccpa/docs/14_GM_BT_OPEN_TEST.md`](../../host/gm_ccpa/docs/14_GM_BT_OPEN_TEST.md) |

**The full OCBM stack supports wired and wireless CarPlay and Android Auto.**

- With a box running that stack, the macOS and `CarlinkAndroid` (AAOS) host apps support wired and wireless CarPlay.
- Android Auto also needs a head-unit engine in the host app. The macOS app has one. The in-tree
  `host/CarlinkAndroid` `:app` has one too (package `com.carlink.aa`); it pushes `android_auto: true` only when its
  head-unit credential is present (`AaTls.credentialPresent`), else `android_auto: false`.
- `:app` has been tested on the full stack but is not the primary test environment (owner, 2026-11-27). It may lag
  the macOS app and need code updates.
- The protocol covers both connection methods and most main features of both projection types. It also supports
  AirPlay mirroring, given a host app that implements it.

The hosting hardware (CCPA, SBC, PC or similar) sets the limits:

| Mode | The phone-facing hardware needs |
|---|---|
| Wired CarPlay | a USB port that can switch roles (host, then device/gadget), and MFi |
| Wired Android Auto | a USB host port for the AOAP accessory switch; no MFi |
| Wireless CarPlay | MFi, Bluetooth and WLAN |
| Wireless Android Auto | Bluetooth and WLAN; no MFi |
| AirPlay mirroring ([experimental](02_AIRPLAY_ONLY_MODE.md)) | WLAN (the box's AP) and MFi; no Bluetooth. Host support today: the macOS AirPlay Test Host and `ocbm-host airplay` |

Bluetooth, WLAN and MFi can be split between devices in some setups: `host/gm_ccpa` uses the vehicle's hotspot, and a
chipless SBC can use a CCPA's chip ([MFi source](#mfi-source-a-documentation-model-not-a-config-key-that-code-reads)).
`gm_ccpa` is wireless CarPlay only by design; that is the app's scope, not a limit of OCBM. Within that scope its
feature support is similar to or on par with the other hosts, bounded by what AAOS on the GM radio (gminfo) allows (owner,
2026-11-27).

### Wired CarPlay on a CCPA, SBC or Pi

The USB role order is the same on a CCPA and on an SBC/Pi (owner, 2026-11-27: tested on SBC/Pi):

1. The accessory's phone-facing port starts as USB **host**; the iPhone is the **device**.
2. The accessory sends Apple's `0x51` role-switch request to the iPhone.
3. The iPhone becomes USB **host**, and the accessory switches that port to **device (gadget)** mode, presenting
   its iAP2 and NCM functions (on the CCPA, the vendor Android gadget's `iap2,ncm`).

The port must change role at run time; a port fixed in one role is not enough. The commands in
[../carplay/07_PHONE_SIDE.md](../carplay/07_PHONE_SIDE.md) are CCPA-specific (`ci_hdrc.0`, vendor Android gadget,
`/dev/android_iap2`); do not assume they carry over to another kernel. The SBC/Pi port-switching method, kernel and
device-tree settings, tested models and `iap2d` transport are not yet recorded here
([open item](../ops/04_OPEN_ITEMS.md)).

**SBC/Pi power.** On many boards the gadget-capable port is also the usual power input. With that port connected to the
iPhone, power the board another way, for example through the GPIO header.

**Number of data ports.** The requirement above is for the phone-facing port. A box that also serves a separate OCBM
host over USB needs a second, device-mode port for that link, as the CCPA has.

## Three roles

| Role | What runs where | Hardware today | Code that serves it |
|---|---|---|---|
| **R1. Replacement-firmware box** | Full OCBM stack as the box's own userspace (and, with `baseline/`, its own mainline kernel/rootfs) | CCPA family; C2Air V821 (rv32, one unit, personal reference) | box daemons + a board directory + `baseline/` (CCPA only) |
| **R2. CCPA as peripheral** | The CCPA supplies MFi (for `host/gm_ccpa` also the Bluetooth radio); the session runs on another computer | Pi 4 AAOS and a Linux workstation (MFi from a CCPA via `mfid`, own radios); GM radio AAOS (`host/gm_ccpa`) | `mfid`, `mfi-wire`, `ocbmd` `CH_MFI` / `btd` on the CCPA; the SBC or app on the other side |
| **R3. Host apps and clients** | Decode/render, UI, vehicle profile; speak OCBM to a box | macOS app, Android/AAOS app suite, gm_ccpa app, CLI tools | `host/**` |

R1 on a non-Carlinkit SBC is less developed in this repository, with or without a local MFi I2C chip; the MFi version
is not assumed. The Pi Zero 2 W record here is bring-up only; [projection
support](#projection-support-and-hardware-requirements) lists what the owner has tested. Adding a board is a directory
plus a `board.env`, not a restructure.

## Boards

`ccpa-imx6ul`, `c2air-v821b`, `rpi4-aaos`, `rpi-zero2w`; later `opi-*`. `baseline/arm-imx6ul/board.env` is the first
real `board.env` (key `BOARD=arm-imx6ul` is not renamed).

| Board | Directory | SoC | Status |
|---|---|---|---|
| CCPA (i.MX6UL class) | `boards/ccpa-imx6ul/` (`rootfs/`, `overlay/`, `tools/`; the stock dumps are in `stock/`); the board-independent daemons are in `box/` | NXP i.MX, ARMv7 | production target |
| C2Air V821B | `boards/c2air-v821b/` | Allwinner V821, rv32 | separate box, one unit; install/run paths refuse until a complete OCBM set exists for it (Rule #1, owner 2026-11-30) |
| Raspberry Pi 4 + AAOS | `boards/rpi4-aaos/` | BCM2711 | light testing, CCPA as MFi source; AAOS install/run paths refuse until a complete OCBM set exists for it (Rule #1, owner 2026-11-30) |
| Raspberry Pi Zero 2 W | `boards/rpi-zero2w/` | BCM2710A1 | bring-up only |

MFi chip version is not assumed (CCPA 2.0C, C2Air 3.x, future SBCs 3.0).

## MFi source (a documentation model, not a config key that code reads)

| Value | Meaning |
|---|---|
| `local-i2c` | chip on `/dev/i2c-1@0x11`, serialised on `/tmp/carplay_mfi.lock` (`iap2d`, `mfi_local.rs`, `LocalMfiSigner`, `mfi-i2c-local`, ocbmd `CH_MFI`) |
| `remote-mfid` | TCP `MFI1` to `mfid` on a chip-bearing CCPA via `CARPLAY_MFI_ADDR` |
| `host-provided` | the host app relays cert/sign over OCBM `CH_MFI` (gm_ccpa uses this arrangement from the app side) |
| `none` | not implemented. With `CARPLAY_MFI_ADDR` unset the daemons attempt local I2C and fail if no chip is present; there is no explicit refusal state (`crates/mfi-wire/src/lib.rs` `ADDR_ENV`, `crates/vendor/wireless/src/mfi_local.rs` `REMOTE_ADDR_ENV`) |

Two runtime selectors exist in code: `CARPLAY_MFI_ADDR` (set: remote `mfid`; unset: local `/dev/i2c-1`) and the
AuthV3 test signer (`OCBM_MFI_TEST_SIGNER` per daemon; for ocbmd `CH_MFI` also `mfi_test_signer: true` in the
SUBSCRIBE YAML, which uses `/opt/ocbm/bin/authv3-sign`). The test signer takes precedence where both are set. The keys
`OCBM_ROLES`, `MFI_SOURCE`, `MFI_CHIP` and `TARGET_TRIPLE` in `baseline/arm-imx6ul/board.env` (decided 2026-11-02)
are **declarative metadata**: no daemon or installer reads them. Only `MFI_SOURCE` has a consumer, the value check in
`baseline/common/tools/selftest.sh`, which catches typos; `OCBM_ROLES`, `MFI_CHIP` and `TARGET_TRIPLE` are read by
nothing.

The MFi chip version is not a setting. OCBM and the MFi chain support MFi 2.0 through 3.0 and are not specific to one
variant. Measured:

- CCPA bench unit: 2.0C (945 B certificate, 128-byte RSA signature).
- C2Air: 3.x (608 B certificate, 64-byte ECDSA signature).
- Future SBCs: 3.0 expected.

3.x chips are driven with the AuthV3 profile: local clients read the protocol major at register `0x02`, send a fixed
32-byte SHA-256 challenge without writing register `0x20`, read the certificate from paged registers `0x31`+, and
require a 64-byte signature; MFi-SAP selects SHA-256 for a compact certificate. Hardware MFi 3.0 on the C2Air was
verified by a macOS validation with a fresh iPhone pairing (`boards/c2air-v821b/README.md`). This selection is configuration, not new box code (owner, 2026-08-10 "dumb box" directive).

### Chip users

Five code paths drive the chip:

| Path | Location | Purpose |
|---|---|---|
| `iap2d` | `box/iap2d` | wired iAP2 |
| `mfi_local.rs` | `btd`'s `crates/vendor/wireless/src/mfi_local.rs` | Bluetooth iAP2 |
| `mfi-i2c-local` | `crates/vendor/mfi-i2c-local/` | the receiver's AirPlay-tunnel handshake |
| `LocalMfiSigner` | carplayd, `box/carplayd/src/main.rs` | MFi-SAP |
| `CH_MFI` handler | ocbmd, `box/ocbmd/src/main.rs`, `fn handle_mfi` | serves cert/sign to the host app over OCBM |

`box/mfid` also opens the chip, to serve remote hosts.

- `LocalMfiSigner` is the box implementation of the `MfiSigner` trait (`crates/vendor/mfi/src/auth_client.rs`) that
  the MFi-SAP server (`crates/vendor/mfi/src/sap.rs`) calls. gm_ccpa's `RemoteMfiSigner`
  (`host/gm_ccpa/native/carplay-jni/src/lib.rs`) implements it by relaying to ocbmd `CH_MFI`.
- Every path forwards the phone's challenge to the coprocessor and returns the chip's own signed response; none
  implements the crypto.
- Every cert/sign transaction serialises on `/tmp/carplay_mfi.lock`.
- No path calls Carlinkit's `ncm_carplayd` auth service; there is no client for it and no `mfi.rs`.

**Hardware protocol detection (2026-11-27).** Local chip clients read the authentication protocol major at register
`0x02`.

| Major | Digest | Response |
|---|---|---|
| 2 | 20-byte SHA-1 | RSA |
| 3 | 32-byte SHA-256, fixed challenge length | 64-byte P-256 |

The local signer rejects other major versions and incompatible digest lengths. `CH_MFI` keeps its existing request
and response framing. MFi-SAP v1 selects the transcript hash using the compact certificate format (up to 640 bytes),
as observed in Xcode's CarPlay Simulator. Its X25519 exchange and AES derivation are unchanged.

**AuthV3 test signer (`OCBM_MFI_TEST_SIGNER`).** Set the variable, in the environment of each daemon under test, to
the absolute path of the executable.

| Daemon | Uses the signer for |
|---|---|
| `ocbmd` | `CH_MFI` |
| `iap2d` | wired iAP2 |
| `btd` | Bluetooth iAP2 |
| `carplayd` | MFi-SAP and its iAP2 tunnel |
| `airplayd` | AirPlay-only MFi-SAP |

- For a wireless CarPlay test, set the same signer for `btd` and `carplayd` so both present the same identity.
- The executable implements `cert` and `sign <64 hex characters>` and returns raw PKCS#7 bytes and a 64-byte P-256
  signature. MFi-SAP requires a compact certificate.
- Unset the variable to use the normal hardware path.
- The MFI1 remote transport still supports its existing 20-byte requests.
- Verified 2026-11-27: a fresh wireless CarPlay pairing on the CCPA with the macOS Host app. The iPhone accepted
  Bluetooth iAP2 and tunneled iAP2 authentication, AirPlay MFi-SAP completed, and the app received its first video
  frame.
- Physical 3.x coprocessor end to end is verified (C2Air macOS validation, fresh iPhone pairing, hardware MFi 3.0).
  Open: AuthV3 in AirPlay-only mode.
- Scope: the chip paths and the AuthV3 test signer authenticate the accessory to the phone (iAP2 authentication,
  one-way MFi-SAP). Neither covers MFi4 mutual authentication, which `0x4301` param 8 `SupportsMutualAuthentication`
  declares (../carplay/02_SESSION_LIFECYCLE.md §4.5); OCBM has no mutual-authentication path (device result with param 8:
  `auth-setup FAILED: BadInput`, same section).

macOS Host app:

1. Select **Settings → Adapter → MFi Authentication → Use AuthV3 test signer** and save. Leave the toggle off for
   hardware.
2. The app waits for `CAP_MFI_TEST_SIGNER` from the adapter before requesting the binary. The selection applies to
   `CH_MFI` and projection daemons for that subscription.
3. A saved change during active CarPlay applies after reconnect.

The box reads the executable from `/opt/ocbm/bin/authv3-sign`. The signer is a private bench add-on, not part of
the OCBM set; pushing it transfers that one file and is not an OCBM install or update. A direct push lasts until reboot. The bench box
restores its locally provisioned signer from its flash-backed overlay. The [signer build and installation
guide](../../box/software-authv3/README.md) covers temporary and persistent installation. With the app closed,
`ocbm-host mfi 1314 2d00 --test-signer` checks the staged binary through `CH_MFI` and clears its subscription after
the probe.

The [GM head-unit app](../../host/gm_ccpa/README.md) uses the external-AP bridge role. Its receiver and iAP2 tunnel
use the box over `CH_MFI`; the head unit owns Wi-Fi and projection. Its AuthV3 selection is for a signer installed on
the box, with hardware MFi as the default.

`gm_ccpa`'s second, selectable mode (`AppMode.BT_DIRECT`, experimental) uses the same
`box/software-authv3/rust-signer` project differently: its signer is a PIE binary (the `android-x86_64` target)
bundled *inside the APK* and invoked as a local subprocess (`cert`, `sign <64 hex>`). No box, no OCBM, no
`CARPLAY_MFI_ADDR` and no `/opt/ocbm/bin/authv3-sign` are involved. Do not conflate the two:

| Mode | Signer | Reached via |
|---|---|---|
| default (`AppMode.OCBM`) | box-installed test signer | `CH_MFI` |
| `AppMode.BT_DIRECT` (no box) | app-bundled signer | local subprocess |

See `host/gm_ccpa/docs/04_SYSTEM_MODEL.md` and `host/gm_ccpa/docs/14_GM_BT_OPEN_TEST.md`.

Emulator result: an arm64 Android Automotive emulator with the CCPA passed USB claim, subscription, hardware MFi and
AuthV3 certificate/signature probes, and Bluetooth Wi-Fi configuration replies. A fresh iPhone pair with AuthV3
selected reached Bluetooth iAP2 `AuthenticationSucceeded` before the box returned Wi-Fi configuration. The emulator
used placeholder hotspot configuration and the test stopped at handoff. GM hotspot association and receiver
authentication after handoff require a head-unit test.

**Remote path (`CARPLAY_MFI_ADDR`).** Opt-in, for the light-tested non-CCPA hosts of R2.

- When set, three chip users (`mfi_local.rs`, `LocalMfiSigner`, `mfi-i2c-local`) send cert/sign over TCP (`MFI1`) to
  `box/mfid` on a chip-bearing CCPA instead of local I2C. `iap2d` and ocbmd `CH_MFI` stay local.
- The session host has no coprocessor of its own; the CCPA is an MFi oracle over USB-NCM.
- `crates/mfi-wire` (the `MFI1` framing and the blocking client) is a shared library linked into production crates,
  not a test artifact.
- `box/mfid` is a bring-up daemon: `tools/run_mfid.sh` stages it to `/tmp` and nothing installs it.
  `host/mfi-probe` is its host-side exerciser.
- With `CARPLAY_MFI_ADDR` unset the local-I2C path is byte-for-byte unchanged; the remote path is additive.
