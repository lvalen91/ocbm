# Android Auto engine (`com.carlink.aa`)

Protocol background: [`../../../docs/androidauto/`](../../../docs/androidauto/00_ARCHITECTURE.md). Box-side arbitration: [`../../../docs/androidauto/02_ARBITRATION.md`](../../../docs/androidauto/02_ARBITRATION.md).

## Division of labor

| Side | Does |
|---|---|
| Box (`aa-bridge`) | Wired: AOAP pump to the phone. Wireless: BT/WiFi bring-up. Both: expose the phone's AA byte stream to the host over `CH_IP` |
| App | Android Auto head-unit protocol: version exchange, TLS, service discovery, channel setup, video/audio/input |

The app opens `CH_IP` with `IP_OPEN 127.0.0.1:5277` (`AaController.AA_BRIDGE_TARGET`). `CarlinkManager` starts the engine on `PM_WIRED_AA` / `PM_WIRELESS_AA` and stops it on any other mode. If a session ends while the box still reports an AA mode, the engine restarts after 2, 4, 8, then 10 s; the delay resets when the previous session ran longer than 30 s.

## Components

| Class | Role |
|---|---|
| `AaController` | Owns one session; video pipe and `VideoRenderer` on the shared surface, one `AudioTrack` per audio sink, mic pump, input |
| `AaSession` | Message loop: VERSION_REQUEST, encapsulated TLS, AUTH_COMPLETE, SERVICE_DISCOVERY, channel open, ping, byebye |
| `AaTls` | TLS 1.2 client engine using the head-unit credential from APK assets (`aa/headunit.crt`, `aa/headunit.key`) |
| `AaWire` | Frame and message constants. Channels: control 0, sensor 1, video 3, media audio 4, guidance audio 5, system audio 6, input 8, microphone 9. VERSION_REQUEST sent as 6.1 (`VERSION_MAJOR`/`VERSION_MINOR`) |
| `AaCapability` | What the head unit declares: video tier, frame rate, margins, audio sinks, mic, keys, driver seat |
| `AaLinkWatchdog` | Staleness detector on the inbound byte stream |

Message cap per frame 60 KiB; reassembly cap 64 MiB; session ends if `CH_IP` delivers no bytes for 15 s (`READ_STALL_S`).

## Credential

The APK carries the head-unit certificate and key only if the build found them: `copyAaCredential` copies `headunit.crt` and `headunit.key` from `$AA_CERT_DIR`, else from `host/aa-headunit/certs` (gitignored, never committed), into `aa/` in the APK assets. Without them the APK builds, `AaTls.credentialPresent` is false, the pushed config carries `android_auto: false`, and the box does not arm Android Auto.

## Video negotiation

`AaCapability.selectVideo` picks the smallest resolution tier whose panel-aspect fit contains the content area; if none does, it uses the largest tier with a decoder.

| Tier | Id | Size | Codec declared |
|---|---|---|---|
| 800x480 | 1 | 800x480 | H.264 |
| 1280x720 | 2 | 1280x720 | H.264 |
| 1920x1080 | 3 | 1920x1080 | H.264 |
| 2560x1440 | 4 | 2560x1440 | H.265 |
| 3840x2160 | 5 | 3840x2160 | H.265 |
| Portrait tiers | 6-9 | 720x1280, 1080x1920, 1440x2560, 2160x3840 | 6, 7 H.264; 8, 9 H.265 |

| Rule | Value |
|---|---|
| Frame rate | 60 fps if the panel allows 60, else 30 (only these two exist) |
| H.265 tiers | Declared only when a hardware-accelerated decoder accepts the format |
| Margins | Tier size minus the visible rectangle. The phone lays out in tier size minus margins; the host crops the margins and scales the visible rectangle to the panel |
| Touch | Sent in visible-rectangle coordinates |
| Content insets | Safe rectangle (after system bars) converted to inset distances inside the visible area, rounded inward |
| Driver seat | From `config.handDriveMode`: LEFT 2, RIGHT 1 |

## Audio and microphone

| Sink | Format | `AudioAttributes` usage |
|---|---|---|
| Media (channel 4) | PCM 48 kHz stereo | `USAGE_MEDIA` |
| Guidance (channel 5) | PCM 48 kHz mono | `USAGE_ASSISTANCE_NAVIGATION_GUIDANCE` |
| System (channel 6) | PCM 48 kHz mono | `USAGE_ASSISTANT` |
| Microphone (channel 9) | PCM 16 kHz mono, 640-byte chunks | `AudioSource.VOICE_COMMUNICATION` via the shared `MicrophoneCaptureManager` |

Audio writes are non-blocking so a stalled sink cannot hold the session thread.

## Input

| Input | Path |
|---|---|
| Touch | `AaController.touch`, same pointer list as CarPlay |
| Keys declared | Microphone 1/2, menu, home, back, phone, call end, D-pad, media play/pause/next/previous/play/pause, scroll wheel (`AaCapability.Key`) |
| Driving state | `DriveStateMonitor` -> `setDrivingRestricted` (status bits 2, 8, 16 when driving) |
| Night mode | `MainScreen` dark-theme state -> `setNightMode` |

## Host UI and video focus

| Event | Behavior |
|---|---|
| First rendered AA frame | Dashboard hides (`videoFramesRendered`) |
| Phone sends video focus NATIVE (Exit) | Dashboard shown over the session; session stays connected; last frame kept as blurred backdrop |
| Return to Android Auto / Back | Host sends unsolicited video focus PROJECTED |
| No inbound bytes for 3000 ms | `AaLinkWatchdog` marks the link stale: last frame hidden, status line "Phone not responding..."; cleared when bytes resume. Any inbound byte counts, including phone pings. Polled every 250 ms (`POLL_MS`); armed at session ready. Hard session end stays at 15 s (`READ_STALL_S`). Verified on environment B (Pixel 10, wireless): no stale event during a low-traffic session with 1 Hz phone pings; on phone disconnect the stale event fired 3 s after the last box data and the dashboard covered the stream 79 ms later. Stale-to-resumed transition not exercised ([test-results.md](test-results.md)) |

## Observed negotiation (2026-12-06 logs)

| Environment | Panel (content area) | Declared tier | Visible / margins | Decoder |
|---|---|---|---|---|
| A: AAOS 15 emulator | 2400x788 | 2560x1440 H.265 @60 | 2560x840 / 0x600 | `c2.goldfish.hevc.decoder` |
| B: GM AAOS 14 VM | 3950x1320 | 1920x1080 H.264 @60 | 1920x640 / 0x440 | `c2.qti.avc.decoder` (no HEVC decoder exposed) |

Environment B content insets (left, top, right, bottom) = 0, 57, 542, 0 (visible-video pixels). Environment B also logged a 3950x1152 panel (1920x558 visible) in an earlier session with a different display mode. VERSION_REQUEST 6.1 sent; phone reply VERSION_RESPONSE 6.2 in both environments. Remaining runtime results: [test-results.md](test-results.md). Wired Android Auto has not been tested with this app.
