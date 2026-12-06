# Build, install and test

## Requirements

| Item | Value (source) |
|---|---|
| JDK | 17 (`compileOptions` 17); Android Studio's bundled JBR works |
| Gradle | Wrapper 9.6.1; AGP 9.2.1; Kotlin Compose plugin 2.3.10 (`gradle-wrapper.properties`, `build.gradle.kts`) |
| Android SDK | `compileSdk` 37; `sdk.dir` in `local.properties` |
| Device | Android Automotive OS, API 32 or newer (`minSdk` 32); `android.hardware.type.automotive` required by the manifest |
| Adapter | CPC200-CCPA with the complete OCBM set (0x1314:0x2d00) or C2Air (0x1f3a:0xace2); requirements: [`../../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md`](../../../docs/ocbm/01_ROLES_AND_MFI_SOURCE.md#projection-support-and-hardware-requirements) |
| Android Auto | Head-unit credential `headunit.crt` and `headunit.key` in `$AA_CERT_DIR` or `host/aa-headunit/certs` at build time (gitignored); without it Android Auto is disabled in the pushed config |

## Build

```sh
export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
cd host/CarlinkAndroid
./gradlew :app:assembleSideloadDebug
```

Build output is redirected out of the source tree (root `build.gradle.kts`): `$OCBM_CACHE/gradle-builds/carlink-android-ocbm/<module>`, or `${TMPDIR:-/tmp}/ocbm-cache/gradle-builds/carlink-android-ocbm/<module>` when `OCBM_CACHE` is unset; override with `-Pcarlink.buildRoot=<dir>`.

APK: `<buildRoot>/app/outputs/apk/sideload/debug/app-sideload-debug.apk`.

## Install

| Target | Command |
|---|---|
| Emulator or device with unrestricted adb | `adb install -r -g <apk>` |
| GM AAOS VM where adb install is gated ("GM Secure ADB client required") | Push the APK to `/data/local/tmp` and run `pm install -r -g /data/local/tmp/<apk name>` from a root shell reached over SSH |

On GM builds the USB device must be admitted before any app sees it, and the USB permission handling is platform-specific: [`../../../docs/host/01_ANDROID_AND_AAOS.md`](../../../docs/host/01_ANDROID_AND_AAOS.md).

## Checks

```sh
./gradlew :app:testSideloadDebugUnitTest   # JVM unit tests
./gradlew :app:ktlintCheck :app:detekt     # style and static analysis
python3 ../../tools/proto_check.py         # app constants vs crates/ocbm-proto (from host/CarlinkAndroid)
```

`detekt` uses `detekt-baseline.xml`; lint uses `app/lint-baseline.xml`.

Unit-test areas (`app/src/test/kotlin/com/carlink`):

| Area | Suites |
|---|---|
| OCBM framing, client, config | `OcbmFramingTest`, `OcbmClientTest`, `OcbmShellInputTest`, `OcbmMicUplinkTest`, `VehicleConfigYamlTest`, `BinaryPlistTest`, `UsbBulkTransportC2AirTest` |
| Seams | `SeamTest`, `AudioSeamPlainTest`, `MetadataSeamTest`, `VideoSeamAttachTest` |
| Audio/video | `AudioDecodersTest`, `AudioFocusPolicyTest`, `ResumeRampTest`, `VideoCodecsTest`, `MediaCodecAacDecoderTest`, `AudioRingBufferTest` |
| Mic, telephony | `MicProfileTest`, `MicUplinkCodecTest`, `MsbcCodecTest`, `MsbcFramerTest`, `CallRosterTest`, `CallNotificationHostTest` |
| Android Auto | `AaWireTest`, `AaLinkWatchdogTest` |
| Session, UI, devices | `CleanSlateResetTest`, `DisplayProfileTest`, `DashboardLayoutTest`, `KnownDevicesTest`, `KnownDeviceStoreTest`, `MediaKeyDecoderTest`, `MetadataCoalescerTest`, `TrackMetadataTest`, `UsbAdapterPlayerTest`, `VoiceKeysTest` |

Not unit-testable (need a real `AudioRecord`, codec or USB device): microphone capture loop, `tryRecreateAudioRecord`, decoder behavior, USB throughput.

## Basic usage on a device

1. Install the APK, launch "Carlink", grant the USB permission for the adapter and `RECORD_AUDIO`.
2. Dashboard status line shows the adapter and box state (`PROJ_MODE`, `BOX_HEALTH`).
3. Pair the phone over Bluetooth with the adapter; wireless CarPlay or Android Auto starts by itself. The dashboard hides when video is rendered.
4. To reach the dashboard during a session: CarPlay home-screen "Carlink" tile; Android Auto Exit.

## Log collection

The app logs to logcat under tag `CARLINK` (app) and `NETPROBE` (OCBM link). Example: `adb logcat -s CARLINK NETPROBE`. There is no file sink or in-app log view.
