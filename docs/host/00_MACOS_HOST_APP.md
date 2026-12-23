# The macOS host app

> **STATUS:** CURRENT · single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs 17 (originals: git history and the 2026-08-31 backup). Correct this file in place; do not add a sibling.

Scope: the shipping host application — decode, UI, settings/YAML authoring, and the SDK audit behind it.

**Other app-visible UI/session features (2026-09-03) without a dedicated section.** Wire-level detail:
`docs/ocbm/00_PROTOCOL.md` and `docs/wireless/01_BT_AND_RADIO.md`.
- `OCBMClient` re-sends `CT_SETTIME` after every SUBSCRIBE, not only at HELLO.
- Box Log window: dynamic per-source colours, backfill-entry dimming, a Hide-history filter
  (`App/BoxLogWindow.swift`, `App/BoxLogStore.swift`).
- Pairing-code panel: **Pair**/**Cancel** buttons, shown only when interactive numeric-comparison pairing
  is on (`docs/wireless/01_BT_AND_RADIO.md`).
- Adapter/management tab: a confirmed **Enter NCM** action plus a `carlink://box/enter-ncm` URL handler
  (`open -a <app> carlink://box/enter-ncm`, `App/AppDelegate.swift`).
- Controls window Telephony panel: **End (iAP2)** sends iAP2 `EndCall` 0x415C (empty body) on `CH_IAP_TX`
  (`ControlsBridge.endCallIap` → `OCBMClient.sendEndCallIap`; CarPlay only); **End** stays HID Telephony
  Drop 0x26. Box gate and verdict: `../carplay/05_METADATA_AND_CONTROLS.md`. Not tested on device.

## Host app — SDK audit and plan

<!-- absorbed: ../host/00_MACOS_HOST_APP.md -->

Findings of a 12-facet audit of the macOS host app against Apple's CarPlaySDK ground truth
(docs/carplay/03_SDK_GROUND_TRUTH.md, the SDK binary, Apple's YAML/VDC templates). Each facet classified
every behavior ADHERES / DEVIATES; each deviation was verified against the SDK and marked JUSTIFIED or
BUG/GAP. Rule: adhere to the SDK; a deviation must be verified and justified.

### Headline
- **Adhere** (byte-for-byte faithful to the box/SDK): crypto, framing, audio, video decode, single-touch,
  window geometry, session lifecycle.
- **Issues:** (a) **one correctness bug, the cause of the 4K poisoning**; (b) an **incomplete OCBM
  migration** — touch was ported to the OCBM/CarPlay path, but commands, multi-touch and diagnostics stayed
  on the dead legacy `adapter` path.
- **Deep SDK deviations** (per-packet RTP seq, NACK retransmit, flow control) are delegated to the box or
  deferred with justification: roadmap, not bugs.

### Correction to one agent's framing
The nav/AltVideo audit concluded the app "can't be Apple-faithful because the dongle is the AirPlay
endpoint." This holds for the *legacy stock-firmware* model, not for ocbm: `carplayd` on the box is the
AirPlay receiver, so real AltVideo / VDC navigation / cluster are implementable (in the box, forwarded
over OCBM). The finding that stands: the 0x2C/508/509 nav path is legacy proprietary code to retire, not
a fidelity target.

### Tier 0 — correctness bugs — **ALL THREE RESOLVED (2026-08; see the 4K-track section below)**
1. **Video-frame size cap rejected 4K IDRs → constant poisoning [A/V-recovery].** `OCBMAVDecrypt.nextVideoMessage`
   capped a reassembled video message at `2 × OCBM.maxPayload` = 131072 B. A 4K IDR is larger, so every 4K
   keyframe was rejected → resync → no clean IDR reached the decoder → permanent P-frame poisoning.
   Pre-existing (the old parser had the same cap): benign at 1920×720, fatal at 2400×960+/4K; the cause of
   "corrects on a keyframe, but constant." **Fix:** the reassembled *video-message* limit is separate from
   the OCBM *per-frame* transport limit (the seam reassembles across OCBM frames); size it to the max coded
   frame for the negotiated resolution/codec (several MB).
   **RESOLVED:** `maxVideoMessage = 16 MB` in `OCBMAVDecrypt.swift`; 4K IDRs pass and the decoder gets clean keyframes.
2. **Renderer keyframe-recovery was a no-op [video-decode].** `VideoDecoder.onNeedsKeyFrame` (fired on a
   flush-required-to-resume) was log-only in the OCBM path; only the seq-gap detector requested keyframes.
   **Fix:** wire `decoder.onNeedsKeyFrame → client.requestKeyframe()` (reuse the ≤1/500 ms throttle) so a
   renderer-driven poison also forces an IDR. Complements Tier 0 #1.
   **RESOLVED:** `onNeedsKeyFrame` is a wired callback → `requestKeyframe()`. The class was renamed from
   `H264Decoder` and decodes H.264 **and** HEVC.
3. **Main-thread block on transport-lost teardown [USB].** `handleOCBMTransportLost → endSession →
   disconnect()` did a `queue.sync` blocking `WritePipeTO` (~7 s) on an already-dead pipe → UI beachball
   during the recovery. **Fix:** send STOP fire-and-forget; never `queue.sync` a bulk write from the main actor.
   **RESOLVED (verified 2026-08-16):** `OCBMClient.disconnect()` is async end to end: the timer cancel,
   generation bump and `helloAcked` reset ride `queue.async`; STOP is best-effort behind a bounded
   `DispatchSemaphore` grace while `transport.stop()` AbortPipes the endpoint. No `queue.sync` remains.

*(Deploy Tier 0 with the built ocbmd backpressure change, which reaches a box only as part of a complete
OCBM install. Backpressure reduces the drops; the frame-cap fix lets the recovery keyframes land. Together
they are the 4K fix.)*

### Tier 1 — the incomplete-OCBM-migration cluster (functional holes)
4. **Keyboard/media command surface dead in OCBM mode [command-map, touch, legacy].** Home, Siri,
   play/pause/next/prev, D-pad and knob routed to the nil legacy `adapter`; only touch was migrated.
   **Fix:** add OCBM `CH_INPUT` opcodes for HID media-buttons (uid 2) + D-pad, and `/command`
   (`requestUI` for Home, `requestSiri` for Siri); rewire `didPressCommand` to `ocbmClient`. The box
   advertises the media-buttons HID device. (Ties to tasks #19 + #20.) Also: `disableBluetooth` is a
   fabricated non-Apple command (drop it); `NowPlayingManager` was never instantiated (dead — wire or remove).
   **RESOLVED (verified 2026-08-16).**
   `AppDelegate.carPlayView(_:didPressCommand:)` guards on `ocbmClient` and routes the whole surface:
   media keys → `sendMediaButton` (uid 2); Home/Back/D-pad/knob → `sendNav` (uid-3 HID D-Pad, not
   `requestUI`, which did nothing as a Home button, 2026-07-12); Siri → `sendCommand(cmdSiriDown/Up)` with
   the paired UP on a 0.3 s deadline. `NowPlayingManager` was deleted (no such file).
5. **Multi-touch / gestures dead in OCBM mode [touch].** Pinch and two-finger scroll were captured but routed
   to the nil adapter, and the box advertised only a single-touch HID descriptor. **Fix:** 2-point
   `CH_INPUT` sub-frame + box `HIDTouchScreenMulti` descriptor (12-B report). Interim: degrade `scrollWheel`
   to a single-finger drag when `ocbmClient != nil` so map scroll works. (Ties to #20.)
   **RESOLVED in code; not verified on a device.** carplayd advertises Apple's two-finger
   descriptor (12-B report, `crates/vendor/receiver/src/hid.rs`) when `hidConfig.touchScreenSupportsMultiTouch`
   is set, and combines per-finger `INPUT_TOUCH` frames into it. `AppDelegate.carPlayView(_:didMultiTouchTwo:)`
   sends finger ids 0/1 (`TouchSequencer.maxFingers` = 2) only when the pushed config has
   `touchScreenSupportsMultiTouch` true (`OCBM.configArmsMultiTouch`); otherwise it logs once and drops.
6. **HELLO not gated on HELLO_ACK → boot-race silent death [session, USB].** Confirmed by 3 audits and
   task #34. On a boot race the HELLO was lost, the app SUBSCRIBEd into the void, the 5-error path could not
   fire (timeouts, not errors), and the UI showed a misleading "Waiting for phone…". **Fix:** retransmit HELLO
   until HELLO_ACK with a bounded deadline; gate SUBSCRIBE/heartbeat on it; surface a real "box not ready".
   **RESOLVED (checked 2026-10-28):** `OCBMClient` retransmits HELLO until HELLO_ACK and gates SUBSCRIBE and the heartbeat on `helloAcked` ("#34 boot-race fix").

### Tier 2 — config completeness + robustness hardening
7. **VehicleConfig completeness [config].** Add `enablesUIAppearance`/`enablesMapAppearance` (all templates
   set them; no box change), then `viewAreas`/`safeArea`, then `hidConfig`/`primaryInput` (with #20).
   De-dup the duplicate 4K preset and fix the docs/carplay/04_CAPABILITIES_AND_CONFIG.md↔code default note.
   **4K@60 is the target, retained (user directive):** iOS accepting the 4K `/info` + SETUP is the ground
   truth; Apple's simulator templates are examples, not the protocol ceiling. The audit's "lower resolution
   / experimental" recommendation is overruled. The project optimizes for clean, stable 4K@60 (see "4K@60
   optimization track" below).
   **Partly LANDED (checked 2026-10-28):** `enablesUIAppearance`/`enablesMapAppearance` and the second view area (`viewAreas`) are in `VehicleConfigModel`. `safeArea` and `hidConfig`/`primaryInput` were not re-checked.
8. **Derive touch aspect from the decoded frame, not the advertised resolution [window].** Safe only because
   iOS encodes at the advertised resolution; decoupling removes a latent touch-misregistration risk.
9. **Make the 8 s A/V-stall path actionable or honest [session].** It shows "Reconnecting…" but does
   nothing; the audit reported `OCBMAVDecrypt.reset()` + `resetWatchdog()` primitives that were never called. Wire a
   bounded STOP→reset→SUBSCRIBE, or relabel the status.
   **RESOLVED by relabel (checked 2026-11-30):** `OCBMSessionCoordinator` no longer shows
   "Reconnecting…". After 8 s without A/V it reports "CarPlay connected" while the phone is present (a
   static screen) and "Waiting for phone…" once the phone has left. No STOP→reset→SUBSCRIBE is wired;
   neither `resetWatchdog()` nor `OCBMAVDecrypt.reset()` exists (the only `static func reset()` in
   `OCBMAVDecrypt.swift` belongs to `ScreenGeometry`, called by AppDelegate as `ScreenGeometry.reset()`).
10. **USB robustness [USB].** `ClearPipeStall` only on a real `kIOReturnPipeStall` (not on every idle
    timeout); fix the mislabeled "5 consecutive errors" (a timeout should reset it); add retry backoff.
    **Partly LANDED (checked 2026-10-28):** `USBTransport.swift` deliberately does not clear the pipe stall on a clean no-data timeout. The `consecutiveErrors` reset and retry backoff were not re-checked.

### Tier 3 — legacy retirement + diagnostics
11. **Retire the dead legacy stack [legacy].** `AdapterProtocol`, `MessageSerializer`, `MessageParser`,
    `SessionTokenDecryptor`, `IAP2CallStateDecoder` are wholly unreachable in OCBM mode. Delete them + the
    adapter-only `MessageTypes` members + the dead `adapter?.…` call sites. **Preserve** the shared pieces:
    `USBDeviceID`/`kSupportedDevices`, `DisplayResolution`, the `Data` LE helpers. Keep `IAP2CallStateDecoder`'s
    TLV field maps as reference docs only.
    **DONE (checked 2026-10-28):** none of these types has a source file; `Protocol/` is deleted. `USBDeviceID`/`kSupportedDevices` stay in `USB/USBDeviceManager.swift`. USB identities in that table: `1314:2d00` OCBM; `1314:1520`/`1521` (the table calls them "legacy"; `1314:1520` is also the current NCM identity of both the baseline and the stock NCM CFW, `USB_NCM_PID=0x1520` in `baseline/common/usb-ids.conf`); a distinct NCM PID `1314:2d10` is decided and the table update is pending; the C2Air's own `1f3a:ace2` is in this table and also in the Android app's `KnownDevices` and `usb_device_filter.xml`, and in AirPlayTestHost's `USBBoxLink.swift`.
12. **Rewire diagnostics to OCBM [legacy].** `SessionRecorder` + `ProtocolLogger` recorded nothing in OCBM
    mode (they hung off the skipped legacy framing); "record a session" captured an empty file. Move their
    hooks to the OCBM raw-read/write path; keep the PIN-masking + throttling.
    **MOOT (checked 2026-10-28):** the Session Capture feature was removed 2026-07-12; `SessionRecorder` and `ProtocolLogger` no longer exist (`App/SESSION_CAPTURE_FORMAT.md` is a historical record). Live diagnostics are `FileLogger` and `StreamMetrics`.
13. **Finish disabling the legacy reinit path [session].** The nav-resolution and fullscreen-screen-native
    paths called `reinitializeAdapterSession`, which can tear down a live OCBM session; make them
    window-only like the menu paths. (The transport-lost caller is the one legitimate use — keep it.)
    **CLOSED BY REMOVAL (verified 2026-08-16):** the 2026-07-25 tree had a second call site,
    `reinitializeAdapterSession(reason: "screen-native resolution")`. Fullscreen support was removed
    2026-08-02 with that caller, so one call site remains: `AppDelegate.handleOCBMTransportLost` →
    `reinitializeAdapterSession(reason: "OCBM transport lost")`, the use this item exempts. A stale mention
    remains in a `USBDeviceManager.swift` comment (comment only, no call).

### Tier 4 — deferred / roadmap (verified-justified deviations, not bugs)
- **HEVC decode — DONE (verified 2026-08-16).**
  `VideoDecoder` carries a full `.hevc` path: VPS/SPS/PPS parameter sets, `createHEVCFormatDescription`,
  HEVC NAL typing `(byte0 >> 1) & 0x3F`. `OCBMAVBridge` parses the `hvcC` box out of the box's video
  config and logs and drops a config that is neither `avcC` nor `hvcC` (the FourCC guard). HEVC
  negotiation is app-pushed, not compiled in: `enablesHEVC` arms the box's two gates per connection
  (`hevcInfo` in `/info` + `enabledFeatures:["hevc"]`) via `levers::set_hevc(vc.accessory_config.enables_hevc)`
  in carplayd; the app's stored default is **ON** (`SettingsWindow`: `b("enablesHEVC", true)`). Only the
  app-less / parse-failure path clears the lever to off; that path is the H.264 fallback.
- **AltVideo — DONE:** `CH_ALT_VIDEO 0x24` from box seam `:9005`, decoded on a dedicated host decoder in
  its own window (`App/AltVideoWindow.swift`); with Ultra cluster video on it is the "CarPlay Cluster" window
  (CarPlay Ultra presentation, below).
- **Real nav / VDC / NMEA GPS** — implementable in *our* box (see correction above); large feature.
- **NACK retransmit** — fuller SDK parity beyond forceKeyFrame-on-gap; needs a bidirectional NACK channel.
- **Audio**: the 24 kHz mic rate shipped (`MicCapture.startCapture(sampleRate:channels:)` takes the
  box-negotiated rate, no hardcode). The audio seam resets on a box-signalled `F_NEW_SOURCE` frame
  flag and resyncs on `SEAM_MAGIC`, so a producer swap cannot desync the decrypt counter (2026-09-03; see
  `docs/ocbm/00_PROTOCOL.md`). Open: watch long-session A/V clock drift (add a rate-matched ring buffer
  if it appears — not a full jitter buffer); set decoder color attachments (709/601-4/sRGB) as insurance.
- **OCBM cleanups**: the header `seq` is written but never read (dead; a hazard), and the
  "fragmentable"/SOM-EOM doc claim overstates v1. Either assert the single-frame contract on the host or
  implement coalescing.

### Telephony PCM lane + the 8 kHz mic uplink (2026-09-03)
Android Auto call audio does not ride the projection link: gearhead keeps it on Bluetooth HFP/SCO. The
box terminates the SCO link and forwards the call on the existing voice sink (`CH_ALT_AUDIO`) with an
audio-seam marker, `SEAM_PKT_PLAIN 0x03`.

- **Downlink format:** a `SEAM_FORMAT` of *PCM / 8000 Hz / 1 ch / 16-bit / audio_type 1 (telephony)*, then
  one `[0x03][scid u64 LE][320 B]` message per 20 ms carrying raw S16LE verbatim — no key, no RTP, no
  RFC 2198 (`OCBM/OCBMAVDecrypt.swift` `drainAudio`). The payload is LITTLE-endian, unlike CarPlay's
  big-endian PCM; `OCBMAudioStreamFormat.plainLE` stops `OCBMAVBridge` byte-swapping it into white noise.
- **Playback:** no new machinery. 8 kHz mono voice is one of the 14 pre-warmed `AudioPlayer` nodes,
  `audio_type != 0` routes it to `navMixer`, and it ducks media through the same energy-gated path as a
  Siri prompt.
- **Downlink logs:** `telephony PCM 8000 Hz/1ch scid=… — player armed` once; the first 8 frames as
  `audio pkt trace … plain len=…`; one `telephony rx=<n> frames (<ms> audio)` per second.
- A plain frame that arrives before its `SEAM_FORMAT` is dropped and counted (`audioPlainNoFormatDrops`),
  not guessed at.
- **Uplink:** the existing mic path. The box's gate asks for `uplink on 8000 1`; `MicCapture` captures at
  the hardware rate and its `AVAudioConverter` resamples (the input node is never asked for 8 kHz); the
  converted PCM is cut into exact **20 ms / 320 B** frames (a carried remainder, not padded or truncated)
  before `sendMicPCM` puts them on `CH_MIC`. The chunking applies to every rate, so a CarPlay Siri turn
  ships 640 B frames instead of one 100 ms lump.
- **Uplink logs:** `mic uplink armed 8000 Hz …` at the gate edge and `mic tx=<n> frames rms=<x>` each
  second. The RMS is the only value that distinguishes a live-but-silent uplink from a muted input device.
- Both lanes appear on the `AVmon` line as `tel=<pps>` and `mictx=<pps>`.

#### Wideband (mSBC) on the same lane — 2026-09-04, device-proven
Device result 2026-09-04 (`docs/androidauto/01_SESSION_AND_AV.md`, "DEVICE RESULT (wideband)"): the phone
negotiated mSBC, the app decoded 134 frames/s, the mic uplink armed at 16 kHz mSBC with 60 B packets
accepted, and a 77 s call ran 10,222 frames.

- **Codec tag:** `SEAM_FORMAT` codec `4` (`OCBM.seamCodecMsbc`, `ocbm-proto::SEAM_CODEC_MSBC`) means the
  box negotiated HFP **wideband**. Each `SEAM_PKT_PLAIN` then carries one raw transparent-eSCO read —
  2-byte H2 header + 57-byte mSBC frame + pad, 60 B per 7.5 ms — instead of 20 ms of PCM.
- **Codec implementation:** macOS ships no SBC codec, so the app implements it. `Audio/MSBCCodec.swift` is
  a from-the-spec mSBC encoder + decoder (16 kHz, mono, 15 blocks, 8 subbands, LOUDNESS, bitpool 26,
  syncword 0xAD). `Audio/MSBCFramer.swift` is the eSCO transport: H2 resync, reassembly across split
  reads, and packet-loss concealment driven by the H2 sequence number (the last good frame faded to zero,
  then silence).
- **Tests:** both files import only Foundation and run in the hardware-free harness, which pins the
  filterbank's prototype table, a 20 dB-plus round trip, CRC rejection, framer resync and a decode check
  against an independent fixed-point reference implementation.
- **Playback:** unchanged. 16 kHz mono voice is pre-warmed; the decoded PCM goes through the same
  `feedPCM` + telephony pre-roll as the narrowband lane. Logs `telephony mSBC 16000 Hz/1ch scid=… — player
  armed`, and adds `plc=<n>` to the per-second `telephony rx=` line whenever concealment ran.
- **Uplink:** the same gate, with an optional trailing codec byte (`[state][rate u32 LE][ch][codec]`; the
  7-byte form means PCM and is what an OFF sends). On codec 4 `MicCapture` cuts the converted capture into
  **7.5 ms / 240 B** frames instead of 20 ms ones, encodes each to a 57-byte mSBC frame, wraps it in an H2
  header with the cycling sequence (0x08/0x38/0xC8/0xF8) plus a pad byte, and sends the 60-byte packet as
  one `CH_MIC` chunk. The box writes each chunk to the SCO socket verbatim, so a chunk boundary is a
  packet boundary.
- The PCM path is byte-identical to before; the codec byte only selects the other branch. `tel=`/`mictx=`
  count chunks: ~133/s per direction under mSBC, 50/s under PCM.

### Android Auto in the Metadata window (2026-09-04)

The Metadata window's Media, Navigation and Phone panes are fed by a second source during an AA
session: the phone's MediaPlaybackStatus / NavigationStatus / PhoneStatus services, decoded in
`AA/AAMetadata.swift` and applied through `MetadataStore.applyAndroidAuto` with the same delta
semantics as iAP2. Navigation shows the phone's maneuver type as a glyph (the AA scheme in use sends
no image), the exit cue, step distance and the phone's own ETA string. State is cleared when the AA
session ends. Wire details: `docs/androidauto/01_SESSION_AND_AV.md` §"Metadata services".

### Metadata window — turn card, seek scrubber, Phones pane

Implemented; not tested on device.
- **Turn card** (Navigation pane, `TurnCardView` in `App/MetadataWindow.swift`): glyph, instruction,
  distance, road; CarPlay from `OCBM/RouteGuidanceModel.swift` (`card`), Android Auto from `applyAANav`. Route
  model rules: `../carplay/05_METADATA_AND_CONTROLS.md`.
- **Seek scrubber** (Media pane, `SeekControl`): shown only with the "Seek from this app" setting saved;
  enabled only when this link declared 0x5003 and the iPhone reported PlaybackSetElapsedTimeAvailable true
  (`AccessoryFeeds.swift` `canSeek`); on release sends 0x5003 SetNowPlayingInformation (ElapsedTime) on
  `CH_IAP_TX`. Wire: `../carplay/05_METADATA_AND_CONTROLS.md`.
- **Phones pane** (`PhonesPane`, model `OCBM/PhonesModel.swift`, owner `PhonesStore`). Inputs: `MGMT_INFO`
  `devices` (bonded BR/EDR addresses), `CT_PHONE_IDENT` (phone in session), `sessionState` records
  (`OCBM/SessionState.swift`). Cards: *Session* (phone, in session / no session, box session number,
  sessions this app run, transport, last replacement notice); *Phones* (bonded or identified phones:
  address, model, OS, bonded, session count, last seen; **Forget** on a bonded entry after a confirmation =
  `boxForgetDevice`; **Refresh**; **Restart wireless** = `boxRestartWireless`); *Session history* (last 50
  entries; end `teardown` / `replaced` / `linkLost`). The box has no phone-select verb: the pane selects no
  phone. Names persist in UserDefaults `phones.knownNames`.

### Android Auto identity file (PKCS#12) and macOS TCC

- Path order (`AA/AAIdentityFile.swift` `resolvePath`): `AA_P12`; `~/Library/Application
  Support/Carlink/headunit.p12` when present; `<checkout>/host/aa-headunit/certs/headunit.p12`
  (`OCBM_ROOT`, else the source tree).
- One read per path on its own thread, bounded 2 s (`defaultTimeout`); a timeout fails the AA start with
  a logged reason naming the consent setting and the Application Support path.
- Observed with the file under `~/Documents` and an ad-hoc-signed rebuild: tccd
  `kTCCServiceSystemPolicyDocumentsFolder … Delaying prompt` at the read; app log `CH_IP transport
  connecting`, no `VERSION_REQUEST`, `box sent IP_CLOSE` ~10 s later. Cause of `IP_CLOSE`: not isolated.

### Settings window — projection-aware, vehicle-centric (reorganised 2026-09-04)

Design contract, API reference, rendering rules and test contract:
`host/MacHost/carlink_macOS/App/Settings/DESIGN.md`. This section states the contract; the tab
files under `App/Settings/` are the implementation. It replaces the T1 plan in
`docs/ops/08_FUTURE_TASKS.md`.

**Source of truth is a neutral profile, not either vendor's schema.** `VehicleProfile` +
`AdapterSettings` (`App/Settings/VehicleProfile.swift`, Foundation-only) describe the car and the box
in words that belong to neither vendor: panel geometry, insets, theme, driver position (left / right /
center), an 8-member driving-restriction set, powertrain, input devices, audio and metadata feeds,
plus quarantined `carPlay` / `androidAuto` extension blocks for what only one phone consumes. Two
renderers consume it:

- **CarPlay** — `VehicleConfigModel.yaml`, the Apple-schema document pushed to the box at SUBSCRIBE.
  The emitter's TEXT is unchanged and stays in `App/SettingsWindow.swift` under the string anchors
  `tools/regen_app_yaml_fixture.py` extracts; the fixture drift guard in `tests/run_tests.sh`
  governs. No existing configuration emits different bytes, with one exception: since 2026-10-19
  (owner decision) the emitter writes `wifi_ap: true|false` on EVERY push, so every document has a
  `wifi_ap:` line and the fixture was regenerated with `wifi_ap: true`. The box reads an absent
  `wifi_ap` as enabled.
- **Android Auto** — `AACapability(profile:adapter:warn:)` (`AA/AACapability+Profile.swift`), in-process,
  into the protobuf `gal.ServiceDiscoveryResponse`. Before 2026-09-04 the AA engine took a six-value
  snapshot of the CarPlay model (`AACapability.init(config:)`: main width/height, max fps, name,
  `nightMode`, `rightHandDrive`); density, driving restrictions, voice rate and the metadata services
  were constants or `AA_*` environment levers. It now renders from the neutral profile: `display.panel` → resolution tier (+ margins when `androidAuto.fitPanelWithMargins`),
  `panel.dpi` → density, `appearance.theme` → the `night_mode` sensor (`auto` = this Mac's appearance,
  resolved at the AppDelegate call site), `driverPosition` → wire 2 / 1 / 3, `restrictions` → the
  `driving_status` mask, `video.hevcAllowed` / `androidAuto.preferHEVC` → codec,
  `androidAuto.marginAnchor` (`auto` default / `center` / `top`; bench override `AA_MARGIN_ANCHOR`) →
  placement of the visible rect in a margin-declared codec frame and the `UiConfig.margins` split
  (`center`/`auto` even; `top` all margin on bottom/right, unverified on a device; `auto` measures the
  first decodable IDR), `androidAuto.contentInsetsSource` (`off` default / `panel` = `display.insets`
  scaled to visible px, rounded up / `custom` = `androidAuto.contentInsets`, visible px) →
  `UiConfig.content_insets`, `androidAuto.stableContentInsetsEnabled` (default off) +
  `stableContentInsets` → `UiConfig.stable_content_insets` (field 3; number from the gearhead 17.5
  decompile, phone effect unverified), `androidAuto.clusterDisplay` (default off; requires `altDisplay`;
  sink: `../androidauto/01_SESSION_AND_AV.md` "Cluster video sink"), `input.touchscreen.multiTouch` (default off; requires a declared touchscreen) → two-finger
  trackpad gestures sent as multi-pointer `TouchEvent`s (no service-discovery field). Both: not tested on
  a phone; wire: `../androidauto/01_SESSION_AND_AV.md`. Inset sets are sent
  only when non-zero and legal (`AAInsetsRule`); wire behaviour: `../androidauto/01_SESSION_AND_AV.md`
  "Safe area and content insets". Approximations the
  renderer had to make are recorded as `negotiationNotes` and shown in the Vehicle tab. Bench `AA_*`
  variables still override; they are test fixtures, not vehicle facts.

**Tabs** (width 460; height per pane: Vehicle 620, Adapter 520, Diagnostics 280): **Vehicle** (the neutral profile; sections Identity & branding, Display,
Appearance, Driving, Vehicle, Input, Audio, Data feeds), **Adapter** (wireless radios, hot hand-over,
pairing, Wi-Fi access point, Android Auto projection, app-driven SETUP, then the live box state that was
the adapter/management tab), **Diagnostics** (the Box Log stream toggle + cap, the Stream Performance
section `StreamPerfSection`; the Adapter tab duplicates neither; and
*Audio Timing (experimental)*: "Report audio playout position to the box", UserDefaults
`feedbackPlayoutReport`, default off; on = `OCBMAVBridge` sends `INPUT_PLAYOUT` reports on `CH_INPUT`, at most
1/s per stream, for the box's `POST /feedback` reply — `../carplay/02_SESSION_LIFECYCLE.md`; not tested on
device). Each feature renders as: neutral
control → one badge per projection (supported / limited / unsupported) → per-protocol explanation rows
→ badged sub-groups for protocol-exclusive keys → a value note when the current value has one. Protocol
names appear only in those rows; the save bar and the reboot / NCM alerts are worded neutrally.

**CarPlay iAP2 feed settings (Vehicle tab).** All default off, persisted as `vc.*`, carried in
`CarPlayExtensions` (profile round-trip); applied at the next iAP2 link (wired: replug). Emitter:
`YamlEmit.metadataAddRows` / `routeGuidanceDisplayBlock` (`App/VehicleConfig.swift`); host senders:
`Vehicle/AccessoryFeeds.swift` (`AccessoryFeedsService`) over `CH_IAP_TX`. Box declaration rules:
`../carplay/04_CAPABILITIES_AND_CONFIG.md`; wire: `../carplay/05_METADATA_AND_CONTROLS.md`. Device results, AirPlayTunnel
arm: `../carplay/05_METADATA_AND_CONTROLS.md` §5.8 (route guidance limits), §5.9 (feeds). Usb arm and `power_source`: not
tested on device.

| Control (section) | Pushed | App behaviour |
|---|---|---|
| Declare vehicle status (Vehicle) | `iapConfig.vehicleStatus` (Identify param 21) + `metadata.add: [vehicle_status]` (0xA100/0xA101/0xA102); `VehicleConfigModel.vehicleStatusUnlocked = true` | 0xA101 of the simulated values (Vehicle Data window, `veh set`); send rules: `../carplay/05_METADATA_AND_CONTROLS.md` §5.9 senders |
| Offer USB power to the iPhone (Vehicle): available current 0/500/1000/1500/2100/2400/3000 mA (0xAE03 param 0 values, `tools/i2mspec_dump.py --message 0xAE03 --text`), battery should charge | `metadata.add: [power_source]` (0xAE03; the box declares it on the wired arm only) | 0xAE03 PowerSourceUpdate after each `iapIdentified` record with arm `usb` whose `sent` carries 0xAE03, and on a setting change; the value is the setting, not a port measurement |
| Seek from this app (0x5003) (Data feeds) | `metadata.add: [now_playing_set]` | Metadata window seek scrubber |
| Route guidance display limits (Data feeds) | `iapConfig.routeGuidanceDisplay` (Identify param 30 subs 2–8; keys per `../carplay/04_CAPABILITIES_AND_CONFIG.md` §2a); empty field = not emitted; 0…65535 | — |

Audio-format rows: `in:` token rule (`CarPlayExtensions.AudioFormat.refusingUnserved`):
`../carplay/04_CAPABILITIES_AND_CONFIG.md` §2a.

**Bundle identity** (2026-11-11; wire format in `docs/ocbm/00_PROTOCOL.md`, *Bundle identity*). The Adapter
tab's box state opens with a **Bundle** section, and Window ▸ Adapter / Phone Info prints the same as text:
the 12-hex short `content_id` (full id in the tooltip and the text view), the state, and commit /
built when `MGMT_INFO` supplied them (a bundle is always the one complete OCBM set; it has no profile). `ok` is a green seal; `MIXED` and `CORRUPT` are upper-cased, bold, red
with a warning symbol; a dirty build adds an orange `DIRTY` row; `unchecked` and a state byte this build does
not know are orange cautions; `absent` is neutral. A mixed, corrupt or dirty bundle is also flagged in the
collapsed *Box state* header, beside the stale marker. Two sources feed it: the `CT_HELLO_ACK` tail
(`OCBMClient.boxBundle` / `onBoxBundle`, read at connect; a 7-byte ACK from an older box is "no bundle
information", and no ACK length or tail content gates the handshake) and the snapshot's optional `bundle`
object (`CCPAInfo.BundleInfo`, whose decode never fails the snapshot). `BoxBundleSummary.merge` reconciles
them: the later report wins, and a kept snapshot lends its commit / built / dirty to the ACK's id
only when its own `content_id` is that same id, so a re-flashed box never shows the previous bundle's commit.
A box that reports neither shows no Bundle section.

**Phase 3 — presentation — LANDED 2026-09-09** (commit 9c7191a; designed 2026-09-05, contract in
`App/Settings/DESIGN.md` §11). Problem: the Vehicle tab had ~95-105 form rows because every honesty mechanism
(badge row, two explanation rows, provenance glyph, value note) costs permanent vertical space. Shipped:
each section is a collapsed-by-default disclosure (`CollapsibleFeatureSection` in `FeatureBadges.swift`), the
pane switcher is a real `NSToolbar` tabs group built in `SettingsWindowController` (`SettingsWindow.swift`;
SwiftUI has no bridge for it), the window is non-resizable at width 460 and sizes its height per pane, the
title reflects the pane, and the last pane is restored. The Save decision was settled 2026-09-08: **auto-save,
no Save control** (DESIGN.md §11.9, option 3). It is not implemented: Phase 3 left Save alone, and the Vehicle
and Adapter tabs keep their `Save` buttons and `⌘S`. The change is cosmetic: no binding, no emitted byte and no
`FeatureMatrix`/`FieldInfo` string changed. Deployment target is macOS 27.0 only, so there are no
`if #available` guards. Liquid Glass is not applied: Apple reserves it for the control layer and the SDK
exposes no `Form`/`Section` glass API.

**Provenance lives on `FeatureMatrix`** (`App/Settings/FeatureMatrix.swift`): 22 features × 2
projections, each with a support level, the vendor's term and key, the effect, and a dated verification
(device-proven / unverified / refuted), plus value-dependent notes. It is also the placement table for
exclusive keys and the two-way restriction mapping (`carPlayLimitedUIElements`,
`androidAutoDrivingStatus`; `typicalDriving` ⇒ AA mask 26, the value `AASession` used to hardcode;
keyboard and keypad share AA bit 2; media/other lists have no AA bit, video/voice/configuration no
CarPlay element — a projection that cannot express a member says so).

**Verification state as of 2026-09-04:**
- **AA codec tiers:** all nine are device-verified (Pixel 10 / gearhead 17.5, wireless, one at a time —
  `docs/androidauto/01_SESSION_AND_AV.md`). The evidence is per **(tier, fps)**: tiers 1/2/3/6 ran at
  60 fps, tiers 4 and 5 at both 30 and 60, tiers 7/8/9 at 30 only. 3840×2160 is proven at 30 and 60; a
  pairing like 1080×1920@60 has never run. 2560×1440 declared as H.264 is refuted (the phone answers
  "not allowed for the codec type").
- **CarPlay metadata tiers:** `extended` is device-proven on the AirPlayTunnel arm (twice: 2026-07-25 at
  340 B and 2026-08-10 at 342 B Identify, `0x1D02` accepted — `docs/carplay/05_METADATA_AND_CONTROLS.md`
  §5.3/§6.6) and NOT proven on the wired arm, where no `extended` Identify has been run. The only
  `extended` rejection on record (§6.1, an earlier form without the Stop ids) was on the tunnel arm and
  is why the Stop fields exist. `all` is **REFUTED** on the tunnel arm (device evidence 2026-08-10, §
  the tier-`all` box: iOS named the `voice_over_cursor` ids, and skipping them still drew a generic
  param-6 reject).
- **Warning:** a `0x1D03` identification reject is unrecoverable within a session — params 6/7 are
  `REQUIRED_IDENT_PARAMS`, the retry is byte-identical, and CarPlay stays dead until the phone is
  unplugged and replugged. `all` must never be the default.
- **Unverified on a device:** driver position CENTER (wire 3) and AA voice at 24 kHz.
- **Recorded in the profile but NOT sent:** status-bar policy, powertrain.
- AA content insets: see `../androidauto/01_SESSION_AND_AV.md` "Safe area and content insets".

**Two export artifacts, deliberately not merged.**
- Vehicle tab ▸ *Generated YAML* disclosure + *Export YAML…* (CarPlay-badged) writes the RENDERED
  Apple-schema document — the bytes the box receives.
- Vehicle tab ▸ *Profile document* (Import… / Export… / Presets) reads and writes the NEUTRAL
  `VehicleProfileDocument`: JSON with a YAML-shaped key layout, `*.vehicleprofile.json`, Foundation's
  coder with sorted keys and pretty-printing, so equal documents are byte-equal and re-encoding is a no-op.
  - It carries `schemaVersion` (1) with a per-version migration ladder; a newer schema is refused, not
    guessed at.
  - A missing key at ANY depth takes that field's default (since 2026-09-04; before, decoding was
    all-or-nothing below the top level, so one new nested field would have refused every exported
    profile). Only fields declared without a default are required: `BrandIcon.pngBase64/width/height`
    and `ConnectorSpec.type`.
  - It is JSON, not a hand-rolled YAML subset, because docs/carplay/04 B3 lost a pushed document to one
    unescaped quote.
- **Presets:** sixteen ship — the fixture-locked default, ten derived from Google's DHU `config/*.ini`,
  five from Apple's CarPlay Simulator templates. `all_720p` / `loaded_720p` are one entry: the files are
  not identical, but their only difference is `loaded_720p`'s `[sensors]` block, a runtime feed rather
  than a profile fact (`docs/ops/03_REFERENCE_INDEX.md` §F).
- **Clamp:** `dhu-6in` (750×450) is below the app's 800×480 floor and is clamped on load with a notice,
  not silently loaded at a different geometry. The clamp is NOT CarPlay-only: `clampInPlace()` runs on the
  model before EITHER renderer sees it, so Android Auto gets 800×480 too and only the 6.0" diagonal
  survives the load. Google's `default_6in.ini` expresses that panel as tier 800×480 with
  `marginwidth 50` / `marginheight 30` (visible 750×450, pixel-exact); this app declares the whole tier
  and scales ×0.94 to the panel, which the AA renderer states in a negotiation note.

**Persistence is unchanged:** UserDefaults `vc.*`, the observable `VehicleConfigModel`.
- New neutral keys (`driverPosition`, `theme`, `dpi`, `diagonalInches`, status-bar and AA-only
  restriction flags, `wifiAccessPoint`, voice rate, telephony-over-projection, the three metadata feeds,
  the two AA extension flags) default sanely when absent.
- A one-shot `vc.profileKeysV1` migration seeds `driverPosition` / `theme` from the legacy
  `rightHandDrive` / `nightMode` booleans exactly once. Those two are still written to UserDefaults
  `vc.*` as DERIVED values so a downgrade reads something sane.
- `nightMode` is UserDefaults only: the pushed YAML has carried neither key since 2026-09-02
  (`crates/vendor/receiver/src/vehicle_config.rs`, the `EMITTED_BUT_UNREAD` comment).
- **2026-09-05: `rightHandDrive` returns to the pushed YAML**, derived from `driverPosition == right`,
  because it is a CarPlay `/info` boolean (R14G17 `AirPlayCommon.h:1103`); the box parses it and emits
  `/info rightHandDrive` — device-verified 2026-09-05 over wireless CarPlay: `true` moved the app rail,
  status bar and app-grid button to the right edge (docs/carplay/04_CAPABILITIES_AND_CONFIG.md
  §rightHandDrive).
- Nothing else new is pushed to the box except `wifi_ap:`, written on every push (`true|false`) since
  2026-10-19.

**Vendor reference files.** Apple's CarPlay Simulator ships `VehicleConfigs/Configs/*.yaml`; Google's
Desktop Head Unit ships the same kind of thing as `config/*.ini` (see `docs/ops/03_REFERENCE_INDEX.md`
§F). Neither is a wire format: CarPlay's goes out as the AirPlay `/info` plist plus iAP2 Identify
parameters, Android Auto's as `gal.ServiceDiscoveryResponse`.

**Tests.** `host/MacHost/tests/SettingsTests.swift` (`runSettingsTests()`, wired into
`run_tests.sh` / `main.swift` by the integrator) covers the document round-trip and determinism, all
presets, schema tolerance, the on-disk read/write path, the restriction mapping in both directions,
`FeatureMatrix` completeness, the neutral → Android Auto rendering, and the `vc.profileKeysV1`
migration. The migration body is `VehicleProfileKeyMigration` in the Foundation-only
`App/VehicleConfig.swift`; `VehicleConfigModel.migrateProfileKeysV1(_:)` in `SettingsWindow.swift` (which
the harness cannot compile) delegates to it, so the harness runs the shipped code path against a
throwaway defaults suite.

### Android Auto in Settings ▸ stream performance (2026-09-03)
`StreamPerfSection` reads the OCBM decrypt layer's accumulators, which AA traffic never reaches (it
rides `CH_IP` → `AASession`), so an AA drive showed four all-zero CarPlay rows. `AASession`
publishes its own 1 Hz counters as an `AAStatsSnapshot` value (`OCBM/StreamMetrics.swift`, beside
the CarPlay rate math so the harness can test it) through a `Mutex` box, and the monitor's existing
1 Hz sampler converts it with `AARates.between` — per-second rates, never raw totals, with the
transport labelled from the box's projection mode. The rows hide when no AA session is publishing and
age out after 5 s if its loop stalls; `/tmp/carlink_metrics.json` gains a matching `aa` object (null
when no AA session), including the box-side `telephonyRxPerSec` / `micUplinkPerSec` from the lane
above.

### 4K@60 optimization track (primary goal — user directive: retain 4K@60, deliver clean stable video)
iOS negotiated 3840×2160 @ maxFPS 60 and the box is NOT CPU-bound (load ≈0.9). Clean 4K is therefore a
transport-efficiency and recovery-correctness problem, not a resolution problem. Ordered path:
1. **Frame-cap fix — DONE (host).** Raise the reassembled video-message limit to 16 MB so 4K IDRs are not
   rejected. Expected on its own to let keyframes land and clear the constant poisoning.
2. **Backpressure, not drop — DONE (ocbmd).** Gate the video read on the out-queue draining so a
   slow pipe throttles the iPhone's encoder (Apple flow control) instead of dropping P-frames. Fewer/zero
   drops → continuous seq → no poisoning. Per-stream out-queues; video gated on its own backlog, audio
   never gated (`box/ocbmd/src/main.rs`; caveats in `docs/carplay/06_AV_PIPELINE.md`, flow-control row).
3. **Renderer keyframe recovery — DONE (host).** `decoder.onNeedsKeyFrame → requestKeyframe()`.
4. **Forward-path efficiency (next).** Cut the `carplayd → :9001 → ocbmd` local-TCP-loopback copies (unix
   socket / splice) so the box sustains 4K@60 bitrate headroom and backpressure rarely engages. The stock
   firmware forwarded 4K@60 with no drops on this hardware; the target is parity.
5. **HEVC — DONE** (see Tier 4: full `.hevc` decode path, three gates armed per connection by `enablesHEVC`,
   app default ON). It halves the bitrate versus H.264.

### Host decode pipeline — bounded FIFOs, off the main thread (2026-09-03)
`Video/VideoDecoder.swift` moves each frame across two hand-offs: USB read queue → `decodeQueue`
(parse + sample-buffer build), then `decodeQueue` → `renderQueue` (`Receiver.enqueueImmediately`). Both
hand-offs are `AVCCFastPath.FrameFIFO`, a bounded FIFO whose depth defaults to **3** (the incoming frame
plus a two-frame consumer cushion); before this pass both were depth-1 latest-wins slots, and the
render hand-off ran on the main thread. Overflow policy:
- A frame is **protected** if it is an IDR *or* the frame immediately following an IDR, decided in
  stream order at push time and carried with the frame (an eviction never re-labels its neighbours).
- Overflow sheds the **oldest unprotected P**. If a keyframe already sits behind the hole — or the
  incoming frame is one — the chain repairs itself within `depth` frames and **no** keyframe is
  requested; this also cuts keyframe-request churn.
- If every queued frame is protected and the newcomer is a P, the **newcomer** is dropped and a keyframe
  requested (the old "P over IDR" rule).
- If every queued frame is protected and the newcomer is an **IDR**, the oldest frame is evicted anyway.
  Refusing an incoming IDR would orphan every P that references it (~2 s of poison); evicting one queued
  frame costs at most the frames behind it, which that IDR repairs almost immediately.

The **producer is never blocked** on either hop: a full FIFO always resolves to a drop, so a stalled
consumer cannot back-pressure the USB read path. The live-UI rule ("drop on backpressure, never
buffer") holds; only the *choice of victim* changed. Depth knobs: `maxDecodeDepth` /
`maxEnqueueDepth`. AA raises the decode hop to 64 to absorb VideoToolbox's one-time warm-up burst;
`1` reproduces the old table exactly (the harness asserts this against the retained
`AVCCFastPath.resolveSlot` oracle, not a copied table).

**The render hand-off (`drainEnqueue`) runs on `renderQueue`, a dedicated serial `.userInteractive`
queue; nothing on the frame path touches main** (the one remaining `DispatchQueue.main.async` in the
file is the `onDimensions` window-sizing callback, which is UI). This is API-legal: in the macOS 27
AVFoundation swiftinterface
`AVSampleBufferVideoRenderer.Receiver` is neither `Sendable` nor `@MainActor` — `sampleBufferReceiver(adding:)`
returns it `sending`, i.e. a single-owner object transferred into one isolation domain, and Apple's own
usage example enqueues from a client-chosen serial queue, never main. `receiver` is built on the main
actor in `init` (the transfer point) and afterwards is touched only from `renderQueue`
(`enqueueImmediately` plus both `flush()` call sites); `synchronizer` and `displayLayer` stay
main-confined and are never read after init. `flush()` gains stronger ordering: decodeQueue →
renderQueue, a serial-queue guarantee, instead of racing the main thread's UI work.

**Latency is measured, not asserted**, because a queue trades frame loss for delay:
`VideoDecoder.wrapLatencyMs` (arrival → `CMSampleBuffer` built) and `.handoffLatencyMs` (arrival →
handed to the renderer), EWMA α=1/8, printed as `wraplat=<main>/<alt>ms` (`wrap>handoff`) in the `AVmon`
line and as per-stream `wrapLatencyMs`/`handoffLatencyMs` in `/tmp/carlink_metrics.json`. These names
replaced a first-session `decodeLatencyMs`/`declat` that measured the same zero-copy buffer wrap
(~0.1 ms) but implied VideoToolbox decode time — `Receiver` exposes no `VTDecompressionSession` and no
per-frame decode completion (its only feedback is `didFailToDecode`/`requiresFlushToResumeDecoding`/
`failed`), so the top-level JSON `decodeLatencyMs` key stays `null`, reserved for a build that routes
frames through an explicit decompression session. Read `handoffLatencyMs` beside `dropFps`: the fix
works when `dropFps`≈0 and `handoffLatencyMs` stays inside one frame interval. If it climbs, the
depth-3 cushion is buying latency instead of frames.

**Status:**
- **Bounded-FIFO change (both hops): measured on device.** Drops fell from a sustained trickle to a
  start-of-session-only burst (30 `evict-oldest-P`, all on the ENQUEUE hand-off, in the first 25 s, then
  none). That burst is why the hand-off moved off the main thread.
- **Off-main-thread `renderQueue` change: measured on device** (2026-09-04 03:21Z session,
  `docs/ops/04_OPEN_ITEMS.md`): 1 eviction and 1 keyframe request at session start and 0 decode failures,
  down from 30 evictions with the bounded FIFO alone. Steady-state `dropFps` and `handoffLatencyMs` are
  not recorded there.

### Bench control surface — `ControlServer` (`CARLINK_CTRL_PORT`), 2026-09-07

`App/ControlServer.swift` is a localhost line protocol that drives the app's INTENTS programmatically:
off unless `CARLINK_CTRL_PORT` is set, bound to `127.0.0.1` only, one command per line, one reply line
per command (`printf 'get session\n' | nc 127.0.0.1 $CARLINK_CTRL_PORT`). Design rules, each from a
past bug:
1. Every actuation goes through `ControlsBridge` exactly like the UI buttons (a side path to the
   transport would hide the routing bug under test).
2. `set` is an explicit allowlist that writes the same `VehicleConfigModel` fields the form writes (a
   generic writer could push a YAML the emitter has never seen).
3. Every read is one-line JSON and side-effect-free. Replies are serialised by `JSONLine`
   (`App/LineSocketServer.swift`): a non-finite number becomes `null`, a non-JSON value its description;
   `ERR could not serialise` only when the sanitised object is still invalid.

| Verb | Reply | Notes |
|---|---|---|
| `key <home\|back\|select\|up\|down\|left\|right\|play\|pause\|playpause\|next\|prev\|answer\|end\|assistant>` | prose | D-Pad / media / telephony panels |
| `knob <select\|home\|back\|cw\|ccw\|up\|down\|left\|right>` | prose | the knob panel — a separate call-site set from `key` |
| `tap <x 0-10000> <y 0-10000>` | prose | down+up through the view's real touch path |
| `drag <x1> <y1> <x2> <y2> <ms>`, `pinch <cx> <cy> <scaleFrom> <scaleTo> <ms>`, `scroll <dx> <dy> [ms]` | JSON | scripted gestures (`GestureScript`), same 0–10000 space, fed timed to the trackpad entry points: one finger via `injectTouch` (CarPlay and AA), two fingers (`pinch`, `scroll`) via `injectTouchTwo`, CarPlay only and only when the pushed config arms `touchScreenSupportsMultiTouch`. A second gesture before the first ends is refused. Reply `{ok, gesture, fingers, steps, durationMs, note}` or `{ok:false, reason}`; `ok` = accepted for send |
| `dark\|night\|limitedui <on\|off>`, `siri`, `status` | prose | |
| `get session\|box\|av\|profile\|aa\|viewarea\|presets\|gps` | JSON | read-only |
| `get veh` | JSON | `AccessoryFeedsService.json()`: `simulated`, `vehicleStatus` {setting, declared, subscribed, selectors, wanted, values, sent/ok/fail/writeFailed, starts/stops, lastFailWhy, lastBody}, `powerSource` {setting, availableCurrentMa, shouldCharge, linkReady, sent/ok/fail, lastFailWhy, lastBody}, `nowPlayingSet` {setting, declaredOnLink, setElapsedAvailable, canSeek, sent/ok/fail, lastElapsedMs, lastFailWhy} |
| `veh set <field> <value\|none>` | JSON | simulated VehicleStatus value (= Vehicle Data window card); fields `rangeKm rangeElectricKm maxRangeElectricKm outsideTemperatureC batteryMinKWh batteryCurrentKWh batteryMaxKWh displayedBatteryPercent` (numbers), `rangeWarning charging` (true/false), `activeConnector` (connector name), `chargePowerKW` (number), `chargingParameterJSON consumptionParameterJSON` (0xA101 26/27 override, ../carplay/05_METADATA_AND_CONTROLS.md §5.9 EV routing); `none` clears. Reply = `get veh` + `ok`, or `{ok:false, reason}`. VDP add-on fields (sent as `updateNotify`, refused while the accessory toggle is off): `climate.<field>` (`hvacOn acOn maxAC maxDefrost driverOn driverTargetC driverCurrentC passengerOn passengerTargetC passengerCurrentC fanOn fanLevel fanAuto recirculation autoClimate zonesSynced`; with `climate.full`: `frontDefrost rearDefrost driverSeatLevel driverSeatOn passengerSeatLevel passengerSeatOn`), `radio.<field>` (`source FM\|DAB`, `frequency <kHz>`, `station <id>`, `playing`, `seek up\|down`, `fmStations <kHz>:<name>,…\|default`, `dabStations <name>,…\|default`; rest of the line), `cluster.zone1\|zone2 <url>\|none\|map\|instructioncard\|charging\|notification` (needs `clusterContent`). Reply = `vehicle` (`climate`, `radio`, `cluster`) + `ok` |
| `veh cluster next [zone1\|zone2]` | JSON | next zone url preset (default zone2) as `updateNotify`; needs `clusterContent` |
| `veh notify <title>\|<text>\|<symbol>`, `veh notify close` | JSON | MinimalRemoteNotification values (≤ 256 characters each; symbol = SF Symbol name, default `info.circle`), then zone 1 temporary content `minimalRemoteNotification://` `on` true; `close` = `on` false ([3P] LIVI sequence). Needs `clusterContent` |
| `cluster none\|map\|card\|app\|zoomin\|zoomout\|keyframe` | JSON | Controls window cluster content (`none` / `map` / `card` / `app` = `CMD_NAV_STOP` / `CMD_NAV_START` / `CMD_NAV_CARD` / `CMD_NAV_APP`; box cluster forward gate, ../ocbm/00_PROTOCOL.md), zoom commands, alt IDR request. Reply `{ok, cluster, note}`; result in `get session` `ultraPresentation` |
| `get box` | JSON | `MGMT_INFO` re-queried on SUBSCRIBE, at streaming start and by Adapter tab Refresh (`infoUpdatedAt`); `daemons` {`ocbmd`, `iap2d` (= `iap2dWired`: wired iAP2 daemon only; false during wireless CarPlay, whose iAP2 runs in carplayd), `iap2dWiredOnly: true`, `airplayd`, `carplayWireless`} (`OCBM/HostDiagnostics.swift` `BoxSnapshotFields`) |
| `get session` `routeGuidance` | JSON | `{requestedAt, firstRecordAt, stalled, previousSessionHadGuidance}` (`RouteGuidanceWatchdog`): request = `iapIdentified` `sent` containing 0x5200; stall = no `routeGuidance` record 10 s after it while VDP RouteSharing SharingState (iid 261) = 3 or RouteStatus app name (iid 271) is non-empty, or when the previous session had guidance; one log line per request |
| `get aa` `evSensors` | JSON | Android Auto EV sensors: `wouldDeclare` (types 6/23, fuel / EV connector types), `nowFuel` / `nowEnergyModel` from the EV profile, session started types, sent counters, last values, VEM hex (../androidauto/01_SESSION_AND_AV.md sensors) |
| `set aashareevdata on\|off` | JSON | `androidAuto.shareEVData` (default off; declares only with an electric engine type) |
| `set focusclick on\|off` | JSON | Settings "Pass window-activating click to the phone" (`FocusClickPolicy`, UserDefaults; default on) |
| `set ultraprobe.<option> <value>` | JSON | `accessory.<id> on\|off`, `accessories a,b,…\|all\|none`, `displaypanels`, `displayplugins`, `uisync`, `uisyncwithouttheme`, `filetransfer` (on\|off), `filetransfer.reply empty\|opack-empty\|echo-keys\|none`, `themeasset <identifier>:<version>[:<sdk version>]\|none`, `themedisplays <centre id>,<cluster id>\|none`, `clusteridentifier off\|panel\|info`, `clusterknob`, `themegeometry` (on\|off), `clustervideo auto\|on\|off`, `cluster.zone1\|cluster.zone2 <url>\|none\|map\|instructioncard\|charging\|notification`; accessory ids include `climate.full`, `radio`, `clusterContent`; `get session` `ultraProbe` shows the options. Pushed keys: ../carplay/04_CAPABILITIES_AND_CONFIG.md §2a |
| `set startsession.<option> <value>` | JSON | `carplay_start_session` lever (../carplay/02_SESSION_LIFECYCLE.md §4.5): `wired`, `wireless`, `mutualauth`, `themeassets` on\|off; `sourceversion`, `sdkversion` 1–64 printable characters\|none; `securitytype` 0–255\|none. Reply `stored` (also `get session` `ultraProbe.options.startSession`) = `{wired, wireless, sourceVersion, sdkVersion, mutualAuth, themeAssets, securityType, pushed}` (`pushed` = the YAML `save` emits). Not pushed until `save`; wired applies at the next `iap2d` start (replug), wireless at the next Bluetooth session |
| `theme on\|off`, `theme fetch <id>:<version> [force]`, `theme get`, `theme use` | JSON | theme catalog fetch, below. `on\|off` = the app setting (applies at once, not pushed); `fetch` blocks the socket thread up to 180 s, a stored theme is returned without network unless `force`; `use` = "Use this theme" (not saved). `fetch`/`use` refuse while the setting is off |
| `veh seek <ms>` | JSON | 0x5003 ElapsedTime when `canSeek`; else `ok:false` with the three conditions |
| `get vdp` | JSON | VehicleDataProtocol state, fields below |
| `set vdp <iid> <value>` | JSON | iid decimal or `0x…`; car-owned iids only (../carplay/03_SDK_GROUND_TRUTH.md §6); value = rest of the line (`""` = empty string; bool `true/false/on/off/1/0/yes/no`; enumerations by number or Apple name). Reply `{iid, name, ok, sent, text}` or `{ok:false, reason}`. Value saved (below). Never written into the pushed YAML |
| `set vdp reset` | JSON | = Vehicle Data window "Reset vehicle data values": saved values removed, app defaults provided (changed values of registered iids sent as `updateNotify`). Reply `{ok, reset, sent, car:[{iid, text}]}` |
| `preset <id>`, `set <key> <value>`, `save` | JSON | `save` commits; it lands at the next SUBSCRIBE. A document over `OCBM.maxSubscribeYAML` (65514 B) is not committed: `save` answers `{ok:false, reason:"config too large: <size> > 65514", wasDirty}` without a modal (`save(interactive: false)`, `lastSaveRefusal`); Settings Save shows the same reason in an alert (size budget: ../carplay/04_CAPABILITIES_AND_CONFIG.md §What's applied vs parse-only). **Clamps are reported, not silent** — see below. Keys: `width height fps dpi hevc androidauto aaprovidelocation aacluster aainsets aastableinsets wireless wifiap mfitestsigner ultraprobe multitouch theme driverposition statusbaredge physicalmm` (`aacluster on\|off` = `androidAuto.clusterDisplay`; `multitouch on\|off` = `touchScreenSupportsMultiTouch`, reply adds `pushed` (whether the last pushed config arms it); the box arms the two-contact HID descriptor at the next phone session after `save`) (`ultraprobe on\|off`: pushes `data_streams`, `setup_features`, `info_extensions`, ../carplay/04_CAPABILITIES_AND_CONFIG.md §What's applied vs parse-only) |
| `set aainsets <top,left,bottom,right>\|panel\|off`, `set aastableinsets <top,left,bottom,right>\|off` | JSON | AA content / stable insets in visible px; an illegal set is stored and not sent; the reply and `get aa` carry `insets` (the resolved plan). Applies at the next AA session after `save`. `set aauimargins` returns ERR (removed; margins accompany every `UiConfig` on a margin tier) |
| `viewarea arm <WxH@X,Y>` / `viewarea off` (alias `viewarea arm off`) | JSON | arm the second main view area through the model |
| `viewarea request <index>` | JSON | command a view-area transition |
| `shot [path]` | JSON | PNG of the current decoded main-lane frame |

Bench verbs `drag`, `pinch`, `scroll`, `set multitouch` on device (CarPlay, Apple Maps; C2Air V821B, wireless; overlay `20261208T1307Z` (`1b95da1`); macOS app CFBundleVersion 17; iPhone19,2 iOS 27.3): with
`multitouch on` saved and pushed, `pinch` zoomed the map, two-finger `scroll` tilted it, `drag` panned it; box
`[input] #n down|move|up x=… y=… hid_sent=true` per contact; with multitouch off `pinch` replied `ok:false` with the
`touchScreenSupportsMultiTouch` reason. `veh seek`: `../carplay/05_METADATA_AND_CONTROLS.md` §5.9. `get veh`, `veh set`,
`set aacluster`: not tested on device.
Logging (`OCBM/HostDiagnostics.swift`): one app-log line per touch contact start/end with origin (`mouse`, `bench tap`,
`bench gesture`, `focus click`); one line per ControlServer verb, secret-looking values redacted. Device results, build-18 run (C2Air overlay `20261208T1439Z`, `fc60057`; macOS app CFBundleVersion 18; iPhone19,2 iOS 27.3, wireless): `get box` `status: Connected`, `iap2dWiredOnly: true`, `iap2d: false` while streaming
wirelessly. Watchdog: `stalled: false` with guidance flowing (record 3.5 s after the request); three
reconnects with a route active: 1 record 0.7 s after the request; 2 navd `TurnByTurn → NoDestination` at reconnect,
no record, `stalled: true` (cause unknown); 3 no record, `stalled: false` (`previousSessionHadGuidance` false after 2).
`ultraprobe.displaypanels`, `.themedisplays`, `.themeasset`, `.filetransfer`, `.filetransfer.reply empty`: used on device
(../carplay/05_METADATA_AND_CONTROLS.md §1.9 conditions). `ultraprobe.clusteridentifier`, `.clusterknob` (build 25),
`.themegeometry`, `.clustervideo`, `get session` `ultraPresentation` (build 26), `.accessory.climate`, `.climate.full`,
`.nowPlayingInformation`, `.radio`, `veh set climate.driverTargetC` (build 27): used on device (../ops/04_OPEN_ITEMS.md
CarPlay Ultra). `.accessory.clusterContent`, `.cluster.zone1|zone2`, `veh set cluster.*`, `veh cluster next`,
`veh notify`, `veh set radio.*`, `evSensors`, `focusclick`, touch/verb log lines: not tested on device.

`get session` vehicle-data fields (`UltraProbeTracker`, `OCBM/SessionState.swift`; `DataStreamRelay`;
reset when the OCBM link drops):

| Field | Content |
|---|---|
| `setupProposedFeatures` | last phase-1 SETUP request `features`, verbatim; null = none relayed (box-driven SETUP relays none) or no `features` array |
| `setupProposed` | `{requests, vehicleStateProtocol, uiSync, videoPlayback}` (tokens: ../carplay/03_SDK_GROUND_TRUTH.md §3) |
| `vdpProbe` | key name retained; app-side counts (not a box record) from relayed VDP streams (`DS_OPEN` = `streamUp`, `DS_CLOSE` = `streamDown`, each phone message = `frame`): `streamUp`, `streamDown`, `frames`, `frameBytes`, `framesByLane`, `commands` (per `command` name), `lastKeys`, `unknownEvents` |
| `dataStreams` | `CH_DATASTREAM` relay (null = no OCBM link): `open` [`{stream, session, clientType, received, receivedBytes}`], `opened`, `closed`, `sent`, `sentBytes`, `boxErrors`, `lastBoxError`, `undecodable` |
| `ultraProbe` | `{stored, pushed}`: the setting, and `ultraProbeVehicleState` of the config last pushed (null = none) |
| `ultraPresentation` | `themeGeometry` `{inForce, blocker, target, userValues, model}`, `clusterGate` `{enabled, phase, content}`, `clusterWindow` `{clusterMode, title, visible, display, decoded, content, frames, fps, state}`, `mainCrop` `{active, coded, viewArea}` (CarPlay Ultra presentation, below) |

**VehicleDataProtocol (macOS app).** The box relays the two VDP streams unparsed (`CH_DATASTREAM`,
../ocbm/00_PROTOCOL.md); the app implements the protocol. Protocol and device results:
../carplay/05_METADATA_AND_CONTROLS.md §1.6. Active only with the Ultra probe setting on (then the pushed
document carries `VDPInfo.pushedYAML`). Requires a box overlay containing `receiver::ds_relay`.

| File | Content |
|---|---|
| `OCBM/DataStreamRelay.swift` | host end of `CH_DATASTREAM`: `DS_*` codec, `DSTR` frame buffer (magic resync), open-stream table, `send` of `DS_DATA` runs, `get session` `dataStreams` |
| `Vehicle/OPACK.swift` | OPACK decoder, encoder, `OPACKFragment` (a value's bytes moved between documents without re-encoding) |
| `Vehicle/VehicleDataProtocol.swift` | `VDPInfo` (advertised tree), `UltraProbe.pushedYAML` (pushed `data_streams`/`setup_features`/`info_extensions`), `VDPResponder` (replies, write echo with the phone's value bytes), `VDPService` (state, provided values, `get vdp`/`set vdp`), `UnownedStreamHandler` / `PhoneFileStore` (relayed streams no protocol of the app owns) |
| `Vehicle/FileTransfer.swift` | `CarPlayUpdateData` receiver: `FileTransferResponder` (`rply`, chunk reassembly, accept message), `FileTransferAssembly` |

Replies are sent on the OCBM read queue; display of messages above 32 KiB (`deferRecordAbove`) runs on a separate queue.
Every `DataStreamRelay` and `OCBMClient.onDataStream` callback is `@Sendable` and runs on the OCBM read queue; UI
updates hop with `Task { @MainActor }`. A main-actor-isolated closure there traps in `dispatch_assert_queue`
(build 22: crash at `CarPlayUpdateData` stream open; fixed in build 23).

**fileTransfer receive (macOS app).** Option "Ultra probe: fileTransfer receive" (Settings ▸ Vehicle ▸ Data feeds;
`set ultraprobe.filetransfer`; default off). Pushes `info_extensions.fileTransferInfo: {}`,
`setup_features.if_proposed: [fileTransfer]` and `data_streams.relay_unlisted_except`; the SETUP answer carries
`fileTransfer` when proposed. Protocol and device results: ../carplay/05_METADATA_AND_CONTROLS.md §1.9.

- **Store.** Every message of a relayed stream no protocol of the app owns, with the option on at stream open, is
  written as received to `~/Library/Application Support/Carlink/themes/phone-<yyyyMMdd-HHmmss>/`: `index.tsv` (one
  line per open / message / close), `stream<id>-<clientTypeUUID>/<seq>-<kind>-<type>.bin`, `.plist.xml` for a
  binary property list payload; ≤ 512 MiB per store.
- **CarPlayUpdateData** (`09A8AA2D-…`): `FileTransferResponder` answers each `sync` before other handling, reply
  payload per `set ultraprobe.filetransfer.reply` (`empty` default = no payload; `opack-empty`; `echo-keys` =
  `{messageType, sessionID, chunkIndex}` from the request; `none` = no `rply`); header files `certificate.pem`,
  `signature.bin`, `additions.bin`; chunks reassembled in memory (≤ 256 MiB) into `payload.bin` in the same folder,
  size and SHA-256 logged, then the accept message `{messageType: 5, accepted: 0}`. Nothing is verified.
  `get session` `ultraProbe` shows `fileTransfer`, `fileTransferReply`.
- Separate from `accessoryConfig.enablesFileTransfer`, which the box does not read.
Link drop clears the phone-side state and keeps the provided values.

| `get vdp` field | Content |
|---|---|
| `accessory` | `{name: "Navigation", type: "0E000002"}` |
| `streams` | VDP lanes up (`vdp-high`, `vdp`) |
| `registered` | iids the phone registered (`{iid, name, type, format}`) |
| `car` | values this app provides (`value`, `text`) |
| `phoneWrites` | last phone write per iid: `text`, `status`, `count`, `bytes` (encoded value size), `ageSeconds` |
| `requests` | `{config, read, other{command: n}}` |
| `received` / `sent` / `sentBytes` | messages on the VDP streams |
| `box` | `{errors, lastError}`: `DS_ERR` for this app's messages |
| `hostValues` | `{notified, refused}`: `updateNotify` values sent for changes made in the app |
| `echo` | `{largestBytes, largestRequestBytes}`: largest write-confirming `updateNotify` and its write message size |
| `handlingMs` | `{lastWrite, max}`: message arrival to replies queued on the OCBM link |
| `gaugeStubs` | `{enabled, advertised: false, count}` |

Car-owned values the app provides (iids, names, formats: ../carplay/03_SDK_GROUND_TRUTH.md §6); served in
`registerResponse`/`readResponse` in place of the advertised `initialValue`s; a change of a registered iid is
sent as `updateNotify`:

| iid | App default |
|---|---|
| 263 UserVisibleReason | `"OCBM"` |
| 264 VehicleEnabled | true |
| 273 RouteSource | 1 (DeviceUnchanged) |
| 274 UserVisibleNavigationSystemName | head-unit name setting, else `"OCBM"` |
| 275 UserVisibleVehicleBrand | head-unit name setting, else `"OCBM"` |

A value set by `set vdp` or the window is saved per iid in UserDefaults `vdp.carValue.<iid>` (Bool, number
or String by format; a saved object of the wrong type is ignored) and provided again after an app restart.
Reset: Vehicle Data window "Reset vehicle data values" or `set vdp reset` (saved values removed, defaults
above provided).

Vehicle Data window, card "Vehicle Data Protocol — Navigation / Route Sharing": streams, registered iids,
config/read request counts, provided values with a VehicleEnabled (264) switch (= `set vdp 264`), "Reset
vehicle data values", last phone write per iid. Route sharing needs 264 = true
(../carplay/05_METADATA_AND_CONTROLS.md §1.6 device results). Gauge stubs: `defaults write <app bundle id>
vdp.gaugeStubs -bool true` only sets `gaugeStubs.enabled` in `get vdp`; status and prerequisites:
../ops/04_OPEN_ITEMS.md.

Vehicle Data window, card "Vehicle status (0xA100 / 0xA101 / 0xA102) — SIMULATED": feed state (setting off /
waiting for 0xA100 / subscribed + selectors), parameters being sent, the simulated values (= `veh set`
fields; not saved across app restarts), sent/ok/fail, starts/stops, last 0xA101 body in hex. Card "Power
source (0xAE03) / seek (0x5003)": power setting, whether the wired link declares 0xAE03, power sent/ok/fail;
seek setting, whether the link declares 0x5003, the iPhone's PlaybackSetElapsedTimeAvailable, seek
sent/ok/fail. Settings: *CarPlay iAP2 feed settings* above.

Vehicle Data window, Ultra cards (each shown only with its condition): "CarPlay Ultra — displays" (always; theme
geometry state, theme displays, applied main / cluster values, the user's values kept for restore, cluster video mode
and gate phase, cluster window state / fps / frames / decoded size, main view-area fit); "Climate (VDP, SIMULATED)"
(`climate` on; `climate.full` adds defrost and seat rows); "Radio (VDP Media, SIMULATED tuner)" (`radio` on; source,
FM frequency, seek, playing, station lists); "Cluster content (VDP, SIMULATED)" (`clusterContent` on; zone urls,
next preset, post / close notice, temporary zone 1 state). Edits = the `veh set climate.|radio.|cluster.`,
`veh cluster next`, `veh notify` verbs (sent as `updateNotify`, not saved across app restarts).

**`shot [path]`** — `{"ok":true,"path":..,"width":..,"height":..,"frameAgeMs":..,"sequence":..,
"decodeFailures":..}`, default path `/tmp/vashots/shot-<epoch>.png`; `{"ok":false,"path":..,"reason":..}`
before the first IDR.
- **Purpose:** over WIRED CarPlay the phone's port is on the box, so this Mac has no phone log, and iOS
  renders its view-area lockout banner ("CarPlay does not support this display resolution") INTO the
  video stream and reports it in no log the accessory can read. The pixels are the only verdict.
- **Mechanism:** the frame is NOT a screen capture. `Video/VideoDecoder.swift` renders through
  `AVSampleBufferDisplayLayer`, whose renderer decodes internally and exposes no pixel buffer
  (`copyDisplayedPixelBuffer()` is specified to return NULL while the synchronizer rate is non-zero;
  ours runs at 1.0 all session). `FrameTap` (same file) takes the exact `CMSampleBuffer` the renderer
  ACCEPTED (`drainEnqueue`, after `.enqueued`), decodes it a second time through an explicit
  `VTDecompressionSession`, and keeps only the newest BGRA picture; `shot` writes it as sRGB RGBA8 PNG
  via CoreImage. Identical bytes, no permission, nothing on the render path changed.
- **Cost:** a second hardware decode, so the tap is installed only on the CarPlay `main` lane and only
  when the control server is on. `shot` runs on the socket thread, not the main queue, so a 4K PNG
  encode does not stall the UI.
- **Staleness:** read `frameAgeMs` before trusting a shot. A value that grows between shots means the
  stream stopped and the PNG is the last frame iOS sent.
- **Unverified on device** (2026-09-07): built and compiled; the first live session must confirm the
  shadow session decodes HEVC and H.264 and that `frameAgeMs` tracks the live stream.

**A clamp is never silent (2026-09-07).**
- `set width/height/fps/dpi` answer with `stored` (what the model now holds, read back) and
  `pendingClamp` (a DRY RUN of `clampInPlace`, i.e. what `save` will do; the value is stored as given,
  so `set width 480; set height 800` is order-independent).
- `save` answers with `clamped` and the resulting `panel`.
- `get viewarea` carries `clampNotes` beside the `panel` it verdicts against.

Reason: a caller that writes a value and does not read it back cannot know it was rewritten. The panel
envelope used to be per-axis, so `set height 3840` was silently clamped to 2160, every portrait view
area then failed containment, and five sweep cases scored INCONCLUSIVE while appearing to run. The
envelope is now `PanelRule` (orientation-agnostic, floor by the panel's own aspect) — see
../carplay/04_CAPABILITIES_AND_CONFIG.md.

**`viewarea arm <WxH@X,Y>`** writes `viewArea2Enabled/X/Y/W/H` — the same fields the Settings form
writes — and answers `{"ok":true,"armed":{"enabled","rect":{x,y,width,height},"spec","panel":{width,
height},"verdict":null|string,"legal":bool,"floor":{width,height},"active":bool},"dirty":bool,
"note":"not pushed until 'save'"}`. `verdict` is `ViewArea2Rule.verdict` — nil = legal, else the form's
own message in severity order (containment, parity, positivity: teardowns; product floor: lockout).
An illegal rect IS written (so `get viewarea` shows what was asked) but `active` stays false and the
emitter leaves the YAML byte-identical, as the form does. `viewarea off` clears the enable
flag. Nothing is pushed until `save`; the rect lands at the next SUBSCRIBE. The spec grammar is the
bench tools' `WxH@X,Y` (`ViewAreaSpec` in `App/VehicleConfig.swift`, harness-tested); `:initial` is
refused because the app model does not author it. `get viewarea` now carries the same `armed` block
beside `observed` (what iOS reports) and `pushed` (what the last SUBSCRIBE carried) — `armed.active`
true while `pushed` lacks it means "save and reconnect".

**`viewarea request <index>`** — `{"ok":true,"index":n,"wire":..,"note":..}` or `{"ok":false,
"index":n,"reason":..}` (Android Auto owns the box, or no session). Path: `ControlsBridge.
requestViewArea` (intent table entry `.viewArea`, CarPlay-only, outcome in `lastSent`) →
`OCBMClient.sendViewArea` → `[INPUT_COMMAND 0x04][CMD_VIEW_AREA 0x11][index]` on `CH_INPUT` → ocbmd
relays opaquely → carplayd `handle_input_frame` → `receiver::events::switch_view_area(DISPLAY_UUID,
idx, "host viewArea")`, the SAME function that answers the phone's own `requestViewArea`, so the two
paths share one policy: an index `/info` never declared is refused box-side (`[events] host viewArea
index=N REFUSED — only M area(s) declared`), else `updateViewArea{uuid, viewAreaIndex,
animationDurationMillis, adjacentViewAreas}` goes out. `animationDurationMillis` is the per-connection
`levers::view_area_anim_ms()`: the pushed top-level `view_area_anim_ms`, 3000 when absent, clamped to
1000–10000 (the macOS app emits the key only when its value is not 3000). `ok:true` means accepted for send, not
that iOS moved — confirm with `get viewarea` (`changes`, observed rect) and `shot`. Device-proven
2026-09-05: iOS's own request is advisory and the accessory is the authority, so commanding the
transition directly is legitimate. **Requires a box running a complete OCBM
install built from the 2026-09-07 tree or later** (carplayd from `build.sh`'s carplayd stanza →
`target/armv7-unknown-linux-musleabihf/release/carplayd`; the whole set through `tools/ocbm_install.sh` or a
`tools/ocbm_overlay.sh` image — never carplayd copied on its own: a unit with hand-copied parts is INCOMPLETE
and must not be distributed); an older carplayd logs `unknown INPUT_COMMAND 0x11 — dropped` and the fallback is
`tap` on the Dock resize button. ocbmd's code needed no change. **Device-proven 2026-09-07**
(`docs/ops/04_OPEN_ITEMS.md`): `viewarea request 1` → `[events] host viewArea index=1 accepted` → the rect
settles at the armed area; `request 0` returns; `request 5` is refused box-side (`only 2 area(s) declared`)
with the session healthy.

`tools/va_wired_sweep.sh` (docs/ops/02_TESTING.md) is the consumer these three were built for.

### Session failures and wireless recovery

`OCBM/SessionFailureTracker.swift` reads the box's CH_LOG lines (backfill ignored) and keeps the last failure,
the consecutive count and the attempt phase (`get session` `failure`). A teardown counts as a failure only when the
attempt never streamed A/V. The box's `[events] command response NOT OK` line (names CSeq and command type;
../carplay/02_SESSION_LIFECYCLE.md §10) is kept as a precursor of the failure.

Wireless recovery: on `[sup] wireless session ended (transport flag cleared)` within 30 s of a failure of kind
iPhone TEARDOWN or link loss that never streamed, the tracker waits 8 s; if no new attempt has started, no phone is
present and nothing streams, it logs `WIRELESS RECOVERY: restarting the box wireless stack (n/2) — …` and sends
`MGMT_RESTART_WIRELESS` (`OCBMClient.boxRestartWireless`, ../ocbm/00_PROTOCOL.md). At most 2 per run of failures; a
streamed session resets the budget; a session that streamed and then ended never triggers it. Not tested on device.

### Theme catalog fetch (test only, owner decision D7)

Manual test tool; the target source of theme assets is the iPhone. `Vehicle/ThemeCatalog.swift`,
`App/ThemeCatalogWindow.swift`, tests `tests/ThemeCatalogTests.swift`. [3P] LIVI (`theme_catalog.rs`) for the
endpoint, request field names, pin, JWT `Assets` lookup and ZIP layout; no code taken.

- **Gate.** App setting "Theme catalog fetch (test only)" (Settings ▸ Vehicle ▸ Data feeds; UserDefaults
  `themeCatalogFetchEnabled`, default off; not pushed). Runs only from the "Fetch theme…" window or `theme fetch`;
  never automatic. Nothing is pushed to the adapter.
- **Request.** `POST https://gdmf.apple.com/v2/assets`, `AssetType` `com.apple.MobileAsset.CarDDPAssets`, fixed
  `AssetAudience` ([3P] LIVI value), `DeviceName` `"iPhone"` (device class). `ProductType` = the connected phone's
  model from `CT_PHONE_IDENT` when of the form `iPhone<n>,<n>`, else `iPhone17,1`; `ProductVersion` / `BuildVersion` =
  fixed `27.0` / `24A446` (the box forwards no OS build, and a version is used only with its build); `HWModelStr`
  `D93AP` only with the fixed model. No serial, UDID, ECID, user-set name or other identifier. The full body is
  logged.
- **Trust.** System trust evaluation plus a pin: the chain must end in Apple Root CA, DER SHA-256
  `b0b1730e…1001f024` (`ThemeCatalog.appleRootSHA256`).
- **Package.** JWT payload `Assets` entry matched on `ContentIdentifier` + `_ContentVersion`; package URL =
  `__BaseURL` + `__RelativePath` (https only). HTTP Range reads: tail 65,557 B (EOCD), central directory, local
  header and data of `AssetData/CarPlayPhone.assets/package.json` and `theme.json` only (≤ 16 MiB each).
- **Stored.** `~/Library/Application Support/Carlink/themes/<id>-<version>/`: `package.json`, `theme.json` (bytes as
  read), `summary.json` (displays, layouts, map zones, palettes), `fetch.json` (catalog entry, package URL, request).
  The window can also import a local package.json / theme.json.
- **Use this theme** (`theme use`): fills the Ultra probe theme asset `<id>:<version>` (the SDK version already set
  is kept) and the centre / cluster display ids when both are valid; not saved.

Device result. Test conditions: macOS app build 19, iPhone19,2 connected (iOS 27.3, wireless). `theme fetch
44C9FA31EC:985`: request `ProductType` `iPhone19,2` (connected iPhone), `ProductVersion`/`BuildVersion` fixed,
`HWModelStr` omitted; pin matched; catalog HTTP 200, 4 assets; ZIP 50,870,896 B, central directory 314 entries;
package.json 250,479 B and theme.json 342,948 B inflated. Parsed: `Cluster_Display` (cluster, 6 layouts) and
`Center_Display` (centerConsole, 2 layouts), both density 157 (cluster
layout `MapsMedia` `DCA_Map` component 1920×720), 8 palettes; package `vehicleType` `ICE`;
catalog `MinimumSDKVersion` `19.0`. App log and the stored files, not archived in the repo. Display size: the
package.json displays carry `size: [width, height]`, read since build 26 (`ThemeSummary` parser; build 19 read no size):
`Center_Display` and `Cluster_Display` 1920×720 each (`get session` `ultraPresentation.themeGeometry.target`,
build 26). `ThemeStore.current` re-parses a stored package.json, so a summary.json written by an older parser does not
hide fields read since.

### CarPlay Ultra presentation

`App/UltraPresentation.swift` (pure logic, tests `tests/UltraPresentationTests.swift`); AppKit side in
`SettingsWindow.swift` (theme geometry at Save), `ControlsWindow.swift` (cluster gate), `AltVideoWindow.swift`
(cluster window), `CarPlayView.swift` (crop). Settings ▸ Vehicle ▸ Data feeds; control keys
`set ultraprobe.themegeometry|clustervideo` (above). State: `get session` `ultraPresentation`, Vehicle Data window
"CarPlay Ultra — displays".

- **Theme display geometry** ("Ultra: theme display geometry", default off). In force when the theme asset, both theme
  display ids and a parsed theme package are present (else `blocker`: `setting off`, `no theme asset`, `no theme
  display ids`, `no parsed theme package …`, `theme centre display … has no size`). At Save: main size, physical size
  (px × 25.4 / density, rounded, 1–2000 mm) and density from the theme's centre display; with a sized cluster display,
  alt stream on at the cluster size and physical size; main and cluster safe-area insets 0 (full frame). The user's
  own values are kept (`themeGeometryBackup`) and restored when the option is off or the theme is cleared.
- **Cluster video** ("Ultra: cluster video", `auto|on|off`, default `auto` = on while the Ultra lever set is present:
  theme asset + theme display ids + a `carplay_start_session` arm). On: once per phone session, when commands can
  reach the phone, the app sends the cluster Map selection (`CMD_NAV_START`, opens the box cluster forward gate,
  ../ocbm/00_PROTOCOL.md) unless a cluster content is already selected; a user None selection holds until the next
  session. The alt window is titled "CarPlay Cluster", sized to the cluster aspect (long edge ≤ 960 pt and ≤ 0.6 of
  the screen, short edge ≥ 200 pt), shows frames / fps / waiting-live-stalled (stalled = no frame for 2 s), and
  requests an alt IDR on open and on the first frame after a gap. Off = "Nav / Alt Video" behaviour unchanged.
- **Main view-area fit**: CarPlay main video follows a phone-reported view area that is a sub-rect of the coded frame
  (../carplay/06_AV_PIPELINE.md multi-stream §3); not applied to the app's own declared second main area or to
  Android Auto.

Device results (C2Air overlay `20261209T1151Z`, macOS app build 26 and 27, iPhone19,2 iOS 27.3, wireless; Ultra lever
set B of ../ops/04_OPEN_ITEMS.md CarPlay Ultra): `themegeometry` on → main and cluster 1920×720, 311×116 mm, density
157 pushed; coded main 1920×720 fills the window. Cluster window: gate `open`, decoded 1920×720, 11–53 frames received
then `stalled`, window black (../ops/04_OPEN_ITEMS.md CarPlay Ultra). Main view-area fit result:
../carplay/06_AV_PIPELINE.md multi-stream §3.

### AirPlay Test Host — AirPlay-only mode client (2026-11-12)

`host/MacHost/AirPlayTestHost/` is a separate small app (own Xcode project, generated from `project.yml`;
`carlink_macOS.xcodeproj` and the shipping app are unchanged) for OCBM `MODE_AIRPLAY`
([../ocbm/00_PROTOCOL.md](../ocbm/00_PROTOCOL.md), AirPlay-only mode). It is the "Test app" row of
[../ocbm/02_AIRPLAY_ONLY_MODE.md](../ocbm/02_AIRPLAY_ONLY_MODE.md) §6. Layout, switches and behaviour:
its `README.md`.

- **Shared with the shipping app, unchanged:** `OCBMFraming` (constants, framing, reassembler),
  the two AEAD open functions of `OCBMAVDecrypt`, `AVCCFastPath`, `CompressedAudioDecoder`, the `USB/` layer.
- **Not shared, by design:** `OCBMClient` (it SUBSCRIBEs, which ends the mode), `VideoDecoder` (sheds frames
  and waits for a requested keyframe; this mode has one IDR per session and no request) and `AudioPlayer`
  (drops beyond a short backlog; type 103 arrives minutes ahead). Their replacements are
  `AirPlayModeClient`, `MirrorVideoDecoder` (explicit `VTDecompressionSession`, every frame submitted, errors
  counted) and `AirPlayAudioPlayer` (pull playout through `AVAudioSourceNode`).
- **Verified offline (2026-11-12), no box:** `tests/run_tests.sh` (wire vectors of `ocbm-proto`, lanes,
  events, the control state machine, ffmpeg media through tunnel, decrypt and VideoToolbox / AudioToolbox
  with pixel and sample checks, and the app's controller against a synthetic box); the running app against
  the synthetic box: 498x1080 H.264 High at 30.0 fps, 600/600 frames decoded, types 96 and 103 played with
  no underrun, a dropped frame survived, an unplug recovered.
- **Verified live (2026-11-12), real box and iPhone:** mirroring — link open, `box_caps` 0x7f, bundle `ok`,
  AP up, session streaming, 3382 video frames decoded with 0 errors at 498x1080, type 96 audio 3701 decoded
  with 0 errors and 0 underruns, the phone's volume driving the output gain (-21 dB shown as 30 %), real
  picture and sound seen and heard; Music-only — one type 103 stream, 9820 packets, 5044 decoded, 0 errors,
  title and artwork shown, 2 underruns in one snapshot (not isolated). Numbers and caveats:
  [../ocbm/02_AIRPLAY_ONLY_MODE.md](../ocbm/02_AIRPLAY_ONLY_MODE.md) §3.
- **HEVC, readout, pacing (commit 1774bb1, 2026-11-12; offline-verified only):** `MirrorVideoDecoder`
  decodes H.264 and HEVC (codec from the opcode-1 body: bare avcC, or `hvcC` inside an `hvc1`/`hev1` entry;
  a codec switch between sessions rebuilds the decoder; hardware decoder reported). Window controls: Display
  and "Allow HEVC" (`AIRPLAY_REQ_FLAGS`; request e.g. 3840x2160@60 + HEVC ends `05 05 00 0F 70 08 3C 06 01 01`).
  A frame-rate readout (2 s moving rate, average, rate by header timestamps, age of the last picture) with
  inter-frame jitter, and optional timestamp pacing ("Smooth playback", off by default, 100 ms buffer, not
  remembered). 303 tests pass in AirPlayTestHost and 1562 in MacHost (2026-11-30).
  Detail: its `README.md`; [../ocbm/02_AIRPLAY_ONLY_MODE.md](../ocbm/02_AIRPLAY_ONLY_MODE.md) §9.
- **Known gaps:** no live iPhone/box run of the HEVC path, the new readout or the pacing (the earlier live
  `video.fps: 0` could not be reproduced; the new readout is a different measurement); the host refuses a
  reserved flag bit in the flags TLV while the box ignores it (to align); pacing is unevaluated; no A/V sync
  and no playout clock tied to the phone's; no keyframe request (one IDR per session).
- **Build notes:** no Team ID is committed in the Xcode projects (`DEVELOPMENT_TEAM` is empty in the repo).
  Set it on the command line, `xcodebuild ... DEVELOPMENT_TEAM=<your team id>`, or in Xcode's Signing &
  Capabilities settings.

### Cross-cutting theme
The common thread is **finish the OCBM migration**: the CarPlay path is correct where it was ported
(crypto, single-touch, config, lifecycle) and absent where it was not (commands, multi-touch,
diagnostics). Tiers 1 + 3 complete it; Tier 0 is the one real bug plus two robustness fixes; the rest is
config growth and roadmap.
