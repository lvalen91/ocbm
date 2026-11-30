# Android Auto — architecture, credential and transport

> **STATUS:** CURRENT · single owner for this topic. Split out of the retired host/02 Android Auto doc on 2026-08-31 when Android Auto got its own category (provenance map: docs/README.md). Correct this file in place — do not add a sibling.

**Contents:** scope → why AA does not map onto the CarPlay OCBM model → established facts about the
stock stack → the head-unit credential → the box/host split → video geometry → proposed OCBM
additions → the test bench.

Session behaviour, A/V and open items live in
[`01_SESSION_AND_AV.md`](01_SESSION_AND_AV.md); CarPlay/AA arbitration in
[`02_ARBITRATION.md`](02_ARBITRATION.md); the wireless transport in
[`03_WIRELESS.md`](03_WIRELESS.md).

### 0. Scope and framing

Standard interoperability and accessory development: the project's own host application acts as an
Android Auto head unit for the device owner's own phone, over the owner's own CPC200-CCPA hardware,
using the OCBM transport built for CarPlay. It is the analogue of the CarPlay path
(`docs/carplay/00_ARCHITECTURE.md`, `docs/ocbm/00_PROTOCOL.md`): the box moves bytes; the host
application implements the projection protocol. Android Auto is Google's documented head-unit protocol; the reference
implementation used here is the widely-published open-source `aasdk`/`openauto` stack (GPLv3). All
testing is against first-party developer tooling (Google's in-app head-unit server / Desktop Head Unit)
and the owner's own devices.

Status (owner, 2026-10-28): Android Auto is a shipped, tested feature. It has run over OCBM to a full A/V
session, wired and wireless (evidence in `01_SESSION_AND_AV.md` and `03_WIRELESS.md`). Android Auto on the
Raspberry Pi port is out of scope for now: on single-board computers the hardware decides which features work.
An OCBM install on a Pi, as on every target, is the complete OCBM set with `aa-bridge` included; `aa-bridge` reports
itself unsupported at run time where it cannot work. The Pi 4 AAOS install and run paths refuse until a complete set exists for that target.

The doctrine of `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` applies unchanged: **anything configurable about the projection session is
host-application-driven; the box presents a transport, not policy.**

### 1. Why AA does not map one-to-one onto the CarPlay OCBM model

Two structural differences shape the design. Both are properties of the AA protocol (sources in §2),
not choices.

**1a. Session encryption is a single TLS record stream, not per-frame sealing.** OCBM's CarPlay media
model (`docs/ocbm/00_PROTOCOL.md` §"Media transport") works because AirPlay seals each access unit independently with
ChaCha20-Poly1305 and carries the nonce on the wire, so the box can forward ciphertext untouched and
hand the host one ephemeral key. AA runs the entire session (control, video, audio, input,
sensors) inside one TLS 1.2 connection. There is no per-frame key to hand off. Whoever terminates TLS
sees the whole session; nobody else sees any of it. The forward-encrypt-and-hand-the-key
technique therefore does not transfer, and the box cannot be a media relay in the CarPlay sense.

**1b. The head unit presents a client credential during the TLS handshake.** AA authenticates the head
unit to the phone with an X.509 client certificate whose chain terminates at Google's "Google Automotive
Link" (GAL) root. There is no per-developer or per-device programmatic equivalent of the MFi
coprocessor. See §3 for how this is resolved.

The consequence of 1a is the central design decision: **the box forwards the raw TLS byte stream and the
host application is the head unit**: it terminates TLS, demultiplexes the AA channels, decodes A/V, and
sends input. This is the same "dumb byte pipe" role ocbmd already fills for `CH_RTSP` and `CH_IP`, and it
keeps every credential and codec decision in the host application where `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` says it belongs.

### 2. Established facts (from prior in-house analysis + public references)

The stock CPC200-CCPA already implements AA on-box, in the `ARMAndroidAuto` binary. Prior analysis of
that binary and of live wired sessions with the reference phone (Pixel 10, wired identity `18d1:2d01`)
established the following. Items marked CONFIRMED were verified against running hardware.

#### 2a. The stock AA implementation is the public open-source stack

`ARMAndroidAuto` is `openauto` + `aasdk` cross-compiled for ARM, custom-LZMA packed (container magic
`0x55225522`; not UPX). CONFIRMED three independent ways:

- C++ symbols in the reconstructed binary: `aasdk::transport::SSLWrapper`,
  `aasdk::messenger::Cryptor::cCertificate`, `openauto::service::AndroidAutoEntity::onHandshake`;
  dynamic-linked against `libssl.so.1.1`.
- Packed 489,800 B → unpacked 1,488,932 B (3.0×); true unpacked image reconstructed from memory
  segments (`ARMAndroidAuto_reconstructed`).
- The binary is AA-only (no references to any other protocol) and is independently start/stopped by
  `phone_link_deamon.sh`, so it can be studied and replaced without affecting other functions.

#### 2b. The head-unit certificate is the public `aasdk` credential

The certificate and RSA-2048 private key embedded in the stock `ARMAndroidAuto` runtime image are
**byte-for-byte identical** to the credential published in the `aasdk` source tree:

```
cert DER SHA-256   1c0e0ef9…85ea3c35   (stock CCPA == aasdk == in-house OE backup)
key  DER SHA-256   08e86e4d…f2e99a25   (stock CCPA == aasdk == in-house OE backup)
subject  C=JP, O=JVC Kenwood, OU=01
issuer   C=US, L=Mountain View, O=Google Automotive Link
serial   0x1B    RSA-2048    validity 2014-07-04 … 2045-04-29
```

Implication: the head-unit credential is not a per-unit provisioned secret; there is nothing unique
to extract from a given adapter. It is a single well-known credential shared across the
open-source AA head-unit ecosystem (`aasdk`, `openauto`, and downstream projects), which the stock
Carlinkit firmware redistributes. Handling: §3.

#### 2c. Protocol parameters (CONFIRMED against live hardware)

| Area | Finding |
|---|---|
| TLS | cipher `ECDHE-RSA-AES128-GCM-SHA256`; AA protocol version `1.7` (stock firmware and the phone's reported ceiling; the macOS app and `host/CarlinkAndroid` request `6.1` by default, `AAWire.versionMajor/versionMinor` / `AaWire.VERSION_MAJOR/VERSION_MINOR` — selects the 2 s IDR interval and ack-less media, see `01_SESSION_AND_AV.md` §1; the `host/aa-headunit` harness requests 1.7) |
| Video | H.264; SPS `1920×1088` (macroblock-aligned from 1080); 30 fps; IDR interval ~60 s; keyframe-request throttle 1 s |
| Audio | MEDIA 48 kHz/16-bit/stereo; SPEECH 16 kHz/16-bit/mono; SYSTEM 16 kHz/16-bit/mono; throughput ~184–192 KB/s on MEDIA |
| Audio-state bitmask | `BOX_TMP_DATA_AUDIO_TYPE`: `0x0000` silent, `0x0110` media, `0x0114` media+mic, `0x0404` speech/VR |
| Focus/control commands | video focus 500/501, audio focus 502/505, navi focus 506/507, keyframe 12, mic 1/2/7 (full table captured) |
| Navigation | turn/distance events with protobuf field names and enum values captured |
| Session geometry | `gLinkParam` delivers the negotiated `iWidth×iHeight` at connect (observed 2400×788 against a configured 1920×690); the host app compensates for this oversize offset (§5) |

#### 2d. Reference material on disk

Location: the earlier CPC200-CCPA research working directory (outside this repo; see [`docs/ops/03_REFERENCE_INDEX.md`](../ops/03_REFERENCE_INDEX.md), "Locations outside the repo"):

- `aa_rebuild/aasdk-main`, `aa_rebuild/openauto-main`: extracted GPL source (protobuf definitions,
  framing, channel logic).
- `cpc200_ccpa_firmware_binaries/analysis/aa_full_session_adapter_20260315.txt`: the box side of a real
  wired AA session.
- `.../aa_full_session_emulator_20260315.txt`: the same session as seen by Google's Desktop Head Unit
  (DHU), a first-party reference to diff against.
- `.../ARMAndroidAuto_reconstructed`, `aa_dynsyms_demangled.txt`, `aa_relocations.txt`: unpacked binary
  and full symbol map.
- `A15W_viewarea_patch.img`: a prior box-side geometry patch (relevant to §5).

### 3. Credential handling

Given §2b, the host application uses the same published GAL-issued head-unit certificate and private
key used by the reference open-source stack (`hu_cert.pem`, `hu_key.pem`). Kept locally as the leaf-only
`host/aa-headunit/certs/headunit.{crt,key,p12}`; the directory is gitignored and the credential is NOT
distributed with this repository (`NOTICE.md`; obtain it per `host/aa-headunit/README.md`).
`host/CarlinkAndroid` copies it into the APK's assets at build time (`aa/headunit.crt`/`.key`) and
advertises Android Auto only when it is present (`AaTls.credentialPresent`). No extraction
from a specific adapter is required; three independent copies already agree byte-for-byte.

No `galroot_cert.pem` exists in this repo or on the host, and no host
verifies the phone's chain: `host/aa-headunit/src/tls.rs` sets `SSL_VERIFY_NONE`, the macOS app's
`AATLS` breaks on server auth and continues, and CarlinkAndroid's `AaTls` uses a trust-all peer
manager; the reference `aasdk` stack does the same. Until a GAL
root is sourced, the only feasible check is on the phone's presented issuer (against
`O=Google Automotive Link`). That check is implemented LOG-ONLY in all three
(`tls.rs` `log_peer_certificate_issuer`; `AATLS.logPeerCertificateIssuer`, called from `AASession`;
`AaTls.logPeerIssuer`, called from `AaSession`; the
Rust side matches the substring, the Swift and Kotlin sides compare against their own certificate's issuer). Wireless
AA currently runs on the log alone. **Owner decision (2026-10-28): the check is to be ENFORCED (a rogue peer
would receive mic audio). Open implementation work, not done.**

Handling rules:

- These files are treated as vendored third-party assets, kept out of any public repository, consistent
  with the project's handling of other licensed/redistributed reference material.
- The licensing posture is the same as adopting `aasdk` itself (GPLv3 stack plus a redistributed
  well-known credential); running it on the CPC200-CCPA hardware does not change that either way.
- The credential is presented only to the device owner's own phone during the owner's own session.

### 4. Architecture

```
   Phone (owner's Pixel)
        │  Android Auto: one TLS 1.2 stream (control/video/audio/input/sensors), protobuf-framed
        │
   ┌────┴─────┐   AOAP (wired) or Wi-Fi+BT (wireless)
   │   Box    │   role-switch + raw byte pump. No TLS, no AA-session protobuf, no certificate on the box.
   │ (CCPA)   │
   └────┬─────┘
        │  OCBM: opaque byte stream on a dedicated channel (prototype on CH_IP; then CH_AA)
        │
   Host application  ── terminates TLS with the GAL head-unit credential
                     ── demuxes AA channels, decodes H.264 + audio (existing VideoToolbox/audio path)
                     ── sends touch/knob/nav input (existing CH_INPUT semantics map across)
```

**Box responsibilities (transport only):**
- Wired: perform the AOAP accessory handshake on the phone-facing host-side USB port (bus 1,
  `ci_hdrc.0`; `aa-bridge` header). This mirrors the existing CarPlay role-switch (`iap_role_switch`), with AOAP
  control requests 51/52/53 in place of Apple's `0x51`.
- Wireless (built, device-run — see `03_WIRELESS.md` §1): bring up the SoftAP + Bluetooth using the
  existing `crates/vendor/wireless` seam and the unit's own radio (never a chipset whitelist; see
  `docs/wireless/01_BT_AND_RADIO.md`); exchange the `WifiInfo`/`WifiStart` protobufs (already present in `aasdk`) over
  RFCOMM; then carry the phone's TCP session bytes.
- Either transport: move the resulting byte stream onto OCBM unmodified, as ocbmd does
  for other seams.

**Host responsibilities (the head unit):**
- TLS termination and the AA handshake with the GAL credential.
- Channel setup (`ServiceDiscoveryRequest/Response`), video/audio/input/sensor channels.
- **Where the head-unit facts in that response come from (macOS app).** The AA engine renders from the neutral
  `VehicleProfile` + `AdapterSettings` (`App/Settings/VehicleProfile.swift`) through
  `AACapability(profile:adapter:warn:)` (`AA/AACapability+Profile.swift`), the same profile the
  CarPlay YAML is rendered from, so a vehicle fact is entered once and both projections see it:
  panel → resolution tier (+ margins), dpi → density, theme → `night_mode` sensor, driver position →
  `driver_position` 2/1/3, the restriction set → the `driving_status` mask, HEVC policy → codec, voice
  rate / telephony sink / metadata services from the profile's audio and feed blocks. Bench `AA_*`
  variables still override for tests. (Before the Settings reorganisation the engine snapshotted six
  values from the CarPlay configuration model, `AACapability.init(config:)`: main width/height, max fps,
  name, `nightMode`, `rightHandDrive`; everything else came from constants or `AA_*` environment
  levers.) Contract: `App/Settings/DESIGN.md` §8; app-side description:
  `docs/host/00_MACOS_HOST_APP.md` §"Settings window".
- Decode and render (reuse of the CarPlay host's decode/audio/input stack), and session geometry
  handling per §5.

### 5. Video geometry

The stock path negotiates a session surface (`gLinkParam` `iWidth×iHeight`) that can differ from the
configured tier (observed 2400×788 delivered against a configured 1920×690); the host app
corrects for this at draw time (`CarPlayView`: `resizeAspectFill` crop when the window is wider than the
video aspect, `resizeAspect` pillarbox when narrower, with touch normalization switched to Android's
crop formula `y = (eventY − cropTop) / surfaceHeight`). In the host-as-head-unit design the host authors
the AA video configuration directly (resolution enum, margins, DPI) in `ServiceDiscoveryResponse`, so it
requests the geometry it wants rather than inheriting a translated size through the box. The existing
crop/pillarbox and touch-normalization code carries over unchanged as defensive handling when the phone
returns a surface that differs from the request; negotiation is no longer a workaround. The prior
`A15W_viewarea_patch.img` documents the box-side geometry adjustment for reference.

### 6. Proposed OCBM additions (not implemented)

Additive per the `../ocbm/00_PROTOCOL.md` extensibility rules: frozen envelope, no version
bump. A `CH_AA` channel (proposed `0x0050`) for the opaque AA byte stream, and `CT_AA_*` lifecycle
opcodes on CH_CTRL. Until they exist, AA rides `CH_IP` unchanged, which is what ships today.

### 7. Test environment

Pixel 10 (`frankel_beta`, Android 17) with gearhead 17.5.663204, over adb; the head-unit credential is
presented only to the owner's own phone, using Google's in-app developer head-unit server. Reference
oracle: the captured DHU/emulator session and the captured stock-adapter session. Harness:
`host/aa-headunit` (`run_capture.sh`).

