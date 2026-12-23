# Wireless Android Auto

> **STATUS:** CURRENT · single owner for this topic. Opened 2026-08-31 with the wireless AA
> workstream. Correct this file in place; do not add a sibling.

**Contents:** current state → bootstrap protocol → code reused from wireless CarPlay → bench →
open questions → implementation record and device results.

Wired AA (complete) is in [`00_ARCHITECTURE.md`](00_ARCHITECTURE.md) and
[`01_SESSION_AND_AV.md`](01_SESSION_AND_AV.md). Arbitration is in
[`02_ARBITRATION.md`](02_ARBITRATION.md). The wireless CarPlay path reused here is
[`../wireless/00_WIRELESS_CARPLAY.md`](../wireless/00_WIRELESS_CARPLAY.md) and
[`../wireless/01_BT_AND_RADIO.md`](../wireless/01_BT_AND_RADIO.md).

## 1. State: the bootstrap layer and the pump are built; the radio bring-up is reused

**End-to-end device result and WIRELESS BASELINE (2026-09-04, Pixel 10 / Android 17 / gearhead
17.5.663204, box 71f4b27, app 449-test build).** Timeline from the box paging the bonded phone:

| t | Event |
|---|---|
| +0.00 s | ACL up → HFP SLC done in 144 ms → the phone opens our AA record; bootstrap (4→5→1→2→3→7→6) completes inside the same 0.5 s tick |
| +0.5 s | `PM_WIRELESS_AA` to the app |
| +1.5 s | DHCP ACK on the box AP (5 GHz ch 36, WPA2) |
| +2.0 s | phone TCP to `aa-bridge --wireless`, app attached, VERSION 6.1 |
| +2.2 s | TLS 1.2 |
| +2.3 s | service discovery |
| +2.4 s | video config 1280×720@60 |
| **+2.7 s** | **first IDR** |

- **Steady state at 339 s:** 75.5 MB phone→host (≈1.8 Mbps), 500 KB host→phone, CH_IP backlog ≤ 1;
  video rx 4429 / decoded 4429 / dropped 0, keyframe requests 0, slot drops 0; audio media 7864 pkt,
  guidance 36 (one prompt), underruns 0; one bootstrap, no re-dials.
- **Log errors (two, both nits):** the app does not parse the `CT_SETTIME` ack
  (`unhandled frame ch=0x0 op=0x5`); one `playback backlog over 150ms — dropped 1 packet` at the
  guidance prompt start.
- **Phone side (gearhead logcat, same session):** 0 `WPP_SOCKET_CLOSED_BY_PEER` restarts, 1 RFCOMM
  create, state machine CONNECTING_RFCOMM → CONNECTED_RFCOMM → WIFI_PROJECTION_START_REQUESTED →
  CONNECTING_WIFI → FOUND_COMPATIBLE_WIFI_NETWORK → VERSION_CHECK_COMPLETE → CONNECTED_WIFI (+1.8 s) →
  PROJECTION_INITIATED; media and navigation confirmed by the owner. Parity with the wired baseline
  in 01_SESSION_AND_AV.md.
- **Defects fixed the same night:** (1) the app ignored projection mode 4; (2) the accept path dropped
  the phone's AA RFCOMM channel after the bootstrap — gearhead logs `WPP_SOCKET_CLOSED_BY_PEER`,
  restarts the Wi-Fi Projection Protocol and re-dials at ~1 Hz (the "Connecting to Android Auto"
  overlay flaps). The channel is now held for the session, as stock does.
- **Known nits, harmless so far:** our field-less `WifiVersionRequest` ("HU requested version: 0.0")
  is sent back-to-back with `WifiStartRequest` ("Got a version request after unexpected start
  request"). Bench lever `AAW_VERSION_REQUEST` fills the request (§2e); not tested on device.

Decision, 2026-09-01: **`box/aa-wireless` is a LIBRARY, not a daemon.** It has no `main.rs` and no
`[[bin]]`; the existing `btd` daemon serves it. It cannot be its own process: `sdp_server` binds
L2CAP PSM 1 with no `SO_REUSEADDR`, so a second SDP-serving daemon gets `EADDRINUSE` and is never
advertised (§6b). On 2026-09-04 `aa-bridge` gained a `--wireless` arm (§5 "One bridge or two",
§6c). The wired and wireless paths meet only at `box_common::flags`, which records who owns the box.

| Piece | Where | State |
|---|---|---|
| Bootstrap framing + the seven messages | `box/aa-wireless/src/proto.rs`, `wpp.rs` | **built, 30 unit tests** |
| Bootstrap state machine | `wpp::Bootstrap` | **built**, transport-free and host-testable |
| `ProjectionOwner::WirelessAa` (`"wireless-aa"` → `PM_WIRELESS_AA`) | `crates/box-common/src/flags.rs` | **built** |
| Owner claim / stand-down | `aa-wireless/src/lib.rs` (`claim_owner`/`release_owner_if_ours`), called from `crates/vendor/wireless/src/main.rs` | **built** |
| Shared BT primitives | `crates/bt-common` | **extracted 2026-09-01** from btd (29 tests at extraction); 85 tests today, run by the `bt-common` line of `tools/run_tests.sh` |
| AA SDP record + RFCOMM accept (channel 4) | `crates/bt-common/src/sdp_server.rs`, `crates/vendor/wireless/src/main.rs` | **built** (steps 3-4 below); the phone dials us (§2f) |
| Headset gate: HFP-HF + HSP-HS records, AG search, AT SLC client | `crates/bt-common/src/sdp_record.rs` (`HandsFreeRecord`/`HeadsetRecord`), `sdp_server.rs`, `crates/vendor/wireless/src/hfp_hf.rs`, `sdp_client.rs`, `reconnect.rs` (`attempt_headset`) | **built 2026-09-04**, 30 host tests; the precondition the phone waits on (§6b, §6d) |
| AP bring-up | `radio_ap_up.sh` / `wifi_handoff::read_hostapd_ap_config` | **built** (reused from CarPlay; 5 GHz AP in the §1 baseline) |
| OCBM `CH_IP` pump | `box/aa-bridge/src/wireless.rs` + `pump.rs` + `appport.rs`, armed by `aa-bridge --wireless` | **built 2026-09-04**, 13 host tests; see §6c |

There are no `--selftest` / `--listen` flags; they belonged to the standalone binary removed in
step 1. `run_bootstrap` takes any `Read + Write`, so the codec, the sequence and the whole bootstrap
run under `cargo test -p aa-wireless` with no hardware and no socket. RFCOMM is a stream, so the
framing path under test is the one that ships. `run_bootstrap` returns an `Outcome`
(`Established` / `Failed` / `PeerClosed` / `FramingLost`); the caller keeps the projection-owner
claim only on `Established`.

### Footprint

`aa-wireless` is a library linked into `btd`, with no separate binary (the standalone size
measurement was removed 2026-10-28). Its cost is the `btd` growth recorded per step (steps 3 to 5
below: 575,448 to 599,264 B, measured 2026-09-01; not re-measured since). Free space on one stock
unit's jffs2 rootfs was 3.4 MB (`df`, 2026-09-01: 12800K total / 9280K used / 3520K available).
Space is not a constraint for this workstream; this answers the footprint open item in
[`01_SESSION_AND_AV.md`](01_SESSION_AND_AV.md) §3 for that unit.

### Build-host trap — resolved 2026-09-01

- **Symptom:** `cargo zigbuild --target armv7-unknown-linux-musleabihf` fails with
  ``can't find crate for `core` ``, while `rustup target add` reports "up to date".
- **Cause:** `rustc`/`cargo` resolve to the **Homebrew** Rust, which ships std for the host only.
  rustup's toolchain has the target but is not on `PATH`. The error names the target, not the
  toolchain.
- **Fix:** remove the Homebrew formula (nothing depended on it) and source rustup's
  `$CARGO_HOME/env` from **both** `.zshrc` and `.zshenv`. `.zshrc` runs for interactive shells only;
  without the `.zshenv` line, scripted and non-interactive builds (where box cross-builds run) find
  no `cargo`.

## 2. The bootstrap protocol — recovered, not guessed

Wired AA is one AOAP bulk pipe. Wireless AA is a Bluetooth bootstrap that hands the phone an AP and
a TCP endpoint; the *same* TLS AA session then runs over that socket. Design constraint: the host
app's AA engine cannot tell the two transports apart.

### 2a. The decisive fact: this box already does it

`strings` on the stock `ARMAndroidAuto` (reconstructed image,
`cpc200_ccpa_firmware_binaries/analysis/`) shows the full bootstrap message set compiled in:

```
aasdk::proto::data::WifiStartRequest      WifiStartResponse
aasdk::proto::data::WifiInfoRequest       WifiInfoResponse
aasdk::proto::data::WifiVersionRequest    WifiVersionResponse
   from WifiStartData.proto / WifiInfoData.proto / WifiVersionData.proto
```

The stock firmware implements wireless AA on **this silicon and these radios**, so the hardware
capability is established. The stock stack is also an on-box oracle: run and capture it for any
behaviour ours gets wrong. The stock binary uses the older `aasdk::proto::data` namespace (an
earlier aasdk layout than the `aap_protobuf::aaw` one below); the messages are the same, the
packaging differs.

### 2b. Bluetooth: what the head unit advertises

Four SDP records, all browsable, all from one Bluetooth identity on one SDP server
(`crates/bt-common/src/sdp_server.rs`; PSM 0x0001 has a single holder, so a second daemon
advertising separately would only get `EADDRINUSE`):

| Record | Service class | RFCOMM ch | Builder |
|---|---|---|---|
| Wireless iAPv2 | `00000000-deca-fade-deca-deafdecacaff` | 1 | `ServiceRecord` |
| Wireless Android Auto Protocol | `4de17a00-52cb-11e6-bdf4-0800200c9a66` | 4 | `ServiceRecord` |
| Hands-Free | `0x111E` Handsfree + `0x1203` GenericAudio, profile `0x111E` v1.7, `0x0311` SupportedFeatures = `0x003F` | 5 | `HandsFreeRecord` |
| Headset | `0x1108` Headset + `0x1203` GenericAudio, profile `0x1108` v1.2, `0x0302` RemoteAudioVolumeControl = false | 6 | `HeadsetRecord` |

**The Android Auto record is conditional (2026-10-19, owner decision D1):** btd builds it only when
`wifi_ap_enabled() && cfg::aa_requested()` (the pushed config carries an explicit `android_auto: true`;
`SDP_RECORD_GATE` in `crates/vendor/wireless/src/main.rs`), and the channel-4 accept drops the socket
per connect when AA is not requested (`CH4_ACCEPT_GATE`). The record is decided when the SDP server
starts, so turning AA on while the radios are up needs a wireless restart before phones can find it;
the channel-4 accept re-checks on every connect regardless. Log: `SDP: Android Auto record
ADVERTISED|omitted (wifi_ap=… android_auto requested=…)`. See `docs/androidauto/02_ARBITRATION.md` §1.

- **Projection records (first two):** the phone reads the AA channel from its record and dials it.
- **Gate records (last two, §6b):** gearhead does not begin wireless setup until the phone's own
  `BluetoothProfile.HEADSET` reports the head unit connected. A phone whose `PhonePolicy`
  auto-connects to a bonded headset-class device needs a record to find first. Both profiles are
  advertised because AOSP reaches that state by a different route for each (§6d).

`0x003F` mirrors the `AT+BRSF=63` the stock box sends. The two bitmaps are different fields (SDP
bit 5 is Wide-Band Speech; BRSF bit 5 is Enhanced Call Status). It is a struct field, not a
constant, so it can be narrowed to `0x001F` without touching the encoder.

The mismatch is harmless although we now open SCO
([`01_SESSION_AND_AV.md`](01_SESSION_AND_AV.md) §telephony): BRSF 63 does not claim codec
negotiation, so the AG never offers a codec and always opens plain CVSD narrowband, whatever the SDP
record says about wide-band speech. With the wideband lever (`BT_HFP_WBS`, 2026-09-04) the box sends
`AT+BRSF=191`, and the SDP record's WBS bit and the wire agree. The record needs no change either
way; with the lever off nothing here changes.

**Not advertised: `0x111F` or `0x1112`.** Those are the audio-GATEWAY sides of the two profiles and
belong to the phone. Claiming one presents the phone with a second gateway and never satisfies a
gate that reads `BluetoothProfile.HEADSET`.

The Rust reference implementation registers more dummy phone-like profiles (PBAP `0x112f`, MAP
`0x1132`, A2DP source, AVRCP target, PANU, NAP) to be recognised. **None has been shown necessary
here**; the four above are what the gate reads. Add more only against a measured failure.

### 2c. The RFCOMM wire format

Fixed 4-byte header, both fields big-endian, then the protobuf payload:

```
[ length : u16 BE ][ message_id : u16 BE ][ payload : length bytes ]
```

### 2d. Message ids

```
WIFI_START_REQUEST    = 1     WIFI_VERSION_RESPONSE = 5     WIFI_PING_REQUEST  = 8
WIFI_INFO_REQUEST     = 2     WIFI_CONNECT_STATUS   = 6     WIFI_PING_RESPONSE = 9
WIFI_INFO_RESPONSE    = 3     WIFI_START_RESPONSE   = 7     WIFI_SETUP_INFO    = 11
WIFI_VERSION_REQUEST  = 4
```

Ids 1–7 are in both references. **8, 9 and 11 appear only in the Rust one.** Treat the ping pair as
a likely-required keepalive and `WIFI_SETUP_INFO` as unknown until observed.

### 2e. Messages (proto2)

```proto
message WifiStartRequest  { required string ip_address = 1; required uint32 port = 2; }
message WifiStartResponse { optional string ip_address = 1; optional uint32 port = 2;
                            required Status status = 3; }
message WifiInfoRequest   { }
message WifiInfoResponse  { required string ssid = 1; required string password = 2;
                            required string bssid = 3;
                            required WifiSecurityMode security_mode = 4;
                            optional AccessPointType access_point_type = 5; }
message WifiVersionRequest  { }
message WifiVersionResponse { required uint32 unknown_value_a = 1;
                              required uint32 unknown_value_b = 2;
                              optional string unknown_value_c = 3;
                              required uint32 unknown_value_d = 4; }
message WifiConnectionStatus { required Status status = 1; optional string error_message = 2; }
```

`Status`: `SUCCESS 0`, `UNSOLICITED_MESSAGE 1`, and the negative diagnostic codes:
`NO_COMPATIBLE_VERSION -1`, `WIFI_INACCESSIBLE_CHANNEL -2`, `WIFI_INCORRECT_CREDENTIALS -3`,
`PROJECTION_ALREADY_STARTED -4`, `WIFI_DISABLED -5`, `WIFI_NOT_YET_STARTED -6`, `INVALID_HOST -7`,
`NO_SUPPORTED_WIFI_CHANNELS -8`, `INSTRUCT_USER_TO_CHECK_THE_PHONE -9`, `PHONE_WIFI_DISABLED -10`,
`WIFI_NETWORK_UNAVAILABLE -11`. Log the name, never the bare number.

**`WifiVersionRequest` fields (bench lever; not tested on device).** Default: the field-less
request above, byte-identical. `AAW_VERSION_REQUEST=<major>.<minor>` (read by `btd`) emits field 1
`major_version`, field 2 `minor_version` and, when the running AP's channel is known, one non-packed
field 4 `supported_channel_frequencies_mhz` tag with its centre frequency (channel 0 / ACS or an
out-of-band channel: no field 4). Unset, empty or malformed value: field-less. Field numbers
[3P: LIVI `livi-aa-proto/proto/wireless_setup.proto`; field 3 `supported_channel_type` not emitted].
Code: `box/aa-wireless/src/proto.rs` `encode_wifi_version_request`, `channel_to_mhz`;
`box/aa-wireless/src/lib.rs` `version_request_from_env`.

`WifiSecurityMode`: `OPEN 1`, `WEP_64 2`, `WEP_128 3`, `WPA_PERSONAL 4`, `WPA2_PERSONAL 8`,
`WPA_WPA2_PERSONAL 12`, `WPA_ENTERPRISE 20`, `WPA2_ENTERPRISE 24`, `WPA_WPA2_ENTERPRISE 28`.
`AccessPointType`: `STATIC 0`, `DYNAMIC 1`.

> **`security_mode` (resolved: this box sends 8 = WPA2_PERSONAL, field-proven; see §5).** The C++
> reference sends `security_mode = WPA2_ENTERPRISE (24)` for an ordinary WPA2-PSK AP, with a source
> comment that AAP uses different values here than the in-session WifiProjection channel. If the
> phone rejects the credentials, vary this field first.

### 2f. Sequence

0. **The head unit becomes HEADSET-connected on the phone.** Either the head unit dials the phone's
   audio gateway (HFP `0x111F` or HSP `0x1112`) and completes a service-level connection, or the
   phone's `PhonePolicy` dials one of the head unit's own headset records. Until the phone's
   `BluetoothProfile.HEADSET` reports the head unit, no step below happens (gate: §6b; routes: §6d).
1. **The PHONE opens RFCOMM to the head unit's wireless-projection record** — UUID
   `4de17a00-52cb-11e6-bdf4-0800200c9a66`, channel 4, the record §2b advertises. gearhead is the
   CLIENT of that UUID (`createRfcommSocketToServiceRecord`, `ojk.java:31-35`) and hosts no server
   for it. On stock this lands **26 ms** after the SLC's last `OK`.
2. **Head unit speaks first** on that socket, unprompted: `WifiVersionRequest`, then
   `WifiStartRequest{ ip_address = <the AP-side IP>, port = <our TCP port> }`.
3. Phone replies `WifiVersionResponse`, and sends `WifiInfoRequest`.
4. Head unit replies `WifiInfoResponse{ ssid, password, bssid, security_mode, access_point_type }`.
5. Phone associates to the AP, then opens TCP to the advertised `ip_address:port`.
6. `WifiStartResponse` / `WifiConnectionStatus` carry the outcome; ping/pong may run throughout.
7. From the first byte on that TCP socket it is the **ordinary AA TLS session** — the wired engine,
   unchanged.

> **Direction: the phone dials the head unit.** git history contains an inverted step 1 (2026-09-04:
> "head unit opens RFCOMM to the PHONE's wireless-projection service"), inferred from gearhead's
> `waitForHeadUnitConnected` timeout. That timeout waits for the HEADSET state, and the phone hosts
> no `4de17a00-…` record: a targeted search of the bench Pixel returns an empty attribute list
> (`AA-wireless-UUID search -> 2 bytes: 3500`). The `attempt_aa` code written for the inverted
> version is deleted; the search is kept as a diagnostic only.

Stock's ordering, from the capture (`aa_full_session_adapter_20260315.txt:442-607`), is steps 0→7:
`hfpd` pages the phone, reads its AG record (`SDP: Supported features: 12f`), runs the AT SLC, gets
`AG …: Connected`; 26 ms later `$$$ accept! AAP` (the phone opens the box's own Android Auto
channel), then the box sends `sendRFCOMMData type: 4` (WifiVersionRequest).

**The port is ours to choose.** `WifiStartRequest` carries it; the protocol does not fix it. The
C++ reference advertises 5000; the Rust one and field captures use 5288. Put it in config; do not
hardcode it in two places.

**Channel-4 accept gates in `btd` (`crates/vendor/wireless/src/main.rs`; not tested on device).**

| Gate | Behaviour |
|---|---|
| Endpoint listener | Before step 2, `btd` polls `/proc/net/tcp{,6}` every 250 ms, up to 5 s, for a LISTEN row on `aa_wireless::DEFAULT_PORT` (5288; `aa-bridge --wireless`). Present: bootstrap runs. Absent after 5 s: no bootstrap, logged (`AA: no listener on :5288 …`). Tables unreadable: logged, not blocked. |
| Live pump session | A channel-4 connect while an ESTABLISHED TCP session exists on the endpoint is held only (`hold_aa_channel`): no `WifiVersionRequest` / `WifiStartRequest`, no credentials re-sent. |

## 3. What is reusable — now actually shared

Wireless CarPlay already performs every radio operation this needs. Since 2026-09-01 those
primitives live in **`crates/bt-common`**, shared by both daemons, instead of a second copy (two
copies of a pairing agent drift).

| Module (now in `bt-common`) | What it already does | For wireless AA |
|---|---|---|
| `hci.rs` | controller bring-up, HCI command/event | unchanged |
| `rfcomm_uspace.rs`, `rfcomm.rs` | userspace RFCOMM | unchanged — AA's bootstrap rides RFCOMM too |
| `sdp_server.rs` | `bluetoothd`-less SDP server | **needs the AA record**; see below |
| `ssp_agent.rs` | pairing / Secure Simple Pairing agent | unchanged |
| `cloexec.rs` | fd hygiene | unchanged |

Kept in `btd` as CarPlay-coupled: `sdp_client.rs` (browses for the iAP2 service; AA does not need
it, since the phone browses *us*), `bt_bringup.rs` (sequences the CarPlay bring-up), and all session
logic (`av`, `bt_driver`, `control`, `wifi_handoff`, `mfi_local`, `box_identity`, `reconnect`,
`arbiter_client`).

**The extraction was a move, not a rewrite.** Files moved verbatim. The only source edit widened
`ssp_agent::state_dir` from `pub(crate)` to `pub`, because `control.rs` reaches it across a crate
boundary. `btd` keeps every `crate::hci::…` / `crate::ssp_agent::…` path via a re-export at its crate
root. Verified against a pre-extraction build of the same commit:

- **66 tests before, 66 after** (37 in `btd` + 29 in `bt-common`).
- Every behaviour-carrying string identical in the armv7 binary: `BT_HCI_BACKEND`, `BOX_STATE_DIR`,
  `BT_PAIRING_MODE`, `bt_link_keys`, `projection_policy.json`.
- The binary is **not** byte-identical (573,632 → 575,432 B, +0.3%): codegen and metadata from the
  crate split, not a behaviour change.

Rules from the extraction:

- **Do not cfg-gate the crate to Linux.** The modules use `AF_BLUETOOTH` sockets but compile on
  macOS as part of `btd`, and `tools/run_tests.sh` runs `cargo test -p btd` on the build host. A
  Linux gate removed 29 tests from the host run and broke the build. Per-syscall gating lives inside
  the modules that need it (`cloexec.rs` has a macOS branch).
- **Register the crate in `tools/run_tests.sh`.** Its 29 tests previously ran under the `wireless`
  line; left unregistered, the suite shrinks silently.

The `CARPLAY_*` environment variable names inside these modules are kept: they are the deployed
contract on a shipping box, and renaming them is a behaviour change. New AA-side knobs use `AAW_*`.

Outcome: the radio half was close to free; the bootstrap half was the new work.

## 4. Bench

- **Phone:** the bench Pixel 10 (`frankel_beta`, Android 17 / API 37), gearhead 17.5.663204, on USB
  with adb active (the phone the wired path was proven against).
- **Box:** the CPC200-CCPA on USB, normally in OCBM mode. `tools/ocbmcmd.py 'cmd'` gives a root shell
  over the OCBM console channel with no mode switch; switch to NCM only for file transfer
  (`../ops/00_BUILD_AND_DEPLOY.md`).
- **Build host:** box binaries need rustup's toolchain, not Homebrew's (§1 toolchain trap).

### Bluetooth control without touching the screen

`btctl` (a separate tool outside the repo, 2026-09-01) drives the phone's Bluetooth over adb with
no root and no screen taps, which enables an automated bootstrap loop:

```
btctl list | state <MAC> | scan [--timeout S]
btctl pair <MAC> [--pin P]     # createBond + poll-and-auto-confirm
btctl accept <MAC>             # grant a HEAD-UNIT-initiated pairing  <-- the one this workstream needs
btctl unpair <MAC> | unpair-all
btctl ui dump | tap <regex> | wait <regex> [s]
```

`btctl accept` is the one this workstream needs: the box initiates, the phone raises the consent
prompt, and `accept` grants it without a human. Run btctl's own `build.sh` once, and again after any
phone wipe.

It works because `com.android.shell` (uid 2000) holds `BLUETOOTH_PRIVILEGED` and `BLUETOOTH_STACK`,
and a dex in `app_process` runs at that privilege with the full `BluetoothAdapter` API
(`cmd bluetooth_manager` exposes none of it). Verified 2026-09-01: `list` answers correctly against
the live phone. **Not yet verified: a real head-unit-initiated pairing.** Treat `accept` as untested
against real hardware until this workstream tests it.

### The debugging property that changes how this gets built

**USB adb stays up through a wireless AA session.** Wired AA switches the phone into AOA and USB adb
drops, so the wired bring-up relied on captures. Wireless does not touch USB, so gearhead's logcat
can be watched *live, during a session*. Use this instead of the wired capture workflow.

**adb cannot start a projection session.** The head unit initiates over BT RFCOMM; there is no
`am start` for it. For a headless full-session loop use Google's DHU: enable "Start head unit
server" in the phone's Android Auto developer settings, `adb forward tcp:5277 tcp:5277`, and run
`desktop-head-unit`. DHU connects over TCP and skips the Bluetooth handover, so it is an oracle for
the AA session, **not** for the bootstrap (§2).

### Arbitration

Wireless AA is a *fourth* owner. Wireless CarPlay and wireless AA contend for the same radios and,
since 2026-09-01, the same code in `crates/bt-common`. The owner flag mediates them as it mediates
the wired pair; the shipped design is in [`02_ARBITRATION.md`](02_ARBITRATION.md) §4.

## 5. Open questions

Answered and closed: hardware capability (§2a: stock firmware does it), the message set, the
framing, the UUID, and who speaks first.

**Who CONNECTS — settled 2026-09-04; distinct from who speaks first.** **The PHONE connects**: it
opens the head unit's own `4de17a00-…` RFCOMM record on channel 4. The HEAD UNIT then speaks first
on that socket (§2f steps 1–2). The phone connects once its own `BluetoothProfile.HEADSET` reports
the head unit connected (§6b); it does not wait for a timer or for a dial from us. The head unit's
job is to be a headset; the projection socket then arrives.

Refuted: the head unit dialling an AA-wireless record ON THE PHONE. gearhead calls
`createRfcommSocketToServiceRecord` for that UUID (`ojk.java:31-35`, i.e. it is the client), it
registers no server for it, and the bench Pixel's SDP has no such record
(`AA-wireless-UUID search -> 2 bytes: 3500`). The `attempt_aa` code is removed.

Open, in the order they will bite:

- ~~**Which dummy BT profiles this phone actually requires**~~ — largely answered: a HEADSET-class
  profile specifically, because that is the only thing `BluetoothProfile.HEADSET` reads (§6b). We
  advertise HFP HF and HSP HS and nothing else new. Still open: whether either alone suffices, and
  whether the record alone is enough without a completed SLC. Measure before adding PBAP/MAP/A2DP.
- **Whether a prior wired/BT pairing is required** before a cold wireless association. This decides
  whether wireless AA is reachable standalone or only as a handover. Partial answer 2026-09-04
  (Pixel 10, gearhead log): with the phone already BONDED, the box paging it wakes the setup
  service. On `ACL_CONNECTED` gearhead logs `Wireless projection is available`, `previously
  known to have Android Auto UUID`, starts `WirelessSetupSharedService`, and reaches
  `WIRELESS_SETUP_CDM_AND_HU_TRACKER_READY` in ~100 ms. It logs
  `WIRELESS_SETUP_HU_NOT_CONNECTED_TIMEOUT` 5 s later; **that timeout is the HEADSET gate, not a
  dial we owe the phone** (§6b). The box therefore raises a headset link on the same SDP
  conversation (`reconnect::attempt_headset`), and the 30 s ACL hold
  (`BT_ACL_HOLD_SECS` / `/tmp/acl_hold_secs`, `0` disables) is narrowed to a bond exposing
  NEITHER iAP2 nor any audio gateway. The cold, unbonded case is untested.
- **Which route to the headset gate a given phone takes:** HFP with the AT SLC (stock) or HSP with
  none (both public dongles). Both are implemented and tried in that order;
  `BT_AA_HEADSET_PATH=hfp|hsp` (or `/tmp/aa_headset_path`) forces one for a bench run. This Pixel
  accepts the HFP route (outbound HFP SLC in 296 ms, 2026-09-04, §6d); the HSP route is unmeasured
  on it.
- ~~The right `security_mode` value~~ — answered: **8 = WPA2_PERSONAL**, field-proven (stock box capture; the 24/WPA2_ENTERPRISE attempt never associated). `crates/vendor/wireless/src/main.rs` sent 24 until 2026-09-04; fixed.
- ~~**AP or Wi-Fi Direct?**~~ — answered for the bench Pixel: the infrastructure AP works. §2e's
  `WifiInfoResponse` carries `ssid`/`password`/`bssid`, and in the §1 baseline (2026-09-04) the
  phone joined the box AP (DHCP ACK, 5 GHz ch 36) and projected. The phone is reported to hold a
  Wi-Fi Direct group concurrently with STA during a session, and Wi-Fi Direct support is an open
  request against `WirelessAndroidAutoDongle`; no phone measured here has required P2P.
- ~~**Whether the box WLAN sustains AA video concurrently with the BT link**~~ — answered for one
  unit: the §1 baseline ran 339 s of 1280×720@60 with the headset link held, 0 video frames dropped.
- **`WIFI_SETUP_INFO` (11) and the ping pair (8/9)** — required, optional, or vestigial.
- ~~**One bridge or two.**~~ — **DECIDED 2026-09-04: one bridge, one process, two transports.**
  `aa-bridge` has a wireless arm instead of a second daemon.
  - The AOAP-specific code is entirely *setup* (control transfers, re-enumeration, interface claim,
    endpoint discovery); none of it appears downstream of "I have two byte streams".
  - Shared: arbitration, the app-side socket, the copy loop. Not shared: the pump, which stays two
    implementations on purpose (§6c).
  - One process is forced by the supervisor: `arm_aa`'s guard is `pgrep aa-bridge` by NAME, an
    unanchored match, so a second binary called `aa-bridge-wl` would satisfy that guard and
    silently suppress the wired launch.

## 6. Future test point — telephony as its own stream (NOT in this milestone)

**Scope note (historical):** this section is only the type-4 telephony-sink experiment. HFP telephony itself was later implemented (see [`01_SESSION_AND_AV.md`](01_SESSION_AND_AV.md) "Telephony and the Assistant").

Recorded here because wireless brings up the BT stack (radio, pairing agent, SDP server), which
makes the experiment cheap.

**The premise.** AA carries call audio over Bluetooth HFP, not over the projection link. Google's
Head Unit Integration Guide requires it, and the stock firmware complied by running `hfpd`. Evidence
and citations: [`01_SESSION_AND_AV.md`](01_SESSION_AND_AV.md) §1, "Telephony". However, the protocol
defines `AUDIO_STREAM_TELEPHONY = 4`, the reference stack has a `MEDIA_SINK_TELEPHONY_AUDIO`
channel, and the guide says *"current implementations use Bluetooth"*, which describes current
practice, not a wire restriction.

**The question.** Does gearhead open a telephony sink if a head unit declares one (CarPlay-like
in-band call audio over Wi-Fi), or is the head-unit side of that path absent?

**The experiment.** Self-contained and safe to run against the working wired path:

1. Add a fourth entry to `AACapability.audioSinks` with stream type 4, mirroring the MEDIA sink's
   shape. The sink table is single-sourced, so declaration and playback stay consistent.
   Landed 2026-09-03 as the `AA_TELEPHONY_SINK` lever (off by default; channel 2, 16 kHz mono like
   GUIDANCE; logs `telephony sink DECLARED (experiment AA_TELEPHONY_SINK)` at service discovery and
   logs loudly if the phone opens the channel). **Untested**; steps 2 onward owe the answer.
2. Bring up a call with the phone paired for HFP and watch whether a channel-open request ever
   arrives for it. `AA_TRACE_UNHANDLED` already surfaces messages we do not route.
3. If it opens, check what actually flows: sample rate, direction, whether the mic channel doubles as
   the uplink, and whether HFP goes silent or duplicates.
4. Either way, record the result here and close the question.

**RESULT 2026-09-04 — CLOSED: the phone rejects the whole service set.**
Run wireless (the wired arm was unavailable that day) with `AA_TELEPHONY_SINK=1`:

- The phone closed the transport **0.36 s after our SERVICE_DISCOVERY_RESPONSE** carrying the type-4
  sink, on two consecutive attempts (`stream ended` before any CHANNEL_OPEN).
- Its GAL layer then stopped answering our VERSION_REQUEST until gearhead was force-stopped.
- Without the lever the same phone opened channels and streamed video 1 s after discovery.

The phone refuses a head unit that declares the sink (the guard-rail failure mode below). The lever
stays in the code as a record of the experiment and **must never ship on**. The phone-side reason
was not captured (the logcat transport died during the run); the app-side evidence closes the
question.

**Predicted outcome (recorded before the run): it does not open.** Static analysis agreed: gearhead
17.5.663204 knows the *name* `AUDIO_STREAM_TELEPHONY`, but nothing in the decompiled tree opens such
a sink.

**Guard rails.**
- Do not declare it in the shipping SD response until proven. The phone rejects a service set it
  dislikes *whole*; that is how the missing mic source produced `CAR.SERVICE Critical error 2/24`.
  Keep it behind an env lever, off by default, alongside
  `AA_NO_TOUCH` / `AA_SKIP_AUDIO_ACK` / `AA_LEGACY_VIDEO`.
- Run it wired first; wireless adds a transport variable.
- Before touching our code, re-examine gearhead for a channel-open path keyed on stream type 4, not
  only the enum name.

## 6b. Implementation plan (agreed 2026-09-01, after two 3-agent review rounds)

**Shape: the EXISTING `btd` daemon serves wireless AA, additively.** No second binary. Wireless
CarPlay is device-proven and must not regress; each step below keeps it working at every commit.
Governed by the first-come-first-served rule in [`02_ARBITRATION.md`](02_ARBITRATION.md) §0.

Why one process: on the kernel RFCOMM backend the kernel owns PSM 3 and hands out server channels,
so PSM 3 is not contended. **PSM 1 (SDP) is exclusive**: `sdp_server.rs` binds it with a
hand-rolled L2CAP socket and no `SO_REUSEADDR`, so a second daemon gets `EADDRINUSE` and is
silently never advertised.

| Step | Work | Risk | Gate |
|---|---|---|---|
| 1 | ✅ **DONE** — `aa-wireless` binary → library (`proto`, `wpp`, `run_bootstrap`) | none | full suite green, no behaviour change |
| 2 | ✅ **DONE** — `wireless-aa` arm + self-heal in `session_supervisor.sh`; `aa-bridge` stand-down widened to "anyone else owns it" | low | full suite green; `preempt_wireless_for_wired` verified already safe (gated on the CarPlay-only `carplay_transport` flag AND Hot-Handover, default off) |
| 3 | ✅ **DONE** — SDP multi-record server: service table, real UUID matching in all three handlers, size-safe outer sequence, concurrent clients | **highest** | 42 tests (was 29); the pre-existing search test kept **unchanged** and still passing |
| 4 | ✅ **DONE** — AA service registered; second RFCOMM accept thread on channel 4 | medium | CarPlay's channel-1 loop has **zero deleted lines** in the diff |
| 5 | ✅ **DONE** (folded into 4) — AP credentials from the live AP | low | refuses to serve a `wpa_psk`-only AP |

### Step 1 — library

Add `src/lib.rs` exposing `proto`, `wpp` and `run_bootstrap` (exposing only `proto`+`wpp` would force
`btd` to reimplement the tested framing loop). Drop the `[[bin]]` and the `build.sh`
standalone-binary lines. `run_tests.sh` needs no change; `ocbm_install.sh` never had an entry for the
standalone binary.

### Step 2 — flags, before anything can run safely

`session_supervisor.sh`'s `projection_owner()` has **no `wireless-aa` arm and no default**. It
returns `""`, the supervisor treats the box as idle during a live AA session, and it `pkill`s the
daemon on the next wired plug or host edge. The Rust and shell readers of the same file disagree,
and the shell holds the kill switch. Add the arm plus the liveness self-heal that `wired-cp` and
`wired-aa` already have.

`aa-bridge` stands down only on `owner().is_carplay()`, which is false for `WirelessAa`, so a wired
Android phone overrides a live wireless AA claim. Under first-come-wins the predicate is "owner is
neither `None` nor mine", regardless of protocol.

### Step 3 — SDP multi-record (the hard one)

`sdp_server.rs` becomes a handle table (`0x00010000` iAP2, `0x00010001` AAP) with real UUID matching
in **all three** handlers. Matching only `handle_search_attr` is insufficient: `handle_service_search`
answers PDU 0x02 and `handle_service_attr` rejects any handle but the one hardcoded constant, so an
AA search would still resolve to iAP2's handle and the phone would read channel 1.

Rule: AA UUID present and iAP2 absent → AA. `0x1002` PublicBrowseGroup → **both**. Anything else,
including a parse failure → iAP2, as before.

Review findings:

- **"Byte-identical CarPlay SDP" is DROPPED as a goal.** A correct PublicBrowseGroup browse returns
  both records, taking the response from 91 to ~196 bytes, so CarPlay's bytes cannot stay identical.
  Production head units serve several records; serve both.
- **`DE_SEQ16` for the combined blob, now.** Two records leave 59 bytes under `put_seq8`'s 255-byte
  ceiling. Exceeding it asserts, and the release profile is `panic = "abort"`, so a cosmetic
  Android-side edit (a longer service name, a third record) would abort `btd` and stop CarPlay.
- **Concurrent SDP clients.** `listen(fd, 1)` plus run-to-completion `serve_client` is safe only
  while iPhones are the only browsers. A phone may idle on an open SDP channel, so with an AA record
  advertised an idling Android phone can hold PSM 1 while an arriving iPhone's browse goes unserved:
  the documented CarPlay failure ("browses SDP, finds no iAP2 service, disconnects"). **Adding AA
  introduces this regression of a proven path**; fix it in the same change.

Hedge on stock's larger service set: add SerialPort `0x1101` to the AA record's `ServiceClassIDList`
(openauto does; our encoder emits the UUID128 alone).

### Step 3 as built (2026-09-01)

`Service { handle, uuid128, record, name }` table; iAP2 keeps handle `0x00010000`, AA gets
`0x00010001`. `run()` is unchanged for existing callers and registers iAP2 alone; `run_services()`
takes an arbitrary set. **AA is registered in step 4**; this step ships the machinery without
changing what the box advertises.

- `parse_search_pattern` decodes UUID16/32/128 from a `DE_SEQ`, expanding short forms through the
  Bluetooth Base UUID (otherwise a raw `0x1101` never matches a 128-bit class).
- `select_services`: PublicBrowseGroup → all; a matching service UUID → those; **anything else,
  including an unparseable pattern → the first service**. The fallback answers every request an
  iPhone has made exactly as before. (Superseded 2026-09-04: a well-formed pattern that matches
  nothing now returns nothing; only an unparseable or empty pattern falls back to the first
  service. See "A second real defect, found in the Pixel's own HCI snoop" in §6b.)
- `wrap_attr_lists` emits an 8-bit outer length while the body fits and a 16-bit length otherwise.
  The single-record response stays byte-identical, and a third service cannot overflow into the
  assert that `panic = "abort"` turns into a CarPlay outage.
- **Concurrent clients.** `serve_client` runs on a scoped thread, capped at `MAX_SDP_CLIENTS`. This
  replaces the accept-and-serve-to-completion loop with `listen(fd, 1)`, under which an idling
  Android phone holds the single slot and an arriving iPhone's connect goes unserved (the "browses
  SDP, finds no iAP2 service, disconnects" failure).
- `ServiceRecord::extra_class_uuid16` is the §6b hedge, **off by default** to match stock, whose
  record builders emit the 128-bit class alone and which does wireless AA on this hardware.
  openauto differs; only stock is proven here.

Footprint: `btd` 575,448 → 582,584 B (+7 KB), against ~3.4 MB free.

### Step 4 — second accept thread

A separate thread runs `accept_one(4, …)`, mirroring `rfcomm_handle`'s shape, sharing
`session_active`/`ctrl` only through `SessionClaim`, and **touching zero lines of the channel-1
loop**. Kernel RFCOMM multiplexes DLCs over one L2CAP session. Channel 4 must drop cleanly on claim
failure, as channel 1 does.

**Kernel backend only.** `rfcomm_uspace` (opt-in via `BT_RFCOMM_BACKEND=userspace`, used on the Pi)
cannot serve two channels: `open_dlc` returns on the first matching SABM and sends `DM` to any other
channel's, so an AA thread would reject CarPlay's DLC on a shared session roughly half the time. AA
stays excluded from that backend until it is a real multi-DLC multiplexer. Android Auto on the Pi is
out of scope for now (owner, 2026-10-28). Any OCBM install on the Pi is the complete set, AA parts
included, with this backend reporting AA unsupported at run time; the Pi 4 AAOS install/run paths
refuse until that set exists (owner, 2026-11-30).

### Steps 4 + 5 as built (2026-09-01)

The SDP thread registers **both** services; a second thread runs `accept_one(4, ..)` alongside the
untouched channel-1 loop. Both contend for the same `session_active` slot through `SessionClaim`:
the first-come-first-served rule as one `compare_exchange`.

- **Two independent blocking accepts, not a shared poll.** The kernel multiplexes DLCs over one
  L2CAP session, so neither loop can starve the other, and the proven CarPlay path is not edited.
- **Kernel backend only.** Under `BT_RFCOMM_BACKEND=userspace` the AA thread logs a line and returns
  immediately, because `rfcomm_uspace::open_dlc` answers any SABM for a channel it is not serving
  with `DM`; a second accept loop there would reject CarPlay's DLC about half the time.
- **AP credentials come from the running AP**: `wifi_handoff::read_hostapd_ap_config()` (the source
  CarPlay's 0x5703 handoff uses) plus `RADIO_WLAN_MAC` from `/tmp/radio_caps` for the BSSID. The caps
  file is used instead of `/sys/class/net/wlan0/address` because the interface name is an insmod
  parameter on this hardware, not a constant. The address has one definition (since moved to
  `box_common::net::AP_IP`, re-exported by `av.rs`; §6c).
- **`security_mode` is 8**, field-proven from the stock box's working session.
- **The owner flag is claimed after the phone opens the channel**, via `aa_wireless::claim_owner`,
  which stands down if another transport already owns the box and releases ours-only.

Footprint: `btd` 582,584 → 599,264 B, ~5.5× under the free-space budget.

**This is the first change that alters what the box advertises**, so it needs a device test first:
an iPhone must still find iAP2 and project before anything Android is attempted.

### DEVICE RESULT — CarPlay regression gate PASSED (2026-09-01)

Steps 3+4 made the box advertise a SECOND SDP record and serve SDP clients on threads. The gate:
wireless CarPlay still works, tested BEFORE any Android Auto attempt so a failure cannot be confused
with an AA bring-up problem.

- Bench: iPhone 18,4 / iOS 27.0, wired to the Mac for logging only; the CarPlay session is wireless.
  Box running the new `btd` (599,312 B) and the updated supervisor, hand-copied for this bench test.
  **Incomplete install** — predates Rule #1; not a supported configuration, must not be distributed. OCBM is installed and
  updated only as the one complete set (`tools/ocbm_install.sh` or `tools/ocbm_overlay.sh`).
- Result: **wireless CarPlay connected and ran.** `carkitd` reports `CarPlay session is active`.
- **Zero** identification rejects across the whole capture: no `iapreject`, no
  `Identification info rejected`, no `RequiredInfoMissing`, no `OptionalMsgNotValidWithoutRequiredMsgs`.

Two SDP records and a threaded SDP server do not disturb iOS, including a PublicBrowseGroup browse
that returns two records.

**Not** answered by this test: whether the phone *saw* the Android Auto record. `bluetoothd` does
not log SDP browse RESULTS; the "Adding SDP Legacy record" lines in its log are the phone
registering its OWN records. Confirming what the box served needs a box-side or `btmon` capture,
not the iOS syslog.

#### Log filtering, for the next run

`idevicesyslog -p` matches the process name PREFIX, so `-p accessoryd` also captures
`accessoryd(RunningBoardServices)`: 162k lines in two minutes, mostly app-lifecycle noise. Add
`-M RunningBoardServices` (and `-M HMFoundation`) to cut it. Signal lines: `carkitd` session state,
and anything matching `iapreject|Identification info rejected`.

### DEVICE RESULT — the phone now accepts the box as wireless-AA capable (2026-09-01)

**`CAR.BTCapsStore: AAW status (SUPPORTED)`**, up from `UNKNOWN_AND_DONT_TRY_RFCOMM`.

#### What was actually wrong

Android's discovery makes exactly two SDP searches, DID `0x1200` then **L2CAP `0x0100`**, and never
uses PublicBrowseGroup. `select_services` compared pattern UUIDs only against each service's
`ServiceClassIDList` UUID, so the L2CAP search matched nothing, fell through to the single-service
fallback, and returned the iAP2 record alone. Measured on the phone, before the fix:

    [BR/EDR UUIDs]: 00000000-deca-fade-deca-deafdecacaff

and after:

    [BR/EDR UUIDs]: 00000000-deca-fade-deca-deafdecacaff 4de17a00-52cb-11e6-bdf4-0800200c9a66

(`adb shell dumpsys bluetooth_manager`, bonded box entry.) Gearhead gates on that cached set; with
one UUID it did not request SDP.

#### The fix

The "return every service" arm covers `{0x1002 browse, 0x0100 L2CAP, 0x0003 RFCOMM}` (UUIDs every
record carries, which cannot discriminate between services; `UNIVERSAL_UUID16` in `sdp_server.rs`
now also lists `0x1101` SerialPort), plus an explicit empty-pattern guard:
`all()` over zero UUIDs is vacuously true, so a zero-length DES would otherwise return everything.

This matches the known-good oracle. The stock CCPA does not implement SDP: it registers records with
BlueZ (`sdp_record_register`, `sdp_set_access_protos`) and `sdpd` answers, matching against the
record's ACCUMULATED UUID set, which `sdp_set_access_protos` fills with exactly L2CAP and RFCOMM.

The catch-all fallback was KEPT in this change: Android's search now matches and never reaches it.
(Superseded 2026-09-04: a well-formed pattern that matches nothing now returns nothing; the fallback
remains only for an unparseable or empty pattern. See "A second real defect, found in the Pixel's
own HCI snoop" below.)

#### Three things that were believed and were wrong

- **`sdpu_find_most_specific_service_uuid: Bad Service Class ID list attribute` is NOT the bug.**
  That AOSP metrics path recognises only a 16-BIT UUID as the class list's first element, so ANY
  record whose class list holds a UUID128 emits it, including a correct AA record and stock's.
  **It still appears after the fix; its absence is not a success criterion.**
- **The record was never malformed.** All 89 bytes were walked element by element against the
  data-element rules: correct, attribute IDs strictly ascending, body length exact.
- **logcat cannot distinguish the cases.** Gearhead prints the identical
  `"valid UUIDs but doesn't contain AA UUID"` string for `UUID_ARRAY_IS_EMPTY` and
  `UUID_ARRAY_HAS_OTHER_ITEM`. Only `dumpsys bluetooth_manager` distinguishes them.

#### Retest hygiene (learned the hard way)

- Gearhead takes a `DONT_REQUEST` branch and **never calls `fetchUuidsWithSdp()`**; `getUuids()` is
  whatever bond-time SDP cached. **Unpair and re-bond after every push**, or the phone keeps the
  stale list.
- A per-MAC `NOT_SUPPORTED` result is cached persistently. `adb shell pm clear
  com.google.android.projection.gearhead` clears it, and also resets the app's preferences.
- `dumpsys bluetooth_manager` REDACTS MAC addresses; identify the entry by name (`CarLink-0a6c`).

#### Also hardened in the same change

`serve_attr_blob` caps each chunk at 600 bytes regardless of the client's requested maximum. The
server does not read the negotiated L2CAP MTU, and the two-record response grew from 97 to ~205
bytes. An over-large PDU fails with `EMSGSIZE` and closes the channel; an iPhone reads that as "no
iAP2 service" and disconnects.

### WHERE THIS STOPPED — a HEADSET profile is required, proven three ways (2026-09-04)

**Conclusion: a HEADSET-class profile is required.** (git history contains a 2026-09-04 version
titled `CORRECTED` that withdrew this, inferring the phone hosted a wireless-projection record we had
not dialled. That inference was refuted; the measurements are unchanged.)

Three independent sources agree:

1. **gearhead 17.5, decompiled.** The wireless-setup gate is
   `BluetoothProfile.HEADSET.getConnectedDevices().contains(headUnit)` — `pcl.java:80`, with
   `kzt.java:56-64` and `pco.java:24-29` as the state mapping, and `ozb.java:139` widening it to
   `getDevicesMatchingConnectionStates({CONNECTED, CONNECTING})`, so it passes as soon as the
   phone's `HeadsetService` STARTS the connection. Failing it emits
   `WIRELESS_SETUP_FAILED_TO_START_NO_HFP_FROM_HU_PRESENCE`. On success the PHONE opens
   `createRfcommSocketToServiceRecord(4de17a00-52cb-11e6-bdf4-0800200c9a66)` toward the head unit
   (`ojk.java:31-35`) — it is that UUID's client and never its server.
2. **The stock CCPA, with this same Pixel** (`aa_full_session_adapter_20260315.txt:442-607`). `hfpd`
   (nohands, HF role) pages the phone, SDP-reads its AG record (`SDP: Supported features: 12f`),
   opens RFCOMM to the AG channel and runs, in order: `AT+BRSF=63`→`+BRSF: 879`,`OK`; `AT+CIND=?`;
   `AT+CMER=3,0,0,1`; `AT+CLIP=1`; `AT+CCWA=1`; `AT+CHLD=?`→`+CHLD: (0,1,2,3)`; `AT+CIND?`→
   `+CIND: 0,0,0,0,0,5,0`,`OK`. No SCO *in that capture*, no codec negotiation, no `AT+BIND`. (No
   SCO because no CALL occurred during the capture; `hfpd` is a full HFP unit and stock carried call
   audio on this hardware. This is not evidence that SCO is unnecessary.) **26 ms after that last
   `OK` the phone connects to the box's own AAP RFCOMM record** and the bootstrap runs
   4→5→1→2→3→7→6.
3. **The public dongles** (aa-proxy-rs, WirelessAndroidAutoDongle) register an HS/HF-class record and
   `connect_profile(HSP_AG)` toward the phone as the nudge, with no AT dialogue: a second, cheaper
   route to the same gate (§6d).

Bench negative: the bench Pixel's SDP has **no** `4de17a00-…` record
(`AA-wireless-UUID search -> 2 bytes: 3500`), and zero RFCOMM frames were exchanged in the
2026-09-04 session, because the phone's cache held only our two custom UUIDs and nothing
headset-class to auto-connect to.

#### The gate, read out of gearhead itself

`pco.hT` (decompiled, `jadx_out2/sources/defpackage/pco.java:22-29`) is what gates it:

    pcq h = kzt.h(state, aczv.be());
    if (!requireProfile ? (h == pcq.c || h == pcq.d) : (h == pcq.d)) -> proceed

and `kzt.h` (`kzt.java:56-63`) over `HuBluetoothState(aclConnected, hfpConnected, a2dpConnected, isBonded)`:

    if (hfp || a2dp)      return pcq.d;   // CONNECTED_WITH_PROFILE
    if (bonded || !flag)  return acl ? pcq.c : pcq.b;

We are bonded, so with no HFP and no A2DP this returns only `pcq.c` or `pcq.b`, **never
`pcq.d`**. Whether `pcq.c` is accepted depends on `requireProfile`, a server-side Phenotype flag not
readable from the APK. The experiment below settles it.

#### The experiment that settled it

Hypotheses: `requireProfile` is false and holding the link is enough, or it is true and a profile
is mandatory.

Method: `reconnect::attempt` paused on the "peer has no iAP2 service" arm to hold the ACL open
(`sdp_client::hold_acl`, lever `/tmp/acl_hold_secs`, OFF by default at the time; the default is now
30 s, narrowed as described in §5 and §6d). Result:

| | before | with the hold |
|---|---|---|
| ACL lifetime | 2.26 s | **17.3 s** |
| `waitForHeadUnitConnected timeout` | every cycle | **still every cycle, at 5.06 s, with the link UP** |
| `Creating rfcomm socket ... 4de17a00-…` | 0 | **0** |

**`requireProfile` is TRUE**; holding the ACL is not sufficient. The phone waits for a headset
profile, not for time.

#### A real defect found on the way — CLOSED 2026-09-04

- **Defect:** the CarPlay `reconnect` loop pages every bonded phone every ~66 s and SDP-queries it for
  the iAP2 service. Finding none (an Android phone has none), it returned immediately and dropped the
  ACL it had raised. That page wakes gearhead's setup service; the box hung up 2.3 s later. Box side
  logged `DEVICE_DISCONNECTED reason=0x02` (terminated by local host).
- **Fix:** `sdp_client::query` asks the same SDP channel for the two audio-gateway UUIDs, and
  `reconnect::attempt_headset` connects out to whichever comes back. The link becomes the headset
  link the gate needs. (An intermediate fix searched for `4de17a00-…` on the phone and dialled it; it
  never matched, because no such record exists there.)

#### A second real defect, found in the Pixel's own HCI snoop — CLOSED 2026-09-04

- **Defect:** `sdp_server::select_services` answered a search that matched NOTHING with the iAP2
  record. After bonding, the phone asked for PnP Information (`0x1200`) and Phonebook Access Client
  (`0x112E`) and got "Wireless iAPv2" both times. This makes the phone cache a service class we do
  not implement, and with four records in the table would hand a phone the wrong record for
  `0x111E`.
- **Fix:** a well-formed pattern that matches nothing returns nothing (a zero-length handle list, or
  an empty `35 00` attribute list). The fallback is kept only for an UNPARSEABLE or empty pattern
  (our failure to read the request, not a genuine miss). The browse-group `0x1002` / L2CAP `0x0100`
  arms iOS depends on are untouched.

#### Ruled OUT with evidence — do not re-investigate

- **Class of Device** — byte-identical to stock (`0x200408`), and the phone sees it.
- **EIR** — functionally identical to stock; **neither** advertises the AA UUID. Not a discovery path.
- **Device ID / PnP `0x1200` record** — stock registers none and works.
- **The projection records themselves** — all 89 bytes walked against the data-element rules; correct.
  The phone parses them and caches both UUIDs.
- **Time / ACL lifetime** — the experiment above. The phone is not waiting for a timer.
- **A head-unit-initiated dial of `4de17a00-…` on the phone** — the phone hosts no such record, and
  gearhead is that UUID's client. Refuted with a targeted SDP search and the decompiled call site.
- **`sdpu_find_most_specific_service_uuid: Bad Service Class ID list attribute`** — metrics noise.
  That AOSP path only recognises a 16-bit UUID as the class list's first element, so ANY UUID128-only
  record emits it, including stock's. **It will not disappear when things work.**
- **CDM association** — already present (`CDM confirmed wireless device appeared. ID = 2`).

Verification string: gearhead's
`Creating rfcomm socket for device: <phone-bdaddr> and uuid: 4de17a00-52cb-11e6-bdf4-0800200c9a66`
(tag `GH.WIRELESS.BT`). It is the line that says the gate opened; it was absent in every run recorded
in this section. On the box side the preceding line is
`AA: HFP hands-free link up with the phone (SLC in <n> ms) — waiting for it to open our Android Auto channel`.
(Privacy: the bench phone's Bluetooth address appeared in full in this file until 2026-09-04; it is
redacted above but remains in this file's git history.)

## 6c. The transport pump, as built (2026-09-04)

After the phone associates (§2f), `aa-bridge`'s second arm answers the endpoint the bootstrap
advertised.

**Where.** `box/aa-bridge/src/wireless.rs` (listener, owner policy, TCP<->TCP session),
`pump.rs` (the copy loop and the claim decision; pure, host-tested), `appport.rs` (the single
acceptor for the app side). `main.rs` has the `--wireless` flag and the resident loop; its AOAP code
is unchanged. `tools/session_supervisor.sh` has `arm_aa_wireless` (called from `wireless_up`) and
`aa_bridge_wireless_down` (called from `wireless_down`).

**One definition of the endpoint.** The address is `box_common::net::AP_IP` (moved from `av.rs` on
2026-09-04). `aa-wireless`'s `AAW_IP` default reads the same constant, and `av.rs` re-exports it so
`btd` keeps its `crate::av::AP_IP` path. The port is `aa_wireless::DEFAULT_PORT`; `aa-bridge`
depends on the crate for it. The bootstrap's `WifiStartRequest` and the pump's bind use the same two
symbols, so the compiler enforces §2f's "do not hardcode it in two places".

**It binds the AP address, not `0.0.0.0`,** with a retry loop for the seconds before
`radio_hal.sh wifi_ap_on` has put the address on the interface. A wildcard bind would also expose
the raw, unauthenticated AA stream on `ncm0`, the USB link the macOS app and every bench tool use.

**Two pumps, not one.** The wired pump is bound to usbdevfs bulk ioctls on a raw fd and to a
device-node watchdog; the wireless one is two TCP sockets. They share only `pump::copy_stream`: the
loop, the 16 KiB granularity, the once-a-second per-direction totals. Forcing the wired pump through
a `Read + Write` shim would refactor the path that ships for no benefit. Sharing the arbitration and
the loop, not the I/O, satisfies §5's "only if the AOAP-specific setup separates cleanly".

**The app-side socket is brokered.** Both transports need the SAME `:5277` client: the app opens
exactly one CH_IP relay, after it sees `CT_PROJ_MODE`. Two `accept()` callers on one listener would
race for it, and the WRONG one can win:

1. The wired arm, in its unclaimed wait, polls `accept()` every 250 ms.
2. A phone finishes the bootstrap; `ocbmd` emits `PM_WIRELESS_AA` within 500 ms; the app connects.
3. The wired arm takes the socket up to 250 ms before its own owner poll would have parked it.
4. It spends ~6 s failing to find a phone on USB and drops the socket.

Design: one acceptor thread and one queue; the take is gated on an in-process intent flag the
wireless arm sets BEFORE it writes the owner flag. A shared file cannot provide that ordering:
read-then-write on `/tmp/projection_owner` is a TOCTOU however it is read.

**Owner policy** (`pump::decide_wireless_claim`, unit-tested):

| Owner flag | Action |
|---|---|
| idle | claim `wireless-aa` |
| ALREADY `wireless-aa` | adopt (`btd` claims it at the end of the bootstrap and holds it across the association) |
| anything else, including `wired-aa` | refuse and close |

Released at session end whenever the flag still reads `wireless-aa`.

**Known limit.** `release_owner_if_ours` is ours-only by TOKEN, and this process and `btd` write the
same `wireless-aa` token, so neither can tell its own claim from the other's. `btd`'s session
teardown can therefore clear the flag under a live TCP session here. Bounded: that teardown means
the radio is going away, so the session is over. A proper fix puts a pid or a lock in the flag file,
which changes a format three daemons and the shell supervisor parse.

**`--wireless` makes the process resident.** The listener must be up whenever the box is
discoverable, and `arm_aa`'s `pgrep aa-bridge` guard does not relaunch a live process. The resident
bridge therefore runs the wired arm's precondition gate itself (`main::wait_for_wired_work`, the
conditions `arm_aa` applies in the shell) and parks instead of exiting. Without `--wireless` the
lifecycle is unchanged: exit, and `arm_aa` relaunches. The wired arm's "exiting" log lines are kept
verbatim in both modes so existing greps match; in resident mode a following line states what
happened.

**Hazard specific to wireless.** A phone that leaves Wi-Fi sends no FIN and no RST, and AA is
phone-driven, so both pump directions would block in a read forever while holding `wireless-aa`.
That stands `arm()`, `kill_session()` and `escalate()` down, locking CarPlay out until the process
is killed by hand. `SO_KEEPALIVE` with `TCP_KEEPIDLE=10 / KEEPINTVL=5 / KEEPCNT=3` bounds it at
~25 s. The wired arm's device-node watchdog has no Wi-Fi analogue; the kernel default (2 h idle) is
not one.

**Device-run (2026-09-04):** the pump carried the full baseline session in §1 (phone TCP to `AP_IP:5288`, TLS, video, audio). The bootstrap in front of it is device-proven too (§2f, §6d).

## 6d. The headset gate, as built (2026-09-04)

§2f step 0 is this milestone: **the box must be a headset before the phone will project.**
Everything downstream of the channel-4 socket (the seven messages, the state machine, the AP
credentials) and the direction (the phone dials us) are unchanged.

**Where.**

| File | Contents |
|---|---|
| `crates/bt-common/src/sdp_record.rs` | `HandsFreeRecord`, `HeadsetRecord` and the shared `encode_audio_record`, plus `HFP_HF_RFCOMM_CHANNEL` (5) and `HSP_HS_RFCOMM_CHANNEL` (6) |
| `crates/bt-common/src/sdp_server.rs` | `hfp_hf_service`, `hsp_hs_service`, and the `select_services` no-match fix |
| `crates/vendor/wireless/src/hfp_hf.rs` (new) | the AT client, the HSP no-op, the line framing and the path lever |
| `crates/vendor/wireless/src/sdp_client.rs` | `search_pattern_uuid16`, `scan_hfp_supported_features`, and `Services{ hfp_ag, hfp_ag_features, hsp_ag }` |
| `crates/vendor/wireless/src/reconnect.rs` | `attempt_headset`, `headset_candidates`, `hold_headset_link` / `drain_headset_link` |
| `main.rs` | two more registered records and two inbound accept threads |

**Two routes, both implemented, tried in that order.** AOSP handles them differently:

* **HFP (primary).** Connect to the phone's Handsfree AG (`0x111F`; channel **4** on this Pixel) and
  run the stock AT dialogue verbatim: `AT+BRSF=63`, `AT+CIND=?`, `AT+CMER=3,0,0,1`, `AT+CLIP=1`,
  `AT+CCWA=1`, `AT+CHLD=?` (only when `+BRSF` bit 0 says three-way), `AT+CIND?`. The stock firmware
  proved this route against this phone. (The wideband lever adds exactly one step:
  `AT+BRSF=191` and `AT+BAC=1,2` immediately after it, when the AG's `+BRSF` has bit 9.)
* **HSP (fallback).** Connect to the phone's Headset AG (`0x1112`; channel **3** on this Pixel) and
  send nothing. AOSP arms the SLC timer only for an inbound HFP connection:
  `bta_ag_act.cc:533-540` is `if conn_service == BTA_AG_HFP { start SLC timer } else {
  bta_ag_svc_conn_open }`, and the second branch raises `BTA_AG_CONN_EVT` →
  `BTHF_CONNECTION_STATE_SLC_CONNECTED` → HeadsetStateMachine `mConnected` immediately. Both public
  dongles use this and exchange no AT traffic.

`BT_AA_HEADSET_PATH=hfp|hsp`, or `/tmp/aa_headset_path`, forces one; default is auto. A forced
path never falls back to the other; the lever exists to isolate a failure.

**Channels are read, never assumed.** `sdp_client::query` searches `0x111F` and `0x1112` on the
L2CAP channel the iAP2 search used and takes the RFCOMM channel from each answer, plus the AG's
`0x0311 SupportedFeatures` when present (logged; the SLC acts on the `+BRSF` from the wire
instead). The 3/4 above are this phone's numbers, not constants.

**Inbound too.** A phone whose `PhonePolicy` auto-connects to a bonded headset dials our records
instead of waiting. Two more accept threads serve them, kernel backend only (the userspace RFCOMM
backend cannot serve a second channel without rejecting CarPlay's DLC). The HFP arm runs the **same**
dialogue over the accepted socket: in HFP the hands-free unit sends `AT+BRSF` first regardless of who
opened the channel, and the gateway waits for it.

**No claim, no bootstrap.** `attempt_headset` never takes the `SessionClaim` and never runs
`run_aa_bootstrap`. `run_aa_bootstrap` takes the claim and the owner flag in the channel-4 accept
path when the phone connects, as before.

**Audio on the headset link.** This layer opens SCO: gearhead routes calls over the headset link.
`sco_audio` serves SCO for the life of each headset link; both call directions were proven end to
end on 2026-09-04 ([`01_SESSION_AND_AV.md`](01_SESSION_AND_AV.md) §telephony). The Assistant does
not use this path: it uses the AA mic and guidance channels over Wi-Fi and never sends `+BVRA`. A
2026-09-03 reading of `kxr.java:118-150` that routed the Assistant here was refuted on hardware
2026-09-04 (details in the same section). Policy:

- **Negotiates a codec only under the wideband lever.** Default `AT+BRSF=63` claims no codec
  negotiation, so the AG always opens plain CVSD. With `BT_HFP_WBS` / `/tmp/hfp_wbs` it sends
  `AT+BRSF=191` + `AT+BAC=1,2` and answers `+BCS`
  ([`01_SESSION_AND_AV.md`](01_SESSION_AND_AV.md) §telephony).
- **Never answers an unsolicited result.** `+CIEV`/`+BSIR`/`RING`/`+BVRA` are drained, classified
  and logged (`+CIEV: 6,4` renders as `battchg = 4` against the `AT+CIND=?` names); answering a call
  stays with the driver. Exception: the bench lever `BT_HFP_AUTOANSWER=1` sends `ATA` on the
  ringing edge.

**How long the link is held, and why it is bounded.**

- **Outbound:** hold until the owner flag reads `wireless-aa` (the phone dialled us and the bootstrap
  claimed the box), hold for the whole session, then release. If the phone never dials, release
  after **20 s**. The wait blocks the reconnect loop, delaying any bonded iPhone later in the list
  from returning to CarPlay; 20 s is ~800x the 26 ms stock's phone needed and well past gearhead's
  5 s window. If another projection claims the box during the wait, stand down immediately
  (first-come-wins).
- **Inbound:** no grace and no exit on session end. The phone opened the link and it is the phone's to close;
  dropping it would flip its HEADSET state back to disconnected.

**The `hold_acl` lever is narrowed, not removed.** Its premise (holding an idle ACL past 5 s opens
the gate) is refuted. It applies only to a bonded peer exposing NEITHER iAP2 NOR any audio gateway,
i.e. one with nothing to connect to.

**The loop stops paging while a session is live.** `attempt()` returns early on a `wireless-aa`
owner. Only that token, never "any owner": `flags::owner()` falls back to the legacy
`/tmp/carplay_transport`, so a stale `wireless` there would silently disable the CarPlay reconnect
loop.

**Proven on the bench 2026-09-04:** the outbound HFP dial flips this Pixel's
`BluetoothProfile.HEADSET` (SLC in 296 ms), gearhead dials our AA record, the bootstrap reaches
`Established` over that channel-4 socket, and the session runs (§1 baseline).

**VPN:** gearhead refuses wireless AA while **any VPN** is active on the phone
(`SOCKET_VPN_CONNECTION_ERROR`, logged as a deliberate user disconnect, no retry). adb
reverse-tethering tools are therefore unusable on this bench. After the VPN is removed, the session
returns only once the HEADSET state changes again (a Bluetooth off/on on the phone does it).

### Explicitly NOT doing

- **Loosening `wireless_up()`'s gate.** `wireless: false` means wired-only for BOTH protocols
  (`02_ARBITRATION.md` §0), so the existing gate is correct; this also avoids editing a choke point
  carrying an owner directive and four converging paths.
- A separate AA enable switch: AA rides CarPlay's `wireless:` flag by design.
- Any change to `bt_bringup`: stock's EIR carries **no** AA UUID and still does wireless AA, and its
  CoD is byte-identical to ours (`0x200408`). Verified; leave it unchanged.

### Settleable only on hardware

1. **Does the phone need more than the four records?** Answered for the bench Pixel: no. The four
   records carry the §1 baseline session (2026-09-04). If another phone needs more, the hedges in
   order: `0x1101` in the AA record's class list (`ServiceRecord::extra_class_uuid16`) → a plain
   Serial Port record → A2DP sink, which also yields `pcq.d` and is heavier.
2. **Android's browse pattern.** Answered on the bench Pixel: DID `0x1200`, then L2CAP `0x0100`,
   never PublicBrowseGroup ("What was actually wrong" above; HCI snoop in "A second real defect").
3. **Message ids 8/9/11** — single-sourced; the ping reply is gated off behind `AAW_ANSWER_PING=1`.

## 7. Sources

- `aasdk` (fork used for reading; `NOTICE.md` names `f1xpl/aasdk` as the referenced upstream) — `protobuf/aap_protobuf/aaw/*.proto`, `src/Channel/WifiProjection/`,
  extracted locally under `aa_rebuild/aasdk-main-extracted/`. GPLv3: **read for protocol facts,
  do not copy code.** `WifiSecurityRequestMessage.proto` in that extraction is corrupt (it contains
  a boost test file); the `aaw/` copies are intact.
- `openauto` (same fork) — `src/btservice/AndroidBluetoothService.cpp` (the SDP record) and
  `AndroidBluetoothServer.cpp` (the RFCOMM state machine). Same licence caveat.
- [`aa-proxy-rs`](https://github.com/aa-proxy/aa-proxy-rs) — a Rust implementation of this
  bootstrap; source of the dummy-profile requirement and message ids 8/9/11.
- [`WirelessAndroidAutoDongle`](https://github.com/nisargjhaveri/WirelessAndroidAutoDongle) — field
  reports and the 5288 port convention.
- The stock `ARMAndroidAuto` binary (§2a) — the on-box oracle, and the only source here that is
  known to work against *this* hardware.
