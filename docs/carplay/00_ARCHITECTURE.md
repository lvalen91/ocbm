# Architecture, vision and transport

> **STATUS:** CURRENT · single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs 00, 01, 03 (originals in git history and in the 2026-08-31 backup). Correct this file in place; do not add a sibling.

**Contents:** what this project is → the box/host split → the USB/NCM transport layer.

## Vision — what this is and why

### The problem

The Carlinkit CPC200-CCPA runs **stock, feature-limited firmware**. Its projection stack (riddleBox)
uses an **old CarPlay SDK** (Apple AccessorySDK R14G17, ~2017), advertises a 2017-era capability set
to the iPhone, and **strips** most iAP2/AirPlay data before it reaches the host over a vendor-specific
`0x55AA55AA` USB-bulk wrapper. Modern CarPlay features (HEVC video, the wireless/buffered audio
formats, alt/cluster screens, enhanced Siri, vehicle state, …) are either never negotiated or discarded.

Community efforts are blocked by (1) the **closed-source box software** and (2) the **restricted old
SDK**. No open, dongle-free, non-Apple-hardware CarPlay receiver has shipped. The one public working
example requires a modified (jailbroken) Apple device, which this project does not use; every other
approach needs a **custom PCB or a soldered MFi chip**. The community consensus is that a **genuine
Apple MFi coprocessor** (real silicon, not software) is required.

### What this is

`ocbm` is an **open-source, Rust-first userspace** that replaces riddleBox and reuses the parts that
cannot be replaced:

- the adapter's **radios** (WLAN/BT) and its onboard **genuine MFi coprocessor**
  (on the CCPA: MFi 2.0C, `/dev/i2c-1` @ 0x11), used as an authorized accessory as Apple's program intends;
- the **factory vendor boot stack**: HAB-signed U-Boot 2015.04 (fixed firmware, never written: env-block erase only) +
  kernel 3.14.52 (first 192 KB per-chip DCP-encrypted). This userspace leaves both untouched. The kernel
  is replaceable through U-Boot's staging path as a separate track, `baseline/` (owner decision
  2026-10-20).

Everything above the kernel is open: a new bulk transport (**OCBM**), the CarPlay receiver, the MFi
authentication bridge, and the radio/link glue. The result is **open, current-iOS, full-featured
CarPlay on the real hardware**, with no phone modification, custom PCB, or soldered chip.

It is a **firmware + host-app pair**: the adapter (open userspace) and a host app that **claims the
adapter as a USB device**, the isolated-USB-claim model of the original `carlink_macOS`. The host OS is
never presented a network interface.

Design principle: **future-proofing by split**.

- The adapter owns only what is *hardware-bound or permanently-stable mechanics*: the iAP2 link, MFi
  auth (2.0C on the CCPA), and AirPlay pairing/key-derivation.
- The **host app owns everything configurable**: any parameter capable of multiple values, even ones
  stable across SDK versions, authored app-side and pushed to the adapter at init. It also owns the
  parts Apple changes between SDK versions (the SETUP negotiation, codecs/HEVC, decode, UI).

A new CarPlay feature is therefore a host-app change with little or no adapter change
(docs/carplay/04_CAPABILITIES_AND_CONFIG.md).

### What this is NOT

- **Not** a bootloader/kernel replacement. The boot ROM verifies U-Boot (HAB), which is never written
  (env-block erase only). The OCBM userspace runs on the stock kernel, entirely above it. Kernel
  replacement is the separate `baseline/` track: only the kernel's first 192 KB are OTPMK-encrypted,
  and U-Boot re-encrypts a staged head.
- **Not** a from-scratch MFi implementation. Software-only MFi does not authenticate to iOS;
  this drives the on-board genuine coprocessor.
- **Not** a modification of anything on the iPhone.

### Why it meets the community goal

It uses the **real MFi silicon**, the only approach the field found viable, inside fully open
userspace with a modern, unrestricted stack, at the **lowest invasiveness of any known approach**:

1. Obtain a root shell on the developer's own unit: the stock firmware's telnet/SSH login has no
   password set and involves no keys or certificates, over the local USB-NCM link; or use an SPI
   programmer.
2. Install the open userspace (the complete OCBM set).

See [`../ops/01_RECOVERY.md`](../ops/01_RECOVERY.md) for the install/recovery model; the sections
below describe how the pieces fit.

### Hardware and roles

Two boards are targeted. The same box-side code serves three roles.

| | CCPA (CPC200-CCPA) | C2Air |
|---|---|---|
| SoC | NXP i.MX family, ARMv7; radios differ per unit | Allwinner V821B, rv32 |
| MFi chip | 2.0C (128-byte RSA signature) | 3.x (version 0x07, 64-byte ECDSA) |
| Flash | three parts: U-Boot, kernel, rootfs | SPI NOR |
| Recovery | none: no FEL, no U-Boot console. A firmware brick is permanent unless an SPI programmer is used, or a kernel-initramfs recovery boot is installed (`baseline/`) | a power-on button enters FEL, which can rewrite the whole SPI NOR over USB |
| Units | primary OCBM target; most OCBM work done here | the owner has one unit; risky work is acceptable |
| OCBM status | shipped path | runs the complete OCBM set on the mainline baseline (Linux 7.2.15) since 2026-12-01; wireless CarPlay and wireless Android Auto tested (`docs/boards/05_C2AIR_BASELINE.md`). Before it: a staged-parts-only run on Linux 7.2.13 (2026-11-28/29). An earlier stock-firmware-based bench trial (2026-08-17; staged parts only, an incomplete install, not a supported configuration) is recorded in `boards/c2air-v821b/README.md` |

Roles:

1. **Full OCBM stack on a replacement box.** The CCPA or the C2Air carries the complete OCBM set
   (`baseline/common/shared/ocbm-set`: `ocbmd`, `iap2d`, `carplayd`, `btd`, `aa-bridge`, `airplayd`,
   `iap_role_switch` and the supervisor/radio scripts, the same set on every board). A host app (macOS
   or Android) claims it over USB. A part a board cannot use is still installed and reports itself
   unsupported at run time.
2. **MFi source only.** A CCPA in NCM mode serves cert/sign to another host over the opt-in remote
   path (`CARPLAY_MFI_ADDR`, `box/mfid`, `crates/mfi-wire`). A Raspberry Pi 4 running an AAOS build and
   a Linux workstation each reached full CarPlay A/V streaming this way, using their own radios; the
   CCPA was used only for MFi. Pi 4 AAOS install/run paths refuse until a complete OCBM set exists for
   it (owner decision 2026-11-30). In the GM radio setup (`host/gm_ccpa`, AAOS) the CCPA is both the
   Bluetooth radio and the MFi provider.
3. **Host apps:** the macOS app and the Android (AAOS) app. The code is portable to other SBCs, with
   or without a local MFi chip; a future authorized SBC would carry a 3.0 chip. OCBM is MFi-version
   agnostic by intent.

Origin: the earlier carplayd / ncm_carplayd project (the receiver crates under `crates/vendor` were imported 2026-07-13).

**USB function selection:**

- A box presents one function at a time, OCBM or NCM, never both (bandwidth and CPU).
- Default: OCBM if installed, else NCM. A runtime shell switch to NCM exists; a reboot reverts it. A
  trigger file may select otherwise.
- IDs: OCBM is `1314:2d00`. NCM currently enumerates `1314:1520`, the stock NCM identity (the baseline
  image: `USB_NCM_PID` in `baseline/common/usb-ids.conf`). A distinct NCM PID `1314:2d10` is decided
  but not implemented in any repo code (comments in `USBDeviceManager.swift` and `UsbGrantProbe.kt`).

---

## Architecture — the box/host split

### The layering: open userspace on a fixed vendor floor

```
┌───────────────────────────────────────────────────────────────┐
│  OPEN USERSPACE (this project)                                 │
│   • OCBM bulk transport daemon  (owns /dev/usb_accessory)      │
│   • CarPlay receiver  (receiver_core, Rust)                    │
│   • MFi authentication bridge  (/dev/i2c-1 @ 0x11)                            │
│   • radio/link glue  (BT/iAP2, Wi-Fi SoftAP, handover, bridge) │
├───────────────────────────────────────────────────────────────┤
│  VENDOR FLOOR (treated as firmware — out of scope here)        │
│   • kernel 3.14.52  (stock default; NOT frozen, see baseline/) │
│   • U-Boot 2015.04  (HAB-signed, fixed; env-block erase only)  │
└───────────────────────────────────────────────────────────────┘
```

Working above the fixed vendor floor means no kernel-level USB-gadget flexibility (no
configfs/gadgetfs/usable functionfs). Development is confined to the kernel's **existing gadget
function set**; the `f_accessory` (bulk) and `f_ncm` functions cover what is needed. Nothing that
defines the CCPA's behavior lives below userspace. The mainline `baseline/` kernel has configfs and
FunctionFS instead; there `ocbm-accessory` serves `/dev/usb_accessory` to `ocbmd` (`baseline/README.md`
§2.8).

### The committed model: split by configurability (docs/carplay/04_CAPABILITIES_AND_CONFIG.md), not by transport

> **SUPERSEDES the earlier "Model A passthrough vs Model B decode-on-adapter" framing.** The
> canonical statement is `box/README.md` §Architecture in brief; this section is the architecture-doc
> detail. Reasoning: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-01-1`.

CarPlay divides into a **hardware-bound / permanently-stable-mechanics** layer and a **configurable /
evolving** layer. Per docs/carplay/04_CAPABILITIES_AND_CONFIG.md the axis is
configurable-vs-hardware-bound, not stable-vs-evolving: a value that is stable in the protocol but
*capable of multiple values* is app-side. Box placement is **earned, never designed-in**: app-driven
first, moved to the box only after a measured failure plus owner approval (the
docs/carplay/04_CAPABILITIES_AND_CONFIG.md placement test).

#### The adapter owns the STABLE crypto foundation (autonomously)

- iAP2 accessory handshake (phone-facing USB/BT), **MFi auth on the local chip** (`iap2d`; 2.0C on the CCPA).
- AirPlay **pair-setup / pair-verify** on the adapter's real `ncm0` interface (ordinary kernel
  sockets), using the MFi chip, deriving the **ChaCha20 session key(s)**.
- Hands the host app the **ephemeral session key** (a per-connection token) and **forwards the
  encrypted A/V untouched** over OCBM. The adapter never decodes and, in the committed design,
  need not decrypt the A/V lanes.

The box is not transparent above pairing. It also:

- parses and answers RTSP SETUP phase 1/2, including the `enabledFeatures` echo (`receiver::session`);
- parses the encrypted `/command` event channel (`events.rs`);
- parses iAP2 metadata TLVs and relays JSON to the host (`crates/vendor/metadata/*` → the :9004 seam);
- decrypts the type-130 DataStream (`session.rs`, `datastream.rs`).

These are EARNED box placements under docs/carplay/04_CAPABILITIES_AND_CONFIG.md: hardware-bound, or
not yet migrated to the app.

The OCBM transport carries either MFi signature format. The box's local authentication code detects
protocol majors 2 and 3 and uses the corresponding digest and signature formats. The CCPA's 2.0C
path is exercised end to end. On the C2Air, bench trials verified the OCBM relay, and a macOS
validation with a fresh iPhone pairing verified hardware MFi 3.0 (`boards/c2air-v821b/README.md`). See
[MFi sources](../ocbm/01_ROLES_AND_MFI_SOURCE.md).

#### The host app owns the EVOLVING session (where SDK changes live)

- Claims the accessory over USB (no OS interface) and decrypts the A/V with the adapter-provided key.
- **Drives the post-pairing SETUP negotiation** (codecs/HEVC, resolution, screens, audio formats,
  features — see README §7), decodes HEVC (VideoToolbox), renders, and forwards touch back.
- Holds the YAML config (single source of truth) and pushes the adapter-relevant subset down over OCBM.

#### Crypto-coupling, resolved

Whoever completes `pair-verify` holds the ChaCha20 keys. The adapter does pair-verify (it holds the
MFi chip), derives the keys, then **hands the app the ephemeral session key** so the app can decrypt
the A/V the adapter forwards untouched. The **MFi private key never leaves the chip**; only the
derived, throwaway session key crosses the link. The app therefore decrypts without the adapter
decrypting or stripping. "No stripping" is structural: the adapter code is open and forwards
everything.

### Component map

| Component | Box (armv7, stable) | Host app (evolving) |
|---|---|---|
| OCBM transport daemon (`ocbmd`, owns `/dev/usb_accessory`) | ✔ | ✔ client |
| iAP2 handshake + MFi auth (`iap2d`, `/dev/i2c-1 @0x11`) | ✔ link mechanics + MFi; **still compiles** the message-id tables, field selectors and param 30 | pushes the metadata **tier word + skip names** and (wired arm only) param-20 vehicle identity as config; gets events — see docs/carplay/04_CAPABILITIES_AND_CONFIG.md §2a for what is and is not app-driven today |
| BT/iAP2 link + Wi-Fi SoftAP + handover | ✔ radios + link mechanics | pushes wireless credentials/config (docs/carplay/04_CAPABILITIES_AND_CONFIG.md) |
| AirPlay pair-setup/verify + ChaCha20 key derivation (`receiver_core` pairing path, on `ncm0`) | ✔ | — |
| Encrypted A/V forward + session-key handoff | ✔ | receives |
| SETUP negotiation (RTSP/codecs/resolution/features) | plumbing/relay only; box answer is the sticky fallback | ✔ drives on the macOS host (`appDrivenSetup` ON, both transports, `SettingsWindow.swift:589`); the Android host does NOT (`appDrivenSetup = false`, `VehicleConfigYaml.kt:77`), so Android sessions use the box-driven answer |
| Decrypt + decode (HEVC) + render + UI + input | — | ✔ |
| YAML config (source of truth) | receives subset | ✔ owns |

The radio-bound, MFi and pairing *mechanics* always stay on the adapter (hardware-bound). Their
configurable content (wireless credentials, identification/declaration content, every multi-valued
parameter) is app-authored and pushed at init (docs/carplay/04_CAPABILITIES_AND_CONFIG.md). The
evolving SETUP, decode and UI live in the app.

> **Status (2026-07-10):** the adapter half is built and hardware-validated end to end: iAP2/MFi →
> pairing/key-derivation → **encrypted A/V forward + session-key handoff** (0-failure host-side decrypt),
> under a host-app-driven lifecycle (see [`../carplay/02_SESSION_LIFECYCLE.md`](../carplay/02_SESSION_LIFECYCLE.md)) and a
> hardening pass that confirmed the crypto/protocol byte-for-byte against Apple's `CarPlaySDK`. The
> **host app** column (decrypt + decode/render + input uplink) is IMPLEMENTED **twice**:
>
> - the macOS app `host/MacHost/carlink_macOS` (per-lane ChaCha20-Poly1305 decrypt, dual-lane
>   decode/render, input uplink);
> - for a GM AAOS head unit, `host/CarlinkAndroid` module `:app` (`zeno.carlink.ocbm`), which claims
>   the same USB/OCBM transport and is the product for adapter-bridged CarPlay on AAOS.
>
> The Rust `ocbm-host avdec` receiver is a validation/debug tool, not a stand-in for either. See
> `../ops/04_OPEN_ITEMS.md`.
>
> **The Android host app integrates as an ordinary third-party AAOS app, by decision (2026-09-18).**
> `android.car.CarProjectionManager` is `@SystemApi`, and every AAOS car-projection permission it
> needs (`CAR_PROJECTION`, `CAR_NAVIGATION_MANAGER`, `CAR_UX_RESTRICTIONS_CONFIGURATION`,
> `CAR_DRIVING_STATE`, …) is `signature|privileged`, confirmed unobtainable on a locked unit via
> `pm list permissions -f`. `:app` substitutes an active `MediaSession`, `Notification.CallStyle`,
> `CarAppFocusManager` and a permission-free `CarUxRestrictionsManager` listener. Cluster
> turn-by-turn video and `CH_ALT_VIDEO` on a cluster display are therefore out of reach for it.
> Detail: [`../host/01_ANDROID_AND_AAOS.md`](../host/01_ANDROID_AND_AAOS.md) and
> [`../../host/CarlinkAndroid/docs/ui-and-controls.md`](../../host/CarlinkAndroid/docs/ui-and-controls.md) "Drive state, calls, navigation focus".

### Vendored assets (CORRECTED 2026-08-10 — the previous text pointed at an archived directory and at
C daemons that no longer exist)

The former sibling `ncm_carplayd/receiver_core` is **vendored in-repo** as
`crates/vendor/{receiver, pairing, rtsp, mfi, mfi-i2c-local, iap2-core, metadata, wireless,
eld-codec}`. The original tree is archived outside the repo *(the archived `ncm_carplayd` tree; it is
not under `docs/` and not in this checkout — docs/ops/03_REFERENCE_INDEX.md)*. "Vendored" covers two
cases: eight crates are path-dependency-only (`Cargo.toml` `exclude`); `wireless` is a full workspace
member producing the shipped `btd` binary.

`rx-connect` no longer exists: the mDNS advertiser was merged into carplayd on 2026-09-08
(`box/carplayd/src/discovery.rs` module doc, the "NO rx-connect line" note in `build.sh`), and
`crates/vendor/` has no `rx-connect` directory.

First-party crates outside the vendored set:

- `crates/ocbm-proto`: the OCBM wire protocol, shared by every daemon;
- `crates/mfi-wire`;
- `crates/box-common` and `crates/bt-common`: shared protocol-neutral levers/USB helpers, split out
  when the Bluetooth binary was renamed `carplay-wireless` -> `btd` (also 2026-09-08).

The box daemons in `box/{ocbmd, carplayd, iap2d, airplayd, mfid, aa-bridge, aa-wireless}` are **all
Rust**, as is the `box/airplay-probe` bench tool. The earlier plan to keep the low-level glue in C (`../ops/00_BUILD_AND_DEPLOY.md` §"What the
size plan got right, and what it did not") was NOT taken: no C MFi bridge, C iAP2/radio glue or C
L3/NCM bridge was written, and `git ls-files 'box/*.c'` returns nothing.

The OCBM set (`baseline/common/shared/ocbm-set`, installed whole by every installer) carries six Rust
binaries (`ocbmd`, `iap2d`, `carplayd`, `btd`, `aa-bridge`, `airplayd`) plus one small C helper and the
supervisor/radio scripts. `mfid` is a bring-up instrument outside the set (staged to `/tmp`);
`aa-wireless` is a library linked into `btd`.

Daemon names: `ocbmd`, `iap2d`, `carplayd`, `btd`, `aa-bridge` (Android Auto), `airplayd` (the
AirPlay-only-mode receiver, `box/airplayd`). `rx-connect` was merged into `carplayd` on 2026-09-08.
Pre-2026-09-08 names survive as host-facing log tags in the `crates/ocbm-proto/src/lib.rs` `LOG_SRC_*`
name table: `rx-connect` (retired), and `airplayd`/`airplayd-wl`, which there label `carplayd`'s
wired/wireless logs, not the `airplayd` daemon. `carplay-wireless` was the old `btd` name.

Four C-language files are tracked outside `baseline/`, ~346 lines total (recounted 2026-10-28), all
small and peripheral to the daemons. `baseline/common/hciup/hciup.c`,
`baseline/common/ocbm-accessory/ocbm-accessory.c` (the FunctionFS relay that serves
`/dev/usb_accessory` to `ocbmd` on the mainline kernel) and `baseline/common/dropbear/localoptions.h`
are additional and belong to the separate kernel/rootfs track (see `baseline/README.md`). `git ls-files '*.c'` alone misses the `.h` file below.

- `crates/vendor/eld-codec/csrc/eld_shim.c` (101; was 75): the libfdk-aac AAC-ELD FFI shim, isolated
  so `receiver` can stay `#![forbid(unsafe_code)]` (`#![forbid(unsafe_code)]` in
  `crates/vendor/receiver/src/lib.rs`). Compiled by `eld-codec/build.rs` into `carplayd`.
- `boards/ccpa-imx6ul/tools/iap_role_switch.c` (45): a raw-usbfs `USBDEVFS_CONTROL` that issues
  Apple's `0x51` host-role switch and exits; libusb-free so it runs on the stripped appliance. **The
  one C binary in the OCBM set:**
  - Built by `build.sh` (`zig cc`, static armv7). `build.sh` always builds it; the installers refuse a
    missing artifact.
  - Part of the OCBM set (`baseline/common/shared/ocbm-set`), so every installer installs it:
    `tools/ocbm_install.sh` to `/usr/bin/iap_role_switch` on the stock layout, `tools/ocbm_overlay.sh`
    into the baseline overlay.
  - Invoked on every wired bring-up by `tools/projection_up.sh` (run by
    `tools/session_supervisor.sh`), which checks for its presence and exits 2 with an explicit "BOX
    MISCONFIGURED" line if it is absent. An install without it is INCOMPLETE and must not be
    distributed.
  - On the mainline baseline kernel, which has no Android USB gadget, it and `iap2d` are still
    installed; `projection_up.sh` exits 2 earlier with "wired CarPlay not supported on this kernel".
    The part reports itself unsupported at run time rather than being left out (`baseline/README.md`
    §7.0e). Rule #1: OCBM installs as one complete set.
- `host/MacHost/carlink_macOS/USB/USBBridge.h` (117; was 115): the macOS app's Swift bridging header,
  inline C wrappers for IOKit CFUUID macros that Swift's ClangImporter cannot bridge. Compiled by
  Xcode into the shipped app.
- `host/accbench.c` (83): host-side libusb throughput benchmark, source of the transport numbers in
  the Throughput section below. Hand-built per `host/README.md` (accbench section); `build.sh` never
  touches it.

Not in-tree but linked in: `carplayd`'s default `mic-uplink-eld` feature (owner decision: stays
default-on; the C2Air build uses `--no-default-features`, see `boards/c2air-v821b/README.md`)
statically links a cross-built **fdk-aac 2.0.3** (~840 C/C++ files) from `$FDK_AAC_PREFIX`, gitignored
under `scratchpad/fdk/`. The gitignored `reference/` and `scratchpad/` trees are third-party and not
counted here.

---

## Design decisions and rejected alternatives

Rationale, recorded so later work does not revert these decisions:

- **REJECTED — host presents an OS network interface (`utun`/`feth`+BPF/`ncm`).** Violates the
  isolated-USB-claim model. The host does everything inside the app over the claimed device.
- **REJECTED — app-side userspace TCP/IP stack (`smoltcp`) terminating raw forwarded frames.**
  Considered while the app was expected to drive pairing. With the adapter owning pairing (stable),
  the adapter terminates on its real `ncm0`, and neither side needs a userspace stack. The `CH_ETH`
  raw-frame bridge from this idea still exists and is proven; it is a **diagnostic**, not the A/V path.
- **REJECTED — the adapter strips/limits the protocol (what riddleBox did).** The adapter code is
  open and forwards everything; stripping was a closed-source Carlinkit behavior, not a constraint.
- **REJECTED — the adapter decodes A/V.** The i.MX6UL has no VPU; decode is always app-side
  (VideoToolbox). The adapter forwards encoded NALs.
- **KEPT — the adapter owns MFi + pairing + key derivation (stable), the app owns decode + evolving
  SETUP + UI + config.** This gives: MFi autonomous on the adapter; A/V untouched (the app decrypts
  with the handed-over ephemeral key); future-proofing (evolving layer app-side).

---

## Transport — USB gadget, NCM, the accessory node

Facts below are **live-verified 2026-07-08** on an A15W unit (i.MX6UL, kernel 3.14.52 armv7l), Mac
as USB host, over the host-facing gadget port, unless dated otherwise. They describe the stock
kernel's legacy gadget; the mainline baseline image presents OCBM through configfs/FunctionFS
(`ffs.ocbm`, `baseline/README.md` §2.8).

### The gadget mechanism

- Host-facing gadget = UDC **`ci_hdrc.1`**, a legacy monolithic `android_usb_accessory` gadget
  driven via sysfs `/sys/class/android_usb_accessory/android0` (`enable`, `functions`, `idVendor`,
  `idProduct`, `state`). Set a function: `echo 0 > enable; echo <funcs> > functions; echo 1 > enable`.
- `functions` is comma-separated. A space-separated list is silently accepted and leaves the list
  EMPTY. `functions` is `EBUSY` while `enable=1`.
- **A composite list is *syntactically* accepted, but `accessory,adb` does not enumerate**; see
  "Composite gadget: tested, does not work" below.
- **Fixed, kernel-compiled function set:** `f_accessory`, `f_adb`, `f_mtp`, `f_mass_storage`,
  `f_ncm`. Each exposes a misc (major 10) char device: **`f_accessory` → `/dev/usb_accessory`
  (10,56)**, `f_adb` → `/dev/android_adb` (10,57), `f_mtp` → `/dev/mtp_usb` (10,58).
- **No configfs/gadgetfs/usable functionfs.** The kernel (fixed by the vendor boot stack) cannot
  define arbitrary interfaces/endpoints, so a custom bulk transport must repurpose one of these
  existing function char-devices. `f_accessory` is the stock/proven one (`ARMadb-driver` opened
  `/dev/usb_accessory`).

### Accessory-mode descriptors

| Field | Value |
|---|---|
| VID / PID | **`0x1314` / `0x2d00`** (hex; macOS "Auto Box" / "Magic Communication Tec.") |
| bDeviceClass | `0x00` |
| Interface 0 | class `0xFF` / sub `0xF0`, 2 endpoints |
| Bulk IN | **`0x81`**, wMaxPacketSize **512** (was documented `0x83` — see note) |
| Bulk OUT | **`0x01`**, wMaxPacketSize **512** (was documented `0x02` — see note) |
| Speed | USB 2.0 **high-speed** |
| iSerial | **`0123456789FEDCBA`** — vendor placeholder baked into the gadget module |

> **Endpoint-address correction (2026-08-17, live on GM `gminfo37`).** Two independent Android hosts,
> the `:usbhandler` proof app and the `zeno.carlink.ocbm` app's own USB transport, both enumerated this
> CCPA-OCBM as **bulk IN `0x81`, bulk OUT `0x01`** (interface 0, class `0xFF`, mps 512), logged in a
> one-off host capture (`log.txt`, not kept in the repo). The earlier `0x83`/`0x02` is not what the
> shipped gadget presents on this unit. This is functionally moot: every host here discovers the bulk
> pair by walking interface 0's endpoints, and both hosts claimed and ran a full OCBM session. Do not
> hard-code `0x83`/`0x02` anywhere; enumerate. If an older CCPA firmware presented `0x83`/`0x02`,
> record the per-build variance rather than assuming one value.

Host side: claim IF 0 (macOS/Linux libusb, Android `UsbManager`) and transfer on the enumerated bulk
pair (**`0x81` IN / `0x01` OUT** as measured; walk the endpoints, do not assume).
**No AOA control handshake (51/52/53)** is needed: claim and go. It is a **raw byte pipe**; all
framing is application-defined (this is where OCBM lives).

#### Composite gadget: tested, does NOT work — ADB and OCBM cannot coexist on this kernel

**Tested live 2026-08-17 on the CCPA over the OCBM link.** Test: present `accessory` + `adb`
together on the legacy gadget, so a host can speak OCBM and drive `adb shell` on the same cable
(management without leaving OCBM). Result: not possible.

Driver behavior with a composite list:

| `functions` write | `rc` | readback | result |
|---|---|---|---|
| `accessory,adb` | 0 | `accessory,adb` | accepted, but see below |
| `adb` | 0 | `adb` | accepted |
| `adb,accessory` | 0 | `adb,accessory` | accepted, order preserved |
| `accessory adb` (space) | **0** | **`[]`** | **silently EMPTIES the list** — footgun |
| any write while `enable=1` | 1 | unchanged | `EBUSY` — must `echo 0 > enable` first |

Enabling `accessory,adb` **destroys the OCBM transport and never enumerates**:

```
COMPOSITE: enable=1 state=CONNECTED functions=accessory,adb class=0
nodes: acc=/dev/usb_accessory: No such file or directory   adb=/dev/android_adb
[ ...] android_usb_accessory gadget: acc_function_disable
[ ...] android_usb_accessory gadget: _acc_poll POLLHUP!
```

- Adding `adb` fires `acc_function_disable`: **`/dev/usb_accessory` is torn down** and ocbmd gets
  `_acc_poll POLLHUP!`. OCBM's fd is gone as soon as adb joins the list.
- The device stops at **`CONNECTED`**, never `CONFIGURED`: the host sees an attach but never completes
  `SET_CONFIGURATION`, so the device does not appear on the bus (host `ioreg` showed no `0x2d00`
  during the composite window).
- `bDeviceClass=239` (IAD) does **not** help: same `CONNECTED` dead end. This is not the
  macOS-seizes-IAD problem; the accessory+adb combination does not come up on this kernel's
  monolithic gadget.

**Consequence:** on the CCPA, `adb` is only an *alternative mode* (like `ncm`), never a companion to
OCBM. As an alternative it adds little:

- OCBM already provides the management channel (shell via `ocbm-host console`, file transfer via
  `push`/`pull`).
- `adb`/`ncm`/`accessory` are all functions of the **same** `g_android_accessory` driver, so `adb`
  fails whenever the gadget fails and gives no independence.
- NCM brings up a separate IP stack (ssh/scp/port-forward + `tools/boxsh.py`) and is installed and
  proven.

The independent recovery channels are UART and the SPI programmer. On the C2Air's stock-derived 5.4.220
image, ADB was the primary channel and coexisted with ACM, because that platform has real **configfs**,
not this legacy monolithic gadget. The C2Air unit on the mainline baseline (Linux 7.2.15) uses USB-NCM
maintenance/rescue and UART instead.

#### Why the PID differs from stock, and what hosts must do about it

Stock/NCM is `0x1314:0x1520` (`0x1521` on some SKUs); OCBM is `0x1314:0x2d00`. **The PID change is
load-bearing**, not installer bookkeeping. Two reasons, in order of importance:

1. **It marks a different application protocol on the same wire.** The endpoints and interface class
   are identical between stock and OCBM, so the PID is the only descriptor field that tells a host
   "this pipe no longer speaks the Carlinkit protocol." Anything that claims `0x1520` expecting the
   old framing must NOT match a converted box. This keeps `carlink_native` (the native Kotlin
   implementation of the **original** Carlinkit protocol, with no OCBM code) from claiming a converted
   adapter: its `usb_device_filter.xml` lists `0x1520`/`0x1521` only, which is **correct by design**.
   Do not "fix" it.
2. Secondary: it gives `ocbm_install.sh` a mode test that the device being replaced cannot satisfy
   (see the comment at its enumeration wait: a vendor-only match returns immediately because NCM has
   the same VID).

**Consequence for host apps that speak OCBM:** list `0x1314:0x2d00` in
`res/xml/usb_device_filter.xml` *and* in any runtime VID/PID allowlist. Otherwise the Android
`USB_DEVICE_ATTACHED` intent never matches, attach never launches the app, and the AOSP implicit
per-device permission grant never happens, leaving only the explicit
`UsbManager.requestPermission()` dialog on every connect. `host/CarlinkAndroid` lists it
(`11520` decimal); a new OCBM host app must too.

> **Caveat on the number itself.** `0x2d00` is *Google's AOA accessory PID* (AOA uses VID `0x18d1`
> with PID `0x2d00` = accessory, `0x2d01` = accessory+ADB; the stock firmware's own `start_aoa.sh`
> sets exactly `18d1:2d00`). Under VID `0x1314` it should not trigger Android's AOA handling, which
> keys on the Google VID, but it is an avoidable ambiguity and an unexamined confounder in the GM
> AAOS permission investigation. A PID in Carlinkit's own range (e.g. `0x1522`) would carry the same
> "different protocol" signal without borrowing Google's number. Changing it costs a reflash plus
> updates in `ocbm_boot.sh`, `ocbm_install.sh`, `baseline/common/usb-ids.conf`, and every host app's
> filter.

#### iSerial: present, stable, and NOT a lever for host-side permission persistence

Measured on a live converted unit: box side `/sys/class/android_usb_accessory/android0/iSerial`;
host side `ioreg -p IOUSB -l` → `"USB Serial Number" = "0123456789FEDCBA"`. The adapter **does**
present a serial to the host. It is **stable across power cycles** (no project script writes
`iSerial`) and **identical on every CCPA**, because it is a vendor placeholder, not a per-unit value.

This refutes two earlier assumptions:

- **The adapter presents no serial.** This was inferred because the `USBSerial` config key defaults
  to `""` and `iSerialNumber` is absent from the observed-descriptor table in the resources repo. The
  gadget module supplies the placeholder regardless.
- **Giving it a serial would make an Android host remember a USB permission grant.** It already has
  one, and the grant is still not remembered: **iSerial is not the cause and changing it is not the
  fix.**

A per-unit serial would only distinguish two adapters on one host.

This applies to the stock kernel's gadget. The mainline baseline image presents a per-unit serial,
`OCBM-` plus 12 hex digits of the SHA-256 of the chip ID (`baseline/common/shared/ocbm-identity`;
fallback `OCBM-unidentified`, `baseline/common/usb-ids.conf`).

### Throughput (measured, libusb host ↔ box `dd`)

| Direction | Endpoint | Rate |
|---|---|---|
| Adapter → host (device write) | `0x83` IN (as originally recorded; the unit/tool for this measurement is not stated here — see the 2026-08-17 endpoint note above, a GM unit enumerated `0x81`) | **339 Mbps** (254 MB / 6.0 s) |
| Host → adapter (device read) | `0x02` OUT (same caveat; `0x01` on the GM unit) | **90 Mbps** (65.6 MB / 5.8 s) |

Both far exceed CarPlay's need (video 8–30 Mbps). The write asymmetry comes from the i.MX6UL
ChipIdea receive/`acc_read` path being less optimized than transmit. For the OUT path: post the
device-side read **before** the host writes, and use large block sizes (`bs=64K`; `bs=512` collapses
write to ~10 Mbps).

### Operational hazard

**Warning:** disabling the accessory gadget (`echo 0 > enable`) while **OUT transfers are
pending/undrained HANGS the gadget teardown** in an uninterruptible kernel wait. The box wedges
(console D-state, USB drops, no software recovery): **power-cycle only**.

Safe practice:

- Post the read before writing.
- **Revert via `reboot -f`, never `echo 0`.**
- Wrap on-box experiments in a cancelable reboot-watchdog `(sleep N; [ -e /tmp/keep ] || reboot -f) &`
  so any hang self-recovers.

### The two physical ports

- **`ci_hdrc.1`** = host-facing **MALE** USB-A cable (Type-C female on some models). The CCPA is
  **always a gadget** here (car/head-unit/Mac is host). VID `0x1314`. This carries OCBM.
- **`ci_hdrc.0`** = the **FEMALE** USB-A port (phone or USB storage). **OTG dual-role**: EHCI host
  by default (USB storage / hosting) and peripheral mode presenting `iap2,ncm` (VID `0x08e4`) for a
  wired phone. Relevant to wired-CarPlay ingest, not to the host-facing OCBM link.

Full hardware/gadget writeup in the community repo: `CPC200-CCPA_resources/documentation/
01_Firmware_Architecture/hardware_platform.md` § Host-Facing Gadget.
