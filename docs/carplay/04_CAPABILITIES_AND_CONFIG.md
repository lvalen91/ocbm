# Capabilities, VehicleConfig and the app-driven doctrine

> **STATUS:** CURRENT for the doctrine and §2a; the YAML framework and glossary below are partly stale (see the "refresh" row in §5). Single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs 56, 14, 22, 53; the originals are in git history and in the 2026-08-31 backup. Correct this file in place — do not add a sibling.

**Contents:** the doctrine (app owns configuration) → the YAML framework → the field glossary → the capability dossiers and their roadmap.

## Doctrine — anything configurable is app-driven

<!-- absorbed: ../carplay/04_CAPABILITIES_AND_CONFIG.md -->

**Status: OWNER DIRECTIVE (2026-08-10) — normative for all design and implementation decisions.
Supersedes any conflicting doc.** This section records the directives, defines the placement test,
and indexes the corrections applied across the corpus on 2026-08-10.

---

### 1. The directives

Issued by the owner on 2026-08-10 (EV-telematics research session):

1. **The box is a dumb hardware host.** It "just happens to have" the MFi coprocessor, the WLAN/BT
   radios, and the USB OTG port (host or gadget for a wired iPhone). Everything else is app-driven
   wherever possible. This keeps the box platform-agnostic: it must not need updating when Apple
   changes CarPlay SDKs.
2. **Anything configurable regarding CarPlay is app-driven, regardless of where it lives in the
   protocol** — iAP2 configuration, vehicle information, AirPlay `/info`, SETUP. The owner's test:
   any toggle, option, or parameter **capable of multiple values** is app-driven. Named examples:
   right/left-hand drive, engine type, EV charge level, enhancedSiri support, metadata tiers.
   The box carries no defaults or opinions of its own — **it accepts what the app gives it and
   presents it to the iPhone upon connection.**
3. **Configuration is pushed at initialization.** The box stays IDLE until the app connects; the app
   pushes all config; only then does the box enable WLAN/BT or accept a wired CarPlay connection —
   so everything needed is ready before the phone ever sees the accessory.
4. **Box placement is earned, never designed-in.** The only path for functionality onto the box:
   implement app-driven first → it demonstrably FAILS under excessive testing → the owner explicitly
   approves the move. Reference example: the box-driven SETUP local response, kept as a sticky
   fallback after app-driven SETUP was implemented, measured, and validated.

### 2. The placement test (apply to every new feature)

The box gets new code ONLY if the feature is:
- **hardware-bound** — MFi i2c, radio bring-up, USB gadget plumbing; or
- **permanently-stable mechanics that must sit next to the hardware** — iAP2 link layer, MFi auth,
  pair-setup/pair-verify, ChaCha20 session-key derivation; or
- an **earned fallback** per directive 4 (measured app-driven failure + owner approval).

Everything else — every value, set, toggle, tier, default, geometry, format list, name, declaration
content — is app-authored, app-held, and pushed to the box, with the box as a relay/renderer. The
`CH_RTSP` app-driven SETUP relay is the proven template for "app authors, box frames."

**Corollary — single source of truth.** The app's YAML config is the single source of truth for all
capability/configuration content. Box-side `iap2-core/src/features.rs` is not.
`features.rs` remains the box-side table from which Identify params 6/7 and the subscribe sequence
are *generated*, and the generation invariant (never hand-edit the three independently,
docs/carplay/05_METADATA_AND_CONTROLS.md §5.6) holds. WHICH tier is selected is app-driven by design;
the compiled table and its levers are the interim mechanism. Current scope (2026-10-19): the app push
covers the tier word and `skip` names ONLY — table content, message-id floors and param 30 stay
box-compiled; see §2a.

**Corollary — on-box levers are interim scaffolding.** `CARPLAY_WIRELESS_AUDIO`,
transport-gated defaults, and every similar env/`/tmp` control are
**current-state mechanics pending migration to the app-pushed config**, never the design. New
features must not introduce new primary on-box levers (an on-box override may exist for app-less
bench testing only, explicitly subordinate to the pushed config). Migration also removes the
"tmpfs reverts on reboot, re-arm by hand" problem: the app re-pushes every session.

Migration status (2026-10-19): PARTIAL.
- `CARPLAY_WIRELESS_AUDIO` — only the no-config / parse-failure floor; the pushed `audio:` arms win
  (B5). Still read in `crates/vendor/receiver/src/info.rs` (the default-audio-format fallback).
- `CARPLAY_METADATA`, `CARPLAY_METADATA_SKIP` — superseded by the pushed `metadata: {tier, skip}`
  only; remain the bench fallback.
- `CARPLAY_WIRELESS_METADATA`, `CARPLAY_SESSION_MGMT` and other levers — still env-only, no config key.
- Migrated: `CARPLAY_HEVC` and `CARPLAY_CORNERMASKS` — both armed per connection FROM the app-pushed
  YAML (`levers::set_hevc` / `set_cornermasks`). `CARPLAY_HEVC`'s env form is vestigial — cleared per
  connection by `clear_levers`; the YAML is the only live control.

**Every remaining env / flag-file lever is SUBORDINATE — no-config-only** (owner
decision D2, 2026-10-19): `CARPLAY_CORNERMASKS` (`/tmp/cornermask_test`), `CARPLAY_LOGTRANSFER`
(`/tmp/logtransfer_test`), `CARPLAY_MAINBUFFERED` (`/tmp/mainbuffered_test`) and `CARPLAY_APP_SETUP=1`
take effect ONLY on the no-config / parse-failure paths; any parsed pushed config sets all four from
the YAML alone, in both directions (`receiver::levers::SubordinateLevers::resolve`, called from
`box/carplayd/src/main.rs` `clear_levers` and the parse-success arm of `load_device_config`), and
carplayd logs `bench lever(s) … IGNORED` when an armed one loses. The same rule governs the
`CARPLAY_VIEWAREA2` / `/tmp/carplay_viewarea2` second-view-area lever (D3): it is read only when no
host config is in force (`DeviceConfig::host_configured`, set by `VehicleConfig::apply`).
Rationale (D2 replaced the earlier force-arm shape, in which `CARPLAY_CORNERMASKS` and
`CARPLAY_LOGTRANSFER` were ORed over a pushed `false` and `CARPLAY_APP_SETUP` beat the YAML in both
directions): a stale `/tmp/cornermask_test` stripped the app's pushed main-view `safeArea`
(cornerMasks and safeArea are mutually exclusive in `info.rs::view_areas`), and a stale
`/tmp/logtransfer_test` paired `logTransferInfo` with a host echo that omitted the token.
`CARPLAY_MAINBUFFERED` (B4, 2026-08-10) already had the subordinate shape.

**Corollary — no box-side defaults for configurable values.** An unconfigured box has nothing to
fall back to; it holds IDLE until the app pushes config (directive 3). Existing compiled defaults
(metadata tier `proven`, 1920×720 resolution fallback, transport-gated audio formats, and — added
2026-08-10 by C-1 — `iap2_core::config::VehicleIdentity::baseline()`, the EngineType=Gasoline
param-20 emission) are interim safety floors to be retired as the config push covers them.

**Retirement criteria for each floor** (a floor without one becomes a permanent box-side default):

| floor | retired when |
|---|---|
| metadata tier `proven` | C-9's hold-IDLE lands AND the app has shipped a tier in every push for a full soak window (B3 left it in place) |
| 1920×720 resolution | C-9 hold-IDLE soaks ≥20 sessions / 2 calendar weeks with zero sessions served off the default dims, wireless radio bring-up is app-gated, and bench workflows have moved to `CARPLAY_BENCH_CFG` (placeholder name for a not-yet-built mechanism; it appears nowhere in code. Today's alternate-config knob is `CARPLAY_CFG_FILE`, `box/carplayd/src/main.rs` `carplay_cfg_file()`) |
| transport-gated audio formats | the app's "auto" mode has pushed both per-transport arms explicitly for a full soak window (B5 already demoted this to the no-config / parse-failure path) |
| `wireless` / `wifi_ap` absent ⇒ enabled (`session_supervisor.sh` `wireless_enabled` / `wifi_ap_enabled`) | every supported host emits both keys explicitly for a full soak window. Status 2026-10-19: the macOS app emits `wireless:` and (unconditionally) `wifi_ap:`; the Android host emits both; `host/gm_ccpa` is out of scope. Kept until then — older hosts that omit the keys rely on it. (`android_auto` is NOT a floor: absent ⇒ OFF since 2026-10-19, D1.) |
| `VehicleIdentity::baseline()` | with C-9's hold-IDLE — an unconfigured box should hold IDLE, not present a gasoline identity it invented. Until then the floor keeps a config-less or malformed-config box byte-identical to the device-proven pre-C6 Identify. |

**A malformed value is not a value.** Directive 2 gives the app the choice *among valid options*; it
does not make the box a conduit for output Apple's own spec forbids. Precedent: the app-pushed
metadata path REFUSES `rx-only` (docs/carplay/05_METADATA_AND_CONTROLS.md §6.2), and C-1's identity resolver drops unknown enum names
and spec-forbidden flag combinations rather than emitting them. Refusing malformed input is not box
policy: it keeps a malformed frame off a wire where a rejection (`0x1D03`) is unrecoverable within
the session.

### 2a. How much is app-driven TODAY (snapshot verified against code 2026-10-19)

The doctrine above is the target; declaration content is not yet fully app-authored. This table is
the measured state (2026-10-19); re-verify before relying on it.

| Declaration content | Decided by | Evidence |
|---|---|---|
| Identify params 6/7 + subscribes — **tier word and `skip` names** | **App-pushed** `metadata: {tier, skip}`, armed first-arm-wins per process. macOS app pushes tier and `skip`; the Android app pushes `tier` only, no `skip` (`VehicleConfigYaml.render`, `metadata:` block). `rx-only`/unparseable refused → falls to bench levers → compiled `proven`. | `iap2-core/src/features.rs` `arm_pushed_policy`, `iap2-core/src/config.rs` `arm_metadata_policy`; callers `box/iap2d/src/main.rs` (startup arm and SendIdentify arm), `box/carplayd/src/main.rs` `load_device_config`; emitters `host/MacHost/carlink_macOS/App/SettingsWindow.swift` `metadataYAML`, `host/CarlinkAndroid/app/src/main/kotlin/com/carlink/ocbm/VehicleConfigYaml.kt` `render` (`metadata:` block, tier only) |
| Identify params 6/7 — **opt-in rows** (`location`, `vehicle_status`, `now_playing_set`, `power_source`) | **App-pushed `metadata.add`** (names only; requires `tier` in the same push, else refused). Absent = no change on any arm. Declaration conditions, host emitters, hardware status: docs/carplay/05_METADATA_AND_CONTROLS.md §5.9. | `features.rs` `resolve_add`, `active_for`, `arm_pushed_policy_with_add`; `config.rs` `arm_metadata_policy`; `message.rs` `effective_add`, `build_ident_info_full`; docs/carplay/05_METADATA_AND_CONTROLS.md §2.1, §5.9 |
| Identify params 6/7 — **which message ids exist, tier membership, subscribe shapes/field selectors** | **Compiled in the box** (`features::table`). The app can only choose a tier and drop features by name. | `features.rs` `table` and the per-tier entries it builds |
| Wired params 6/7 floor (e.g. call-control cluster 0x415A-0x4161, 0x4E0A/B/E, plus the Start/Stop and update ids) | **Compiled, unconditional** on the wired arm: the WHOLE `SENT_MSG_IDS`/`RCV_MSG_IDS` lists (not only these ids) are unioned with the table; `skip` cannot remove a floor id. The AirPlayTunnel arm uses table ids only (no floor). | `iap2-core/src/message.rs` `SENT_MSG_IDS`/`RCV_MSG_IDS` (floor), unioned in the wired arm of the Identify builder; the AirPlayTunnel arm is the sibling branch |
| BT-time (`Wireless`) params 6/7 | **Compiled, byte-pinned**; never consults the pushed tier. | `message.rs` Wireless arm of the Identify builder (hardcoded id list) |
| Identify param 30 (RouteGuidanceDisplayComponent) sub-params | Subs 0/1 (Identifier 42, Name) **compiled**. Limit subs 2-8 **app-pushed `iapConfig.routeGuidanceDisplay`**, u16 each, each key absent = sub not emitted; out-of-range value = document fails to parse. Usb and AirPlayTunnel arms; BT-time arm unchanged. Keys → sub: `maxCurrentRoadNameLength` 2, `maxDestinationNameLength` 3, `maxAfterManeuverRoadNameLength` 4, `maxManeuverDescriptionLength` 5, `maxGuidanceManeuverStorageCapacity` 6, `maxLaneGuidanceDescriptionLength` 7, `maxLaneGuidanceStorageCapacity` 8 (`tools/i2mspec_dump.py --message 0x1D01 --text`). macOS emitter: Settings "Route guidance display limits", default off (`YamlEmit.routeGuidanceDisplayBlock`). iOS handling: AirPlayTunnel arm accepted, Usb arm not tested on device; docs/carplay/05_METADATA_AND_CONTROLS.md §5.8. | `config.rs` `RouteGuidanceDisplayConfig`, test `route_guidance_display_limits_resolve_to_param30_subs`; `message.rs` param 30 block in `build_ident_info_full`; `host/MacHost/carlink_macOS/App/VehicleConfig.swift` `routeGuidanceLimitKeys` |
| Identify param 20 vehicle identity (engine types, connectors, colour) | **App-pushed `iapConfig.vehicleInfo`, WIRED and AirPlayTunnel arms.** Tunnel: carplayd calls `iap_tunnel::set_pushed_identity` at config load; read once per tunnel session, used for the Identify and its `0x1D03` retry; no pushed `iapConfig` → baseline bytes (test `default_config_tunnel_identify_is_byte_identical_to_the_baseline`). gm_ccpa (in-process receiver) does not call `set_pushed_identity` → baseline. The BT-time Identify ignores the pushed identity. EV declaration (EV routing, docs/carplay/05_METADATA_AND_CONTROLS.md §5.9): `engineTypes: [electric]` + `chargingConnectors[{type, powerWatts}]` (param 20) with `vehicleStatus.capabilities` `rangeElectric`/`electricChargeInfo`/`maxRangeInfo` (param 21 subs 11/21/30); app-pushed, default off; no EV keys → default Identify bytes (`message.rs` test `ev_routing_yaml_reaches_params_20_and_21_and_off_is_default`). Not tested on device. | wired: `box/iap2d/src/main.rs` (`build_ident_info_with` calls); tunnel `crates/vendor/receiver/src/iap_tunnel.rs` `set_pushed_identity`, `tunnel_ident_body`, caller `box/carplayd/src/main.rs`; BT `crates/vendor/wireless/src/bt_driver.rs` (`build_ident_info` / `build_ident_info_excluding` calls) |
| Identify param 21 (VehicleStatus) | **App-pushed `iapConfig.vehicleStatus`**: macOS "Declare vehicle status" (default off) emits it together with `metadata.add: [vehicle_status]` (`SettingsWindow.swift` `vehicleStatusUnlocked = true`, ANDed into the YAML emitter as `emitStatus`). The box itself has no guard: any YAML carrying `iapConfig.vehicleStatus:` (hand-edited via `CARPLAY_CFG_FILE`, or another host) arms param 21 (`message.rs`, the `status_caps` branch of the Identify builder). Emission rule and hardware status: docs/carplay/05_METADATA_AND_CONTROLS.md §5.9. | `message.rs` "SESSION-CRITICAL, OPT-IN identify components (params 21 & 22)" comment block |
| Identify param 22 (LocationInformation) | **App-pushed `iapConfig.location.sentences`**. Accepted names (case-insensitive) → capability sub: `globalPositioningSystemFixData`/`gga`/`gpgga` 17, `recommendedMinimumSpecificGPSTransitData`/`rmc`/`gprmc` 18, `gpsSatellitesInView` 19, `vehicleSpeedData`/`pascd` 20, `vehicleGyroData` 21, `vehicleAccelerometerData` 22, `vehicleHeadingData` 23. Unknown names refused with a log line; deduped, ascending; nothing resolved → param 22 not declared. Emission conditions, host emitters, hardware status: docs/carplay/05_METADATA_AND_CONTROLS.md §5.9. | `config.rs` `LocationConfig`, `location_cap_id`; `message.rs` param 22 block; sub ids `tools/i2mspec_dump.py --message 0x1D01 --text` |
| Accessory name | **Box-compiled.** `accessoryName` is parse-only; `accessory_name_bounded()` (63-byte cap) exists but has no non-test caller. iap2d Identify uses `message::accessory_name("CarLink")`. | `crates/vendor/receiver/src/vehicle_config.rs` (`accessoryName` field, `accessory_name_bounded`); `box/iap2d/src/main.rs` (`message::accessory_name` call) |
| `/info` display geometry, FPS, safe/view areas, audio formats, OEM icon, limitedUI elements, steering side, HEVC/cornerMasks/viewAreas/logTransfer/mainBuffered/appearance/focusTransfer toggles, HID uid 3/4/5 + multi-touch descriptor, HID uid 6 cluster knob (`cluster_knob`) | **App-pushed** and applied per control connection | `vehicle_config.rs` `VehicleConfig::apply`, `box/carplayd/src/main.rs` `load_device_config` |
| `audio.formats` `in:` (microphone) tokens | **App-refused before push**: the macOS app offers and keeps only `none`, `pcm_*`, `aac_eld_*`, and only on stream type 100; any other `in:` on an imported or persisted row, or an `in:` on a type 101/102 row, becomes `none` with a validation note; the picker is disabled off type 100. Reason: the box arms the uplink only for type 100 (`session.rs` `ty == 100`) and `uplink::configure` has a PCM packetiser and an AAC-ELD encoder (an AAC-LC `in:` goes to the ELD encoder). **Box** refuses `opus_*` only (`[config] audio format opus_* refused`); other `in:` tokens and `in:` on 101/102 are advertised in `/info` unchanged. Codec vocabulary: docs/carplay/06_AV_PIPELINE.md "Codec vocabulary". | `host/MacHost/carlink_macOS/App/Settings/VehicleProfile.swift` `inputCodecs`, `inputRefusal`, `refusingUnserved`; `VehicleTab.swift` input `CodecPicker`; `crates/vendor/receiver/src/vehicle_config.rs` `parse_format_mask`; `crates/vendor/receiver/src/uplink.rs` `configure` |
| `/info` `displays[].features` word | **Box-compiled constant** (`0x1A` if D-pad else `0x0A`); `touchpadSupport`/`steeringWheelSupport`/`mediaButtonsSupport`/`touchScreenMode` parse but nothing reads them | `crates/vendor/receiver/src/info.rs` (displays features word); `vehicle_config.rs` (hidConfig parse) |
| SETUP negotiation | **App-driven on the macOS host** (`appDrivenSetup` defaults ON, both transports) with the box answer as sticky fallback. The **Android host does not drive it** (`appDrivenSetup = false`, no `CH_RTSP` use) — Android sessions are box-driven SETUP. | `SettingsWindow.swift` `appDrivenSetup` default; `VehicleConfigYaml.kt` `VehicleConfigSpec.appDrivenSetup` |
| `/info` `vehicleStateProtocolInfo` / `uiSyncInfo` / `fileTransferInfo` / `displayPanels` / `showsInstrumentsIdentifier`, conditional SETUP tokens, relayed type-130 client types | **App-pushed** (`info_extensions`, `setup_features`, `data_streams`); box checks type, size and key names and authors no content | `crates/vendor/receiver/src/info_ext.rs`, `ds_relay.rs`; emitter `host/MacHost/carlink_macOS/Vehicle/VehicleDataProtocol.swift` `UltraProbe.pushedYAML` |
| Resolution/idle fallbacks | **Box-compiled** 1920x720 and baseline identity remain (C-9 hold-IDLE not landed) | `box/carplayd/src/main.rs` `base_device_config` |
| On-box bench levers (`/tmp/cornermask_test`, `/tmp/logtransfer_test`, `/tmp/mainbuffered_test`, `CARPLAY_APP_SETUP=1`, `/tmp/carplay_viewarea2`) | **No-config-only** since 2026-10-19 (D2/D3): reach the wire only when no host config is in force; a parsed push wins both ways | `crates/vendor/receiver/src/levers.rs` (`SubordinateLevers`), `box/carplayd/src/main.rs` (`clear_levers`, `load_device_config`), `crates/vendor/receiver/src/info.rs` (`resolve_view_area_2`) |
| Android Auto enable (`android_auto`) | **App-pushed, explicit opt-in** since 2026-10-19 (D1): only `android_auto: true` arms it; absent key/file = OFF. Launch gates use `cfg::aa_requested`, live sessions stand down on `cfg::aa_withdrawn` (an existing document that stops requesting it — a deleted file is left to host-gone detection). macOS emits it every push; Android emits `true` when its build carries the Android Auto head-unit credential (`AaTls.credentialPresent`), else `false` | `crates/box-common/src/cfg.rs`; `tools/session_supervisor.sh` `aa_enabled`; `box/aa-bridge/src/{main,wireless}.rs`; `crates/vendor/wireless/src/main.rs` (SDP record + channel-4 accept) |

### 3. Known tensions the doctrine surfaces (owner decisions recorded here; each bullet marked RESOLVED or pending)

- **Accessory-initiated BT reconnect (docs/wireless/01_BT_AND_RADIO.md) — RESOLVED by owner
  directive, 2026-08-10 (later same day).**
  - **Radio policy:** WiFi and BT power on ONLY on app command — never at box power-on. Once a radio
    is app-commanded on, autonomous auto-connect to known/bonded devices is correct. Radios power off
    on app command or on loss of the app connection. Rationale: prevents a stale/incomplete session
    where the iPhone stays connected to a box with no app running.
  - The earlier docs/wireless/01_BT_AND_RADIO.md page-on-boot behavior is SUPERSEDED (wrong power-on
    trigger). That document's dead-end eliminations and reconnect mechanics stay authoritative; only
    the *initiation trigger* changed.
  - **Implementation (2026-08-10, workstream A):** landed in-repo and deployed; only the app-side
    `CT_RADIO` caller and the app/phone checklist remain. The plan_A investigation found the repo
    boot chain already raises no radios (bring-up follows the host-present edge, with config landed
    first) and closed the four gaps:
    - BT POWERS OFF on teardown (`hciconfig hci0 down`, not just noscan).
    - A `CT_RADIO` (0x16) CH_CTRL opcode gives the app a mid-session radio kill switch (flag
      `/tmp/radio_off`, ocbmd-owned lifecycle). Box side complete.
    - The app-side caller is DEFERRED. Re-verified 2026-10-19: macOS `OCBMClient.swift` `sendRadio`
      is defined with zero callers; the Android client defines `OcbmClient.setRadios`
      (`host/CarlinkAndroid/app/src/main/kotlin/com/carlink/ocbm/OcbmClient.kt` `setRadios`) with no
      caller in `app/src/main`; only the separate `host/gm_ccpa` probe app calls its own. No tool
      emits the opcode. Until the Settings-toggle wiring lands, the app's radio commands are quit /
      `wireless: false`-at-next-connect, plus the automatic off-on-app-loss.
    - A supervisor startup reconciliation closes the respawn-stranding hole.
  - **Script-drift audit (2026-08-10, read-only, OCBM console):** supervisor md5 == repo HEAD, radios
    fully down at idle, ncm_wifi/ncm_only flags absent — the deployment already showed app-gated
    radio behavior; only the new gap fixes remained to deploy.
  - **DEPLOYED 2026-08-10** (ocbmd rebuilt armv7 + UPX-3.96 packed, supervisor script installed,
    prior artifacts backed up, box rebooted): hardware checklist test 1 (cold boot, app closed → no
    hci device, no wlan0, no wireless processes) and the supervisor-respawn reconciliation check both
    PASS. The remaining app/phone checklist steps (plan_A §5 tests 2–8 and 10) are PENDING a session
    with the app + iPhone.
  - **Rule #1:** that deploy hand-copied ocbmd and the supervisor script only — an incomplete install
    that predates Rule #1 and is not a supported configuration. OCBM is installed and updated only as
    the whole `baseline/common/shared/ocbm-set` via `tools/ocbm_install.sh` / `tools/ocbm_overlay.sh`.
- **Byte-pinned BT-time/wireless Identify (docs/wireless/00_WIRELESS_CARPLAY.md).** The pin is evidence-backed (device
  rejects) but the failure cause was never established, so it does not yet meet the "earned
  fallback" bar in full. It stands as a **sequencing constraint** — pushed config needs
  per-transport-arm applicability (wired vs wireless) until wireless Identify growth is
  re-validated — not as an exception to the doctrine.
- **Wireless SETUP — RESOLVED 2026-08-10 by owner directive: FLIPPED.** App-driven SETUP runs on
  BOTH transports; the box-side gate lost its `!wireless` term. This was milestone sequencing, not a
  design preference, but it required one protocol change; the first attempt was rejected at the gate
  for missing it. The two SETUP layers behave differently:
  - **Streams (phase 2) — echo.** The host authors only the types it knows (video 110/111, audio
    100-102) and passes the box's own local answer through for anything else, notably the type-130
    RCS DataStream that only wireless carries. The relay needs nothing from the host; the echo is
    correct.
    - ⚠️ 2026-08-10: the box's own local answer for type 130 was itself broken at the time. A scid
      guard had been rejecting every type-130 SETUP since 2026-07-31, so the local answer the host
      passed through contained no 130 entry. See docs/carplay/05_METADATA_AND_CONTROLS.md §8.
    - The oracle compared `streams[].type` only, so a host answer that kept the type and dropped
      `streamID` would have diffed clean. Widened to a per-stream key set the same day
      (`relay.rs::setup_surface`).
  - **Features (phase 1) — union.** `authorPhase1` does not echo `enabledFeatures`; it AUTHORS it,
    and the app can emit only six tokens. On wireless the box emits two more — `iAPChannel` and
    `sessionManagement`, env-gated at the wireless spawn site with no config key. Overwriting would
    STRIP `iAPChannel`: `/info` advertises `iAPChannelInfo` while iOS 400s every `iAPSendMessage`
    unless the echo carries the token. The iAP2 tunnel's DETECT+SYN rides that command, so every
    wireless session would come up looking healthy with a dead tunnel. Both authoring twins now
    PRESERVE any token outside the host's vocabulary, with a wireless-shaped fixture in each.
    - Evidence: the echo is load-bearing per the SDK symbol `carEndpoint_createiAPChannelIfNeeded`,
      not per a device result. The earlier "device-observed 3/3" claim is WITHDRAWN (2026-10-19):
      that run also carried the capital-`Data` bug and could not discriminate — see the WITHDRAWN
      comment in `crates/vendor/receiver/src/info.rs`.
  - **DEBT (workstream C/D):** the app emits two tokens it cannot see, audit or disable. The
    doctrine-faithful end state is per-transport app config keys for them (B4's `wired:`/`wireless:`
    shape); `OPEN_FLAG_WIRELESS` already gives the host the transport it needs. Re-verified
    2026-10-19: still env-gated, no config key — `CARPLAY_WIRELESS_METADATA` and
    `CARPLAY_SESSION_MGMT` are read in `crates/vendor/receiver/src/session.rs`.
  - The box's local response remains the sticky fallback on any relay failure, on both arms.

### 4. Doctrine sweep (2026-08-10)

A three-agent sweep applied the doctrine across the then-57-document corpus and the root
README/CLAUDE.md, correcting ~89 claims that asserted box ownership of something the app should own.
Its per-document verdict lists are not kept: they keyed to the pre-consolidation numbering and
recorded only doctrine compliance, not content accuracy.

### 5. Implementation workstreams (the code side of the doctrine)

The 2026-08-10 gap analysis split the code work into five workstreams (A–E); B is staged as
B5 → B4 → B3, easiest migration first. Code comments cite these by letter (e.g. "docs/carplay/04_CAPABILITIES_AND_CONFIG.md B4");
this section is the anchor those citations resolve to.

**Unresolved citations (2026-08-16):** 16 code sites cite numbered items —
`docs/carplay/04_CAPABILITIES_AND_CONFIG.md #6`, `#25`, `#26` — and this document has **no numbered
list** matching them, so those citations do not resolve. The LETTER citations (B3, B5, C-2 …) do.
Open: number the items here or rewrite those 16 comments. Until then, read `#N` as "the doctrine
generally".

| ID | Scope | Status |
|---|---|---|
| **A** | Radio lifecycle re-gating: WiFi/BT power on only on app command, off on app command or app loss (`CT_RADIO` 0x16 + `/tmp/radio_off`, `hciconfig hci0 down` in both teardown branches, supervisor startup reconciliation) | Landed + DEPLOYED 2026-08-10 (hand-copied ocbmd + supervisor only: incomplete install — predates Rule #1; not a supported configuration, see §3). Cold-boot + supervisor-respawn tests PASS on hardware; the app/phone checklist (plan_A §5 tests 2–8, 10) and the app-side `CT_RADIO` caller are pending. |
| **B5** | Audio formats: per-transport `audio.wired` / `audio.wireless` arms; the app's "auto" mode pushes both explicitly, the box presents the matching one | Landed 2026-08-10 (gate unanimous). Box transport-gated default demoted to the no-config / parse-failure floor. |
| **B4** | mainBufferedAudio: `accessoryConfig.enablesMainBufferedAudio` becomes the primary arm via `levers::mainbuffered`, read by BOTH the `/info` `mainBufferedInfo` emission and the SETUP `"mainBuffered"` echo; app default flipped OFF with a one-shot UserDefaults migration; `CARPLAY_MAINBUFFERED` / `/tmp/mainbuffered_test` demoted to the no-config / parse-failure bench fallback (strictly YAML-wins, no OR-force-arm) | Landed 2026-08-10. Wireless arm remains UNCAPTURED (docs/carplay/04_CAPABILITIES_AND_CONFIG.md) — enabling it there is a deliberate experiment that can silence media. A transport-specific gate, if needed, belongs in an app-side `wired:`/`wireless:` arm for the key (B5's shape), NOT a box-side veto of a value the app pushed (directive 2). |
| **B3** | Metadata tier: `CARPLAY_METADATA` / `/tmp/carplay_metadata` → an app-pushed `metadata: {tier, skip}` section, armed once per process (first-arm-wins) on both the wired (iap2d) and tunnel (carplayd) arms via `iap2-core::config` | Landed. Pushed path accepted on the AirPlayTunnel arm (`tier: extended`: 342 B Identify → `0x1D02`; `tier: all` refused; `docs/ops/captures/2026-08-10_TUNNEL_IDENT_REJECT_tier_all_voiceover_cursor.txt`); not verified on the wired arm. Mechanism, `add`, precedence, scope, `0x1D03` risk: docs/carplay/05_METADATA_AND_CONTROLS.md §5.2; compiled vs pushed split: §2a. |
| **C** | Hardcoded configurable values → pushed config: Identify param 20/21 vehicle identity (the EV-telematics foundation), the advertised `/info` accessory name, display-features + HID descriptor derivation, and hold-IDLE-until-config in place of the compiled resolution default (and, with it, the retirement of the compiled metadata-tier `proven` floor B3 left standing) | **C-0 + C-1 + C-2 landed 2026-08-10; C-3 landed 2026-09-01 (code landing, wired arm; the tunnel arm takes the pushed identity via `iap_tunnel::set_pushed_identity`; not device-verified); C-6 PARTIAL; C-4 open (box half in code); C-5, C-7, C-8, C-9 open.** C-4 / C-5 ordering: box rule, not established on hardware (below). Per-item status, the C-6 blocker and the C-2 follow-ups: "Workstream C — detail" below. |
| **D** | Schema/serde expansion: full `hidConfig` parse, `lunaConfig`/`carpConfig`/`altDisplayPanels`, folding the hand-maintained wired `SENT_MSG_IDS`/`RCV_MSG_IDS` floor into the generated table, wireless credentials from pushed config | Partially started (2026-10-19): `hidConfig` parses 8 of Apple's 21 keys and only 4 are acted on (`vehicle_config.rs`, `HidConfig`); `altDisplayPanels` has a struct but no consumer outside tests; `lunaConfig`/`carpConfig` have no field at all (serde-ignored). The wired `SENT_MSG_IDS`/`RCV_MSG_IDS` floor is NOT folded into the table (`message.rs` `SENT_MSG_IDS`/`RCV_MSG_IDS`, unioned in the wired arm). Wireless credentials from pushed config: UNVERIFIED (not traced). |
| **docs/carplay/04_CAPABILITIES_AND_CONFIG.md refresh** | The YAML-framework doc is THREE schema versions behind: it covers none of B5's `audio.wired`/`audio.wireless` arms, B3's `metadata:` section, or C-2's `accessoryName:` + `iapConfig:` + four new `hidConfig` keys, and needs a decision on whether it stays a schema of record now that the app's emitter is authoritative | Open (re-checked 2026-10-19: the glossary below still has no entries for `accessoryName`, `audio:`, `limitedUIConfig`, `oemIconConfig`, `appDrivenSetup`, `iapConfig`, `metadata:`, `view_area_anim_ms`; the "what is applied" list was refreshed this date). Kept out of B3: it carries its own judgement calls and would have put an ungated rewrite into a gated change. Drifts further with each B/C/D workstream. |
| **E** | Cleanups: the `clear_levers` gap that defeated the sanctioned app-less bench override, plus stale code comments | Landed 2026-08-10 (gate unanimous). `clear_levers` now clears cornerMasks AND logTransfer to their env presence — both sanctioned app-less overrides had never worked (docs/carplay/04_CAPABILITIES_AND_CONFIG.md had already noted the cornerMasks one "never actually worked"). `CARPLAY_HEVC` still clears to `false` (docs/carplay/04_CAPABILITIES_AND_CONFIG.md records its env form as vestigial). Five stale comments corrected. NOT yet deployed. |

#### Workstream C — detail

**Status by item**

| Item | Status | Notes |
|---|---|---|
| C-0 | Landed 2026-08-10 (research) | Apple's spec archive marks param-20 sub 2 `EngineType` and sub 11 `SupportedChargingConnectors` `[0+]`, so a hybrid emits repeated sub-2 TLVs; the planned "first entry wins" degrade path was dropped. The per-connector power subs (12-20) are count-1, so duplicates must be deduped. |
| C-1 | Landed 2026-08-10 (plumbing, ZERO wire change) | `iapConfig:` parsing + resolved `VehicleIdentity` in `iap2-core::config`, `build_ident_info_with` threading, param-20 emission from config, param-21 gated on a pushed `vehicleStatus:` block. The wireless (BT-time) arm substitutes the baseline INSIDE the builder, so docs/wireless/00_WIRELESS_CARPLAY.md's byte-pin is structural, not conventional. Nothing read the identity until C-3. |
| C-2 | Landed 2026-08-10 | App half: a Vehicle Identity panel emitting `accessoryName:` + `iapConfig:`. Receiver-side schema: `accessoryName` plus four `hidConfig` keys — three of which the app was ALREADY emitting and serde was silently discarding. These are parse-only: `apply()` never reads them and `info.rs` still emits the constant features word. Framing stays box-owned: param-21 capability flags are sorted onto the wire by the box, not by the app's UI grouping order. |
| C-3 | Landed 2026-09-01 — CODE landing, not a device proof | `box/iap2d/src/main.rs` passes the app-pushed identity (`vehicle_identity_from(&cfg)` / `vehicle_identity()`) into `build_ident_info_with` / `build_ident_info_excluding_with`, so the wired Identify carries param 20 from config. The tunnel Identify (`iap_tunnel.rs` `set_pushed_identity` / `tunnel_ident_body`, called from `box/carplayd/src/main.rs`) also takes the pushed identity; the BT Identify (`bt_driver.rs`) uses the baseline identity. No iPhone acceptance of that param-20 content has been observed and logged on either arm, so it is not device-verified. |
| C-4 | Box and macOS app in code; AirPlayTunnel arm accepted on device (docs/carplay/05_METADATA_AND_CONTROLS.md §5.9); Usb arm not tested on device | Box: `features.rs` opt-in row `vehicle_status`. App: `SettingsWindow.swift`, `Vehicle/AccessoryFeeds.swift` `VehicleStatusFeed`. Declaration, emission and send rules: docs/carplay/05_METADATA_AND_CONTROLS.md §5.9. 0xA101 params 26/27 (`ChargingParameter` / `ConsumptionParameter`) not sent (Capability status row 4b). Ordered before C-5 (box rule, below). |
| C-5 | Open | Ordered after C-4 (box rule, below). |
| C-6 | PARTIAL | The 63-UTF-8-byte bounding helper `VehicleConfig::accessory_name_bounded()` exists (`crates/vendor/receiver/src/vehicle_config.rs`, with a derivation and tests), but nothing outside tests calls it. `accessoryName` is not applied anywhere; iap2d passes the literal `"CarLink"` to `message::accessory_name` in `box/iap2d/src/main.rs`. BLOCKER below. |
| C-7, C-8, C-9 | Open | C-9 = hold-IDLE-until-config. |

**C-4 / C-5 ordering (box rule, not established on hardware).** A pushed `iapConfig.vehicleStatus`
without `metadata.add: [vehicle_status]` emits param 21 with none of `0xA100/0xA101/0xA102` in params 6/7
(docs/carplay/05_METADATA_AND_CONTROLS.md §5.9). Whether iOS rejects that shape: unknown (the i2mspec
text states no dependency). A `0x1D03` is unrecoverable within a session.

**Param-21 gate.** `vehicleStatusUnlocked` (compile-time, `SettingsWindow.swift`) gates the EMITTER, not just the
UI; it is `true`, and the "Declare vehicle status" setting defaults off. The setting persists and re-pushes every
connection; the Settings warning text states it is simulated, not verified on hardware, and that iOS can reject the
whole identification (`VehicleTab.swift`).

**C-6 BLOCKER — bound `accessoryName` before it reaches a `Tlv`.**
- The overflow guards in `Tlv::str`/`Tlv::bytes` and `Link::build_msg` are `debug_assert!`s, COMPILED
  OUT of the box's release profile. An over-long name produces a silently truncated `0x1D01` — no
  panic, no log — on the one message whose rejection is unrecoverable within a session.
- The name lands in THREE TLV positions (param 0 `Name`, param 20 sub 1 `Name`, param 20 sub 6
  `DisplayName`, plus param 21 sub 1 once armed), so per-field bounding does not generalise. The cap
  belongs at the iap2d call site.
- The byte budget is a C-6 decision. C-2 did not pick one: an unvalidated bound presented as a
  validated one is worse than none.

**C-2 follow-up #1 — make the Swift emitter testable (highest-value open item on this workstream).**
- Gap: `iapConfigYAML`, `dedupedConnectors()`, `effectiveVehicleStatusCaps()` and `resetToDefault()`
  have ZERO automated coverage. `host/MacHost/tests/run_tests.sh` compiles `App/VehicleConfig.swift`
  but not `SettingsWindow.swift`; adding the latter pulls in ControlsBridge -> AltVideoWindowController
  -> VideoDecoder -> VideoToolbox/IOKit, i.e. the whole app.
- Why it matters: app/box schema drift is the repeated failure mode here — three `hidConfig` keys the
  app emitted were silently discarded by the box for months.
- Fix: move the pure emitter into `App/VehicleConfig.swift`, which exists for this purpose (its
  docstring: "Lives HERE, not next to the emitter in SettingsWindow.swift, because tests/run_tests.sh
  compiles this file and not that one"), and have the model delegate.
- Proof of concept: built and mutation-verified 9/9 by the C-2 gate, taking the Swift suite 174 -> 181,
  with a golden string byte-identical to `iap2-core`'s `APP_EMITTED_IAPCONFIG` so one literal is shared
  across Swift, iap2-core and receiver. Preserved at `scratchpad/r4_swift_emitter_testable.patch`.
- **The patch's golden string is STALE**: generated before `vehicleStatusUnlocked`, before connectors
  are dropped for non-electric vehicles, and before the box-side capability sort. Whoever lands it
  must REGENERATE the golden from the current emitter and re-diff it against
  `APP_EMITTED_IAPCONFIG`; the shared-literal argument holds only if the literal is re-derived. The
  9/9 mutation table is evidence the test DESIGN works; its fixture bytes are not.
- Status 2026-10-19: still open for `iapConfigYAML`. `host/MacHost/tests/run_tests.sh` still does not
  compile `SettingsWindow.swift`, where `iapConfigYAML`/`dedupedConnectors()`/
  `effectiveVehicleStatusCaps()` live. A partial guard covers the OTHER emitter members:
  `tools/regen_app_yaml_fixture.py`/`check_app_yaml_fixture.py` extract `var yaml`, `metadataYAML`,
  `audioYAML` etc. by string anchor, but `iapConfigYAML` is not in that anchor list (see the header
  comment in `SettingsWindow.swift`).
- Deferred from C-2 on purpose: as written it duplicates the four static vocabularies into a second
  type, so landing it requires rewiring `SettingsWindow` to delegate — a refactor for its own gated
  change, not a schema commit.
- Interim protection: the C-2 gate verified app<->box parity byte-for-byte by hand and confirmed the
  iap2-core fixture is byte-faithful; `every_name_the_app_can_emit_resolves_to_a_wire_id` pins all 31
  app-side names.

**C-2 follow-up #2 (cosmetic):** the per-row connector `Picker` still offers already-used types.
Both the app and the box drop duplicates, so nothing malformed can ship. The UI should grey used
entries the way the mutually-exclusive `rangeWarning` rows are greyed — one pass, not a third
mechanism for the same rule.

---

## The YAML VehicleConfig framework

<!-- absorbed: ../carplay/04_CAPABILITIES_AND_CONFIG.md -->

The host-authoritative config pipe that replaces carplayd's hardcoded resolution (docs/carplay/06_AV_PIPELINE.md) with a
runtime `VehicleConfig` the macOS app pushes to the box. Based on Apple's CarPlaySimulator
authoring schema (docs/carplay/03_SDK_GROUND_TRUTH.md §2, `reference/carplay_sdk/apple_vehicleconfigs/`).
The **pipe is complete end-to-end** and the **resolution lever is config-driven**; the rest of the
Apple schema parses but is not yet acted on. Current applied set: "What's applied" below. iAP2 half:
§2a — a second reader, `iap2-core/src/config.rs`, parses the SAME file for `metadata:` and
`iapConfig:`; iap2d and carplayd both arm from it.

**Host-side symbols (verified 2026-10-19):**
- Emitter: `VehicleConfigModel.yaml`, `SettingsWindow.swift:1068`, pushed via
  `client.sessionConfig = cfg.data()`, `AppDelegate.swift:1197`. `VehicleConfigModel` is the single
  source of truth.
- Removed: `AppDelegate.vehicleConfigYAML(width:height:)` (`AppDelegate.swift:885` says so) and
  `DisplayResolution.saved` (only a comment remains at `SettingsWindow.swift:63`).
- Surviving: `reinitializeAdapterSession`/`handleOCBMTransportLost` at `AppDelegate.swift:818,808`.
- Other Swift symbols in the dated records below predate the `VehicleConfigModel` refactor; grep
  before relying on one.
- The video counter is no longer implicit: the box stamps a per-frame `seq`.
- `vehicle_config.rs` carries 42 `#[test]`s.

### Model — host-authoritative / ephemeral
The macOS app is the source of truth. It authors an Apple-shape `VehicleConfig` YAML and ships it
**verbatim** on the OCBM `CT_SUBSCRIBE` frame (the wire already carried `[CT_SUBSCRIBE][yaml bytes]`).
The box never persists it — the config lives and dies with the session.

```
 macOS app                    ocbmd (box)                         carplayd (box)
 ─────────                    ───────────                         ──────────────
 VehicleConfig YAML  ──SUBSCRIBE──▶  write /tmp/carplay_cfg.yaml
 (VehicleConfigModel.yaml)           (atomic .tmp+rename)
 ~1 Hz HEARTBEAT ───────────▶       (keeps session alive)
                                                          iPhone control connection ▶ load_device_config()
                                                            read /tmp/carplay_cfg.yaml → VehicleConfig
                                                            → DeviceConfig → build_info() → /info
 STOP / heartbeat-loss ─────▶       remove /tmp/carplay_cfg.yaml
```

Why this shape works without re-pairing: `/info` is re-served on every control connection, and
resolution (`displays[].widthPixels/heightPixels`) is in the **reconnect-consumed class** (docs/carplay/06_AV_PIPELINE.md §"Why
no forget", docs/carplay/03_SDK_GROUND_TRUTH.md §3 Class A). A SUBSCRIBE-pushed config is picked up on the next session — no iOS
"forget", no mid-session surgery.

### Wire / storage format — the Apple YAML itself
Authoring **and** transport **and** on-box format are all the same Apple `VehicleConfig` YAML — no lossy
translation. `serde_yaml` on the box pulls only pure-Rust `unsafe-libyaml`, so it cross-compiles to
armv7-musl with no C libyaml (verified). serde **ignores unknown fields**, so the app can send the FULL
Apple template today and the box reads only what it currently consumes — forward-compatible by
construction.

### What's applied vs parse-only (this cut)
- **Applied:** `displayPanelsConfig.mainDisplayPanel.pixelDimensions.{width,height}` → `DeviceConfig.
  display_width/height` → the `/info` `displays[]`, `viewAreas`, and HID touchscreen logical maxima
  (all three via `build_info`, `info.rs`). This is the coded-resolution lever (docs/carplay/06_AV_PIPELINE.md).
- **Applied (2026-09-05):** `videoStreamsConfig.mainVideoStream.viewAreas[1].viewArea` (+ our `initial`
  extension key) → `DeviceConfig.main_view_area_2` → the SECOND main `viewAreas[]` entry, `initialViewArea`
  and derived `adjacentViewAreas` in `/info` (the Dock resize button). Main stream only; positive-only in
  `apply()`, containment refused loudly in `info.rs::view_area_2`, and it auto-arms `viewAreas` like a real
  inset. The `CARPLAY_VIEWAREA2` bench lever is the app-less fallback, consulted only when no host config is in force (D3). Host: `VehicleConfigModel.viewArea2*`
  validated by `ViewArea2Rule` in severity order (containment → all four values even → positive dims → the
  product floor 800x480 landscape / 480x800 portrait); the entry is emitted only when enabled AND legal, so
  the OFF document is byte-identical (docs/carplay/06_AV_PIPELINE.md §3).
- **Guard:** dimensions are applied only when both are > 0; a partial/garbled config falls through to the
  box default (never zeros the resolution out from under a session). The guard stays; the box default
  it falls to is an interim safety floor — target state per docs/carplay/04_CAPABILITIES_AND_CONFIG.md is hold-IDLE-until-config, with
  no box-side default for a configurable value.
- **Applied (verified in `apply()` / `load_device_config` 2026-10-19):**
  main + alt `maxFPS` (30/60 only; `vehicle_config.rs:834-842,889-894`); first-entry safe areas with
  `drawUIOutsideSafeArea`; `audio:` (wired/wireless arms, flat `formats`/`preset`; token set:
  docs/carplay/06_AV_PIPELINE.md "Codec vocabulary"); `limitedUIConfig`
  elements; `oemIconConfig` (base64 PNG set + label + visible); top-level `rightHandDrive` → `/info`
  boolean (`:927`); `view_area_anim_ms` (clamped 0..=10000); and, via `levers::*`/`events::*` in
  `box/carplayd/src/main.rs:742-857`: `enablesHEVC`, `enablesViewAreas` (or any real inset),
  `enablesCornerMasks`, `enablesLogTransfer`, `enablesMainBufferedAudio` (YAML-wins), `appDrivenSetup`,
  `enablesUIAppearance`/`enablesMapAppearance`/`enablesFocusTransfer`, `altVideoStreams[]` (alt screen +
  dims), and the `hidConfig` booleans `dPadSupport`, `knobSupport`, `telephonyButtonsSupport`,
  `touchScreenSupportsMultiTouch`.
- **Applied, top-level `data_streams`, `info_extensions`, `setup_features` (our extensions;
  `VehicleConfig::{relay_client_types, info_extensions, setup_features_if_proposed}`,
  `receiver::{ds_relay, info_ext}`):** armed per connection in `load_device_config` only (no env or bench form),
  cleared on every no-config path. Absent or null = none. Each block is validated where it
  is used and refused as a whole on any failed check (nothing armed for that block, one
  `[config] *** <key> REFUSED (<why>)` log line); the rest of the document still applies. Unknown
  sub-keys and non-string keys refuse the block. The box authors none of the content.
  - `data_streams: {relay: [<clientTypeUUID>, …]}`: type-130 client types relayed to the host
    unparsed (`CH_DATASTREAM`, ../ocbm/00_PROTOCOL.md). ≤ 8 entries, each `8-4-4-4-12` hex,
    case-insensitive, stored upper case; duplicates and the iAP client type `E9459FD0-…` refused. A
    listed type is admitted on wired and wireless (05_METADATA_AND_CONTROLS.md §1.2).
    `relay_unlisted_except: [<clientTypeUUID>, …]` (≤ 16, UUIDs, no duplicates; null = empty list):
    present = every type-130 stream with a UUID client type that is neither the iAP client type nor
    listed is relayed too (log-only on the host; `ds_relay::RelayConfig::unlisted_except`). On the box
    because admission is decided in the SETUP answer and an unknown UUID cannot be listed in `relay`.
  - `info_extensions: {<key>: <value>, …}`: each key merged into `/info`. Allowed keys
    (`info_ext::ALLOWED_INFO_KEYS`): `vehicleStateProtocolInfo` (mapping), `uiSyncInfo` (mapping),
    `displayPanels` (list of mappings), `fileTransferInfo` (mapping), `showsInstrumentsIdentifier` (string, 1–256
    characters; `info_ext::SCALAR_INFO_KEYS`, `MAX_SCALAR_LEN`); the allowlist is the box's only check on app-added keys. Values: mappings, lists, strings,
    booleans, integers, finite reals (null and tagged values refused); nesting ≤ 16, ≤ 8192 values,
    binary plist ≤ 64 KiB. A key the box already wrote is not replaced (log line). Every pushed key is served
    as pushed, log `[info] extensions served: [...]`. The feature-paired keys (`info_ext::FEATURE_PAIRED_INFO_KEYS`:
    `uiSyncInfo`/`uiSync`, `fileTransferInfo`/`fileTransfer`) are not gated on the phone's proposal: `/info` is
    answered before the phase-1 SETUP (device-observed, iOS 27.3 wireless), so only the SETUP token follows the
    proposal. The app pushes each only while its Ultra probe option is on. Observed: `uiSyncInfo` served to a phone
    that did not propose `uiSync` → `RTSP/1.0 400 Bad Request` on the event channel, TEARDOWN before A/V
    (../ops/04_OPEN_ITEMS.md CarPlay Ultra); `fileTransferInfo` absent while the phone set `updateDataChannel = 1`
    → `Info response validation failed; entry for fileTransferInfo expected but not found.`
    (05_METADATA_AND_CONTROLS.md §1.9).
  - `setup_features: {if_proposed: [<token>, …]}`: in the box-driven SETUP answer each token is added
    to `enabledFeatures` only when the phone's request proposed it, in pushed order, before
    `iAPChannel`/`sessionManagement`. ≤ 8 tokens, 1–64 ASCII alphanumerics, no duplicates. A token present
    more than once in the assembled `enabledFeatures` is sent once (first kept, order kept;
    `info_ext::dedupe_features`). With app-driven SETUP the app authors the answer (same de-duplication,
    `AirPlaySetupSession`).
  Pushed document size: the whole config travels in one SUBSCRIBE; the macOS app commits at most
  `OCBM.maxSubscribeYAML` = 65514 B (65536 − opcode − newline − the `mic_host_eld` line); a larger document is not
  committed (refusal: ../host/00_MACOS_HOST_APP.md control socket `save`). From macOS app build 29 the
  `vehicleStateProtocolInfo` tree is emitted in flow style (one line per characteristic): tree with every Ultra
  lever on 25787 B (block style 47725 B); Ultra blocks together 27231 B (block style 49169 B); `/info` bytes
  identical for both forms (`info.rs` `compact_and_block_pushed_documents_give_identical_info_bytes`, fixtures
  `tests/fixtures_vdp/pushed_ultra_all_on*.yaml`). Device (iPhone19,2 iOS 27.3 wireless, C2Air overlay
  `20261209T1151Z`): app build 28 with `climate.full` + `clusterContent` produced 67017 B, refused; app build 29
  with every add-on on saved, box `/tmp/carplay_cfg.yaml` 58474 B. The OEM icon set (`oemIconConfig`, base64 cap
  48000 B) together with every Ultra lever can still exceed the limit (../ops/04_OPEN_ITEMS.md CarPlay Ultra).
  The macOS app emits these from its Ultra probe settings (`UltraProbe.pushedYAML`): vehicle data (label "Ultra probe: vehicle data", control key `ultraprobe`; not a box key; capability status row 4), `uiSync`, `fileTransfer` (`data_streams.relay_unlisted_except`, `setup_features`, `info_extensions`), `displayPanels` with optional `displayPlugins` entries (`info_extensions`). Ultra probe options added in macOS app builds 25–28 (all default off; `UltraProbeOptions`, `App/VehicleConfig.swift`):
  - `ultraprobe.clusteridentifier off|panel|info`: `showsInstrumentsIdentifier` = the cluster panel id on the cluster
    `displayPanels` entry (`panel`, app-authored, needs `displayPanels`) or a top-level `/info` string = the cluster display id
    (`info`, through `info_extensions`). Probe for the key iOS CarKit reads (`-[CARDisplayInfo
    _showsInstrumentsFromCapabilitiesWithIdentifier:defaultValue:]`, CarKit iPhone19,2 iOS 27.3 (24C5049f) @0x1c30e0c84;
    ../ops/03_REFERENCE_INDEX.md §D). Which `/info` field iOS copies into the capabilities it reads: unknown.
  - `ultraprobe.clusterknob on|off`: pushes top-level `cluster_knob: true` (below).
  - `ultraprobe.themegeometry on|off`: nothing pushed beyond the display fields it writes (main / alt `pixelDimensions`,
    `physicalDimensions`, density, full-frame view areas from the theme package; ../host/00_MACOS_HOST_APP.md CarPlay Ultra presentation).
  - `ultraprobe.clustervideo auto|on|off`: host presentation only, nothing pushed.
  - `ultraprobe.accessory.climate.full`, `.radio`, `.clusterContent` and `ultraprobe.cluster.zone1|zone2`: VDP accessory tree
    served by the app (05_METADATA_AND_CONTROLS.md §1.6), nothing added to the pushed YAML.
  Device results (`ultraEnabled`, cluster identifier, cluster knob, accessory allocation): ../ops/04_OPEN_ITEMS.md CarPlay Ultra.
- **Applied, top-level `cluster_knob: bool`** (our extension; `vehicle_config.rs` → `DeviceConfig::cluster_knob`):
  true = `/info` `hidDevices[]` uid 6 "CarLink Cluster Knob", product id 6, Apple's knob descriptor (`knob_descriptor`),
  `displayUUID` = the alt/cluster display uuid; emitted only when the alt display is present. Absent/false = no entry,
  `/info` unchanged. [3P] LIVI binds a cluster knob to the cluster display uuid (`hid.rs` `cluster_knob_device`).
  App source: `set ultraprobe.clusterknob`.
- **Applied, top-level `display_uuids: {main: <id>, alt: <id>}`** (our extension; `info::parse_display_uuids`):
  replaces the two compiled display uuids in `/info` `displays[]`, `hidDevices[].displayUUID` and every
  `/command` that names a display. Both required, different, 1–64 of `A-Z a-z 0-9 . _ -`; refused → constants,
  one log line. App source: `set ultraprobe.themedisplays`.
- **Applied by the iAP2 arms, top-level `carplay_start_session: {wired, wireless, source_version?, sdk_version?,
  security_type?, mutual_auth, theme_assets}`** (our extension; `iap2-core` `config.rs` `StartSessionLever`):
  `wired` / `wireless` (bool) = that arm's Identify declares `0x4301`/`0x4300` and answers `0x4300` with `0x4301`;
  `theme_assets` (bool) = Identify transport sub 5 `TransportSupportsThemeAssets` on the arms that are on;
  `mutual_auth` (bool) = 0x4301 param 8 (not supported by OCBM; device result 02_SESSION_LIFECYCLE.md §4.5); `source_version` / `sdk_version` (1–64 printable
  ASCII or null) = params 5 / 6 overrides; `security_type` (0–255 or null) = WirelessAttributes sub 4. Absent, null
  or refused (unknown key, wrong type; one `carplay_start_session REFUSED` line) = all off, Identify bytes unchanged.
  Path, values, device results: 02_SESSION_LIFECYCLE.md §4.5. App source: Settings ▸ Vehicle ▸ Data feeds "iAP2
  CarPlayStartSession" fields, `set startsession.<option>` (../host/00_MACOS_HOST_APP.md); the app emits the block only when `wired` or
  `wireless` is on.
- **Applied with the lever, top-level `theme_asset: {identifier, version, sdk_version?}`** (our extension;
  `iap2-core` `config.rs` `ThemeAsset`): identifier / sdk_version 1–64 printable ASCII, version int32; 0x4301
  params 6 (`CarPlaySDKVersion`) / 7 (`AssetInformation`) when `carplay_start_session` sends a 0x4301; otherwise
  logged only. App source: `set ultraprobe.themeasset`.
- **Applied by the iAP2 reader (`crates/vendor/iap2-core/src/config.rs`, not `vehicle_config.rs`):**
  `metadata: {tier, skip, add}` and `iapConfig.{vehicleInfo, vehicleStatus, location}` (Identify params
  20/21/22); per-key arms and conditions: §2a table.
- **Parsed but NOT consumed (verified 2026-10-19):** `accessoryName` (bounded accessor unused),
  `hidConfig.{touchpadSupport, steeringWheelSupport, mediaButtonsSupport, touchScreenMode}` (the
  `displays[].features` word stays the constant at `info.rs:942`), and `altDisplayPanels[]`.
  **Not even parsed (no struct field; serde drops them):** `lunaConfig`, `carpConfig`, and every other
  `hidConfig` key (knob sub-options, touchpad dims, `touchScreenSupportsCancel`, `notificationButton`, …).
  Mapping these to the app-pushed config is the design (doctrine above); they are on the schema
  roadmap.
- **Not from YAML:** accessory identity (`device_id`, pairing `pi`, Ed25519 seed) — derived per box
  from a hardware id by `crates/vendor/wireless/src/box_identity.rs` and handed to the wireless carplayd
  through env (`CARPLAY_DEVICE_ID`, `CARPLAY_PI`, `CARPLAY_ED_SEED`; compiled fallbacks when absent);
  carplayd's in-process mDNS discovery advertises the same values. Never touched by the vehicle config. `VehicleConfig.name` is template
  metadata (e.g. "Widescreen"), NOT the advertised accessory name, so it is not the field to map. The
  advertised `/info` name is a configurable value: per the doctrine it becomes app-pushed (a dedicated
  config field, `accessoryName`); the fixed in-binary name is interim.

### Files (direct links)
- **`crates/vendor/receiver/src/vehicle_config.rs`** (NEW; the pre-vendoring path was
  `ncm_carplayd/receiver_core/crates/receiver/src/vehicle_config.rs`, see
  docs/carplay/00_ARCHITECTURE.md) — `VehicleConfig` serde
  struct mirroring Apple's schema (subset), `from_yaml()`, `apply(DeviceConfig)`. 42 `#[test]`s
  (2026-10-19); the original 4: main-panel dims pulled (not the identically-named viewAreas
  `width`/`height`), non-1920 honored, partial/zero → base, malformed → error.
- `receiver/Cargo.toml` — added `serde` + `serde_yaml` (NOT behind the `mic-uplink` feature, so carplayd's
  `default-features=false` build includes them). `receiver/src/lib.rs` — `pub mod vehicle_config;`.
- **`box/ocbmd/src/main.rs`** — `CARPLAY_CFG_FILE=/tmp/carplay_cfg.yaml`, `write_cfg_file()` (atomic,
  empty→remove) / `clear_cfg_file()`; write on SUBSCRIBE, remove on STOP + heartbeat-loss + startup.
- **`box/carplayd/src/main.rs`** — `DEVICE_ID`/`PAIRING_IDENTITY` consts, `base_device_config()`,
  `load_device_config()` (reads the YAML, falls back on absence/parse error). `build_info` moved **into**
  the accept loop (was built once from the 800×480→1920×720 hardcode); built per connection now.
- **`host/MacHost/carlink_macOS/App/SettingsWindow.swift`** (`VehicleConfigModel.yaml`, `:1068`) builds
  the Apple-shape YAML and `AppDelegate.swift:1197` hands `cfg.data()` to `client.sessionConfig`
  (originally an ad-hoc `screen:{w,h,dpi}` string).

### Verification
- `cargo test -p receiver --no-default-features vehicle_config` → 4/4 pass (2026-07-10 cut; the module now carries 42 `#[test]`s).
- `cargo zigbuild --target armv7-unknown-linux-musleabihf --release -p carplayd -p ocbmd` → clean.
- Host app `xcodebuild -scheme carlink_macOS -configuration Release CODE_SIGNING_ALLOWED=NO` → BUILD SUCCEEDED.
- **Hardware validation: PASSED (2026-07-10).** Deployed at idle via `tools/uart_push.sh` (OCBM
  unavailable with the app closed), rebooted. *(Incomplete install — hand-copied binaries, predates
  Rule #1; not a supported configuration. `uart_push.sh` is a manual single-file transfer tool for
  owner-directed development only, not an install/update path.)* On the app's next launch the full pipe was observed:
  - app `SUBSCRIBE sent (375 B config)` → ocbmd `SUBSCRIBE (375 B config)` → `/tmp/carplay_cfg.yaml`
    landed byte-for-byte (the `CarLink Widescreen` VehicleConfig)
  - `[carplayd] cfg: /tmp/carplay_cfg.yaml (375 B) → 1920×720` (file read + parsed + applied per connection)
  - host decoder `Format updated from SPS/PPS — 1920×720` (iPhone encoded at the YAML-driven resolution)
  - `phase=STREAMING`
  - Controllability (a different value) was not part of this run — it needs an app rebuild with a non-1920
    `vehicleConfigYAML` (interrupts the live session); see the follow-on below. The `cfg:` log line proves the
    file-driven path (absent → no `cfg:`).

#### Controllability + host-side geometry (2026-07-10, follow-on)
Pushed resolution changed to **2400×960**; the full chain follows a live value change:
`app SUBSCRIBE → /tmp/carplay_cfg.yaml width:2400 → [carplayd] cfg … → 2400×960 → decoder Format … 2400×960`,
rendering full-frame. Host changes so a resolution change is one coherent action:
- *(Historical 2026-07-10 wording; `DisplayResolution.saved` and `AppDelegate.setupDevice`'s YAML build no longer exist — `VehicleConfigModel` is the source now, see "Host-side symbols" above.)* **`DisplayResolution.saved` is the single source of truth** for the CarPlay resolution. `AppDelegate.
  setupDevice` builds the pushed YAML from it AND calls `windowController.applyResolution` with the same
  value, so the window shape always matches what the iPhone encodes (no letterbox from a mismatch).
  `DisplayResolution.defaultResolution` is already 2400×960.
- **Neutralized the legacy adapter-reset** in `changeResolution` + `customResolution`
  (`AppDelegate.swift`): they now resize the window only. The removed `reinitializeAdapterSession(...)`
  re-enumerated the USB adapter mid-session, which reset the host video-decrypt counter/keys while the box
  kept streaming → the video-decrypt desync. (Left `reinitializeAdapterSession` in place for the genuine
  `handleOCBMTransportLost` path.) These are interim; a broader host-app redesign will own config UI.

**Video-decrypt desync — corrected root cause.** (2026-07-10 record; the box now stamps a per-frame
`seq`, see "Host-side symbols" above.)
- Symptom: a first 2400×960 attempt showed `video ok≈11 fail≈100+` with box
  `live-A/V backpressure … dropped`.
- Mechanism: the forward-encrypted video used an **implicit sequential ChaCha20 counter**
  (`OCBMAVDecrypt.videoCounter &+= 1` per received frame; nonce = `counter_le64`, never transmitted),
  so ANY lost/dropped frame desynced decrypt permanently.
- Cause: **stateful** — it did NOT reproduce on a clean box reboot: a fresh 2400×960 session ran
  `video ok=190 fail=0` with **zero backpressure drops**. The desync came from the mid-session
  resolution switch / legacy menu-reset + accumulated backpressure, not from 2400×960 being over-budget.
- Caveat: load ≈1.33 on the single core at 2400×960, so sustained heavy-motion video could approach
  the forward-encrypt ceiling and reintroduce drops → desync.
- Hardening (separate task): make the decrypt counter loss-tolerant (transmit it / emit a
  counter-advance marker on drop) so a dropped frame is skipped instead of stopping video.

#### Operational gotcha — app/box boot race
The host app connecting at box-uptime ≈18 s can beat the OCBM gadget being fully ready: the app's HELLO is
lost, ocbmd never handshakes, the app SUBSCRIBEs optimistically anyway (≈20 s gap in its log), and the box
stays `host_present=0` with no ocbmd lines in `/tmp/box.log`.
- Workaround: quit + reopen the app for a fresh HELLO once the box is fully booted (no box change).
- Fix (not implemented): the app retries HELLO until HELLO_ACK.

#### Deploy/build gotchas hit during validation (for next time)
- **xcodebuild writes to DerivedData, not `host/MacHost/build/`.** The stale `build/Debug|Release`
  dirs are leftovers; launching them runs OLD code. Launch the `-showBuildSettings`
  `BUILT_PRODUCTS_DIR` app (Xcode's `DerivedData/carlink_macOS-…/Build/Products/<cfg>`).
- **`strings`/`nm` don't surface Swift interpolated-literal segments or (stripped) symbols** — do not use
  them to check whether a change is in the binary; verify functionally (the box shows the pushed YAML).
- `ocbm-host push` is the protocol's `CH_FILE` channel (`FILE_OPEN`/`FILE_DATA`/`FILE_CLOSE`, handled by `ocbmd`); any
  OCBM client can use it. `ocbm-host` claims the USB interface itself, so no other OCBM host may hold the link (close
  the host app). `tools/uart_push.sh` needs no OCBM link. Install or update OCBM only as the complete set
  (`tools/ocbm_install.sh` / `tools/ocbm_overlay.sh`).
  `ocbm-host push` and `tools/uart_push.sh` are MANUAL single-file transfer tools, used only with the
  owner's direct authorization; a unit with hand-copied parts is INCOMPLETE and must not be distributed.

### Schema coverage

The framework parses the Apple `VehicleConfig` shape; what is *applied* is listed under "What's
applied vs parse-only" above. Extending coverage is per-field work of the same shape each time:
parse the key, emit it in `/info` or the SETUP response, then act on it. Open items:
`../ops/04_OPEN_ITEMS.md`.

## VehicleConfig field glossary

<!-- absorbed: ../carplay/04_CAPABILITIES_AND_CONFIG.md -->

User-facing tooltip/info-popover copy for the CarPlay config UI fields that come from Apple's own
`CarPlayConfigs` schema. One entry per field:
**field** · one-line summary · explanation (≤240 chars, paste-ready for a tooltip) · evidence.

> **Coverage gap (noted 2026-08-16).** This glossary covers the APPLE schema only ("one entry per
> field" = one entry per *Apple-schema* field). App-added config keys have **no entry here yet**:
> `accessoryName`, the whole `audio:` section (documented in
> [`../carplay/06_AV_PIPELINE.md`](../carplay/06_AV_PIPELINE.md)), `limitedUIConfig`, `oemIconConfig`,
> `appDrivenSetup`, `iapConfig`, and the `metadata: {tier, skip, add}` block (CLAUDE.md /
> docs/carplay/05_METADATA_AND_CONTROLS.md).

Evidence tags: **[E]** grounded in a cited Apple symbol / template value / binary string; **[I]** careful
inference from the field name only (no wire mapping found) — do not treat [I] specifics as fact.

Sources: `CarPlayConfigs` Swift module in `…/CarPlaySimulator.devicekitplugin/Contents/MacOS/CarPlaySimulator`
(field names taken from the CarPlaySimulator module's public Swift symbols and the shipped
`VehicleConfigs/Configs/*.yaml` templates); project doc `../carplay/03_SDK_GROUND_TRUTH.md`. ("carplay/03 §N" below means that file's "SDK ground truth" section N; it replaces the retired "doc 13 §N" citations, 2026-10-28.)

> **⚠️ Wired vs inert.** This glossary describes the *full Apple schema*: a field here is a capability
> the config UI can express, **not proof the box acts on it**. Treat every entry as a *declaration of
> intent* unless its wiring is confirmed in `info.rs`/`vehicle_config.rs`. The app's own
> `FieldInfo.inertKeys` list (`host/MacHost/carlink_macOS/App/Settings/FieldInfo.swift`; moved from
> `SettingsWindow.inertKeys` in the 2026-09-04 Settings reorganisation) is not authoritative —
> **eight of the fields it marks inert are armed today**. GROUND TRUTH is `vehicle_config.rs`'s
> accessors plus the `levers::`/`events::` calls in `box/carplayd/src/main.rs`. The list, the eight,
> and the setter names: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-22-1`.

---

### 1. Authoring metadata (Config level)

#### name
Human-readable label for this vehicle/accessory profile.
Display name of the config preset (e.g. "Standard Video Playback", "Widescreen"). No on-wire effect — it identifies the profile in the picker and is **NOT** sent as the accessory name: `vehicle_config.rs` does not map YAML `name` onto `DeviceConfig.name`. The accessory name is the separate top-level `accessoryName:` key, parse-only until C-6 (re-verified 2026-10-19: `accessory_name_bounded()` in `vehicle_config.rs` has no non-test caller; the `/info` `name` is `DeviceConfig.name`, `info.rs:1297`).
[E] `Config.init(name: Swift.String, …)`; `name:` in every `*.yaml`; `/info` key `name` (carplay/03 §3).

#### version
Config schema/format version. Always `1` today.
Marks which VehicleConfig schema this file is written against; Apple's templates all use `1`. Bump only if the field layout itself changes. Not a firmware version — that is `firmwareRevision`.
[E] `version: 1` in every `*.yaml`; `Config.init(… version: CarPlayConfigs.ConfigVersion …)`.

#### sortID
Ordering hint for the config list.
Integer that controls where this profile sorts among presets in the UI; lower shows earlier. Cosmetic only, no runtime behavior.
[E] `sortID:` in templates (e.g. Standard=2, Knob Only=1); `Config.init(… sortID: Swift.Int …)`.

---

### 2. Vehicle identity & behavior (VehicleConfig)

All from `VehicleConfig.init(manufacturer:model:hardwareRevision:firmwareRevision:serialNumber:clientOSBuildMinVersion:osInfo:rightHandDrive:electronicTollCollection:enhancedRequestCarUI:vocoderInfo:productPlanUID:removeWidgets:removeLiveActivities:)` [E] and the matching `/info` keys (carplay/03 §3).

#### manufacturer
Vehicle/head-unit maker name reported to the phone.
Free-text brand string the accessory advertises in `/info` (e.g. the automaker). Cosmetic identity; iOS may use it for logging/quirk handling. Empty = unset.
[E] `VehicleConfig.manufacturer : Swift.String`; `/info` key `manufacturer`.

#### model
Head-unit model name reported to the phone.
Free-text model string sent in `/info`. Identity only; does not change capabilities. iOS surfaces it in diagnostics and may key device-specific behavior off it.
[E] `VehicleConfig.model`; `/info` key `model`; Bonjour TXT `model`.

#### hardwareRevision
Hardware revision string of the head unit.
Cosmetic identity field advertised in `/info`. Purely informational for the phone; no functional gating.
[E] `VehicleConfig.hardwareRevision`; `/info` key `hardwareRevision`.

#### firmwareRevision
Firmware/software version of the head unit.
Version string the accessory reports in `/info`. Informational; iOS may log it or apply version-specific workarounds, but it does not toggle features on its own.
[E] `VehicleConfig.firmwareRevision`; `/info` key `firmwareRevision`; TXT `srcvers` (sourceVersion).

#### serialNumber
Per-unit serial number reported to the phone.
Unique identity string for this head unit. Informational; leave blank if you don't want to advertise one.
[E] `VehicleConfig.serialNumber`; identity/`deviceID` family in `/info` (carplay/03 §3).

#### clientOSBuildMinVersion
Minimum iOS build the accessory will accept.
Sets `clientOSBuildVersionMin` in `/info`. If the connected iPhone's build is older than this, CarPlay can refuse/limit the session. Leave empty to accept any build.
[E] `VehicleConfig.clientOSBuildMinVersion`; `/info` key `clientOSBuildVersionMin` (carplay/03 §3).

#### osInfo
Free-text OS/platform description of the head unit.
Informational `OSInfo` string in `/info` describing the accessory's own OS/stack. No functional effect.
[E] `VehicleConfig.osInfo`; `/info` key `OSInfo`.

#### rightHandDrive
Steering side of the vehicle: on = right-hand-drive.

**CarPlay: a supported `/info` key — implemented and DEVICE-VERIFIED 2026-09-05.** On a 2400x960
ultrawide panel over WIRELESS CarPlay (iPhone, `carplayd_wl`), pushing `rightHandDrive: true` moved the
CarPlay app rail, the status bar (clock/signal/battery), and the app-grid button to the RIGHT edge of
the projection; owner-confirmed on screen.
- Box: `vehicle_config.rs` `right_hand_drive` parses the YAML key and forwards it to
  `DeviceConfig.right_hand_drive`; `info.rs` `rightHandDrive` emits the `/info` boolean beside
  `oemIconVisible`, unconditionally as Apple's own stack does (default `false` = left-hand drive; a
  boolean has no absent-means-default case).
- macOS app: derives it from the neutral profile's `driverPosition` ternary (`right` ⇒ true), emitter
  `SettingsWindow.swift:1094`. Apple's key is a BOOLEAN, so `center` has no CarPlay reading and is
  sent as left (`false`); only Android Auto has a three-value `DriverPosition`. The YAML fixture was regenerated with the change. Since 2026-09-04 the app's
  source of truth is `driverPosition`; UserDefaults `vc.rightHandDrive` is a DERIVED value (`right` ⇒
  true) written by `save()` so an app downgrade reads something sane.
- Android client: pushes a hard-coded `rightHandDrive: false` (`VehicleConfigYaml.kt`,
  `line("rightHandDrive: false")`); it does not derive it from a driver-position setting.
- R14G17 does not describe the iOS-side effect; the on-screen result above is the evidence.

**Android Auto: live since 2026-09-04** (declared as `driver_position`, wire 2 / 1 / 3 for left / right /
center, rail side device-verified — see `docs/androidauto/01_SESSION_AND_AV.md`; `center` has no legacy
Bool reading, which is why the app's neutral `driverPosition` is a ternary).

**Apple source (R14G17, byte-authoritative where it covers a thing — repo CLAUDE.md, order of
authority #5):**
- `AppleCarPlay/Sources/AirPlayCommon.h:1103` — `// [Boolean] Whether or not to use right-hand drive
  mode.` / `#define kAirPlayKey_RightHandDrive "rightHandDrive"`.
- `AppleCarPlay/Sources/AirPlayReceiverServer.c:637-646` — read from the server config and inserted
  into the `/info` dictionary (guarded `if( obj )`, like every optional key).
- `AppleCarPlay_CommunicationPlugIn_IntegrationGuide.txt:385` — listed among the **Info Message** keys
  beside `oemIconVisible` and `OSInfo`: "rightHandDrive — Whether or not the vehicle is right hand
  drive ("0" or "1")".
- `docs/carplay/03_SDK_GROUND_TRUTH.md` §3 lists `rightHandDrive` among the top-level `/info` keys.

**Correction (2026-09-05).** From 2026-08-01 this entry said CarPlay had no `/info` key for driver
side ("Swift/YAML field only — no `/info` key, no parser"); "no parser" was true, "no `/info` key" is
refuted by the R14G17 source above. Cause: the app originally emitted `rightHandDrive` inside the
pushed **VehicleConfig YAML**, where `vehicle_config.rs` never parsed it and `info.rs` never emitted
it, so on 2026-09-02 the key was dropped as dead weight (`EMITTED_BUT_UNREAD`, "no consumer at all").
It is an `/info` plist key, not a VehicleConfig template key: the capability was unimplemented, not
absent.

[E] R14G17 `AirPlayCommon.h:1103`, `AirPlayReceiverServer.c:637-646`, Integration Guide line 385;
`crates/vendor/receiver/src/info.rs` `right_hand_drive` field and its doc-comment; on-screen device
result 2026-09-05. App-side status: `FeatureMatrix.swift` (`App/Settings/FeatureMatrix.swift`, the
`(.driverPosition, .carPlay)` arm) carries the `.proven("2026-09-05")` note. A stale sentence remains
at `host/MacHost/carlink_macOS/App/Settings/VehicleProfile.swift` (the driver-position doc comment),
"Apple has no consumer for it on the box today" — not this doc's to edit.

#### electronicTollCollection
Vehicle has an ETC/toll transponder: on = advertise ETC support.
Signals the car can participate in electronic toll collection so navigation can surface toll-related guidance. Off = no ETC capability advertised.
[E] `VehicleConfig.electronicTollCollection : Swift.Bool`.

#### enhancedRequestCarUI
Enable the enhanced "request CarPlay UI" behavior.
[I] Turns on an extended flavor of the accessory→phone request-to-show-UI flow (the `requestUI`/`suggestUI` control path). On = richer/newer request-UI semantics; off = basic. Name is from the binary; exact wire delta not separately evidenced.
[I] `VehicleConfig.enhancedRequestCarUI : Swift.Bool`; related `/command` verbs `requestUI`/`suggestUI` (carplay/03 §9).

#### vocoderInfo
Advertise voice-codec (vocoder) capability for phone calls.
On = the accessory publishes `vocoderInfo` so telephony/voice audio can negotiate a vocoder + sample rate. Off = omit it. Relevant for hands-free call and voice paths.
[E] `VehicleConfig.vocoderInfo : Swift.Bool`; SETUP keys `vocoderInfo`/`vocoderSampleRate`, `updateVocoderInfo` (carplay/03 §7, §9).

#### productPlanUID
Apple product-plan / MFi identifier for this accessory.
Opaque identifier tying the config to a provisioned product plan. Leave as issued; it is identity/entitlement metadata, not a feature toggle.
[I] `VehicleConfig.productPlanUID : Swift.String` (name only; no wire mapping observed).

#### removeWidgets
Hide CarPlay dashboard/home widgets: on = remove them.
On = strip widget content from the CarPlay UI (useful on minimal or safety-restricted displays). Off = show the normal widget set.
[I] `VehicleConfig.removeWidgets : Swift.Bool` (name only; related to the limitedUI surface, carplay/03 §3).

#### removeLiveActivities
Hide Live Activities in CarPlay: on = remove them.
On = suppress Live Activity content in the CarPlay UI. Off = allow Live Activities to appear. A UI-reduction knob, similar to removeWidgets.
[I] `VehicleConfig.removeLiveActivities : Swift.Bool` (name only).

#### nightMode
Report day/night state to CarPlay: on = night appearance.
Would drive CarPlay's light/dark UI if wired. The `VehicleConfig.nightMode` field is **not** an `/info` key and is **not** parsed by `vehicle_config.rs`; toggling it in the config has no effect on the wire. Live night-mode control is a separate runtime appearance command (`setNightMode`, sent by `events.rs::send_set_night_mode`), independent of this config field.
- **Not emitted since 2026-09-02:** the key was dropped from the app's emitted YAML
  (`vehicle_config.rs`'s `EMITTED_BUT_UNREAD` comment: "driven at runtime by /command setNightMode
  instead"); the pushed document carries no `nightMode`.
- **Derived since 2026-09-04 (Settings reorganisation):** the UserDefaults key `vc.nightMode` survives;
  `save()` writes it as `vc.theme == "dark"`, DERIVED from the neutral profile's theme (`auto` /
  `light` / `dark`), so an app downgrade reads something sane.
- **Live consumers:** the runtime `setNightMode` command (CarPlay, Controls window) and Android
  Auto's `night_mode` sensor.
[E] `VehicleConfig.nightMode : Swift.Bool` (Swift/YAML field only — no `/info` key, no parser; grep of `info.rs`/`vehicle_config.rs` confirms); SettingsWindow.swift's own comment: "Not yet implemented on the box"; separately, `events.rs::send_set_night_mode` sends the live `{type:"setNightMode", params:{nightMode:<bool>}}` command (`AirPlayReceiverSession.c:5278-5282`) — an appearance command, not this config field (carplay/03 §9).

---

### 3. Display panel & resolution (DisplayPanelConfig)

From `DisplayPanelConfig.init(displayPanelID:pixelDimensions:physicalDimensions:initialVideoStreams:displayProperties:usesDisplayPluginDictionary:extendedModePartialPixelDimensions:)` [E].

#### displayPanelID
Identifies which physical screen this panel is.
`DisplayPanel.Main` = the primary center screen; `Alt1`/`Alt2` = additional panels (e.g. an instrument cluster). Each panel maps to one `displays[]` entry in `/info`.
[E] `displayPanelID: DisplayPanel.Main` in templates; enum `DisplayPanelID`; carplay/03 §4.

#### pixelDimensions (main resolution)
Coded pixel resolution of the main display: width × height.
The exact pixel grid CarPlay renders and streams for this panel (e.g. 1920×1080, 800×480). This is the primary resolution lever — it sets `displays[].widthPixels/heightPixels` and the touch coordinate space. Changing it requires a fresh session.
[E] `pixelDimensions:{width,height}` in every template; `ConfigSize`; `/info` `widthPixels/heightPixels` (carplay/03 §4, Class A).
**App envelope (host `PanelRule`, since 2026-09-07):** orientation-agnostic — each side 480–3840 px, and the product floor by the panel's own aspect (800×480 landscape / 480×800 portrait, the same `ViewArea2Rule` floor a view area gets). Portrait is a first-class case (Apple's own `Portrait.yaml` template is 900×1200); 3840×2160 is device-proven on the wire and the 3840 ceiling tracks no measured iOS limit. Any clamp the app applies is reported (`VehicleConfigModel.clampNotes`, the Settings panel field, and the control socket's `set`/`save`/`get viewarea` replies). Before 2026-09-07 the app clamped per axis (W 800–3840, H 480–2160) and silently rewrote a 2160×3840 panel to 2160×2160, so five cases of the wired portrait view-area sweep measured nothing.

**Android client, 2026-09-18 (client-side change, box unchanged):**
- `PanelRule`/`ViewAreaRule` (`host/CarlinkAndroid/app/src/main/kotlin/com/carlink/ocbm/VehicleConfigYaml.kt`)
  port the macOS rules above — same floor-by-own-aspect, no per-axis clamp, same legality checks
  refusing an illegal panel or safe area before it reaches the wire.
- `pixelDimensions` carries the **content area**, not the physical panel — see `safeArea` below for the
  three-rectangle distinction and measured numbers. Wire shape and schema are unchanged; only the
  client's choice of value changed.
- Verified to ACCEPT a real 800×1280 portrait panel (floors to 480×800 by its own aspect, no clamp);
  iOS rendered a 4-column portrait CarPlay home on it.
- The client **detects** the panel at launch (size, density, refresh rate snapped to 30/60) instead of
  reading a stored setting, and re-detects on any configuration change, including a system-bar/inset
  change with an unchanged physical panel — a bar toggling on its own is reflected without a panel
  resize.

#### alt resolution (alt panel pixelDimensions)
Pixel resolution of a secondary panel (e.g. cluster).
Same meaning as the main resolution but for an `altDisplayPanels[]`/`altVideoStreams[]` entry — typically a smaller instrument-cluster screen (e.g. 640×480). Only present on multi-display configs; omit for single-screen head units.
[E] `altDisplayPanels[].pixelDimensions` in Standard/Widescreen Instrument Cluster & Navigation templates.

#### physicalDimensions
Physical size of the display in millimeters (optional).
Real-world width/height in mm, used so iOS knows the pixel density / physical scale. `0/0` or unset = unknown, and CarPlay falls back to defaults. Cosmetic-scale hint, not a resolution.
[E] `DisplayPanelConfig.physicalDimensions: ConfigSize?`; `/info` `widthPhysical/heightPhysical` (carplay/03 §4).

Box (`vehicle_config.rs` `parse_physical_dimensions`, `info.rs`):

| Pushed key | `/info` |
|---|---|
| `displayPanelsConfig.mainDisplayPanel.physicalDimensions: {width, height}` | type-110 `displays[]` `widthPhysical` / `heightPhysical` |
| `displayPanelsConfig.altDisplayPanels[0].physicalDimensions: {width, height}` | type-111 `displays[]` `widthPhysical` / `heightPhysical` |

- Integers in mm; both sides required, each `1..=2000`.
- Absent → `0/0` (unknown); `/info` bytes identical to a config without the key.
- Refused (one side missing, zero, negative, > 2000, non-integer, not a mapping) → `0/0` kept, one
  `[vehicle_config] *** <panel> physicalDimensions REFUSED — <reason>; keeping 0/0 (unknown) ***` log line; the
  rest of the document still applies.
- Device results: `06_AV_PIPELINE.md` §2 `/info` display extras device table.

**Android client — `dpi`/`diagonalInches` detected, NOT emitted.** The Android client's
`DisplayProfile` (`host/CarlinkAndroid/app/src/main/kotlin/com/carlink/util/WindowMetricsCompat.kt`)
reads and logs both at launch; `VehicleConfigYaml`/`VehicleConfigSpec` does not put them on the wire.
The CarPlay slot for a physical size is `physicalDimensions` (mm) above; `diagonalInches` is "not sent
to either phone" per the macOS host's field help, and `dpi` is an Android Auto field, not a CarPlay one.

#### displayProperties
Special roles for this panel.
Member `showsInstruments` marks the panel as an instrument-cluster display (gauge/nav cluster) rather than a normal touch screen. Empty = a standard display.
[E] `displayProperties: [showsInstruments]` in cluster templates; enum `DisplayPanelProperty`.

#### initialVideoStreams
Which video stream(s) start on this panel.
Binds a panel to the video stream(s) shown on it at connect time (e.g. Main panel ← VideoStream.Main). Usually left implicit; used for multi-stream/cluster wiring.
[E] `DisplayPanelConfig.initialVideoStreams: [VideoStreamID]?`.

#### extendedModePartialPixelDimensions
Reduced resolution used in "extended"/partial-screen mode.
[I] Alternate pixel size for when CarPlay shares the screen (partial/extended layout) instead of owning it fully — mirrors LunaConfig's partial-screen preset. Off/unset = no partial mode.
[I] `DisplayPanelConfig.extendedModePartialPixelDimensions: ConfigSize?`; cf. Luna `Partial Screen`/`extendedMode` (Standard Video Playback template).

---

### 4. Video stream (VideoStreamConfig)

From `VideoStreamConfig.init(videoStreamID:viewAreas:framesPerSecond:physicalDimensions:)` [E]; per-stream `hidConfig` and `primaryInput` live alongside it (getters `HIDConfig` / `PrimaryInput`) [E].

#### videoStreamID
Identifies which video stream this is.
`VideoStream.Main` = the primary UI stream; `VideoStream.Alt1` = a secondary stream (e.g. cluster map). Each becomes an AirPlay screen stream.
[E] `videoStreamID: VideoStream.Main` in templates; enum `VideoStreamID`.

#### maxFPS (framesPerSecond)
Maximum frame rate CarPlay streams to this display.
Caps the video refresh rate (Apple uses 60). Higher = smoother animation but more decode/bandwidth; lower can ease a constrained pipeline. Advertised as `displays[].maxFPS`; part of the reconnect-only (Class A) set.
[E] `VideoStreamConfig.framesPerSecond: FramesPerSecond?`; `/info` key `maxFPS` (CarPlaySDK string; carplay/03 §4).

#### primaryInput
The main input device the driver uses on this screen.
`Touchpad` = a remote touchpad drives focus/selection; `Knobs` = a rotary controller does. Tells CarPlay which control model to optimize the UI for (focus ring vs. direct touch). Maps to `displays[].primaryInputDevice`.
[E] `primaryInput: Touchpad`/`Knobs` in templates; `PrimaryInput.init(airPlayValue:)`/`(rawValue:)`; carplay/03 §4.

---

### 5. View areas (ViewAreaConfig)

From `ViewAreaConfig.init(viewArea:safeArea:safeAreaDisabled:statusBarEdge:transitionControl:focusTransfer:drawUIOutsideSafeArea:)` [E]. A stream can list multiple view areas (e.g. full vs. split layouts).

#### viewArea
The rectangle of the screen CarPlay may draw into.
`originX/originY/width/height` (pixels) defining the drawable region for this layout. Full-screen configs set it to the whole panel; split/partial layouts use a sub-rect. Multiple entries = selectable layouts.
[E] `viewArea:{originX,originY,width,height}` in every template; `ConfigRect`; `/info` `viewAreas[]` (carplay/03 §4).

#### safeArea
Inner rectangle guaranteed free of obstructions.
The region inside the view area where important UI won't be clipped by bezels/rounded corners. iOS keeps controls within it. Usually equals the view area unless the display has cutouts.
[E] `safeArea:{…}` in templates; `/info` `safeArea{originXPixels…}` (carplay/03 §4).

**Android client, 2026-09-18 — what `pixelDimensions`/`viewArea` are measured from: the CONTENT
AREA, not the physical panel (client capability, box/wire unchanged).** Three rectangles exist and
`DisplayProfile`/`PanelGeometry` (`host/CarlinkAndroid/app/src/main/kotlin/com/carlink/util/
WindowMetricsCompat.kt`) never conflate them:
- the **physical panel** (`maximumWindowMetrics`);
- the **app window** (`currentWindowMetrics` — equal to the panel only when the app is fullscreen);
- the **content area** — the window minus the stable insets of whichever system bars the user's
  `DisplayModePreference` leaves visible.

The content area is:
- what is pushed as `pixelDimensions`/`viewArea` on `CT_SUBSCRIBE` (`VehicleConfigYaml.videoStreams`
  renders `s.width`/`s.height` directly into both);
- what the video decoder is sized to;
- what `INPUT_TOUCH`'s 0..65535 normalisation is computed against.

Pushing the physical panel while system bars are visible would mis-scale the video into a smaller
drawn region and offset every touch by the bar height. Safe-area/cutout geometry is also computed
relative to the content area, not the panel.

| Panel (live box) | Content area |
|---|---|
| 2400×960 fullscreen | 2400×960 |
| 2400×960, system bars visible | **2400×788** |
| 800×1280 portrait, bars visible | 800×1150 |

The panel is detected once at launch and re-detected on any configuration change, including a
bar/inset change with the physical panel unchanged; each re-detection that changes the pushed size
rebuilds the session (a fresh `CT_SUBSCRIBE`, same as a real panel resize). Previously the app
computed `viewAreaData`/`safeAreaData` but never put them on the wire. Audio-side counterpart (client
catching up to a box that already supported the feature): `../carplay/06_AV_PIPELINE.md` §6.

#### safeAreaDisabled
Ignore the safe area for this view: on = draw edge-to-edge.
On = tell CarPlay there is no inset region and it may use the whole view area. Off = honor the declared safe area. Use only on truly rectangular, obstruction-free screens.
[E] `ViewAreaConfig.safeAreaDisabled: Swift.Bool?`.

#### drawUIOutsideSafeArea
Allow UI to extend past the safe area: on = permit overflow.
On = CarPlay may render some UI into the region between the safe area and the view-area edge (background/immersive content). Off = keep all UI inside the safe area.
[E] `ViewAreaConfig.drawUIOutsideSafeArea: Swift.Bool?`; `/info` `safeArea.drawUIOutsideSafeArea` (carplay/03 §4).

**Android client, 2026-09-25 — set automatically from the display cutout.** `PanelGeometry.drawUiOutsideSafeArea`
is `true` whenever the detected safe area is a real inset (cutout / waterfall / rounded corner) and
`false` for a full-panel safe area, so a clean panel's document is byte-identical. Measured on the
chevy12 AVD (2914x1134, GM CHEVROLET_12 cutout, pushed safe `2628x966@0,168`): with the flag off iOS
painted the top/right inset bands 100 % black; with it on the wallpaper fills them and the interactive
UI (near-white pixel extent `x 28..2372, y 218..1110`) stays inside the safe rectangle. See
`host/CarlinkAndroid/docs/architecture.md` "Display geometry" and "Pushed configuration". Box unchanged: the
`vehicle_config.rs` → `info.rs` path this rides is the one the macOS host already exercised.

#### statusBarEdge
Which screen edge the CarPlay status bar hugs.
Per-view-area status-bar placement: `StatusBarEdge` Auto / Bottom / Driver (ordinals in `06_AV_PIPELINE.md` "Static multiple view areas per stream").
[E] `ViewAreaConfig.statusBarEdge: StatusBarEdge?`; `/info` `viewAreaStatusBarEdge` (carplay/03 §4).

Box (`vehicle_config.rs` `parse_status_bar_edge`, `info.rs` `view_areas`):
- Key `videoStreamsConfig.mainVideoStream.viewAreas[n].statusBarEdge` (optional): `auto` | `bottom` |
  `driver`, case-insensitive → `viewAreaStatusBarEdge` `0` / `1` / `2` on the type-110 display's
  view area 0, and view area 1 when a second main area is declared.
- Never emitted on the type-111 alt display; the alt stream's `viewAreas[].statusBarEdge` is not read.
- Absent → `0`; `/info` bytes identical to a config without the key.
- Refused (unknown string, non-string) → `0` kept, one
  `[vehicle_config] *** mainVideoStream.viewAreas[n] statusBarEdge <value> REFUSED — expected auto|bottom|driver; keeping 0 (auto) ***`
  log line; the rest of the document still applies.
- Device results: `06_AV_PIPELINE.md` §2 `/info` display extras device table.

#### transitionControl
Let the accessory animate view-area transitions: on = enabled.
[I] On = the head unit participates in animating changes between view areas (e.g. resize/split transitions) rather than a hard cut. Off = no transition handling.
[I] `ViewAreaConfig.transitionControl: Swift.Bool?`; `/info` `viewAreaTransitionControl` (carplay/03 §4).

#### focusTransfer (view area)
Allow keyboard/knob focus to move into/out of this view area.
[I] On = focus can hand off between this area and adjacent UI (multi-region focus). Off = focus stays put. Per-view-area cousin of the accessory-wide focusTransfer feature.
[I] `ViewAreaConfig.focusTransfer: Swift.Bool?`; cf. `enablesFocusTransfer` (carplay/03 §3).

---

### 6. HID / input capabilities (hidConfig)

From `HIDConfig.init(knobSupport:knobSupportsHomeAndBackButton:knobSupportsNudge:knobSupportsDPadNudgeFudge:knobFocusTransferLeft:Right:Up:Down:lockPTFocus:touchScreenMode:touchScreenSupportsCancel:touchScreenSupportsMultiTouch:steeringWheelSupport:telephonyButtonsSupport:mediaButtonsSupport:touchpadSupport:touchpadWidth:touchpadHeight:touchpadButtonsSupport:dPadSupport:notificationButton:)` [E]. In Apple's schema each `true` publishes the matching descriptor. **On this box, four keys change an emitted descriptor:**
- ADD a device: `dPadSupport` (uid 3), `knobSupport` (uid 4), `telephonyButtonsSupport` (uid 5).
- SWAP one: `touchScreenSupportsMultiTouch` replaces the uid-1 single-contact descriptor with Apple's
  **133-byte** two-`Finger` multi-touch descriptor (`info.rs` `touchscreen_multi_descriptor`, armed per
  connection by `events::set_multi_touch_advertised(vc.multi_touch_support())`).

Not key-driven on this box:
- The touchscreen (uid 1) and media buttons (uid 2) are emitted UNCONDITIONALLY regardless of
  `touchScreenMode`/`mediaButtonsSupport`.
- `touchpadSupport`/`steeringWheelSupport` publish NO device and are parsed but read by nothing: the
  `displays[].features` word is a compiled constant, `if levers::dpad() { 0x1A } else { 0x0A }`
  (`info.rs`, `build_info_with_view_area_2`; Apple's schema would derive 0x10/0x20 from those two
  fields, carplay/03 §8).

#### knobSupport
Head unit has a rotary control knob: on = expose a knob HID.
On = advertise a rotary knob (turn = scroll/rotate, press = select) so CarPlay drives a focus-based UI. Off = no knob. Prerequisite for the knob sub-options below.
[E] `HIDConfig.knobSupport`; `HIDKnobCreateDescriptor` (carplay/03 §8).

#### knobSupportsHomeAndBackButton
Knob assembly has Home and Back buttons: on = expose them.
On = the knob reports dedicated Home and Back presses. Off = those buttons aren't advertised. Requires knobSupport.
[E] `HIDConfig.knobSupportsHomeAndBackButton`; templates set it with `knobSupport`.

#### knobSupportsNudge
Knob can nudge (tilt) in directions: on = enable nudge.
On = the knob reports directional nudges/tilts (left/right/up/down) in addition to rotation, used for grid navigation. Off = rotation + press only.
[E] `HIDConfig.knobSupportsNudge`; set alongside knob in templates.

#### knobSupportsDPadNudgeFudge
Treat knob nudges as D-pad steps (tolerance/"fudge"): on = enable.
[I] On = enables a compatibility mapping that interprets imprecise knob nudges as clean D-pad directions. Off = raw nudge handling. Fine-tuning flag for knob feel.
[I] `HIDConfig.knobSupportsDPadNudgeFudge` (name only).

#### knobFocusTransferLeft / Right / Up / Down
Knob can push UI focus off-screen in that direction: on = enable per side.
Each toggle lets a knob nudge at the edge hand focus to an adjacent surface/display in that direction (left/right/up/down). Off = focus stops at the edge. Used for multi-zone cockpits.
[E] `HIDConfig.knobFocusTransfer{Left,Right,Up,Down}`; strings `_knobFocusTransfer*`; cf. focusTransfer (carplay/03 §3).

#### lockPTFocus
Lock passenger/pass-through focus: on = prevent focus leaving.
[I] On = pin focus so it can't transfer away (e.g. lock to the driver zone). Off = normal focus transfer. Counterpart to the knobFocusTransfer flags.
[I] `HIDConfig.lockPTFocus` (name only).

#### touchScreenMode
Type of touchscreen the display exposes. Enum — see values below.
Selects whether the panel reports a high-fidelity, low-fidelity, or no touchscreen HID. Governs how precisely iOS receives touches and which touch descriptor is published.
[E] `HIDConfig.touchScreenMode: TouchScreenMode`; `TouchScreenMode.init(rawValue:)`; `touchScreenMode:` in templates.

##### touchScreenMode = "High Fidelty" [sic]
Full-precision absolute touchscreen: drags, swipes, gestures.
Publishes a high-fidelity touch HID that streams continuous absolute coordinates, so scrolling, dragging and gestures work like a phone. Maps to the HighFidelityTouch display feature (bit 0x08). Use for real capacitive screens. (Apple's literal spelling is "High Fidelty".)
[E] `touchScreenMode: High Fidelty` in most templates; enum value `highFidelity`; display features 0x0A=HighFidelityTouch|Knobs (carplay/03 §4).

##### touchScreenMode = "Low Fidelty" [sic]
Coarse touchscreen: taps/discrete points only, no smooth gestures.
Publishes a low-fidelity touch HID — good for resistive or imprecise panels. iOS gets tap/selection points rather than fluid drag streams, so it adapts the UI to discrete input.
[E] enum value `lowFidelity`; `TouchScreenMode` raw string `Low Fidelty`.

##### touchScreenMode = "Disabled"
No touchscreen at all.
No touch HID is published; the driver must use the knob/touchpad/D-pad instead. Used by knob-only head units (e.g. the "Standard Knob Only" template).
[E] `touchScreenMode: Disabled` in Standard Knob Only template; enum value `disabled`.

#### touchScreenSupportsCancel
Touchscreen can report a canceled touch: on = enable.
On = the touch HID includes a cancel flag so an interrupted/palm-rejected touch is reported as canceled rather than a false tap. Off = no cancel signal. Uses the "WithCancel" descriptor variant.
[E] `HIDConfig.touchScreenSupportsCancel`; `HIDTouchScreen…WithCancel…CreateDescriptor` (carplay/03 §8).

#### touchScreenSupportsMultiTouch
Touchscreen supports multi-finger input: on = enable.
On = publish a multi-touch descriptor (12-byte, two-contact reports) so pinch/two-finger gestures work. Off = single-touch only. Requires a real multitouch panel.
[E] `HIDConfig.touchScreenSupportsMultiTouch`; multi-touch 12B report (carplay/03 §8).

#### steeringWheelSupport
Steering-wheel control buttons: on = expose a steering-wheel HID.
On = advertise wheel-mounted buttons (e.g. next/prev, voice, phone) so the driver can control CarPlay from the wheel. Off = none.
[E] `HIDConfig.steeringWheelSupport`; `HIDSteeringWheelCreateDescriptor` (carplay/03 §8).

#### telephonyButtonsSupport
Physical call buttons (accept/end): on = expose them.
On = advertise dedicated telephony buttons so answering/ending calls from hardware works. Off = no hardware call keys. Enabled in nearly every template.
[E] `HIDConfig.telephonyButtonsSupport`; `HIDTelephonyCreateDescriptor` (carplay/03 §8).

#### mediaButtonsSupport
Physical media buttons (play/pause, skip): on = expose them.
On = advertise transport/media keys so hardware buttons control playback. Off = none. Standard on almost all head units.
[E] `HIDConfig.mediaButtonsSupport`; `HIDMediaButtonsCreateDescriptor` (carplay/03 §8).

#### touchpadSupport
Head unit has a touchpad: on = expose a touchpad HID.
On = advertise an absolute touchpad (finger position drives a focus cursor), common on knob/touchpad cars. Off = no touchpad. Often paired with `primaryInput: Touchpad`.
[E] `HIDConfig.touchpadSupport`; `HIDTouchpad…CreateDescriptor` (carplay/03 §8).

#### touchpadWidth
Physical touchpad width (used to scale touchpad coordinates).
Sets the touchpad's logical/physical width so absolute finger positions map correctly. Only meaningful when touchpadSupport is on. Unset = descriptor default.
[E] `HIDConfig.touchpadWidth: Swift.Int?`; touchpad abs coords in µm (carplay/03 §8).

#### touchpadHeight
Physical touchpad height (used to scale touchpad coordinates).
Companion to touchpadWidth — the touchpad's height for correct coordinate scaling. Only used when touchpadSupport is on.
[E] `HIDConfig.touchpadHeight: Swift.Int?`.

#### touchpadButtonsSupport
Touchpad has clickable buttons: on = expose them.
On = the touchpad reports press/click buttons in addition to finger position. Off = position only. Requires touchpadSupport.
[E] `HIDConfig.touchpadButtonsSupport`; `HIDTouchpadButtonsCreateDescriptor` (carplay/03 §8).

#### dPadSupport
Directional pad: on = expose a D-pad HID.
On = advertise a 4/8-way directional pad for grid navigation. Off = none. Present on most touchpad-equipped templates; absent on knob-only.
[E] `HIDConfig.dPadSupport`; `HIDDPadCreateDescriptor`; 2B dpad report (carplay/03 §8).

#### notificationButton
Dedicated notifications button: on = expose it.
[I] On = advertise a hardware button that opens/toggles CarPlay notifications. Off = none.
[I] `HIDConfig.notificationButton` (name only).

---

### 7. Accessory feature toggles (accessoryConfig)

From `AccessoryConfig.init(enablesUIContext:lastOnDisplayURLs:nowOnDisplayURLs:enablesEnhancedSiri:enablesCornerMasks:enablesFocusTransfer:enablesHEVC:enablesMainBufferedAudio:enablesVideoPlayback:enablesVehicleDataProtocol:enablesFileTransfer:enablesLogTransfer:enablesUISync:enablesDCX:enablesUIAppearance:enablesMapAppearance:approvedClusterURLs:sessionManagement:legacyDisplayInfo:clusterAccessoryContent:initialIconAppearance:initialIconStyle:)` [E]. Most `enables*` map to an AirPlay feature that is advertised in `/info` and must survive the SETUP feature-intersection gate (carplay/03 §3).

#### enablesUIContext
Report what CarPlay app is on-screen: on = enable UI context.
On = the accessory publishes/updates the "UI context" (which app/screen is showing, via last/now-on-display URLs), letting the car react to CarPlay state. Off = no context reporting.
[E] `enablesUIContext`; `_enablesUIContext`; log `AirPlay supportsUIContext`; feature `uiContext` (SDK); carplay/03 §3.

#### lastOnDisplayURLs
Seed URLs describing what was previously on screen.
The initial "last on display" UI-context values sent with `uiContext` (e.g. app URLs). Only meaningful when enablesUIContext is on; usually left empty and updated at runtime.
[E] `AccessoryConfig.lastOnDisplayURLs: [Swift.String]?`; `/info` `uiContextLastOnDisplayURLs` (SDK string).

#### nowOnDisplayURLs
Seed URLs describing what is currently on screen.
The initial "now on display" UI-context values for `uiContext`. Paired with enablesUIContext; typically empty at config time and updated live as apps change.
[E] `AccessoryConfig.nowOnDisplayURLs: [Swift.String]?`; `/info` `uiContextNowOnDisplayURLs` (SDK string).

#### enablesEnhancedSiri
The Mac app emits `enablesEnhancedSiri` in vehicle configuration. The
receiver does not use this setting to enable production Enhanced Siri.

The CarPlay Simulator emits `enhancedSiriInfo: {}` in `/info`. The SDK
also checks the `enhancedSiri` feature in the iPhone's SETUP offer.
Enhanced Siri configuration then arrives in plist `SET_PARAMETER` and
the associated audio paths use AuxIn (107) and AuxOut (106). Standard
button Siri uses the existing MainAudio microphone path.

The C2Air AuxIn experiment was rolled back after the iPhone opened no
type-107 input stream. Standard MainAudio remains the verified microphone
path.
See [Siri control and buffering](05_METADATA_AND_CONTROLS.md#6b-info-capability--enhancedsiri-gates-the-mic-not-the-button-e).

#### enablesCornerMasks
Non-rectangular screen corner masks: on = advertise support.
On = tell CarPlay the display can be masked at the corners (rounded/cut edges) via `cornerMasks`; the car then streams per-corner opaque bitmaps at runtime. Off = assume a plain rectangle. This is the CarPlay "cutout" mechanism (no notch/radius keys).
[E] `enablesCornerMasks`; log `AirPlay supportsCornerMasks`; feature `cornerMasks` (SDK); carplay/03 §4.

#### enablesFocusTransfer
Hand UI focus between CarPlay and native car UI: on = enable.
On = advertise `focusTransfer` so focus can move between CarPlay and the head unit's own UI (e.g. split screens / multiple displays). Off = CarPlay keeps focus to itself.
[E] `enablesFocusTransfer`; log `AirPlay supportsFocusTransfer`; feature `focusTransfer` (SDK); carplay/03 §3.

#### enablesHEVC
Accept H.265/HEVC video: on = advertise HEVC.
On = the accessory publishes a non-null `hevcInfo`, allowing iOS to stream more efficient HEVC (`hvc1`) instead of only H.264. Off = H.264 only. Requires the head unit to decode/forward HEVC; `hevc` is separate from `h.264Level5.1`.
[E] `enablesHEVC`; `AccessoryConfig.enablesHEVC(supports:)->Bool`; feature `hevc`/`hevcInfo` (SDK); carplay/03 §5.

#### enablesMainBufferedAudio
Buffered (media/music) audio stream: on = enable.
On = advertise `mainBufferedInfo` so iOS uses the buffered TCP audio path for music/media. Off = no buffered path. Enabled in every template. **It is not a quality change.** The codec is unchanged (same `audioFormat` bitmask; there is no higher-fidelity entry to select). What improves is delivery integrity — the head unit holds up to a **2-minute** buffer fed faster than real time, so playback survives an intermittent link loss. Apple frames it as responsiveness + dropout survival, never quality: `wwdc2023-10150.txt:136-142` (see `docs/ops/03_REFERENCE_INDEX.md` §E). Full evidence incl. the receiver-side Simulator symbols: `docs/carplay/06_AV_PIPELINE.md`.
[E] `enablesMainBufferedAudio`; log `AirPlay supportsMainBufferedAudio`; feature `mainBuffered`/`mainBufferedInfo`; carplay/03 §7.

#### enablesVideoPlayback
Full-screen video app playback: on = allow video content.
On = the accessory advertises `allowVideoPlayback`/`videoPlayback`, letting iOS stream arbitrary fullscreen video (e.g. media/streaming apps, using the Luna preset sizes) — not just the CarPlay UI. Off = UI/nav rendering only, no free-form video surface. Set in the "Standard Video Playback" template.
[E] `enablesVideoPlayback`; strings `allowVideoPlayback`,`videoPlayback`; `enablesVideoPlayback: true` in Standard Video Playback template + LunaConfig presets.

#### enablesVehicleDataProtocol
Vehicle Data Protocol (nav telemetry / route data): on = enable.
On = advertise `vehicleStateProtocol`, opening the two-channel VehicleDataProtocol used for navigation/route status and vehicle-state exchange (VDC accessory). Off = no vehicle-data channel. Needed for turn-by-turn cluster/nav integration.
[E] `enablesVehicleDataProtocol`; feature `vehicleStateProtocol`/`vehicleStateProtocolInfo` (SDK); carplay/03 §3,§6.
Box: this key is not parsed. The advertisement is app-pushed through `info_extensions`, `setup_features` and `data_streams` (§What's applied vs parse-only; capability status row 4).

#### enablesFileTransfer
Update/asset data channel: on = advertise the `fileTransfer` SETUP feature.
[E] `fileTransfer` is a SETUP feature token paired with the sender-side `enableCarPlayUpdateDataChannel`, and it maps to the RCS client type `CarPlayUpdateData`; the iOS sender requires `fileTransferInfo` in `/info`. Device-observed: the phone sends the theme asset package over this channel; `fileTransferInfo: {}` is accepted; its expected keys are unknown (05_METADATA_AND_CONTROLS.md §1.9). Not present in CarPlaySDK, the Simulator or R14G17 (checked 2026-10-28).
Box: this key is not parsed. The advertisement is app-pushed (macOS app option "Ultra probe: fileTransfer receive", control key `ultraprobe.filetransfer`; §What's applied vs parse-only).
[E] iOS 27 extract `reference/ios27_extract/mined/AirPlaySender.strings.txt`: strings `fileTransfer`, `enableCarPlayUpdateDataChannel`, `CarPlayUpdateData`, and the `/info` key-required check for `fileTransferInfo`. [I] `AccessoryConfig.enablesFileTransfer(supports:)->Bool` (name only, Simulator). Dossier row 8.

#### enablesLogTransfer
Diagnostic log transfer: on = allow log pull.
On = advertise `logTransfer`/`logTransferInfo` so iOS can request diagnostic log archives from the accessory (`handleLogArchiveRequest`). Off = no log upload. For diagnostics only.
[E] `enablesLogTransfer`; log `AirPlay supportsLogTransfer`; feature `logTransfer`/`logTransferInfo` (SDK); carplay/03 §3,§9.

#### enablesUISync
Cluster Control Channel: on = advertise the `uiSync` SETUP feature.
[E] `uiSync` is a SETUP feature token paired with the sender-side `enableCarPlayClusterControlChannel`, and it maps to the RCS client type `CarPlayClusterControl`; the iOS sender requires `uiSyncInfo` in `/info`. [I] On = the accessory offers the cluster control data channel. Not present in CarPlaySDK, the Simulator or R14G17 (checked 2026-10-28).
[D] Device (C2Air overlay `20261209T0855Z` (`6d6b790`), macOS app build 24, iPhone19,2 iOS 27.3, wireless; ../ops/04_OPEN_ITEMS.md CarPlay Ultra run U1): the phone proposes `uiSync` only with `theme_assets` in `0x4301` (run I4 without it: not proposed). With `uiSync` negotiated and `uiSyncInfo` served: airplayd `clusterControlChannel = 1`, `RCS ref creation start for: CarPlayClusterControl`; CarKit `Successfully opened remote control session for channel 07D9F906`; DashBoard `Set up UISync session … on display: Cluster_Display`. CarPlayClusterControl RCS client type = `07D9F906-8D64-4B54-A808-A20BCA2C51C2` (macOS app `get session` `dataStreams.open`); phone sent 1 message, 173 B; content not decoded. Without `uiSync` negotiated and `ultraEnabled=YES`, airplayd logs `carEndpoint_CreateRemoteControlSession:10968: false condition` for each CarKit attempt on channel `07D9F906` (about 1 per second).
[E] iOS 27 extract `reference/ios27_extract/mined/AirPlaySender.strings.txt`: strings `uiSync`, `enableCarPlayClusterControlChannel`, `CarPlayClusterControl`, and the `/info` key-required check for `uiSyncInfo`. [I] `enablesUISync` / `_enablesUISync` (name only, Simulator). Dossier row 9.

#### enablesDCX
Spatial audio (DCX): on = advertise spatial-audio support.
[E] The sender side carries `SupportsDCXForSpatialAudio` and the key `DCXEnabled`, listed beside `audioFormats` in CarKit; the receiver audio strings list APAC spatial formats up to 9.1.6. [I] On = the accessory declares it can take multichannel spatial audio; the exact `/info` placement of `DCXEnabled` is only weakly shown (a sender description property), and the box has no APAC decode/output path. Not present in CarPlaySDK, the Simulator or R14G17 (checked 2026-10-28), so no box-side wire behaviour is established.
[E] iOS 27 extract `reference/ios27_extract/mined/`: `AirPlaySender.strings.txt` (`DCXEnabled`, `SupportsDCXForSpatialAudio`), `AirPlayReceiver.strings.txt` (APAC spatial format list), `CarKit.strings.txt` (`DCXEnabled` beside `audioFormats`). [I] `AccessoryConfig.enablesDCX: Swift.Bool?` (name only, Simulator). Dossier row 10.

#### enablesUIAppearance
Let the car theme CarPlay's UI appearance: on = enable.
On = advertise UI-appearance control so the head unit can drive CarPlay's look (e.g. light/dark/accent via `uiAppearanceUpdate`). Off = CarPlay uses defaults. Enabled in every template.
[E] `enablesUIAppearance`; `enablesUIAppearance: true` in all templates; `/command uiAppearanceUpdate` (carplay/03 §9).

#### enablesMapAppearance
Let the car theme the CarPlay map: on = enable.
On = advertise map-appearance control so the head unit can influence Maps styling/zoom (`mapAppearanceUpdate`, `changeMapZoomLevel`), and it is required for the alt/cluster map stream. Off = default map styling.
[E] `enablesMapAppearance`; set in all templates incl. cluster/nav; `/command mapAppearanceUpdate` (carplay/03 §6,§9).

#### approvedClusterURLs
Allow-list of cluster "suggest UI" URLs.
Set of URLs the accessory will accept for the instrument-cluster suggest-UI flow (e.g. `maps:/car/instrumentcluster/map`). Restricts what content can be pushed to the cluster. Empty = none approved.
[E] `AccessoryConfig.approvedClusterURLs: Set<ClusterSuggestUIURL>?`; strings `approvedClusterURLs`,`ClusterSuggestUIURL`; carplay/03 §6.

#### sessionManagement
Advertise session-management capability: on = enable.
On = publish `sessionManagementInfo` so start/stop/keep-alive session control is negotiated. Off = omit. Part of the SETUP-gated feature set.
[E] `sessionManagement`; log `AirPlay supportsSessionManagement`; feature `sessionManagement`/`sessionManagementInfo` (SDK); carplay/03 §3.

#### legacyDisplayInfo
Emit the older display-info format: on = legacy mode.
[I] On = advertise displays using the legacy `/info` layout for backward compatibility with older iOS; off = modern format. Compatibility shim; leave off unless targeting old clients.
[I] `AccessoryConfig.legacyDisplayInfo: Swift.Bool?`; string `legacyDisplayInfo`.

#### clusterAccessoryContent
Content identifier/payload for the instrument cluster.
[I] A string naming the accessory-provided content shown in the cluster (paired with approvedClusterURLs / cluster map stream). Empty = none. Content plumbing for cluster displays.
[I] `AccessoryConfig.clusterAccessoryContent: Swift.String?`; strings `clusterAccessoryContent`, `clearContents`; carplay/03 §6.

#### initialIconAppearance
Initial appearance mode of the CarPlay app icon.
[I] Integer selecting the icon's starting appearance variant shown to the driver at connect. Cosmetic; leave at default unless the head unit ships specific icon art.
[I] `AccessoryConfig.initialIconAppearance: Swift.Int?`; strings `initialIconAppearance`; cf. OEMIconConfig (carplay/03 §3).

#### initialIconStyle
Initial style of the CarPlay app icon.
[I] Integer choosing the icon's starting style variant. Cosmetic companion to initialIconAppearance; default is fine for most units.
[I] `AccessoryConfig.initialIconStyle: Swift.Int?`; strings `initialIconStyle`.

---

### Notes on fidelity
- `High Fidelty` / `Low Fidelty` are Apple's own misspellings in the YAML/enum — keep them verbatim in configs.
- Fields marked **[I]** carry only a name from the compiled binary; the tooltip states a plausible meaning but
  should not be presented as authoritative. `enablesDCX`, `enablesUISync` and `enablesFileTransfer` have no strings in CarPlaySDK, the Simulator or R14G17, but ARE evidenced in the iOS 27 extract (`reference/ios27_extract/mined/`); their entries cite it.
- `enables*` toggles advertise a capability in `/info`; the phone must also keep it through the SETUP
  feature-intersection gate for it to take effect (carplay/03 §3).

---

### ADDENDUM 2026-07-12 — Safe / View Areas (curved-panel UI inset) — IMPLEMENTED

**What it is:** per video stream, CarPlay declares a **viewArea** (where content maps — kept at the
full coded frame, so video always fills the rectangular panel) and a **safeArea** (an inset rectangle
inside it where CarPlay keeps its interactive UI). Used for curved/irregular displays: the panel is a
rectangle, the safe area excludes the occluded edges. Capture-verified shape (a real head unit's 1920
cluster): `safeArea originXPixels:100, widthPixels:1720` = 100px inset each side.

**Model = absolute rectangle, not a single offset.** Wire keys `originXPixels/originYPixels/
widthPixels/heightPixels` (flat viewArea entry, `safeArea{…}` with `drawUIOutsideSafeArea` as a
sibling key at the same indent, not nested inside `safeArea`). Rule:
`safeArea ⊆ viewArea ⊆ resolution`. Coordinate origin top-left. Declared statically per display in
`/info` `displays[].viewAreas[]`; iOS honors the inset ONLY when `viewAreas` is echoed in the SETUP
`enabledFeatures` (a runtime `ViewAreaUpdate` switches the active index; not needed for the basic
behavior).

**End-to-end implementation (both main + cluster):**
- **UI** (`SettingsWindow.swift` `SafeAreaField`): per-edge insets (L/T/R/B px, 0 = flush) for Main and
  Cluster video, a live "safe box" readout (red if it collapses), and an "Allow UI outside safe area"
  toggle. Insets → absolute rect on Save.
- **YAML** (`va()`): emits `viewArea` (full frame) + `safeArea{originX/Y/width/height}` per stream,
  with `drawUIOutsideSafeArea` as a sibling key at the same indent as `safeArea:`, not nested inside it.
- **Parser** (`vehicle_config.rs`): parses `viewAreas[]` (`ViewAreaEntry`/`AreaRect`/`SafeRect`) onto
  `DeviceConfig.{main,alt}_safe_area`. A **full-frame** safeArea is treated as full-bleed (`None`) so
  non-curved configs stay byte-identical; only a real inset flips `view_areas_enabled()`.
- **`/info`** (`info.rs` `view_areas`): emits the inset safeArea per display, validated `⊆ panel`
  (fallback full-bleed). `carplayd` sets `CARPLAY_VIEWAREAS` when a real inset/toggle is present →
  `session.rs` echoes `"viewAreas"` in `enabledFeatures`.

**VALIDATED 2026-07-12 (hardware):** a 100px L/R inset on the 1920×720 main → `cfg: … viewAreas=true
safe=Some((100, 0, 1720, 720))`, RECORD reached, video `fail=0`, **0 teardowns** — iOS accepts the
inset `/info` + `viewAreas` echo cleanly. Full-bleed default = `viewAreas=false safe=None` (byte-
identical to before). Unit tests: `parses_inset_safe_area_onto_device_config`,
`full_frame_safe_area_is_not_an_inset`, `explicit_enables_view_areas_flag_wins` (+ existing), all green.

---

## Capability dossiers and roadmap

<!-- absorbed: ../carplay/04_CAPABILITIES_AND_CONFIG.md -->

**Status: RESEARCH pass for the dossiers; the status table below tracks code** (it includes built
advertise-tier pieces such as logTransfer and mainBuffered Phase A). This section inventories ten
CarPlay capabilities that the macOS host app exposes as toggles but the CCPA box mostly does not
implement, and pins each one's on-the-wire mechanism against the licensed/extracted sources. It drives
the implementation work: the wire details, message ids, `/info` keys and citations below are
transcribed verbatim from the capability dossiers. A dossier grade of "testable now" vs
"blocked-untestable" is a prediction about what the existing hardware can prove, not a result.

---

### Capability status

Ten CarPlay capabilities the macOS app exposes as toggles. Each row is the current state of the box
code, not a plan. Research detail (iOS-27 symbol evidence, disassembly chains, WWDC provenance) is in
git history (removed 2026-08-31).

**How a capability gets built, in order:** parse the app key in `AccessoryConfig`
(`vehicle_config.rs`) → emit its `/info` key (`info.rs::build_info`) → echo its token in the SETUP
response `enabledFeatures` (`session.rs`) → implement the behaviour behind it. The first three steps
are the `cornerMasks`/`altScreen` pattern; only the fourth is per-capability work.

`AccessoryConfig` parses 9 keys today: `enablesHEVC`, `enablesViewAreas`, `enablesCornerMasks`,
`enablesLogTransfer`, `enablesMainBufferedAudio`, `appDrivenSetup`, `enablesUIAppearance`,
`enablesMapAppearance`, `enablesFocusTransfer` (`vehicle_config.rs:390-450`). `softKeyboard`,
`softPhoneKeypad`, `nonMusicLists`, `musicLists` are not `AccessoryConfig` members: they belong to the
separate top-level `limitedUIConfig` (10 element keys, `:473-497`), also parsed and applied. Serde drops
every other `accessoryConfig` key on ingest; no box implementation sits behind those keys.

| # | Capability | Config key | Wire surface | Status |
|---|---|---|---|---|
| 1 | focusTransfer | `enablesFocusTransfer` (parsed) | per-viewArea `viewAreaSupportsFocusTransfer` | **Advertised**, gated by `levers::focus_transfer()`. No `"focusTransfer"` echo in `enabledFeatures`; no runtime focus give/acquire/offer handling. |
| 2 | logTransfer | `enablesLogTransfer` (parsed) | `/info logTransferInfo` + SETUP `"logTransfer"` | **Advertise tier done, device-proven 2026-08-07.** The chunk transfer itself is unimplemented; the RCS client-type allowlist would have to admit it. |
| 3 | uiContext | not parsed | `/info uiContextURLs`, `uiContextLastOnDisplayURLs`, `uiContextNowOnDisplayURLs`; `changeUIContext` command | **Unbuilt.** |
| 4 | vehicleDataProtocol (VDC route-sharing) | `enablesVehicleDataProtocol` not parsed; app-pushed `info_extensions.vehicleStateProtocolInfo`, `setup_features.if_proposed: [vehicleStateProtocol]`, `data_streams.relay: [FF4A6720-…, 3E2F3C61-…]` (macOS app setting "Ultra probe: vehicle data", default off) | `/info vehicleStateProtocolInfo` + SETUP `"vehicleStateProtocol"` + RCS DataStream client types 3/4 | **Advertise + VDP replies, opt-in, default off; macOS app only.** Box: keys `info_extensions`, `setup_features`, `data_streams` (§What's applied vs parse-only); relay ../ocbm/00_PROTOCOL.md DATASTREAM, 05_METADATA_AND_CONTROLS.md §1.2. VDP server, OPACK and write echo: macOS app (05_METADATA_AND_CONTROLS.md §1.6, ../host/00_MACOS_HOST_APP.md). Nothing pushed: `/info` and SETUP byte-identical (`info.rs` `no_extension_is_byte_identical_to_the_goldens`). Android hosts: `CH_DATASTREAM` constants only. Device: proposal 03_SDK_GROUND_TRUTH.md §3; frames and route-sharing runs 05_METADATA_AND_CONTROLS.md §1.6. |
| 4b | iAP2 VehicleStatus / EV telematics | Identify params 6/7 + param 20 (not this key) | iAP2 `0xA100`/`0xA101`/`0xA102`, `0xFFFA`/`0xFFFB` | **Declaration, relay and macOS 0xA101 / 0xFFFB feeds in code; not verified on hardware (except `location` declaration, AirPlayTunnel arm).** Param 20 / opt-in rows: §2a; accessory feeds and `CH_IAP_TX`: docs/carplay/05_METADATA_AND_CONTROLS.md §5.9. 0xA101 params 26/27 (`ChargingParameter`/`ConsumptionParameter`) not sent: blocked on their JSON schema (`model_id`) and Maps' `model_id` registry gate; evidence search: docs/ops/04_OPEN_ITEMS.md. |
| 5 | mainBufferedAudio | `enablesMainBufferedAudio` (parsed) | `/info mainBufferedInfo` (presence-only) + SETUP `"mainBuffered"` | **Phase A only** — advertise + echo, wired-device-proven. Phase B unbuilt: SETUP phase 2 omits MainBuffered/AuxIn/AuxOut, so no buffered stream can arrive. Blocked on the stream-type number and the `mainBufferedInfo` shape, neither captured. Default OFF: advertising without serving is the hazard. |
| 6 | enhancedSiri | not parsed | `/info enhancedSiriInfo: {}` (Simulator evidence) | **Unimplemented.** The C2Air AuxIn experiment was rolled back. The standard microphone path uses MainAudio. |
| 7 | videoPlayback | not parsed | feature token `"videoPlayback"`, `lunaConfig.videoPresetSizes[]` | **Unbuilt and non-code-blocked:** requires Apple to grant `com.apple.developer.carplay-video`. Proposal observed: 03_SDK_GROUND_TRUTH.md §3. |
| 8 | fileTransfer | `enablesFileTransfer` not parsed; app-pushed `info_extensions.fileTransferInfo: {}`, `setup_features.if_proposed: [fileTransfer]`, `data_streams.relay_unlisted_except` (macOS app option "Ultra probe: fileTransfer receive", default off) | `/info fileTransferInfo` + SETUP `"fileTransfer"` + RCS DataStream client type `CarPlayUpdateData` | **Theme asset receive, opt-in, default off; macOS app only; device-tested wireless** (full transfer accepted by the phone). Protocol and device results: 05_METADATA_AND_CONTROLS.md §1.9. Distinct from the iAP2 artwork path (05_METADATA_AND_CONTROLS.md §3 Album artwork). Certificate / signature not verified. |
| 9 | uiSync / Cluster Control Channel | not parsed | SETUP `"uiSync"` ↔ `enableCarPlayClusterControlChannel` | **Stream opens on device, content not handled** (macOS app option `ultraprobe.uisync`; relayed as unlisted client type `07D9F906-8D64-4B54-A808-A20BCA2C51C2`; §enablesUISync). Message format unknown. Cluster video, cluster content accessories: ../ops/04_OPEN_ITEMS.md CarPlay Ultra. |
| 10 | DCX (spatial audio) | not parsed | `/info DCXEnabled` | **Blocked-untestable.** Would need an APAC multichannel decode + output pipeline that does not exist. The audio ceiling is unchanged: AAC-LC 48 kHz stereo (`06_AV_PIPELINE.md`). |

**Two pieces of shared infrastructure gate several rows.** RCS DataStream client-type admission:
05_METADATA_AND_CONTROLS.md §1.2; relay of listed client types to the host: `CH_DATASTREAM`
(../ocbm/00_PROTOCOL.md), used by row 4. The AuxIn/AuxOut/MainBuffered audio plane is shared by rows 5 and 6 and should be sequenced
once.

**focusTransfer scope:** focusTransfer is input-focus handoff between UI zones. It is not
screen-ownership handoff, and a nav event does not pull CarPlay foreground through it — that is
resource borrowing of `kAirPlayResourceID_MainScreen` via `changeModes`/`modesChanged`, which the box
already implements. The host app tooltip conflated the two.

### Cross-references

- **docs/ops/03_REFERENCE_INDEX.md — `../ops/03_REFERENCE_INDEX.md`**: the master index of primary reference sources (licensed
  R14G17 SDK, CarPlay Simulator, CT5 CINEMO, SpeedPlay, iOS 27 extracts) and the decision table for which
  source answers which kind of question. Read it before investigating any protocol question raised here.
- **The field glossary (earlier in this same file)**: the AccessoryConfig / VehicleConfig field glossary.
  Several toggles there (`enablesDCX`, `enablesUISync`, `enablesFileTransfer`) are flagged
  `[I]` on their Simulator name; the glossary entries carry the iOS 27 extract evidence and agree with the dossier rows above.
- **docs/carplay/05_METADATA_AND_CONTROLS.md — `../carplay/05_METADATA_AND_CONTROLS.md`**: the authoritative RemoteControlSession
  DataStream transport document (SETUP stream type 130, client-type table + UUIDs, 32-byte header,
  ChaCha20-Poly1305 framing). The reference for the logTransfer, VDC route-sharing, uiSync,
  videoPlayback and mainBuffered wire mechanisms above.
- **docs/carplay/06_AV_PIPELINE.md — `../carplay/06_AV_PIPELINE.md`**: the device-proven cornerMasks worked example —
  the two-site declaration arc (`/info` + SETUP `enabledFeatures` echo), the lever-gated
  byte-identical-by-default discipline, and the `accessoryd`-over-USB acceptance proof. Every advertise-tier
  capability above (rows 1-3, plus the advertise halves of the rest) copies this arc.
- **The Identify-declaration rules (05_METADATA_AND_CONTROLS.md §5.6) apply to the iAP2 items** (row 4b EV telematics, param 20 /
  `features.rs`): a `Start*` must be declared with its `Stop*`; a receive must not be declared without its
  send; a subscribe for an id param 6 does not declare is silently ignored. Params 6/7 and the subscribe
  sequence are GENERATED from `features.rs` — never hand-edit one of the three independently (see also
  docs/carplay/05_METADATA_AND_CONTROLS.md). Identify growth must be gated to the wired/AirPlayTunnel arm; the BT-time and wireless Identify
  are byte-pinned.
