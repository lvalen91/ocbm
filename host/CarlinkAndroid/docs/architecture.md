# Architecture

Scope: `:app` (applicationId `zeno.carlink.ocbm`). Protocol authority: [`../../../docs/ocbm/00_PROTOCOL.md`](../../../docs/ocbm/00_PROTOCOL.md) and `crates/ocbm-proto/src/lib.rs`. `OcbmProto.kt` is the app's copy of the constants.

## Gradle modules

| Module | Role |
|---|---|
| `:app` | Host app. OCBM over USB bulk to the adapter. `minSdk` 32, `targetSdk` 36, `compileSdk` 37, `versionName` 0.1.0-ocbm, single flavor `sideload`. |
| `:projection` | Separate system-app arrangement: consumes the seam bytes from a loopback TCP listener (`SeamListener.kt`). Not part of `:app`. |
| `:car-system-stubs` | Compile-only `android.car` signature-permission declarations, used by `:projection` only. |
| `:usbhandler` | Standalone USB-permission proof app; shares no identity with `:app`. |

`:app` declares `android.hardware.type.automotive` as required, `android.hardware.usb.host` as not required, and `android.car` as an optional library (`useLibrary`, compile-only). All `android.car` use is guarded (`DriveStateMonitor`, `AppFocusClaimer`). `:app` requests no `android.car.permission.*`.

## Package map (`app/src/main/kotlin/com/carlink`)

| Package | Content |
|---|---|
| root | `MainActivity` (window, display mode, session rebuild), `CarlinkManager` (session owner), `CleanSlateReset` |
| `ocbm` | `UsbBulkTransport`, `OcbmFraming`, `OcbmProto`, `OcbmClient`, `OcbmAvLanes`, `VehicleConfigYaml`, `OemIcon`, `BinaryPlist`, `HostInstanceNonce` |
| `ocbm/seam` | `VideoSeam`, `AudioSeam`, `MetadataSeam`, `SeamCrypto`, `SeamPipe`, `VoiceTag` |
| `av` | `VideoRenderer`, `VideoCodecs`, `MediaAudioPlayer`, `VoiceRouter`, `AudioDecoder`, `AudioFocusPolicy`, `ResumeRamp` |
| `aa` | Android Auto head-unit engine (see [android-auto.md](android-auto.md)) |
| `audio`, `telephony` | Microphone capture and uplink; mSBC codec and framer |
| `media` | MediaSession / MediaBrowserService, metadata mapping and coalescing |
| `voice`, `car`, `callui` | Assistant role services and key mapping; drive-state and app-focus; call notification |
| `device` | Known-device store and merge (see [known-devices.md](known-devices.md)) |
| `ui`, `util` | Compose dashboard, dialogs, display detection (`WindowMetricsCompat`) |

## USB transport

| Item | Value (source) |
|---|---|
| Accepted identities | 0x1314:0x2d00 (OCBM CPC200-CCPA), 0x1f3a:0xace2 (OCBM C2Air) (`UsbBulkTransport.isOcbmAccessory`); `usb_device_filter.xml` also lists stock-firmware ids 0x1314:0x1520/0x1521 and 0x08e4:0x01c0 |
| Interface | First interface exposing one bulk IN and one bulk OUT endpoint; claimed by walking the interface list |
| Observed on the adapter | Interface 0 class 0xff, IN 0x81, OUT 0x01, max packet 512 (runtime log, 2026-12-06) |
| Handshake | None. Raw byte pipe; no AOA control requests |
| Read | `bulkTransfer`, 16384-byte buffer, 250 ms timeout; `UsbRequest` queue when AA reads are active (65536-byte requests) |
| Stall handling | `CLEAR_FEATURE(ENDPOINT_HALT)` before declaring an endpoint dead |
| C2Air OUT pacing | Present in code, disabled (`C2AIR_PACE_ENABLED = false`) |
| Counter | `saturatedReads` increments when a read batch fills its request capacity |

## OCBM framing

All fields little-endian. Header 16 bytes; `MAX_PAYLOAD` 65536.

| Offset | Size | Field |
|---|---|---|
| 0 | 4 | magic `0x4F43424D` (wire bytes 4D 42 43 4F) |
| 4 | 4 | payload length |
| 8 | 2 | channel |
| 10 | 1 | flags (bit0 SOM, bit1 EOM) |
| 11 | 1 | hcheck: XOR of bytes 0..10 |
| 12 | 4 | seq (debug only; outside hcheck) |

No payload checksum. Every frame sent by the app is SOM|EOM (`F_BOTH`).

## Channels used

| Channel | Id | Use in `:app` |
|---|---|---|
| `CH_CTRL` | 0x0000 | HELLO/HELLO_ACK, SUBSCRIBE, STOP, HEARTBEAT, box events, UPLINK gate, RADIO, PAIR_CONFIRM |
| `CH_MFI` | 0x0001 | MFi create-signature / certificate requests |
| `CH_IP` | 0x0010 | Android Auto byte stream (`IP_OPEN 127.0.0.1:5277`) |
| `CH_VIDEO` | 0x0020 | Forward-encrypted video (seam) |
| `CH_MEDIA_AUDIO`, `CH_ALT_AUDIO` | 0x0021, 0x0022 | Forward-encrypted audio (seam) |
| `CH_METADATA` | 0x0023 | `META_CMD`, `META_JSON`, `META_ARTWORK`, `META_CORNERMASK` |
| `CH_ALT_VIDEO` | 0x0024 | Counted, not decoded |
| `CH_INPUT` | 0x0030 | Touch, keyframe request, media buttons, commands, nav, telephony |
| `CH_MIC` | 0x0031 | Microphone PCM / mSBC uplink |
| `CH_MGMT` | 0x0040 | `MGMT_GET_INFO`, `REBOOT`, `FORGET_ALL`, `FORGET_DEVICE`, `RESTART_WIRELESS`, `ENTER_NCM` (defined; not sent by the UI) |

## Session bring-up

1. `CT_HELLO` `[0x01][version 1][host instance nonce u32 LE]`, retried until `CT_HELLO_ACK` (20 s budget).
2. `CT_HELLO_ACK`: version, capability bits, mode (PROJECTION or CONSOLE); a tail of at least 40 bytes carries the bundle id and state. Observed: `v1 caps=0x1ff mode=PROJECTION`. The app defines capability bits 0x01-0x20 and 0x40 (`CAP_AIRPLAY`).
3. `CT_SUBSCRIBE` `[0x10][YAML config]`: presence latch and configuration. `OcbmAvLanes` is created only after a successful SUBSCRIBE; A/V received earlier is counted and dropped.
4. `CT_HEARTBEAT` every 1000 ms. Box declares the host gone after 10000 ms without one (`SEV_HOST_GONE`); the client then re-subscribes with the stored config.
5. Box events handled: `CT_SESSION_EVENT` (host/phone present/absent), `CT_PROJ_MODE`, `CT_BOX_HEALTH`, `CT_BT_PHASE`, `CT_PHONE_IDENT`, `CT_PAIRING_CODE`, `CT_UPLINK`.

Host instance nonce: a per-`CarlinkManager` u32 (never 0). It lets the box tell a replacement host process from a reattach of the same one. `CleanSlateReset` rotates it.

`CT_STOP` makes the box go idle immediately. The client closes lanes before sending it and skips it on a dead pipe.

## Forward-encrypted A/V seam

The box forwards the phone's A/V frames without decrypting them and hands the host a per-stream key. The host decrypts (ChaCha20-Poly1305, `SeamCrypto`) and converts to the framing the renderers read.

| Lane | Seam | Output framing | Consumer |
|---|---|---|---|
| Video | `VideoSeam` | `[u32 BE length][Annex-B access unit]`, message cap 16 MB | `VideoRenderer` |
| Media audio | `AudioSeam` | 12-byte `VoiceTag` + access unit | `MediaAudioPlayer` |
| Voice audio | `AudioSeam` | 12-byte `VoiceTag` + access unit | `VoiceRouter` |
| Metadata | `MetadataSeam` | `(marker, payload)` callback, message cap 16 MB | `CarlinkManager.onMetadata` |

Audio seam markers: `SEAM_KEY` 0x00, `SEAM_PKT` 0x01, `SEAM_FORMAT` 0x02 `[scid u64][codec][rate u32][ch][bits][audio_type]`, `SEAM_PKT_PLAIN` 0x03 (unencrypted HFP telephony). An access unit with no preceding `SEAM_FORMAT` is dropped.

Backpressure (`SeamPipe`):

| Lane | Policy |
|---|---|
| Video | Blocking write; a full pipe stalls the OCBM read thread, which fills USB and makes the box stop reading that stream |
| Media, voice audio | Drop oldest whole message when full, so a stalled audio sink cannot stall the read thread |

`OcbmAvLanes.runConsumer` is the only way to start a consumer; the owner closes the pipe in the consumer's `finally`. The video seam holds the session key and sequence counter; its output pipe is swappable (`attach`) so a surface change does not lose the key. The decrypt nonce sequence advances on failure as well.

## Session state (`CarlinkManager`)

| State | Entered when |
|---|---|
| `DISCONNECTED` | No transport |
| `CONNECTING` | Transport claimed, no phone session |
| `DEVICE_CONNECTED` | Video key received (`onSessionKeyed`), or AA session ready |
| `STREAMING` | First `nowPlaying` metadata (`markStreamingIfFirstMedia`) |

The dashboard hides when `state == STREAMING` or `DEVICE_CONNECTED` with `videoFramesRendered() > 0`.

Projection ownership follows `CT_PROJ_MODE`:

| Mode | Id | Screen owner |
|---|---|---|
| `PM_NONE` | 0 | idle |
| `PM_WIRED_CP` / `PM_WIRELESS_CP` | 1 / 2 | CarPlay (OCBM video seam) |
| `PM_WIRED_AA` / `PM_WIRELESS_AA` | 3 / 4 | `com.carlink.aa` over `CH_IP` |

Video is an epoch: renderer, pipe and consumer thread are retired together (`retireVideoEpoch`, 1500 ms consumer join) and a new epoch requests a keyframe.

## Pushed configuration (`VehicleConfigYaml`)

Rendered from `VehicleConfigSpec` and pinned by `VehicleConfigYamlTest`. Fixed or derived values:

| Key | Value |
|---|---|
| `wifi_ap` | `true` (adapter's own radios) |
| `android_auto` | `true` only when the APK carries the AA head-unit credential (`AaTls.credentialPresent`) |
| `enablesHEVC` | Result of `VideoCodecs.probe(width, height, fps)` via `MediaCodecList.findDecoderForFormat` |
| `enablesViewAreas` | `false` (one view area) |
| `appDrivenSetup` | `false` |
| `mediaButtonsSupport`, `touchScreenSupportsMultiTouch` | `true` |
| `limitedUIConfig` | Six element flags (soft keyboard, soft phone keypad, non-music lists, music lists, Japan maps, long alerts) |
| `oemIconConfig` | Emitted only when icon images exist; icon set flattened to dominant colour plus foreground to fit the `MAX_PAYLOAD` budget (`OemIcon`) |
| `drawUIOutsideSafeArea` | `true` when the safe area is a real inset |

The SUBSCRIBE frame is limited to `MAX_PAYLOAD`.

## Display geometry

`DisplayProfile.detect` keeps three rectangles: physical panel (`maximumWindowMetrics`), app window (`currentWindowMetrics`), content area (window minus the bars the `DisplayMode` leaves visible). The content area is what SUBSCRIBE declares, what the decoder and surface are sized to, and the basis of touch normalization (0..65535).

| Rule | Value |
|---|---|
| `maxFps` | 60 if refresh rounds to 60 or more, else 30 |
| Product floor | 800x480 landscape, 480x800 portrait (by the panel's own aspect) |
| Maximum side | 3840 |
| Safe area | Panel minus the largest of cutout, waterfall and corner-arc insets; origin rounded up to even, far edges down |

`MainActivity.onConfigurationChanged` compares geometry and bar insets and calls `reinitialize()` when they differ. `reinitialize()` releases the old manager off the main thread (`CarlinkManager.releaseOffMain`: CT_STOP, thread joins, USB release) on a single process-wide teardown dispatcher, then builds a new one after the release returns. Verified on environment B (wireless CarPlay): release ran off the main thread in 175 ms, USB closed before the new manager claimed the interface ([test-results.md](test-results.md)). `configChanges` in the manifest prevents system-driven activity recreation.

## Input

| Source | Path |
|---|---|
| Touch | `MainScreen.handleTouchEvent` -> `CarlinkManager.sendMultiTouch` -> `INPUT_TOUCH`; at most 2 pointers (`MAX_CONTACTS`); a third is dropped |
| Media keys | MediaSession callback -> `MediaKeyDecoder` -> `INPUT_MEDIA_BTN` |
| Drive state | `CarUxRestrictionsManager` (`DriveStateMonitor`) -> `setLimitedUI` -> `CMD_LIMITED_UI_ON/OFF` |
| Night mode | `uiMode` -> `CMD_NIGHT_MODE` |
| Voice | See [ui-and-controls.md](ui-and-controls.md) |
