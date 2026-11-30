# host/ — host-side tools

Tools and apps that run on the machine talking to the adapter — macOS, Linux and Android/AAOS.

| Path | What it is |
|---|---|
| `accbench.c` | libusb throughput benchmark for the `/dev/usb_accessory` pipe — prints the device's USB descriptors and measures IN/OUT throughput. Validated transport: VID 0x1314, IF0 class 0xFF, bulk pair enumerated, 512 MPS, **339 Mbps read / 90 Mbps write**. Endpoints on the shipped gadget: **0x81 IN / 0x01 OUT**; `ocbm-host/src/main.rs` uses these as the `(ifnum, ep_in, ep_out)` defaults and walks the interface's endpoints (`docs/carplay/00_ARCHITECTURE.md`, endpoint-address correction 2026-08-17). The original benchmark run recorded 0x83 / 0x02 on an unidentified unit: never hard-code either pair. |
| `uart_cmd.sh` | drive the box's serial root console from the host (single-fd, 115200) — send a command, capture output. Works when NCM is down / during partial boots. |
| `ocbm-host/` | the host end of the OCBM multiplexer (Rust) — claims the accessory interface, demuxes channels (IP tunnel, MFi bridge, A/V, control). Subcommands: `settime`, `echo`, `rtt`, `mfi`, `console`, `ncm` (CH_MGMT ENTER_NCM: reboots the box into USB-NCM maintenance), `ip`, `srcbench`, `sinkbench`, `bridge`, `av`, `avdec`, `session`, `setup-relay`, `push`, `pull`, and `airplay` (AirPlay-only mode with its own flag syntax, dispatched before the positional `match`; [`docs/ocbm/02_AIRPLAY_ONLY_MODE.md`](../docs/ocbm/02_AIRPLAY_ONLY_MODE.md)). `hello` is the default mode string, not a dispatch arm: every invocation sends HELLO and pushes the box clock before the `match`, and "hello" falls through it, so `ocbm-host hello` and a bare `ocbm-host` do only HELLO plus clock push. |
| `aa-headunit/` | Minimal **Android Auto head-unit client** for bench-testing the AA projection protocol against a phone's own developer head-unit server — no Carlinkit box in the loop. See [`aa-headunit/README.md`](aa-headunit/README.md). |
| `CallSim/` | **Fake phone calls** for Android Auto telephony testing — a self-managed Telecom `ConnectionService` whose calls Telecom, the dialer and gearhead treat as real. See [`CallSim/README.md`](CallSim/README.md). |
| `mfi-probe/` | Host-side exerciser for `mfid`: points at the box over USB-NCM and confirms the coprocessor answers with a real certificate and signature. The direct analogue of `CH_MFI`, minus OCBM. |
| `MacHost/` | the shipping **macOS host app** (Swift, Xcode project `carlink_macOS`) — drives **both CarPlay and Android Auto**: decrypts + decodes/renders the forward-encrypted A/V, input uplink, metadata, and app-driven SETUP (both transports). The OCBM reimplementation of the legacy riddlebox-firmware "Carlink macOS" app. See [`MacHost/HOSTAPP.md`](MacHost/HOSTAPP.md). |
| `gm_ccpa/` | **Wireless CarPlay as an unprivileged AAOS app** on a 2024 Silverado (GM Info 3.7, API 32). The phone streams over the **vehicle's own hotspot**; the app uses the adapter only as the Bluetooth radio and the MFi coprocessor, and carries no media through it (the adapter still runs the complete OCBM set). Device-proven end to end — pairing, HEVC 2400x960 hardware decode, audio, touch, drive-restricted UI and day/night. See [`gm_ccpa/README.md`](gm_ccpa/README.md). |
| `CarlinkAndroid/` | the **AAOS head-unit host app** (Kotlin) for GM gminfo3.7 — full OCBM, wired and wireless CarPlay, and Android Auto through its own AA engine (`com.carlink.aa`; advertises `android_auto` only when its build carries the AA head-unit credential; [requirements](../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#projection-support-and-hardware-requirements)). A graft of `carlink_native_personal` (UI/media), `gm_ccpa/` (head-unit-proven OCBM + HEVC/AAC renderers) and new seam/decrypt code. See [`CarlinkAndroid/OCBMANDROID.md`](CarlinkAndroid/OCBMANDROID.md). |

## Build

```
# accbench (macOS/Linux, needs libusb):
clang accbench.c -o accbench -I/opt/homebrew/include -L/opt/homebrew/lib -lusb-1.0
DYLD_LIBRARY_PATH=/opt/homebrew/lib ./accbench info 1314        # dump descriptors
./accbench read 1314 2d00 6 262144                              # bulk-IN throughput (2d00 = OCBM accessory; 1520/1521 are the stock Carlinkit firmware ids, not the OCBM accessory)
```

## Implemented

`ocbm-host/` provides:
- the host OCBM multiplexer client (claims the accessory interface, demuxes IP tunnel / MFi bridge /
  A/V / control).
- the `ocbm-rescue` role is `ocbm-host console` — `MODE_SELECT { CONSOLE }` bridging a root PTY
  over the bulk pipe (no NCM/WiFi needed). See [`../docs/ops/01_RECOVERY.md`](../docs/ops/01_RECOVERY.md).

## Requirements

- An **iPhone**, and an active **Apple Developer Program membership** for the licensed CarPlay SDK
  material the protocol work is checked against.
- A **Mac with Xcode** to build the host app, or an AAOS head unit for the Android one.

## Getting started

| Step | Where |
|---|---|
| Run the macOS host app | Xcode project at `host/MacHost/carlink_macOS` — [`docs/host/00_MACOS_HOST_APP.md`](../docs/host/00_MACOS_HOST_APP.md) |

## One protocol definition

`crates/ocbm-proto` is canonical and `tools/proto_check.py` verifies
every client against it — the Swift client and both Kotlin clients (CarlinkAndroid, gm_ccpa), all
in-tree, with no arguments. A value that disagrees is an error; a constant a client has not defined is a gap, and an
error only for channels, `CT_*` opcodes and frame flags.

## gm_ccpa in this tree

**In-tree, not a sibling.** `host/gm_ccpa/` is a different architecture — wireless CarPlay as an
unprivileged AAOS app that uses the adapter (complete OCBM set installed) only as the Bluetooth radio and the MFi coprocessor. Its `carplay-jni` takes
`receiver`, `pairing` and `mfi` as cargo path deps; its `OcbmProto.kt` is its own file (forked from the CarlinkAndroid copy), verified by `tools/proto_check.py` against
`crates/ocbm-proto`. Its app-level code is its own.
