# OCBM

OCBM is an open, modular protocol that carries CarPlay (iPhone) and Android Auto (Android)
between a phone-facing adapter and a host that decodes and renders. It is not tied to one vendor,
chip or OS.

This repo holds the protocol, an open Rust-first userspace for the Carlinkit CPC200-CCPA and
other boards, and host apps for macOS and Android Automotive head units.

> **License:** Unlicense (public domain), except baseline/ which is derived from LIVI and is
> GPL-3.0-or-later; see [NOTICE.md](NOTICE.md). Based on LIVI by Lasse Heitgres (https://github.com/f-io/LIVI)

> **Scope & authorization:** licensed Apple/MFi developer, genuine hardware, ordinary accessory development — not security work. See [docs/ops/07_AUTHORIZATION.md](docs/ops/07_AUTHORIZATION.md).

## Scope

OCBM replaces the closed protocol in Carlinkit's adapter firmware. Carlinkit adapters are one
supported target among several; the protocol can be adapted to other hardware and operating systems.

## Feature support

- OCBM and the Carlink host apps (macOS, Android) support Apple CarPlay and Android Auto, each wired and wireless.
- Only hardware limits this: the C2Air has no open USB port for a phone, so it is wireless only; on single-board
  computers and non-standard installation locations the hardware decides which features work.
- Every target installs the complete OCBM stack (`baseline/common/shared/ocbm-set`). A part the hardware cannot use
  is still installed and reports itself unsupported at run time.
- Partial installs are outside the scope of this repository. A fork that installs part of OCBM does so on its own
  authority, in its own repository.

## What is here

| Directory | What | Details |
|---|---|---|
| `box/` | Daemons that run on the adapter (`ocbmd`, `iap2d`, `carplayd`, `aa-bridge`, `airplayd`), the architecture overview, build | [box/README.md](box/README.md) |
| `boards/` | Per-board material: CCPA (i.MX6UL), C2Air, Raspberry Pi 4, Pi Zero 2 W | [boards/ccpa-imx6ul/README.md](boards/ccpa-imx6ul/README.md) |
| `host/` | Host apps and tools: macOS app, Android/AAOS apps, CLI tools | [host/README.md](host/README.md) |
| `baseline/` | Mainline-kernel image recipe for the CCPA (derived from LIVI, GPL) | [baseline/README.md](baseline/README.md) |
| `docs/` | Protocol, design, ops and board documents | [docs/README.md](docs/README.md) |
| `crates/` | Shared Rust crates, including the OCBM wire codec `ocbm-proto` | [layout](docs/README.md#repository-layout) |
| `tools/` | Dev and ops scripts: install, recovery, checks | [tools/README.md](tools/README.md) |

## Start here

- Build, run or understand the box side: [box/README.md](box/README.md)
- Install on a CCPA, recover it, requirements: [boards/ccpa-imx6ul/README.md](boards/ccpa-imx6ul/README.md)
- Host apps (macOS, Android/AAOS): [host/README.md](host/README.md)
- Protocol and design documents, reference material, full layout: [docs/README.md](docs/README.md)
- Roles and the board list: [docs/ocbm/01_ROLES_AND_MFI_SOURCE.md](docs/ocbm/01_ROLES_AND_MFI_SOURCE.md)

## Status

With a box running the full OCBM stack:

- CarPlay works end to end, wired and wireless, with the macOS and `CarlinkAndroid` (AAOS) host apps. Wired
  CarPlay needs the stock CCPA kernel's `android_usb` gadget: on the mainline baseline (`baseline/`) CarPlay is
  wireless-only at run time (`projection_up.sh` exits 2, "wired CarPlay not supported on this kernel"), although
  `iap2d` and `iap_role_switch` are installed with the rest of the set ([docs/ops/04_OPEN_ITEMS.md](docs/ops/04_OPEN_ITEMS.md)).
- Android Auto works end to end with the macOS app. The in-tree `CarlinkAndroid` `:app` carries an
  Android Auto engine (`com.carlink.aa`) and advertises `android_auto` when its credential is present.
- AirPlay mirroring is experimental and needs a host app that supports it.
- The C2Air and the Pi ports are earlier-stage. The C2Air and Pi 4 AAOS install/run paths refuse until a
  complete OCBM set exists for them (Rule #1).

Hardware requirements per mode:
[support and requirements](docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#projection-support-and-hardware-requirements).
Per-feature detail:
[docs/carplay/](docs/README.md#carplay--the-carplay-protocol-and-session) and
[docs/androidauto/01_SESSION_AND_AV.md](docs/androidauto/01_SESSION_AND_AV.md). Open work:
[docs/ops/04_OPEN_ITEMS.md](docs/ops/04_OPEN_ITEMS.md).
