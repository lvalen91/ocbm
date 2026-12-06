# CarlinkAndroid

Android Automotive OS (AAOS) head-unit host app for the CPC200-CCPA adapter (and C2Air) running the complete OCBM set. It claims the adapter over USB, decrypts and renders the forwarded CarPlay or Android Auto stream, and returns touch, key, microphone and metadata traffic. Module `:app`, applicationId `zeno.carlink.ocbm`.

## Projection matrix

"Code" = implemented in `:app`. "Verified" = observed in runtime logs of the 2026-12-06 session ([docs/test-results.md](docs/test-results.md)). Anything not marked verified is untested.

| Protocol | Transport | Code | Verified |
|---|---|---|---|
| CarPlay | Wireless | Yes | Yes (environments A and B) |
| CarPlay | Wired | Yes | No. iPhone cabled to the adapter produced box event `PHONE_PRESENT` only; no session started (environment A). Cause unverified, box side |
| Android Auto | Wireless | Yes | Yes (environments A and B, Pixel 10) |
| Android Auto | Wired | Yes | No (not tested) |

Verified details:

| Item | Result |
|---|---|
| Adapter link | Interface 0 class 0xff, IN 0x81, OUT 0x01, max packet 512; `CT_HELLO_ACK v1 caps=0x1ff mode=PROJECTION`; no AOA handshake |
| Wireless CarPlay video | HEVC (A); H.264 3840x1320 (B) |
| Wireless CarPlay audio | AAC-LC 48 kHz 2 channels (A and B) |
| Wireless Android Auto | VERSION 6.1 sent / 6.2 received; TLS 1.2 `ECDHE_RSA_AES_128_GCM`; service discovery 2560x1440 H.265 (A), 1920x1080 H.264 (B); touch delivered |
| Touch | Verified in Android Auto and CarPlay |
| Display-mode rebuild | Old manager released off the main thread (175 ms, B, wireless CarPlay); release order kept |
| Android Auto link watchdog | Last frame hidden 3 s after box data stops (B, Pixel 10 disconnect); no false trigger at 1 Hz phone pings. Visual check and resume path unverified |

## Tested environments

| Id | Platform | Display | Video decoders |
|---|---|---|---|
| A | Android Studio AAOS 15 emulator (API 35), adapter by USB passthrough | 2400x788 | H.264 and HEVC (goldfish) |
| B | GM AAOS 14 VM (VCUUM-470.3), adapter by USB passthrough | 3950x1320 | `c2.qti.avc.decoder` only; no HEVC decoder exposed |

Phones: iPhone (CarPlay), Pixel 10 (Android Auto). No other hardware is claimed.

## Requirements

| Item | Value |
|---|---|
| Target OS | AAOS, API 32 or newer (`minSdk` 32; `targetSdk` 36) |
| Adapter | CPC200-CCPA with the complete OCBM set (USB 0x1314:0x2d00), or C2Air (0x1f3a:0xace2). See [adapter requirements](../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#projection-support-and-hardware-requirements) |
| Build | JDK 17, Android SDK (`compileSdk` 37), Gradle wrapper 9.6.1 |
| Android Auto | `headunit.crt` and `headunit.key` in `$AA_CERT_DIR` or `host/aa-headunit/certs` at build time; without them the app reports `android_auto: false` to the box |

## Build and install

```sh
export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
cd host/CarlinkAndroid
./gradlew :app:assembleSideloadDebug
adb install -r -g <buildRoot>/app/outputs/apk/sideload/debug/app-sideload-debug.apk
```

`<buildRoot>` is `$OCBM_CACHE/gradle-builds/carlink-android-ocbm`, or `${TMPDIR:-/tmp}/ocbm-cache/gradle-builds/carlink-android-ocbm` when `OCBM_CACHE` is unset (see `build.gradle.kts`).

On a GM VM where `adb install` is gated ("GM Secure ADB client required"), push the APK to `/data/local/tmp` and run `pm install -r -g` from a root shell over SSH. Checks and test commands: [docs/build-and-test.md](docs/build-and-test.md).

## Usage

1. Launch "Carlink"; grant the USB permission for the adapter and microphone access.
2. Pair the phone with the adapter over Bluetooth. Wireless CarPlay or Android Auto then starts; the dashboard hides once video renders.
3. During a session: the CarPlay home-screen "Carlink" tile, or Android Auto Exit, opens the dashboard; "Return to ..." or Back resumes the projection.
4. Dashboard: Adapter (restart wireless, reboot, disconnect), App Control (display mode, safe area, reset decoder, close), Reset Connection, known-devices list. Details: [docs/ui-and-controls.md](docs/ui-and-controls.md).

## Screenshots

All four images are captured from a VM window titled `silverado_ev (CHEVROLET_12)`.

| Android Auto | Caption |
|---|---|
| ![Android Auto with system bar](screenshots/ocbm_carlink-AA.png) | Android Auto projection (Google Maps and a media card) with the vehicle system bar visible above it |
| ![Android Auto, cutout](screenshots/ocbm_carlink-AA_cutout.png) | Android Auto projection inset from the panel's curved edge, wallpaper outside it, no system bar |

| Apple CarPlay | Caption |
|---|---|
| ![CarPlay home, cutout](screenshots/ocbm_carlink-CP_cutout.png) | CarPlay home screen (Phone, Music, Maps, Messages, Now Playing, Siri, Carlink, Podcasts, Calendar, Settings) with the dock on the left |
| ![CarPlay home, cutout adjusted](screenshots/ocbm_carlink-CP_cutout_adjusted.png) | CarPlay home screen with a different icon-grid and dock placement (file name: `cutout_adjusted`) |

## Technical documents

| Document | Content |
|---|---|
| [docs/architecture.md](docs/architecture.md) | Modules, USB transport, OCBM framing and channels, session bring-up, A/V seam, pushed config, display geometry |
| [docs/av-matrix.md](docs/av-matrix.md) | Projection matrix, video and audio routing, codecs, microphone uplink, metadata |
| [docs/android-auto.md](docs/android-auto.md) | Android Auto engine: split with the box, credential, video tiers, audio, input, host UI |
| [docs/ui-and-controls.md](docs/ui-and-controls.md) | Dashboard, popups, display modes, safe area, clean-slate reset, MGMT verbs, voice, media keys |
| [docs/known-devices.md](docs/known-devices.md) | Known-device history, merge, Remove semantics, implemented and missing parts |
| [docs/build-and-test.md](docs/build-and-test.md) | Requirements, build, install, checks, unit-test areas |
| [docs/test-results.md](docs/test-results.md) | 2026-12-06 results and open items |
| [Protocol](../../docs/ocbm/00_PROTOCOL.md) | OCBM wire protocol (authority) |
| [Android and AAOS host notes](../../docs/host/01_ANDROID_AND_AAOS.md) | GM USB admission gate, USB permission handling |
| [Open items](../../docs/ops/04_OPEN_ITEMS.md) | Box-side open items |

## Known limitations

| Limitation | Detail |
|---|---|
| Wired CarPlay | No session in the 2026-12-06 test; cause unverified |
| Wired Android Auto | Not tested |
| Phone disconnect | "Disconnect Phone" is disabled: OCBM defines no phone-disconnect verb |
| Preferred device | Stored by the app, never set by the UI; the box has no verb to honor it ([docs/known-devices.md](docs/known-devices.md)) |
| Display mode change | Rebuilds the session; recovery about 30 s in both environments |
| Safe area | Cutout and rounded-corner geometry is applied at session start; no mid-session update |
| Cluster / alternate video | `CH_ALT_VIDEO` is counted, not decoded |
| Opus | Not decoded |
| `CH_MGMT` | Concurrent calls can consume each other's ACK (no lock) |
| Open items | Android Auto audio focus / `MEDIA_PAUSE` at audio start; USB read saturation (20.5% and 7.7% in two environment B sessions); audio underruns at first CarPlay audio start (A); Android Auto session ended by phone BYEBYE after 74 s (A). See [docs/test-results.md](docs/test-results.md) |
| Unverified on device | Call notification card, navigation app focus, wired microphone and HFP/mSBC paths, Siri key routes on GM units |
