# gm_ccpa

Wireless CarPlay on a 2024 Silverado, as an ordinary non-privileged Android app.

## What it is

The iPhone streams CarPlay to this app directly over the vehicle's own 5 GHz hotspot. A Carlinkit CPC200-CCPA
adapter on USB, speaking [OCBM](../../docs/README.md), has two roles: the phone's Bluetooth radio and the MFi
coprocessor. It is not the AirPlay endpoint, hosts no access point, and no media crosses it. The iPhone is
never wired to the adapter.

```
iPhone ──5 GHz vehicle hotspot──▶ this app (AirPlay accessory on br0, :7011)
   └────Bluetooth / iAP2 / MFi──▶ CCPA adapter ──USB/OCBM──▶ this app
```

The app claims the adapter over OCBM, wakes its Bluetooth stack, reconnects the known iPhone, lets the adapter do
iAP2 and MFi over Bluetooth, then hands the phone the vehicle's hotspot credentials (`0x5703`). Once the phone
joins the hotspot the app speaks the Apple protocols to it directly; MFi operations the session still needs are
relayed to the adapter over OCBM. Architecture: [`docs/04_SYSTEM_MODEL.md`](docs/04_SYSTEM_MODEL.md).

## Connection modes

A first-launch picker (also reachable later from "Adapter & logs" → "Switch connection mode") chooses between two
mutually exclusive ways the app gets Bluetooth and MFi, `zeno.gmccpa.AppMode`:

- **OCBM (default).** The picture above: a CCPA adapter on USB is the phone's Bluetooth radio and MFi
  coprocessor.
- **Radio Bluetooth, labelled "testing" in the picker (`AppMode.BT_DIRECT`, experimental).** No CCPA adapter and
  no OCBM. The app drives the GM radio's own Bluetooth directly: it opens RFCOMM/SDP listeners under the real
  iAP2 service UUIDs (CarPlay EIR marker `d31fbf50-5d57-2797-a240-41cd484388ec`, accessory
  `00000000-deca-fade-deca-deafdecacaff`) and runs a ported iAP2 accessory driver on each. MFi is performed by
  the app itself, with a bundled native signer binary (`cert` / `sign <64 hex>`; see "Mode B's native signer"
  below) instead of a relay to a box. From the Wi-Fi handoff (`0x5703`) onward Mode B asks for and uses the
  same hotspot credentials, CarPlay receiver and rendering pipeline as the default mode. In both modes the app
  raises no hotspot of its own; the user enters the radio's existing SoftAP credentials by hand.

  Device-proven: Mode B reaches a full interactive CarPlay session (video, audio, touch) with a self-generated,
  non-Apple-issued test credential. Current limitations, and why a Binder call into GM's own CarPlay service was
  tried and is not viable, are in
  [`docs/14_GM_BT_OPEN_TEST.md`](docs/14_GM_BT_OPEN_TEST.md) and the `BTD-*` rows of
  [`docs/11_HARDENING_PLAN.md`](docs/11_HARDENING_PLAN.md). Architecture: [`docs/04_SYSTEM_MODEL.md`](docs/04_SYSTEM_MODEL.md).

### Mode B's native signer

Mode B's MFi is a pluggable native binary behind a minimal CLI contract: `cert` (prints a certificate) and
`sign <64 hex chars>` (prints a 64-byte P-256 signature over that 32-byte digest). `tools/build_apk.sh` packages
whatever satisfies that contract from `app/src/main/jniLibs/<ABI>/libauthv3_sign.so` into the APK's `jniLibs`
(the one place an `untrusted_app` may execute a bundled file) if present. It is optional: its absence disables
Mode B only. No `gm_ccpa` source is tied to a specific credential; any binary satisfying the contract can be
swapped in with no code change. The signer this project builds and ships that way is
`box/software-authv3/rust-signer` (the `android-x86_64` target); see
[`../../box/software-authv3/README.md`](../../box/software-authv3/README.md). This is a self-generated,
non-Apple test identity, unrelated to the box-installed AuthV3 test signer described under "Adapter MFi source"
below, which is reached over `CH_MFI` and applies to the default (OCBM) mode only.

## Scope

- Personal reference app for the owner's own hardware (interoperability and accessory development); published to
  document the approach.
- CarPlay only. No Android Auto support, none planned. This limits the app only: the adapter it drives still carries
  the complete OCBM set, Android Auto parts included. An adapter with parts left out is an INCOMPLETE install and
  must not be distributed.
- Unprivileged: installed to `/data/app`, debug-signed, no privileged permission. Adb-granted extras, all lost on a
  full uninstall: the persistent USB grant, the optional `ASSISTANT` role (steering-wheel Voice key), the optional
  `DIALER` role plus the `carplay-call` account enable (radio keys answer ringing CarPlay calls), and `READ_LOGS`
  (no effect while whole-OS log capture is compiled out); see `docs/06_BRINGUP_RUNBOOK.md` §4, §8.1.
- Does not carry media through the adapter and does not use a cable to the phone.

## Specification

| | |
|---|---|
| Head unit | GM Info 3.7, AAOS API 32, x86_64, 2400x960: Y181B (truck, daily use), Y175 (bench radio) |
| Package | `android.car.usb.handler` (GM's USB fixed-handler name); classes `zeno.gmccpa.*` |
| Video | HEVC 2400x960, hardware decoder `OMX.Intel.hw_vd.h265`, HWC `composition=DEVICE` |
| Audio | AAC-LC 48 kHz out, AAC-ELD voice, mic uplink |
| Core | Rust receiver/pairing/MFi via JNI, cross-built for `x86_64-linux-android` |

## Status

Full sessions run on the truck against a real iPhone: OCBM claim, MFi relay, Bluetooth/iAP2, hotspot handoff,
pair-setup and pair-verify, `/auth-setup`, video, audio, touch, vehicle state (drive-restricted UI, day/night),
CarPlay resize, now-playing metadata, real-time per-stream voice, per-install pairing key, auto-claim with the
app closed. Daily use on the truck has an open failure: after the Wi-Fi handoff CarPlay can say it is starting and
never stream ([`docs/12_OBSERVED_FLOW.md`](docs/12_OBSERVED_FLOW.md), "OPEN"). With the `ASSISTANT` role held, a
steering-wheel Voice tap opens Siri, or answers a ringing CarPlay call (bench radio). The remaining bench checks are listed in
[`docs/00_HANDOFF.md`](docs/00_HANDOFF.md). Open and deferred work is the ledger in
[`docs/11_HARDENING_PLAN.md`](docs/11_HARDENING_PLAN.md).

## Build and run

### Adapter MFi source

**Box hardware MFi** is the default. To test with an AuthV3 signer installed on
the adapter, select **Adapter & logs → Use adapter AuthV3 test signer**, then
choose **Restart Session**. The setting applies to the next session. Both
MFi-SAP and the iAP2 tunnel use the selected OCBM `CH_MFI` relay. Turn off the
option and restart to return to hardware MFi.

The adapter must advertise `CAP_MFI_TEST_SIGNER` for the opt-in. A missing
capability stops subscription and reports the missing signer. The adapter
expects the box build at `/opt/ocbm/bin/authv3-sign`; it is a private bench
add-on beside the complete OCBM set, not part of it. This option ships no signer
in the APK; it uses the box's signer over `CH_MFI`. The APK carries a signer only
for Mode B (`lib/<ABI>/libauthv3_sign.so`, packaged when present; see "Mode B's
native signer" above). The Android app still owns the hotspot and CarPlay
receiver. See the
[signer installation guide](../../box/software-authv3/README.md).

### Build the APK

Gradle-free: `kotlinc → d8 → aapt2 → zipalign → apksigner`, plus a cargo cross-build of the JNI core; needs the
Android SDK and NDK. The Gradle files are for Android Studio indexing only (a Gradle APK lacks the native
`.so`). Build output goes to `$OCBM_CACHE`, never into the tree (rationale in
[`docs/ops/00_BUILD_AND_DEPLOY.md`](../../docs/ops/00_BUILD_AND_DEPLOY.md)).

```bash
bash tools/test.sh          # Tier-0 gate
bash tools/build_apk.sh     # -> apk/gmccpa-debug-<STAMP>.apk; prints the install command
                            #    (GMCCPA_BENCH=1: bench flavor)

# Radio on this machine's ADB: install the newest APK and run every adb grant (docs/06 §4) in one step.
bash tools/install_radio.sh            # --fresh: uninstall first; --bt-profiles: also 67584 (global)

# By hand: confirm `adb shell am get-current-user` prints the driver user (10 or 11) first; wait 30 s between an uninstall and a reinstall.
adb install --user 10 -g -r -i com.android.vending apk/gmccpa-debug-<STAMP>.apk
adb shell "am start -n android.car.usb.handler/zeno.gmccpa.MainActivity"   # then press Start
```

Hotspot credentials are entered once in the app (none are compiled in). Everything else (logging revival, USB
permission grant, scripted verbs, bring-up of a full A/V session, troubleshooting):
[`docs/06_BRINGUP_RUNBOOK.md`](docs/06_BRINGUP_RUNBOOK.md) §4 and §7.1.

### Arm64 emulator bench test

Build with `GMCCPA_ANDROID_ABI=arm64-v8a GMCCPA_BENCH=1 bash tools/build_apk.sh`.
The arm64 APK installs as `zeno.gmccpa` alongside the emulator's system USB
handler. Use the printed install command, launch the app, and grant it USB
access to the box. Supply placeholder hotspot settings for a Bluetooth-only
test on an emulator without the GM soft AP.

This setup verified both `CH_MFI` backends and a fresh iPhone pair using the box's
AuthV3 signer. The phone accepted Bluetooth iAP2 authentication and the box sent
the Wi-Fi configuration reply. Wi-Fi association, the receiver's MFi-SAP and
iAP2 tunnel, and first video after handoff still require a GM head-unit test.

## Layout

```
app/src/main/     Kotlin app, zeno.gmccpa: ocbm/ pair/ av/ bt/ logging/ assist/ plus session core and launcher UI
app/src/nobench/  release stubs of the bench-only hooks (compiled unless GMCCPA_BENCH=1)
app/src/bench/    bench-only hooks (mic_inject, finish_launcher)
app/src/test/     host JVM tests, listed in tools/jvm_tests.txt
native/carplay-jni/  Rust JNI core (path deps on crates/vendor/{receiver,pairing,mfi})
tools/            build/test gate, info.plist generators, ADB recon, capture scripts
docs/             design, runbook and status documents (below)
audit/            adversarial review, basis of the docs/11 R6 rows
reference/        debloat script and package lists
apk/              build output (symlink into $OCBM_CACHE made by hand, ignored; `build_apk.sh` only runs `mkdir -p apk`)
```

## Documents

| Doc | Content |
|---|---|
| [`00_HANDOFF.md`](docs/00_HANDOFF.md) | Resume point: code state, bench radio state, verified vs pending, rules, gotchas, file map |
| [`01_FINDINGS.md`](docs/01_FINDINGS.md) | Feasibility scorecard, network topology, access boundaries, codecs, debloat keep-list |
| [`04_SYSTEM_MODEL.md`](docs/04_SYSTEM_MODEL.md) | Canonical architecture: division of responsibility, session phases, lifecycle state machine, display modes, app surface, design decisions; outranks other docs |
| [`05_SESSION_FLOW.md`](docs/05_SESSION_FLOW.md) | Code-traced wire sequence and the ordering rules that kill sessions (§8) |
| [`06_BRINGUP_RUNBOOK.md`](docs/06_BRINGUP_RUNBOOK.md) | Build, install, USB grant and run commands; gotchas; Rust core build; full A/V bring-up; untethered capture |
| [`11_HARDENING_PLAN.md`](docs/11_HARDENING_PLAN.md) | Status ledger: landed, open, deferred, device-verified |
| [`12_OBSERVED_FLOW.md`](docs/12_OBSERVED_FLOW.md) | The session as observed on hardware, phase by phase, with failure points |
| [`13_AUDIO_ROUTING.md`](docs/13_AUDIO_ROUTING.md) | Audio routing, volume groups, voice design, mic uplink |
| [`14_GM_BT_OPEN_TEST.md`](docs/14_GM_BT_OPEN_TEST.md) | CarPlay discovery, iAP2 and MFi over the GM radio's own Bluetooth: the probe work that became Mode B (`AppMode.BT_DIRECT`), device-proven with a real iPhone, and its open items |

## Archive and rollback

The on-device capture corpus (`evidence/`) and the golden `netprobe-debug-v4.0.apk` (versionCode 7) are kept only
in the standalone `gm_ccpa` archive checkout, which is the archive of record. `evidence/...` citations in `docs/`
name files there; they are not paths in this tree.

`versionCode` is the commit count, so the golden build cannot be installed over a newer one with `-r`: run
`adb uninstall -k android.car.usb.handler` first (`-k` keeps the data). A build under another package name is a
separate app, not an upgrade: uninstall it fully. A pairing made by a current build does not match the golden
build's fixed key, nor the reverse: expect a re-pair. A plain `adb uninstall android.car.usb.handler` also removes
the pairing, the accessory key and the saved hotspot.
