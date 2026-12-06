# Known devices

Scope: the app's list of phones, its persistence, and what is and is not implemented on the app and box sides.

## Why the app owns the history

| Fact | Source |
|---|---|
| Box bond store is a flat file of 25-byte records (`LINK_KEY_RECORD_LEN`), one per bonded BR/EDR peer; it holds no name, timestamp or device class | `crates/bt-common/src/ssp_agent.rs` |
| `MGMT_INFO.devices` is a JSON array of MAC strings built from that store | `box/ocbmd/src/main.rs` (`bonded_macs`, `box_info_json`) |
| `CT_PHONE_IDENT` (0x18) carries `{name, deviceID, model, osName, osVersion}` from the phone's own SETUP data; `deviceID` is the BR/EDR MAC, the join key to `MGMT_INFO.devices` | `OcbmClient`, `KnownDeviceStore` |

## Data model (`com.carlink.device`)

| Type | Fields |
|---|---|
| `KnownDevice` | `mac` (lower-case, primary key), `name?`, `model?`, `osName?`, `osVersion?`, `firstSeenMs`, `lastConnectedMs?` |
| `KnownDeviceSnapshot` | `devices: Map<mac, KnownDevice>`, `preferredMac?` (one top-level field, so at most one preferred device) |
| `CarlinkManager.DeviceInfo` | `btMac`, `name`, `type`, `lastConnected?`, `rfcomm?` (always null), `bonded` (default true) |

Stored JSON (`KnownDeviceCodec`, schema `v` 1): `{"v":1,"preferredMac":"..","devices":[{"mac":"..","name":"..","model":"..","osName":"..","osVersion":"..","firstSeenMs":N,"lastConnectedMs":N}]}`. Keys are emitted in explicit order and devices sorted by MAC (not `JSONObject.toString()`, whose key order is implementation-defined); string escaping uses `JSONObject.quote`. `decode` never throws; an unreadable or wrong-version document yields an empty snapshot, which the next `MGMT_INFO` poll reseeds with bonded MACs.

## Persistence (`KnownDeviceStore`)

| Property | Value |
|---|---|
| Backend | `SharedPreferences` file `known_devices`, one key `snapshot_v1` |
| Write | `commit()` on the store's own single-thread executor (not the manager's coroutine scope, which `release()` cancels first) |
| Read | `@Volatile` immutable snapshot; no disk access on reads |
| No-op writes | A mutation that changes nothing is not written |
| Backup | `allowBackup="false"` in the manifest |
| Cleared by | Remove (per device), `KnownDeviceStore.clear()` (no caller in the UI), Android clear-app-data |

## Merge (`mergeDeviceList`)

Pure function: `(known, bondedMacs, suppressed, preferredMac, formatLastSeen) -> List<DeviceInfo>`.

| Case | Result |
|---|---|
| In bond list and history | Named, `bonded = true` |
| In bond list only | Shown under its MAC until `CT_PHONE_IDENT` names it |
| In history only | Kept, `bonded = false` ("Not paired with adapter", dimmed) |
| Recently forgotten MAC | Excluded for 25 s (`FORGET_SUPPRESS_MS`) |

Sort order: preferred MAC first, then most recent `lastConnectedMs`, then earliest `firstSeenMs`, then MAC. `type` is "CarPlay" when a `lastConnectedMs` exists, else "Phone". `MGMT_INFO` is authoritative for bonded membership; history never marks a device bonded.

The connected device is `connectedPhoneMac` from `CT_PHONE_IDENT`; the single-bond heuristic over `bondedMacs` is the fallback when no identity has arrived.

## UI (`ui/settings/KnownDevicesList.kt`)

| Item | Behavior |
|---|---|
| Layout | Wired-slot tile, then device tiles in a horizontally scrolling `LazyRow` (LANDSCAPE, BOXY); row cards in PORTRAIT |
| Cards | Information-only; not clickable. OCBM has no targeted-connect or phone-disconnect verb |
| Status line | "Not paired with adapter" (unbonded), else "Last seen: <relative time>", else "Disconnected" |
| Remove | Confirm dialog: "The adapter will forget it and the phone will need to be paired again." |

## Remove semantics (`CarlinkManager.forgetDevice`)

| Device | App | Box |
|---|---|---|
| Bonded | Delete history record, clear `preferredMac` if it matched, suppress the MAC for 25 s, send `MGMT_FORGET_DEVICE` (ASCII MAC), re-poll after 1 s | `forget_one_bond`; clears the whole AirPlay peer store (`/etc/carplay_peers.bin`); requests a wireless restart (drops a live wireless session) |
| Not bonded | Local history delete only; nothing sent | n/a |

`MGMT_FORGET_ALL` and `MGMT_FORGET_DEVICE` both clear the entire AirPlay peer store, so other bonded phones re-run pair-setup on their next connect. `MGMT_FORGET_ALL` is not sent by the app.

## Implemented and not implemented

| Item | State |
|---|---|
| Persistent history, merge, ordering comparator, unbonded rendering, Remove | Implemented |
| `CarlinkManager.setPreferredDevice` / `preferredBtMac` | Implemented; no caller outside `CarlinkManager`, so `preferredMac` is never set by the UI |
| Tap-to-select, preferred marker, explicit disconnect, park-gated Remove, "Clear device history" | Not implemented |
| `MGMT_SET_PREFERRED` verb and `"preferred"` field in `MGMT_INFO` | Not in `crates/ocbm-proto` or `OcbmProto.kt` |
| Box reconnect honoring a preference | Not implemented. Reconnect order is `Control::ordered_bonds()` (`crates/vendor/wireless/src/control.rs`): policy order from the loopback control socket for bonds that exist, then remaining bonds in stored-file order. Host apps cannot write the policy |

## Constraints for a box-side preference (design requirements)

These follow from box code and apply to any future verb:

| Requirement | Reason |
|---|---|
| Carry the preference on `CH_MGMT`, not in the SUBSCRIBE YAML | `ocbmd` stores the pushed config verbatim and reads only selected keys; a MAC field would need new parsing and has no ACK |
| Data-only write consumed at the next reconnect round; do not call `request_wireless_restart()` | The restart path terminates `btd` and `carplayd`, ending a projecting phone |
| Do not toggle `/tmp/host_present` | The supervisor's flap detector escalates on repeated edges |
| Do not extend `bt_link_keys` | The loader parses the file in 25-byte records |
| Order, do not filter | A preferred peer that stalls must not block other bonds |
| Clear the preference when the device is forgotten | A dangling preference would survive the forget |
| Gate on a new capability bit | Unknown `CH_MGMT` verbs get no ACK (`_ => {}`), so an old box makes the app wait out its 5 s timeout. `0x0000_0100` is already `CAP_MIC_HOST_ELD`; choose an unused bit |
| `MGMT_INFO.devices` stays a flat string array | Existing hosts decode it as such |

Opcode `0x07` is unused on `CH_MGMT` in `crates/ocbm-proto` at the time of writing.

## Unverified

| Question | Status |
|---|---|
| Whether an accessory-initiated connect to a phone that is bonded but never CarPlay-consented re-raises the consent card, degrades to classic BT, or is refused | Unverified |
| iOS behavior when a second known accessory connects mid-session | Unverified |
| Whether repeated paging of an absent phone degrades inbound page-scan | Unverified |
| Whether the controller or kernel caps loaded link keys | Unverified; no cap in this tree |
