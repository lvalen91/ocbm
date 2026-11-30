# Future tasks — planned work that is not a defect

> **STATUS:** CURRENT · single owner for planned, owner-directed work. Created 2026-09-04. Defects and
> verification gaps stay in `04_OPEN_ITEMS.md`; a task that lands is replaced here by a pointer.

Owner-directed work items that are neither an open defect nor a verification gap (those live in
[`04_OPEN_ITEMS.md`](04_OPEN_ITEMS.md)). Each entry: date raised, starting state, and what "done"
means. When a task lands, replace its body with a pointer to the doc that owns the result.

## T1. Settings redesign — projection-aware, vehicle-centric (raised 2026-09-04; IMPLEMENTED 2026-09-04)

LANDED. Three tabs: Vehicle / Adapter / Diagnostics, under the design contract
`host/MacHost/carlink_macOS/App/Settings/DESIGN.md`. The original plan is in git history.

- Result: `../host/00_MACOS_HOST_APP.md` "Settings window"; Android Auto side: `../androidauto/00_ARCHITECTURE.md` section 4.
- Protocol-exclusive settings are badged sub-groups inside their feature, not protocol tabs.
- The AA engine renders the neutral `VehicleProfile` through `AACapability(profile:adapter:warn:)`.
- `rightHandDrive` CarPlay consumer device-verified 2026-09-05 (`../carplay/04_CAPABILITIES_AND_CONFIG.md` rightHandDrive).

## T2. Android Auto metadata services — LANDED 2026-09-04

Raised and shipped 2026-09-04. Result and wire table:
[`../androidauto/01_SESSION_AND_AV.md`](../androidauto/01_SESSION_AND_AV.md) §"Metadata services".
Still open (owned here until they land): the Media Browser and Generic Notification services (not
declared), and the head-unit → phone `MediaPlaybackInput` control path (message id defined in
`AAWire.swift`, never sent).

## T3. Wideband HFP audio (mSBC) — LANDED 2026-09-04

Raised, negotiated and streamed on device 2026-09-04 (`+BCS: 2`, transparent eSCO, 60 B packets, 134 frames/s
decoded, mic at 16 kHz mSBC). Pure-Swift codec and kernel-3.14 socket detail:
`../androidauto/01_SESSION_AND_AV.md` §telephony and `../host/00_MACOS_HOST_APP.md`.

- Status: behind the box lever (`/script/hfp_wbs`) until verified on real calls.
- Follow-on: super-wideband (LC3-SWB, 32 kHz; the Pixel advertises it). Needs an LC3 codec in the
  app and `AT+BAC=1,2,3`.
- Follow-on: app-side dump of the decoded telephony lane, to measure bandwidth against the Harvard
  reference.

## T4. Non-standard Android Auto display sizes — LANDED 2026-09-04

Raised, shipped and owner-confirmed 2026-09-04: 2400×960 panel → tier 2560×1440 H.265 with `height_margin 416`; window 2.5:1,
UI edge to edge, touch accurate. Mechanism, tier table and phone-side citations:
[`../androidauto/01_SESSION_AND_AV.md`](../androidauto/01_SESSION_AND_AV.md) §1 "Video".
Open, none blocking:

- **Density as a real setting — landed.** `density` is declared from the profile's `display.panel.dpi`
  (Settings → Vehicle, clamped 80…640; `AACapability.swift`), with `AA_DENSITY` kept as a bench override
  (2026-09-04: 240 on the 2400×960 panel scaled the UI ×1.5 with the rail 80→120 px, same visible rect).
- **`ui_config.margins`** (four-sided) for asymmetric placement. The phone always splits codec
  margins evenly, which the app's centre-crop assumes. Needed only for an off-centre visible rect.
- **Priority-ordered configuration list.** `MediaSinkService.video_configs` is repeated; gearhead
  takes the first it allows. Declaring e.g. [tier+margins, 1920×1080+margins] would keep the session
  up when the phone's encoder refuses the first choice. The Config reply's `configuration_indices` would
  need to list them.
- Fullscreen: the crop assumes the view keeps the visible aspect. A fullscreen display of a different
  aspect letterboxes around the (correctly cropped) frame.

## T5. Android Auto cluster / auxiliary display — a second projected video stream (raised 2026-09-04)

**What it is (source: gearhead 17.5; no public doc).** `MediaSinkService` carries
`display_id` (field 6) and `display_type` (field 7, gal `DisplayType`: 0 MAIN, 1 CLUSTER, 2
AUXILIARY). A head unit that declares a second video sink with `display_type = CLUSTER` (or
AUXILIARY) gets a second H.264/H.265 stream, like CarPlay's alternate video. gearhead
creates a `CarDisplayId` per video sink (`ivc.java:155-170`) and renders a dedicated component on
it. For the cluster that is Google Maps' `GmmCarAuxiliaryProjectionService` ("auxiliary map"),
the only component in the `MultiDisplay__cluster_display_supported_components` flag (Maps, its
dev/dogfood/fishfood builds). Other flags: `cluster_display_default_configuration = 2`,
`cluster_launcher_enabled = false` (no app launcher on the cluster), `reject_clusters_for_
unsupported_nav_apps` = {hyundai, kia, genesis} (an OEM reject list keyed on our declared
manufacturer — not us), `cluster_rotary_window_navigation = true`. The DHU has the matching keys
`instrumentcluster`, `navcluster`, `phonecluster`, `displaytype = main|cluster|auxiliary`.
Distinct from the landed **data** path (T2: `NavigationStatusService`, where the head unit draws
its own cluster from maneuver/distance/ETA messages): the video path shows the phone's own map on
the cluster.

**Plan.**

1. Behind a lever, declare a second `MediaSinkService`: new channel id, `display_id 1`,
   `display_type 1`, its own `VideoConfiguration` (tier/margins/density computed for the cluster panel).
2. Run the channel-open / SETUP / CONFIG / START / CODEC_CONFIG / DATA / VideoFocus sequence a second time,
   on that channel, feeding the app's existing alternate decoder (`altDecoder`, the CarPlay alt-video path)
   into a second window.
3. Read gearhead's `CAR.WM "Configuring display: %s, %s"` and `GH.DisplayLayout` lines for what it
   chose; check that the cluster component appears when a route is active.

**Unknowns:** whether a session without a route shows anything on the cluster; whether input is
expected on that display (`InstrumentClusterInput`); focus behaviour between the two displays.

**Done means** the phone's map renders in a second window while the main display keeps projecting,
recorded with the phone-side lines.

