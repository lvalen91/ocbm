# Testing — live session plans and gates

> **STATUS:** CURRENT · single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs 46 (originals in git history and the 2026-08-31 backup). Correct this file in place; do not add a sibling.

What to exercise on hardware, and in what order, so a failure can be read.

## Live session test plan

<!-- absorbed: ../ops/02_TESTING.md -->

Status: executed 2026-07-25. The `'cmnd'` fix held: `RX 0xAA00 -> CertSent` present, SYN-ACK count 2,
full identification and metadata. Kept as the regression checklist for any change to the wireless
transport. Headings mark the hypotheses the run resolved.

Companion to `docs/carplay/05_METADATA_AND_CONTROLS.md`. Scope: written against a CPC200-CCPA box
(`/tmp/carplayd_wl.log`, UART via `host/uart_cmd.sh`); other boxes (C2Air, Pi) have their own bring-up docs.

### The discriminator — one grep, box-side, no phone trace needed

```sh
./host/uart_cmd.sh 'grep -c "RX 0xAA00 -> CertSent" /tmp/carplayd_wl.log' 6
```

`0xAA00` is `RequestAuthenticationCertificate`, the **device's** first message after it accepts the link.
The phone cannot send it while still retransmitting SYN-ACK. `1` ⇒ our ACK reaches the phone. `0` ⇒
it does not.

Faster equivalent (~10 ms earlier): any inbound frame with `ctrl=0x40` (anything that is not
another SYN-ACK) proves the phone's link layer advanced.

```sh
./host/uart_cmd.sh 'grep "datastream. RX" /tmp/carplayd_wl.log | grep -c "ctrl=0x40"' 6
./host/uart_cmd.sh 'grep -c "ctrl=0xc0" /tmp/carplayd_wl.log' 6   # 1 = accepted; 31 = old behaviour
```

> **⚠️ Do not use the three `ctrl=` greps above: they read 0 on a healthy box**, and a 0 on the
> `ctrl=0xc0` line reads as *better* than "accepted". Both log lines are gated behind
> `CARPLAY_EVENTS_LOG`, which no spawn site sets. Use instead
> `grep -c 'outbound sink registered' $L` ≥ 1 (sink installed) and
> `grep -c 'SETUP phase2 DataStream(130)' $L` (phone asked). [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-46-1`.

Not the discriminator: `[datastream] TX(RCS,'cmnd')`. It only proves we wrote the intended bytes, which
was never in doubt.

### Second hypothesis — the write key has never been verified (resolved: the write key is correct)

Pre-run hypothesis text, kept for the procedure. `'cmnd'` is not the only cause of total silence.
`probe_datastream_keys` authenticates the **read** direction only; the write key is *inferred* as the
other half of the HKDF pair. Evidence once cited as confirming the write path
(`iAP2PacketParseBuffer, dataLength: 6/26/9`) is Bluetooth and `POST /command` traffic, so before the run
**nothing written to the DataStream had been observed to arrive.** From our side, a wrong write key and a
wrong message type are indistinguishable.

**Separating experiment (zero risk, one extra frame):** send one frame with an invalid transport kind at
`0x04` (e.g. `'junk'`). Apple's `controlServer_receiveData` rejects an unknown kind with
**`-6717 kFormatErr`**, but only *after decrypting*. So:

- phone logs `-6717` (or any reaction at all) ⇒ **the write path and crypto are correct**; if the link
  still stalls, `'cmnd'` or something above it is the remaining fault.
- total silence ⇒ **the frame never decrypted**; the write key/direction is the fault, not the type.

Run this only if the primary discriminator shows the ACK is not landing. It costs one frame and turns an
ambiguous negative into a decisive one.

### Next hypothesis if the primary fix is insufficient — `'sync'` at offset 0x04 (not needed; `'asyn'` is accepted)

If the ACK does not land after the `'cmnd'` fix, **try `'sync'` first.** It is a two-line change and
matches Apple's own accessory reference.

`CarPlaySDK::_AirPlayReceiverSessionSendiAPMessage` @ `0x272a9c` checks
`AirPlayAccessoryEnabledFeatureIAP`, and when enabled routes to the **DataStream** (independent
confirmation of docs/carplay/05_METADATA_AND_CONTROLS.md's thesis) with `w1 = 1` ("synchronous"). That threads through
`_AirPlayReceiverSessionDataStreamSend` → `SendInternal` → `APMediaDataControlServerSendRequestSync` →
`'sync'` + an 8-byte random messageID + a **10 s** wait (`0x2540be400` ns). For contrast,
`VehicleDataProtocol1Send` passes `w2 = 0` → `'asyn'`. Both kinds are first-class; **Apple uses
`'sync'` for iAP.**

`'asyn'` is judged legal and was the right choice for the first run: `startMessageHandling` never inspects the kind (its
only identity branch is the `'died'`/`'cmnd'` filter), it supports the reply-less case (`cbz x21` guards
the out-reply store), and the phone sends *us* `'asyn'` on this channel. It also avoids a 10 s blocking
round-trip per frame.

**Evidence gap:** the phone-side code that parses our `0x04` is in AirPlaySupport, which extracted
without a usable symbol table. The "`'asyn'` is accepted" conclusion is inferred from the layers above
and below: strong, but not the same evidence class as the `'cmnd'` filter itself.

**Note for branch B:** switching to `'sync'` would NOT have exposed the `'comm'` bug. Both the accept and
reject paths leave the out-reply null with OSStatus 0, so a `'rply'` comes back empty either way. This is
visible only in disassembly, not on the wire.

### Carrier discriminator (which carrier a frame actually took)

`carplayd`'s `Event message received from 192.168.43.1:PORT, … Body N bytes, ID 0xNNNN` is the phone
receiving an accessory `POST /command`. The plist overhead is constant, so the body size names the frame:

| iAP2 frame | plist body |
|---|---|
| 6-byte DETECT | **94 B** |
| 26-byte SYN | **116 B** |
| 9-byte ACK | **97 B** |

Use it to prove which carrier carried each frame. In sess3 the four bodies were `94, 116, 94, 116` and
**no 97-byte body existed**: both DETECT+SYN pairs went over `POST /command`, and only the ACK took the DataStream.

**Corollary, contra docs/carplay/05_METADATA_AND_CONTROLS.md's framing:** `POST /command` is a *working outbound carrier on iOS 27*, not a
dead 2017 mechanism; it delivered every DETECT and SYN in both archived sessions. Only the **inbound**
direction requires the RCS channel.

### Pre-flight gates (do these before starting a session)

1. **Binary identity.** `md5sum /usr/sbin/carplayd` must equal the packed artefact you built. A run
   against a stale binary is worse than no run.
2. **Runtime build identity.** `grep -c "outbound sink registered" $L` ≥ 1 (ungated, `datastream.rs`).
   Do not use `grep -c "TX(RCS," $L` ≥ 3 (retired 2026-08-16): that line is gated behind `events_log()`
   and `CARPLAY_EVENTS_LOG` is never set, so it fails on a correct binary. The old build logged
   `TX iAP2`: non-zero `grep -c "datastream. TX iAP2 "` ⇒ wrong build.
3. **`is_iap` must be true.** If `clientTypeUUID` is absent from the SETUP request the sink is never
   registered, every send falls back to `POST /command`, and the fix is inert while looking like a
   failure. Confirm the `DataStream(130)` line ends `[iAP channel]`.
4. **Phone trace liveness — without spending a session.** Plug any MFi wired accessory (EarPods,
   USB-C→3.5 mm adapter, car cable) in for ~10 s while running
   `idevicesyslog -u <UDID> -p accessoryd --no-colors -o pre.txt`, then `grep -c "LOG;" pre.txt`.
   `> 0` ⇒ `PrintIapPackets` is live, proceed.
   **Do not trust `capture_iphone_carplay.v2.sh`'s PRECHECK**: accessoryd is silent when idle, so it
   warns unconditionally. Measured: 55,001 system-wide `<Debug>` lines with zero from accessoryd.

   **Do not install logging profiles for this gate (2026-09-05).** The gate formerly ended "`0` with
   accessoryd lines present ⇒ the pref is off; reinstall the CarPlay/iapd profile, **reboot**,
   retest." That step is unverified on the current test phone. Measured (separate session, same day,
   iPhone18,4 / iOS 27.0 24A5430a):
   - **iOS 27 rejects any profile carrying a `com.apple.system.logging` payload unless Apple-signed**
     ("invalid signature"), even with no `Enable-Private-Data` key. The payload TYPE is gated, not the
     private-data key; self-signing does not help.
   - **Capture with ZERO profiles.** `carkitd` and `accessoryd` emit DEBUG by default. A 76 s
     no-profile capture that caught a connect produced 202 unique `carkitd` message shapes; a
     22-minute FULLY-PROFILED capture with no connect produced 159. **What matters is whether a
     session connect happens, not whether a profile is installed.**
   - Profiles add only `bluetoothd`/`wifid` volume and `com.apple.bluetooth` unredaction, so the
     **Bluetooth profile is the one worth keeping**. No Apple profile unredacts any `com.apple.car*`
     subsystem, by Apple's design (AccountsAuthKit grants private data to 12 subsystems at once).
   - **OPEN QUESTION (one check):** whether the *network* profile surfaces CarPlay Wi-Fi
     information. Untested; record the result here.
   - For a redacted `%@`, recover the schema **statically from the `carkitd` binary** (mount the IPSW
     root fs, read strings) instead of pursuing unredaction. The `mask.hash` set (52 decorators,
     the BLE pairing path) always renders as `<mask.hash: 'base64'>` and is not recoverable.

   The `LOG;` / `PrintIapPackets` trace is a *preference* historically set by Apple's own CarPlay
   debug profile, a different mechanism from the hand-rolled logging payloads above. The measurements
   therefore do not strictly refute this gate; they rule out installing a profile as the remedy. A zero `LOG;`
   count means "this trace is unavailable on this phone", not "install something".

   **The test phone runs DEVELOPER BETA iOS builds, not public releases.** A phone-side behaviour seen
   here may be beta-only, may change before release, and may differ from a customer's device. With any
   phone-side result that matters, record the exact build (e.g. iOS 27.0 24A5430a); "iOS 27" alone
   is not enough to reproduce or trust the result later.
5. **Arm the log-truncation guard.** `session_supervisor.sh::bound_logs` tail-truncates
   `/tmp/carplayd_wl.log` to 64 KB once it passes 256 KB, which destroys the handshake window.
   Snapshot at ~T+30 s: `cp /tmp/carplayd_wl.log /tmp/hs30.log`.
   **`/tmp` is tmpfs: pull the snapshot off the box before anything reboots.**

### The trace persists — pull it retroactively

**Why: wired CarPlay owns the phone's USB port (owner-stated 2026-09-05).** In a wired session the
iPhone's only port is plugged into the BOX, and `idevicesyslog` needs the phone attached to the Mac, so
there is NO live phone-side capture during a wired session. Two ways to get iOS's own view of a wired
session:

- **(a) retroactive-wired:** run the session wired, unplug the phone from the box, plug it into the
  Mac, and pull the archive (below). The `LOG;` trace lives in the on-device log store; 226 lines were
  recovered from a two-hour-old window, so nothing has to be started before the session.
- **(b) live-wireless:** test on WIRELESS CarPlay, where projection rides Wi-Fi and the phone's USB
  port is free for a live `idevicesyslog -u <UDID> -p accessoryd -o <file>`.

**What this gates:** every check that needs an iOS-side observation is **retroactive-wired or
live-wireless, never live-wired**: the `iapreject` / `Identification info rejected` reason after an
`RX 0x1D03` (decision tree below, docs/carplay/05_METADATA_AND_CONTROLS.md §6.5), Identify acceptance,
and the `AirPlay  Acc  0x40  ACK` row. A wired-arm Identify-shape change (docs/carplay/04_CAPABILITIES_AND_CONFIG.md B3 says "`idevicesyslog -p accessoryd`
on every Identify-shape change") therefore means: run, unplug, re-plug on the Mac, pull. Pre-flight gate 4
(trace liveness) is unaffected — it is done with the phone on the Mac before the session.

Caveats:
- The archive is ~290 MB.
- `--age-limit` is in seconds and must comfortably span the whole session PLUS the time spent moving the phone
  (1800 covers a short session; raise it for a long one; the two-hour recovery above used a wider window).
- Spell out `/usr/bin/log` (see below).

```sh
idevicesyslog -u "$UDID" archive post.tar --age-limit 1800 && tar -xf post.tar -C post.logarchive
/usr/bin/log show --archive post.logarchive --style compact --info --debug \
  --start '<T0 minus 30s>' --predicate 'process == "accessoryd"' > accd.txt
tools/extract_iap2_trace.sh accd.txt
rm -rf post.tar   # ~290 MB
```

Look for the row `AirPlay  Acc  0x40  ACK`: the phone's own record that our ACK arrived. Cross-check
the summary: `AirPlay iPod SYN-ACK` must be **1**, not 31.

Use `/usr/bin/log` explicitly: a shell function shadows `log` in this environment and swallows args.

### Wired view-area resize matrix — Mac-side verdicts only (2026-09-07)

`tools/va_wired_sweep.sh` is the wired counterpart of `tools/va_limit_sweep.sh`. Because the phone's
port is on the box (above), it judges each case from the control socket (`get session`,
`get viewarea`, `viewarea arm|off|request`, `shot`; verbs and reply shapes owned by
docs/host/00_MACOS_HOST_APP.md "Bench control surface"), the app log (`view areas: 2 declared`,
`full TEARDOWN`, `REFUSED`) and the PIXELS of the armed rect. A LOCKOUT is a black rect with the
session alive, scored by mean luminance, not OCR. Run it from a plain Terminal:

```sh
TAP="<x> <y>" tools/va_wired_sweep.sh              # whole matrix; --only L-1280x720 ; --case PW PH AW AH
tools/winshot.sh shot <pid> out.png                  # app window by CGWindowID — occlusion-proof
```

Bench facts the scripts encode:

- **The app dies seconds after a launch from a sandboxed shell** (`sandbox_extension_issue_file_to_process
  failed ... Operation not permitted`). The launch line is unchanged; the caller's sandbox is the
  difference. Launch from a plain Terminal; the sweep aborts if the app is gone 8 s after launch.
- **Never score a screen REGION.** `screencapture -R` returns whatever window is on top; a Terminal
  over the CarPlay picture silently corrupts every verdict. `screencapture -o -l<CGWindowID>` (what
  `winshot.sh` does) renders the window's own content (verified on macOS 27.0 with a partly covered
  window). It fails for a window that is not on screen (hidden, minimised, other Space).

**The Dock `TAP` is pinned but should not be needed.** The button is the pill at the TOP of the Dock
rail (two arrows pointing inward, above the clock); from area 0 it is `tap 133 179` in the app's
0..10000 space. It **moves with the area**, so the return press is elsewhere and no single constant
works. `viewarea request <index>` is therefore the trigger; `TRIGGER_MODE=tap` is only for a
box whose carplayd predates `CMD_VIEW_AREA 0x11`.

**The LOCKOUT thresholds (`BLACK_MEAN=12`, `BLACK_DARK=0.85`) are KNOWN WRONG: do not trust an
ACCEPTED verdict near a floor without looking at the PNG.** A real lockout frame (2026-09-07,
`480x800` in 2160x3840) scored ACCEPTED: the lockout card is sized to FILL the view area, so the
armed rect reads mean luma 40.0 / darkFrac 0.01 (content, not black) while the panel around it is
95% dark. No luminance threshold separates that from a real render; the discriminator is chroma
(coloured app icons vs a flat grey card). Tracked as Known-open 7 in ../ops/04_OPEN_ITEMS.md.

### Negative checks — all must be zero

`datastream. TX iAP2 ` (both = old binary) · `key probe EXHAUSTED` ·
`RX 0x1D03` · `[datastream] decrypt FAILED` · `envelope did NOT parse` (a reassembly failure; `drain_rcs` should make this
impossible. Inbound framing is **16384**, not 1024: `MAX_WRITE = 1024` is our outbound chunking, while
the phone's DataStream path uses `NetSocketChaCha20Poly1305Configure` at 16 KB and `MAX_READ` matches
it) · `[art] INCOMPLETE` · `TX failed after retries` ·
`refusing to install gen` · `tunnel session aborted`

Strings to read every session:
`[features] metadata policy (resolved once): param6=… param7=… subscribe=… skip=…`: the ONLY way to
confirm which tier a running process pinned; it is resolved once per process, so editing
`/tmp/carplay_metadata` mid-run does nothing · `[features] dropping X — it rides Y, which is not
active` (a rider was orphaned by a skip and correctly dropped) · `[art] OVERLONG id=… > declared …`
(duplicated artwork fragment; see docs/ops/05_AUDITS.md §4) · `[meta] seam write failed — reconnecting on next
message` (the sink-eviction bug, fixed 2026-07-29; should no longer appear).

> Note: the app-pushed tier landed 2026-08-10 (`iap2-core/src/config.rs`,
> `features::arm_pushed_policy`). The `/tmp/carplay_metadata` file and `CARPLAY_METADATA` /
> `CARPLAY_METADATA_SKIP` are APP-LESS bench levers only: with an app connected the pushed tier wins and
> editing the file does nothing (carplayd logs `pushed metadata tier ... IGNORED` on a differing push).
> The `echo proven` / `echo extended` recovery and the post-reboot re-arm in this plan apply only to a
> box running without the app. With the app connected, change the tier in the app (Settings > Vehicle >
> Data feeds); on a wired session it takes effect only when `iap2d` restarts (phone unplug and replug).

Informational (record; not failures): `SETUP phase2 stream type N NOT IMPLEMENTED` (record the list;
each is a candidate for the next stream-130-class discovery), `stale connection (gen N) closed`,
`resent SYN only`.

### Decision tree

- **`RX 0xAA00 -> CertSent` present** → `'cmnd'` was the blocker; docs/carplay/05_METADATA_AND_CONTROLS.md §6.1 closed. Follow the log
  forward; whatever stops first is the new frontier.
- **Still many `ctrl=0xc0`, no `0x40` inbound** → *(both counts are always 0 regardless of health;
  see the discriminator warning and pre-flight gate 2 (2026-08-16). Judge by `outbound sink registered`
  instead.)* refuted. First check `grep -c "outbound sink registered"` ≥ 1: if the
  ACK was never written, the bug is upstream (no sink), not on the wire. Surviving hypotheses: the
  `0x08`/`0x1c` fields are not reserved; `'asyn'` is wrong for accessory→phone (try `'sync'` + `'rply'`);
  our seq/ack values. **This branch requires the phone trace**; box logs cannot separate them.
- **`0xAA00` then `0x1D03`** → transport, link and MFi auth all correct; only the Identify payload is
  wrong. Decode the reject body; do **not** reflexively re-add 0x4157/0x4170.
- **Identified but no metadata** → check whether every subscribe logged `→ sent` (8 under `extended`, 3 under `proven`). Have Apple Music
  **playing before** the session so an idle phone cannot cause this.
- **`RX 0x1D03`** → do NOT bisect. Capture the phone's reason:
  `idevicesyslog -u <udid> -p accessoryd -o /tmp/rej.txt` (live — WIRELESS sessions only; on a WIRED
  session the phone's port is on the box, so pull the archive afterwards per "The trace persists"
  above and grep `accd.txt` instead), then
  `grep -E "iapreject|Identification info rejected" /tmp/rej.txt`. It names the param, the message id
  and a reason from Apple's enum (docs/carplay/05_METADATA_AND_CONTROLS.md §6.5). Recovery is to set the tier to `proven` in the app
  (and restart `iap2d` for the wired arm); on an app-less box, `echo proven > /tmp/carplay_metadata`.
- **Identified but only NowPlaying/RouteGuidance** → check the tier the process pinned (the
  `[features] metadata policy (resolved once)` line). With the app connected that is the app's pushed tier;
  app-less, `/tmp/carplay_metadata` should say `extended` (`/tmp` is tmpfs, a reboot reverts to the
  baseline). Confirm the subscribe count line
  `[events] iAP2-tunnel metadata: N subscribes`.
- **Metadata but no artwork** → confirm session 2 is routed (`RX session-2 file-transfer fragment`) and
  that each transfer reaches `[art] complete id=0x… N B (expected N)`. `[art] INCOMPLETE` means
  fragments were lost; `envelope did NOT parse` means reassembly failed.
- **No stream-130 SETUP at all** → the phone never opened an iAP channel; look at `/info` and the
  `enabledFeatures` echo, not at anything this round changed.
  **⚠️ Before concluding "at all", check whether the SETUP is ARRIVING and being REFUSED.** On
  2026-08-10 this row misdirected the diagnosis: the phone asked 33 times a session and the box
  rejected it, a different failure from the phone never asking.

  > **⚠️ Do not use `grep -c "SETUP stream type=130"` (formerly prescribed here): it can never match.**
  > 130 is exempt from the guard that emitted it, so the count is always 0, which reads as
  > "the phone never asked". Use the two greps below. Full reasoning:
  > [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-46-2`.

      grep -c "SETUP phase2 DataStream(130)" /tmp/carplayd_wl.log   # arrived AND reached its handler
      grep -nE "SETUP stream type=|NOT IMPLEMENTED|skipping" /tmp/carplayd_wl.log   # any refusal, whatever guard adds one next

  Non-zero on the first = the phone asked and we handled it. Zero on the first is **not** by itself proof
  the phone stayed silent: a guard can drop the SETUP with no log at all, which is how the 2026-08-10 outage hid. Settle it from the request itself: `touch /tmp/setup_dump` (wireless arm, `av.rs`; the wired
  supervisor arms the same `CARPLAY_SETUP_DUMP` via `/tmp/logtransfer_test` or `/tmp/mainbuffered_test`;
  note those flag files' lever effects now apply ONLY when no host config is in force — with the app
  connected carplayd logs `bench lever(s) … IGNORED`, see `docs/carplay/04_CAPABILITIES_AND_CONFIG.md`),
  reconnect, and read `/tmp/setup_req.N` — each raw SETUP request plist is written before any guard runs.
  A `type 130` entry there with no `DataStream(130)` line in the log = **the box is refusing a stream the
  phone is asking for**, a box-side bug that nothing in `/info` will explain. Nothing in `/tmp/setup_req.*`
  and nothing in the log = the phone never asked (then check `/info` + `enabledFeatures`).
- **Stream-130 SETUP arrives but is SKIPPED** → a SETUP-level guard is rejecting it before its handler
  runs. It legitimately carries no `streamConnectionID` (docs/carplay/05_METADATA_AND_CONTROLS.md §1.3), so any guard rejecting a zero
  or absent scid must exempt it. Symptom set: tunnel pinned at `state=Init`, zero `0x5001`, **A/V
  fully healthy**, and zero `iAPSendMessage` 400s (there are no sends to reject, so absence of
  errors here is not evidence of health). Regression-tested at
  `crates/vendor/receiver/tests/setup_stream_130.rs`; history in docs/carplay/05_METADATA_AND_CONTROLS.md §8.

### Vehicle data / DataStream relay — automated tests

Box side, `crates/vendor/receiver` (run by the `receiver` lines of `tools/run_tests.sh`):

| Test | Covers |
|---|---|
| `tests/ds_relay_setup.rs` | through `AvSession`: SETUP `enabledFeatures` echo of `setup_features.if_proposed` only when proposed; type-130 admission of listed client types only; the proposed-features log line. Own binary (process-global lists, `CARPLAY_WIRELESS_METADATA`) |
| `tests/ds_relay_stream.rs` | real sockets phone ⇄ relay ⇄ seam host: recorded device messages (`fixtures_vdp/*.bin`) reach the host byte for byte; host messages framed with the given envelope fields |
| `src/ds_relay.rs`, `src/info_ext.rs`, `src/vehicle_config.rs`, `src/info.rs` unit tests | block parsing and whole-block refusal, seam layout and resync, `DS_ERR` codes, `/info` merge, `/info` byte-identical when nothing is pushed |
| `tests/fixtures_vdp/info_extensions_navigation.yaml` | the `info_extensions` block the macOS app emits; parsed by `info_ext.rs` tests and compared byte for byte with `VDPInfo.infoExtensionsYAML` by the Swift tests |

macOS app, `host/MacHost/tests/run_tests.sh`: `VDPTests.swift` (OPACK tag table, round trip, captured
frames, fragments; Navigation accessory model; advertised tree and pushed configuration; responder requests,
write echo with the phone's bytes, refusals; `VDPService` values, saved values, reset; `CH_DATASTREAM` seam codec; end to end through `SyntheticOCBMBox.swift`); `main.swift`
(proposed SETUP features: parse, log line, tracker; setting → `VehicleConfig` → YAML and SETUP
echo; VDP stream records from the relay).

### Route guidance, iAP2 feeds, AA session, box robustness — automated tests

Unit tests below. Device results (wireless CarPlay, C2Air) are in each feature's owning doc; Android Auto
features and wired-only paths are not tested on device. Rust, by the named `tools/run_tests.sh` line:

| Line | Tests | Covers |
|---|---|---|
| `iap2-core` | `metadata.rs` `route_guidance_current_list_distinguishes_empty_from_absent`, `now_playing_subscribe_selects_set_elapsed_only_with_now_playing_set`, `now_playing_forwards_set_elapsed_available`; `message.rs` `default_usb_and_tunnel_identify_match_the_pre_phase4_golden`, `add_now_playing_set_and_power_source_change_only_param6`, `param30_limits_from_pushed_config`; `config.rs` `route_guidance_display_limits_resolve_to_param30_subs`; `features.rs` `send_only_rows_now_playing_set_and_power_source`; `iap_tx.rs` `identified_record_lists_the_declared_ids`; `link.rs` `ack_watch_*`, `note_acks_walks_coalesced_packets_without_touching_peer_seq` | `metadata.rs` route guidance / now playing; `message.rs` Identify (byte-identical to the pinned golden Identify with nothing pushed); `config.rs`; `features.rs`; `iap_tx.rs`; `link.rs` `AckWatch` |
| `receiver`, `receiver (mic-uplink)` | `session.rs` `short_opcode0_bodies_are_skipped_without_a_counter_advance`, `key_reissue_is_seen_once_per_bump_by_each_thread`; `server.rs` `flush_is_forwarded_and_answered_unchanged_and_feedback_is_delegate_owned`; `playout.rs` (6 tests: FLUSH forward, default empty reply, host report vs box rx, `INPUT_PLAYOUT` decode, NTP64); `uplink.rs` `counter_memory_resumes_only_the_same_key`, `rearm_with_the_same_key_never_reuses_a_nonce` (`mic-uplink` line only) | short screen bodies; A/V key re-issue; FLUSH → `flushAudio`; `/feedback`; uplink nonce continuity |
| `wireless` | `main.rs` `listener_gate_waits_bounded_and_reports_each_case`, `ch4_connect_during_a_live_pump_session_is_hold_only`; `reconnect.rs` `the_endpoint_listener_is_detected_by_its_listen_row_only` | `:5288` listener wait; hold-only on a live pump session |
| `aa-wireless` | `lib.rs` `version_request_lever_is_off_unless_well_formed`; `proto.rs` `version_request_default_is_empty_and_opt_in_encodes_fields_1_2_4`, `channel_numbers_map_to_centre_frequencies`; `wpp.rs` `opening_version_request_is_empty_unless_fields_are_configured` | `AAW_VERSION_REQUEST` default field-less |

macOS app, `host/MacHost/tests/run_tests.sh`: `GuidanceTests.swift` (`JSONLine`; bench
gestures; `RouteGuidanceModel.swift`; artwork ids; `VehicleProfile.swift` `in:` refusal; Phones model);
`Phase4FeedTests.swift` (`Vehicle/AccessoryFeeds.swift`, 0xA101 / 0xAE03 / 0x5003 encoders);
`AASessionFeatureTests.swift` (`AAMultiTouch`, `AACodecConfigTracker`, `AALinkWatchdog`, cluster sink; cluster off =
byte-identical service discovery); `Phase3Tests.swift` additions (`INPUT_PLAYOUT` encoding, `RTPFlushGate`).

### Session ordering

Do not disable Bluetooth: the WiFi handoff is delivered over the BT iAP2 link, so there is no session
without it. It is also unnecessary: the archive gives BT-Classic control rows **inside the same trace**
as the AirPlay rows (same phone, same daemon instance, same second, one variable).

Change nothing else this session. Eight fixes landed together; seven are structural prerequisites
for reading the eighth cleanly. With the startup race live, a negative result would be uninterpretable.

Near the end, trigger `modesChanged` (change audio app / start-stop navigation) to exercise the closed
re-DETECT routes at no extra cost. Expect `link already up (SYN-ACK received) — not re-DETECTing` or
`resent SYN only`. There is no `resent DETECT+SYN` string in the code: the re-DETECT routes were closed, so the
observable is the ABSENCE of a second `TX detect+SYN` line, not a dedicated warning.

### Regression gate result — 2026-09-04 (after the AA telephony / metadata / tiers / margins / audio-engine changes)

Wireless CarPlay on the day's final app build (`250ec71`+), handed over from a live wireless AA
session by dropping the Pixel: box switched to mode 2 in 1.4 s, pair-verify/pair-setup, app-driven
SETUP negotiated 2400×960@60 HEVC with the RCS DataStream and the alt screen; video 44–60 fps with
0 decrypt failures, touch via HID, now-playing metadata (250 records), navigation over the tunnel,
Siri as AAC-ELD 16 kHz on the voice lane with ducking and the 16 kHz mic uplink, and a phone call,
all owner-confirmed ("Media, Siri, Phone calls work and sound good"). One single-packet voice-lane
underrun in the whole session. AVmon line: `(idle)` on CarPlay means the
iPhone sent no frames because the screen was static (it resumes at 59 fps on a tap); Android Auto
streams continuously, so the same word there would be a fault.
