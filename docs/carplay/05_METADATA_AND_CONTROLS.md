# Metadata, controls and the iAP2 data channel

> **STATUS:** CURRENT · single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs 47, 45, 20, 32, 34, 33, 35 (originals in git history and the 2026-08-31 backup). Correct this file in place; do not add a sibling.

**Contents:** the metadata surface we declare → the DataStream/RCS carrier → SDK research → the GM real-world references → the code audit that closed the loop.

## The metadata surface (declaration rules)

<!-- absorbed: ../carplay/05_METADATA_AND_CONTROLS.md -->

Status: authoritative for the iAP2 metadata plane.

- §1–4: the surface, and what arrived before this change.
- §5: the implementation.
- §6: the device record. Four sessions, ending with the Identify accepted and every declared feed
  arriving over the RCS tunnel.

Outcome: the declaration and subscribe problem is closed. One host-side defect is open: three panes
read empty although the records reach the app (§6.6).

> **⚠️ "One defect remains" held on 2026-07-25, not for the ten days after.** A separate defect broke
> the wireless transport under this surface from 2026-07-31 (docs/carplay/05_METADATA_AND_CONTROLS.md §8), so on
> wireless no records reached the app. The declaration/subscribe conclusions stand and the pane defect
> is still open. On a wireless session, confirm the transport is alive before debugging §6.6.
> Ledger: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-47-1`.


Sources: `spec::IAP2_MESSAGES` (144 ids, direction-typed, asserted by
`declared_message_lists_are_direction_correct`), CINEMO CT5 `libNmeIAP.so`, Apple's R14G17
`AirPlayCommon.h`, and the wired/wireless captures in `docs/ops/captures/`.

---

### 1. Two independent families

Metadata reaches the accessory over two unrelated channels. Do not conflate them.

| | iAP2 messages | AirPlay `/command` plists |
|---|---|---|
| Carrier | iAP2 link — wired `/dev/android_iap2`, wireless the RCS DataStream (docs/carplay/05_METADATA_AND_CONTROLS.md) | AirPlay control connection |
| Content | Track, navigation, telephony, power, library, HID | Session lifecycle, UI mode, audio ducking, night mode |
| Gating | Must be declared in Identify params 6/7, then subscribed | None; the phone sends what it sends |
| Our handler | `iap2-core::metadata` → `emit_json` | `receiver::session::command` |

Only the iAP2 family is discussed below. The `/command` family is fully enumerated in R14G17
`AirPlayCommon.h` (28 commands, `kAirPlayCommand_*`); the host app already categorises all of them.

---

### 2. What the phone can send us

Device-sourced iAP2 messages, from `spec::IAP2_MESSAGES`. Grouped by what they are for; the subscribe
that turns each on is in brackets. Every id below is `Source::Device` — it belongs in Identify param 7,
and its bracketed subscribe (`Source::Accessory`) in param 6. **Feeds that look like these but run the
other way are in §2.1; check there before adding anything to param 7.** Apple's
`Start*`/`*Update`/`Stop*` naming does not imply direction; read the `Source` column in `spec.rs`.

#### Media

| Id | Message | Subscribe |
|---|---|---|
| 0x5001 | NowPlayingUpdate — title, artist, album, genre, composer, app name, duration, elapsed, track n/N, queue index/count, shuffle, repeat, playback status, artwork id | 0x5000 |
| — | Album artwork — iAP2 File Transfer on link session 2, not a message id | implicit in 0x5000 |
| 0x4C01 | MediaLibraryInformation — the library's identity and revision | 0x4C00 |
| 0x4C04 | MediaLibraryUpdate — playlists, artists, albums, tracks as a syncable database | 0x4C03 |

#### Navigation

| Id | Message | Subscribe |
|---|---|---|
| 0x5201 | RouteGuidanceUpdate — destination, current road, time/distance remaining, current maneuver index, guidance state | 0x5200 |
| 0x5202 | RouteGuidanceManeuverInformation — one maneuver: description, road after, distance, exit info (**ExitInfo, id 13, arrives only if the 0x5200 subscribe carries selector 3 SupportsExitInfo; sent since 2026-10-19 as an interim test, arrival VERIFIED live 2026-10-19, §5.8**) | 0x5200 |
| 0x5204 | LaneGuidanceInformation — declared only at tier `extended` and above (`features.rs` `lane_guidance`, `Trigger::RidesOn("route_guidance")`: no `Start*` of its own; rides the 0x5200 subscribe; dropped if `route_guidance` is skipped). **Live-observed 2026-10-19** (tier `extended`, AirPlayTunnel arm, Identify param 30 sub 8 not declared): the box counted 0x5204 messages (9 in one route burst, 16 in another) and the app Lanes card populated; as raw wire bytes still **UNVERIFIED (no archived evidence)**, §5.8. The earlier claimed 2026-07-29 delivery (`0x5204` ×12 beside `0x5201` ×574, `docs/ops/05_AUDITS.md` §"`0x5204` confirmed via `RidesOn`") is **UNVERIFIED (no archived evidence)**: no file under `docs/ops/captures/` contains it (checked 2026-10-19) | 0x5200 |
| 0x10DB | DestinationInformation | 0x10DA |

#### Telephony

| Id | Message | Subscribe |
|---|---|---|
| 0x4155 | CallStateUpdate — **per call**: remote id, display name, status, direction, call UUID, address-book id, label, service, conferenced, disconnect reason, start timestamp | 0x4154 |
| 0x4158 | CommunicationsUpdate — **radio and capability state**: signal strength, registration status, carrier name, cellular supported, telephony enabled, current call count, plus the availability flags that drive dialer button enablement | 0x4157 |
| 0x4171 | ListUpdate — **call history**: the Recents list and Favorites, per-entry | 0x4170 |

`CallStateUpdate` is per-call and only fires when a call exists. `CommunicationsUpdate` is the standing
telephony status. `ListUpdate` is the only source of call history — there is no separate history
message.

#### Device and session

0x4E09 DeviceInformationUpdate · 0x4E0A DeviceLanguageUpdate · 0x4E0B DeviceTimeUpdate ·
0x4E0C DeviceUUIDUpdate · 0x4E0D WirelessCarPlayUpdate · 0x4E0E DeviceTransportIdentifierNotification ·
0x4E04 BluetoothConnectionUpdate · 0x4300 CarPlayAvailability · 0x4303 MatchedDigitalCarKeys

#### Power, apps, accessibility, other

0xAE01 PowerUpdate [0xAE00] · 0xAD01 AppDiscoveryUpdate [0xAD00] · 0xAD04 AppDiscoveryAppIcon
[**0xAD03 RequestAppDiscoveryAppIcons** — a request/response, not the 0xAD00 subscribe; conflating the
two produced the `OptionalMsgNotValidWithoutRequiredMsgs` shape fixed 2026-07-30, §5.3] ·
0x5403 AssistiveTouchInformation [0x5402] · 0x560C VoiceOverUpdate and 0x5610 VoiceOverCursorUpdate
[0x560B / 0x560F] · 0x5701 WiFiInformation [0x5700 RequestWiFiInformation — a one-shot request, not a
Start/Stop pair] · 0x6801 DeviceHIDReport [0x6800] · 0x6807 HIDComponentUpdate [**no accessory
subscribe — §2.1**] · 0xB101 DeviceBluetoothLowEnergyUpdate [**no accessory subscribe — §2.1**] ·
0xDA01 USBDeviceModeAudioInformation [0xDA00]

CINEMO's CT5 head unit implements handlers for nearly all of these
(`On{NowPlaying,RouteGuidance,RouteGuidanceManeuver,CallState,Communications,List,MediaLibrary,
AppDiscovery,Power,BluetoothConnection,DeviceInformation,DeviceLanguage,DeviceTime,VoiceOver,
VoiceOverCursor,HIDComponent,WirelessCarPlay}Update` in `libNmeIAP.so`), so this list is the
achievable surface for a shipping accessory.

#### 2.1 Accessory-sourced — these would be ours to SEND, not receive

Four feeds read like device metadata but run the other way. Apple's `source` field puts the payload on
the accessory and both halves of the Start/Stop on the device: **the phone subscribes to the accessory.**
The payload id therefore belongs in param 6 and its Start/Stop in param 7, the opposite of §2. Params 6/7
cannot be stripped, so a reversed declaration causes an unrecoverable `0x1D03` (§5.6).

| Payload — param 6, ours to send | Its Start/Stop — param 7, phone sends | Declared today |
|---|---|---|
| 0x0D01 RoadObjectDetectionUpdate, Accessory (`spec.rs IAP2_MESSAGES 0x0D01`) | 0x0D00 / 0x0D02, both Device (`spec.rs IAP2_MESSAGES 0x0D00/0x0D02`) | no — would also need ident param 33 RoadObjectDetectionComponent |
| 0xFFFB LocationInformation, Accessory (`spec.rs IAP2_MESSAGES 0xFFFB`) | 0xFFFA / 0xFFFC, both Device (`spec.rs IAP2_MESSAGES 0xFFFA/0xFFFC`) | opt-in (`features.rs` row `location`, Identify param 22); §5.9 |
| 0xA101 VehicleStatusUpdate, Accessory (`spec.rs IAP2_MESSAGES 0xA101`) | 0xA100 / 0xA102, both Device (`spec.rs IAP2_MESSAGES 0xA100/0xA102`) | opt-in (`features.rs` row `vehicle_status`, Identify param 21); §5.9 and the SESSION-CRITICAL opt-in identify components comment block in `message.rs` |
| 0xB102 AccessoryBluetoothLowEnergyUpdate, Accessory (`spec.rs IAP2_MESSAGES 0xB102`) | 0xB100 / 0xB107, both Device (`spec.rs IAP2_MESSAGES 0xB100/0xB107`) | no |

Two ids in §2 are Device-sourced but have **no accessory-sendable subscribe**: both halves of their
trigger pair are Device-sourced. Nothing goes in param 6 for them; only the phone can start them.

* **0xB101 DeviceBluetoothLowEnergyUpdate** (`spec.rs IAP2_MESSAGES 0xB101`) — 0xB100 Start and 0xB107 Stop are both
  `Source::Device`. Declaring 0xB100 in param 6 is a direction error. Our half of this feature is
  0xB102, above.
* **0x6807 HIDComponentUpdate** (`spec.rs IAP2_MESSAGES 0x6807`) — not gated by 0x6800 StartHID, which is Accessory
  (`spec.rs IAP2_MESSAGES 0x6800`) and gates 0x6801 DeviceHIDReport only. 0x6807's counterpart 0x6806 StartNativeHID is
  `Source::Device` (`spec.rs IAP2_MESSAGES 0x6806`).

**Inverted shape in `features::Feature`** (`features.rs`):

| Item | Fact |
|---|---|
| `Trigger::AccessoryFeed { data, start, stop }` | device sends `start`/`stop` → param 7 (`received_ids`); accessory sends `data` → param 6 (`sent_ids`); no subscribe is sent |
| `Trigger::SendOnly { id }` | one accessory-sourced id, param 6 only; no row uses it |
| `Feature::arms: &[Arm]` | `Arm::Usb`, `Arm::AirPlayTunnel`; the BT-time `TransportComponent::Wireless` arm is not an `Arm` and never reads the table |
| `Feature::opt_in` | row declared only when the pushed `metadata.add` names it; `tier` does not select it |
| `Feature::component` | Identify component the row is tied to (`location` → param 22, `vehicle_status` → param 21) |

Opt-in rows (ids: `tools/i2mspec_dump.py --message 0xFFFA|0xFFFB|0xFFFC|0xA100|0xA101|0xA102 --text`, `--message 0x1D01 --text`):

| Row | data (param 6) | start / stop (param 7) | component |
|---|---|---|---|
| `location` | 0xFFFB LocationInformation | 0xFFFA StartLocationInformation / 0xFFFC StopLocationInformation | param 22 LocationInformationComponent |
| `vehicle_status` | 0xA101 VehicleStatusUpdate | 0xA100 / 0xA102 | param 21 VehicleStatusComponent |

The i2mspec text states no dependency between param 21 and 0xA100-0xA102; the pairing is a box rule.

Direction is machine-checked for what we declare: `declared_message_lists_are_direction_correct`
(`message.rs`) asserts every param-6 id is `Source::Accessory` and every param-7 id is
`Source::Device`, and `declared_directions_match_apples_catalog` (`features.rs`) does the same for
the generated table. **This document is not covered by either test** (five §2 entries were wrong until
2026-08-16). Re-derive directions from `spec.rs` (generated verbatim from Apple's `i2mspecarchive`,
marked do-not-hand-edit), never from this prose.

---

### 3. What we asked for before this change

Both transports — `iap2d` wired and the RCS tunnel — sent exactly three subscribes:

```
0x5000  StartNowPlayingUpdates
0x5200  StartRouteGuidanceUpdates
0x4154  StartCallStateUpdates
```

The Identify declaration bounds what those subscribes can return, and it did not match them:

| | Wired `RCV_MSG_IDS` | Wireless tunnel |
|---|---|---|
| 0x5001 NowPlayingUpdate | yes | yes |
| 0x5201 RouteGuidanceUpdate | yes | yes |
| 0x5202 ManeuverInformation | yes | yes |
| 0x4155 CallStateUpdate | yes | yes |
| 0x4E0A / 0x4E0B / 0x4E0E | yes | no |
| **0x4158 CommunicationsUpdate** | **no** | **no** |
| **0x4171 ListUpdate** | **no** | **no** |

---

### 4. What arrived under that declaration, measured

Box log `/tmp/carplayd_wl.log`, wireless session of 2026-07-25, before §5:

| Message | Count | Where it surfaces |
|---|---|---|
| 0x5001 NowPlayingUpdate | 692 (**UNVERIFIED (no archived evidence)** — the archived `2026-07-25_SUCCESS_airplayd_wl_handshake.txt` holds only 4) | Media |
| 0x5201 / 0x5202 RouteGuidance | present | Navigation |
| session-2 file transfer | 2 | album artwork |
| **0x4155 CallStateUpdate** | **3** (110, 122, 127 B bodies — **UNVERIFIED (no archived evidence)**; the only archived 0x4155 in that session is one 5 B body, `2026-07-25_SUCCESS_airplayd_wl_handshake.txt:121`) | Phone, and Call History on hang-up |
| 0x4158 CommunicationsUpdate | 0 | Telephony — empty |
| 0x4171 ListUpdate | 0 | — |

Four categories arrived, not two. Call state worked over the RCS tunnel.

> **⚠️ Re-measured 2026-08-10: the table above is the old floor.** At tier `extended`, same hardware:
> Identify 342 B, `0x1D02` accepted, `0x4158 CommunicationsUpdate` = 2 (measured 0 above). The
> compiled default stays `proven` as the recovery baseline; that is a doctrine decision
> (docs/carplay/04_CAPABILITIES_AND_CONFIG.md), not a measurement. Ledger: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-47-2`.


> **⚠️ Tier `all` is refuted on the AirPlayTunnel arm (device evidence, 2026-08-10).** iOS named three
> `voice_over_cursor` ids in a decoded `0x1D03`. With them skipped, iOS still rejected with a generic
> param-6 objection, so iterative skipping is a dead end. `extended` is unaffected and accepted on this
> arm. Ledger: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-47-3`.


> **⚠️ "Arrive" / "works" below describe the 2026-07-25 session only.** The RCS tunnel was dead
> 2026-07-31 → 08-10 (docs/carplay/05_METADATA_AND_CONTROLS.md §8), so nothing arrived over it in that window. The declaration and
> subscribe findings are unaffected (the failure was one layer below). Wired was unaffected
> throughout. Ledger: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-47-4`.


**Call History is locally derived, not received.** `MetadataWindow.swift` moves `activeCall` into
`callHistory` when a 0x4155 reports the call disconnected, so its entries are calls this session
observed. The Call History tab shows only what happened while connected.

The iPhone's own Recents and Favorites lists (0x4171 ListUpdate; JSON kinds `recentCall` and
`favorite`) had not arrived as of this pre-§5 measurement: across 131 host-app logs there was not one
`recentCall` (**UNVERIFIED (no archived evidence)** for the 131-log census). Since then, three
`0x4171 ListUpdate` frames arrived over the tunnel at tier `extended` after the Contacts & Favorites
consent (§6.6; `docs/ops/captures/2026-07-25_SUCCESS_metadata_declaration_accepted.txt`; byte capture
`2026-07-29_iphone_0x4171_listupdate.txt`). No archived capture shows them surfacing as
`recentCall`/`favorite` kinds in the app; `MetadataWindow.swift` handles those kinds.

**Telephony was the empty tab (pre-§5; one `0x4158` arrived at `extended` on 2026-07-25, two on 2026-08-10 — §4 callout, §6.6).** It is fed exclusively by 0x4158 CommunicationsUpdate:
carrier, signal strength, registration status, active call count, voicemail count, airplane mode, mute,
telephony-enabled.

Two distinct reasons for the two gaps:

1. **0x4158 and 0x4171 are undeclared** *(at the time of this measurement; both are declared at tier `extended`
   and above today, §5.3)*. Neither appeared in Identify param 7 on either transport, so no
   subscribe can produce them. A subscribe for an undeclared id is silently ignored — the 2026-07-24
   wired capture shows `TX 0x4157 StartCommunicationsUpdates` and `TX 0x4170 StartListUpdates` going out
   and nothing coming back. Both subscribes were removed on 2026-07-25 in lockstep with the Identify
   trim; their field lists now live in `features.rs` as `COMMS_FIELDS` and `LIST_GROUPS`.
2. **Everything else was never asked for.** Power, app discovery, media library, VoiceOver, Bluetooth
   connection and the device-info updates are neither declared nor subscribed.

Parsing and display were not the constraint. `iap2-core::metadata` has working parsers for
`communications` (0x4158) and `list_update` (0x4171); a single `metadata::dispatch` call dispatches them;
`MetadataWindow.swift` handles the `communications`, `recentCall` and `favorite` JSON kinds. The
pipeline was complete from the wire inwards; nothing arrived to feed it.

Measuring from the host app's log: it records records #1–3, every 50th, and the first record of each
kind (`if firstOfKind || jsonCount <= 3 || jsonCount % 50 == 0`, `MetadataWindow.swift`). Kind counts
from it are a sample, not a census. Use the box log for counts.

---

### 5. Implementation

#### 5.1 One table

`iap2-core/src/features.rs` is the box-side table from which Identify params 6 and 7 and the subscribe
sequence are all GENERATED, on both transports. Never hand-edit one of the three independently (the
generation invariant, §5.6). Each entry names the `Start*` id we send, the `*Update` ids we expect, and
the field selectors for the subscribe body.

- **Tier selection:** per docs/carplay/04_CAPABILITIES_AND_CONFIG.md, the app's pushed config selects WHICH TIER (and skip list);
  landed 2026-08-10 (§5.2 MIGRATED paragraph).
- **Table content** (ids, selectors, which tier each feature belongs to): compiled, not app-pushed.
- **Opt-in rows** (`location`, `vehicle_status`, `now_playing_set`, `power_source`): selected only by the
  pushed `metadata.add` list (`features::active_for(tier, np, rg, skip, add, arm)`); `active_with_skip`
  never selects them (`opt_in_rows_are_declared_only_by_add`). Row definitions: §5.9.
- The levers of §5.2 are the app-less bench path only.

Before the table, these were three hand-maintained lists in three files, and they drifted: 0x4157 and
0x4170 were subscribed while 0x4158 and 0x4171 were absent from param 7, so iOS ignored both.

Tests:

- `message.rs::ident_info_wired_message_lists_are_byte_pinned` (`message.rs` test) byte-pins BOTH wired
  lists (params 6 and 7) at the proven policy and asserts the full extended-tier id vectors. Its closing
  loop asserts only that every expected update is declared receivable; the sendable half is not asserted,
  because the refuted `rx-only` mode breaks it on purpose.
- Rules 2/3 below: `features.rs` (`no_receive_is_declared_without_its_send`,
  `subscribe_tier_never_exceeds_the_declared_send_tier`).
- Direction: `declared_message_lists_are_direction_correct` (a test assertion, not a compile-time guarantee).

Field ids come from Apple's `iap2messages-internal.i2mspecarchive` via `tools/i2mspec_dump.py`, which
decodes the NSKeyedArchiver graph the Simulator ships. `tools/i2mspec_dump.py --message 0x4158 --text`
prints a message's full parameter table, types, enum values and notes. It is the authority for TLV
parameter ids; do not hand-derive them.

#### 5.2 Tiers

| Tier | Contents | Default |
|---|---|---|
| `Proven` | NowPlaying, RouteGuidance, CallState — the pre-expansion baseline | compiled default AND the app's shipped default (`VehicleProfile.swift` `metadataTier` default); the recovery baseline |
| `Extended` | + Communications, ListUpdate, Power, AppDiscovery, LaneGuidance, Destination, device info | device-accepted on the AirPlayTunnel arm (2026-07-25, re-measured 2026-08-10); **no recorded run on the WIRED Identify** (`message.rs` `ident_info_wired_message_lists_are_byte_pinned`: "The wired A/B has not been run") |
| `Capability` | + VoiceOver, VoiceOver cursor, AssistiveTouch, MediaLibrary | off — tier `all` **refuted as a whole on the AirPlayTunnel arm** (named `voice_over_cursor` ids, then a generic reject with them skipped; which Capability feature(s) beyond that are refused is not isolated; 2026-08-10, §4 callout; `docs/ops/captures/2026-08-10_TUNNEL_IDENT_REJECT_tier_all_voiceover_cursor.txt`) |

`Capability` is separated because those four declare that the accessory *does* something — renders
VoiceOver, hosts AssistiveTouch, browses the library — which changes how iOS drives the head unit,
not just what it reports. Everything in `Extended` only reports state.

`rx-only` (param 6 at the baseline, param 7 grown) is a **documented dead end**, kept only so the
experiment is not repeated: it constructs the condition Apple's reason enum calls
`OptionalMsgNotValidWithoutRequiredMsgs` (§6.2).

The compiled default is `proven`, an interim safety floor per docs/carplay/04_CAPABILITIES_AND_CONFIG.md (compiled box-side defaults for
configurable values are to be retired as the app-pushed config covers tier selection). A build that
defaults to a declaration the device may reject cannot hold a session, and the failure is
unrecoverable within it.

Levers: box-side, app-less bench only since the 2026-08-10 migration below (with an app connected the
pushed tier wins). They are resolved once per process (not per Identify) and cached: editing the file
mid-run has no effect until the daemon restarts, which matters for the long-lived `iap2d`.

```
CARPLAY_METADATA=proven|extended|all|rx-only     # environment
/tmp/carplay_metadata:  extended skip=call_history   # on-box file, same values plus a skip list
CARPLAY_METADATA_SKIP=power,destination          # environment equivalent of skip=
```

- The file is read **unconditionally** (`file_setting()` is always called).
- Only the tier *word* loses to `CARPLAY_METADATA`. The `skip=` lists **concatenate**, so the file's
  `skip=` applies even when `CARPLAY_METADATA` sets the tier.
- `/tmp` is tmpfs on the box, so a reboot always returns to the compiled default; an experiment cannot
  strand a working session. **Re-arm after any box reboot** with `echo extended > /tmp/carplay_metadata`.

**MIGRATED 2026-08-10 (docs/carplay/04_CAPABILITIES_AND_CONFIG.md B3) — these levers are now the APP-LESS BENCH PATH ONLY.** Tier
selection rides the app-pushed `metadata: {tier, skip, add}` section.

- **Emitters.** The app emits the section in every config push. macOS: Settings ▸ Vehicle ▸ Data feeds ▸
  Metadata declaration + Skip features (`VehicleTab.swift` Data feeds section; emitter
  `SettingsWindow.swift` `metadataYAML`; pickers offer proven/extended/all only). Android: `tier` only,
  no skip (`VehicleConfigYaml.kt` `metadata:` emit). Shipping value `proven`, byte-equivalent to the
  compiled floor.
- **Arming.** Each daemon arms it once per process before its Identify: iap2d at startup and again at
  SendIdentify, carplayd per control connection (`iap2d/src/main.rs` at startup and at SendIdentify,
  `carplayd/src/main.rs` config load), via `iap2_core::config::Iap2Config::arm_metadata_policy`
  (`config.rs`) → `features::arm_pushed_policy_with_add` (`features.rs`). First-arm-wins; the snapshot
  holds tier + skip + add, so one link's declaration and its subscribes always come from one snapshot.
- **Add.** `metadata: {tier, skip, add}`; `add` names opt-in rows (`location`, `vehicle_status`,
  `now_playing_set`, `power_source`).
  `features::resolve_add` refuses unknown names and tier-row names
  (`[features] pushed metadata.add '<name>' REFUSED ...`). `add` without `tier` is refused
  (`[iap2-config] metadata.add ... REFUSED — no metadata.tier ...`). `add` absent = params 6/7, subscribe
  sequence and Identify bytes unchanged on every arm (`message.rs` tests
  `no_add_is_byte_identical_on_every_arm`, `add_never_reaches_the_bt_time_identify`,
  `add_does_not_change_the_subscribe_sequence`). The bench levers carry no add list. Component and arm conditions, host emitters: §5.9.
- **Precedence:** **pushed > env > file > compiled `proven`**. With an app connected the re-arm
  instruction above has no effect; raise the tier in the app. The app-pushed path REFUSES `rx-only`,
  and the app re-pushes on every SUBSCRIBE, so no re-arm is needed.
- **When a CHANGED tier takes effect differs per arm** (arming is first-arm-wins per process). carplayd
  is spawned per session, so the AirPlayTunnel arm picks up a new tier on the next session. iap2d is
  long-lived and survives app teardown, so the WIRED arm changes only when iap2d restarts: a phone
  unplug/replug (the gadget goes un-CONFIGURED, iap2d exits, `projection_up.sh` respawns it), NOT an app
  reconnect. A differing push against an already-armed process logs `pushed metadata tier … IGNORED`.
- **Scope.** The pushed tier governs the WIRED and AirPlayTunnel Identifies only. The BT-time Identify is
  unreachable from it: its params 6/7 are a hardcoded list in `message.rs`'s `TransportComponent::Wireless`
  arm that never consults the policy, so the byte-pin (§5.3) is structural. Do not wire the tier into
  that arm to "fix the inconsistency".
- **BT-time Identify sizes.** The only pushed input that changes it is `carplay_start_session.wireless`
  (02_SESSION_LIFECYCLE.md §4.5), applied to the pinned body after the builder (`bt_driver.rs` `bt_identify`):
  301 B lever off (pinned); 305 B with the lever (`0x4301` appended to param 6, `0x4300` to param 7); 309 B with
  `theme_assets` too (sub 5 `TransportSupportsThemeAssets` appended to param 24). `theme_assets` without
  `wireless` changes nothing. Pinned by `bt_driver.rs` test `bt_identify_is_the_pinned_body_unless_the_lever_is_on` (name length
  `CarLink-b0df`). Device: 305 B and
  309 B both answered `IdentifyAccept` (conditions in §4.5 there).
- **Skip.** A pushed `skip` list REPLACES the bench lists rather than concatenating, so app intent is
  never mixed with stale on-box experiment state.

**gm_ccpa pushes no tier.** The gm_ccpa app runs the receiver in-process (`carplay-jni`) with a static `/info` and `CARPLAY_WIRELESS_METADATA=1`; no `metadata:` section is pushed and no `arm_metadata_policy` call exists under `host/gm_ccpa`, so its tunnel Identify uses the compiled/env/file default (`proven`). **UNVERIFIED** beyond that code search: no run has confirmed the declared tier on that host.

#### 5.3 What the declaration became

Wireless tunnel, `extended`: the shape iOS accepted (~342 B Identify: 340 B plus 2 B for
`0xAD03 RequestAppDiscoveryAppIcons`, added to `app_discovery`'s param 6 on 2026-07-30, `features.rs`):

```
param 6  0x5000 0x5002  0x5200 0x5203  0x4154
         0x4157 0x4159  0x4170 0x4172  0xAE00 0xAE02  0xAD00 0xAD02 0xAD03  0x10DA 0x10DC 0x10DD
param 7  0x5001  0x5201 0x5202  0x4155  0x4158  0x4171  0xAE01  0xAD01 0xAD04
         0x5204  0x10DB  0x4E09 0x4E0A 0x4E0B 0x4E0C 0x4E0D 0x4E0E
```

Every Start is paired with its Stop except `0x4154 StartCallStateUpdates`, whose unpaired form is
device-accepted and deliberately left alone (§6.3). See §5.6 rule 1. Wired is this unioned with its own floor
(`SENT_MSG_IDS`/`RCV_MSG_IDS` in `message.rs`, unioned in `build_ident_info`), which additionally carries the
call-control cluster (0x415A–0x4161) in param 6 and 0x4E0A/0x4E0B/0x4E0E in param 7 — and is NOT affected by `skip=`
or by the pushed tier. The AirPlayTunnel arm uses the table alone (`message.rs`, `AirPlayTunnel` branch of `build_ident_info`). `0x5204` in param 7 is
legal only while `0x5200` is in param 6; `active_with_skip` drops `lane_guidance` when `route_guidance` is skipped
(`features.rs`).

The Bluetooth-time Identify is untouched by the tier and must stay that way (sole exception: the
`carplay_start_session` lever, §5.2): docs/wireless/00_WIRELESS_CARPLAY.md recorded iOS
rejecting params-6/7 growth there twice, breaking the WiFi handoff. Those rejects carried only the
generic marker, so what they objected to was never established (§6.2).

#### 5.4 Bug fixed on the way

`start_list_updates` sent RecentsListProperties(1) and FavoritesListProperties(6) as **empty** groups.
iOS ignores an empty group, so call history could not have arrived even had 0x4171 been declared. The
table nests the per-entry field selectors, which is what Apple's 0x4170 definition requires.

#### 5.5 Parsers and display

New parsers in `metadata.rs`: `power`, `app_discovery`, `app_icon`, `lane_guidance`, `destination`
(Q10.22 fixed-point coordinates), `device_update`, `bluetooth_connection`, `voice_over`,
`voice_over_cursor`, `assistive_touch`, `media_library`. One `dispatch` function serves both
transports; `dispatcher_handles_every_declared_update_id` asserts it covers every id the table
declares receivable.

`MediaLibraryUpdate` is summarised (library id, revision, items in frame) rather than mirrored. A full
sync is a paged database of tens of thousands of items and CarPlay draws its own browse UI.

The host app gains Apps, Power, Device and Accessibility categories, and `KeyValuePane` replaces the
one-off telephony pane. Unmapped kinds still land in the category's event list, so nothing is lost.

#### 5.6 Declaration rules iOS enforces

Learned from the device, not inferred. Enforcement:

- Rule 1: structural in `features.rs`. The `Trigger` type makes an unpaired Start a deliberate,
  evidence-carrying `UnpairedStart` (`0x4154` is the only one, guarded by
  `unpaired_starts_are_exactly_the_documented_exceptions`), and
  `every_start_is_paired_with_apples_own_stop` checks the Stop is Apple's own.
- Rule 2: rider dependencies (`Trigger::RidesOn`) plus the test `no_receive_is_declared_without_its_send`.
- Rule 5: structural in `features.rs` (`Trigger::AccessoryFeed`), checked by
  `declared_directions_match_apples_catalog`, `every_start_is_paired_with_apples_own_stop`,
  `no_receive_is_declared_without_its_send`.
- Rule 3: a test assertion (`subscribe_tier_never_exceeds_the_declared_send_tier`).
- Rule 4 (consent): not encoded; not representable as a protocol invariant.

1. **A `Start*` must be declared with its `Stop*`.** Omitting the Stop returns
   `RequiredInfoMissing` against the Stop id and rejects the whole feature (§6.3). Declaration is a
   capability statement, not a promise of traffic — we never send a Stop and declare them all anyway.
   Destination Sharing additionally requires `0x10DD DestinationInformationStatus`.
2. **A receive must not be declared without its send.** Apple's reason enum names this
   `OptionalMsgNotValidWithoutRequiredMsgs`; it is what refuted `rx-only` (§6.2).
3. **A subscribe for an id param 6 does not declare is silently ignored** — no error, no data.
   0x4157/0x4170 were sent this way with nothing coming back (§4).
4. **Some feeds need user consent.** 0x4170 prompts for Contacts & Favorites on the iPhone. The prompt
   is driven by the iAP2 declaration, not by any Bluetooth profile (§6.4).
5. **An accessory feed's device Start/Stop go in param 7 only, with its data id in param 6**
   (0xFFFA/0xFFFC with 0xFFFB; 0xA100/0xA102 with 0xA101). From Apple's `source` field (§2.1), not from a
   device result; not verified on hardware.

A `0x1D03` is unrecoverable within a session: params 6/7 are in `REQUIRED_IDENT_PARAMS`, so the retry is
byte-identical, the second reject aborts, and the session is cleared with no auth, no identify and no
subscribes. Recovery is `CARPLAY_METADATA=proven` app-less, or `proven` in the app's Metadata declaration picker when an
app is connected (the pushed tier wins, §5.2), pinned by test (`proven_tier_is_the_device_accepted_baseline`) to the
pre-expansion ids.

#### 5.7 Not included

Call control (0x415A–0x4161: initiate, accept, end, swap, merge, hold, mute, DTMF) stays wired-only.
It is command capability rather than metadata, and its ids have never been wire-captured on this
project's hardware. Adding it to the tunnel is a separate, deliberate change. Per docs/carplay/04_CAPABILITIES_AND_CONFIG.md this is a
per-transport sequencing decision (pushed config needs per-transport-arm applicability, docs/carplay/04_CAPABILITIES_AND_CONFIG.md),
not a permanent box-side scope policy.

#### 5.8 Subscribe selectors and parse coverage for RouteGuidance (added 2026-10-19)

Checked against Apple's catalog (`tools/i2mspec_dump.py --message 0x5200|0x5201|0x5202|0x5204 --text`) and the
code, because selectors gate whether fields exist at all.

**What we send.** `metadata::start_route_guidance` (`metadata.rs`) builds: id 0 `RouteGuidanceDisplayComponentID`
= 42 (matches Identify param 30, `message.rs`, param 30 block) + selector 1 `SourceName` + selector 2
`SourceSupportsRouteGuidance` + selector 3 `SupportsExitInfo` (18 B body). Nothing else.

**Change (2026-10-19, ExitInfo test).** Selector 3 is sent UNCONDITIONALLY (`metadata.rs`). The body
was 14 B with selectors 1/2 only, so the tunnel-arm link frame grows 30 B -> 34 B.

- Motivation: an iPhone-side capture showed iOS holding gated 0x5201 ids 21/23 in carkitd's dict while
  stripping them from the wire, and a 13-maneuver 0x5202 burst on a highway route carried ids 0..11 only
  while the iPhone itself displayed "Exit 9".
- Identify is unchanged (0x5200/0x5203 were already declared, `features.rs` `route_guidance`).
- Placement is test/interim: per docs/carplay/04_CAPABILITIES_AND_CONFIG.md the selector set should become app-pushed config.
- Result: "Verified 2026-10-19" below.

**Verified 2026-10-19 (live, tier `extended`, AirPlayTunnel arm via carplayd, highway route; route data deliberately not recorded here).**
1. *Control:* with selectors 1,2 only (body 14 B, tunnel frame 30 B) a 13-maneuver 0x5202 burst carried param ids 0..11
   only: no id 12 (LinkedLaneGuidanceInformation), no id 13 (ExitInfo).
2. *Treatment:* with selector 3 added (body 18 B, frame 34 B; iPhone-side accessoryd log shows the accessory 0x5200 with
   param ids 0,1,2,3) iOS delivered ExitInfo: the macOS app's "Exit Info (raw)" card showed `exitInfo: Exit 9` on maneuver
   idx 6 (maneuverType 53 = Change Highway Right) of an 18-maneuver route, in two successive route bursts; the app logged
   "iAP2 metadata: exitInfo seen on maneuver idx 6"; the box logged 36x 0x5202 and 16x 0x5204. Other maneuvers had none.
   Conclusion: the gate is real, selector 3 suffices, and the parser path (0x5202 id 13 -> `exitInfo` JSON -> app) works
   end to end.
3. *Not proven:*
   - (a) The iPhone-side capture (`idevicesyslog -p accessoryd -p carkitd`) caught 0x5201 frames but dropped the
     0x5202/0x5204 burst (stream drop), so id 13 was never seen as raw wire bytes *on this OCBM box*; the evidence is the
     box parser's JSON (only id 13 yields `exitInfo`). Follow-up 2026-10-19, second accessory type (stock CPC200 with
     patched ARMiPhoneIAP2 v6): the same iPhone-side capture caught the 0x5202 frames: accessory 0x5200 ids [0,1,2,3], a
     20-maneuver burst with id 13 on one maneuver, text "Exit 9" decoded from raw wire bytes. Raw hex still not archived.
     Ledger `R-49-13`; CPC200 `ARMiPhoneIAP2_patches/02_nav_patch.md` §6c. The raw-hex lever (below) was built but left off.
   - (b) One exit, one route, no off-ramp (maneuver type 8/22/23) tested.
   - (c) Whether the NEXT MANEUVER card renders the exit text was not observed.
   - (d) The logs/screenshots hold route data and are NOT archived in `docs/ops/captures/`: **UNVERIFIED (no archived
     evidence)** as files. Next action: archive a scrubbed raw capture.
4. *Lane guidance (0x5204):* delivered live at tier `extended` on the tunnel arm without Identify param 30 sub 8 declared
   (counts above; Lanes card populated). This is live-observed evidence replacing the unarchived 2026-07-29 "x12" claim,
   but there is still no archived raw capture. On the wire the pre-change 13-maneuver burst had NO id 12 on any maneuver
   although 5 lane records (0x5204 LaneGuidanceIndex 0..4) arrived: maneuvers are not linked to lane records on the wire.
   The app's "for maneuver #N" label (`MetadataWindow.swift`, "for maneuver #" label) is built from the 0x5204 record's own `guidanceIndex`
   (`MetadataWindow.swift`, lane `guidanceIndex` handling, box JSON `guidanceIndex`), i.e. the app's reading of that index as a maneuver number;
   that mapping is **UNVERIFIED (no archived evidence)**.
5. *iPhone-side wire evidence works:* accessoryd logs one `LOG; ...; iPod|Acc; ... payload(len=N chk=..)=<hex>` line per
   iAP2 frame, including mid-route; carkitd logs the pre-wire dictionary keyed by numeric ids. Decoding 25 wire 0x5201
   frames showed ids 0..20 only while carkitd's dictionary also held id 21 (timezone) and id 23 (charging list), so
   selectors 4/5 gate ids 21+ the same way (inference; selectors 4/5 NOT yet sent to confirm). This also explains the old
   "iPhone sends all 21 fields" note: 21 is what iOS sends with selectors 1,2 only.
6. *Code state:* committed in `bbf3325`; the test build went to the box as a bench development push (a unit carrying
   hand-copied parts is INCOMPLETE and must not be distributed). Selector 3 unconditional (`metadata.rs`, comment marks it
   test/interim); selectors 4/5 unsent; app change = Exit Info (raw) card + os_log in `MetadataWindow.swift`. Open
   follow-up: make selectors 3/4/5 part of the app-pushed config.

**Raw route-guidance hex lever (added 2026-10-19, bench/logging only, OFF by default).** `touch /tmp/carplay_rg_hex`
on the box (or spawn the daemon with `CARPLAY_RG_HEX` set) and both receive paths — wireless `receiver::events`
(`events.rs`, tag `[events]`) and wired `iap2d` (`iap2d/src/main.rs`, tag `[iap2]`) — print every received
0x5201/0x5202/0x5204 body as `[events] rg-hex 0x5202 (N B) off=0000: <hex>`, 128 B per line, capped at 1024 B per
message with a `...(+K B truncated)` marker (`iap2_core::metadata::log_route_guidance_hex`, `metadata.rs`).
The file is checked per route-guidance message, so `rm /tmp/carplay_rg_hex` disarms it without a restart; `/tmp` is
tmpfs, so a reboot disarms it too. The lines land in the daemon's own log (`/tmp/carplayd_wl.log` wireless,
`/tmp/carplayd.log` / `/tmp/iap2d.log` wired), which ocbmd tails onto CH_LOG (`ocbmd/src/main.rs` log-source table) into the
app's box log (`box-*.log` in the app's `Library/Logs/Carlink/` log directory, `FileLogger.swift`). Bodies carry
road/destination text — arm it only for a capture.

**What Apple's catalog gates behind selectors** (selector 3: sent since 2026-10-19 and verified, above; 4/5 not sent):

| 0x5200 selector | Apple note | Field it unlocks | Parsed by us? |
|---|---|---|---|
| 3 `SupportsExitInfo` | "Must be included to receive ExitInfo in RouteGuidanceManeuverInformation" | 0x5202 id 13 `ExitInfo` | yes (`metadata.rs` `route_maneuver`, host `exitInfo`) — requested since 2026-10-19 (interim test); arrival VERIFIED live 2026-10-19 (see above) |
| 4 `DestinationTimeZoneOffsetMinutes` | "Must be included to receive DestinationTimeZoneOffsetMinutes" | 0x5201 id 21 | yes (`metadata.rs` `route_guidance`) — never requested |
| 5 `EVChargeInfo` | gates DestinationChargingInfo, ChargingStationInfo, ArrivalBatteryLevel, DepartureBatteryLevel, CompletedTripBatteryLevel | 0x5201 ids 22–26 | only id 24 (`metadata.rs` `route_guidance`) — never requested |

The `start_route_guidance` comment in `metadata.rs` records that ExitInfo/timezone/EV are gated by ids 3/4/5.
Withholding is verified live 2026-10-19 for selector 3 and 0x5201 ids 21/23 (above); the raw-wire evidence is not
archived, so it is **UNVERIFIED (no archived evidence)** as files. Selector 4/5 withholding is inferred from the
iPhone-side decode, not tested by sending them.

Selectors 1/2 are sent, and the fields they unlock (0x5201 id 19 `SourceName`, id 20 `SourceSupportsRouteGuidance`) are
NOT decoded by `iap2_core::metadata::route_guidance` (`metadata.rs`); only the box-side typed decoder
`carplay_metadata::tlv::parse_route_guidance` reads id 19 (`crates/vendor/metadata/src/tlv.rs`, `route_guidance` constants), and that feeds
only the box log summary (`receiver/src/events.rs`), not the host JSON.

**Ids the host-bound parsers drop** (no match arm; `_ => {}`):

* 0x5201: 0 (component id), 15 `RouteGuidanceVisibleInApp`, 16 `LaneGuidanceCurrentIndex`, 17 `LaneGuidanceTotalCount`,
  18 `PresentLaneGuidance`, 19 `SourceName`, 20 `SourceSupportsRouteGuidance`, 22 `DestinationChargingInfo`,
  23 `ChargingStationInfoGroup`, 25 `DepartureBatteryLevel`, 26 `CompletedTripBatteryLevel`.
  (`carplay_metadata::tlv` additionally omits 13/14/21/24 but does read 19.)
* 0x5202: 0 (component id), 10 `JunctionElementAngle`, 11 `JunctionElementExitAngle`, 12 `LinkedLaneGuidanceInformation`
  (`metadata.rs` `route_maneuver`; `tlv.rs` `parse_route_guidance_maneuver` also omits 8/9).
* 0x5204: 0 (component id) and 3 `LaneGuidanceDescription` (`metadata.rs` `lane_guidance`).

Because 0x5201 ids 16–18 and 0x5202 id 12 are dropped, lane guidance cannot be tied to its maneuver or gated by
`PresentLaneGuidance` on the host side today (and the 2026-10-19 wire burst carried no id 12 anyway). Identify param 30 omits sub 8
`MaxLaneGuidanceStorageCapacity` unless the app pushes it (`iapConfig.routeGuidanceDisplay`, below), which Apple's note says "must be included to receive Lane Guidance"
(`message.rs`, param 30 comment); that code comment records that the claimed 2026-07-29 `0x5204` delivery contradicts the
gate, but that capture is not archived (§2 table row for 0x5204), so the gate is **UNVERIFIED either way** (2026-10-19: 0x5204 was live-delivered without sub 8 declared, which weighs against
the gate, but is counted at the box, not an archived capture).

**Param 30 limit subs 2-8.** Emitted on the Usb and AirPlayTunnel Identify only when pushed
(`iapConfig.routeGuidanceDisplay`, docs/carplay/04_CAPABILITIES_AND_CONFIG.md §2a), after subs 0/1, ascending; the BT-time arm keeps
its pinned param 30 (`message.rs` `build_ident_info_full`, test `param30_limits_from_pushed_config`). iOS handling of
pushed limits, AirPlayTunnel arm (C2Air V821B, wireless; overlay `20261208T1307Z` (`1b95da1`); macOS app CFBundleVersion 17; iPhone19,2 iOS 27.3): tunnel Identify 420 B with the block (378 B without), `IdentifyAccept`, no
`RX 0x1D03`; accessoryd `max_CRN: 24, max_DRN: 24, max_PMRN: 24, max_GM: 48, max_MD: 8, max_LD: 48, max_LG: 8` (all 0
without the block); box `route_guidance: maneuver burst count=` at most 8 in that session (up to 19 without). Usb arm:
not tested on device.

**`routeGuidance` record, param 13.** `iap2_core::metadata::route_guidance` emits `currentManeuverList` (every uint16 of
0x5201 param 13, possibly `[]`) whenever param 13 is present, and `currentManeuverIndex` (first element) when the list is
non-empty. Param 13 absent: neither key. The TLV body is not forwarded to the host, so this key is the only way the host
distinguishes present-and-empty from absent (test `route_guidance_current_list_distinguishes_empty_from_absent`).
Device run (conditions as the param 30 run above): app `current maneuver none -> none (empty list)` at each route start
(list present and `[]`), then non-empty indices.

**macOS route model** (`host/MacHost/carlink_macOS/OCBM/RouteGuidanceModel.swift`, tests `host/MacHost/tests/GuidanceTests.swift`):

| Rule | Code |
|---|---|
| `currentManeuverList` present and `[]` = no current maneuver; key absent = selection unchanged; `currentManeuverIndex` used only from records without the list key | `Update.currentList`, `apply` |
| The turn card shows the record at the current index; when that record is not held no other maneuver is substituted | `currentManeuver` |
| `NoRouteSet(0)` while a route is held (and the previous state is not Arrived) is held for `endHold` = 1.0 s; a state record inside that window drops it; otherwise the model clears | `endHold`, `apply`, `expire` |
| `Arrived(2)` clears the current list and remaining distance/time; on the transition into Arrived the held maneuvers and total count are removed | `apply` |
| `maneuverTotalCount` n removes held records with index ≥ n | `apply` |
| Held maneuver records bounded at `maxManeuvers` = 1024 (index 0-0xFFFF); over the bound the lowest index behind the current one is removed, else the highest; an index in the current list is never removed | `apply(maneuver:index:)` |

The 1.0 s hold value: source comment in `RouteGuidanceModel.swift`, not derived from a log. Device run (conditions as
the param 30 run above, Apple Maps routes): the app's current-maneuver sequence matched the box
`route_guidance: ... current=` values (one route: 0 → 1 → 2 → 4 → 15); `held NoRouteSet(0) dropped after 0.00–0.40 s`
×10, each followed by `Loading(3)` or `RouteSet(1)`; at route end `RouteSet(1) -> NoRouteSet(0): cleared (held 1.0 s)`
×1. Route guidance absent after a mid-route reconnect: `docs/ops/04_OPEN_ITEMS.md`.

#### 5.9 Accessory feeds and CH_IAP_TX

| Item | Hardware status |
|---|---|
| param 22 + `location` row, AirPlayTunnel arm | accepted by iOS ("Device run — `location`" below) |
| param 21 + `vehicle_status`, AirPlayTunnel arm | accepted by iOS; device 0xA100 received; host-authored 0xA101 received by iOS ("Device run — build 17" below) |
| `now_playing_set` (0x5003, subscribe selector 13), AirPlayTunnel arm | accepted by iOS; host-authored 0x5003 applied by iOS ("Device run — build 17" below) |
| `location`, `vehicle_status`, `now_playing_set`, Usb arm; `power_source` (0xAE03, Usb arm only) | not tested on device |
| device 0xFFFA, AirPlayTunnel arm | received in the build-17 run (box `iAP tunnel msg 0xfffa (32 B body)`); not received in the `location` run |
| phone handling of a host-authored 0xFFFB / 0xAE03; what iOS displays from 0xA101 | not observed |

**Declaration** (`message.rs` `build_ident_info_full`, `effective_add`). An opt-in row is declared only if all hold:

| Condition | `location` | `vehicle_status` | `now_playing_set` | `power_source` |
|---|---|---|---|---|
| named in pushed `metadata.add` (§5.2) | yes | yes | yes | yes |
| arm | Usb, AirPlayTunnel | Usb, AirPlayTunnel | Usb, AirPlayTunnel | Usb |
| trigger (`features.rs`) | `AccessoryFeed` 0xFFFB, Start/Stop 0xFFFA/0xFFFC | `AccessoryFeed` 0xA101, Start/Stop 0xA100/0xA102 | `SendOnly` 0x5003, `rides: now_playing` (dropped when `now_playing` is not declared) | `SendOnly` 0xAE03 |
| component content in the pushed identity | `iapConfig.location.sentences` resolved ≥ 1 | `iapConfig.vehicleStatus` block pushed | none | none |
| component not excluded by a `0x1D03` retry | param 22 | param 21 | — | — |

Otherwise the row is not declared, with a log line (`[ident] metadata.add '<name>' ...`), and the Identify
bytes equal the no-add body. `now_playing_set` / `power_source` add exactly their one id to param 6 and nothing to
param 7 (`message.rs` test `add_now_playing_set_and_power_source_change_only_param6`). Nothing pushed = Usb and
AirPlayTunnel Identify byte-identical to the pinned golden Identify (`message.rs` golden test).
Param ids: `tools/i2mspec_dump.py --message 0x5003|0xAE03 --text` (0x5003: 0 ElapsedTime, 1 PlaybackQueueIndex,
2 PlaybackQueueListContentTransferStartIndex; 0xAE03: 0 AvailableCurrentForDevice, 1 DeviceBatteryShouldChargeIfPowerIsPresent,
3 SiphoningCurrent, 4 RequiredReserveCurrent, 5 MaxNonSiphoningCurrentExceeded).
Param 22 is emitted after param 21, Identifier 4, Name = accessory name.
Param 21 is emitted whenever `iapConfig.vehicleStatus` is pushed, with or without the `vehicle_status` row.
`message::declared_sent_ids(ident_body)` returns the param-6 list of an Identify body.
Tests (`features.rs`): `opt_in_rows_are_declared_only_by_add`, `arm_mask_limits_a_row_to_its_arms`,
`send_only_contributes_one_param6_id`, `send_only_rows_now_playing_set_and_power_source`,
`resolve_add_refuses_unknown_names`, `feed_lookups_match_the_table`.
Pushed config keys: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §2a.

**Subscribe variant.** With `now_playing_set` in the armed `add`, the 0x5000 subscribe body adds Playback (group 1)
selector 13 `PlaybackSetElapsedTimeAvailable` (group-1 length 0x10 → 0x14, 40 B → 44 B); otherwise the 40 B body is
unchanged (`metadata::now_playing_body_for`, callers `box/iap2d/src/main.rs` and `receiver/src/events.rs`; test
`now_playing_subscribe_selects_set_elapsed_only_with_now_playing_set`). The body depends only on `now_playing_set`. The
tunnel log line `TX iAP2-tunnel 0x5000 now_playing (n B, link-framed)` counts body + 16 B (9 link header + 6 message
header + 1 checksum): 56 B / 60 B. iOS acceptance: AirPlayTunnel arm accepted ("Device run — build 17" below); Usb arm
not tested on device.

Host emitters of `metadata.add`: macOS app (`App/VehicleConfig.swift` `YamlEmit.metadataAddRows`, emitted by
`App/SettingsWindow.swift`; settings and defaults: docs/host/00_MACOS_HOST_APP.md "CarPlay iAP2 feed settings"). Android
hosts emit no `add`.

**Host → box: `CH_IAP_TX` (`0x0032`)**, payload `[msg id u16 BE][TLV body]` (`ocbm-proto` `iap_tx_encode` /
`iap_tx_decode`). The host app authors the TLV body; the box has no 0xFFFB / 0xA101 encoder
(`crates/vendor/metadata/src/location.rs` has parsers only; `build_location_information_component` is
test-only). Senders (all via `OCBMClient.sendIap`):

| macOS sender | Message | Sent when |
|---|---|---|
| `Vehicle/LocationFeed.swift` | 0xFFFB | after an `iapStart` |
| `Vehicle/AccessoryFeeds.swift` `VehicleStatusFeed` | 0xA101 | subscribed by an `iapStart` 0xA100 and setting on; params = declared capabilities ∩ 0xA100 selectors (params 21-30 have no selector and are sent when declared; a Start with no selector = all declared, app rule); sent on a Start or when the body changes, at most once per 1000 ms; out-of-range / non-finite / inconsistent values omitted (`VehicleStatusValues`); state cleared on `iapStop` or a terminal `iapTxResult` |
| `AccessoryFeeds.swift` `PowerSourceFeed` | 0xAE03 | after an `iapIdentified` with `arm` `usb` whose `sent` lists 0xAE03, and on a setting change on such a link; values app-authored (params 0, 1) |
| `AccessoryFeeds.swift` `NowPlayingSetter` | 0x5003 (ElapsedTime) | on a user seek, only when the setting is on, this link's `iapIdentified` `sent` lists 0x5003 and the last `nowPlaying` carried `setElapsedAvailable: true` |
| `OCBMClient.sendEndCallIap` (Controls "End (iAP2)") | 0x415C EndCall, empty body | user action; the default End button stays the HID Telephony Drop (§2.5) |

Android hosts: constants only (`OcbmProto.kt` `CH_IAP_TX`).

**EV routing — `0xA101` params 26 `ChargingParameter` / 27 `ConsumptionParameter`** (`Vehicle/AccessoryFeeds.swift`
`EVRoutingJSON`, `VehicleStatusValues`; tests `host/MacHost/tests/Phase4FeedTests.swift`). Device result: below the table.
Evidence and unresolved semantics: `docs/ops/04_OPEN_ITEMS.md` C-4 (O03).

| Item | Code state |
|---|---|
| Wire | `utf8`, compact JSON, NUL-terminated (`IAP2Encode`); sent in the same `0xA101` as the other charge values when capability `electricChargeInfo` is declared (app maps params 21-28 to it; Apple's param-21 list has no sub for 26/27) |
| Document | `{"model_id": <int>, "vehicle_parameters": {...}}`; `model_id` 26 = 12582922, 27 = 12582921 [3P] |
| 26 keys | `vehicle_energy_axis_wh` (11, 0…capacity evenly), `vehicle_charge_axis_w` (11, charge power on every point), `energy_w_per_h` (21, 0…capacity evenly), `efficiency_factor` 0.95 [3P] |
| 27 keys | `vehicle_auxiliary_power_w` 400 [3P], `vehicle_consumption_values_wh_per_m` (10, all = current Wh / (range km × 1000)), `vehicle_altitude_gain_consumption_wh_per_m` 0, `vehicle_altitude_loss_consumption_wh_per_m` 0 |
| Estimate preconditions | both need a current charge; 26: capacity 10,000–250,000 Wh and charge power (`chargePowerKW`, else highest declared connector `powerWatts`); 27: range (electric, else total), Wh/m within 0.001–2.0. Out of bounds → parameter omitted |
| Override | `veh set chargingParameterJSON|consumptionParameterJSON` / Vehicle Data window: sent as written (trimmed) if a JSON object with a non-negative integer `model_id`, an object `vehicle_parameters`, ≤ 4096 UTF-8 bytes, no NUL; `vehicle_parameters` contents not checked; invalid → estimate |
| Readback | `get veh` `vehicleStatus.values.evRouting` `{chargingParameter, consumptionParameter, chargingSource: override\|estimate, consumptionSource}` |

Device result, build-18 run (C2Air overlay `20261208T1439Z`, `fc60057`; macOS app CFBundleVersion 18; iPhone19,2 iOS 27.3, wireless), estimate documents (60 of 80 kWh, 400 km): Identify with param 20 electric + param 21
accepted (`RX 0x1D02`, no `0x1D03`); device `0xA100` received; box `TX 0xA101 (713 B body)` with params 11, 21, 22,
23, 24, 26 (404 B), 27 (265 B), 30; accessoryd `Received Vehicle Status Update message (0xA101)!`; Maps `Did update
availability of EV routing to YES.`, `Will suggest EV routing.`; navd(VirtualGarage) `Found a new vehicle. Saving
vehicle in dataCoordinator until it's onboarded through UI.` Route build: Maps `No vehicle selected in VirtualGarage
when building route attributes.`, `Garage doesn't have any vehicles to pair, aborting.`; no arrival battery shown.
Vehicle onboarding in the Maps UI: not done (owner action). Usb arm: not tested on device.

0x415C is in the wired floor `SENT_MSG_IDS` only (§5.7), so on the AirPlayTunnel link the gate answers `not_declared`.
Apple's catalog marks 0x415C param 0 `EndAction` required (`tools/i2mspec_dump.py --message 0x415C --text`); the host
sends no parameters. Phone handling of that body: not tested on device. None of 0x5003 / 0xAE03 / 0x415C is
Start/Stop-governed, so gate rule 4 below does not apply to them.

| Hop | Code | Behaviour |
|---|---|---|
| ocbmd | `box/ocbmd/src/main.rs` `forward_iap_tx`, `iap_tx_route` | by `box_common::flags::owner()`: wireless CarPlay → `127.0.0.1:9116` (carplayd); wired CarPlay → `127.0.0.1:9117` (iap2d); idle / Android Auto → dropped. Seam framing `[len u16 LE][payload]` (as `:9110`). One lazily connected socket; owner change reconnects; failed write drops the socket |
| carplayd | `start_iap_tx_listener`, `handle_iap_tx` | `receiver::iap_tunnel::send_accessory_message(id, body)`: `Link::build_msg(1, id, body)`, sent via `events::send_iap_message` |
| iap2d | `IapTxSeam`, `handle_iap_tx` | `Link::build_msg`, written to `/dev/android_iap2` |

**Gate** (`crates/vendor/iap2-core/src/iap_tx.rs` `TxGate`, same on both links). Sent only if:

1. the link is Identified;
2. the id is in the param-6 list of the Identify this link sent (`declared_sent_ids`);
3. body + 16 B (9 link header + 6 message header + 1 checksum) ≤ the peer's SYN-ACK MaxRcvPacketLength
   (fallback when unreadable: 0xFFFF tunnel, 0x1000 wired);
4. for an AccessoryFeed data id (0xFFFB, 0xA101): a device Start (0xFFFA / 0xA100) was received and no
   Stop (0xFFFC / 0xA102) since.

The gate is rebuilt at every Identify sent (Start state cleared).

**Box → host records** on `CH_METADATA`, marker `META_JSON` (0x02). `id` is a decimal JSON number
(0xFFFA = 65530, 0xFFFB = 65531, 0xFFFC = 65532, 0xA100 = 41216, 0xA101 = 41217, 0xA102 = 41218).

| `kind` | Shape | Emitted |
|---|---|---|
| `iapStart` | `{"kind":"iapStart","id":n,"feed":"location"\|"vehicle_status","selectors":[param ids],"intervalMinMs":{"<param id>":ms}}` | `iap2_core::metadata::dispatch` on device 0xFFFA / 0xA100. `selectors` = presence-only params received (0xFFFA: 1-7; 0xA100: 3-6, 9-20); `intervalMinMs` = 0xFFFA params 32768-32775 present (`{}` for 0xA100). Parsers `carplay_metadata::location::parse_start_location_information`, `carplay_metadata::vehicle::parse_start_vehicle_status_updates` |
| `iapStop` | `{"kind":"iapStop","id":n,"feed":"..."}` | device 0xFFFC / 0xA102 |
| `iapTxResult` | `{"kind":"iapTxResult","id":n,"ok":bool,"why":"<token>"}` | one per `CH_IAP_TX` message; `why` = `""` when ok |
| `iapIdentified` | `{"kind":"iapIdentified","arm":"usb"\|"tunnel","sent":[param-6 ids]}` | once per link on device Identify accept (`0x1D02`); `sent` = the gate's declared list (`iap_tx::identified_json`, `TxGate::declared`). Emitters: `box/iap2d/src/main.rs` (`usb`), `receiver/src/iap_tunnel.rs` (`tunnel`, emitted off the session thread). BT-time link: none |

`nowPlaying` additionally carries `setElapsedAvailable` (bool) when 0x5001 group 1 sub 13 is present; the subscribe
selects sub 13 only with `now_playing_set` (above; test `now_playing_forwards_set_elapsed_available`).

`why` tokens:

| Source | Tokens |
|---|---|
| carplayd / iap2d | `malformed` (payload shorter than the id; `id` 0), `no_link`, `not_declared`, `too_long`, `not_started`, `send_failed` |
| ocbmd | `malformed`, `no_carplay_session`, `seam_down`. Always logs `[ocbmd] iap-tx: DROPPED ...`; emits the record (frame flag `F_NEW_SOURCE`) only while no producer is connected to the `:9004` metadata seam |

**Device run — `location`, AirPlayTunnel arm.** C2Air V821B (overlay `20261208T0722Z`), iPhone19,2 iOS 27.3.
Box log `box-20261207-235615.log`, iPhone syslog (accessoryd, locationd); neither archived in the repo.

| Claim | Evidence |
|---|---|
| pushed `add` armed | box :3222 `metadata policy ARMED from pushed config: tier=extended skip=[] add=["location"]` |
| tunnel Identify with param 22 accepted | box :3804 `TX 0x1D01 IdentificationInformation (378 B, AirPlay tunnel)` → `IdentifyAccept` → `RX 0x1D02 -> Identified`; no `RX 0x1D03`. Same log with `add=[]`: 342 B (:587) |
| BT-time Identify unchanged | box :3527 `TX 0x1D01 IdentificationInformation (301 B, wireless transport)` |
| iOS accepted the component | accessoryd `All are Valid: componentID: 4, componentName: CarLink, supportedNMEASentencesArray: (17, 18)`; `Identified for feature: [Location]!`; locationd `CLAccessoryLocationProvider::onAccessoryConnected`, `supportsLocation,1` |
| iOS did not start the feed on the tunnel endpoint | ExternalAccessory clients `[#Location] skip startLocationInformationForAccessoryUUID, enable 0, ... (support 1, coreAccessories 1)`; no 0xFFFA in the box log; no `iapStart` in the app log |
| Bluetooth Classic endpoint (Identify without param 22) | `skip startLocationInformationForAccessoryUUID ... (support 0, ...)`; locationd `Accessory,StartLocation,IgnoreAccessoryLocation,0`, the only `StartLocation` line in the capture, before the tunnel endpoint identified |

Open questions (hypotheses, no evidence): `docs/ops/04_OPEN_ITEMS.md` "Accessory-side NMEA/GPS".

**Device run — build 17, AirPlayTunnel arm.** C2Air V821B, wireless; overlay `20261208T1307Z` (`1b95da1`); macOS app CFBundleVersion 17; iPhone19,2 iOS 27.3. Box log, app log, iPhone accessoryd syslog;
none archived in the repo. One opt-in row pushed per session; no `iapreject` in the accessoryd capture.

| Claim | Evidence |
|---|---|
| `vehicle_status` declared, Identify accepted | box `TX 0x1D01 IdentificationInformation (418 B, AirPlay tunnel)` → `IdentifyAccept` → `RX 0x1D02 -> Identified`; no `RX 0x1D03` (without the row: 378 B) |
| device Start | box `iAP tunnel msg 0xa100 (12 B body)`; accessoryd `Starting vehicle status updates for endpoint …` |
| host-authored 0xA101 received | box `TX 0xA101` ×3 (6, 12, 17 B body); accessoryd `Incoming Message ID: 0xA101` (12, 18, 23 bytes), each followed by `Received Vehicle Status Update message (0xA101)!` |
| what iOS displays from 0xA101 | not observed |
| `now_playing_set` declared, Identify accepted | box `TX 0x1D01 IdentificationInformation (380 B, AirPlay tunnel)` → `IdentifyAccept`; no `RX 0x1D03` |
| subscribe with selector 13 | box `TX iAP2-tunnel 0x5000 now_playing (60 B, link-framed)` (56 B in sessions without the row); accessoryd NowPlaying update `SetElapsedTimeAvailable = 1` |
| seek | box `TX 0x5003 (8 B body, 24 B link frame)`; accessoryd `Incoming Message ID: 0x5003 (14 bytes)`, payload `00 08 00 00 00 01 5F 90` (param 0 ElapsedTime = 90000 ms), `Set playback elapsed time result: 1` |

---

### 6. Device results, 2026-07-25

Three sessions against a real iPhone. The third produced the answer; the first two each refuted a
standing belief.

#### 6.1 `extended` — rejected, no detail

Link and MFi auth completed, then `0x1D03` twice with `[len=4][pid=6]` — a bare param-6 marker, no
message ids. Session cleared, no SETUP, no subscribes. Same shape docs/wireless/00_WIRELESS_CARPLAY.md saw on Bluetooth.

#### 6.2 `rx-only` — rejected, and the shape was wrong

Param 6 held at the accepted baseline, param 7 grown. First reject named a specific id:
`[param 6][], [param 7][0x4171]`. Dropping `call_history` removed that complaint and the message was
still rejected, now with the bare param-6 marker — while param 6 had not changed at all.

Conclusions:

1. The bare param-6 marker is a **generic rejection marker, not a statement about param 6's contents**.
   docs/wireless/00_WIRELESS_CARPLAY.md's "params 6/7 growth is rejected as a class" was read off that marker in runs that
   grew param 6, so it is confounded and not supported.
2. `rx-only` is structurally invalid: Apple's reason enum contains `OptionalMsgNotValidWithoutRequiredMsgs`,
   which is what declaring a receive without its send constructs. The mode is retained only as a
   documented dead end.

#### 6.3 The reject reason, read from the phone

`accessoryd` logs the rejection in full. From
`captures/2026-07-25_iphone_iapreject_requiredinfomissing.txt`:

```
Identification info rejected for feature [Power], reject reason: 2
Identification info rejected for feature [Destination Sharing], reject reason: 2
Identification info rejected for feature [App Links], reject reason: 2
iapreject: Identification Rejected Details:
iapreject:  Param: MessagesSentByAccessory
    [msgID: 0xae02 Reason: RequiredInfoMissing]    StopPowerUpdates
    [msgID: 0x10dc Reason: RequiredInfoMissing]    StopDestinationInformation
    [msgID: 0x10dd Reason: RequiredInfoMissing]    DestinationInformationStatus
    [msgID: 0xad02 Reason: RequiredInfoMissing]    StopAppDiscoveryUpdates
```

**iOS requires each `Start*` to be declared together with its `Stop*`.** The table had set `stop: None`
on every new feature because we never send a Stop. Declaration is a capability statement, not a promise
of traffic. Fixed: every extended and capability feature now
declares its Stop, and Destination Sharing additionally declares `0x10DD DestinationInformationStatus`.

`call_state` is deliberately left without `0x4156` — the baseline iOS accepts omits it, and iOS did not
ask for it.

#### 6.4 The contacts prompt

The 6.3 session prompted the user for **Contacts & Favorites** on the iPhone, from declaring
`0x4170 StartListUpdates` alone.

Call history does not need a Bluetooth phonebook profile. At the time of this session the adapter advertised exactly one SDP service — "Wireless iAPv2",
`00000000-deca-fade-deca-deafdecacaff`, SerialPort descriptor, no HFP, no PBAP, no MAP
(`crates/bt-common/src/sdp_server.rs` `iap2_service`) — and the consent prompt appeared anyway. (The
responder now always serves the iAP2 record (channel 1) plus Hands-Free (HFP-HF, channel 5) and Headset
(HSP-HS, channel 6) records, and adds the Android Auto record (channel 4) only when the box raises its
own AP and the pushed config sets `android_auto: true` — `sdp_server::run_services` in
`crates/vendor/wireless/src/main.rs`. None of these is a phonebook profile (no PBAP, no MAP), so the
conclusion is unaffected.) The grant is driven by the iAP2 declaration and is held against the Bluetooth
device identity, which iOS joins to the CarPlay vehicle entry (forgetting one removes the other).

This also explains 6.2's `0x4171` complaint: consent had not yet been granted when that session ran.

No PBAP/HFP stub is required.

#### 6.5 How to read a reject

Do not bisect. `accessoryd` names the parameter, the message id and a reason from Apple's own enum:

```
NoError · Unsupported · RequiredInfoMissing · DuplicateID · DuplicateData · RepeatedParam
OutOfRange · InvalidLength · InvalidString · GroupParseError · ParamParseError
OptionalMsgNotValidWithoutRequiredMsgs · NotValidWithoutRequiredTransport · NotValidOnTransport
NotValidWithoutAssociatedData · InvalidData · FeatureNotSupportedByClass
```

1. Capture with `idevicesyslog -u <udid> -p accessoryd -o <file>` during the session (**wireless only**).
   In a wired session the phone's USB port is on the box, so live capture is impossible: run wired,
   re-plug the phone on the Mac and pull the archive retroactively (docs/ops/02_TESTING.md §"The trace persists",
   2026-09-05).
2. `grep -E "iapreject|Identification info rejected"`.

Both transports also log a decoded line next to the raw payload:
`RX 0x1D03 decoded: param 7 unsupported: 0x4171 ListUpdate`.

(Three sessions were spent bisecting a reject that one `accessoryd` capture explains.)

#### 6.6 Fourth session — Identify accepted, data flowing on the box

`extended`, with the Stop pairs declared:

```
TX 0x1D01 IdentificationInformation (~342 B, AirPlay tunnel; corrected 2026-08-01: was 340 B —
                                      0xAD03 added to app_discovery's param 6, 2026-07-30)
RX 0x1D02 -> Identified
8 subscribes sent: now_playing route_guidance call_state communications
                   call_history power app_discovery destination
```

Inbound over the RCS tunnel, one session:

| id | message | count |
|---|---|---|
| 0x5001 | NowPlayingUpdate | 229 |
| 0xAE01 | PowerUpdate | 9 |
| 0x4171 | ListUpdate | 3 |
| 0x4E09–0x4E0E | device updates | 1 each |
| 0x4158 | CommunicationsUpdate | 1 |
| 0xAD01 | AppDiscoveryUpdate | 1 |
| 0x4155 | CallStateUpdate | 1 |

The declaration problem is solved. Call history arrives, after the Contacts & Favorites consent.

**Open:** the host app's Telephony, Power and Device panes read empty although the records reach it
(its log shows `device` records at #1–3). The fault is either a mismatch between the box's JSON field
names and the app's key lookups, or box parsers emitting empty objects. A pane whose fields do not map
renders as "nothing arrived", indistinguishable from a protocol failure. Fixed: every structured record
is now also kept raw in its category's event list, and `KeyValuePane` renders those raw records when no
field mapped, so the pane shows the actual JSON.

Also hardened: `device_update` and `lane_guidance` indexed `v[0]` without a length check. An empty TLV
value would have panicked the metadata thread.

---

## Carrier — DataStream / RemoteControlSession / stream type 130

<!-- absorbed: ../carplay/05_METADATA_AND_CONTROLS.md -->

Status: authoritative for the wireless iAP2 transport. Supersedes the transport premise of docs/wireless/00_WIRELESS_CARPLAY.md.

Wireless iAP2 does not ride `iAPSendMessage` inside `POST /command` for inbound traffic. iOS opens a
RemoteControlSession (RCS) DataStream — SETUP stream type 130 — and carries the iAP2 link there. Before
this work the project never answered that SETUP, so the channel never existed and no inbound iAP2 frame
arrived.

Confirmed on hardware 2026-07-25: link establishment, MFi authentication, identification,
NowPlaying, RouteGuidance, CallState and album artwork all operate over this channel.

> **⚠️ Operational status below is stale; the protocol facts are correct.** Read every present-tense
> "works / operates / confirmed in service" claim as **"proven once on 2026-07-25, then regressed on
> 2026-07-31"**. The channel was dead 2026-07-31 → 08-10 (§8), and the code that produced the 07-25
> result was never committed in that form. Read §8 before trusting any claim about what currently runs. [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-45-1`.

Evidence: `captures/2026-07-25_SUCCESS_airplayd_wl_handshake.txt`,
`captures/2026-07-25_SUCCESS_artwork_session2.txt`,
`captures/2026-07-25_iphone_iap2_trace_sess{2,3}.txt`.

Sources: Apple's licensed R14G17 SDK, Xcode's CarPlay Simulator (`CarPlaySDK.framework`, the current
receiver side), the iOS 27 `24A5390f` extract, and the iPhone's own logs over USB.

---

### 1. Transport

#### 1.1 One transport, two carriers

The iPhone's iAP2 packet trace labels this transport `AirPlay`, spanning both `iAPSendMessage` /
`POST /command` and the RCS DataStream. They are one iAP2 transport with two carriers. A SYN sent over
`POST /command` is answered on the DataStream.

`POST /command` remains a working outbound carrier on iOS 27. It delivered every DETECT and SYN in both
archived sessions, including one where the RCS was never created. Only the inbound direction requires
the RCS channel.

#### 1.2 Channel creation

From iOS 27 `AirPlaySender`:

```
carEndpoint_createiAPChannelIfNeeded(FigEndpointRef)
[%{ptr}] Creating RCS channel for iAP
carEndpoint_createCommChannelInternal(FigEndpointExtendedRef, CFDictionaryRef,
                                      FigEndpointRemoteControlSessionRef *, CFStringRef *)
carEndpoint_handleiAPChannelEvent(FigEndpointRemoteControlSessionRef, CFStringRef, CFDataRef, CFTypeRef)
carEndpoint_sendCommandOverRCSChannel(FigEndpointRef, FigEndpointRemoteControlSessionRef,
                                      CFStringRef, CFDataRef)
```

`E9459FD0-BCAD-4C45-820F-1E72447EF2F2` is the iAP `clientTypeUUID`.

**Seven client types (confirmed 2026-07-30).** The `CFStringCompare` chain in `_DataStreamSessionSetup`
(Simulator `CarPlaySDK.framework`, `0xdc04`–`0xdfe4`) sets an integer type tag and loads the matching
name CFString on the next instruction, so the UUID-to-name pairing is **literal**, not positional:

| tag | name | `clientTypeUUID` |
|-----|------|------------------|
| 1 | iAP | `E9459FD0-BCAD-4C45-820F-1E72447EF2F2` |
| 2 | LogTransfer | `75AD9926-4777-42B2-A7D8-823EBEECF7AA` |
| 3 | VehicleDataProtocol | `3E2F3C61-AAD0-42CB-A8AA-BF22186DA62E` |
| 4 | VehicleDataProtocolHigh | `FF4A6720-F2BE-4F56-A3E1-DB3B4E37D634` |
| 5 | UrlFling | `A6B27562-B43A-4F2D-B75F-82391E250194` |
| 6 | OverlayUI | `E3DC3EA6-E6C3-4B30-847C-B7ACFEBEA654` |
| 7 | SenderSettingsData | `BB493F61-A6B8-4769-8D74-80C23A9F71C4` |

Tags 3 and 4 are independently corroborated on the wire by Apple's own Simulator, which prints name
and UUID on one line (`DataStream VehicleDataProtocolHigh (id=1) for [..-RCS-274/FF4A6720-…]`). Tags
5–7 were previously unknown to this project. `UrlFling` is in use: `AirPlayUrlFling` appears as a live
log category in the same capture.

Not in that chain: `CarPlayUpdateData` = `09A8AA2D-8932-4048-9492-6B658D42C2A3` (device-observed: iPhone
airplayd `RCS ref creation start for: CarPlayUpdateData`, then `DS_OPEN` with that UUID; §1.9).

**Divergence from Apple:** at `0xdc08`, an **absent** `clientTypeUUID` sends Apple's
receiver straight to the teardown path (`w8 = -6735`, `__DataStreamSessionTearDown`) — the same path as
an *unrecognised* UUID. Apple treats absent as a hard SETUP failure, as it does for absent `channelID`
and `clientUUID`. Our `session.rs` instead defaults an empty string to iAP. That branch should be
unreachable anyway (see §1.3: the SETUP request carries the real value; the `clientTypeUUID=(-)` in the
phone's log is a *log line*, not the request), so the deviation is permissive but harmless.

**Admission on OCBM** (`session.rs` type-130 arm; `ds_relay::admits_130` / `relays`). "Listed" = the
client type is in the app-pushed `data_streams.relay` (04_CAPABILITIES_AND_CONFIG.md §What's applied
vs parse-only); the iAP client type cannot be listed.

| Client type | Admitted when | Handling |
|---|---|---|
| iAP (tag 1) or absent | `CARPLAY_WIRELESS_METADATA` set | iAP2 tunnel (§4); `dataStreamUp`/`dataStreamDown` records |
| listed (macOS app: VehicleDataProtocol / VehicleDataProtocolHigh, tags 3, 4) | always, wired and wireless | relay path (`ds_relay`), see ../ocbm/00_PROTOCOL.md DATASTREAM; no iAP2 routing. VDP server: macOS app (§1.6) |
| unlisted UUID, not iAP, not in `data_streams.relay_unlisted_except` (key present) | always | relay path; macOS app logs `clientTypeUUID` and first messages (`set ultraprobe.uisync` / `set ultraprobe.filetransfer`); answers nothing except `CarPlayUpdateData` with the `fileTransfer` option (§1.9); build-18 run: none seen (client types only E9459FD0, FF4A6720, 3E2F3C61); build-24 run U1 with `uiSync`: `07D9F906-8D64-4B54-A808-A20BCA2C51C2` (CarPlayClusterControl, 04_CAPABILITIES_AND_CONFIG.md enablesUISync) |
| any other type | `CARPLAY_WIRELESS_METADATA` set | decrypted, logged, not routed |

Device evidence for this section, §1.6 and 03_SDK_GROUND_TRUTH.md §3: C2Air, iPhone19,2, iOS 27.3,
wireless; box logs `box-20261208-012041.log` (VehicleDataProtocol not advertised) and `box-20261208-012139.log` (advertised), not
archived in the repo. With it advertised, the phone set up VehicleDataProtocolHigh (streamID 2) then
VehicleDataProtocol (streamID 3), each `controlType=2 wantsDedicatedSocket=true`, request keys as §1.3.
Frames: §1.6.

#### 1.3 SETUP exchange

Stream type 130. Observed request:

```
reqKeys = [controlType, channelID, seed, clientUUID, type, wantsDedicatedSocket,
           sendMessageAsIs, clientTypeUUID]
channelID            = "<BT_MAC>-RCS-1"
clientTypeUUID       = E9459FD0-BCAD-4C45-820F-1E72447EF2F2
controlType          = 2
wantsDedicatedSocket = true
seed                 = <u64, per session>
streamConnectionID   = absent
```

> **⚠️ An absent `streamConnectionID` is normal for this stream. Never treat it as invalid.**
>
> This stream carries no `streamConnectionID`; it salts from `seed` (§1.4). Code that parses it as
> `unwrap_or(0)` and rejects zero silently disables the whole wireless metadata plane: the stream is
> skipped before its own handler runs, no `streamID` transport token is returned, and the phone's
> outbound iAP2 path never exists. The tunnel pins at `Init`, no metadata arrives, and **A/V stays
> healthy**, so nothing looks wrong.
>
> This happened for ten days, 2026-07-31 → 2026-08-10 (§8).
>
> The A/V streams (100–102, 110, 111) DO require a non-zero scid — it is their HKDF salt, and Apple
> enforces it at `AirPlayReceiverSession.c:4343` (the **screen** path). That requirement belongs to
> those types only. Any guard expressing it must be an **allowlist of the A/V types**, never a
> deny-list of exceptions; a deny-list silently applies an A/V rule to every stream type Apple adds
> next, which is how the outage happened.
>
> **Do not "fix" this by citing R14G17's `_GetStreamSecurityKeys:4723-4747`**, which builds
> `"DataStream-Salt" + streamConnectionID`. That is the screen/audio use of the same constant. Type
> 130 reuses the constant with a different id (`seed`), and type 130 does not exist in R14G17 at all
> (`AirPlayCommon.h:251-255` stops at 110). Misreading those lines is the likeliest way to revert
> the fix.

Required response (`_DataStreamSessionSetup` in `CarPlaySDK.framework`):

```
type      = 130
streamID  = <int64 transport token, non-zero>
dataPort  = <TCP port>     // when wantsDedicatedSocket
```

- `streamID` is the transport token. Without it the phone logs `Failed to obtain transport token from
  SETUP response: -6727 kNotFoundErr`, then `apEndpointRemoteControlSession_sendMessageInternal` fails on
  every attempt. That function is the phone's entire outbound path to the accessory.
- `wantsDedicatedSocket` is mandatory for Apple's receiver, which fails setup with `-6714` otherwise.
  > **⚠️ UNSOURCED (flagged 2026-08-16).** `-6714` appears nowhere in this repo outside this line and the
  > notes citing it, and `receiver/src/session.rs`'s type-130 arm states the opposite — Apple's receiver
  > "does not branch on this at all", consuming the key only for a log line, and the absent-key arm has
  > never been observed because every capture sends it `true`. Do not cite this as established.
- `streamConnectionID` is never read back from our response; only `streamID` and `dataPort` are.
- The phone's RCS-creation log line reports `clientTypeUUID=(-)`. That is a creation-time view; the SETUP
  request carries the real value. Gate on the request, not the log line.

#### 1.4 Crypto

HKDF salt is `DataStream-Salt<seed>`, using the `seed` from this stream's SETUP — not
`streamConnectionID`, which the RCS SETUP does not carry.

```
info  DataStream-Output-Encryption-Key   decrypts iPhone -> receiver
info  DataStream-Input-Encryption-Key    encrypts receiver -> iPhone
```

`AirPlayReceiverSessionDataStreamCreate` passes the Output key as `MDC::EncryptionReadKey` and the Input
key as `MDC::EncryptionWriteKey`. Both directions are confirmed in service.

#### 1.5 Frame codec

Identical to the control and event channels; `rtsp::control::ControlChannel` drives it unchanged.

```
[u16 LE payload length][ChaCha20-Poly1305 ciphertext][tag:16]
AAD   = the 2-byte length prefix
nonce = 4 zero bytes || u64 LE frame counter, counters independent per direction
```

The DataStream uses `NetSocketChaCha20Poly1305Configure`, which frames at 16384 bytes. The RTSP/HTTP path
uses `NetTransportChaCha20Poly1305Configure` at 1024. The `NetSocket` variant does not exist in the 2017
SDK, which is how the 1024 figure entered this project.

#### 1.6 RCS message header

32 bytes, all fields big-endian, then the payload.

```
0x00  u32   totalLength    includes the 32-byte header
0x04  4CC   transport kind 'sync' | 'asyn' | 'rply'   (else -6717 kFormatErr)
0x08  u64   opaque; Apple's public send path always emits 0
0x10  u32   messageType    'comm' inbound / 'cmnd' outbound
0x14  u64   messageID / replyToken   (random for 'sync', 0 for 'asyn', echoed in 'rply')
0x1c  u32   OSStatus       (meaningful only in 'rply')
```

Verified against three independent Apple implementations: `CarPlaySDK`'s
`controlServer_sendRequestInternal`, `sendResponseInternal` and `receiveData`, plus the same
`APMediaDataControlServer` inside iOS 27's `AirPlayReceiver`. Geometry is byte-identical across both
operating systems. The `0x14` and `0x1c` semantics come from Apple's format string: `sending response
(id: %@, result: %@, error: %u)`.

**VehicleDataProtocol payload** (client types tags 3, 4). OPACK decoder, encoder and fragment relinker:
`host/MacHost/carlink_macOS/Vehicle/OPACK.swift` (macOS app). CFString constant table and
`__SendOutgoingCommand` argument order: 03_SDK_GROUND_TRUTH.md §6.

| Layer | Content | Source |
|---|---|---|
| Encoding | OPACK. `_VehicleDataProtocolServerCreateEncoded` calls `_OPACKEncoderCreateData`, `…CreateDecoded` calls `_OPACKDecodeData` (call sites `0xafea0`, `0xafdd0`) | [E] CarPlaySDK 509.11 |
| Outer message | dictionary `{pluginID: int, pluginData: …}`, built by `_VehicleDataProtocolRouterCreateMessage` | [E] CarPlaySDK; key strings `0x35a6b8`, `0x35a6c1` |
| `pluginData` | an OPACK document carried as OPACK data (tag `0x91`) | [3P] LIVI; device-observed (5/5 frames below) |
| Plug-in message | dictionary with `command` (string), `transactionID` (int), `values`, `errors` | [E] key strings `0x35a6cc`, `0x35a6d3`; device-observed |
| `command` values | `configNotify configRequest configResponse registerRequest registerResponse unregisterRequest unregisterResponse readRequest readResponse writeRequest writeResponse controlNotify controlRequest controlResponse updateNotify generalError` | [E] CarPlaySDK `0x35a6e1`–`0x35a7bf` |

OPACK tag table [E], from the decoder compiled into CarPlaySDK 509.11 (function and jump-table
addresses: `OPACK.swift` header). Multi-byte fields little-endian. Tags
present in the device frames below: `0x02 0x03 0x08 0x31 0x33`, `0x40`–`0x4F`, `0x91 0xDF 0xE1 0xE2 0xE3`.

| Tag | Value |
|---|---|
| `0x01` / `0x02` / `0x04` | true / false / null |
| `0x03` | terminator (ends `0x9F`, `0xDF`, `0xEF`) |
| `0x05` / `0x06` | UUID (16 B) / date (f64) |
| `0x07`, `0x08`–`0x2F` | integer −1, integers 0–39 |
| `0x30`–`0x34` | integer i8 / i16 / i32 / i64 / 128-bit |
| `0x35` / `0x36` | f32 / f64 |
| `0x40`–`0x60`; `0x61`–`0x64`; `0x6F` | string, length = tag−`0x40`; length in 1/2/4/8 B; NUL-terminated |
| `0x70`–`0x90`; `0x91`–`0x94`; `0x9F` | data, length = tag−`0x70`; length in 1/2/4/8 B; chunks ended by `0x03` |
| `0xA0`–`0xC0`; `0xC1`–`0xC4` | reference to object-table entry tag−`0xA0`; index in 1/2/3/4 B |
| `0xD0`–`0xDE`; `0xDF` | array of tag−`0xD0` items; array ended by `0x03` |
| `0xE0`–`0xEE`; `0xEF` | dictionary of tag−`0xE0` pairs; dictionary ended by `0x03` |

Object table (reference targets), in decode order: non-empty strings, data of length ≥ 2, UUIDs,
dates, floats, `0x30`–`0x34` integers outside −1…39. Container nesting limit 32.
[3P] LIVI's decoder reads `0x63`/`0x64` and `0x93`/`0x94` with 3/4-byte lengths (Apple: 4/8); OCBM
follows Apple. No observed frame uses these tags.

Frames observed, VehicleDataProtocol advertised, no reply sent (test condition; box log `box-20261208-012139.log`, §1.2). All on VehicleDataProtocolHigh; none on
VehicleDataProtocol. Envelope `'asyn'`/`'comm'`, messageID 0; outer `pluginID` = 0.

| # | Payload B | `command` | Other keys |
|---|---|---|---|
| 1 | 70 | `configRequest` | `transactionID` |
| 2 | 129 | `registerRequest` | `transactionID`; `values` = array of 16 i16 iids: `0x0102`–`0x0108`, `0x010A`–`0x010F`, `0x0111`–`0x0113` (every characteristic iid of the declared tree; no accessory or service iid) |
| 3, 4, 5 | 81 each | `writeRequest` | `transactionID`; `values` = `{0x0106: false}` (`0x0106` = RouteSharing `UserEnabled`) |

Phone side (iPhone syslog, same capture):
- the phone names the same iids as `/info`: accessory 256, RouteSharing 257, `UserEnabled` 262;
- `caraccessoryd` `CAFRouteSharing` iid 257 `receivedAllValues` NO → YES;
- Maps `routeSharingSupported=YES` during the session, `NO` at session end;
  `_showRouteSharingPopoverIfNecessary … showingPopup=YES`;
- CarPlay screen content: not observed (unverified);
- no `0x1D03`; host A/V decrypt failures 0.

**Accessory replies** (the VDP server side: `VDPResponder`, `host/MacHost/carlink_macOS/Vehicle/VehicleDataProtocol.swift`,
macOS app; the box relays the streams, §1.2; status: [04 §Capability status row 4](04_CAPABILITIES_AND_CONFIG.md#capability-status)). [E] = CarPlaySDK 509.11 disassembly;
[3P] = LIVI source only, behaviour restated, no Apple source read for the point.

| Phone message | Accessory reply | Source |
|---|---|---|
| a `*Request` without `transactionID` | none | [E] `__HandleIncomingData` |
| `configRequest` | `configResponse`, `values` = `{accessories: <the /info tree, 03 §6>}` | [E] `__HandleIncomingData` `0xaee54`–`0xaf238`, `__CreateConfiguration` `0xaff10` |
| `registerRequest`, `values` = iid array or `"*"` (every characteristic) | `registerResponse`: `values` `{iid: value}` for iids with a value, `errors` `{iid: -6727}` for the rest (iids outside the tree included); an empty dictionary is omitted. Tree iids are registered for updates | [E] `__HandleIncomingData` `0xaf2ec`–`0xaf670`, `__CopyCharacteristicValues` `0xb014c` |
| `readRequest`, iid array | `readResponse`, as `registerResponse`; nothing registered | [E] as above |
| `unregisterRequest` | `unregisterResponse` (no `values`/`errors`); registrations removed | [E] names `0x3be8f8`/`0x3be900`, branch `0xaf3ac` |
| `writeRequest`, `values` = `{iid: value}` | `writeResponse`: `errors` `{iid: status}` per written iid (0 = written; −6735 = refused: `oemWritable` characteristics (03 §6) and iids outside the tree); `values` `{iid: current value}` for a refused iid that has one. Then `updateNotify` echoing the accepted values | [E] `__WriteCharacteristicValues` `0xb0454`, `__HandleWriteRequest` `0xb0b68`; echo: device rule below; echo after the response [3P] |
| `controlRequest` | `controlResponse`, `errors` `{iid: -6735}` per requested iid (no control declared) | [3P] |
| other `*Request` | `generalError` with `error` −6735 | `generalError` [E] `0xaf770`–`0xaf804`; code −6735 [3P] |
| `values` of wrong type | the response command with `error` −6756; a string other than `"*"` (or `"*"` in `readRequest`) → `error` −6735 | [E] `__HandleIncomingData` type checks; −6735 for the string case unverified |
| response, notify or `generalError` from the phone | none | — |
| (car-side change of a registered iid) | `updateNotify` `{values: {iid: value}}`, no `transactionID`, on the stream the iid was registered on | [E] `_VehicleDataProtocolServerHandleUpdate` `0xae544` (transaction 0); stream choice [3P] |

- Reply layout [E] `_VehicleDataProtocolServerCreateCommand` `0x2d36ec`: `command`; `transactionID` when given;
  status ≠ 0 → `error` (int) only; else `values` and `errors`, each only when present. Status codes: −6727 no
  value ([E] `_VehicleDataManagerCopyVehicleProperty` `0xab6d0`), −6735 refused/unsupported, −6756 wrong `values` type.
- Replies leave on the stream the request arrived on; Apple basis unverified (03 §6).
- Outbound envelope: `'asyn'` + `'cmnd'` (§1.7; `DSData.outbound`), encrypted by the box with the stream's write key.
  An inbound `'sync'` is logged and gets no `'rply'` (§5 item 1); an inbound `'rply'` is logged and not answered.
- Echo: the app follows every accepted phone write with `updateNotify` carrying the written value; the value is the
  phone's own encoded bytes (`OPACKFragment`, object-table references renumbered), not a re-encoding. Observed [D]
  (iPhone19,2, iOS 27.3; device results below, row "echo not sent"): `caraccessoryd` reverts a written value
  that no `updateNotify` confirms within 0.5 s. [E] the SDK server does not echo by itself:
  `_VehicleDataManagerWriteVehicleProperty` `0xab50c` calls the vehicle-data delegate, whose change returns
  through `_VehicleDataProtocolServerHandleUpdate`.
- Catalog accessories (`VDPCatalog`, each behind `set ultraprobe.accessory.<id>`, default off; tree layout as
  Navigation; every type id, format, unit code, range [3P] LIVI): VehicleMotion 768, DriveState 1024,
  DriverAssistance 1280, HighVoltageBattery 1536, TripComputer 1792, EnvironmentalConditions 2048 (read-only,
  values from `VehicleState`, `updateNotify` on change, ≤ 1 batch per 200 ms); Climate 2304, AudioSettings 2560,
  NowPlayingInformation 2816 (iids to 2827). Characteristics marked shared are advertised `writable` ([APPLE] key,
  value rule [3P]); an accepted phone write becomes the provided value and is confirmed with the phone's own bytes.
  NowPlayingInformation declares play / pause / next / previous controls under `controls` ([3P] key); a declared
  control is answered `controlResponse` `values {iid: null}` and recorded ([3P]); undeclared → −6735. Field
  list: `VDPCatalog` in code; `get vdp` `accessories`, `controls`.
  Add-on accessories (each its own toggle `set ultraprobe.accessory.<id>`, default off; all off = tree and responder
  unchanged; names and value classes from iOS 27 `CarAccessoryFramework` headers; type ids, iids, ranges, which side
  writes [3P] LIVI):
  - `climate.full` (requires `climate`): Climate services FrontDefrost 2336, RearDefrost 2340 (`level`, `defrostTypes`,
    `vehicleLayoutKey`); accessory Seat 3840 (type 0x01500001), DriverSeatHeatingCooling 3841, PassengerSeatHeatingCooling
    3845 (`heatingCoolingLevel` 0–2, `on`, `vehicleLayoutKey`).
  - `radio` (extends NowPlayingInformation): controls `tuneToIdentifier` 2828, `tuneToFrequency` 2829, `changeMediaSource`
    2830; accessory Media 4096 (type 0x03000001), MediaSource services FMSource 4097 (with `currentFrequency`) and
    DABSource 4112.
  - `clusterContent`: accessory ClusterContent (type 0x01200001) 3072, RequestContent zone n at 3073 + 6n,
    RequestTemporaryContent at 3085 + 6n; accessory ClusterNotifications (type 0x06000001) 3328, DynamicContentElement at
    3329 + 6n, MinimalRemoteNotification 3360 (characteristics 3361–3368). Zones `zone1`, `zone2`; `displayPanelIdentifier`
    = the theme cluster display id, else `Cluster_Display`; advertised zone `contentURL` from
    `ultraprobe.cluster.zone1|zone2`, `on` = url not empty. Zone url presets: `maps:/car/instrumentcluster/map`,
    `maps:/car/instrumentcluster/instructioncard`, `widget://?identifier=com.apple.charging`,
    `minimalRemoteNotification://` (strings in iOS 27 CarPlayServices / CarPlaySupport / CarPlayAssetUI).
  iid allocation: Seat and Media were 3072 / 3328 in macOS app build 27 and moved to 3840 / 4096 in build 28 (the
  ClusterContent / ClusterNotifications blocks take 3072 / 3328). Climate and radio values are held in
  `VehicleState.climate` / `.radio` (`VDPService`): phone writes and controls update them (echo of the phone's bytes),
  Vehicle Data window and `veh set climate.|radio.|cluster.` edits are sent as `updateNotify`
  (../host/00_MACOS_HOST_APP.md).
  Device result, build-18 run (C2Air overlay `20261208T1439Z`, `fc60057`; macOS app CFBundleVersion 18; iPhone19,2 iOS 27.3, wireless): with vehicleMotion, driveState, audioSettings advertised (`get vdp`), the phone sent one
  `configRequest` and registered only the 16 Navigation iids; no catalog iid registered, read, written or
  controlled. iPhone log (caraccessoryd, Maps): `should not allocate accessory VehicleMotion (shouldAlloc=NO
  disabledASC=NO ultraOnly=YES)`, same for DriveState and AudioSettings (AudioSettings with `shouldAlloc=YES`);
  every `CAFCarConfiguration` line of the capture `ultraEnabled=NO`; no parse or type error logged for these
  entries (refusal is at accessory level, so their services were not evaluated). Device result, build-24 run
  (C2Air overlay `20261209T0855Z` (`6d6b790`), macOS app build 24, iPhone19,2 iOS 27.3, wireless; vehicleMotion,
  driveState advertised, lever set ../ops/04_OPEN_ITEMS.md CarPlay Ultra): caraccessoryd `CAFCarConfiguration …
  ultraEnabled=YES`, and VehicleMotion / DriveState still `shouldAlloc=NO disabledASC=NO ultraOnly=YES` (not
  allocated; allocation condition not determined); Navigation `ultraOnly=NO`. Runs I1–I4, U1 (same conditions):
  `ultraEnabled` follows `ultraprobe.displayplugins`; the catalog accessories do not change it; with
  `ultraEnabled=YES` and `uiSync` open, VehicleMotion / DriveState still not allocated. Lever table:
  ../ops/04_OPEN_ITEMS.md CarPlay Ultra.
  Device result, build-27 runs (C2Air overlay `20261209T1151Z`, macOS app build 27, iPhone19,2 iOS 27.3, wireless;
  Seat 3072, Media 3328; box log, app `get vdp`, iPhone syslog, not archived in the repo):

  | Run | Result |
  |---|---|
  | classic CarPlay (`startsession`, `displaypanels`, `displayplugins`, `themegeometry`, `clustervideo` off; `climate` on) | `should not allocate accessory Climate (shouldAlloc=NO disabledASC=NO ultraOnly=YES)` (one line with `shouldAlloc=YES`); the phone registered 10 Climate iids (DriverZone / PassengerZone `on`, `targetTemperature`, `currentTemperature`; `fanOn`, `recirculationOn`, `autoClimateOn`, `zonesSynced`); no climate control shown in the CarPlay UI |
  | Ultra (lever set B of ../ops/04_OPEN_ITEMS.md CarPlay Ultra + `themegeometry`, `clustervideo on`; `climate`, `climate.full`, `nowPlayingInformation`, `radio` on) | `ultraEnabled=YES`; CAFCar `accessoriesCount=5` (caraccessoryd), `2` (Climate, Media processes); 36 catalog iids registered (Climate 18, Seat 4, NowPlaying 5, Media FM 5, DAB 4); driver / passenger temperatures shown on the main screen; `veh set climate.driverTargetC 25` changed the shown value during the session. NowPlayingInformation: `should not allocate characteristic NowPlayingInformation.NowPlaying.Title` / `.Artist` / `.Album` and `should not allocate control …Play` / `.Pause` / `.NextItem` / `.PreviousItem`, each `(shouldAlloc=NO disabledASC=NO ultraOnly=YES forCarPlay=NO)`. Radio tune controls: no log line naming them; no control request received. `should not allocate accessory` lines for Climate / Seat / Media / NowPlayingInformation also logged by Maps, CarPlaySettings, siriknowledged and the Media process |

  Device result, build-28 and build-29 runs (C2Air overlay `20261209T1151Z`, iPhone19,2 iOS 27.3, wireless; lever
  set B of ../ops/04_OPEN_ITEMS.md CarPlay Ultra + `themegeometry`, `clustervideo on`; box log, app `get vdp`,
  iPhone syslog, not archived in the repo):

  | App build, run | Result |
  |---|---|
  | 28, `climate` + `clusterContent` (`climate.full` with them: config 67017 B, save refused, ../carplay/04_CAPABILITIES_AND_CONFIG.md §What's applied vs parse-only) | ClusterContent 8 iids and ClusterNotifications 7 iids registered; `cluster.zone1\|zone2` and notice updates sent as `updateNotify`; no phone write to them; iPhone syslog relay without output, no allocation evidence for this run |
  | 29, every add-on on (`climate`, `climate.full`, `nowPlayingInformation`, `radio`, `clusterContent`; box `/tmp/carplay_cfg.yaml` 58474 B) | 7 accessories advertised (iids 256, 2304, 2816, 3072, 3328, 3840, 4096); 67 iids registered; iPhone `echo timeout` lines 0; caraccessoryd `accessoriesCount=6` (which of the 7 is absent: not determined). Allocation per process below. CarPlay home page 3 shows Radio, Climate and Vehicle apps. Radio app lists the 4 OCBM FM stations; `veh set radio.frequency 94300` → Media `current 94.3 FM … OCBM Test FM 94.3`. Phone writes NowPlayingInformation `playbackState`. `climate.driverTargetC` 24 shown as 75 °F. `uiSync` stream `07D9F906-…` open, 1 message (173 B) from the phone; DashBoard `Set up UISync session … on display: Cluster_Display`; no reply sent (no responder in the app) |

  Allocation, build 29 (iPhone log `CAF…` lines with `accessory=(…)<iid>`; every other process logs
  `should not allocate accessory … ultraOnly=YES` for the same accessory):

  | Accessory (iid) | Allocated in |
  |---|---|
  | Climate (2304), Seat (3840) | Climate, caraccessoryd |
  | Media (4096), NowPlayingInformation (2816) | Media (`com.apple.CarRadio`), caraccessoryd |
  | ClusterContent (3072) | Vehicle, CarPlay, Climate, caraccessoryd |
  | ClusterNotifications (3328) | CarPlay; MinimalRemoteNotification 3360 (`accessory=(…)3328`) also logged by the Vehicle process |
  | Navigation (256) | Maps |

  Other catalog accessories: not tested on device.
- Phone-owned characteristics have no value until the phone writes them, so register/read of them returns
  −6727. CarPlay Simulator runtime (its own server, 16-iid read): "Values: 5 Errors: 11" (unverified: no log in the repo or the reference index); device run below: 5 held, 11 × −6727.

**Device results, VDP replies** (C2Air, iPhone19,2 iOS 27.3, wireless; box log, iPhone syslog; route content
from an iOS location simulator, randomly picked locations). Build 14 = overlay `20261208T1105Z`, macOS app
build 14, echo re-encoded by the box. Build 16 = overlay `20261208T1203Z`, macOS app build 16 (box relay + app
responder), echo carries the phone's value bytes. Build 17 = overlay `20261208T1307Z` (`1b95da1`), macOS app
CFBundleVersion 17.

| Build | Step | Result |
|---|---|---|
| 14 | connect, responder on | `configResponse` (16 characteristics); `registerResponse` 16 iids, 5 held, 11 × −6727; `writeResponse` status 0; the phone's 2 s `writeRequest` repeat stops |
| 14 | echo not sent (test condition) | `caraccessoryd`: `echo timeout after 0.500s: no confirming update received; discarding pending write, reverting to last confirmed value` (UserEnabled 262); Maps: `send(routeLine:) failed: enabled is false` |
| 14 | with echo | every phone write followed by `updateNotify`; UserEnabled stays true |
| 14 | VehicleEnabled 264 = false (test condition) | Maps `sendRoutingStates() routeState=Active sharingState=Unavailable`; `send(routeLine:) failed: ownsNavigation is false` |
| 14 | host `set vdp 264 true`, iOS Settings › CarPlay › Share my route on, Maps route started | Maps `ownsNavigation=YES`, `send(routeLine:) sending routeLine.identifier`, `sendCurrentLegIndex()`. Phone writes (enumeration names: 03 §6): 258 = true, 262 = true, 261 = 3, 270 = 1, 267 = 1, 269 = 0, 271 = "Apple Maps", 259 = 0, 260 = null, then (second route) an array |
| 14 | Origin 268 / Destination 266 | dict `{entryPoints (null), location {latitude, longitude} (f32), locationThreshold (tag `0x33`, i64, e.g. 2340090528), userVisibleAddress, userVisibleName}`; meaning of `locationThreshold`: unknown |
| 14 | Legs 260, second route | array of 1 leg `{identifier (UUID string), origin, destination (shape as 268/266), coordinates: array of {latitude, longitude, altitude} (f32)}`; RCS messages 127223 / 235703 / 235703 / 125789 B (`s1_00103`/`00115`/`00144`/`00157_vdp-high.bin`); decoded 00103 / 00144 / 00157: 6882 / 12867 / 6792 points |
| 14 | upcoming maneuvers | not on VDP; iAP2 route guidance `0x5201` over the iAP tunnel (The metadata surface §2 Navigation, §5.8) |
| 14 | not observed | any frame on VehicleDataProtocol (low priority, `3E2F3C61…`); CarPlay screen content of shared route |
| 14 | with echo sent | `caraccessoryd` logs `echo timeout pluginID=0 txID=<id> elapsed=<ms>` (Info) for answered and echoed transactions (counts per run: 3, 2, 42); 1 UserEnabled 262 revert; attribution to re-encoding: inference, unverified (../ops/04_OPEN_ITEMS.md) |
| 16 | vehicle-data setting on, Maps route started | streams `vdp-high` + `vdp` open (`DS_OPEN`); registered 16 iids; Legs 260 write message 88,833 B echoed as `updateNotify` 88,809 B; handling max 33.4 ms (arrival to replies queued, `get vdp` `handlingMs.max`); `DS_ERR` 0; SharingState 261 = 3 (Active); iPhone: `echo timeout pluginID=0` lines 0, `receivedAllValues=YES` lines 35 (caraccessoryd 23, Maps 12) |
| 16 | vehicle-data setting off | no `pushed:` line, no stream relayed; SETUP `enabledFeatures` without `vehicleStateProtocol` (`[hevc, altScreen, viewAreas, iAPChannel, sessionManagement]`) |
| 17 | vehicle-data setting on, Maps route started | as build 16: both VDP streams open (app `[datastream] stream n open: clientType 3E2F3C61…` / `FF4A6720…`); `vdp register lane=vdp-high iids=16 held=5 missing=11`; SharingState 261 = 3 (Active); iPhone `echo timeout` lines 0 |

#### 1.7 The message type is direction-asymmetric

Phone to accessory uses `'comm'` (`0x636F6D6D`). Accessory to phone must use `'cmnd'` (`0x636D6E64`).

`_apEndpointRemoteControlSession_startMessageHandling` (`AirPlaySender` @ `0x25175a3d4`) accepts exactly
two `OSType` values:

```asm
mov  w8, 0x6564 ; movk w8, 0x6469, lsl 16   ; 'died'  (internal, disconnect only)
cmp  w0, w8
mov  w8, 0x6e64 ; movk w8, 0x636d, lsl 16   ; 'cmnd'
ccmp w0, w8, #4, ne
b.ne 0x25175a4fc   ->  mov w23, 0 ; ... ; retab
```

The reject path contains no logging call and branches before the `CFRetain`: a silent drop returning
`noErr`. `apEndpointRemoteControlSession_sendMessageInternal` stamps `'comm'` at all four of its send
sites; `CarPlaySDK`'s `_AirPlayReceiverSessionDataStreamSendInternal` stamps `'cmnd'` at all three of
its, and `'comm'` does not appear anywhere in `CarPlaySDK`.

This was the final blocker. An earlier revision built the outbound header by copying the phone's own
frame, which is correct for receive and wrong for transmit. Every ACK was stamped `'comm'` and
discarded. The device sat in FSM state `Pending` (no timeout-to-RST edge), retransmitting SYN-ACK
indefinitely with no diagnostic on either side.

Apple's `_AirPlayReceiverSessionSendiAPMessage` sends iAP as `'sync'` rather than `'asyn'`, with a random
8-byte messageID and a 10 s wait. We send `'asyn'` and it is accepted: the filter never inspects the
kind, the phone sends us `'asyn'`, and `VehicleDataProtocol` uses it. If a future iOS tightens this,
`'sync'` is a two-line change.

#### 1.8 RCS messages span crypto frames

A 65,535-byte iAP2 link packet becomes a 65,567-byte RCS message. The crypto frame length field is `u16`
and the DataStream frames at 16,384 bytes, so any message above one frame arrives in several pieces and
must be reassembled on `totalLength` before the envelope is parsed.

`drain_rcs` in `session.rs` accumulates decrypted plaintext and emits complete messages, capped at
256 KB — `totalLength` is peer-supplied and a corrupt value must not drive allocation on a box with MemTotal 124,552–124,600 kB.

An earlier revision parsed each decrypted frame in isolation, so every multi-frame message failed
`declared == pt.len()` and was dropped. Album artwork was the case that exposed it: Setup (42 B) and the
final fragment (15,852 B) fit one frame and parsed; the two 65,557-byte data messages did not, and the
transfer never completed. Signature in the log: `envelope did NOT parse`.

#### 1.9 CarPlayUpdateData (`fileTransfer`): theme asset transfer

The phone sends the CarPlay theme asset package of the vehicle's theme to the accessory over a type-130
DataStream. Pushed keys: 04_CAPABILITIES_AND_CONFIG.md §What's applied vs parse-only; host end:
../host/00_MACOS_HOST_APP.md (fileTransfer receive).

**Preconditions** (device-observed, conditions below):

| Step | Accessory side | Phone side |
|---|---|---|
| theme support | Identify `TransportSupportsThemeAssets` on the Bluetooth and AirPlay-tunnel arms, `0x4301` param 7 `AssetInformation` {identifier, version} (02_SESSION_LIFECYCLE.md §4.5) | CarKit `vehicle supports theme assets: YES` |
| `/info` | `fileTransferInfo` (mapping; OCBM sends `{}`) | with `updateDataChannel = 1` and the key absent: airplayd `Info response validation failed; entry for fileTransferInfo expected but not found.` |
| SETUP | `fileTransfer` in `enabledFeatures` when proposed | proposes `fileTransfer` |
| stream | admits the client type (relay) | opens client type `09A8AA2D-8932-4048-9492-6B658D42C2A3` (`RCS ref creation start for: CarPlayUpdateData`) |
| decision | — | carkitd compares its staged asset version with the vehicle's `0x4301` param 7 version: vehicle version 1 → `staged asset version … is newer than vehicle's asset version …`, transfer starts; equal (985) → `vehicle doesn't require assets`, no transfer |

`fileTransferInfo` content: `{}` accepted; the expected keys are not given by any source read.

**Messages.** RCS envelope §1.6. Payload = OPACK dictionary. The key set matches the CarPlaySDK log-transfer
messages: `_AirPlayReceiverSessionSendLogArchive` (CarPlaySDK 0xbe98; messageType 1, sessionID, payloadType,
chunkCount), `__AirPlayReceiverSessionSendNextLogArchiveChunk` (0x274038; messageType 2, sessionID, chunkIndex,
data), `__AirPlayReceiverSessionLogTransferDataReceive` (0x2750b8; `cmp w0, 3` request, `cmp w0, 5` accept, key
`accepted`).

| messageType | Direction, kind | Keys (device-observed unless marked) |
|---|---|---|
| 1 header | phone → accessory, `sync` | `messageType`, `sessionID` (UUID string), `payloadType` 1, `chunkCount`, `version` (asset version, 985), `certificate` (PEM, 2 certificates: `Carplay Asset Production Signing` issued by `Apple Application Integration CA 5 - G1`, issued by `Apple Root CA - G3`), `signature` (70 B ECDSA DER), `additions` (898 B) |
| 2 chunk | phone → accessory, `sync` | `messageType`, `sessionID`, `chunkIndex`, `data` (102,400 B; last chunk shorter) |
| 3 request | — | [E] CarPlaySDK 0x2750b8 only; not observed |
| 5 accept | accessory → phone, `asyn` / `cmnd` | `{messageType: 5, accepted: <status>}`; [E] iOS 27 carkitd `-[CRFileReceiver _fileQueue_sendFileAcceptMessageWithStatus:]` 0x10003ba1c (two keys, messageType constant 5); status 0 = `file transfer was accepted`, other = `file was declined with status` (`-[CRFileSender _internalQueue_handleFileAcceptMessage:]` 0x10003defc) |

- **Reply.** Each `sync` (header and every chunk) is answered with `rply`: messageType field 0, the request's
  messageID, OSStatus 0, no payload ([E] `_controlServer_sendResponseInternal` CarPlaySDK 0x27d3e0: no payload
  when there is no response object). The phone sends the next chunk only after the reply
  (`-[CRFileSender didSendMessageForChannel:]`). Without a reply: carkitd `waiting on chunk to send`, after 60 s
  `timed out sending file transfer message`, `failed file transfer for cluster theme version 985`.
- **Close.** After the last chunk the accessory sends the accept message; carkitd logs `file transfer was accepted`,
  `completed file transfer for cluster theme version 985`, `asset version 985 file send completed`.
- **Payload.** Chunks concatenated in `chunkIndex` order = a ZIP archive.
- **Package content** (build-24 transfer, 30,821,866 B, 3,283 entries, deflate): cluster-rendering
  bundle of MobileAsset type `com.apple.MobileAsset.CarDDPAssets` (catalog `fetch.json` `AssetType`). `APL/` (105
  entries, APL framework Lua / luac), top-level theme modules (`*.lua` / `*.luac`), `r/` (2,929 entries:
  `r/ThemeData`, `r/Center_Display/`, `r/Cluster_Display/` with `AssetManifestData`, `Fonts/`, `Images/`),
  `Info.plist` (`CFBundleIdentifier` `44C9FA31EC`, `CFBundleVersion` / `AccessoryContentVersion` 985,
  `CFBundleShortVersionString` 301.23.15, `MinimumSDKVersion` 19.0, `BuildType` release). No entry name or
  `Info.plist` key names a vehicle model or ppid; the display ids `Center_Display` / `Cluster_Display` match the
  pushed `display_uuids`.
- Not verified by OCBM: certificate chain, signature (the signed data is not given by any source read),
  `additions` content, a `checksum` key (named in the app's decoder, not observed).

**Device results.** Test conditions: C2Air, overlay `20261209T0855Z` (`6d6b790`), iPhone19,2 iOS 27.3, wireless;
pushed `carplay_start_session` {wireless, theme_assets}, `theme_asset` `44C9FA31EC:1:19.0`, `display_uuids`
`Center_Display`/`Cluster_Display`, `displayPanels`, Ultra probe `fileTransfer` on; box log, app log, iPhone
syslog, not archived in the repo.

| macOS app build | Reply mode | Result |
|---|---|---|
| 22 | none (store only) | app crash on stream open (`_dispatch_assert_queue_fail` in a `DataStreamRelay` callback; ../host/00_MACOS_HOST_APP.md) |
| 23 | none (no `rply` implemented) | header only (1 message, 3,516 B, stored); phone: `waiting on chunk to send`, 60 s later `timed out sending file transfer message`, `failed to send file transfer chunk 1` |
| 24 | `empty` | 301/301 chunks, 30,821,866 B ZIP (SHA-256 `ddf1317e…37729d504`), header to accept 22.1 s (app log); phone `file transfer was accepted`; every `CAFCarConfiguration` line of the session `ultraEnabled=NO` |

---

### 2. iAP2 link layer

#### 2.1 Apple's implementation is available locally

`iAP2Link.c` and `iAP2LinkAccessory.c` are statically linked into the CarPlay Simulator binary, with
build paths intact: `…/CarPlaySimulator_Devices/Libraries/iAP2/iAP2/Public/iAP2Link/iAP2Link.c`. That is
the accessory-side FSM. The device side (`iAP2LinkDevice.c`) is in the iOS 27 extract's `accessoryd`.
Use these before any vendor implementation.

Accessory FSM actions: `SendDetect`, `SendSYNNewSeq`, `ResendSYN`, `RestartSYNWithRetransmit`,
`ConnectedACK`, `SendSYNACK`, `SendACKForOldSYN`.

`ConnectedACK` asserts the received packet has the SYN bit set and replies with a bare ACK carrying
`seq = sentSeq`, `ack = recvSeq`, `session = 0`, header only. `build_ack` in `iap2-core` is equivalent.

Constraints:

- A repeated SYN with the same seq is safe. `ResendSYN` reuses the latched seq, and `SendSYNACK` seeds its
  base once without storing back, so a repeat produces an identical SYN-ACK.
- The device counts received SYNs and fires `NotifyConnectionFail` at the 11th. Any retry loop needs a cap
  of 10 or fewer.
- Sending DETECT to an attached device re-runs its attach path and resets the link. Resend SYN only.
- Checksum selection is `link[0xd5] == 2`: version 2 uses a 10-byte header and 2-byte Fletcher checksum;
  versions 1 and 3 use the classic 9-byte header and 1-byte negated sum. We negotiate 1. Raising
  `LinkVersion` silently changes the wire format.

#### 2.2 SYN parameter field order

From Apple's validator format strings:

```
version | maxOutstanding | maxPacketSize | retransmitTimeout | cumAckTimeout
        | maxRetransmissions | maxCumAck | numSessionInfo | session[id,type,ver]
```

Bytes 2..4 are `MaxPacketSize`. An earlier reading, taken from SpeedPlay's re-derived stack, had them as
`MaxRetransmissions`.

The tunnel requires `MaxPacketSize = 0xFFFF` — Apple's transport-type-2 template value, matching the
stream's `controlType=2` and the phone's own SYN-ACK. `SYN_PARAMS_ZERO_ACK_TUNNEL` carries it; BT and
wired keep their proven constants.

The phone uses this in full: observed artwork fragments are 65,525-byte link payloads, four times the
16384-byte RCS framing limit. Such a message always spans several crypto frames and requires reassembly
(§1.8).

#### 2.3 Version downgrade

`iAP2LinkCheckNegotiation` logging `Older protocol Version detected on the accessory (3->1)` is benign.
It fires on Bluetooth as well, 81 ms before that link connects and then authenticates and identifies
fully. It rewrites the negotiated parameter block to the version-1 profile but does not change the wire
format.

#### 2.4 Ack-progress liveness (`AckWatch`)

`iap2-core/src/link.rs` `AckWatch`, armed with `SYN_PARAMS` on the wired link (`box/iap2d/src/main.rs`) and the
Bluetooth link (`crates/vendor/wireless/src/bt_driver.rs`); `None` for Zero-Ack parameters, so the AirPlayTunnel link
has none. No wire change: it only observes the peer's ACK field against our sent data packets (`note_acks` reads every
packet in a read buffer).

| Outcome | Condition | Action |
|---|---|---|
| `Stalled(ms)` | oldest unacked packet waited ≥ 2 × RetransmitTimeout (4000 ms) | one log line per stall |
| `Dead` | the peer has acked at least one data packet, and the oldest unacked packet waited ≥ RetransmitTimeout × MaxRetransmissions (2000 ms × 30 = 60 000 ms) | iap2d ends the session; btd closes the RFCOMM session |

A peer that has never acked a data packet is never declared dead. Sequence wrap handled (`seq_at_or_after`). Tests
`ack_watch_*` in `link.rs`. Device run (btd, BT iAP2 link; C2Air V821B, wireless; overlay `20261208T1307Z` (`1b95da1`); macOS app CFBundleVersion 17; iPhone19,2 iOS 27.3): 0 `no ack progress` lines in 13 box
logs; `Stalled` / `Dead` not exercised. iap2d (wired): not tested on device.

---

### 3. Album artwork (link session 2)

NowPlaying attribute 26 carries a transfer id; the JPEG arrives as iAP2 File Transfer datagrams on link
session 2.

```
iPhone -> box  [id][04][size u64 BE]   Setup   (size 0 = probe, ignore)
box -> iPhone  [id][01]                Accept  (required; no data flows without it)
iPhone -> box  [id][flags][data]       Data    bit7 First, bit6 Last
box -> iPhone  [id][05]                Success (after the Last fragment)
```

`Artwork::on_session2` in `iap2-core` implements this and is used by both `iap2d` (wired) and the tunnel.
The trailing payload-checksum byte must be stripped before handing a fragment to the assembler: control
messages self-bound via their `[40 40][total]` header, raw fragments do not, and appending it injects one
stray byte per fragment.

`Artwork::on_session2` treats a Last-flagged fragment as complete only if the accumulated byte count
reaches the declared size. A short buffer is reported as `[art] INCOMPLETE id=… N B of M`, and neither
the image nor a Success reply is emitted: a truncated JPEG the phone believes was delivered is worse
than a missing one.

Verified 2026-07-25 with `carplayd c1db72bea1c8aa0756d9a44d7f33a612`: two transfers, 94,376 B and
102,411 B, both byte-exact against their declared sizes, and visually confirmed in the host app.

macOS cover selection (`host/MacHost/carlink_macOS/OCBM/NowPlayingArtwork.swift`, inputs `nowPlaying` `artworkId` and
`META_ARTWORK` `[id u8][image]`): an announced `artworkId` selects only an image received under exactly that id; an
announced id different from the shown image's id removes the shown image; a title change in a record without `artworkId`
removes the image and the announced id; with no announced id a received image is shown; images under another id are held
(at most 4) until that id is announced or the title changes. Not tested on device.

A superseded comment in `metadata.rs` claimed the phone would not offer artwork until the accessory
declared a supported-artwork-format list in `0x1D01`. No such parameter exists in Apple's iAP2 catalogs,
and no declaration was needed.

---

### 4. Implementation

- `receiver/src/datastream.rs` — RCS envelope, typed builders, generation-guarded outbound sink.
- `receiver/src/session.rs` — stream-130 SETUP arm, key probe, decrypt, RCS reassembly, routing; admission
  per client type: §1.2.
- `receiver/src/ds_relay.rs` — relay list, type-130 admission of listed client types, `CH_DATASTREAM` seam
  (`:9118`), per-stream writer; `receiver/src/info_ext.rs` — pushed `/info` additions and conditional SETUP
  tokens. VDP protocol, OPACK and responder: macOS app (§1.6).
- `receiver/src/events.rs` — `send_iap_message` prefers the DataStream sink, falls back to
  `POST /command`.
- `receiver/src/iap_tunnel.rs` — link state machine, `link_up` gating, session-2 artwork routing.
- `iap2-core/src/link.rs` — `SYN_PARAMS_ZERO_ACK_TUNNEL`, `SYN_PARAMS_TUNNEL_RETRANSMIT`, `AckWatch` (§2.4).

Unhandled inbound frames (C2Air V821B, iPhone19,2 iOS 27.3; box log `box-20261207-211615.log`, not archived in the repo):

| Frame | Log | Handling |
|---|---|---|
| RCS DataStream first inbound frame, 6 B `ff 55 02 00 ee 10` (bytes equal `link::DETECT`, `iap2-core/src/link.rs`) | :256 `[datastream] RX 6 B NOT FF 5A-framed (ctrl=0xee)`; :257 `[events] iAP tunnel Data (6 B) not in a recognized shape`; once per DataStream connect | none; required response unknown |
| BT iAP2 link `0x4E0A` / `0x4E0B` / `0x4E0D` | :180-184 `[bt-driver] RX unrecognized 0x4E0A` / `0x4E0B` / `0x4E0D` | no arm in `bt_driver.rs`; `0x4E0E` is decoded (`DeviceTransportIdentifier`); session reaches `Identified` |

#### 4.1 DataStream loss mid-session — tunnel reset

`session.rs` `DataStreamGuard` (held by the type-130 reader thread), `iap_tunnel.rs`
`datastream_down` / `datastream_up`:

- When the type-130 connection that registered the iAP2 sink ends while its session is still up — not
  superseded by a newer registered sink, and no session-level tunnel reset since it registered — the
  iAP2 tunnel state is discarded. Without this the state stays `Identified` and `iap_tunnel::start()`
  no-ops.
- The next type-130 sink registration in that session starts a fresh DETECT+SYN handshake, only when
  the session is started and it is a wireless-metadata session.
- A session's first DataStream registration does not restart the handshake begun at RECORD; a
  session-level reset disarms a pending re-handshake.
- Device behaviour of a mid-session re-SETUP of type 130: not verified on hardware.

#### 4.2 `sessionState` records (box → host)

`receiver/src/session_state.rs`. carplayd emits one JSON line per transition on the `:9004` metadata
seam (`CH_METADATA`, marker `META_JSON` = `0x02`, no new protocol constant):
`{"kind":"sessionState","session":n,"event":"<event>"}`. `n` = per-carplayd-process phone-session
counter, incremented for each new control connection (first = 1). Each record is also logged as
`[session_state] <record>`.

| `event` | Emitted when |
|---|---|
| `eventChannelUp` | event channel accepted at RECORD and its sender installed |
| `eventChannelDown` | event-channel inbound reader exited (peer EOF, read error, decrypt failure, session end); carries the session number of the session that opened the channel |
| `eventChannelMissing` | RECORD completed with no event channel accepted and none installed; RECORD response unchanged (200); emitted before `recordDone` |
| `recordDone` | RECORD completed |
| `dataStreamUp` | type-130 DataStream connection accepted |
| `dataStreamDown` | type-130 reader exited (peer EOF, read error, decrypt failure, stream/session teardown); carries the session number captured at accept |
| `teardown` | full session teardown (TEARDOWN without streams, or control-connection loss) of a session that completed phase-1 SETUP; once per session |

- Delivery: best-effort, queued (32 records) to a dedicated thread; no control or reader thread waits
  on the seam. Queue full → record dropped (`[session_state] seam queue full — record dropped`). No
  consumer → records dropped; box behaviour unchanged.
- Records of a previous session can arrive after the next session's number is in use; a consumer keys
  on `session`.

Relayed streams (§1.2) emit no `dataStreamUp`/`dataStreamDown` records; their open/close is `DS_OPEN`/`DS_CLOSE` on
`CH_DATASTREAM`. Host fields: [../host/00_MACOS_HOST_APP.md](../host/00_MACOS_HOST_APP.md) §Bench control surface
(`get session`).

---

### 5. Open

1. Inbound `'sync'` obliges a `'rply'`; we log but do not send one on the iAP and VDP streams. All observed
   frames there are `'asyn'`. VDP requests are answered as `'asyn'` messages (§1.6). `CarPlayUpdateData`
   `'sync'` messages are answered with an empty `'rply'` (§1.9).
2. Post-`Identified` frames bypass `state::on_message`, so a re-`0x1D00`, re-`0xAA00` or `0xAA04` falls
   through to the generic dispatcher.
3. The v2 checksum path is understood but untested.
4. We declare 2 link sessions where Apple's transport-type-2 template declares 3, and session version 1
   where it uses 2. Deferred so the first hardware test had one variable; that test has run.
5. `viewAreas` is always emitted in `/info`, but is echoed in the SETUP `enabledFeatures` only when the viewAreas or
   cornerMasks lever is armed (`session.rs` phase-1 SETUP); otherwise the phone logs a warning. `extendedFeatures` is nested inside the HEVC block and so is absent from non-HEVC sessions.
6. RESOLVED. The tunnel Identify now declares the full metadata set, generated from
   `iap2-core::features`; 0x4157/0x4170 and nine other ids were re-added and accepted. See docs/carplay/05_METADATA_AND_CONTROLS.md §6.

---

### 6. Working with iOS logs

- `idevicesyslog` over USB works on iOS 27 and supplied the entire phone-side picture.
- `accessoryd` emits a full iAP2 packet trace:
  `LOG; <t>; <endpoint>; <transport>; <Acc|iPod|Event>; len=; control=; seq=; ack=; session=; hdrChk=;
  payload(len= chk=)=<…>`. `Acc` is the accessory, `iPod` the phone. Transports: `Bluetooth Classic`,
  `AirPlay`.
- The trace is gated on `com.apple.iapd PrintIapPackets`, read at process launch. Installing a profile
  has no effect until `accessoryd` restarts. Reboot the phone and confirm `readLoggingPrefs` appears
  before trusting a null result.
- The trace persists on-device and can be pulled retroactively with `idevicesyslog archive` and
  `/usr/bin/log show --archive`. There is no need to start a capture before the session. Use
  `/usr/bin/log` explicitly; a shell function shadows `log` and swallows arguments.
  **For a WIRED session this is the only way** (2026-09-05): the phone's single port is plugged into
  the box, so `idevicesyslog` cannot run live — unplug, re-plug on the Mac, pull the archive. A live
  phone-side capture exists only on wireless CarPlay. Procedure and caveats: docs/ops/02_TESTING.md
  §"The trace persists — pull it retroactively".
- Do not judge trace availability from an idle sample: `accessoryd` is silent with no accessory attached.
  Plug in an MFi accessory for ten seconds and grep for `LOG;`.
- `grep " accessoryd"` without a word boundary also matches `audioaccessoryd` (AirPods proximity
  pairing). This produced one incorrect conclusion.
- `/tmp` on the box is tmpfs. Copy `/tmp/carplayd_wl.log` off before any reboot.
- Artwork transfers occur after NowPlaying settles. Sampling the box log immediately after session start
  will show no session-2 activity even when it later succeeds.

Tooling: `tools/capture_iphone_carplay.v2.sh`, `tools/extract_iap2_trace.sh`.

---

### 7. Corrections to earlier documents

- docs/wireless/00_WIRELESS_CARPLAY.md assumes `iAPSendMessage` is the inbound carrier. Their message-shape, plist-key and
  link-layer content remains valid; the transport conclusion does not.
- docs/wireless/00_WIRELESS_CARPLAY.md (2026-07-17) identified the failure correctly — unhandled SETUP stream types are dropped — and
  went unactioned for eight days.
- Two pre-consolidation documents (now merged into docs/carplay/05_METADATA_AND_CONTROLS.md) identified `carEndpoint_createiAPChannelIfNeeded` and
  `carEndpoint_sendCommandOverRCSChannel` as the mechanism on 2026-07-23, then retracted it as dead code
  because a static caller search found no callers. The call is made indirectly through endpoint
  activation. Absence of an observed caller is not evidence of absence of a caller.
- docs/wireless/00_WIRELESS_CARPLAY.md's params 6/7 conclusion is scoped to the Bluetooth Identify only.
- docs/ops/03_REFERENCE_INDEX.md stated the iAP2 link layer was not available locally; Apple's copy is in the Simulator binary.
  It also demoted the iOS extracts, which supplied the answer.
- docs/carplay/03_SDK_GROUND_TRUTH.md §1's stated root cause is not the root cause; §8.1's rejection of `0xFFFF` was wrong and was
  cited to block the required change.
- docs/carplay/02_SESSION_LIFECYCLE.md's Zero-Ack row instructed readers not to make that same change.

#### Claims made and later corrected during this investigation

Each was a generalisation from partial evidence, stated as an observation:

1. `accessoryd`'s `dataLength: 9` was attributed to the AirPlay transport; it was a Bluetooth endpoint.
2. A re-DETECT was attributed to sink registration; it was a startup race, and a second capture with no
   RCS channel at all showed the same behaviour.
3. The stream-130 SETUP arm was described as inert when the feature flag was unset; it was not gated.
4. DETECT #2 was said to precede the phone's SYN-ACK by 5.7 ms; the archived traces show it following by
   13 ms. The box-side log needed to settle this was never archived.
5. The phone was said not to offer the artwork transfer; the measurement was taken before the transfer
   occurs in a session.
6. A 65,525-byte artwork fragment was said to have been received intact despite exceeding the crypto
   frame size, and was carried into two documents as evidence that reassembly was unnecessary. It had
   been dropped: the log showed eight `envelope did NOT parse` and artwork never completed. The claim
   came from grepping for the fragment's arrival on the link rather than for the transfer's completion.

7. `rx-only` — declaring receives without their sends — was proposed as a way past the reject. Apple's
   reason enum names that exact condition `OptionalMsgNotValidWithoutRequiredMsgs`; the device refuted
   it in one session (docs/carplay/05_METADATA_AND_CONTROLS.md §6.2).
8. The bare `[len=4][pid=6]` reject marker was read as "iOS objects to param 6". It is a generic
   rejection marker: it appeared unchanged in a run where param 6 was the accepted baseline. This also
   invalidates docs/wireless/00_WIRELESS_CARPLAY.md's "params 6/7 growth is rejected as a class", which was read off the same signal
   and blocked the metadata work for two days.

Practice: cite the capture, the line and the transport for every on-wire claim. When the device can be
asked directly, ask it — `accessoryd` names the parameter, the message id and the reason (docs/carplay/05_METADATA_AND_CONTROLS.md §6.5).

---

### 8. The 2026-07-31 → 08-10 regression (added 2026-08-10)

**The channel documented above was dead for ten days.** The failure mode does not show in A/V health
checks; read this section before touching this code.

**What broke.** The 2026-07-31 commit that added the scid guard (its hash no longer resolves after the history rewrite) added a guard rejecting any SETUP stream whose
`streamConnectionID` was 0 or absent, applied to **every** stream type. Per §1.3 the RCS iAP channel
carries no `streamConnectionID` at all, so `unwrap_or(0)` yielded 0 and every type-130 SETUP was
skipped *before reaching its own handler*. No `streamID` transport token went back, so — exactly as
§1.3 predicts — the phone's outbound path never existed.

**Why it survived ten days and ten commits to `session.rs`:**

1. **It is silent by construction.** A/V is a different stream set on a different code path. Video and
   audio stayed perfect (32–37 fps, zero decrypt failures) for the whole outage. Every health check
   that sampled A/V reported green.
2. **The guard was never written down.** It appears only in that commit's message, credited to
   "the docs/carplay/03_SDK_GROUND_TRUTH.md Simulator-verification fixes" — and docs/carplay/03_SDK_GROUND_TRUTH.md §7 does not mention it. Nobody could
   review a scope that was never stated.
3. **The error counters all read zero, correctly.** Zero `iAPSendMessage` 400s, because there were
   zero sends. Absence of traffic looked like absence of errors.
4. **The oracle could not see it.** `relay.rs::setup_surface` compared `streams[].type` only, so a
   response that kept `{type:130}` and dropped `streamID` diffed clean. Widened to a per-stream key
   set on 2026-08-10.
5. **docs/ops/02_TESTING.md's triage table pointed away from it** — "no stream-130 SETUP at all → look at `/info` and
   the `enabledFeatures` echo". The SETUP *was* arriving; we were refusing it. Row added.

**How it was found:** the box log was read for what the *phone* was asking, not for what we were
failing to do. The rejection printed 33 times per session in plain text. Sampling A/V health and
tunnel state showed only that metadata was absent, not why.

**Fix.** The guard is now an allowlist of the types whose key derivation consumes scid
(`100..=102 | 110 | 111`); everything else falls through to its own arm, and an unimplemented type is
omitted at the `_` arm with a named diagnostic, as Apple's receiver does. Regression test:
`crates/vendor/receiver/tests/setup_stream_130.rs` (a type-130 SETUP with no `streamConnectionID`
must yield a response entry with a non-zero `streamID`; a type-110 with scid 0 must still be skipped).

**Evidence.** `docs/ops/captures/2026-08-10_REGRESSION_datastream130_scid_rejected.txt` — 33 rejections in
one session, the SYN → reject → resent-SYN causal sequence, and the before/after contrast against
`2026-07-25_SUCCESS_airplayd_wl_handshake.txt:25,36` (same `scid=0`, accepted, `seed` salt solved).

**⚠️ Status as of 2026-08-10: the fix is not hardware-validated, and the arm behind it has ZERO hardware hours.** At the last
07-25 commit (hash no longer resolves; the last commit before the 2026-07-31 guard) `session.rs` had no 130 arm, no scid guard and no key probe, and
`datastream.rs` did not exist. The code that produced the 07-25 success was never committed in that
form — it was rewritten into the 2026-07-31 guard commit alongside the guard that made it unreachable. So the 07-25
capture proves the **protocol shape**, not this implementation. Treat the next wireless session as a
first run of the accept path, the key probe, the RCS reassembly buffer and the supersede logic.

---

## SDK research — messages and controls

<!-- absorbed: ../carplay/05_METADATA_AND_CONTROLS.md -->

Reference for two host-app windows: a **Metadata** viewer (what CarPlay can push to a wired accessory
and over which channel) and a **Controls** window (clickable buttons that send HID reports / `/command`
messages to the phone). Grounded read-only in Apple's **CarPlaySimulator** SDK, the machine-generated iAP2 `spec.rs`,
the wire-verified `ncm_carplayd/research/WIRED_*` captures, and the live ocbm / ncm_carplayd
sources. Companion to **docs/carplay/03_SDK_GROUND_TRUTH.md** (SDK ground truth) — this doc drills into §7/§8/§9 for these two windows.

Claims are **[E]** evidenced (string / exported symbol / extracted const bytes / wire capture cited) or
**[I]** inferred. New-vs-docs/carplay/03_SDK_GROUND_TRUTH.md findings are flagged **[NEW]**.

### 0. Sources used (beyond docs/carplay/03_SDK_GROUND_TRUTH.md)
- **CarPlaySDK binary** (arm64e): `…/CarPlaySimulator.devicekitplugin/Contents/Frameworks/CarPlaySDK.framework/Versions/A/CarPlaySDK` (6.6 MB). `strings`/`nm -gU`/`otool -tV`. Strings dumped to scratchpad `sdk_strings.txt`.
- **iAP2 spec crate** (machine-generated from the plugin): `crates/vendor/iap2-core/src/spec.rs` (the live copy; an older one remains in the `carplayd` PoC checkout, outside the repo) — message IDs + Apple's own param-ID names.
- **Wire captures** (stock CCPA, byte-decoded): `ncm_carplayd/research/WIRED_METADATA_PLANE.md`, `WIRED_ALBUM_ART.md`, `WIRED_NAV_METADATA.md`.
- **ios27 HID inventory:** `ncm_carplayd/research/ios27_sdk_inventory/11_hid_input.md`.
- **Live code:** `box/carplayd/src/main.rs`, `box/iap2d/src/main.rs`; `crates/vendor/receiver/src/{session.rs,events.rs,hid.rs,info.rs}` (vendored from `ncm_carplayd/receiver_core`); an older copy of `hid.rs`/`info.rs` remains in the archived `carplayd` PoC checkout, outside the repo.

---

## QUESTION 1 — METADATA CATALOG

### 1.0 The load-bearing split: TWO planes, TWO transports
Wired CarPlay multiplexes two logical control planes over the single USB link, and **metadata is split
across both** [E — `WIRED_METADATA_PLANE.md` §"The load-bearing fact"; docs/carplay/03_SDK_GROUND_TRUTH.md §7,§9]:

| Plane | Transport | Terminated today by | Carries |
|---|---|---|---|
| **AirPlay/IP session** | RTSP `/command` (binary-plist, encrypted "Events" channel) + A/V/HID streams | box `carplayd` (`crates/vendor/receiver`) | UI/session control: modes, ducking, night-mode, appearance, limitedUI, focus, view-area, vehicle-info, HID reports, Siri trigger. **NO now-playing/nav/call text.** |
| **iAP2 control session** | iAP2 TLV messages over the MFi link (msgId + nested param TLVs) | box `iap2d` (MFi auth + Identify **+ the generated declare/subscribe metadata plane**, corrected 2026-08-16) | NowPlaying (artist/title/album/artwork), CallState, RouteGuidance/turn-by-turn, MediaLibrary; Location and Vehicle ride the same session but are accessory-SOURCED (we would send them, not receive them — §2.1; opt-in declaration + box relay of a host-authored body via `CH_IAP_TX`; no box-side encoder; hardware status §5.9). |

**Consequence for the Metadata window:** artist/title/nav/call text is an **iAP2** feed that the box's
`iap2d` must subscribe to — it never rides the AirPlay `/command` channel. The AirPlay `/command` inbound
list is a *different* metadata family (UI state, not media content).

### 1.1 (a) AirPlay `/command` inbound metadata (iOS → accessory) [E]
Transport: `POST /command` binary-plist `{type, params}` on the encrypted event channel; each dispatched
to a `..._f` callback. From docs/carplay/03_SDK_GROUND_TRUTH.md §9 + binary string windows (`sdk_strings.txt` ~8690–9140). Payload
schemas below are **[E]** where the adjacent key strings sit next to the command name in the binary.

| type | direction | payload fields (evidenced keys) | meaning |
|---|---|---|---|
| `modesChanged` | iOS→acc | mode state: `screen`, `mainAudio`, `speech`, `phone`, `turns`, each with `entity`{controller/accessory/none} + `permanent*`; `speechMode`{none/speaking/recognizing} | who owns each resource now. Log fmt: `Modes changed: screen %s (permScreen %s), mainAudio %s …` [E]. Measured 345× in one wired session, 2026-09-05 |
| `requestUI` | iOS→acc | payload not decoded on this project | the phone asking the accessory to bring the CarPlay UI forward. R14G17 Integration Guide line 106: "requestUI: interface to handle accessory UI requests from the controller" (delegate callback); the same verb is also our OUTBOUND `AirPlayReceiverSessionRequestUI` (IG line 112, `AirPlayCommon.h:679`). Measured inbound 17× in one wired session, 2026-09-05. **Logging-only by design — see below** [E] |
| `suggestUI` | iOS→acc | payload not decoded on this project | the softer variant (`altScreenSuggestUIURLs`, docs/carplay/06_AV_PIPELINE.md). Absent from R14G17 (post-2017 verb; docs/carplay/03_SDK_GROUND_TRUTH.md §9 lists it from CarPlaySDK strings). Measured inbound 20× in the same session. **Logging-only by design — see below** [E — measured; semantics [I]] |
| `duckAudio` | iOS→acc | `durationMs` (f64), target gain | lower accessory audio. Log: `Delegating ducking of audio to %f within %f seconds` [E] |
| `unduckAudio` | iOS→acc | `durationMs` | restore. `Delegating unducking of audio within %f seconds` [E] |
| `setNightMode` | iOS→acc | night-mode bool/enum (`nightMode`) | day/night UI switch [E — `setNightMode` string] |
| `uiAppearanceUpdate` | iOS→acc | `appearanceMode` (`AirPlayAppearanceMode`), `appearanceSetting` (`AirPlayAppearanceSetting`) | UI light/dark/tint. Fn `AirPlayReceiverSessionUIAppearanceUpdate(…, AirPlayAppearanceMode, AirPlayAppearanceSetting, …)` [E] |
| `mapAppearanceUpdate` | iOS→acc | `appearanceMode`, `appearanceSetting` | map light/dark [E] |
| `setLimitedUI` | iOS→acc | `limitedUI` / `limitedUIElements` (element token array) | restrict UI element set [E] |
| `showUI` | iOS→acc | `uuid`, `url` | foreground a URL. `ShowUI from controller uuid=%@ url=%@` [E] |
| `changeUIContext` / `stopUI` | iOS→acc | `urls`, context ids | UI-context handoff [E] |
| `performHapticFeedback` | iOS→acc | `hapticFeedbackType`, `uuid` | pulse a haptic [E — adjacent keys] |
| `deviceOfferFocus` | iOS→acc | `uuid`, `originXPixels/originYPixels/widthPixels/heightPixels`, `focusHeading` | offer input focus to a region [E — adjacent keys] |
| `startSession` / `stopSession` | iOS→acc | `stopSession` carries `disconnectReason` (u32). `Received stopSession command with reason %u` | session lifecycle [E] |
| `tearDownStreams` | iOS→acc | `streams[]` (`streamConnectionID`, `streamID`, `type`) | drop specific streams [E] |
| `requestViewArea` | iOS→acc | view-area request | ask accessory to change view area [E] |
| `setEnhancedSiriParams` | iOS→acc | `enhancedSiriParameters`: `bufferSizeMs`, `bufferAudioFormat`, `burstPeriodMs`, `voiceModelLanguage` | configure Siri mic buffering [E — adjacent keys] |
| `setOEMLogConfiguration` / `handleLogArchiveRequest` | iOS→acc | log config | OEM log control [E] |

**ocbm status:** `receiver::session::AvSession::command()` **logs every inbound `/command` type** and
forwards the raw plist to the host over the `:9004` metadata seam (`META_CMD`): the
`[command] ← iPhone POST /command type='{ty}'` log, then
`iap2_core::metadata::emit_command_plist(request_plist)`. `metadata::emit_command_plist` owns the single
`:9004` connection this process makes (it replaced the `META_SINK` static), because ocbmd keeps one
producer per channel and two sockets from the same process evicted each other in a loop. The Metadata
window can therefore display the inbound `type` + raw params for every command above.

**One inbound command is acted on: `modesChanged`.** It drives two effects:

- `events::handle_inbound_event`'s `modesChanged` arm updates the MainScreen-focus atomic read by
  `events::screen_focused`.
- `events::modes_changed_tunnel_nudge()` fires a one-shot iAP2-tunnel link nudge
  (docs/carplay/02_SESSION_LIFECYCLE.md, "The structural gate"). It is wired on BOTH the event channel and `session::command()`, because
  `events.rs` records that inbound `modesChanged` arrives on the CONTROL channel.

`disableBluetooth` is recognised and logged but deliberately not acted on; everything else is
display-only. [E — cited symbols]

**Inbound `requestUI` / `suggestUI` are logging-only BY DESIGN (owner decision 2026-09-05). Do not
"fix" this.**

- Measured in a wired, iPhone-only session on 2026-09-05: the phone sent `POST /command`
  `type='requestUI'` 17×, `type='suggestUI'` 20× and `type='modesChanged'` 345×.
- `carplayd` logs each via the `[command] ← iPhone POST /command type=…` line above and forwards the raw
  plist over the `:9004` seam. `suggestUI` appears nowhere in the box's Rust source
  (`rg suggestUI crates box` → nothing). Neither reaches the app as a structured event; that session's
  app metadata stream carried only nowPlaying / callState / routeGuidance / maneuver / appList / power
  and similar. This is the intended state.
- Rationale: the mechanism serves a head unit that must BACKGROUND its projection UI behind an OS-level
  screen of its own (native navigation, reverse camera, vehicle settings) and restore it when the phone
  asks. `requestUI` is the phone's "bring me back" (the accessory-initiated mirror is the outbound
  `requestUI` — R14G17 IG line 671, "Requests UI to be shown on the other side"); `suggestUI` is the soft
  version. This app has no OS-level UI to yield to (the projection is the whole surface), so there is
  nothing to act on. **Log and leave.**
- An unhandled inbound `requestUI` / `suggestUI` is a decision, not a gap. The outbound `requestUI`
  (`events::send_request_ui`, the Home-button history in §2.2/§Q2) is a separate, unrelated path.

[E — measured counts; the rationale is the owner's stated design, not something in R14G17]

### 1.2 (b) NowPlaying / media metadata → **iAP2**, not AirPlay [E, wire-verified]
**Answer: wired CarPlay delivers artist/title/album/artwork/playback-state to the accessory over an iAP2
NowPlaying session — NOT AirPlay SET_PARAMETER/DAAP, NOT MediaRemote.** The AirPlay plane carries no
now-playing text; the CarPlay *video* already renders the now-playing UI, so the iAP2 feed exists for the
head unit's own surfaces (cluster / dashboard / our host window). [E — `WIRED_METADATA_PLANE.md` §"metadata
is iAP2, NOT AirPlay"]

**iAP2 message IDs** [E — `spec.rs` NOW_PLAYING consts, wire-confirmed `WIRED_METADATA_PLANE.md`]:

| msgId | name | source | role |
|---|---|---|---|
| `0x5000` | StartNowPlayingUpdates | Accessory | **subscribe** (3 params = the attribute groups to receive) |
| `0x5001` | NowPlayingUpdate | Device (iOS) | the delta stream (~2/s) |
| `0x5002` | StopNowPlayingUpdates | Accessory | unsubscribe |
| `0x5003` | SetNowPlayingInformation | Accessory | accessory→iOS push (rarely used) |

`0x5001` carries **two param groups** [E — `spec.rs` `mod now_playing`]:
- **MediaItemAttributes** (group id 0) — wire-verified param map [E — `WIRED_METADATA_PLANE.md` L120-127]:

| attr id | field | type |
|---|---|---|
| 0x01 | Title | utf8 |
| 0x04 | Duration | u32 ms |
| 0x06 | Album | utf8 |
| 0x0c | Artist | utf8 |
| 0x1a | **Artwork** | u8 = fileTransferIdentifier (→ iAP2 File Transfer, see below) |

  (Genre/other attrs exist in the catalog; only the subscribed ones stream.)
- **PlaybackAttributes** (group id 1) [E]: id 0x00 PlaybackStatus (u8 play/pause/stop), id 0x01
  ElapsedTime (u32 ms), id 0x07 AppName (utf8, e.g. "Music"). Catalog also: queue index/count, shuffle,
  repeat, `SetElapsedTimeAvailable` [E — `WIRED_METADATA_PLANE.md` §36-40].

**What the accessory must do to receive it** (all four are required) [E —
`WIRED_METADATA_PLANE.md` L133-140]:
1. Complete iAP2 auth+identify (state ≥ 5).
2. **Declare `0x5001` receivable** in the `0x1D01 IdentificationInformation` `MessagesReceivedFromDevice`
   list — *iOS sends nothing until you declare you can receive it.* Byte-exact subscribes fired but got
   **0 RX** until the declaration was added. Stock declared recv set = `4e0a 4e0b 4155 5001 fffa fffc 5201
   5202`.
3. **Subscribe** `StartNowPlayingUpdates 0x5000` naming the attribute groups/ids wanted. Stock subscribe
   body (`WIRED_METADATA_PLANE.md` L100-104): group id0 MediaItem = {0x01,0x04,0x06,0x0c,0x1a}, group id1
   Playback = {0x00,0x01,0x07}.
4. Merge deltas (it's a DELTA stream: full title/artist on track change, then elapsed-only frames — merge
   non-empty fields per feed or elapsed frames blank the title). [E]

**Artwork** is NOT inline — attr 0x1a is a **fileTransferIdentifier**; the JPEG (600×600 JFIF, ~100 KB)
arrives over a separate **iAP2 File Transfer session** (link session 2, type 1 = FileTransfer) [E —
`WIRED_ALBUM_ART.md`, fully wire-decoded + SOLVED]. Prereqs: subscribe attr 0x1a, declare `0x5001`,
negotiate session-2 as type 1 in the link SYN, send the `[id][0x01]` Accept, reassemble Data fragments
(`[id][First|Last|Type]…`), complete on the `Last` bit (0x40) or byte count.

### 1.3 (c) Navigation metadata — distinguish THREE directions [E]
Three distinct nav mechanisms; do not conflate them:

**(i) Turn-by-turn / route guidance = iAP2, iOS → accessory** [E — `spec.rs` ROUTE_GUIDANCE consts, wire-verified
`WIRED_NAV_METADATA.md`]. This is the one that feeds a nav card in the Metadata window.

| msgId | name | source |
|---|---|---|
| `0x5200` | StartRouteGuidanceUpdates | Accessory (subscribe, 6 params) |
| `0x5201` | RouteGuidanceUpdate | Device — trip summary, ~1/s (27 params) |
| `0x5202` | RouteGuidanceManeuverInformation | Device — the current turn (14 params) |
| `0x5203` | StopRouteGuidanceUpdates | Accessory |
| `0x5204` | LaneGuidanceInformation | Device |

`0x5201` param names (Apple's own) [E — `spec.rs` `mod route_guidance_update`]: RouteGuidanceState,
ManeuverState, CurrentRoadName(3, utf8), DestinationName(4), EstimatedTimeOfArrival(5, u64 epoch),
TimeRemainingToDestination(6, u64 s), DistanceRemaining(7, u32 m), DistanceRemainingDisplayString(8),
…Units(9), DistanceRemainingToNextManeuver(10, u32 m) + display string(11)/units(12),
RouteGuidanceManeuverCurrentList(13), …TotalCount(14), VisibleInApp(15), LaneGuidanceCurrentIndex/TotalCount(16/17), PresentLaneGuidance(18), SourceName(19), SourceSupportsRouteGuidance(20), DestinationTimeZoneOffsetMinutes(21), and EV/charging fields (22-26). Which of these we parse: §5.8.
`0x5202` [E — `spec.rs` `mod route_maneuver`]: ManeuverDescription(2, utf8), ManeuverType(3, enum),
AfterManeuverRoadName(4), DistanceBetweenManeuver(5, u32 m) + string(6)/units(7), DrivingSide(8),
JunctionType(9), JunctionElementAngle(10)/ExitAngle(11), LinkedLaneGuidanceInformation(12), ExitInfo(13 — only sent when the 0x5200 subscribe includes selector 3, sent since 2026-10-19 as a test, §5.8). Wire-verified live values in `WIRED_NAV_METADATA.md`.

**Extra offer gate for nav** [E — `WIRED_NAV_METADATA.md` §"offer gate"]: beyond declaring 0x5201/0x5202
receivable + subscribing, iOS withholds route guidance unless the accessory declares a
**RouteGuidanceDisplayComponent (id 30)** in `0x1D01` — `{identifier:u16=42, name:utf8="RouteGuidance"}`
(`spec.rs` `ident::ROUTE_GUIDANCE_DISPLAY_COMPONENT` and its sub-params). Only then do updates flow
on an active Apple Maps route.

**(ii) VDC `Navigation` accessory = VehicleDataProtocol characteristics, both directions** [E — docs/carplay/03_SDK_GROUND_TRUTH.md §6].
The VDC `Navigation` accessory (`0E000002`, `reference/carplay_sdk/apple_vdc/`) carries
`RouteStatus`/`SystemInformation`/`RouteSharing` characteristics over the VehicleDataProtocol
DataStreams (§1.2), not iAP2. Per-characteristic `oemWritability`: 03_SDK_GROUND_TRUTH.md §6 (OCBM
emission table). Device-observed phone → accessory `writeRequest` of `UserEnabled`: §1.6. NMEA-0183 sensor forwarding (`GPRMC/GPGGA/…` + Apple
`OHPR`/`PAACD`/`PAGCD`/`PASCD`) is the separate iAP2 location plane.

**(iii) AirPlay `/command`** carries only `changeMapZoomLevel` (`{zoomDirection}`, accessory→iOS) and the
`turns` audio mode — no route text. [E — docs/carplay/03_SDK_GROUND_TRUTH.md §6/§9]

### 1.4 (d) Telephony / CallState metadata = iAP2, iOS → accessory [E]
| msgId | name | source |
|---|---|---|
| `0x4154` | StartCallStateUpdates | Accessory (subscribe, 12 params) |
| `0x4155` | CallStateUpdate | Device |
| `0x4156` | StopCallStateUpdates | Accessory |

`0x4155` params [E — `spec.rs` `mod call_state`]: RemoteID(0), DisplayName(1, utf8), Status(2, enum),
Direction(3, enum), CallUUID(4), AddressBookID(6), Label(7), Service(8, enum), IsConferenced(9),
ConferenceGroup(10), DisconnectReason(11), StartTimestamp(12, secs64). Stock subscribe = flat attrs 0-4;
idle wire `41 55 00 05 00 02 00` → Status(id2,u8)=0. [E — `WIRED_METADATA_PLANE.md` L105-118,131]

Declare `0x4155` receivable + subscribe `0x4154`. Phonebook / call-history (List-Updates `0x4170`) are
**not** in the stock declared set [E — `WIRED_METADATA_PLANE.md` L138-140]. They are not BT-consent gated:
the Contacts & Favorites prompt is driven by the iAP2 declaration of `0x4170`, with no Bluetooth phonebook
profile involved (§6.4). `0x4170`/`0x4171` are declared at tier `extended` and above, and ListUpdate frames
arrived (§6.6).

### 1.5 (e) Everything else
| Category | Direction | Transport | Fields (evidenced) |
|---|---|---|---|
| **MediaLibrary** | iOS→acc | iAP2 `0x4C00-0x4C09` [E `spec.rs`] | library info/updates + `PlayMediaLibrary*` (accessory can request playback). Not captured wired; low value. |
| **Night mode** | iOS→acc | AirPlay `/command setNightMode` **and** `/info nightMode` [E] | day/night. `/info nightMode` is the static declaration; `setNightMode` is the live Class-B update. |
| **UI / map appearance** | iOS→acc | AirPlay `uiAppearanceUpdate` / `mapAppearanceUpdate` [E] | `appearanceMode` + `appearanceSetting`. |
| **limitedUI** | iOS→acc | AirPlay `/info limitedUI`/`limitedUIElements` + `/command setLimitedUI` [E] | element-token set the head unit restricts. |
| **Vehicle information** | acc→iOS | AirPlay `/command updateVehicleInformation` (outbound) + `/info vehicleInformation`; live telemetry over VDC | `vehicleInformation` blob [E]. |
| **oemIcon negotiation** | acc↔iOS | AirPlay `/info` keys `oemIcon`/`oemIcons`/`oemIconLabel`/`oemIconVisible`/`initialIconAppearance` [E] | OEM branding icon; static in `/info`, visibility toggled live. |
| **softwareVersion / identity** | acc→iOS | AirPlay `/info` (`sourceVersion`, `firmwareRevision`, `OSInfo`, `model`) + iAP2 identify | Class-A (reconnect to change) per docs/carplay/03_SDK_GROUND_TRUTH.md §3. |
| **Device language / time** | iOS→acc | iAP2 `DeviceLanguageUpdate 0x4E0A`, `DeviceTimeUpdate 0x4E0B` [E `spec.rs`] | locale/clock; in the stock declared recv set. |

---

### Q1 SUMMARY TABLE — category → transport → available on our stack today

| Metadata category | Direction | Transport (id / endpoint) | On our stack today? |
|---|---|---|---|
| Inbound `/command` UI state (modes/duck/nightMode/appearance/limitedUI/focus/haptic…) | iOS→acc | AirPlay `POST /command` | **YES (display)** — `session.rs` logs + forwards raw plist to host `:9004`; not acted on |
| NowPlaying text (title/artist/album/duration/playback/elapsed) | iOS→acc | iAP2 `0x5000`/`0x5001` | **YES** — declared + subscribed from `features::active()`; parsed by `metadata::dispatch` and forwarded to the host `:9004` seam |
| Album artwork | iOS→acc | iAP2 File Transfer (session 2, ref by NowPlaying attr 0x1a) | **YES** — `metadata::Artwork` reassembles the session-2 transfer inside `iap2d`'s link loop |
| Route guidance / turn-by-turn | iOS→acc | iAP2 `0x5200`/`0x5201`/`0x5202` (+ id30 component gate) | **YES** — same generated declare/subscribe plane |
| CallState | iOS→acc | iAP2 `0x4154`/`0x4155` | **YES** — declared + subscribed at the default *proven* tier (`features.rs` `call_state`) |
| MediaLibrary | iOS→acc | iAP2 `0x4C00-09` | **TIER-GATED** — in the generated table as `media_library` at the `capability` tier (`features.rs`: start 0x4C03, stop 0x4C05, also 0x4C00/0x4C02, updates 0x4C01/0x4C04); NOT declared or subscribed at the default *proven* tier, so nothing arrives unless the app pushes `metadata.tier: all` — but tier `all` (which includes it) is **refuted as a whole on the AirPlayTunnel arm** (`0x1D03`, 2026-08-10, §4 callout). The phone named only the three `voice_over_cursor` ids, then rejected generically with them skipped, so `media_library` itself was never isolated as a culprit or as innocent. No recorded wired run |
| GPS / vehicle telemetry (nav INPUT) | **acc→iOS** | VDC `Navigation` + NMEA; iAP2 0xFFFB / 0xA101 | iAP2: opt-in declaration + box relay of a host-authored body (`CH_IAP_TX`); status §5.9. VDC: `Navigation` (route sharing) answered, §1.6; other VDC accessories not declared |
| Night mode / appearance / limitedUI / oemIcon / vehicleInfo | iOS→acc / acc→iOS | AirPlay `/command` + `/info` | **PARTIAL** — inbound `/command` variants are logged/forwarded; the outbound `setNightMode` / `uiAppearanceUpdate` / `mapAppearanceUpdate` / `setLimitedUI` senders are host-driven |

`iap2d` arms the app-pushed metadata policy and, once Identified, fires every `Start*Updates` in the
active tier from the same generated table params 6/7 come from.

---

## QUESTION 2 — HID CONTROL SEMANTICS

### 2.0 Transport recap [E]
Every HID input report is accessory→iOS: `AirPlayReceiverSessionSendHIDReport(session, uuid, report, len)`
→ AirPlay `/command {type:"hidSendReport", uuid:<hex>, hidReport:<bytes>}` on the encrypted event channel
(`events::send_hid_report`). Over iAP2 the same is `AccessoryHIDReport 0x6802` after `StartHID 0x6800`
(`spec.rs` `MSG_START_HID`/`MSG_ACCESSORY_HID_REPORT`). Each report is addressed by the **UID** the accessory declared in `/info hidDevices[]`;
there is **no report-ID prefix** — devices are disambiguated purely by `uuid`. Coordinates (touch/touchpad)
are **absolute 16-bit in [0, LogicalMaximum]**, LogicalMax = advertised display resolution, written into
the descriptor at build time. [E — docs/carplay/03_SDK_GROUND_TRUTH.md §8, `nm` symbols]

### 2.1 [NEW] The descriptor templates are STATIC const bytes — documented byte-exact
docs/carplay/03_SDK_GROUND_TRUTH.md §8 and the ios27 inventory (11_hid_input.md O1) said knob/touchpad/telephony descriptor bytes were
"runtime-built, not in const." **That is wrong for the button devices** — every non-touchscreen builder
`memcpy`s a fixed const blob out of `__TEXT __const` and returns a constant length. Only the touchscreen
builders set X/Y LogicalMax at runtime. Documented from `CarPlaySDK` (`otool -tV` gave each
`*CreateDescriptor`'s length + const address; bytes read from file offset). **[E — const bytes below]**

#### Report layouts (verified from the extracted descriptor bytes)

| Device | `nm` symbol | descriptor len | report len | layout |
|---|---|---|---|---|
| **TouchScreen single** | `HIDTouchScreenSingleCreateDescriptor` | runtime | **5 B** | `[tip:1b + 7b pad][X:u16 LE][Y:u16 LE]`, X/Y abs in [0,res] |
| TouchScreen single+cancel | `…SingleWithCancel…` | runtime | 5 B | tip bit + cancel bit in byte 0 |
| TouchScreen multi | `…MultiCreateDescriptor` | runtime | 12 B | 2× `[id][tip][X][Y]` per docs/carplay/03_SDK_GROUND_TRUTH.md §8 |
| **MediaButtons** | `HIDMediaButtonsCreateDescriptor` | 0x28 | **1 B** | Consumer array index (see below) |
| **TelephonyButtons** | `HIDTelephonyCreateDescriptor` | 0x39 | **1 B** | Telephony array index (see below) |
| **DPad** | `HIDDPadCreateDescriptor` | 0x27 | **2 B** | Consumer Var bitfields (see below) |
| **Knob minimal** | `HIDKnobMinimalCreateDescriptor` | 0x27 | **2 B** | `[Select:bit0 | 7b pad][Wheel:i8 rel]` |
| **Knob basic** | `HIDKnobBasicCreateDescriptor` | 0x33 | **2 B** | `[Select:b0, Home:b1, Back:b2 | 5b pad][Wheel:i8 rel]` |
| **Knob full** | `HIDKnobCreateDescriptor` | 0x46 | **4 B** | `[Select/Home/Back bits][NudgeX:i8][NudgeY:i8][Wheel:i8 rel]` |
| **TouchpadButtons** | `HIDTouchpadButtonsCreateDescriptor` | 0x25 | **1 B** | `[Select:b0, Back:b1, Home:b2 | 5b pad]` |
| Touchpad | `HIDTouchpadOnlyCreateDescriptor` | 0x50 | var | abs X/Y scaled to `touchpadWidth×Height` + scroll deltas |
| Touchpad multichar | `HIDTouchpadMultiCharacterCreateDescriptor` | 0xA0 | var | pointer + character entry |
| **SteeringWheel** | `HIDSteeringWheelCreateDescriptor` | 0x5c | **3 B** | `[Select/0x0232/Back bits][Menu 0x40-0x45: 6 bits][Wheel:i8 rel]` |
| Proximity | `HIDProximityCreateDescriptor` | 0x16 | 1 B | Sensor page presence bit |

**[NEW] This corrects docs/carplay/03_SDK_GROUND_TRUTH.md §8's knob guess** (`[buttons][X][Y][rot rel]`, 4 B): the real knob is
`[buttons][wheel:i8]` (minimal/basic, 2 B) — no X/Y — and the "full" variant adds nudge as X/Y i8 axes, so
the correct full report is `[buttons][nudgeX:i8][nudgeY:i8][wheel:i8]`. It also confirms the sibling
`hid.rs` "FLAGGED CORRECTED LAYOUT" comment.

#### Const descriptor bytes (from the SDK) [E]
```
MediaButtons (0x28): 05 0c 09 01 a1 01 15 00 25 06 05 0c 0a 00 00 0a b0 00 0a b1 00
                     0a cd 00 0a b5 00 0a b6 00 0a 9e 02 75 08 95 01 81 00 c0
  Consumer array, LogicalMax=6, Input(Array). Usage list (report byte = index into it):
    0=0x0000(none/release) 1=0x00B0 Play 2=0x00B1 Pause 3=0x00CD Play/Pause
    4=0x00B5 ScanNext 5=0x00B6 ScanPrev  6=0x029E [E present; semantic [I], Apple-specific]
  NOTE: sibling/ncm port declares LogicalMax=5 (6 usages) — the real SDK has a 7th usage (index 6). [NEW]

Telephony (0x39): 05 0b 09 07 a1 01 15 00 25 11 05 0b 09 00 09 20 09 21 09 26 09 2f
                  09 b0 09 b1 09 b2 09 b3 09 b4 09 b5 09 b6 09 b7 09 b8 09 b9 09 ba 09 bb
                  05 07 09 2a 75 08 95 01 81 00 c0
  Telephony-page(0x0B) array, LogicalMax=0x11(17), Input(Array). Usage list:
    0=none 1=0x20 2=0x21 3=0x26 4=0x2F 5..16=0xB0..0xBB 17=Keyboard 0x2A
    [I semantics] 0x20≈Hook Switch(answer/offhook), 0x2F≈Phone Mute, 0xB0-0xBB=phone keypad 0-9/*/#
    (DTMF), 0x2A(kbd)=Backspace/Delete. accept/end-call ride the Hook-Switch + call-control usages.

DPad (0x27): 05 0c 09 01 a1 01 15 00 25 01 75 01 0a 23 02 0a 24 02 95 02 81 02
             95 06 81 01 19 40 29 45 95 06 81 02 95 02 81 01 c0
  Consumer Var bitfields (NOT an array). Report 2 B:
    byte0: bit0=AC Home(0x0223) bit1=AC Back(0x0224) bits2-7=pad
    byte1: bits0-5=Consumer 0x40..0x45 (Menu/Menu Pick/Menu Up/Down/Left/Right) bits6-7=pad

KnobBasic (0x33): 05 01 09 08 a1 01 05 09 09 01 15 00 25 01 75 01 95 01 81 02
                  05 0c 0a 23 02 0a 24 02 95 02 81 02 95 05 81 01
                  05 01 09 38 15 81 25 7f 75 08 95 01 81 06 c0
  Report 2 B: byte0 = [Button1 Select:b0][AC Home:b1][AC Back:b2][5b pad];
              byte1 = Wheel(0x38) i8 relative (−127..127), Input(Data,Var,Rel).

SteeringWheel (0x5c): 05 01 09 08 a1 01 05 09 09 01 15 00 25 01 75 01 95 01 81 02
                      05 0c 0a 32 02 0a 24 02 75 01 95 02 81 02 95 05 81 01
                      05 0c 09 01 a1 01 0a 40 00 0a 41 00 0a 42 00 0a 43 00 0a 44 00 0a 45 00
                      15 00 25 01 75 01 95 06 81 02 95 02 81 03 c0
                      05 01 09 38 15 81 25 7f 75 08 95 01 81 06 c0
  Report 3 B: byte0=[Button1:b0][Consumer 0x0232:b1][AC Back:b2][5b pad];
              byte1=Menu 0x40-0x45 (6 bits); byte2=Wheel i8 rel.

TouchpadButtons (0x25): 05 0c 09 01 a1 01 05 09 09 01 15 00 25 01 75 01 95 01 81 02
                        05 0c 0a 24 02 0a 23 02 95 02 81 02 95 05 81 01 c0
  Report 1 B: bit0=Button1(Select) bit1=AC Back(0x0224) bit2=AC Home(0x0223) bits3-7=pad.
```

### 2.2 [NEW] Where is Home / Back? — they are **Consumer usages inside the knob/dpad/wheel report**, not a device
There is **no dedicated Home or Back HID device** and **no Consumer 0xCF (Voice Command)** anywhere in the
roster. Home = **Consumer AC Home 0x0223**, Back = **Consumer AC Back 0x0224**, present as *bits* in the
DPad, Knob-basic/full, SteeringWheel, and TouchpadButtons reports. The `HIDConfig` toggles
`knobSupportsHomeAndBackButton` / `backButtonSupport` / `notificationButton` select whether those bits are
present in the emitted descriptor variant (minimal knob omits them; basic/full include them). So "press
Home" = set bit1 of the DPad byte0 (or bit1 of the knob byte0), then clear it. [E — extracted descriptor
bytes; docs/carplay/03_SDK_GROUND_TRUTH.md §2 HIDConfig keys]

### 2.3 PRESS SEMANTICS — tap vs hold, per device
The wire model is uniform: **a report describes the current instantaneous state.** iOS reacts to the
transition. Two idioms [E — `HIDMediaButtonsFillReport` shape + sibling `hid.rs` + live `box/carplayd/src/main.rs`]:

- **Single-press / "tap"** (array-index devices: MediaButtons, TelephonyButtons): send the press report
  `[index]` **immediately followed by** the release report `[0]` (index 0 = the descriptor's unassigned
  usage). This is exactly what the box does: the `INPUT_MEDIA_BTN` arm of carplayd's `handle_input_frame`
  sends `hid::media_button_report(index)` then
  `hid::media_button_report(hid::media_button::NONE)`. `HIDMediaButtonsFillReport` implies release because
  the report is an Array whose value 0 = "no usage asserted" — you MUST send a following 0 or the button
  stays logically held. [E — `hid::media_button_report`, carplayd `handle_input_frame`'s `INPUT_MEDIA_BTN`
  arm]
- **Press-and-hold** (Var-bitfield devices: DPad, Knob buttons, SteeringWheel, TouchpadButtons, and touch):
  emit the **down** report (bit set / tip=1) on mouse-down and the **up** report (bit cleared / tip=0) on
  mouse-up. Touch already does this: carplayd `handle_input_frame` (touch arm)
  DOWN/MOVE → tip=1, UP → tip=0, and `hid::touch_report(0, …)` keeps coords but clears the contact bit on
  release. For a Controls window button, a click = down-then-up back to back (a tap); a held button = down
  on press, up on release. [E — `hid::touch_report` / `hid::touch_report_multi`, carplayd
  `handle_input_frame`; no `touch_report_len_and_release` test exists]
- **Knob rotation** is a **relative** i8 delta (`+CW/−CCW`), sent per detent; there is no "release" — send
  the delta then optionally a 0. [E — Wheel `81 06` Input(Rel)]

### 2.4 Siri — `/command`, a HOLD-shaped action; no HID path [E]
**Siri is triggered over AirPlay `/command requestSiri`, NOT via HID.** There is no Consumer 0xCF Voice
Command usage in any descriptor. [E — full roster scanned]

`requestSiri` payload params [E — `sdk_strings.txt:9273-9278`]: `siriAction`, `siriTriggerTimestamp`,
`siriTriggerZone`. Internal fn: `_AirPlayReceiverSessionRequestSiriActionInternal(session,
AirPlaySiriAction, uint32_t*, uint32_t*, uint32_t*, completion, ctx)` — three u32 params. Log format:
`RequestSiri %s %llu ms latency %lu ms sample %lu zone %lx` → the u32s are (trigger timestamp / sample
index / zone). [E]

**`AirPlaySiriAction` enum values** (four adjacent strings right after the fn signature — these ARE the
enum's string forms) [E — `sdk_strings.txt:9279-9282`]:

| value | meaning [E name / I semantic] |
|---|---|
| `prewarm` | pre-warm the recognizer before the user commits (reduce latency) |
| `buttondown` | Siri button pressed **down** — begin hold |
| `buttonup` | Siri button **released** — end hold / commit |
| `voiceactivation` | "Hey Siri" voice trigger (no button) |

**⇒ Siri via the button IS a hold.** A press-and-hold Siri button maps to `requestSiri{siriAction:
buttondown}` on mouse-down and `requestSiri{siriAction: buttonup}` on mouse-up (optionally `prewarm` on
hover/first-touch). `voiceactivation` is the separate always-listening path. Before the 2026-07-30 fix
(§2.4b) the ccpa/ncm implementation sent a single bare `{type:"requestSiri"}` with no `siriAction` and a
comment "a single command, not a press/hold pair" (`events::send_request_siri`). That shape was never
wire-captured and, per the enum, is under-specified: the Controls window sends the buttondown/buttonup
pair with `siriAction`. [E — enum vs current code]

### 2.4b Siri hardware-button — full mechanism [E]
Full end-to-end trace from the CarPlaySDK binary (`_AirPlayReceiverSessionRequestSiriActionInternal`
0x271e44 + wrappers) and the CarPlaySimulator app's own Siri-button handler. This **supersedes §2.4's
open items**: the wire carries `siriAction` as an **integer enum**, not a string (implementation fixed
2026-07-30). All addresses/bytes below are from the two local binaries (read-only).

#### (1) No HID path — Siri is `/command requestSiri` only [E]
Scanned every descriptor builder (`nm -gU` roster: `HID{MediaButtons,Telephony,DPad,Knob*,SteeringWheel,
TouchScreen*,Touchpad*,Proximity}CreateDescriptor`) — **none contains a Consumer 0x0CF "Voice Command",
Telephony voice, or GenericDesktop voice usage**. A search of the SDK's descriptor tables for `0a cf 00` (Consumer Usage 0x00CF,
2-byte) = **0 hits**; the extracted descriptor bytes (§2.1) confirm no voice usage in any emitted report. AC
Search 0x0221 and the `09 cf` byte pairs that appear are incidental const bytes, not in any HID descriptor
builder's blob. **⇒ Siri has no HID trigger. The only path is AirPlay `POST /command {type:"requestSiri"}`.**
[E — descriptor roster + byte scan]

#### (2) Exact wire params — `siriAction` is an INTEGER, timestamp/zone optional [E]
`_AirPlayReceiverSessionRequestSiriActionInternal(session, AirPlaySiriAction action, uint32_t *arg2,
uint32_t *arg3, uint32_t *arg4, completion, ctx)` builds the command dict (disasm 0x271e44‑0x2720b0,
cfstring targets resolved through the chained-fixup low-36-bits):
- outer `{ "type": "requestSiri" }` — key = `kAirPlayKey_Type`, value CFString `"requestSiri"` (@0x3ecfd0). [E]
- params dict built with **`CFDictionarySetInt64`** (NOT SetValue/string):
  - `"siriAction"` (@0x3ecff0) ← `sxtw action` — **always set, as an integer**. [E — `CFDictionarySetInt64` @0x271ecc]
  - `"siriTriggerTimestamp"` (@0x3ed010) ← set **only if `arg2 != NULL`** (`orr x8,x26,x24; cbz` gate @0x271ed0; SetInt64 @0x27207c). u32/latency-derived. **Optional.** [E]
  - `"siriTriggerZone"` (@0x3ed030) ← set **only if `action == 4`** (`cmp w23,#0x4; b.ne` @0x272080; SetInt64 @0x2720a0) — i.e. **voiceactivation-only**. **Optional / irrelevant to the button.** [E]
- `outer["params"] = params`; then `dispatch_sync_f` onto the session queue → sends the `/command`. [E]

Log fmt confirms the three trailing u32s are advisory telemetry: `RequestSiri %s %llu ms latency %lu ms
sample %lu zone %lx` (the `%s` is a **log-only** name; the wire value is the integer). [E]

**`AirPlaySiriAction` numeric enum values [E]** — from the log-name pointer table at file-off 0x3a83a8
(indices 0/1/2) plus the `voiceactivation` special-case (`cmp #0x4; csel eq` @0x272108) and the
VoiceActivation wrappers (`mov w1,#0x4`):

| value | name | how sent |
|---|---|---|
| **0** | `NotApplicable` (n/a) | not a real trigger action |
| **1** | `prewarm` | pre-warm recognizer (optional, on hover/first-touch) |
| **2** | `buttondown` | Siri button pressed **down** |
| **3** | `buttonup` | Siri button **released** |
| **4** | `voiceactivation` | "Hey Siri" (uses `siriTriggerZone`/sample; not the button) |

Index **3 = `buttonup`** per R14G17 `AirPlayCommon.h:1366-1369`. (Corrected 2026-08-01: an off-by-one
reading of the log-name table had given 0 prewarm, 1 buttondown, 2 buttonup and "3 unused"; the
values above are authoritative.) [E]

#### (3) Public wrappers prove timestamp/zone are NULL for the button [E]
- `RequestSiriAction(session, action, completion, ctx)` @0xb6e0 → `Internal(session, action, **NULL, NULL,
  NULL**, completion, ctx)` — the plain button call passes all three u32* as NULL, so it emits
  `{type:"requestSiri", params:{siriAction:<int>}}` and **nothing else**. [E]
- `RequestSiriActionWithLatency(session, action, latencyMs, …)` @0x2721ec → `arg2 = &latencyMs`, arg3/arg4
  NULL ⇒ adds `siriTriggerTimestamp`. [E]
- `RequestSiriVoiceActivationWith{Latency,Sample}` @0x272224/0x272258 → `w1 = action = 4`. [E]

#### (4) AcquireFocus is INDEPENDENT — not a prerequisite [E]
`_AirPlayReceiverSessionAccessoryAcquireFocus` @0x272448 is a **separate command builder**: it makes its own
dict `{type:"accessoryAcquireFocus"}` (CFString @0x3ec810) and `dispatch_sync_f`s it. Nothing in the Siri
path references it, and the simulator's Siri handler (below) never calls it before RequestSiri.
`HasFeatureFocusTransfer` (@0x80a0, reads bool at ctx+0x159) gates focus-transfer, not Siri. **⇒ You do NOT
need AcquireFocus for the Siri button to register.** [E]

#### (5) Mic uplink is NOT required for the button — Classic vs Enhanced Siri [E]
CarPlaySimulator's dispatcher (disasm 0x11940‑0x11cc4) reads `AirPlaySiriAction.rawValue` (Int32) and calls,
on **both** branches, `RequestSiriAction(session, rawValue, NULL, NULL)` (@0x11c5c) or
`RequestSiriActionWithLatency(session, rawValue, 0, NULL, NULL)` (@0x11cc0) — **with NO AuxIn/mic setup and
NO AcquireFocus** on the button path. The mic path is a **separate feature**:
- **Classic Siri** = just `RequestSiriAction` with the enum int. iOS brings up Siri using the **phone's own
  mic**. This is what the hardware button does. [E — "Requesting Classic Siri Action for %d" @0x11bac]
- **Enhanced Siri** = accessory streams car-mic audio to iOS over an **AuxIn** uplink
  (`_AirPlayReceiverSessionAuxInStart` @stub, logs "Starting AuxIn for Enhanced Siri", "Started AuxIn …
  setting zllBuffered to true"), gated on `_AirPlayReceiverSessionHasFeatureEnhancedSiri` (@0x7fbc, bool at
  ctx+0x136) which is negotiated via `/info enhancedSiri`/`enhancedSiriInfo` +
  `setEnhancedSiriParams`(`bufferSizeMs`/`bufferAudioFormat`/`burstPeriodMs`/`voiceModelLanguage`). "Handling
  audio setup, but Enhanced Siri not supported for this config" is the no-feature branch. [E]

  > **Enhanced Siri obligations (expanded 2026-08-02).** "Streams car-mic audio" understates them.
  > `wwdc2019-252.txt:86-134` is the architecture session (WWDC 2023-10150 explicitly redirects to it:
  > *"See 'Advances in CarPlay Systems' for a detailed look"*). Enhanced Siri is a **two-stage detector
  > with the first stage in the car**, and the accessory owns a real DSP pipeline:
  >
  > 1. **Always-on mic + continuous voice processing** (`:97`). Not on-demand capture.
  > 2. **ECNR** — echo canceller + noise reduction to clean the input (`:130`). The echo reference is the
  >    car's own speaker output, *including the CarPlay audio we are playing*.
  > 3. **An audio ring buffer inside the Communication Plug-in holding "a couple of seconds of historical
  >    audio," stored in the car** until a trigger sends it (`:99-100`).
  > 4. **TWO detectors, both mandatory** (`:101-107`): a **keyword detector** (driver says "Siri") and a
  >    **voice activity detector** (driver starts talking). *"Both detectors must be available in the car
  >    as iPhone determines which one is used for a particular scenario."* We do not choose.
  > 5. On trigger the car notifies iOS and ships the buffer; **iOS re-analyses it with its own second-pass
  >    voice-trigger detector and only then activates Siri** (`:108-112`). This is what
  >    `kAFErrorSpeechAbortedFalseVoiceTrigger` is — the phone rejecting our first-pass hit — and why
  >    `siriTriggerTimestamp` exists: the phone needs to know *when* to re-analyse from within the
  >    shipped buffer. (Consistent with §6 below: the plain button call passes NULL for it.)
  >
  > **The same ring buffer serves the button path** (`:113-117`): a press makes iOS *"request audio data
  > from the time when the user pressed the button,"* and *"the buffered audio is sent faster than
  > real-time"* — the uplink twin of `mainBuffered`. That is what makes button-Siri feel instant, and it
  > is an Enhanced-Siri benefit, not a Classic one.
  >
  > **AuxOut is the other half of the pair** (`:124-126`): when Siri launches, *"an additional audio
  > stream dedicated to Siri output, **Aux Out**, will be opened"*; the car mixes it with music, ducks the
  > music, and must handle **three parallel streams** — media, Siri prompts, and route guidance. So
  > **AuxOut 106 = Siri downlink, AuxIn 107 = car-mic uplink**, which is why
  > `docs/carplay/03_SDK_GROUND_TRUTH.md` §7 groups them as `GeneralAudio`.
  >
  > **Cost assessment:** this is a DSP project, not a protocol one — always-on capture, ECNR with a live
  > echo reference, two detectors, a historical ring buffer, and a three-way mixer. Advertising
  > `enhancedSiri` obligates all of it. The Classic button path needs **none** of it (§5 above).

**⇒ Pressing the Siri button WILL bring up Siri with no mic uplink configured** (Classic path) — provided the
`siriAction` value is the correct **integer**. Enhanced Siri (accessory mic) is an add-on, not a
precondition. [E — simulator dispatcher structure; iOS honoring is [I]]

#### (6) Button-press → action mapping (pressed bool) [E]
`VideoStreamView.handleKeyEvent(...)` (@0xd8600) maps the Siri key: `tst w27,#0x1; mov w8,#1; cinc w23,w8,eq`
(@0xd95d4) ⇒ **pressed=true → siriAction = 2 (buttondown)**, **pressed=false → 3 (buttonup)**. The wire
values 2/3 are per `AirPlayCommon.h:1366-1369` and device logs `cp.log:1802-1805`; the raw `cinc` reading
of 1/2 was the source of the 2026-08-01 off-by-one. Logged
`handleKeyEvent siriAction: %d keyCode: %hu pressed: %{bool}d`. So the button is a **press-to-talk HOLD**:
down=2 on key-down, up=3 on key-up. [E]

#### (6b) `/info` capability — enhancedSiri gates the MIC, not the button [E]
`enhancedSiri` / `enhancedSiriInfo` in `/info` (+ `HasFeatureEnhancedSiri` flag) only unlock the **AuxIn
accessory-mic uplink** (§5). The plain `requestSiri` command builder has **no feature gate** in its
disassembly. So the accessory does **not** need to declare a Siri capability for the Classic button to send;
it only needs the encrypted event channel up. (Whether a given iOS build silently ignores requestSiri from an
undeclared accessory is [I] — untested — but the SDK send-path imposes no such requirement.) [E send-path / I iOS-side]

#### VERDICT (as of the original research; RESOLVED 2026-07-30, see the LANDED note below) — is our buttondown/buttonup `requestSiri` correct + complete?
**At the time: NO — one bug (since fixed): `siriAction` must be an INTEGER, not a string.** The original
`events.rs:send_request_siri_action(action:&str)` sent `params:{siriAction:"buttondown"}` (a CFString);
carplayd's Siri command arms (`carplayd/src/main.rs`) wired `CMD_SIRI_DOWN→"buttondown"`, `CMD_SIRI_UP→"buttonup"`. The SDK ground truth
(`CFDictionarySetInt64` + simulator passing `rawValue:Int32`) is that the wire value is an **integer enum**:
- press → `params:{siriAction: 2}` (buttondown)
- release → `params:{siriAction: 3}` (buttonup)
- optional pre-warm on first touch → `1`; `voiceactivation` = `4` is a different, Hey-Siri path
- (Corrected 2026-08-01 from the off-by-one 1 / 2 / prewarm `0`.)

Everything else in our approach is **correct/complete**:
- Envelope `{type:"requestSiri", params:{…}}` ✓ (matches the resolved cfstrings). [E]
- Omitting `siriTriggerTimestamp`/`siriTriggerZone` ✓ — the plain button call passes NULL for both; zone is
  voiceactivation-only. [E]
- Down/up **HOLD** semantics ✓ — matches `cinc` pressed→2/3 (down=2, up=3). [E]
- **No** `accessoryAcquireFocus` needed ✓. [E]
- **No** mic/AuxIn/`enhancedSiri` needed for the button to bring up Siri ✓ (that's Enhanced Siri only). [E]

**Fix: change the value type from string to int — 2 on press / 3 on release, NOT 1/2** (1 is prewarm;
off-by-one corrected 2026-07-31).
**LANDED 2026-07-30:** `events::send_request_siri_action` (`events.rs`) takes `action: i64` and `carplayd/src/main.rs` (Siri command arms)
passes 2 and 3. The bare `{type:"requestSiri"}` shape (`send_request_siri`, `CMD_REQUEST_SIRI`) is
under-specified (no `siriAction`) and validated-negative; keep only the integer down/up pair. The earlier
string value never matched the integer enum iOS expects, the likeliest reason it "dispatches but iOS
doesn't react."

### 2.5 Telephony device [E]
`HIDTelephonyCreateDescriptor` (bytes §2.1): a 1-byte Telephony-page (0x0B) **array** report, LogicalMax 17,
same trivial idiom as MediaButtons. Usages include Hook Switch (0x20, answer/offhook), Phone Mute (0x2F),
and the phone keypad 0xB0-0xBB (DTMF 0-9/*/#). **Accept call** = emit the Hook-Switch/answer index then
release [0]; **end call** = the on-hook/reject index (tap). Note the **cross-plane split** (ios27 inventory
O3): the telephony *keypad/hook* is this AirPlay HID device, but call *state* (who's calling, status) rides
**iAP2 CallStateUpdate 0x4155** (§1.4). A Controls window "answer/hangup" button can drive the HID device;
the "who is calling" label comes from the iAP2 feed. [E]
The macOS Controls window also has "End (iAP2)": iAP2 `0x415C EndCall` on `CH_IAP_TX` (§5.9 senders table).

### 2.6 The reconnect INCIDENT — safe descriptor set today [E]
**INCIDENT 2026-07-06** (`sibling info.rs` module doc): adding a **third** `hidDevices[]` entry
(`knob_descriptor`, UID 3) to the every-session `/info` capability response caused **both** the AirPlay and
the separate iAP2 session to stop reconnecting, unrecoverable even by USB replug. A 6-agent investigation
cleared the descriptor bytes (HID 1.11 valid) and every other file, leaving `hidDevices` growing to a
never-before-seen third entry in the unconditional `/info` as the only remaining cause. Reverted to **two**
devices. The knob code (`knob_descriptor`/`HID_UID_KNOB`/`hid::knob`) is kept but **not advertised**. [E —
`info.rs` module doc]

**⇒ SUPERSEDED 2026-08-16 — the descriptor set today is FIVE uids, two unconditional and three app-gated**
(`info.rs` `build_info`'s `hids` vec): touchscreen **uid 1** and media buttons **uid 2** always;
**uid 3 D-Pad**, **uid 4 Knob** and **uid 5 Telephony** each emitted only when the app-pushed `hidConfig`
arms the matching lever (`carplayd/src/main.rs` config load (levers reset to off first) → `events::set_dpad_advertised` /
`set_knob_advertised` / `set_telephony_advertised`). Host defaults: `dPadSupport` **true**, `knobSupport`
and `telephonyButtonsSupport` **false**. The 2026-07-06 incident no longer gates advertising — a
five-entry `hidDevices[]` has run on hardware. The original two-device conclusion follows.

**⇒ (ORIGINAL, superseded) SAFE descriptor set to advertise today = exactly two devices:** touchscreen **UID 1** + media buttons
**UID 2** (`info.rs`, both bound to `DISPLAY_UUID`). The Controls window can safely drive **touch
(uid 1)** and **media buttons (uid 2)** plus the AirPlay `/command` actions (`requestUI`, `requestSiri`,
`changeMapZoomLevel`, focus, etc.) which need no new `hidDevices[]` entry. Adding knob/telephony/dpad HID
devices is **gated on resolving the incident** (isolate whether it was the third-entry count, a specific
descriptor, or an unrelated race) before re-advertising. [E] Per docs/carplay/04_CAPABILITIES_AND_CONFIG.md this two-device bound is an
evidence-backed *constraint on the app-pushed `hidConfig`* — the app doesn't push a third device
until the incident is resolved — not a box-owned constant.

---

### Q2 SUMMARY TABLE — control → transport → available on our stack today

| Control | Transport | Report / payload | On our stack today? |
|---|---|---|---|
| Touch (tap / drag) | HID `hidSendReport` uid 1 | 5 B `[tip][X u16 LE][Y u16 LE]` abs; tip=1 down / 0 up | **YES** — `hid.rs` + `carplayd/src/main.rs` ingest `:9110` |
| Media buttons (play/pause/next/prev) | HID `hidSendReport` uid 2 | 1 B Consumer array index; tap = `[i]` then `[0]` | **YES** — `carplayd/src/main.rs` (`INPUT_MEDIA_BTN` arm, `send_hid_report(2, …)`) |
| Home / Back | HID uid 3 D-Pad, byte0 bit0 AC Home / bit1 AC Back | 2 B Var bitfield, press then all-zero release | **WIRED** — host `ControlsWindow.swift` `nav(_:_:)` (Home: `AppDelegate.swift` `bridge.nav(OCBM.navHome, Wire.home)`, in the `.mediaHome` case; not `ControlsWindow.swift`) → `carplayd/src/main.rs` (`INPUT_NAV` arm, `send_hid_report(3, …)`); D-Pad advertised by default. `requestUI` is NOT Home and is no longer sent by the host |
| Siri | AirPlay `/command requestSiri` | `{siriAction:<int>}` — **2** on press, **3** on release (HOLD); timestamp/zone omitted | **WIRED** — `ControlsWindow.swift` (Siri down/up) → `carplayd/src/main.rs` (`CMD_SIRI_DOWN`/`CMD_SIRI_UP` arms) → `events::send_request_siri_action`. Bare `{type:requestSiri}` retained deprecated, A/B only |
| Map zoom | AirPlay `/command changeMapZoomLevel` | `{uuid:<ALT_DISPLAY_UUID>, zoomDirection: 0 in / 1 out}` | **WIRED (cluster only)** — `VideoChromeOverlay.swift` (zoom buttons) → `carplayd/src/main.rs` (`CMD_NAV_ZOOM_IN`/`_OUT` arms) → `events::send_change_map_zoom`; dropped unless the alt screen is advertised (`CMD_NAV_ZOOM_IN`/`_OUT` are also in the `if !levers::altscreen()` guard arm of `carplayd/src/main.rs`; alt-display appearance is gated separately by `levers::altscreen()`) |
| Knob (rotate / select / nudge) | HID **uid 4** | 4 B `[flags][nudge_x i8][nudge_y i8][rotation i8]`, press then all-zero release | **WIRED, arming-gated** — `ControlsWindow.swift` `sendKnob` → `carplayd/src/main.rs` (`INPUT_KNOB` arm, `send_hid_report(4, …)`); needs app-pushed `hidConfig.knobSupport` (default off) |
| D-Pad | HID **uid 3** (Apple's `HIDDPadCreateDescriptor`) | 2 B Var bitfield (Home/Back/Select/Up/Down/Left/Right) | **WIRED** — `ControlsWindow.swift` `nav(_:_:)` → `carplayd/src/main.rs` (`INPUT_NAV` arm); advertised by default (`dPadSupport` defaults true) |
| Steering wheel / touchpad | HID (2-3 B Var bitfields) | — | **ABSENT** — no descriptor entry, no OCBM opcode; `steeringWheelSupport` is **parse-only in our code** — nothing consumes it (`vehicle_config.rs`, under the "Nothing consumes these yet, deliberately" block). Apple's `HIDConfig.displayFeatures` sets display features bit 0x20 from it; ours does not: the word we emit is the constant `if levers::dpad() { 0x1A } else { 0x0A }` in `info.rs`, so `dPadSupport` is its only input. |
| Telephony (answer/end/flash/mute/DTMF) | HID **uid 5** + iAP2 `0x4155` for state | 1 B Telephony array index, then `[0]` | **WIRED, arming-gated** — `ControlsWindow.swift` `sendTelephony` → `carplayd/src/main.rs` (`INPUT_TELEPHONY` arm, `send_hid_report(5, …)`); needs pushed `telephonyButtonsSupport` (default off). **Call state IS declared + subscribed** at the default *proven* tier (`features.rs` `call_state`, `iap2d/src/main.rs` post-Identified subscribe block) |
| Appearance / limitedUI outbound | AirPlay `/command` | `uiAppearanceUpdate` / `mapAppearanceUpdate` / `setNightMode` / `setLimitedUI` | **WIRED** — `ControlsWindow.swift` `sendAppearance` and the limitedUI toggle, `OCBM/OCBMClient.swift` (night) → `carplayd/src/main.rs` (appearance/night/limitedUI command arms) → `events::send_ui_appearance_update` / `send_map_appearance_update` / `send_set_night_mode` / `send_set_limited_ui`; alt-display appearance is alt-screen gated (`levers::altscreen()` in `carplayd/src/main.rs`) |
| Focus / haptic outbound | AirPlay `/command` | `changeModes` / `performHapticFeedback` | **NO host-driven** — take-screen `changeModes` fires automatically at RECORD (`events::send_take_screen`, called from `session.rs` at RECORD); no outbound haptic exists (inbound decode label only) |

---

### Implementation notes for the Metadata & Controls windows

**Metadata window (Q1).** Two data sources, wire them separately:
1. **AirPlay `/command` inbound (available NOW):** `session.rs` already forwards every inbound command
   plist to the host over `:9004` as `[u32 BE len][0x01 META_CMD][plist]`. The window can decode `type` +
   params for modesChanged / duckAudio / setNightMode / appearance / limitedUI / focus and show a "session
   state" panel with **zero new box work**. Start here.
2. **iAP2 feeds (NowPlaying / RouteGuidance / CallState / artwork): LANDED.**
   Every item of the original port plan exists: the `MessagesReceivedFromDevice` declaration
   (`4e0a 4e0b 4155 5001 5201 5202`), the `RouteGuidanceDisplayComponent` id-30 identify component, the
   `Start*Updates` subscribes (0x5000/0x4154/0x5200), the TLV param decoder, delta-merge per feed, and the
   session-2 File-Transfer handler for artwork.
   The declaration and the subscribe list are GENERATED from `crates/vendor/iap2-core/src/features.rs`
   (docs/carplay/05_METADATA_AND_CONTROLS.md) — never hand-edit one of the two. `iap2d` fires the tier's `Start*Updates` once
   `State::Identified` is reached, decodes the Device→Accessory updates in
   `iap2_core::metadata::dispatch`, reassembles artwork with `metadata::Artwork` off the session-2 File
   Transfer, and emits newline-JSON over the existing `:9004` seam (`metadata.rs` `SEAM_ADDR`) — no new
   TCP seam was added on the fragile management link. `declare_wired` is still `false` and is
   irrelevant here: it only adds the wired-CarPlay ids `0x4301`/`0x4300`.
   Per docs/carplay/04_CAPABILITIES_AND_CONFIG.md, WHICH tier is declared/subscribed is app-pushed config (`metadata: {tier, skip}`); the
   box implements the declare/subscribe mechanics.
3. **Do not** put VDC/NMEA nav in this window: VDC characteristics are not Metadata-window content
   (§1.6; "Navigation metadata" (ii)); NMEA is the separate iAP2 location plane.

**Controls window (Q2).** 
- **Shipping today:** touch (uid 1), media buttons (uid 2) and the D-Pad (uid 3,
  advertised by default) unconditionally; knob (uid 4) and telephony (uid 5) once the app pushes
  `hidConfig.knobSupport` / `telephonyButtonsSupport` and the session reconnects. Plus the `/command`
  surfaces needing no HID entry: `requestSiri`, `changeMapZoomLevel`, `setNightMode`,
  `uiAppearanceUpdate`/`mapAppearanceUpdate`, `setLimitedUI`, `showUI`/`stopUI`. **Home is NOT `requestUI`**
  — it is the uid-3 D-Pad AC-Home bit; the host stopped sending `requestUI` on 2026-07-12.
- **Press semantics:** array-index buttons (media/telephony) = send `[index]` then `[0]` for a tap.
  Var-bitfield buttons (dpad/knob/wheel/touch) = down report on mouse-down, up report on mouse-up (hold if
  held). Knob rotation = relative i8 per detent.
- **Siri — LANDED 2026-07-30.** (§2.4b supersedes the §2.4-era STRING form
  `siriAction:"buttondown"`/`"buttonup"` plus timestamp and zone.) The box sends
  `{type:"requestSiri", params:{siriAction: 2}}` on press and `{siriAction: 3}` on release.
  `siriAction` is the **integer** `AirPlaySiriAction` enum, never a string: R14G17
  `AirPlayCommon.h:1126` types the key `[Number:AirPlaySiriAction]`, `:1366-1369` gives the values, and
  Apple's own accessory-side sender uses `CFDictionarySetInt64` (`AirPlayReceiverSession.c:5212`).
  (`AirPlaySiriActionFromString()` exists in the header but has **zero call sites** anywhere in the drop —
  it is a logging helper, not a wire parser, so the string form was never accepted on any iOS.)
  `siriTriggerTimestamp`/`siriTriggerZone` are deliberately **omitted** — the plain-button path passes NULL
  for both and the zone is written only when `siriAction == 4`. Live path: `events::send_request_siri_action`,
  `carplayd/src/main.rs` (Siri command arms), host `ControlsWindow.swift` (Siri down/up).
  **Still not device-proven as a trigger:** the 2026-08-10 hardware confirmation covers Siri *audio* (mic
  uplink), not that our `/command` initiated the session.
- **Third `hidDevices[]` entry: restriction RETIRED 2026-08-16.** uid 3/4/5 all ship under app-pushed
  `hidConfig`; the 2026-07-06 reconnect incident (both sessions broken unrecoverably, §2.6) no longer
  gates them. Report layouts and byte-exact descriptor bytes for all of them are in §2.1.

### 2.7 Simulator D-Pad send-path trace [E]

Full end-to-end trace from Apple's `CarPlaySimulator` (SIM) + `CarPlaySDK` (SDK) arm64e binaries.
Every claim cites a symbol/address. **Diagnosis — SUPERSEDED 2026-07-30, see the `disp_features` comment in `info.rs` `build_info`.** The
`DisplayFeatures` labels below are permuted. The real map is `0x02 Knobs · 0x04 LowFidelityTouch ·
0x08 HighFidelityTouch · 0x10 Touchpad · 0x20 DirectionButtons` — so **`0x10` is Touchpad, not Direction
Buttons**, and `dPadSupport` contributes **nothing** to this word (`0x10` is ORed from `touchpadSupport`,
`0x20` from `steeringWheelSupport`). §2.7.4 misread `[HIDConfig+0x24]` as the D-pad bool; +0x24 is
`touchpadSupport`. The uid-3 entry was always correct; there was no missing bitmask gate.

#### 2.7.1 Action → fill → transmit chain (SIM)
- `HIDDPadView` button press builds a `DPadInputData` struct (8 bools: up,down,left,right,select,home,
  menu,back — init `DPadInputData.init(upPressed:downPressed:leftPressed:rightPressed:selectPressed:
  homePressed:menuPressed:backPressed:)`) and calls `HIDController.handleDPadInput(_:forVideoStreamID:)`
  (SIM `_$s16CarPlaySimulator13HIDControllerC15handleDPadInput...` @0xafdb8).
- `handleDPadInput` (@0xafdb8):
  - Looks up the videoStreamID in a per-stream dict → bucket has `uid@+0x38` (the dPadID) and a
    `dPadSupported flag@+0x3c` (0xafee8-0xafeec). Sends only when supported + session running
    (`AirBaseController.sessionRunning`, 0xaff04).
  - Allocates a 2-byte buffer (0xaff18) and extracts the 8 bools from the packed struct (bits 0/8/16/24/
    32/40/48/56, 0xaff34-0xaff8c) into args, then calls `_HIDDPadFillReport` (0xaff98).
  - **Transmit (0xaffc4): `AirPlayReceiverSessionSendHIDReport(session=[x23+0x28], uid=x26(=dPadID from
    +0x38), buf=filled 2 bytes, len=2)`.** This is answer #3 = **path (a)**. It is the SAME API we already
    use for touch/media; the session pointer is the same session; the only per-device difference is `uid`
    (each device sends under its own uid, exactly like our uid 1/2/3). No iAP2, no `_sendReport`, no
    `enqueueHIDReport`, no separate HID transport, no separate event channel (answer #5: same channel).
  - Everything after 0xaffc8 is os_log only.

#### 2.7.2 `_HIDDPadFillReport` and exact report bytes (SDK @0x3864) — answer #6
Arg order from `handleDPadInput`: `(x0=buf, w1=up, w2=down, w3=left, w4=right, w5=select, w6=home,
w7=menu, stack0=back)`. Fill logic (SDK 0x3864-0x388c):
- `byte0 = home | (back<<1)`   → bit0=Home(AC 0x0223), bit1=Back(AC 0x0224), bits2-7 = const 0.
- `byte1 = menu | (select<<1) | (up<<2) | (down<<3) | (left<<4) | (right<<5)` → bit0=Menu(0x40),
  bit1=Select/MenuPick(0x41), bit2=Up(0x42), bit3=Down(0x43), bit4=Left(0x44), bit5=Right(0x45), bits6-7=0.

**"Down" press = `[0x00, 0x08]`.** This matches `HIDDPadCreateDescriptor` (SDK @0x26aa2c, 0x27=39 bytes,
memcpy'd from template `__const` @0x2dd6ec) verbatim:
```
05 0c 09 01 a1 01 15 00 25 01 75 01 0a 23 02 0a 24 02 95 02 81 02 95 06 81 01 19 40 29 45 95 06 81 02 95 02 81 01 c0
```
(Consumer page; Home+Back = 2 bits in byte0 + 6 pad; UsageMin 0x40 / UsageMax 0x45 = 6 bits in byte1 + 2
pad. No Report ID.) So our descriptor + 2-byte report packing is correct IF byte-identical to the above.

#### 2.7.3 Device binding — how the hidDevices entry is built — answer #4
`HIDController.airPlayHID.getter` (@0xa6530) builds the whole `hidDevices[]` array in ONE pass, calling
`addTouchScreenDevice`(@0xa6530 body), `addMediaButtonsDevice`, `addDPadDevice`(@0xb5104), etc. sequentially.
Every one of the 7 adders ends in `AirPlayInfoArrayAddHIDDevice` (SDK @0x272dac). That SDK function builds
this dict (keys resolved from `__cfstring`):
`{ uuid: hex(uid,"%X"), name: <cstr>, displayUUID: <CFString>, hidProductID: arg4, hidVendorID: arg3,
hidCountryCode: arg5, hidDescriptor: CFData(ptr,len) }`.

**The D-pad dict is built byte-for-byte the same way as touch and media** (compared 0xb579c vs touch
0xa9f10 vs media 0xb482c):
- `hidVendorID=0, hidProductID=0, hidCountryCode=0` for ALL three (`mov w3/w4/w5,#0` at each call site).
- `displayUUID` for ALL three = the literal string **`"VideoStream.Main"` / `"VideoStream.Alt1"` /
  `"VideoStream.Alt2"`** (0xb5728-0xb575c for D-pad; identical selection at 0xa9ea0 touch, 0xb47b8 media).
  It is NOT a raw UUID — it is the video-stream identifier string, and it is the same value the SIM uses as
  the display's `uuid` (see 2.7.4), so displayUUID↔display uuid must match. Our port already matches these
  (we use our display's UUID for both display.uuid and hidDevices.displayUUID), which is why touch/media work.
- Only `name` ("D-Pad" vs "Touch Screen" vs "Media Buttons"), `uid`, and `hidDescriptor` differ.

**Conclusion for #4: there is nothing special in the D-pad hidDevices entry.** No `primaryInputDevice`,
`features`, `hidLanguages`, or `buttonInfo` field lives on the HID-device dict at all — those keys live on
the DISPLAY dict / server-info (2.7.4). Our uid-3 entry is structurally correct.

#### 2.7.4 DISPLAY `features` bits — what they actually mean

Bit `0x10` is **Touchpad**; **Direction Buttons is `0x20`**, and `dPadSupport` contributes nothing to
`displays[].features` — there is no "D-pad routing gate" in this field. (An earlier disassembly-based
derivation here concluded the opposite and drove a fix for a failing uid-3 D-pad; it was refuted, and
the derivation is dropped rather than kept as provenance — ../ops/06_CORRECTIONS_LEDGER.md `R-20M-2`
has the reasoning.) The value we emit, `0x1A` = Knobs | HighFidelityTouch | Touchpad, is unchanged and
hardware-validated.

#### 2.7.5 Timing (answer #5)
No press+release/hold/repeat trickery: `handleDPadInput` sends exactly ONE 2-byte report per input event
(down report on mouse-down, up report `[0,0]` on mouse-up, per §2.6). Same event channel/session/uid model
as touch. No auto-repeat in the transmit path. Timing is not the cause.

#### 2.7.6 FIX for our failing uid-3 D-pad

> **REFUTED 2026-08-16 — do not apply.** The premise (0x10 = "Direction Buttons", a D-pad routing gate) is wrong: 0x10 is Touchpad, 0x20 is DirectionButtons, and `dPadSupport` contributes nothing to `displays[].features`. See §2.7.4 and the `disp_features` comment in `info.rs` `build_info`. The text below is kept as history only.
1. In `receiver_core .../info.rs build_info` DISPLAY dict (line ~232) our display `features` is currently
   `0x0A` (HighFidelityTouch 0x02 | 0x08) and **lacks the D-pad bit**. Change it to **`0x1A`** (`0x0A |
   0x10`), i.e. OR in `0x10` = "Direction Buttons". This is the missing routing gate (the display
   `features` word derives from the app-authored HID/display config, pushed at init per docs/carplay/04_CAPABILITIES_AND_CONFIG.md —
   not a box constant). `primaryInputDevice`
   can stay `0` (matches SIM behaviour — it is not the D-pad binding).
2. Keep `hidDevices[uid=3].displayUUID` == that same display's `uuid` (already done).
3. Verify our 39 descriptor bytes are byte-identical to 2.7.2 and that our "Down" report is `[0x00,0x08]`
   (byte1 bit3), sent on mouse-down with `[0x00,0x00]` on release. Send API stays
   `AirPlayReceiverSessionSendHIDReport(uid=3, …)` — that was never the problem.

### Caveats
- The display `features` bit map is [E] from the SIM airPlayValues table @0x3ec78c. `0x10` is
  **Touchpad** (`AirPlayCommon.h:213`) and `0x20` is DirectionButtons; `dPadSupport` contributes nothing
  to Apple's word, so there is no "D-pad routing gate" (§2.7.4; the earlier "0x10 = D-pad" reading was
  refuted 2026-08-16).
- iAP2 param-ID maps in §1.2-1.4 are **wire-verified** on a stock CCPA capture, but a few enum *values*
  (PlaybackStatus, ManeuverType, CallState Status/Direction) are [I] pending per-value capture.
- The MediaButtons 7th usage (index 6 = Consumer 0x029E) is **[E] present** in the real SDK descriptor but
  its semantic is **[I]** (Apple-specific; our port omits it). `AirPlaySiriAction` is **[E]** (R14G17 `AirPlayCommon.h:1366-1369`
  — 0 n/a · 1 prewarm · 2 buttondown · 3 buttonup; 4 voiceactivation is from `CarPlaySDK.framework`, not
  the 2017 header) and we emit it as an integer (`events::send_request_siri_action`); `AirPlayZoomDirection` is likewise
  emitted as an integer (`events::send_change_map_zoom`). `AirPlayAppearanceMode/Setting` numeric values **do** remain
  [I]. Telephony usage semantics (§2.5) are [I] label-mapped from the HID Telephony page.
- Descriptor bytes in §2.1 are [E] extracted from `CarPlaySDK` `__TEXT __const`; touchscreen bytes are
  runtime-built (X/Y max injected) so only their 5-/12-byte report *layout* is [E], per docs/carplay/03_SDK_GROUND_TRUTH.md §8.

---

## GM real-world reference

<!-- absorbed: ../carplay/05_METADATA_AND_CONTROLS.md -->

**Status: REFERENCE.** Answers the standing question from docs/wireless/00_WIRELESS_CARPLAY.md: is ocbm's wireless metadata
gap (NowPlaying/RouteGuidance/CallState never arriving, even after fixing the plist-casing bug and the
missing `iAPChannel` SETUP gate) caused by needing **additional advertisement**, or **something else**?
Source: GM's shipping CINEMO-based CarPlay implementation (CT5 AAOS14, unobfuscated Java + native libs;
Silverado AAOS12, existing corpus). Reference material only, not ocbm code.

**Short answer: not advertisement.** GM's implementation needs no wireless-specific advertised
capability or feature bit. GM's own design uses a separate iAP2-over-socket link, distinct from the
AirPlay/RTSP video-audio session (§2). A **follow-up pass against Apple's iOS27 extraction (§4,
resolved 2026-07-23, corrected on a second pass) found Apple's mechanism does NOT work that way**: no
second socket exists in Apple's stack. `iAPSendMessage`'s payload flows, with no added framing, into a
cross-framework call (`APAccTransportClientEndpointForwardData` → `CoreAccessoriesLibrary`'s
`acc_transportClient_processIncomingData`) on the same already-connected AirPlay endpoint, closer to ocbm's approach than
to GM's separate-socket design. The gap was therefore narrower than a missing transport: the wire
format/gating inside that one undecompiled function (§4–5). Later work superseded this framing: see the
callout at the end of §2 and §4.

---

### 1. What GM does NOT do (ruling things out)

- **No Bonjour/TXT-record capability bit unlocks metadata.** GM's app layer never builds a Bonjour
  service type or TXT record itself — that's entirely inside the closed native Cinemo SDK
  (`CarPlay/Bonjour/ZeroconfType` config key, no app-visible value). No `_airplay._tcp`/TXT-record
  strings exist in any extracted native library. GM's real wireless bring-up uses the **iAP2 BT/USB-
  bootstrapped WiFi handoff** (`CinemoIAPCarPlayStartSessionWirelessAttributes` /
  `CinemoIAPAccessoryWifiConfigInfo` — SSID/passphrase/channel/security/IP list exchanged over an
  already-connected transport), matching Apple's own **legacy** pre-iOS14 Bonjour flow (WWDC 2016/2017,
  already documented in docs/carplay/02_SESSION_LIFECYCLE.md) — not a novel GM-specific advertisement mechanism.
- **No wireless-specific SETUP feature bit exists.** `WIFIAccessory.initSupportFeatures()` adds
  `CommunicationManager`/`RouteGuidance`/`LocationInfo`/`VehicleStatus`/`EAPChannel`
  **unconditionally** — no `isCarPlayEnabled()`/wireless-capability check at all (contrast
  `USBAccessory`, which DOES gate on `isCarPlayEnabled()`/`isWirelessCarPlayEnabled()`, because USB
  can carry non-CarPlay iAP2 too). `IdentityConfig.java`'s message-id table (`mSendMsgs`/`mRecvMsgs`)
  is the same static array for every transport type — **no wireless-only message-id set exists to
  advertise or negotiate.**
- **The only "wireless" gate found anywhere** is `Cinemo SKU feature CARPLAY_WIRELESS` in
  `libNmeIAP.so` — a closed-SDK **license/SKU flag**, checked internally when Cinemo builds the iAP2
  Identify message per transport component. Not app-settable, not exposed via `/info` or any
  SETUP-response field, and not applicable to an independent Rust implementation — this is Cinemo's
  own build-time licensing, not a protocol mechanism ocbm is missing.
- **The metadata subscription code is fully transport-agnostic.** `RouteGuidance.onStart()`,
  `CommunicationManager.startUpdating()`, and `MediaManager.startMediaAccess()` each call their
  `Start*Updates()` iAP2 messages byte-for-byte identically regardless of whether the underlying
  `Accessory` is `USBAccessory` or `WIFIAccessory`. The only difference found anywhere is a longer
  cumulative-ACK timeout for WiFi (300 vs 60, expected for a lossier transport) — nothing
  metadata-specific.

**Conclusion:** GM's implementation has no extra feature to advertise or declare. The gap is
architectural, not a missing flag.

---

### 2. What GM DOES do — a real, separate iAP2 socket, not an AirPlay tunnel

GM's wireless CarPlay does **not** carry iAP2 messages tunneled inside AirPlay/RTSP commands (which
is what ocbm's then-current `iAPSendMessage`-based experiment did). Instead:

1. Cinemo's config registers a **dedicated WiFi iAP2 transport**:
   `OPTION_IAP_TRANSPORT_LIBRARIES = ...,NmeTransport:CreateNmeIAPWifiTransport,...` alongside the USB
   one (`GMCinemoManager.java`).
2. That transport is backed by **`NmeWifiTransportClient`/`NmeWifiTransportServer`** in
   `libNmeBaseClasses.so`/`libNmeTransport.so` — confirmed **real BSD sockets**
   (`NmeSocket::Connect/Bind/Listen/Accept`, `nme_connect`/`nme_send`/`nme_recv`, `SetTCPNoDelay`), not
   a message wrapped inside another protocol's command channel.
3. The socket's endpoint is an `iap://wifi://...`-scheme URL, obtained via
   `CarPlayManager.getIAPWifiUrl()` → native `ICinemoCarPlay.GetIAPOverWiFiURL()` — **but only once an
   AirPlay/CarPlay session is already running** (native guard string: `"GetIAPWifiUrl: No session
   running"`). The endpoint is not independently discovered by the Android app — it's handed over by
   the closed native AirPlay-receiver code once the AirPlay session exists.
4. Once that socket is open and identifies with `WirelessCarPlayTransportComponent`/`SUPPORTS_CARPLAY`
   (the same iAP2 Identify concept wired uses), GM's transport-agnostic subscription code (§1) just
   works — metadata flows because a **real iAP2 protocol session** exists on that link, with its own
   Identify/message-id declaration, not because of anything advertised over AirPlay.

**Inference at the time: this was the structural piece ocbm lacked.** The then-current wireless-metadata
experiment (docs/wireless/00_WIRELESS_CARPLAY.md) tunnelled bare `msg_payload` bytes through AirPlay's `iAPSendMessage`
command without standing up a real iAP2 link (identify, message-id declaration, SYN/ACK-equivalent) on
the wireless side. GM's evidence suggested that is insufficient: iOS's NowPlaying/RouteGuidance producers
may never route data to a channel that has not completed a genuine iAP2 Identify on its own transport
component, regardless of what the AirPlay SETUP `enabledFeatures`/`iAPChannelInfo` declare.


> **⚠️ The "no second socket" conclusion above is refuted.** Apple's type-130 SETUP request carries
> `wantsDedicatedSocket = true` and its response returns a `dataPort` we bind, so a dedicated socket
> **does** exist, negotiated inside the AirPlay session rather than as a separate GM-style iAP2 link.
> Only that distinction survives. The "mandatory / `-6714`" strength of the claim is UNPROVEN; read the
> sourcing caveat before repeating it.
> [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-32-4`, `R-32-5`.

---

### 3. What's still open (not resolved by GM research alone)

- **Exactly how iOS and the accessory agree on the secondary socket's IP:port is not determined.**
  GM's Android app receives the endpoint pre-computed from closed native Cinemo/AirPlay code — the
  Java/native-string evidence available doesn't show which AirPlay/RTSP exchange field carries it
  (e.g. a SETUP response key, a follow-up RTSP request, or something else). The next research step
  points at Apple's side (already-extracted iOS27 material — accessoryd/AirPlaySender strings,
  `CARPLAY_FEATURE_REFERENCE.md`, docs/carplay/02_SESSION_LIFECYCLE.md's Apple findings) rather than GM's, since GM's app
  consumes whatever the closed SDK decided.
- **CORRECTED (2026-07-23, direct firmware extraction; full writeup in "GM Silverado R14 vs CT5 R17"
  below):** this section first reported, from the `gminfo_resources` documentation summary alone, that
  Silverado's r14 build "appears to lack this WiFi iAP2 transport entirely." Silverado's native
  libraries, extracted from its firmware (the prior corpus listed filenames only, not symbol contents),
  show **r14 has the same WiFi iAP2 socket transport as CT5's r17**: `CreateNmeIAPWifiTransport` in
  `libNmeTransport.so`, `NmeWifiTransportClient`/`Server` in `libNmeBaseClasses.so`, `GetIAPUrlWifi()` +
  `iap://wifi://` + a live log string `"This is a CarPlay session over wireless, %s"` in
  `libNmeCarPlay.so`. These sit in generically named libraries, not a dedicated file, so a filename-only
  survey could not find them. **No r14→r17 architecture difference exists here.**

---

### 4. What the iOS-27 disassembly pass established — and what it got wrong

Four sections of "Resolved (2026-07-23)" analysis stood here. They were premised on `iAPSendMessage`
inside `POST /command` being the inbound carrier, which the 2026-07-25 hardware work refuted (the
inbound path is the RCS DataStream, SETUP stream type 130 — see §Carrier in this file). The dead
reasoning is dropped; this is everything from it that survives, plus why the rest died.

**Stands:**

- **Apple uses no second iAP2-over-WiFi socket.** No `socket`/`connect`/`bind` call exists anywhere on
  the path that carries this traffic — architecturally closer to ocbm's approach than to GM's.
- **`carEndpoint_createiAPChannelIfNeeded` / `carEndpoint_sendCommandOverRCSChannel` ARE the
  mechanism** (RCS DataStream, stream type 130), confirmed on hardware from both ends 2026-07-25. A
  second decompilation pass had called them "dead code at the call-site level"; that retraction was
  itself wrong. `iAPSendMessage` is real, but as the **outbound** carrier only.
- **The forwarding chain is pure, unmodified pass-through.**
  `acc_transportClient_processIncomingData` resolves and forwards, nothing more; the real function
  lives in `CoreAccessories.framework`, not in a separate "CoreAccessoriesLibrary" (that name is a
  local dlopen-caching wrapper symbol inside `AirPlaySender`).
- **`accessoryd`'s endpoint-UUID contract:** `_acc_manager2_copyConnectionUUIDFromEndpointUUID` splits
  on `"_"` and takes the first token, so an endpoint UUID must be `<connectionUUID>_<suffix>`;
  ownership is then checked against `clientInfo.connectionUUIDs`. Pure string parsing, not a session
  or Identify lookup.
- **Client-side registration is NOT transport-conditional.** `acc_transportClient_createConnection(type=5,…)`
  and `acc_transportClient_createEndpoint(…, transportType=4, …)` are hard-coded literals — no
  `transportType`/`isWireless`/`P2PWiFi`/`wiredLink` branch exists on that path.

**Died with the carrier premise:**

- *"The bug must be inside `accessoryd`."* It does not follow: the real inbound channel (stream-130
  SETUP) was never answered at all.
- *The silent-drop-on-missing-registration bug candidate.* Dead on capture — a registered
  `<connectionUUID>_<endpointUUID>` pair with our SYN reaching `iAP2PacketParseBuffer`.

The decompilation artifacts these sections cited were per-session scratchpad space and are gone; the
observations above are the record.
### Artifacts

> **⚠️ THE DUMPS BELOW ARE GONE (verified 2026-08-16)** — per-session scratchpad space, not preserved.
> **They are the entire primary evidence base for §5-§7**, which cannot now be re-read: treat those
> sections as a secondary record and re-derive before relying on a detail. Note `accessoryd` itself is
> NOT in the split cache. [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-32-8`.

Decompiled evidence was saved as these per-session scratch files (path deliberately not recorded):
`processIncomingData_remote`, `copyConnUUID2`, `manager2_processIncomingDataForConnectionEndpoint`, `manager2_block_invoke`, `outlined_18_33`, `getConnectionStruct`, `connection2_processIncomingDataForEndpoint_internal`, `endpoint2_processIncomingData`, `isTransportRestricted`

---

## GM Silverado R14 vs CT5 R17

<!-- absorbed: ../carplay/05_METADATA_AND_CONTROLS.md -->

**Status: REFERENCE.** Question: CT5 (AAOS14, CINEMO r17) uses a dedicated WiFi iAP2 socket transport
(`NmeIAPWifiTransport`) for wireless metadata (GM real-world reference, above). How does Silverado
(AAOS12, CINEMO r14), which the `gminfo_resources` documentation corpus implied lacked such a transport,
support wireless metadata? **Answer: there is no architecture difference. Silverado's r14 has the same
WiFi iAP2 socket transport as CT5's r17.** The apparent difference came from a filename-only
documentation survey, not from a change in GM/CINEMO's design.

**Corrects §3 of the GM real-world reference above** (docs/carplay/05_METADATA_AND_CONTROLS.md), which, from the corpus alone, said
Silverado "appears to lack this WiFi iAP2 transport entirely". That claim is retracted.

---

### What was done

This pass extracted Silverado's firmware directly (the original Silverado research used only the
`gminfo_resources` documentation corpus and opened no native binary): the maintainer's GM firmware research archive (outside the repo), `2024_Silverado_ICE/firmware/update_packages/Y181/`.
The delivery manifest identified `86331654` as the real Android system partition (a zip containing a
plain ext2 image, already separately pre-extracted at `.../Y181/extractions/86331654`, 3.2GB) —
confirmed via `debugfs -R "ls -l /"` to be the true `/system` (full `apex`/`app`/`priv-app`/`lib64`
content; `/vendor`/`/product` inside this same image are empty stubs, real content lives in separate
partition images not needed for this question). Extracted all 26 `libNme*.so` from `/system/lib64` and
`GMConnections.apk` from `/system/priv-app/GMConnectionsSrc`, read-only via `debugfs -R rdump`.

### Findings

**r14 build confirmed directly**: `strings libNme*.so | grep NmeCarPlay/r` returns only
`.../NmeCarPlay/r14/src/*.cpp` — matches the existing corpus.

**No multi-revision JNI surface**: unlike CT5's `CARPLAY_R{11-18}_COUNT_get` getters, Silverado's r14
`libNmeSDK.so` has zero `CARPLAY_R*` symbols anywhere — r14 is a single fixed protocol generation with
no revision-negotiation API, consistent with it predating whatever multi-revision requirement r17 was
built to handle.

**The WiFi iAP2 transport is fully present — just distributed across generically-named libraries
instead of one dedicated file:**

| Library | What it has |
|---|---|
| `libNmeTransport.so` | `CreateNmeIAPWifiTransport` (source: `NmeTransport/src/platform_code/common/NmeIAPWifi/NmeIAPWifi.cpp`) |
| `libNmeBaseClasses.so` | The actual C++ socket classes: `NmeWifiTransportServer::Create/on_iap_message/ThreadProc/handle_accept/handle_data`, `NmeWifiTransportClient::Create/send/recv/handle_connect` (source: `NmeBaseClasses/src/wifi/*.cpp`) |
| `libNmeCarPlay.so` | `GetIAPUrlWifi()`, the `iap://wifi://` URL scheme (exact analogue of CT5's approach), and a **live runtime log line**: `"This is a CarPlay session over wireless, %s"` + feature-flag GUID `#F_PROJECTION_CARPLAYWIRELESS` |
| `libNmeIAP.so` | The iAP2 protocol-layer WiFi info-sharing: `RequestAccessoryWiFiConfigurationInformation`/`AccessoryWiFiConfigurationInformation` (SSID/passphrase/channel/security handoff), gated by a Cinemo SKU feature bit `CARPLAY_WIRELESS` (`Identify_Transports: Cinemo SKU feature CARPLAY_WIRELESS is missing for WiFi transport component`) |
| `libNmeSDK.so` | Full JNI bridge: `CinemoIAPWiFiInfo`, `CinemoIAPAccessoryWifiConfigInfo`, `ICinemoCarPlay_GetIAPUrlWifi`, etc. |

`libNmeAndroidTransport.so` (Android Auto's transport, separate) has **zero** wifi strings —
confirming the capability found is CarPlay-specific, not an Android Auto artifact bleeding into the
search.

**Why the documentation corpus missed this:** its library inventory correctly listed which `.so`
*files* exist, but the WiFi-transport code has no dedicated file (there is no
`libNmeIAPWifiTransport.so`); it is built into `libNmeTransport.so` and `libNmeBaseClasses.so`. A
filename survey cannot find it. The corpus was misleading, not fabricated.

**`GMConnections.apk`** (package `com.gm.hmi.connection`) is NOT the CarPlay/iAP2 protocol
implementation, contrary to the extraction task's assumption. It is the connections-settings HMI layer
(Bluetooth pairing, WiFi hotspot toggle, projection device-conflict UI), a *client* of
`gm.carplay.CarPlayServiceManager`/`gm.connection.DeviceConnectionManager`, not their implementer
(unlike CT5's `GMCarPlay.apk`, which bundled the `com.gm.server.carplay.service.internals.*`
implementation). Its `ProjectionRepository.java` confirms the activation flow —
```java
return this.mCalibrationRequest.getBooleanValue(CalItem.Apple_CarPlay_enableWireless);
```
— Bluetooth/RFCOMM detects a wireless-capable phone → GM's settings layer calls
`turnOnWifiHotspotRequired()` → the native Cinemo stack establishes both the AirPlay video/audio session
AND, via `CreateNmeIAPWifiTransport`/`NmeWifiTransportServer`, the dedicated iAP2-over-WiFi socket whose
address is handed to the phone via the `iap://wifi://` URL from `GetIAPUrlWifi()`. This confirms the
calibration flag gates a real, reachable code path, not dead/vestigial code.

### Bottom line

**There is no r14→r17 architectural change for wireless metadata.** Both generations have
the same dedicated-socket design (`NmeWifiTransportServer`/`Client`, `CreateNmeIAPWifiTransport`,
`GetIAPUrlWifi`/`GetIAPOverWiFiURL`) all along — GM's own design choice (per docs/carplay/05_METADATA_AND_CONTROLS.md) is consistent
across at least two hardware/SoC generations and three model years. What differs between the two units
is policy/configuration (whether the `CARPLAY_WIRELESS` Cinemo SKU bit and `Apple_CarPlay_
enableWireless` GM calibration flag are set true on a given build), not SDK capability — and
this firmware read alone can't determine Y181's actual calibration state, only that the mechanism it
gates is fully implemented and reachable in the binary.

This is orthogonal to, and does not change, docs/carplay/05_METADATA_AND_CONTROLS.md's separate finding that **Apple's own real protocol
does NOT require a dedicated socket** (confirmed via `AirPlaySender` disassembly) — GM's consistent
choice to use one across generations is GM/CINEMO's own architectural preference, not something Apple's
protocol demands.

> **⚠️ The paragraph above is corrected.** Apple's type-130 SETUP does
> negotiate a dedicated DataStream socket — inside the AirPlay session, not as a separate GM-style
> iAP2 link, so the *architectural* contrast survives even though "requires no socket" does not. The
> "mandatory / `-6714`" strength is unproven. [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-34-2`, `R-34-3`.

### Artifacts

Originally extracted to a session scratch directory under `/private/tmp` (gone; not re-derivable). The persistent
copies (all 26 Silverado `libNme*.so`, `GMConnections.apk`, and its jadx decompile) live in
the maintainer's GM CarPlay reference collection, outside the repo (alongside the CT5 material; see its `README.md`) and
the repo mirror `reference/gm_cinemo/`.

---

## Investigation record — the 2026-07 research passes

Two dated artifacts are summarised here: a combined session/metadata findings report and a 12-reviewer
code audit. Both were written before the 2026-07-25 hardware work identified the real inbound carrier, so
their central framing is obsolete. What they established, and what died with them:

**Stands.**

- Two independent real-world references were mined — Apple's own stack and GM's production CINEMO
  implementation across two vehicle generations. `ocbm`'s core session philosophy
  (pause-in-place, persistent pairing + ephemeral config, drain-health detection) already matched both
  independently.
- The wireless-metadata failure was **not** an advertisement problem, and Apple does **not** use a
  GM-style separate iAP2 socket.
- `iAPChannel` is a SETUP-negotiated capability gate.
- The code audit's Part 1 bugs — found independently by multiple reviewers — are **all fixed and
  shipped**. Its line anchors are stale; do not chase them.

**Died.**

- *"The gap is the exact wire format and identify-gating inside that existing channel, not a missing
  transport."* Backwards: the channel never existed, because the phone's stream-130 SETUP went
  unanswered. That is the whole bug, and it is fixed.
- *"No `iAPChannel` echo → iOS 400s every subsequent request"* — an unsupported causal chain.
- The audit's "core protocol-level question, sharpened but unresolved" was answered by the stream-130
  finding, not by any of the framing hypotheses it proposed.
- The proposed empirical experiment (compare wireless vs wired `enabledFeatures` to find a capability
  gate on ACC registration) was aimed at the wrong target; the tunnel's own fresh iAP2 Identify —
  filed as the lower-ranked guess — was the correct one and is implemented.

**Still open from that planning list** (tracked in `../ops/04_OPEN_ITEMS.md`, not here):
`sessionManagementInfo` / teardown-reason declaration using GM's five-value reason vocabulary; a
resource-arbitration model beyond one-shot `takeScreen`; the reconnect fast-path and wireless
bring-up model. Session-lifecycle detail lives in `02_SESSION_LIFECYCLE.md`.

The decompilation artifacts both reports cited were per-session scratchpad space and are gone.
