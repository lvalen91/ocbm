# Android Auto — session state, A/V, input and open items

> **STATUS:** CURRENT · single owner for this topic. Split from the retired host/02 Android Auto doc on 2026-08-31, when Android Auto got its own category (provenance map: docs/README.md). Correct this file in place; do not add a sibling.

**Contents:** what works today → resolved defects and the causes worth keeping → open items.

Design and transport live in [`00_ARCHITECTURE.md`](00_ARCHITECTURE.md); arbitration in
[`02_ARBITRATION.md`](02_ARBITRATION.md); wireless in [`03_WIRELESS.md`](03_WIRELESS.md).

### 1. Current state

Android Auto runs end to end over OCBM/USB: the box switches the phone into AOAP and pumps the TLS
byte stream over `CH_IP` to `box/aa-bridge`; the macOS app terminates the AA session, decodes H.264
through the same VideoToolbox path as CarPlay, plays all three audio sinks through the same engine,
and sends input back on the AA input channel. The box selects AA itself (no env var).
CarPlay/AA arbitration is settled ([`02_ARBITRATION.md`](02_ARBITRATION.md)).

- **Video:** streams indefinitely. The decode FIFO starts at 64 to absorb the warm-up burst
  (slotDrops=0 through 270 frames) and stays at 64 after 30 decoded frames, because a shed P-frame
  persists until the next IDR; `AA_LEGACY_VIDEO=1` restores the old shrink to 2.
  **No media acks at protocol ≥ 6.0 (2026-09-04).** gearhead 17.5 builds its video and audio
  endpoints with ack handling disabled when the negotiated protocol is 6.0 or newer (`ivc.c` →
  `jdk.o`). Every MEDIA_ACK sent on channels 3/4/5 fell through its dispatch and was logged as
  `Received message with invalid type header: 32772` (182,780 lines in one morning on the Pixel);
  video and audio were unaffected because the phone ignores them. The session requests 6.1 (for the
  2 s IDR interval), so it sends no media acks when the phone answers ≥ 6.0; a phone answering
  < 6.0 still gets them. Verified: 0 drops, and the phone's count stopped growing.
  **All nine codec tiers device-verified 2026-09-04** (Pixel 10, gearhead 17.5, wireless, one at a
  time via `AA_FORCE_RES` / `AA_FORCE_FPS`; phone-side decision read from `CAR.VIDEO` "Checking
  video config … isAllowed" / "Accessory display sink available: DisplayParams(…)"):

  | Tier | Codec declared | fps asked → got | Result |
  |---|---|---|---|
  | 1 800×480, 2 1280×720, 3 1920×1080 | H.264 | 60 → 60 | streaming (2026-08-27 / 09-04) |
  | 4 2560×1440 | **H.265** | 30 → 30, 60 → 60 | streaming, 0 drops; as H.264 the phone answers "not allowed for the codec type" → "No working configuration" and closes the transport |
  | 5 3840×2160 | **H.265** | 30 → 30, 60 → 60 | streaming, 0 drops |
  | 6 720×1280 | H.264 | 60 → 60 | streaming |
  | 7 1080×1920 | H.264 | 30 → 30 | streaming; owner-confirmed scaling and touch |
  | 8 1440×2560, 9 2160×3840 | **H.265** | 30 → 30 | streaming, 0 drops |

  gearhead caps H.264 at 1080p in either orientation (`ivf.B`), so `AACapability.Resolution.needsHEVC`
  declares `MEDIA_CODEC_VIDEO_H265` (7) for tiers 4/5/8/9 and the session parses HEVC VPS/SPS/PPS
  from CODEC_CONFIG. The decompile's "60 fps only up to 1920×1080 pixels" branch did not fire on this
  phone (its SDK is past the threshold); other phones may downgrade to 30 above 1080p. On 2.4 GHz
  Wi-Fi gearhead refuses every tier above 1280×720 (`"not allowed due wireless frequency"`); the box
  AP is 5 GHz.

  **CODEC_CONFIG handling (macOS host; not tested on device).** `AACodecConfigContent.classify`
  splits a CODEC_CONFIG body (Annex-B) into a complete parameter-set list (H.264 SPS/PPS, HEVC
  VPS/SPS/PPS), slice presence and keyframe presence (H.264 IDR type 5; HEVC IRAP 16–21).
  `AACodecConfigTracker` labels each set first / unchanged / changed per encoder lifetime (reset at
  MEDIA_START / MEDIA_STOP); first or changed restores the startup decode depth and reconfigures the
  decoder, an unchanged resend only logs. A body without a complete set leaves the decoder unchanged.
  Slice NALs carried in the same CODEC_CONFIG body are decoded as a frame. An access unit that carries
  its own complete parameter sets configures the decoder when no CODEC_CONFIG preceded it. Code:
  `AA/AAPolicy.swift` `AACodecConfigContent` / `AACodecConfigTracker`, `AA/AASession.swift` CODEC_CONFIG handler and `decodeMainAccessUnit`.

  **Non-tier panels (T4, 2026-09-04):** a profile that is not a tier declares the smallest tier whose
  aspect-fit sub-rect contains it plus `VideoConfiguration.width_margin` / `height_margin`; gearhead
  lays the UI out in `codec − margins` with the margins split evenly (`iux.c`), sends touch relative
  to that visible rect (`jjd` adds dispLeft/dispTop; the touchscreen width/height fields are ignored),
  and the app locks the window to the visible aspect, centre-crops the codec frame and maps touch
  bounds-relative. The vehicle profile's `androidAuto.fitPanelWithMargins` (default on) selects this;
  `AA_MARGINS=0` overrides it to whole-tier declaration; `AA_PANEL=WxH` is the bench geometry lever.
  `ui_config.margins` also carries the crop edges (see Safe area and content insets).
  Device result, `AA_PANEL=2400x960`: declared tier 2560×1440 (H.265) with `height_margin 416`; the
  phone answered `DisplayParams(codecWidth=2560, codecHeight=1440, fps=60, dispWidth=2560,
  dispHeight=1024, …)` — the visible rect exactly as declared — and streamed with 0 drops. Owner-confirmed: the window locks to 2.5:1, the UI fills it edge to edge, and touch is accurate
  including at the cropped top and bottom edges. T4 is landed; remaining refinements (density from a
  physical panel size, a fallback configuration list)
  are in `../ops/08_FUTURE_TASKS.md`.
  P-02 seed IDR (`AA/AAPolicy.swift` `AASeedKeyframeGate`): presentation of a video session's first IDR
  is withheld, decode continuing, until the next IDR or a timeout (default 3 s, `AA_SEED_IDR_HOLD_S`)
  when that IDR is ≤ 8192 B (H.264) / ≤ 2048 B (H.265); `AA_SEED_IDR=0` disables it.

  Device results: Pixel 10, Android 17, gearhead 18.3.164954, wireless via C2Air, 2400×960 profile;
  observed on device, log not archived.

  | Item | Observed |
  |---|---|
  | `fitPanelWithMargins` on | declared 2560×1440 H.265, `margins=0x416`; `-> VIDEO CONFIG ready 2560x1024@30`; `<- CODEC_CONFIG (91 B) — HEVC decoder configured` |
  | Margin probe, third IDR | `luma top=0.0 bottom=0.0 innerV=159.6 … -> vertical=center` (159.5 in a second session): centred crop |
  | `fitPanelWithMargins` off | `2400x960 is not an Android Auto mode — negotiating 1280x720 (no margins …)`; H.264, `CODEC_CONFIG (29 B)` |
  | Video focus | `VIDEO_FOCUS_REQUEST` body `10011800` = PROJECTED, `10021800` = NATIVE (phone Exit tile; phone logcat `GH.ActivityTracker: Projected activity start requested … .oem.OEMExitService`). The app answers NATIVE and hides the AA surface (`video focus NATIVE — AA surface hidden …`). "Return to Android Auto" sends an unsolicited `VIDEO_FOCUS` PROJECTED; the phone answers `MEDIA START (session_id=1)` 9 ms later |
  | P-02 seed IDR | held at 3295 B (H.264) and 1050 B (H.265), released by the next IDR 2.0 s later. No corrupt first frame observed; benefit of the hold: unverified |

  **Safe area and content insets.** `VideoConfiguration.ui_config` (11) carries a `UiConfig`; every
  `Insets` message writes all four edges, zero included. The full visible rectangle remains the touch
  coordinate space. OpenAutoLink independently sends margins and content insets.
  [Schema](https://github.com/mossyhub/openautolink/blob/cf5b2f14b2546055f87f43468f51df136b24cb8b/app/src/main/proto/oal/control.proto#L101-L110)
  · [Inset fields](https://github.com/mossyhub/openautolink/blob/cf5b2f14b2546055f87f43468f51df136b24cb8b/app/src/main/proto/oal/media.proto#L126-L150)
  · [Sender](https://github.com/mossyhub/openautolink/blob/cf5b2f14b2546055f87f43468f51df136b24cb8b/app/src/main/cpp/jni_session.cpp#L2140-L2179)

  | Field | Number | Source | Status |
  |---|---|---|---|
  | `UiConfig.margins` | 1 | Android `AaWire.videoConfiguration` | device-verified |
  | `UiConfig.content_insets` | 2 | Android `AaWire.videoConfiguration` | device-verified |
  | `UiConfig.stable_content_insets` | 3 | gearhead 17.5 decompile [3P] (`xop` message info lists 1–3 as `Insets`; `ivf` maps field 3 to `DisplayParams.stableInsets`; class/line refs in `AA/AAPolicy.swift` §Content insets header); not sent by the Android host | number verified (static); phone-side effect unverified |
  | `Insets` top / bottom / left / right | 1 / 2 / 3 / 4 | Android `AaWire.videoConfiguration` | device-verified |

  Android sources: `host/CarlinkAndroid/app/src/main/kotlin/com/carlink/aa/AaWire.kt`, `AaCapability.kt`.
  macOS sources: `host/MacHost/carlink_macOS/AA/AAPolicy.swift` `AAInsetsRule`, `AA/AAWire.swift`
  `uiConfigMessage`. macOS profile options and defaults: `../host/00_MACOS_HOST_APP.md` (Android Auto
  renderer list).

  | Rule | Android host | macOS host |
  |---|---|---|
  | Content source | panel safe rectangle, each excluded edge scaled to visible px, rounded up (`AaCapability.VideoMode.contentInsets`) | none, panel safe rectangle (same scaling), or explicit visible-px values |
  | `UiConfig` written | content insets non-zero | content or stable insets non-zero and legal |
  | `margins` in `UiConfig` | on a margin tier, even split | on a margin tier, always; even split for margin anchor `center`/`auto`; anchor `top` puts the whole margin on bottom/right (unverified) |
  | Validity check | none recorded | no negative edge; each axis keeps ≥16 px (`PanelInsetRule.minSafeSide`); a failing set is logged and not sent |
  | `stable_content_insets` | not sent | sent when enabled and non-zero |
  | When sent | service discovery only | service discovery only |

  Device results (macOS host): Pixel 10, gearhead 18.3.164954, wireless via C2Air, 2400×960 profile
  (codec 2560×1440, visible 2560×1024); observed on device, log not archived. Edges below are
  top,left,bottom,right.

  | Case | `UiConfig` bytes | Observed |
  |---|---|---|
  | content 0,0,0,300 + margins 208,0,208,0 | `0a0a08d00110d00118002000 120908001000180020ac02` | AA cards end 300 visible px from the right edge; the phone draws wallpaper in the band; video fills the window; margin probe `vertical=center` |
  | content 0,0,0,300, no field 1 | `120908001000180020ac02` | phone lays the UI out in the full 2560×1440 codec frame (probe luma top 158.1, bottom 158.9, inner 168.2); the centred crop cuts the UI top and bottom: `width_margin`/`height_margin` were ignored with a `UiConfig` present without field 1. Observed once (Pixel 10, gearhead 18.3.164954); general rule unverified |
  | content 600,0,500,0 | not sent (axis rule) | baseline layout |
  | stable 0,0,0,300, with or without content 0,0,0,300 | field 3 present | session runs; no visible layout difference; effect unverified |

  CarPlay supports a dock-initiated change between declared view areas and reports the new
  encoded rectangle during the session (see `../carplay/06_AV_PIPELINE.md`). The September 2026
  DHU inspection found no equivalent AA view-area selection. The AA hosts choose a codec tier
  at session setup. OpenAutoLink's schema also defines an update request for UI configuration.
  Runtime application of content insets and a change of encoded geometry are separate questions.
  Both hosts send insets at service discovery only.

  **Density (2026-09-04):** `VideoConfiguration.density` is the DPI gearhead gives the virtual
  display it renders into (`createVirtualDisplay` with the declared value, unclamped), so UI
  elements scale by density/160 in pixels while tier, margins and the visible rect stay fixed, and
  the layout is chosen from the resulting point width. Measured on the 2400×960 case: at 160 the
  phone logs `layout rail height:80`, at 240 `rail height:120` (×1.5), same `dispWidth=2560,
  dispHeight=1024`, no "Calculated height too large" clamp. `real_density` (field 9) is only
  logged. The declared value is the vehicle profile's `display.panel.dpi` (default 160); bench lever
  `AA_DENSITY=<80…640>` overrides it. Owner-confirmed at 240: UI ×1.5, rail thicker, touch still accurate (touch is mapped in the visible
  rect, which density does not change).
- **Audio:** parity with CarPlay, device-verified 2026-08-27. MEDIA 48 kHz/16/stereo; SPEECH and
  SYSTEM were 16 kHz/16/mono then and default to 48 kHz/16/mono since 2026-09-04 (below). Each spoken prompt is its own media session with an incrementing
  `session_id`, so ACKs must follow the current id (`audioSessions[ch]`). The sink table is built
  once per session, in the profile-shaped instance `AACapability.audioSinks`, and read by both the service-discovery declaration and
  playback; the phone cannot detect a mismatch between the two.
  **Guidance/system at 48 kHz (2026-09-04):** the 16 kHz mono speech sinks came from Google's
  reference head unit (and its 2016 integration guide) and made prompts sound like a phone
  call. Declared at 48 kHz mono, the phone accepted both (`audio config: 0 for channel: TTS`,
  `init, samplingRate: 48000 ... numberOfChannels: 1`) and streams 4096 B / 42.7 ms packets; the
  owner confirmed navigation and Assistant audio noticeably better. Now the default:
  the vehicle profile's `audio.voiceRateHz` (default 48000); `AA_VOICE_RATE=16000` overrides it and
  restores the reference value. The voice
  lane's queue cap went 150 → 250 ms because each prompt opens with a three-packet burst that the
  old cap clipped by two packets. Calls stay on Bluetooth HFP (see §telephony).
  **Phone-originated sounds (2026-09-04):** the incoming-call ringtone crosses the link over
  Bluetooth — the AG advertises in-band ringing (`+BSIR: 1`) and opens SCO while ringing, so it
  plays through the call lane. A Clock timer rang on the phone speaker only: zero packets on the
  media, guidance and system sinks (alarms are not projected). Notification chimes are designed for
  the SYSTEM sink (channel 6, opened every session, zero packets so far); a shell-posted notification
  has no sound channel and cannot exercise it. **Settled with CallSim's `NOTIFY` action (a
  NotificationCompat MessagingStyle notification with reply/mark-as-read semantic actions and a
  sounding channel):** gearhead accepts a messaging notification only from a package its
  validator allows — a sideloaded app is `CAR.VALIDATOR: Package DENIED; failed all other checks`
  until Android Auto's developer setting *Unknown sources* is on — and it requires the reply action
  to carry `showsUserInterface = false` (the NotificationCompat flag; a platform-built action is
  logged "semantic reply action, but getShowsUserInterface() is true" and dropped) and exactly one
  RemoteInput, plus the `com.google.android.gms.car.application` descriptor with `<uses
  name="notification"/>`. With those in place the chime is projected on the **GUIDANCE sink
  (channel 5, stream type 1)**, 1.3 s at 48 kHz, owner-heard on the Mac; the SYSTEM sink (type 2)
  stayed at zero, as in every session. There is no dedicated notification stream.
- **Input:** touch, media keys and HOME/BACK all work (device-confirmed 2026-08-27). Keycodes are
  aasdk's `ButtonCode` vocabulary, not plain Android keycodes, though most values coincide:
  Play/Pause `0x55`, Next `0x57`, Previous `0x58`, HOME `0x03`, BACK `0x04`, ENTER `0x17`;
  `0x54` is **MICROPHONE_1** (the mic button that triggers the Assistant, not "search").
  `scrollWheel` (65536) is a button code, not a relative event. Protocol facts:
  - `button_event` is **field 4** of `InputReport` (layout `timestamp=1, disp_channel=2,
    touch_event=3, button_event=4`); a key sent as field 2 is silently discarded.
  - `keycodes_supported` is **field 1** of `InputSourceService`; gearhead echoes the declared set
    back in `KEY_BINDING_REQUEST`.
  - Key timestamps are microseconds since epoch; `disp_channel` is left unset (gearhead resolves the
    display itself, per its own log).
  - Multi-touch (macOS host; not tested on device): with the profile's
    `input.touchscreen.multiTouch` on (default off) and a touchscreen declared, `CarPlayView`
    two-finger paths go to `AAMultiTouch`, which emits Android MotionEvent order: DOWN (0) with the
    first pointer, POINTER_DOWN (5) with all active pointers and `action_index` at the new one, one
    MOVED (2) per batch with all pointers, POINTER_UP (6) for a finger lifting while others remain,
    UP (1) for the last. Off: two-finger gestures are ignored on AA. Action values 5/6: gearhead 17.5
    decompile [3P] (`ikb.i` table {0,1,2,5,6}; `iob` maps 5/6 to ACTION_POINTER_DOWN/UP), refs in
    `AA/AAWire.swift`. No service-discovery field changes.
- **Mic:** serviced on channel 9. The SD response must declare a mic source; a service set without
  one is rejected outright (`CAR.SERVICE Critical error 2/24 "No audio/mic"`). `onMicStart`/`onMicStop`
  drive the app's capture and `sendMicPCM` puts frames on 9. Capture authorization is checked
  *before* answering `MicrophoneRequest`, so a denied mic is declined with a status the phone
  understands rather than answered with silence.
- **Sensors:** night mode is live from the neutral vehicle profile's `appearance.theme`
  (`dark` → true, `light` → false, `auto` → this Mac's effective appearance, resolved at the
  AppDelegate call site; source since 2026-09-04, replacing the CarPlay model's `nightMode` boolean).
  Day/Night device-verified.
- **Location/speed sensors** (`AA/AALocationSensor.swift`, profile `androidAuto.provideLocation`):
  declared sensor types 13, 10, 1, 3 (gearhead dump `SensorSourceService {sensors=[type=13,type=10,type=1,type=3,]}`).
  The phone requested LOCATION with field-2 value 0 and SPEED with value 3 (`AA sensor start type=3
  … (requested=3)`); the field-2 unit is unknown (not milliseconds). With a simulated fix gearhead logs
  `CarSensorEvent` float values `37.3349 -122.009 0.0 0.0 13.500001 90.0` at ~1 Hz and `CAR_LOCATION
  allowed`.
  The Maps speed bubble showed 30 MPH for the simulated SPEED 13.5 m/s (Pixel 10, gearhead
  18.3.164954; observed on device, log not archived). Whether Maps positions the car from LOCATION:
  unverified.
  LocationData field numbers and scales: static read of the DHU binary (source table in the file
  header); the timestamp unit is unverified.
- **EV sensors** (`AA/AAEVSensor.swift`, profile `androidAuto.shareEVData`, default off; declared only with an
  electric engine type; off → ServiceDiscoveryResponse byte-identical). Values from the shared EV profile
  (`EVProfile`, `Vehicle/VehicleState.swift`; same derivation as CarPlay `0xA101`). Not tested on device.
  Sources: DHU = Desktop Head Unit 2.0 binary (static read); GH = gearhead 17.5 jadx decompile [3P];
  OAL = OpenAutoLink [3P].

  | Item | Value | Source |
  |---|---|---|
  | Sensor types | 6 FUEL, 23 VEHICLE_ENERGY_MODEL_DATA (24-26 not declared) | 6: DHU + GH; 23: GH (DHU table ends at 22) |
  | `SensorSourceService` field 3 / 4 | repeated FuelType (ELECTRIC 10, …) / repeated EvConnectorType (J1772 1, MENNEKES 2, CHADEMO 3, COMBO_1 4, COMBO_2 5, …, GBT 9, OTHER 101), unpacked varint | DHU (`_InternalSerialize` tags 0x18 / 0x20); GH descriptor |
  | `SensorBatch` field 6 FuelData | 1 int32 level %, 2 int32 range km, 3 bool low; from battery %, range, range warning | DHU; OAL sends metres in field 2 (conflict; DHU used) |
  | `SensorBatch` field 23 VehicleEnergyModel | 1.3.1 int32 current Wh, 1.4.1 int32 capacity Wh | GH (`battery_level_wh` / `battery_capacity_wh`) |
  | VEM 1.10 | uint32 max charge power W | OAL only, unverified |
  | VEM 2.1.1 | float Wh/km = current Wh / range km, sent only within the CarPlay param-27 bound (0.001–2.0 Wh/m) | OAL only, unverified (OAL: unit unresolved) |
  | Not sent | 1.1, 1.8, 1.9, 1.11, 2.2, 2.3, 6, 7, 12; the 400 W auxiliary power (no W field in any source) | — |
  | Send rules | on `SensorRequest` at once, then on change; FUEL ≥ 2 s apart, VEM ≥ 10 s; a failed write is retried at the next poll | code (`AAEVSensor.swift` `minGapMs`) |

  Control: `set aashareevdata`, `get aa` `evSensors` (../host/00_MACOS_HOST_APP.md).
- **Audio focus, ping, input timing** (Pixel 10, gearhead 18.3): `AUDIO_FOCUS_REQUEST
  type=GAIN_TRANSIENT` observed and answered GAIN_TRANSIENT; RELEASE is answered LOSS.
  Head-unit `PING_REQUEST` every 2.0 s, answered, rtt 5.7–173.7 ms. Input writes 0.04–0.14 ms after
  enqueue (`AA input latency down=…`, 16 samples). Audio and mic: not verified in these runs.
- **Link watchdog (macOS host; not tested on device).** `AALinkWatchdog` (`AA/AAPolicy.swift`)
  is polled from the sender tick (≤ 0.5 s) and measures from the last inbound byte on any channel:

  | Condition | Result |
  |---|---|
  | ≥ 3 s without a byte | stale: logged once, frame withheld (`onLinkStale`) until bytes resume |
  | ≥ 8 s without a byte, ≥ 3 head-unit pings sent in that silence unanswered, ≥ 1 ping answered earlier in the session | lost |
  | ≥ 15 s without a byte (`AA_READ_STALL_S` overrides) | lost, regardless of pings |

  Lost closes the transport; the session ends with cause `linkLost`, which restarts with back-off
  (`AAReentryPolicy.sessionEnded` → `restartWithBackoff`). The transport's own read bound is the same hard
  limit, measured from the last inbound byte, not per `readExact` call.
- **Cluster video sink (macOS host; profile `androidAuto.clusterDisplay`, default off; not tested on
  device).** On, with the profile's second display enabled, service discovery appends a second
  `MediaSinkService` on channel 13: `codec_type` H.264 BP, one `VideoConfiguration` (nearest H.264
  tier to the `altDisplay` panel, fps from its max, density clamped 80–640, margins 0),
  `display_id` (field 6) = 1, `display_type` (field 7) = 1 CLUSTER. Off, or second display disabled:
  nothing appended; service discovery is byte-identical. Field numbers and the DisplayType enum
  (MAIN 0, CLUSTER 1, AUXILIARY 2) are from the gearhead 17.5 decompile [3P] (`xko`, `xjc`, `ivc`, `jon`;
  refs in `AA/AAWire.swift` `clusterVideoSink`). The cluster lane decodes into the Nav / Alt Video
  window (opens on the first cluster frame); its errors are logged and dropped without ending the
  session. Cluster VIDEO_FOCUS PROJECTED is sent only after the main stream runs (deferred otherwise)
  [3P: LIVI LV-144]. Plan and open questions: `../ops/08_FUTURE_TASKS.md` T5.
- **Driver position (2026-09-04):** `ServiceDiscoveryResponse.driver_position` (field 6) comes from
  the neutral profile's `driverPosition` (`left` / `right` / `center` → 2 / 1 / 3). Until 2026-09-04 it
  was the CarPlay model's `rightHandDrive` boolean, which cannot express center. CENTER (3) is
  declared but unverified on a device. Device-verified against gearhead 17.5: wire value **2 puts
  the app rail on the LEFT edge, 1 on the RIGHT**, so 2 = LEFT and 1 = RIGHT
  (`AACapability.driverPositionLeft/Right`). The response previously hardcoded 1, which put the
  rail on the right for a left-hand-drive profile. This refutes aasdk's older reading of field 6 as a
  `left_hand_drive_vehicle` bool (1 = left). Takes effect per session. No head-unit field exists for
  a "dock at the bottom" layout: rail side is the only placement a head unit controls; the phone's
  own Android Auto settings ("Change layout") decide the navigation-card side.
  Driving status is declared **unrestricted** by design: it is a claim that the car IS moving, not a
  capability declaration. Mapping CarPlay's `limitedUI` onto it restricts the phone's UI on a
  stationary bench. It needs a real signal (vehicle speed or parking brake); the box sources neither
  yet.
- **Observability (2026-09-03):** every AA log line in `AASession.swift`/`AAWire.swift` and the two
  `AppDelegate.swift` call sites that construct a session goes to
  `AASession.osLog`/`AASession.defaultLog` (subsystem `com.carlink.app`, category `AA`). Cause
  fixed: these call sites (dozens of `log()` calls in `AASession.swift`) used `NSLog`, which
  carries the *process's* default subsystem rather than `com.carlink.app`, so `FileLogger`'s `OSLogStore` poll (which keeps only `com.carlink.*` entries)
  dropped them, and a whole AA session showed as 4 lines in the app's combined log.
  - Logged events: CH_IP transport connect/close-with-reason, service discovery (channel ids +
    kinds, one line), each channel-open and its negotiated config (video res/fps, audio rate/ch),
    the first video frame, nav-focus/video-focus grants, and the session-end reason
    (`remote BYEBYE` / `local shutdown` / `transport closed`).
  - A throttled ~1 Hz `"AA stats"` line (video rx/decoded/dropped, per-sink audio packet counts, mic
    frames, wire bytes in/out, write backlog) rides the existing `eventLoop` iteration, not a second
    timer; a live AA session is never quiet, so it lands at effectively 1 Hz without a new file
    logger.
  - `StreamMetricsMonitor` (`App/StreamMetricsMonitor.swift`) is rebound to the AA decoder in
    `startAAOverOCBM`/`stopAAOverOCBM` (`App/AppDelegate.swift`) instead of staying bound to the
    parked CarPlay decoder. Its `AVmon` line tags the main-video field `aa:v=…` while an AA decoder
    is bound. Without the rebind the monitor reports 0 fps for the whole AA session, sampling a
    decoder that receives no frames.

**Wired baseline (2026-09-04, Pixel 10 / Android 17 / gearhead 17.5.663204, one 166 s session,
app 449-test build, box 949112b+):** transport open → VERSION 6.1 in 167 ms → TLS 1.2 (0xc02f) in
68 ms → service discovery → the phone opens ch 3/8/1/4/5/6/9 within 3 ms → CODEC_CONFIG at +850 ms.
Video 1280×720@60: rx 6068 / decoded 6067 / dropped 0 (≈37 fps average of a change-driven stream);
audio media 3192 pkt, guidance 590, system 0, mic 45 (one Assistant prompt); 47.8 MB in (≈2.3 Mbps),
490 KB out, CH_IP backlog ≤ 1, zero decode failures, one session. Only anomaly: the guidance sink
(16 kHz mono) logs `playback underrun — node ran dry between packets` in bursts of up to 8/s while a
prompt plays, each 6–9 ms dry — the AA guidance packets arrive at ~16/s with enough jitter to drain a
node primed with a single packet. Not audible in this run; see §3.

#### Telephony — carried by Bluetooth HFP, not by AA. This is protocol, not our gap.

There are three audio sinks, not four, because **Android Auto does not carry phone-call audio over
the projection link.** Google's Head Unit Integration Guide:

> "To provide a consistent hands-free telephony experience across both the native and projection user
> interfaces, AAP uses Bluetooth Hands-Free Profile (HFP) for voice telephony communication."
> … "the HU MUST support Bluetooth HFP"

and, on the voice stream:

> "While future versions of AAP may use the voice stream for telephony, current implementations use
> Bluetooth for telephony"

The guide also requires the two to interlock: a head unit that supports only one HFP connection
MUST give it to the AA phone, and projection telephony MUST stay disabled on both ends until HFP is
established.

**Asymmetry with CarPlay:** CarPlay carries call audio in-band as an AirPlay audio stream type, so
the CarPlay path negotiates `audioType` variants and the AA path has nothing equivalent to
negotiate. Apple put telephony inside the session; Google delegated it to HFP. For AA 1.x that is
permanent.

Protocol artefacts that look like in-band telephony but are not:

| Artefact | Where | Reality |
|---|---|---|
| `AUDIO_STREAM_TELEPHONY = 4` | `AudioStreamType.proto` | defined; never one of the sinks gearhead negotiates |
| `MEDIA_SINK_TELEPHONY_AUDIO` | aasdk `ChannelId`, with a `TelephonyAudioChannel` | a channel exists in the reference stack |
| `PhoneStatusService` | its own service | call **display and acknowledgement only** — its own source note says "Hands-free profile (HFP) handles call audio routing separately" |
| `ButtonCode` `phone 0x05` / `callEnd 0x06` | declared by us | call *control*, not audio |

Phone side: gearhead 17.5.663204's stream-type-to-string helper returns `"AUDIO_STREAM_TELEPHONY"`
for 4, but nothing in the decompiled tree opens a telephony sink.

The stock Carlinkit firmware does what the guide requires. From the 2026-03-15 adapter capture:

```
[RiddleBluetoothService] start hfpd in AndroidAuto or CarLife mode
hfpd add device: <phone BD_ADDR>
>> +CIND: ("call",(0,1)),("callsetup",(0-3)),("service",(0-1)),…
268 root  5576 S  hfpd -y -E -f
```

`hfpd` is the stock nohands HFP daemon, started specifically for AA mode. The `callQuality` field in
its `CMD_BOX_INFO` is an HFP wideband/narrowband SCO codec knob, not an AA setting. Carlinkit
restricts nothing: a head unit that tried to carry call audio over the AA link would get none.

**Consequence for OCBM:** call audio arrives on an SCO link the *box* terminates, not on OCBM.
Routing it to the host app is a separate transport decision, closer in shape to `CH_MIC` than to
the AA sinks. `hfpd` (126 KB) and `bluetoothDaemon` (173 KB) are on the box but unused by the OCBM
stack, which terminates SCO itself rather than adopt either.

#### Telephony and the Assistant — IMPLEMENTED 2026-09-03 (was "out of scope")

Implemented 2026-09-03; previously out of scope for the wireless milestone. Findings:

1. Call audio is on SCO, as above.
2. **The Assistant does not use SCO (refuted on hardware 2026-09-04).** The earlier claim was that
   gearhead routes the Assistant over the headset link (`BluetoothHeadset.startVoiceRecognition` →
   `setCommunicationDevice` → `startBluetoothSco()`, `kxr.java:118-150`) and that the `mic=0` seen
   on 2026-09-03 was the phone waiting for `+BVRA` and SCO. Measured with the SCO path live and the
   phone on the internet: an Assistant press over wireless AA opened the **AA microphone channel**
   (`<- MIC OPEN — capturing 16 kHz mono`, 174–692 frames per query) and answered on the **AA
   guidance channel** (257 frames); the box logged no `+BVRA` and no SCO connection. The
   `kxr.java` path exists in the binary, but this phone does not take it for a projected Assistant
   session. The 2026-09-03 `mic=0` had another cause: the phone had no internet on that bench, so
   the Assistant never reached a microphone request. SCO is a telephony path only.

**What the box does now** (`crates/vendor/wireless/src/sco_audio.rs`):

* A `BTPROTO_SCO` **listening** socket exists for the life of each headset link. The kernel only
  accepts an incoming (e)SCO Connection Request when something is listening (`sco_connect_ind`), so
  this socket is what makes the phone's `startBluetoothSco()` succeed at the HCI level.
* **Downlink** (phone → app): read CVSD, aggregate to 20 ms / 320 B frames, and write them to
  ocbmd's existing voice-sink seam `127.0.0.1:9003` → `CH_ALT_AUDIO`, framed with the new
  `SEAM_PKT_PLAIN 0x03` marker after one `SEAM_FORMAT` of *PCM / 8000 Hz / 1 ch / 16-bit /
  audio_type 1 (telephony)*. scid is fixed at `0x4846_5053_434F_0001` (`HFPSCO\x00\x01`). No new
  channel and no new lane: this is the voice sink CarPlay already uses.
  See [`../ocbm/00_PROTOCOL.md`](../ocbm/00_PROTOCOL.md) for the marker.
* **Uplink** (app → phone): the existing `CH_MIC` relay, unchanged. ocbmd already connects to
  carplayd's mic seam `127.0.0.1:9112` whenever a host is subscribed; during an AA session carplayd
  is not running, so `btd` LISTENS there itself, speaks the identical protocol
  (`mic <len>\n<pcm>` in, `uplink on 8000 1` / `uplink off` out), and feeds what arrives into the
  SCO socket. One write per read, so the controller's own SCO clock paces the uplink.
* **CVSD narrowband by default; mSBC wideband behind a lever (IMPLEMENTED 2026-09-04).**
  - Default (byte-identical to the pre-lever behaviour): `AT+BRSF=63` leaves HF bit 7 (codec
    negotiation; not bit 5) clear, so the AG never sends `+BCS` and always opens CVSD /
    `Voice: 0x0060`.
  - Lever: with `BT_HFP_WBS=1`, `/tmp/hfp_wbs` or `/script/hfp_wbs` present, the SLC sends
    `AT+BRSF=191` and, only if the AG's `+BRSF` has bit 9 (this Pixel answers 879), `AT+BAC=1,2`
    between `AT+BRSF` and `AT+CIND=?`, where HFP 1.6 §4.2 requires it.
  - The AG then drives codec choice with `+BCS: <id>`. The box selects `BT_VOICE` transparent
    (`0x0003`) or CVSD (`0x0060`) BEFORE replying `AT+BCS=<id>`, because the AG opens (e)SCO within
    milliseconds of that reply; where the value is applied is described below. An id the box never
    offered is answered `AT+BAC=1,2`; a `setsockopt` failure is answered `AT+BAC=1` (CVSD only), so
    the AG is never left expecting transparent audio the box cannot pass.
  - Downlink under mSBC is not PCM: each SCO read is forwarded VERBATIM as one `SEAM_PKT_PLAIN`
    under a `SEAM_FORMAT` of codec 4 / 16000 Hz, with no 320 B aggregation, and the app decodes (the
    box has no mSBC codec and gets none).
  - Uplink under mSBC: `uplink on 16000 1 msbc`; the app returns whole 60 B eSCO packets that go to
    the socket unmodified. An underrun SKIPS the write, because there is no silent mSBC frame to
    synthesise.

  **Where `BT_VOICE` may be set (device finding, 2026-09-04 11:46Z).** Setting it on the LISTENER
  when a `+BCS` arrived failed with `BT_VOICE setsockopt(0x0060) failed: Invalid argument (os error 22)`:
  kernel 3.14's `sco_sock_setsockopt` accepts the option only in `BT_OPEN`, `BT_BOUND` or
  `BT_CONNECT2`, and a listening socket is `BT_LISTEN`, so it fails even for the CVSD value the
  socket already had. What ships (the BlueZ/oFono shape): set it once on the listener **between
  `bind` and `listen`** (`BT_BOUND`) as the default a child inherits, and set the per-connection
  value on the **accepted child** while it is in `BT_CONNECT2`. `set_codec` touches no socket; it
  records the codec, and the accept path applies it on the next connection.

  **`BT_DEFER_SETUP` creates the `BT_CONNECT2` window**; the listener carries it for both codecs.
  Without it the kernel answers the incoming request from `hci_conn_request_evt` using the HCI
  global `hdev->voice_setting` and never reads the socket. With it the accept is deferred to
  `sco_conn_defer_accept(hcon, sco_pi(sk)->setting)`. Sequence after `accept()` (BlueZ's own):
  1. Set the child's air mode.
  2. ONE read triggers the real `Accept_Synchronous_Connection_Request` and returns 0 (success, not
     EOF). Nothing writes before this read.
  3. `POLLOUT` signals that the link is up.

  Failure handling: a failed child `setsockopt` closes the child and latches wideband off for the
  link (`AT+BAC=1` on the next `+BCS`); a failed `BT_DEFER_SETUP` falls back to the non-deferred
  accept and refuses wideband the same way, so CVSD works either way. The vendor's `scomtu 240:32`
  is 240 bytes over 32 packets and carries a 60 B uplink write with room to spare.
  **Proven on device 2026-09-04:** the Pixel picks mSBC (`+BCS: 2`) and the CVSD fallback
  (`AT+BAC=1` → `+BCS: 1` → call OK) works. **Still open:** a transparent channel carrying
  intelligible audio both ways.

  **App side (same day)** (`host/MacHost/carlink_macOS/Audio/MSBCCodec.swift` +
  `MSBCFramer.swift`): a from-the-spec mSBC encoder/decoder (macOS has no SBC codec) plus H2
  resync, cross-read reassembly and sequence-driven concealment, wired into the telephony lane and the
  `CT_UPLINK` codec byte. Harness-tested (round trip, CRC, framer, a decode check against an
  independent fixed-point reference); see `docs/host/00_MACOS_HOST_APP.md`.
  **Open on hardware:** intelligible audio both ways over the transparent channel. `+BCS: 2` and
  the transparent eSCO channel are device-proven (DEVICE RESULT, wideband, below).
* **Call state** is read from the AG's own indicators, not from `RING`: `hfp_hf::CallTracker` maps
  `+CIEV: <n>,<v>` through the `AT+CIND=?` names (`call`, `callsetup`, `callheld`) and `+BVRA`, and
  logs named transitions. `RING` alone cannot distinguish a missed call from an answered one.
* **The box never answers calls.** Answer/hang-up stay on the phone and the AA screen. The single
  exception is the bench lever `BT_HFP_AUTOANSWER=1` (or `/tmp/hfp_autoanswer`), which sends `ATA` on the
  ringing edge so one person with one phone can exercise the audio path.
* The controller's SCO setup, which `bt_bringup`'s DOWN→UP cycle resets away, is restored through
  the radio seam's new `sco_on` verb — see
  [`../wireless/01_BT_AND_RADIO.md`](../wireless/01_BT_AND_RADIO.md).

**DEVICE RESULT 2026-09-04 — both directions, both call directions, first deploy.** Pixel 10 /
gearhead 17.5, wireless AA session live, calls simulated by `host/CallSim` (a self-managed
ConnectionService with a tone pattern as far-end audio and a WAV recorder on the phone's uplink):

* Incoming: `+CIEV: 2,1` → *incoming call ringing* → `+CLIP` caller id → the phone opened SCO
  during ringing for its in-band ringtone (`+BSIR: 1`, 635 frames), closed it at answer, and
  reopened it for the call (`+CIEV: 1,1` → *call active*). Outgoing: `+CIEV: 2,2` → `2,3` →
  `1,1`, SCO up 0.6 s after dialing. Both hangups: `+CIEV: 1,0` → *call ended*, SCO closed.
* Downlink: 50 pkt/s of 320 B plain PCM reached the app's telephony lane and was audible on the Mac
  (owner-confirmed on both calls). The 20-minute first call ran 61,106 SCO frames with no gap.
* Uplink: the box asked for `uplink on 8000 1`, the app captured at 8 kHz and sent 50 frames/s;
  the phone-side recording contains the owner's speech exactly where they spoke (peak 16 % FS on
  the second call, digital silence between utterances) — the audio reached the phone over SCO.
* Two defects found and fixed the same day: the app's arrival-paced telephony playback ran dry
  once every ~3 s (now a 60 ms pre-roll, `AudioPlayer.telephonyPrerollSeconds`), and ocbmd dropped
  the mic seam on a write failure before draining the peer's `uplink off`, leaving the app's mic
  hot for 45 min after the hangup (ocbmd now synthesizes the OFF on any seam loss while ON).
* `+BVRA` handling is in place but has never fired — see item 2 above.


**DEVICE RESULT 2026-09-04 (wideband).** With `/script/hfp_wbs` set and the child-socket BT_VOICE
fix deployed: the phone answered our `AT+BAC=1,2` with `+BCS: 2` on the next headset link (the
first link after boot stayed CVSD — the AG only negotiates when it decides to, so the first call
after a fresh SLC can still be narrowband), the box replied `AT+BCS=2`, applied `transparent
(mSBC)` to the deferred-accept child, and logged `SCO connected — mSBC wideband, transparent eSCO
packets of 60 B`. The app decoded 134 frames/s (7.5 ms cadence) with `plc=1` every few seconds,
the mic uplink armed at `16000 Hz mSBC (60 B/7.5 ms eSCO packets)` and the box accepted the 60-byte
writes (no EMSGSIZE). A 77 s call ran 10,222 mSBC frames. Before the fix the same negotiation
ended in `BT_VOICE setsockopt failed: Invalid argument` on the listener and the box narrowed to
CVSD with `AT+BAC=1` — the fallback path is therefore device-proven too.

#### Metadata services — IMPLEMENTED 2026-09-04, device-proven the same day (Media and Navigation panes owner-confirmed against the phone)

The head unit declares three more `gal.*` services in `ServiceDiscoveryResponse` (each
gated by the vehicle profile's `metadata` feeds, default on; bench lever `AA_METADATA=0` withholds
all three): **MediaPlaybackStatusService** on channel 10
(`ChannelDescriptor` field 9, empty config), **NavigationStatusService** on channel 11 (field 8,
`{minimum_interval_ms 1000, type IMAGE, image_options 128×128×32}`) and **PhoneStatusService** on
channel 12 (field 10, empty). The Pixel 10 / gearhead 17.5 accepted the set and opened all three
channels 140 ms after discovery. Messages observed on the wire:

| Channel | id | Message | Cadence | Notes |
|---|---|---|---|---|
| 10 | 32769 | `MediaPlaybackStatus` {1 state (1 stopped/2 playing/3 paused), 2 source app, 3 position s, 4/5/6 shuffle/repeat/repeat-one} | 1 Hz while playing | layout confirmed from gearhead's own sender (`jav`/`xkm`) |
| 10 | 32771 | `MediaPlaybackMetadata` {1 song, 2 artist, 3 album, 4 album art PNG, 5 playlist, 6 duration s, 7 rating} | per track | 92–139 KB art observed (`jav`/`xkl`) |
| 11 | 32771 | `NavigationStatus` {1 enum: 1 active} | on change | |
| 11 | 32774 | `NavigationState` {1 steps[ {1 maneuver {1 type, 2 roundabout exit, 3 angle}, 2 road {1 name}, 3 lanes, 4 cue {1 text}} ], 2 destinations} | ~0.5 Hz | the maneuver is a **type enum** (gal `NavigationType` 0–42, e.g. 22 = exit slight right); **no image is sent** even with IMAGE options declared |
| 11 | 32775 | `NavigationCurrentPosition` {1 step {1 distance {1 m, 2 display, 3 unit}, 2 seconds}, 2 destination {1 distance, 2 ETA text, 3 seconds}, 3 current road} | ~0.5 Hz | "20 mi in 1141 s; dest 173 mi ETA 8:25 AM" |
| 12 | 32769 | `PhoneStatus` {1 calls[ {1 state, 2 duration, 3 number, 4 caller id, 5 type, 6 thumbnail} ], 2 signal} | on change | device-proven with a Phony fake call: `4:Guy man` (INCOMING) ~1 s after the HFP `RING`/`+CLIP`, `1:Guy man` (IN_CALL) on answer, `calls=0` on hangup; the app builds Call History locally from these transitions (AA has no recents list). Owner-confirmed: Phone pane correct, audio "8 kHz good" (Phony playing the Harvard sentences as the far end — the reference for the wideband comparison in T3) |

The deprecated `NavigationNextTurnEvent` (32772, the one that carries a rendered turn image) and
`NavigationNextTurnDistanceEvent` (32773) were **never sent** by this phone (the 2026-09-04 session requested 6.1; not re-checked at 1.7); the
decoders exist for older phones. AA ships the maneuver icon as an image only in the deprecated
scheme; current gearhead sends the type and the head unit draws the glyph, the same division of
labour as CarPlay. The app maps the type to an SF Symbol in the Metadata window's Next Maneuver
card and shows the phone's ETA string.

Sources (owner's sourcing rule): gearhead's decompile gave the message ids and the media layouts
(protobuf-lite `newMessageInfo` strings decoded by hand: `xkl` = 1 str, 2 str, 3 str, 4 bytes,
5 str, 6 u32, 7 i32; `xkm` = 1 enum, 2 str, 3 u32, 4–6 bool); aasdk's protos gave the navigation and
phone layouts and openauto the subscribe recipe; the DHU binary confirmed the service names; the
wire (this session) settled which navigation scheme is live. Code: `AA/AAMetadata.swift`,
`AAWire.serviceDiscoveryResponseFull(metadataServices:)`, `MetadataStore.applyAndroidAuto`.

#### Wired AA black screen — audio but no video (FIXED 2026-09-04)

Wired Android Auto played audio with a black screen while the decoder reported success
(`decoded` climbing, IDRs arriving). Cause: the box's presence check (`phone_on_bus`,
`tools/session_supervisor.sh`) watches for the iPhone USB id (05ac) and the phone-facing gadget
`android0`; a wired Android phone is a USB *device* toward the box, so neither matches and the box
emits `SEV_PHONE_ABSENT` ~1.3 s after it announces `pmWiredAa` (the phone re-enumerates through the
AOAP switch). The macOS `OCBMSessionCoordinator` turned that into `onStreaming(false)` →
`CarPlayView.setStreaming(false)` → `videoLayer.isHidden = true`. Because the AA decoder's
`AVSampleBufferDisplayLayer` had been swapped into `videoLayer`, the *AA* layer was hidden. Frames
kept decoding into a hidden layer; audio (not routed through the view) was unaffected. Wireless AA
never emits ABSENT (the box stays "present" via `wireless_owns_session`), so the same
2400×960 / tier-4-HEVC / margins / 240-dpi geometry rendered correctly wirelessly.

Fix (`App/AppDelegate.swift`, `App/CarPlayView.swift`): the coordinator's `onStreaming`/`onStatus`
callbacks are no-ops while an AA session owns the view (`aaSession != nil || parkedCarPlayDecoder
!= nil`), `applyAppearance` no longer hides the layer during AA, and `startAAOverOCBM` asserts the
layer visible. Owner-confirmed A/V after the fix. **Box-side follow-up (open item):**
`phone_on_bus` should also return present for a wired Android (or an AA owner) so the ABSENT event
never fires during wired AA in the first place.

### 2. Resolved defects, with causes worth keeping

**Session death at 57–94 s** (`errSSLDecryptionFail -9845`, then a busy loop on `errSSLClosedAbort`).
Ciphertext was fed to TLS out of order: there is ONE TLS stream shared by every channel, but `recvMsg`
reassembled a fragmented message's ciphertext **per channel** before decrypting — aasdk's shape, which
`host/aa-headunit` copied. That withholds a FIRST fragment's bytes while feeding the next frame's, and
the phone interleaves channels mid-message. It triggered only when a >16 KB message fragmented and
another channel interleaved before the LAST fragment, so it looked like a random timer. **The
interleaving proves encryption is per FRAME, not per message.** Fix: decrypt each frame as it
lands and accumulate PLAINTEXT per channel. Result: 309 s / 3510 frames / zero decrypt failures,
against a previous best of 94 s.

**Video stall at ~2 minutes over the box relay** (audio and ping/pong kept flowing). Cause:
`AAWire.mediaConfigReady()` advertised `max_unacked=1`, making video stop-and-wait — the phone will
not send frame N+1 until it sees the ACK for N. Over the fire-and-forget box relay one delayed ACK
wedged the channel; low-latency adb-TCP never tripped it. Fix (macOS host; the `host/aa-headunit` harness still sends `max_unacked = 1`): `max_unacked` 1 → 64, and send the
`mediaAck` on receipt before decode work. Window scaling confirmed the mechanism (1 → stall at 3690
frames, 8 → 4140, 64 → no stall).

**Mid-session pixelation.** The phone's keyframe cadence follows **the protocol version the head unit
REQUESTS**: `key_frame_interval_wireless = 60` s below 6.0, `key_frame_interval_ackless = 2` s at 6.0+.
At 1.7 the phone emits an IDR once a minute, and the protocol has no keyframe request at all, so one
shed P-frame visibly persists. 6.1 is the default request (`AA_PROTO=1.7` reproduces the 60 s cadence); at 6.1 IDRs land every ~60 frames instead of at frame
#1801. Not a codec problem — switching to H.265 would not have fixed it.

**Refuted:** unACKed audio as the root cause of recurring teardowns. Disproved by experiment in
the same session: AA flow control is per-channel, and audio, the one channel not ACKed, runs
indefinitely. Audio ACK conformance is still open (§3) but was not the cause.

### 3. Open items

- **`CT_SETTIME` ack unhandled in the app** — `unhandled frame ch=0x0 op=0x5 len=10` once per SUBSCRIBE;
  parse it in `OCBMClient` (status byte) and log clock-set success/failure. Cosmetic.
- **Guidance-sink micro-underruns** — prime the guidance/system sinks with ~40–60 ms before starting
  playback (baseline above, measured at the former 16 kHz declaration: 6–9 ms dry gaps at up to 8/s
  during prompts; voice-class AA streams are still arrival-paced). App-side, `Audio/AudioPlayer.swift`.
- **Audio ACK conformance** — per-channel session ids for the audio sinks. Applies only when the phone answers protocol < 6.0: at 6.0+ no media acks are sent (`AASession` `mediaAcksEnabled`).
- **Driving status needs a real signal** — vehicle speed or parking brake; the box sources neither, so
  the sensor channel declares unrestricted (see "Driving status" under §1).
- **D-Pad focus** — all four directions are delivered exactly (sent 18/16/16/14, gearhead received
  keycode 19/21/20/22 with the same counts), but gearhead's own focus ring moves inconsistently,
  jumps to the sidebar and sometimes disappears. Not a defect on our side. `AA_NO_TOUCH=1` (declare
  keycodes, no `touch_screen_config`, DHU's `rotary.ini` shape) was tested on the theory that a head
  unit with a touchscreen gets focus navigation second-class: no improvement, so the lever stays
  env-gated and OFF alongside `AA_SKIP_AUDIO_ACK` / `AA_EDGE_CLAMP_BUG` / `AA_LEGACY_VIDEO`.
- **`AA/AATLS.swift` still logs via `NSLog`** (cipher / peer-issuer lines), which `FileLogger` filters out
  by subsystem; route it through `AASession.osLog` like the rest (2026-09-04).
- **Wireless AA** — end-to-end on device 2026-09-04 (HFP hands-free link → phone-initiated bootstrap → AP →
  pump); see [`03_WIRELESS.md`](03_WIRELESS.md) §1 for the measured run and the two open nits.
- **Transport backpressure** for the AA path.
- **Footprint** — the box side is the wired AOAP switch and pump plus the wireless TCP listener, both
  in `aa-bridge`, and the wireless Bluetooth bootstrap (`aa-wireless`, linked into `btd`: `btd` grew
  575,448 to 599,264 B, measured 2026-09-01; see [`03_WIRELESS.md`](03_WIRELESS.md) §Footprint).
  Confirm against the rootfs budget (`../ops/00_BUILD_AND_DEPLOY.md`).

