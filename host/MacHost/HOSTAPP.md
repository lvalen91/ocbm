# MacHost — the macOS host app (A/V verification milestone)

MacHost is a macOS **phone-projection host**, not only a CarPlay host. It carries two transports:

- **CarPlay over OCBM** — this document is the record of its first A/V milestone.
- **Android Auto** — a full client in `carlink_macOS/AA/` (~3.4 kLOC — `AASession`, `AATLS`, `AAWire`,
  `AACapability`, `AAMetadata`), instantiated in `AppDelegate.setupDevice()` and switched at runtime
  (`ControlsBridge.shared.isAndroidAuto`, `CarPlayView.isAndroidAuto`). Documented in
  `docs/androidauto/`; unaffected by anything below.

MacHost reimplements `carlink_macOS` (the original riddlebox-firmware CCPA host app, "Carlink macOS",
built against the stock **Carlinkit riddlebox firmware**) on OCBM firmware, in `ocbm/host/MacHost/`.
Milestone goal: **real pixels on screen + audio playing**, proving the committed OCBM forward-encrypted
A/V wire works with an actual app (not just the Rust `ocbm-host avdec` frame-counter).

### Naming

| Item | Name |
|---|---|
| Wrapper folder | `MacHost/` (renamed from `CarPlayHost/` on 2026-09-08) |
| Xcode project, target, source dir | `carlink_macOS` (legacy name, deliberately unchanged) |
| Shipped display name | `Carlink` |

Rename rationale: `CarPlayHost` named one of two transports; "Carlink macOS" names the predecessor
app; a brand + platform name would not distinguish MacHost from its sibling host apps in the same
`ocbm/` project. `MacHost/` states platform + role, with OCBM implied by the tree. Only the wrapper
folder and references to it changed; the build did not.

Verified after the rename: Swift harness `tests/run_tests.sh` 1413 passed / 0 failed;
`carplay-iap2-core`'s cross-language contract test `metadata::tests::host_app_reads_every_emitted_key`
(which reads `App/MetadataWindow.swift` by path) passes; `tools/proto_check.py` resolves
`OCBM/OCBMFraming.swift` and reports OK.

## Architecture: what's reused vs replaced

The original app spoke the riddlebox protocol (magic `0x55AA55AA`, `AdapterProtocol`/`MessageTypes`)
and unwrapped the vendor session token using the AES parameters the accessory protocol defines for the
host. In the committed OCBM model the **box forwards ENCRYPTED A/V and hands the per-stream ChaCha20
key over OCBM**; the host decrypts.

**REUSE (unchanged / lightly adapted):**
- `USB/USBDeviceManager.swift` + `USB/USBTransport.swift` — legacy-IOKit claim of the CCPA device + bulk
  pipe I/O with stall recovery. Repointed to the OCBM accessory PID (`0x1314:0x2d00`), with raw bulk
  read/write exposed (see Wiring status).
- `Video/VideoDecoder.swift` (renamed from `H264Decoder.swift`, rewritten for the macOS-26 render
  model) — decode (H.264 + HEVC) rendered via `AVSampleBufferRenderSynchronizer` +
  `AVSampleBufferVideoRenderer.Receiver` (no `VTDecompressionSession`); bounded decode + enqueue FIFOs
  (`AVCCFastPath.FrameFIFO`, depth 3, non-blocking, IDR-protecting — V5, 2026-09-03; replaced the
  depth-1 latest-wins slots), drained on a dedicated serial `renderQueue` that owns the `Receiver`. The
  frame path never touches the main thread (V6). One instance per video lane (main + alt/cluster).
- `App/CarPlayView.swift` — the `AVSampleBufferDisplayLayer` host NSView (render surface).
- `Audio/AudioPlayer.swift` — media audio playback.
- App shell: `main.swift`, `App/AppDelegate.swift`, `App/MainWindowController.swift`.

**REPLACE (new, in `OCBM/`):**
- `OCBM/OCBMFraming.swift` — OCBM v1 16-byte framing + cursor-based `OCBMReassembler` (port of the
  hardened Rust `ocbm-proto`, resyncs on magic+hcheck).
- `OCBM/OCBMAVDecrypt.swift` — the A/V seam reassembler + ChaCha20-Poly1305 decrypt via CryptoKit
  `ChaChaPoly` (exact port of the validated `avdec`/`receiver_core` crypto: video nonce
  `[0,0,0,0]‖counter_le64` + 128-B-header AAD; audio packet-trailing-8 nonce + `pkt[4..12]` AAD).
  Seam framing:
  - VIDEO lanes (main + alt): `[u32 BE len][SEAM_MAGIC 4B][marker][payload]`; a frame record is
    `[0x01][seq 8B LE][hdr 128B][body]`. The magic is the resync anchor (`resyncVideoToMagic`); `seq`
    is both the ChaCha counter and the gap detector that fires `requestKeyframe()`.
  - AUDIO lane: `[u32 BE len][marker][payload]` at this milestone (framing corrected 2026-08-16). The
    audio seam carries `SEAM_MAGIC` since 2026-09-03 (docs/carplay/06_AV_PIPELINE.md, audio §2).
- `OCBM/OCBMClient.swift` — the host session controller: HELLO → **SUBSCRIBE** (commands box
  IDLE→projection→ARM) → ~1 Hz HEARTBEAT → STOP; routes CH_VIDEO/CH_MEDIA_AUDIO to the decrypt layer.

**DROP for this milestone:** `Protocol/*` (riddlebox), `Protocol/SessionTokenDecryptor.swift`
(AES token), `Audio/MicCapture.swift`, `App/CallManager.swift`, `Audio/NowPlayingManager.swift`,
`Protocol/IAP2CallStateDecoder.swift`. Touch input was a later milestone (uplink).

Current state (2026-08-16): `Protocol/` (with `SessionTokenDecryptor` and `IAP2CallStateDecoder`),
`App/CallManager.swift` and `Audio/NowPlayingManager.swift` are deleted. `Audio/MicCapture.swift` was
kept: it is the Siri/telephony mic uplink, instantiated in the OCBM path (see Wiring status).

## Data flow

```
iPhone → box (airplayd fwd-enc) → OCBM CH_VIDEO/CH_ALT_VIDEO/CH_MEDIA_AUDIO/CH_ALT_AUDIO (encrypted + key)
      → USB bulk → USBTransport(raw, demux-only) → OCBMClient → OCBMReassembler → by channel
      → OCBMAVDecrypt: per-lane serial decrypt queue (video / altVideo / audio), ChaCha20-Poly1305
      → { avcC/hvcC config, AVCC video frames, audio AUs }
      → main VideoDecoder + alt/cluster VideoDecoder → AVSampleBufferVideoRenderer.Receiver   +   AudioPlayer
```

## Wiring status

**Done in code (milestone pass):**
- `USBTransport` — raw-bulk mode (`rawReadHandler` skips the `0x55AA55AA` reframing) + `writeBulkRaw`;
  conforms to **`RawBulkTransport`**.
- `USB/USBDeviceManager.swift` — `0x1314:0x2d00` (OCBM accessory) added to `kSupportedDevices`. Endpoint
  discovery (bulk IN/OUT by direction) works for it unchanged.
- `OCBM/OCBMAVBridge.swift` — the decoder feed: parses the plaintext **avcC** for SPS/PPS, converts each
  decrypted **AVCC** access unit to **Annex-B** (prepending SPS/PPS on keyframes), and feeds the reused
  `VideoDecoder`; audio → `AudioPlayer.feedMediaPCM`.
- `Audio/AudioPlayer.swift` — `feedMediaPCM(_:)` (48 kHz/16/stereo LPCM, skips the riddlebox header).
- `App/AppDelegate.swift` — `setupDevice()` builds the OCBM chain (`OCBMAVBridge` + `OCBMClient`) instead
  of the riddlebox `AdapterProtocol`; `client.connect()` sends HELLO → SUBSCRIBE → heartbeat.
  `endSession()` tears the OCBM client down.

**Remaining at the milestone (Xcode, against the live box) — both since done:**
1. **Add the `OCBM/` group to the Xcode target** (drag the `OCBM/` folder into the project navigator →
   check the target, or Build Phases → Compile Sources). Until then SourceKit showed "cannot find
   OCBM…". CryptoKit is a system framework (no linking needed).
   **Done:** the `OCBM/` group and every file in it are in `carlink_macOS.xcodeproj/project.pbxproj` —
   PBXGroup `OCBM` (`OCBMFraming`, `OCBMAVDecrypt`, `OCBMClient`, `OCBMSessionCoordinator`,
   `OCBMControlRelay`, `OCBMAVBridge`, `AirPlaySetupSession`, `StreamMetrics`, `ConfigIntegrity`,
   `SessionFailureTracker`, `SessionState`, `InputSequencing`, `DataStreamRelay`, `RouteGuidanceModel`,
   `NowPlayingArtwork`, `PhonesModel`), each with its own Sources build-phase entry. Current app features
   (Phones pane, bench control socket, settings): `docs/host/00_MACOS_HOST_APP.md`.
2. **Build + run** with the box powered (boots to IDLE, supervisor waiting) + iPhone connected. On launch
   the app claims `0x1314:0x2d00`, and `client.connect()` SUBSCRIBEs → the box projects → frames render.
   **Done:** see Verify.

**Input and legacy paths (current):**
- At this milestone (2026-07-09) the `AdapterProtocolDelegate` / touch handlers were inert (no `adapter` created).
  That legacy path is removed (no `.swift` file contains it, 2026-08-01); touch rides `CarPlayView` →
  `OCBMClient.sendTouch` → `CH_INPUT`.
- Mic (2026-08-16): `AppDelegate.setupDevice()` builds a `MicCapture`, feeds `client.sendMicPCM`, and
  starts/stops it from `client.onUplinkGate` — the box's type-100 `input` SETUP gate (Siri/telephony),
  at the box-negotiated rate/channels. The file is in the Xcode target.
- `CallManager` and `NowPlayingManager` are deleted; neither file exists.

### Host AAC-ELD microphone encoding (2026-11-28)

- **Request:** on an adapter advertising `CAP_MIC_HOST_ELD`, a Mac with a compatible AudioToolbox
  encoder adds `mic_host_eld: true` to `CT_SUBSCRIBE`.
- **Toggle:** Settings ▸ Vehicle ▸ Audio ▸ "Encode mic on this Mac" (default on, `hostMicEldEnabled`).
  Off: the app never requests the mode and the adapter encodes the PCM uplink. Committed with Save like
  the other settings; Save re-subscribes, so it applies to the connected adapter.
- **Encoder selection:** hardware encoders first, then Apple software. The app validates the exact
  iPhone-compatible configuration (16 kHz mono, 480 samples per frame, 48 kb/s, ASC `f8f03000`) before
  requesting the mode.
- **Wire:** on an encoded wireless CarPlay input gate, the app sends one raw access unit per `CH_MIC`
  frame with the gate generation prepended. The adapter owns RTP packetization and timing. Legacy PCM
  and HFP mSBC gates keep their existing formats.
- **Pacing:** the host spaces USB access units 30 ms apart and holds up to six to absorb capture
  batching.
- **Logging:** encoder backend, gate generation, queue drops, and USB write timing.

### Inject a known clip on the bench

1. Launch the Debug build with `CARLINK_DEBUG_MIC_WAV` set to the absolute path of a 1–20 second,
   16 kHz mono PCM16 WAV. Set `CARLINK_CTRL_PORT=8765` to enable the localhost control socket.
2. With wireless CarPlay active, run `printf 'siri\n' | nc 127.0.0.1 8765`. Each host AAC-ELD
   microphone gate plays the clip locally through the same encoder and USB pacer used by the live
   microphone. A gate that does not negotiate host encoding leaves the debug mic idle.
3. For a host-side comparison, also set `CARLINK_DEBUG_MIC_AU_OUT` at launch to a new absolute path.
   The app writes repeated `[length u16 LE][raw AAC-ELD access unit]` records for the fixture. The
   file remains local and contains only encoded fixture audio. The adapter's separate capture, when
   armed, uses the synthetic flag to distinguish fixture frames.

The Debug control socket has a single `siri` verb that sends a complete press (button down, then
up). It takes no `down`/`up` argument: `siri down` and `siri up` each also send a full press. The
socket cannot send the CarPlay Siri button-down and button-up events separately.

## Verify — DONE (2026-07-09, live box + iPhone)

Confirmed end-to-end: **CarPlay video renders + media audio plays correctly**, box and app agreeing.
- Box: SUBSCRIBE → projection → `[sup] ARMED` → pair-verify OK → `fwd-enc: handed video/media key to seam`.
- App (FileLogger, subsystem `com.carlink.ocbm`): `received video key` → `H264 Format updated from SPS/PPS`
  → decrypt tally `video ok=… fail=0, audio ok=… fail=0` (both climb, **0 failures**).

**Audio endianness fix (the "static" bug):** wired CarPlay media PCM is 16-bit **big-endian** (network
byte order). `feedMediaPCM` copied it into a host-endian (LE) `int16ChannelData` buffer, byte-swapping
every sample → white-noise static. Fix: swap BE→host on copy (`AudioPlayer.feedMediaPCM`). Analysis:
`WIRED_AUDIO_ROOT_CAUSE.md`, outside the repo in the archived `ncm_carplayd` tree's `research/`
(BE Δ/amp≈0.03 clean vs LE≈1.30 static). Decrypt was never at fault: audio always ran 0-fail; only
playback interpretation was wrong.

**Logging:** OCBM loggers use subsystem `com.carlink.ocbm`, so the `FileLogger` (`OSLogStore`, captures
`com.carlink.*`) persists them to the app's log directory (`Library/Logs/Carlink/`). The 1 Hz heartbeat
emits a tally line only when the counts change (no idle flood).

**Resolution:** the box advertises the negotiated dimensions — default **1920×720**, up to **4K@60
(3840×2160)** hardware-validated (docs/carplay/06_AV_PIPELINE.md). The box reads `/tmp/carplay_cfg.yaml`
(carplayd), so 1920×720 is the fallback default, not a hardcode. Per
docs/carplay/04_CAPABILITIES_AND_CONFIG.md that box-side default is interim: the target state is the box
holding IDLE until the app pushes config, with no defaults of its own. The app's own display/window menu
(e.g. 1280×720) is a separate scaler.

## Notes
- **HEVC — DONE (2026-08-16):** the fwd-enc forwarding path is codec-agnostic. `OCBMAVBridge` pulls the
  `hvcC` box out of the box's video config (VPS/SPS/PPS + `lenSizeMinusOne`) and `VideoDecoder`'s
  `.hevc` case builds the format description from it. The box's HEVC-specific part is the ADVERTISEMENT gates
  (`hevcInfo` in `/info` + `enabledFeatures:["hevc"]`), armed per connection from the app-pushed
  `enablesHEVC` (`levers::set_hevc(vc.accessory_config.enables_hevc)`). The app's stored default for
  that toggle is **ON** (`SettingsWindow`: `b("enablesHEVC", true)`); only the app-less / parse-failure
  path clears it to the H.264 behaviour.
- **Input uplink** (touch → iPhone) was out of this milestone's scope. Implemented 2026-07-25 (task #20): touch
  rides `CarPlayView` touch handlers → `OCBMClient.sendTouch` → `CH_INPUT` (see Wiring status).
- The ChaCha crypto is confirmed byte-for-byte against Apple's CarPlaySDK (see the hardening pass), so a
  decrypt failure here means a framing/key-plumbing bug in the Swift port, not a crypto mismatch.
