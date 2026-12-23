# 01 — OCBM: the Open CCPA Bulk Multiplexer

> **STATUS:** CURRENT · the OCBM wire specification, kept in step with `crates/ocbm-proto` and
> `box/ocbmd`

**Scope.** Sizes and chip behaviour quoted in this document are CCPA-only (MFi 2.0C). OCBM is
MFi-version agnostic: `CH_MFI` relays the chip's own frames and the envelope fixes no cert or
signature size. The C2Air (Allwinner V821B) is a different box whose chip differs (DeviceVersion
0x07, 64-byte ECDSA signature). OCBM ran on the C2Air's mainline product boot with hand-staged parts, an
incomplete install (macOS validation; the 2026-11-28 microphone trial below), and earlier ran on a stock-firmware-based image (2026-08-17), both
recorded in `docs/boards/05_C2AIR_BASELINE.md`. Since 2026-11-30 the C2Air runs the baseline structure with the
complete OCBM set (riscv32 overlay), like the CCPA (`docs/boards/05_C2AIR_BASELINE.md`).

**USB identity.** The box exposes one USB function toward the host at a time: OCBM or NCM, never
both. OCBM enumerates as `1314:2d00`; NCM (stock firmware and the NCM maintenance mode) enumerates
as `1314:1520` (`boards/ccpa-imx6ul/rootfs/script/ocbm_boot.sh`). Same vendor id, so a host that speaks OCBM must
match product id `2d00`, not the vendor alone. The C2Air enumerates as `1f3a:ace2`.

**Other hosts of the same box.** A Raspberry Pi 4 (AAOS) and a Linux workstation have each run full
CarPlay A/V with a CCPA in NCM mode used only as the MFi source (cert/sign over `crates/mfi-wire`,
`CARPLAY_MFI_ADDR`, `box/mfid`); the host runs its own radios and does not speak OCBM. Those runs
are not supported OCBM installs: a board that carries OCBM carries the complete set, and any OCBM
part run without it is INCOMPLETE and must not be distributed. That path is
not specified here; see [01_ROLES_AND_MFI_SOURCE.md](01_ROLES_AND_MFI_SOURCE.md) (Chip users, remote path).

**OCBM is projection-agnostic.** It carries CarPlay and Android Auto over the same envelope: CarPlay
A/V on its own channels, Android Auto as the phone's own byte stream over `CH_IP`. The channel map
below is all either protocol needs from the transport. Nothing in the envelope is CarPlay-specific;
it lives under `carplay/` only because most of its channels are used there.

OCBM is the open replacement for riddleBox's `0x55AA55AA` protocol. Like it, OCBM is a **framed
multiplexer** over the single `/dev/usb_accessory` bulk pipe (one IN stream + one OUT stream): a
stable envelope carries many logical channels, discriminated by a channel id.

Design contract: **the envelope never learns about features.** New codecs, audio formats, screens
and phone-OS features travel as *self-describing data inside channels*, never as new envelope fields
or a new wire version. Android Auto was added after the envelope was frozen and needed no change to it.


## The protocol has one definition, and it is checked

`crates/ocbm-proto/src/lib.rs` is the protocol. Every other implementation restates its constants by
hand in another language:

| Implementation | File |
|---|---|
| box daemons (Rust) | `crates/ocbm-proto/src/lib.rs` — **canonical** |
| macOS host app (Swift) | `host/MacHost/carlink_macOS/OCBM/OCBMFraming.swift` |
| CarlinkAndroid host app (Kotlin, active since 2026-09-18 — see below) | `host/CarlinkAndroid/app/src/main/kotlin/com/carlink/ocbm/OcbmProto.kt` |
| gm_ccpa client (Kotlin) | `host/gm_ccpa/app/src/main/java/zeno/gmccpa/ocbm/OcbmProto.kt` — app-owned fork (see below) |

`tools/proto_check.py` verifies all three against the canonical table. Run it before committing a
protocol change; it takes no arguments, every client is in-tree:

    tools/proto_check.py

A value that disagrees is an error: two ends of one link mean different things by the same byte. A
constant a client has not defined yet is reported as a gap, and is an error only for the core set —
channel ids, `CT_*` opcodes, frame flags — which every client must be able to name even where it does
not act on the opcode. `--strict` promotes every gap to an error.

**gm_ccpa's Kotlin file is an app-owned fork, not a symlink (since 2026-09-11).** From 2026-08-31 to
2026-09-11 `host/gm_ccpa/.../ocbm/OcbmProto.kt` was a relative symlink into CarlinkAndroid's copy. That
made CarlinkAndroid the owner while it was dormant and behind the protocol, and gm_ccpa and the macOS
host were the implementations that shipped. The file is now real (byte-identical to the CarlinkAndroid
original except `package zeno.gmccpa.ocbm`), so each Kotlin client is per-app, as the Swift client
already was. The wire contract is unchanged: `crates/ocbm-proto` is canonical and `tools/proto_check.py`
checks gm_ccpa's file by default (previously only when handed a root path, and then by reading the same
file twice).

**Client currency is not uniform.** CarlinkAndroid `:app` is active (since 2026-09-18: a third-party
AAOS integration shell, phone-call audio over the voice seam, a resolution/orientation-agnostic UI).
`tools/proto_check.py` passes with no core-set errors and reports these non-core gaps:
- The Swift client lacks the whole `LOG_*` table, `MGMT_ENTER_NCM`, `NAV_APPEARANCE_*` and part of the
  inbound `CMD_*` surface (`CMD_REQUEST_UI`/`REQUEST_SIRI`/`LIMITED_UI_*`/`UI_APPEARANCE`); both Kotlin
  clients define them.
- gm_ccpa lacks `CMD_VIEW_AREA`; CarlinkAndroid closed that gap on 2026-09-18.
- Neither Kotlin client defines the host-encoded microphone constants (`CAP_MIC_HOST_ELD`,
  `UPLINK_CODEC_HOST_ELD`, `HOST_ELD_*`, `MIC_FLAG_*`); CarlinkAndroid also lacks `CAP_MFI_TEST_SIGNER`.
  No client defines `AIRPLAY_REQ_FLAGS` / `AIRPLAY_FLAG_HEVC`.
- CarlinkAndroid and gm_ccpa both carry a local `F_BOTH` constant not in `ocbm-proto`; the Swift client
  names `CT_SETTIME` as `CT_SET_TIME`.

None of this is a protocol change; the box side predates it. CarlinkAndroid constants: `OcbmProto.kt`, see `host/CarlinkAndroid/docs/architecture.md`.

**Only what a byte means is shared.** The two Android apps serve different roles (gm_ccpa is the GM
head-unit bridge; CarlinkAndroid is an AAOS host app for the complete OCBM set, API 32 or newer, see `host/CarlinkAndroid/README.md`),
so `OcbmClient`, `VoiceRouter`, the media player (gm_ccpa `AacPlayer`, CarlinkAndroid `MediaAudioPlayer`),
the mic uplink (gm_ccpa `MicUplink`, CarlinkAndroid `MicrophoneCaptureManager`), the transports and the
protocol files are separate implementations and may differ within what the checker enforces. Deployment policy stays in
the app: gm_ccpa's `BH_REQUIRED_BRIDGE` lives in its `SessionSupervisor`, not in the protocol file,
because it does not require `BH_WLAN_AP` in a role where the head unit owns Wi-Fi.

**Why the checker exists.** `CT_PROJ_MODE`, `CT_BOX_HEALTH`, the `BH_*` health bits, `F_REPLAY` and the
whole `CH_FILE` opcode set were added to the box and the gm_ccpa client but not to this repo's Swift and
Kotlin clients. The MFi correlation tag, which `ocbmd` echoes and gm_ccpa's client sends, existed nowhere
in `ocbm-proto` or in either client here. The macOS app could not name `CT_BT_PHASE` or `CT_BOX_HEALTH`,
so it ignored box health telemetry. The gap was closed on 2026-08-31. Adding a constant to `ocbm-proto`
without adding it to the clients now fails the check.

## Envelope (v1)

16-byte header, little-endian, on both bulk directions:

```
off 0:  magic    u32   = 0x4F43424D  ("OCBM")   ; resync marker
off 4:  length   u32                             ; payload byte count
off 8:  channel  u16                             ; logical channel (the "type")
off 10: flags    u8                              ; bit0 SOM, bit1 EOM (fragment), bit2 REPLAY, bit3 NEW_SOURCE
off 11: hcheck   u8                              ; XOR of header bytes 0..=10 (resync robustness)
off 12: seq      u32                             ; per-endpoint sequence (debug/telemetry — see below)
off 16: payload  [length]
```

Properties: **resyncable** (scan for `magic`, verify `hcheck`), **fragmentable** (SOM/EOM for
messages larger than a comfortable transfer), and **skippable** (`length` lets any receiver skip
unknown content). Bulk is a byte stream, so all message boundaries are OCBM's, not USB's.

**`F_REPLAY` (bit2, added 2026-08-27):** set by the box on a box→host state-mirror frame sent
because the box had no prior value for that state (a fresh `CT_SUBSCRIBE`, or the first read after
an `ocbmd` restart), not because the state changed. It tells the receiver whether the frame is news
or a re-emission; without it, a mirror sourced from a never-cleared flag file replays as a live event
on every reattach. Advisory: **no receiver on either end validates this bit** (the only flag bits a
receiver acts on beyond SOM/EOM are the `CH_MIC` bits `0x10`/`0x20`, see *Host-encoded wireless CarPlay
microphone uplink*), so the two sides may adopt it independently and in either order. Reasoning: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-02-4`.

**`F_NEW_SOURCE` (bit3, added 2026-09-03):** set by the box on the FIRST frame it forwards from a
newly accepted A/V seam connection (`:9001`–`:9005`). A re-SETUP reconnects the seam and ocbmd
replaces the previous producer *without draining it*, so the host's reassembly for that channel may
still hold a partial message from the old producer. The bit means: drop that remainder; these bytes
start at a message boundary. ocbmd already has this connection-lifecycle knowledge and forwards the
seam payload untouched, so the bit does not breach *the box forwards, the app processes*. Advisory,
like `F_REPLAY`. What it fixes: *Audio-lane `SEAM_MAGIC`* under §Media transport.

**`seq` as implemented:** each endpoint keeps **one global counter across all channels**:
monotonically increasing (wrapping), stamped on every frame it sends, reset to 0 by ocbmd on a new
HELLO. **Debug/telemetry only; no receiver validates it** (`Reassembler::next` does not surface it).
Possible future hardening: a validated per-channel sequence would make the splice after an
OOM-backstop queue clear (out_hi / out_lo cap hit) detectable at the receiver instead of silent.

> New magic vs. reusing `0x55AA55AA`: a new magic keeps OCBM distinct from stock. Reusing the stock
> envelope would reduce changes to a `carlink_native` that already parses it; that is a
> transition-compat option, not the default.

## Handshake (CTRL channel, first thing after the host claims the interface)

```
host → box:  HELLO   { ocbm_version, host_instance_nonce }
box  → host: HELLO_ACK { ocbm_version, box_caps, active_mode, bundle_id, bundle_state, airplay_ap, airplay_session }
host → box:  MODE_SELECT { mode, mode parameters }   (only when the host wants a non-default mode)
box  → host: MODE_ACK { mode, status }               (for MODE_AIRPLAY and MODE_PROJECTION; not for MODE_CONSOLE)
```

- `HELLO_ACK`'s `box_caps` mirrors CarPlay's own negotiation (see Extensibility) so the two ends
  evolve independently; unknown capabilities are ignored. There is **no host→box capability word** —
  that slot is the host instance nonce (see the note under the CTRL table). A host's capability is
  expressed by which channels and opcodes it uses.
- **`box_caps` bits** (`CAP_*` in `crates/ocbm-proto/src/lib.rs`; set in the `CT_HELLO` arm of
  `Daemon::handle`):

  | Bit | Name | Meaning |
  |---|---|---|
  | `0x01` | `CAP_CONSOLE` | root PTY on `CH_CONSOLE` (always set) |
  | `0x02` | `CAP_ECHO` | `CH_ECHO` / `CH_DISCARD` benchmark channels (always set) |
  | `0x04` | `CAP_MFI` | `CH_MFI` certificate and signing relay. **Conditional:** set when ocbmd holds a local MFi chip handle or has an AuthV3 test signer configured |
  | `0x08` | `CAP_IP` | `CH_IP` stream-mux (always set) |
  | `0x10` | `CAP_FILE` | `CH_FILE` push / pull (always set) |
  | `0x20` | `CAP_ETH` | `CH_ETH` raw-frame bridge (always set) |
  | `0x40` | `CAP_AIRPLAY` | the box can run `MODE_AIRPLAY`. **Conditional:** set when `/script/airplay_mode.sh` is present. It is part of the one OCBM set every install carries (since 2026-11-12), so a clear bit means a box older than that or an INCOMPLETE install, which must not be distributed |
  | `0x80` | `CAP_MFI_TEST_SIGNER` | The box has an executable staged at `/opt/ocbm/bin/authv3-sign` and accepts `mfi_test_signer: true` in projection SUBSCRIBE YAML |
  | `0x100` | `CAP_MIC_HOST_ELD` | wireless CarPlay accepts host-encoded AAC-ELD on `CH_MIC`. **Conditional:** see *Host-encoded wireless CarPlay microphone uplink* |
- **Optional host label** (added 2026-08-27). Bytes after the nonce in `CT_HELLO` are an optional
  UTF-8 label naming the kind of host (a GM head-unit app using the box as a BT+MFi bridge, an Android
  Auto host driving `aa-bridge` over `CH_IP`, bench tooling). The box filters control characters, caps
  it at 64 chars, logs it, and reports it in `MGMT_INFO` as `host_name`. Diagnostic only: nothing gates
  on it, and an absent label behaves as before. Additive in both directions: an older box ignores bytes
  past the nonce.
- **Bundle identity** (added 2026-11-11). `HELLO_ACK` payload bytes 7..39 are the `content_id` of the OCBM
  bundle the box runs: the sha256 in `/opt/ocbm/etc/BUNDLE`, which `tools/ocbm_overlay.sh` writes into every
  overlay, as 32 raw bytes (zero when there is none). Byte 39 is its state (`BUNDLE_*` in `ocbm-proto`):

  | Value | Name | Meaning |
  |---|---|---|
  | 0 | `absent` | no `etc/BUNDLE`: an install older than it, or the stock layout. The id is zero. Not an error |
  | 1 | `ok` | checked at boot: every `etc/MANIFEST` line verifies, `etc/BUNDLE` among them, and the MANIFEST is the one `content_id` was computed from |
  | 2 | `mixed` | checked: BUNDLE and MANIFEST agree with each other, another listed file differs or is missing (a binary pushed by hand). The id no longer describes everything that runs, and the unit is an INCOMPLETE install that must not be distributed |
  | 3 | `corrupt` | BUNDLE or MANIFEST is unusable, or one is not the file the other describes. The id is BUNDLE's `content_id` when it parses, else zero |
  | 4 | `unchecked` | BUNDLE was read and there is no check result: the id is a claim, not a finding |

  The check is `rc.ocbm start` (`sha256sum -c etc/MANIFEST` in `/opt/ocbm`, once per boot), which leaves one
  word in `/run/ocbm/bundle.state`. ocbmd checks nothing itself: it reads both files at run time on every
  `HELLO` and `MGMT_GET_INFO` (the identity is never compiled into a binary) and never reports `ok` without
  that word. Integrity only, sha256 with no signature: it tells a set that is not the one that was built, not
  who built it, and it does not see a file added to `/opt/ocbm` or replaced after the check ran.
  `MGMT_INFO` carries the same as `"bundle":{"commit","dirty","built","content_id","state"}`:
  `content_id` is 64 lowercase hex digits or `""`, `state` is the name above, `dirty` is `true` unless BUNDLE
  says `dirty=0` (and `false` when absent). Additive: every host reads `HELLO_ACK` by offset with a minimum
  length, so the longer ACK parses as before; read the tail only when the payload has 40 bytes, and expect
  later fields to be appended after byte 39.
- **Mode tail** (added 2026-11-12). `HELLO_ACK` byte 40 = `AIRPLAY_AP_*`, byte 41 = `AIRPLAY_SESSION_*` (the
  values of `CT_AIRPLAY_STATE`, below), both zero outside AirPlay-only mode. The payload is now 42 bytes
  (`HELLO_ACK_MODE_LEN`); `HELLO_ACK_LEN` stays 40, the length that carries the bundle tail, so a reader that
  tests for it is unaffected. Read the two bytes only when the payload has 42 (`ocbm_proto::hello_ack_airplay`).
- `mode` is host-selected. **Branch as early as possible** — before any projection machinery —
  so a rescue mode shares almost no fate with the CarPlay stack. As implemented, the box answers
  `HELLO` immediately, so `HELLO_ACK`'s `active_mode` reports the mode in force *at HELLO time* —
  `PROJECTION` on a fresh link, `CONSOLE` only if an earlier `MODE_SELECT` on this same ocbmd already
  switched it (the PTY outlives a host detach; it is dropped only when the console shell exits).
  `AIRPLAY` when AirPlay-only mode is in force (it takes precedence over a live console PTY in this byte).
  It is **not** an acknowledgement of your own `MODE_SELECT`. `MODE_CONSOLE` is never answered on CH_CTRL:
  its only reply is the `[ocbmd] CONSOLE attached (root)` banner on `CH_CONSOLE`. `MODE_AIRPLAY` and
  `MODE_PROJECTION` are answered with `CT_MODE_ACK` (added 2026-11-12).

### CTRL message types (first payload byte on CH_CTRL = `0x0000`)

> Table history (fixed 2026-08-27): the `0x19` `CT_PROJ_MODE` row was missing, a stray blank line split the table below `0x18`, and the opcode range under "Self-describing streams" read `0x01`-`0x18`. [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-02-3`.

| Byte | Message | Direction | Payload after the type byte |
|---|---|---|---|
| `0x01` | `HELLO` | host→box | `[ver u8][instance u32 LE]` — the trailing u32 is the host **instance nonce**, not caps. See the note below the table |
| `0x02` | `HELLO_ACK` | box→host | `[ver u8][caps u32 LE][active_mode u8][bundle content_id 32 B][bundle_state u8][airplay_ap u8][airplay_session u8]` — 42 bytes; a box older than 2026-11-12 sends the first 40, one older than 2026-11-11 the first 7. See *Bundle identity* and *Mode tail* above |
| `0x03` | `MODE_SELECT` | host→box | `[mode u8]`, then the mode's parameters: none for `MODE_PROJECTION 0x00` and `MODE_CONSOLE 0x01`; the `AIRPLAY_REQ_*` TLVs for `MODE_AIRPLAY 0x02` (see *AirPlay-only mode*) |
| `0x1D` | `CT_MODE_ACK` | box→host | `[mode u8][status u8]` — the answer to a `MODE_SELECT` of `MODE_AIRPLAY` or `MODE_PROJECTION` (added 2026-11-12). Status `MODE_ACK_OK 0` = accepted, the switch is in progress (for AirPlay, progress follows as `CT_AIRPLAY_STATE`); `MODE_ACK_BAD_PARAMS 1` = the request did not parse or a field is out of range, nothing changed; `MODE_ACK_UNSUPPORTED 2` = this box cannot run the mode, nothing changed |
| `0x1E` | `CT_AIRPLAY_STATE` | box→host | `[ap u8][session u8][last_end u8]` — AirPlay-only mode state, sent on **change** while the mode is active, once right after the `CT_MODE_ACK`, again after each `HELLO`, and once as `00 00 00` when the mode is left for any reason. `ap`: `AIRPLAY_AP_DOWN 0` / `STARTING 1` / `UP 2` / `FAILED 3`. `session`: `AIRPLAY_SESSION_NONE 0` (no receiver) / `WAITING 1` (advertised, waiting for a sender) / `CONNECTED 2` (a sender set a session up) / `STREAMING 3` (a media stream is set up). `last_end`, how the most recent session ended: `AIRPLAY_END_NONE 0` / `TEARDOWN 1` (the sender's session `TEARDOWN`: the user) / `PEER_CLOSED 2` (control connection closed without one) / `ERROR 3` |
| `0x04` | `SRC` | host→box | `[ms u32 LE]` — box floods CH_ECHO for a downlink benchmark. The flood blocks ocbmd's single-threaded poll, so the box **clamps `ms` to `HEARTBEAT_GRACE/2` (5 s)** and refreshes `last_hb` when it ends (`Daemon::handle`, the `CT_SRC` arm). Reason: an unclamped flood past the grace made `presence_tick` see a stale `last_hb`, declare the host GONE and destroy the live session. A host asking for 30 s gets 5 s, not an error |
| `0x05` | `SETTIME` | host→box | `[unix_seconds u64 LE]`; box `settimeofday()`s, then acks `[0x05][unix_seconds u64 LE][status u8]` (`0`=applied, `1`=failed). The macOS client sends it right after every SUBSCRIBE (since 2026-09-03; before, only the Android client did, and a box that booted unsynced stamped every log line, read-time and write-time alike, as 2020-01-02) |
| `0x06` | `CT_ETH_START` | host→box | `[iface bytes?]` — box bridges that netdev (default `ncm0`) onto CH_ETH |
| `0x07` | `CT_ETH_STOP` | host→box | *(empty)* — box tears the raw-frame bridge down |
| `0x14` | `CT_UPLINK` | box→host | `[state u8][rate u32 LE][ch u8][codec u8]` — mic-uplink gate: `1`=on (iPhone opened a type-100 `input=true` SETUP, or an HFP call opened SCO; app starts capturing at rate/ch), `0`=off (TEARDOWN; app stops). `codec` added 2026-09-04: `0` PCM S16LE (legacy CarPlay uplink and HFP/CVSD), `4` mSBC — the app returns whole 60 B eSCO packets, not PCM. Legacy ON is 8 bytes. Codec `5` is host AAC-ELD and appends `[samples u16 LE][generation u32 LE]` for a 14-byte ON; **OFF stays the 7-byte all-zero form**, so read `codec` only when `len ≥ 8` and default it to 0 |
| `0x15` | `CT_PAIRING_CODE` | box→host | `[6 ascii digits \| empty]` — the wireless SSP Numeric-Comparison code to display for the user to match against the iPhone; empty payload = clear/hide. macOS app (2026-09-03): one digit per shaded cell in the main-window overlay, grouped n/2 + n/2 with a dash for even lengths ≥ 4, semantic system colours, VoiceOver label; hidden when the payload is empty; the one-line status carries only the instruction |
| `0x1C` | `CT_PAIR_CONFIRM` | host→box | `[accept u8]` — the USER'S answer to the `CT_PAIRING_CODE` prompt: `1` = the codes match, pair; `0` = cancel. Any non-zero byte is a yes; a truncated frame reads as **cancel** (an unparseable request must never complete a bond nobody confirmed). SSP Numeric Comparison requires a yes/no on BOTH devices, so the box does not auto-accept: it publishes the code, waits up to **55 s** (inside `pairing_aware_connect`'s 60 s hold), then replies `USER_CONFIRM_REPLY` or `USER_CONFIRM_NEG_REPLY`. ocbmd relays this to btd's control port as `{"cmd":"pair_answer","accept":…}` (127.0.0.1:9115). An answer with no prompt outstanding is ignored. (macOS app, 2026-09-03: **Pair** default/Return and **Cancel**/Escape under the code panel, disabled after one answer until the box clears the code.) See docs/wireless/01_BT_AND_RADIO.md |
| `0x16` | `CT_RADIO` | host→box | `[0 \| 1]` — `0` = radios off now, `1` = clear the inhibit (the pushed cfg still governs). Any other value is logged and ignored; a fresh `CT_SUBSCRIBE` clears the inhibit **unconditionally**, so a config push always overrides a prior `off`. See the note below before trying to change that |
| `0x17` | `CT_BT_PHASE` | box→host | `[BTP_* u8]` — Bluetooth/iAP2 handshake progress. See below |
| `0x18` | `CT_PHONE_IDENT` | box→host | `[utf8 JSON \| empty]` — who the connected phone is: `{"name","deviceID","model","osName","osVersion"}`, lifted from the phone's own AirPlay phase-1 SETUP plist. `deviceID` is the BR/EDR MAC, so it joins `MGMT_INFO`'s bonded list. Sent only while subscribed, on **change** only, re-emitted after each `CT_SUBSCRIBE`; empty payload = no identity yet / cleared |
| `0x19` | `CT_PROJ_MODE` | box→host | `[PM_* u8]` — WHICH projection transport owns the box right now: `0x00` `PM_NONE` (idle), `0x01` `PM_WIRED_CP`, `0x02` `PM_WIRELESS_CP`, `0x03` `PM_WIRED_AA`, `0x04` `PM_WIRELESS_AA` (btd claims `wireless-aa`; docs/androidauto/03_WIRELESS.md). Mirrors the box's single-owner arbitration flag `/tmp/projection_owner` (docs/androidauto/02_ARBITRATION.md). Sent only while subscribed, on **change** only, re-emitted after each `CT_SUBSCRIBE`. Advisory: an unknown value means "some transport owns the box" — never gate on ordering |
| `0x1A` | `CT_BOX_HEALTH` | box→host | `[BH_* bitmask u8]` — the box's own readiness. Sent only while subscribed, on **change** only, re-emitted after each `CT_SUBSCRIBE`. See below |
| `0x1B` | `CT_LOG_CTL` | host→box | `[enabled u8][cap_kb u16 LE]` — arm/disarm the box→host `CH_LOG` stream. `cap_kb` 0 = the built-in default (256). **Default is OFF**, and it resets to off on `CT_STOP` / host-gone like every other per-session state. Enabling streams from **offset 0** of every source — that IS the backfill, there is no separate dump opcode — then follows EOF. Every line that existed on disk at the moment a source is (re)opened for that offset-0 pass carries `LOG_F_BACKFILL` (see §CH_LOG), so a host can tell "already happened" replay from what happens next. A payload shorter than 2 bytes reads as *disable*: an unparseable request must never leave a stream running the host does not know about. See §CH_LOG |

### `CT_BOX_HEALTH` (`0x1A`) — the box's own readiness (added 2026-08-27)

| Bit | Name | Meaning |
|---|---|---|
| `0x01` | `BH_HCI_PRESENT` | `hci0` exists **and is UP** (`HCIGETDEVINFO` on a raw HCI socket reports `HCI_UP`; see the correction below) |
| `0x02` | `BH_SSP` | Secure Simple Pairing enabled on `hci0` |
| `0x04` | `BH_IAP2D` | `iap2d` running (wired CarPlay identify path) |
| `0x08` | `BH_AIRPLAYD` | `carplayd` running |
| `0x10` | `BH_CARPLAY_WIRELESS` | `btd` running |
| `0x20` | `BH_WLAN_AP` | `hostapd` running — the box is raising its **own** AP |
| `0x40` | `BH_ROOTFS_OK` | rootfs has headroom (≥5% or 2 MB) |

**Why it exists.** Before it, the only health source was `MGMT_GET_INFO`, a JSON snapshot returned on
request. Hosts asked once at bring-up, so a box whose `hci` went away or whose `btd` died mid-session
looked healthy. A host cannot evaluate "am I ready **and** is the box ready" against a stale snapshot.

**A bitmask, not JSON.** It is sent on a change-triggered path that can fire during live A/V, so it
must be cheap. `MGMT_INFO` remains the place for detail (identity, bonded list, free space).

**`BH_HCI_PRESENT`: check this bit first when Bluetooth does nothing.** It reads `HCI_UP` via
`HCIGETDEVINFO` on a raw HCI socket (not from sysfs), so it reflects the radio's actual power state.

> Implementation notes (corrected twice on 2026-08-29; this is the standing version):
> - Sysfs node existence is not used: the node survives `hciconfig hci0 down`, which is how
>   `wireless_down` takes Bluetooth down (the module is left attached), so the bit would not clear on
>   a mid-session hci-down.
> - `/sys/class/bluetooth/hci0/flags` is not used: **that file does not exist on the stock 3.14 kernel
>   (not checked on the `baseline/` mainline kernel).** The 3.14 kernel's `hci0/` exposes exactly
>   `address device name power subsystem type uevent`; reading `flags` reported "no controller"
>   against an `hci0` that was `UP RUNNING`.
> - **`HCIGETDEVINFO`** is the ioctl `hciconfig` itself uses. One `socket` + `ioctl` + `close` per 2 s
>   health tick, no fork and no blocking, which ocbmd's single-threaded dispatch loop (also carrying
>   the MFi relay and the heartbeat) can afford. Forking `hciconfig` there is ruled out (see *Cost
>   discipline*).
> - Verified on hardware both directions: `hci0 UP RUNNING` -> bit set; `hciconfig hci0 down` with the
>   node still present -> bit clear.

A **clear** bit also flags the case that matters most: no controller registered at all. `hci_uart` is a
loadable module on the CCPA. If nothing `insmod`s it, the `n_hci` line discipline is never registered,
`hciattach` fails `EINVAL`, and `hci0` is never created, while the OCBM claim, the MFi relay,
`CT_SUBSCRIBE` and `HOST_PRESENT` all report success. Signature: health `0x50` (`btd|rootfs-ok`) with
bit 0 clear. See `../ops/06_CORRECTIONS_LEDGER.md` R-20W-5.

**Cost discipline.** The tick returns immediately when `!subscribed`, so an idle box does no work. SSP
is sampled **once per session**, not per tick: `ssp_enabled_cached()` spawns `hciconfig` behind a 30 s
TTL. Calling it from the 2 s tick would fork every 30 s for the life of every session on the
single-threaded dispatch loop, with a 2 s stall if `hciconfig` wedged.

### `CT_RADIO` and `CT_SUBSCRIBE`: the inhibit clear is unconditional

A fresh `CT_SUBSCRIBE` always clears the radio inhibit. Holding it across a same-host/same-cfg
resubscribe was implemented and reverted on 2026-08-27: it was inert where it was wanted and stranded
the box where it fired. **A host that wants radios down after a reattach re-asserts `CT_RADIO 0`
itself**; an inhibit a host sets is an inhibit that host must release. Reasoning:
[../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-02-1`.

The session-control opcodes `0x10` `CT_SUBSCRIBE`, `0x11` `CT_STOP`, `0x12` `CT_HEARTBEAT` and
`0x13` `CT_SESSION_EVENT` are specified under *Session-control opcodes* below.

> **`HELLO`'s trailing u32 is the host INSTANCE NONCE, not capabilities.** No version of the box
> handler (the `CT_HELLO` arm of `Daemon::handle` in `box/ocbmd/src/main.rs`) has read capabilities
> from `HELLO`. The four bytes are an opaque identifier for the host *process*: non-zero, fixed for
> the lifetime of one host session object, re-sent on every reattach that session makes. `0` = not
> supplied; the box then behaves as before the field had a meaning (the `pl.len() >= 6` and
> `inst != 0` guards in the `CT_HELLO` arm of `Daemon::handle`: a zero or short nonce falls past both
> and leaves `host_instance` untouched). A `HELLO` shorter than 6 bytes is tolerated the same way.
> - **Different nonce** while the box still holds a previously-recorded nonce **and** believes a host
>   is present: the previous host died without `CT_STOP`. The box sets `host_replaced`, and the next
>   `CT_SUBSCRIBE` turns it into a silent 2 s dip of `/tmp/host_present`
>   (`Daemon::rearm_presence_silently`, which dips the flag and holds it for `REARM_HOLD` = 2 s) so the
>   supervisor respawns carplayd. The host is told `SEV_HOST_PRESENT` only, never `SEV_HOST_GONE`:
>   sending GONE there was measured to tear projection down.
> - **Same nonce**: that host reattaching; nothing is set. `CT_SUBSCRIBE` takes the ordinary path (a
>   fresh `SEV_HOST_PRESENT`, or the plain `set_present(true)` edge if presence had already dropped).
> - A predecessor that sent `CT_STOP` is never a replacement: it went fully idle, so
>   `present`/`subscribed` are both false when its successor's `HELLO` arrives.
>
> Only `HELLO_ACK`'s u32 is a capability bitmask.
>
> **Conformance (2026-08-16, updated 2026-09-01 and 2026-10-28).** All three clients send a non-zero
> nonce and get replacement detection:
> - Android: `CarlinkManager`'s `instanceNonce`, via `HostInstanceNonce.fresh()`, random per manager,
>   never 0, held stable across the clients it builds and rotated only by a clean-slate reset.
> - `ocbm-host`: `host_instance_nonce()` in `host/ocbm-host/src/main.rs` derives a per-process value
>   (pid ⊕ wall-clock nanos, forced non-zero) once and re-sends it. Until 2026-09-01 it sent the
>   caps-era constant `0x13`, so two successive runs looked like one host and the re-arm never fired.
> - macOS: `OCBMClient.sendHello`, `instanceNonce`, a per-process random non-zero nonce. Earlier builds
>   sent zeros (legal, but no replacement detection); recorded here 2026-10-28.


### `CT_BT_PHASE` (`0x17`) — Bluetooth/iAP2 handshake progress

**Why it exists.** The host is not in the Bluetooth loop: the box owns the radio, runs the whole iAP2
handshake, and answers the `0x5702`/`0x5703` Wi-Fi handoff itself. `SEV_PHONE_*` do **not** help: they
report an iPhone on the *box's own USB bus*, which never happens in a wireless-only deployment. Without
`CT_BT_PHASE`, the phase between `CT_SUBSCRIBE` and the phone appearing on Wi-Fi (the longest of the
session) gives the host no signal except `/tmp/wl.log` over a debug serial console. A host preparing
for projection (advertise its Wi-Fi endpoint, start its A/V consumers, show progress UI) triggers on
this instead of a timer.

| Value | Name | Meaning |
|---|---|---|
| `0x00` | `BTP_IDLE` | no BT session in progress |
| `0x01` | `BTP_LINK_UP` | RFCOMM/iAP2 link established (SYN-ACK) |
| `0x02` | `BTP_AUTHENTICATING` | MFi cert/challenge exchange under way (`0xAA01`/`0xAA03`) |
| `0x03` | `BTP_AUTHENTICATED` | `0xAA05` AuthenticationSucceeded |
| `0x04` | `BTP_IDENTIFYING` | `0x1D01` IdentificationInformation sent |
| `0x05` | `BTP_IDENTIFIED` | `0x1D02` accepted — the phone has the accessory |
| `0x06` | `BTP_WIFI_HANDOFF` | `0x5703` sent: the phone now has the hotspot credentials |
| `0x07` | `BTP_PAIR_REJECTED` | the phone rejected N re-pair confirmations without a NEW_LINK_KEY — the stored key no longer matches; the app should tell the user to re-pair on the iPhone or forget the box (`BTP_PAIR_REJECTED` in `crates/ocbm-proto/src/lib.rs`, published by the `on_pair_rejected` closure in `crates/vendor/wireless/src/main.rs`; row added 2026-10-19) |

**Transport.** `wireless::bt_driver::publish_bt_phase` writes the value to `/tmp/bt_phase`; `ocbmd`'s
`bt_phase_tick` mirrors it to the host on change. This is the **same mechanism as `CT_PAIRING_CODE`**,
not a new IPC path: the BT driver holds no handle on the OCBM link (it is a different process), the
flag is last-write-wins so a missed update self-corrects, and a write failure cannot perturb the
handshake it reports on.

**Contract for hosts.**
- **Advisory. Never gate on ordering.** Treat an unrecognised value as "progress" and ignore it. A
  reconnect, a retry, or a future firmware may skip or repeat phases; a host that requires a strict
  sequence will hang on hardware that is working correctly.
- **Emitted on change only**, throttled to 500 ms once latched, and **re-emitted on host re-attach**
  so an app that subscribes mid-handshake is not left blind until the next transition (which may
  not come: `BTP_IDENTIFIED` can be the last one for minutes).
- `BTP_WIFI_HANDOFF` is the actionable one for a Wi-Fi receiver: it means the phone has the
  credentials and is about to leave Bluetooth, so the endpoint should already be advertised and the
  A/V consumers already listening.
- Absent or unparseable `/tmp/bt_phase` reads as `BTP_IDLE`; a torn read is never forwarded.

**Compatibility.** Additive. An older host ignores an unknown `CT_*` opcode (the CH_CTRL handler's
`else` arm logs and drops it), and an older box never sends it. A host must treat "no `CT_BT_PHASE`
ever arrives" as normal and keep its fallback.


### The `:9003` voice seam tag (legacy / on-box-decrypt mode)

This is the mode `gm_ccpa` runs (`OCBM_FWD_ENC=0`). **This is not the seam-v2 framing**: that is the
`[u32 BE len][SEAM_MAGIC][marker]` envelope with `SEAM_KEY`/`SEAM_FORMAT`/`SEAM_PKT` documented **below**
(§"Media transport — committed model"), used when
forward-encrypt is on. The two are wire-incompatible and there is **no discriminator on the wire**:
mode is chosen out-of-band by `OCBM_FWD_ENC` and a consumer must know which it is receiving.

`:9002` (media) carries bare ADTS for AAC-LC, or raw samples for PCM — no framing at all.
`:9003` (everything else) tags every access unit:

```
[rate u32 BE][ch u16 BE][atype u8][len u32 BE][AU]      // 11-byte header
```

`atype` is the CarPlay audio **purpose**, from the SETUP dict's `audioType`:

| `atype` | `audioType` | Notes |
|---|---|---|
| 0 | `media` | routed to `:9002`, so it should never appear on `:9003` |
| 1 | `telephony` | phone-call audio |
| 2 | `speechRecognition` | |
| 3 | `alert` | |
| 4 | `default` / absent | Siri downlink (type 100) or alt-audio (type 101) — distinguish by format |
| 5 | `compatibility` | a **PCM media fallback**, not a voice stream |

**Why the byte exists.** `:9003` multiplexes every non-media stream onto one socket, and the legacy
tag carries no `scid`. Telephony, speechRecognition and the Siri `default` downlink are all
negotiated as AAC-ELD 16 kHz mono, so without `atype` they are byte-for-byte indistinguishable:
`(rate, channels)` yields one bit where five purposes are needed. A consumer that guesses routes call
audio to the assistant output; on an Android Automotive head unit that is the wrong volume group, and
the user cannot adjust the call volume.

**`compatibility` is its own value.** It previously fell into the `default` arm, but it is a
media-carrying PCM fallback: at 48 kHz stereo it is indistinguishable from alt-audio/navigation, so a
consumer routing `atype 4` by format would send it to the nav output and feed PCM to an ELD decoder.

> **Header length changed 10 → 11 bytes** when `atype` was added. A consumer still expecting 10 reads
> `len` from the wrong offset and gets a value in the 16.7–83.9 M range (because `atype` is 1–5 on this
> seam), so the failure is loud (a length-guard trip or a hang), not silent corruption. That is a
> property of the value range, not a designed-in guard: there is no magic or version byte on this seam.

**Session-control opcodes (host-presence, see [`../carplay/02_SESSION_LIFECYCLE.md`](../carplay/02_SESSION_LIFECYCLE.md)).**
CH_CTRL also carries the session-control opcodes that gate the projection lifecycle:
- `CT_SUBSCRIBE` (`0x10`, host→box, + ephemeral YAML config), `CT_STOP` (`0x11`), `CT_HEARTBEAT`
  (`0x12`), and `CT_SESSION_EVENT` (`0x13`, box→host, `SEV_HOST_PRESENT` `0x01` | `SEV_HOST_GONE` `0x02`).
- The box commits the SUBSCRIBE configuration before acknowledging host presence. Projection radios
  require that presence and a nonempty host configuration. An empty SUBSCRIBE remains available for
  diagnostic clients with radios idle.
- `CT_SESSION_EVENT` also mirrors *phone* presence on the box's phone-facing bus
  (`SEV_PHONE_PRESENT` `0x03` | `SEV_PHONE_ABSENT` `0x04`), so the app can show a truthful
  "waiting for phone" immediately.
- **`CT_STOP` ends the session immediately and completely** (since 2026-09-03). It is a session-end
  indicator: ocbmd takes the same `go_idle` teardown as a lost heartbeat. Presence drops to 0 on
  `/tmp/host_present` at once, the supervisor runs its full wireless teardown back to IDLE, and the
  phone disconnects. There is no warm-reuse grace. The only difference from heartbeat loss: `CT_STOP`
  does *not* send `SEV_HOST_GONE` back (the host has detached, and that frame would be the first thing
  the NEXT host reads).
- The `CT_SUBSCRIBE` that follows gets `SEV_HOST_PRESENT` immediately, but the box holds the *flag*
  raise until that GONE edge is `REARM_HOLD` (2 s) old, so a quit→relaunch inside one 1 Hz supervisor
  sample cannot hide the teardown from it.
- ocbmd tracks presence, runs a **10 s** heartbeat watchdog (`HEARTBEAT_GRACE`, **widened from 3 s**
  per audit QC #428: expiry is maximally destructive, and a macOS host can miss several ~1/s beats to
  App Nap or a brief USB stall without the session being dead), and mirrors presence to
  **`/tmp/host_present`**, the cross-process signal the supervisor reads to drive
  IDLE→projection→ARM / TEARDOWN.
- The config is held only for the session and **never persists**; only pairing persists (disk-backed
  PeerStore).

**SETTIME / clock sync (no RTC battery).** The CPC200-CCPA has no RTC backup battery, so its wall clock
is wrong at every boot, and CarPlay/AirPlay TLS pairing requires a valid clock. The box's
`sync_box_time.sh` (NTP) needs an internet route, which the shipped **OCBM-only** head-unit link does
not provide. `ocbm-host` therefore **pushes the host's wall clock over CH_CTRL right after HELLO** on
every connect, and the box applies it. This is the primary clock source for the deployed design; NTP
is a fallback for the rare connected case.

### Modes (a small, extensible state machine)

| Mode | Meaning |
|---|---|
| `PROJECTION` *(default)* | Full CarPlay path (committed model: box does pairing → forwards encrypted A/V + session key; app decrypts/decodes) |
| `CONSOLE` | Wire the accessory pipe straight to a root PTY; **no** MFi/radios/receiver. See [`../ops/01_RECOVERY.md`](../ops/01_RECOVERY.md) |
| `AIRPLAY` (`0x02`, 2026-11-12) | Plain AirPlay receiver instead of CarPlay (audio + screen mirroring, offline), on an AP whose SSID and passphrase the host supplies. Mutually exclusive with `PROJECTION`. Wire: *AirPlay-only mode* below; the AirPlay protocol itself: [02_AIRPLAY_ONLY_MODE.md](02_AIRPLAY_ONLY_MODE.md) |
| `FIRMWARE_UPDATE` *(future)* | Self-hosted flasher: push a new rootfs/`mtd2` over the same pipe. Like every OCBM update, it writes the complete set |
| `LOG_DUMP` / `FACTORY_TEST` *(future)* | Diagnostics |

Default is `PROJECTION`, so a stock/unknown host never lands in a shell by accident; only an OCBM host
explicitly requests `CONSOLE`. New modes are additions; nothing is rewritten.

### AirPlay-only mode (`MODE_AIRPLAY 0x02`, added 2026-11-12)

The box side is `box/airplayd` (the receiver), `tools/airplay_mode.sh` (AP + receiver up/down, installed as
`/script/airplay_mode.sh`) and `airplay_tick` in `tools/session_supervisor.sh`; the reference host is
`ocbm-host airplay`; a macOS test host that decodes and plays the tunnel is `host/MacHost/AirPlayTestHost/`
([../host/00_MACOS_HOST_APP.md](../host/00_MACOS_HOST_APP.md); verified live with a real iPhone 2026-11-12). Constants and the request codec are in `crates/ocbm-proto`
(`AirplayRequest`, `seam`).
**HEVC (commit 78867b3):** with the flag and a display above 1080p the phone sends HEVC; the tunnel is unchanged (opcode 0 and 1 are forwarded verbatim) and the host reads the codec from the opcode-1 body. Verified on the box with a synthetic HEVC sender; not yet with a real iPhone ([02_AIRPLAY_ONLY_MODE.md](02_AIRPLAY_ONLY_MODE.md) §3, §4.10).
**Bench status:** unit and loopback tests, and an end-to-end run on a CCPA with a synthetic sender (real
chip, real link, real media: 300/300 video frames and 864/864 audio packets decrypted on the host). With a
real iPhone (2026-11-12): through `ocbm-host airplay`, video 4421/4421 frames and audio 3355 + 115 packets
decrypted with 0 failures, ended by `TEARDOWN`, the box back in projection; through the macOS AirPlay Test
Host, mirroring (H.264 and type 96 audio) and Music-only (type 103) decoded and played live. Detail and the
numbers: [02_AIRPLAY_ONLY_MODE.md](02_AIRPLAY_ONLY_MODE.md) §3.

**Request.** `[CT_MODE_SELECT 0x03][MODE_AIRPLAY 0x02]` followed by TLVs `[tag u8][len u8][value]`, in any
order; an unknown tag is skipped, a known tag with a bad value refuses the whole request.

| Tag | Name | Value |
|---|---|---|
| `0x01` | `AIRPLAY_REQ_SSID` | **required.** The AP's SSID, verbatim: 1..32 bytes UTF-8, no control characters |
| `0x02` | `AIRPLAY_REQ_PSK` | **required.** The WPA2 passphrase: 8..63 printable ASCII (`0x20`..`0x7E`) |
| `0x03` | `AIRPLAY_REQ_NAME` | The advertised receiver name: 1..63 bytes UTF-8, no control characters. Absent = the SSID |
| `0x04` | `AIRPLAY_REQ_CHANNEL` | `[channel u8]`, 1..14 or 36..165. Absent or 0 = the box template's channel (36) |
| `0x05` | `AIRPLAY_REQ_DISPLAY` | exactly 5 bytes `[width u16 LE][height u16 LE][max_fps u8]`: the host panel the phone renders for (`/info` `displays[0]`). Width and height 320..7680, max_fps 1..120, else `MODE_ACK` status 1 (before commit 78867b3: 16..8192). Absent = 1920 x 1080 at 30, the measured configuration |
| `0x06` | `AIRPLAY_REQ_FLAGS` | `[flags u8]`, optional. Bit 0 `AIRPLAY_FLAG_HEVC` = advertise feature bit 42 (`SupportsScreenMultiCodec`): with a display larger than 1080p the iPhone then mirrors in HEVC (opcode-1 body = an `hvc1` sample entry carrying `hvcC`), otherwise H.264. The box reads the first byte only, ignores unknown bits (a host sends them as 0) and treats an empty value as 0. A request without the TLV is byte-identical to the layout before it existed |

Example (SSID `My AP`, passphrase `password1`, name `Car`, channel 36, 1280 x 720 at 60):
`03 02 | 01 05 "My AP" | 02 09 "password1" | 03 03 "Car" | 04 01 24 | 05 05 00 05 D0 02 3C`. The same with 3840 x 2160 at 60 and HEVC ends `05 05 00 0F 70 08 3C | 06 01 01`.

**Lifecycle.**
- The box answers `CT_MODE_ACK [0x02][status]`, then `CT_AIRPLAY_STATE` (first `ap=STARTING`). With
  `MODE_ACK_OK` it ends any projection session exactly as `CT_STOP` would (the host sees `SEV_HOST_GONE`;
  per-session state such as `CT_LOG_CTL` resets, so arm logs after the ack), stops carplayd, iap2d and btd,
  raises the AP through the radio seam with exactly the requested SSID and passphrase, and starts `airplayd`.
  `ap=UP session=WAITING` means the receiver is advertised (`_airplay._tcp`) and a phone may join the AP.
  Measured on a CCPA: 6 s from request to `ap=UP`.
- **Heartbeat.** The host sends `CT_HEARTBEAT` about once a second, as in projection. No heartbeat for
  10 s (`HEARTBEAT_GRACE`) leaves the mode. There is no `CT_SUBSCRIBE` in this mode and `/tmp/host_present`
  stays 0.
- **Leaving.** `CT_MODE_SELECT [MODE_PROJECTION]` (acked), `CT_STOP`, a `CT_SUBSCRIBE` (projection wins: the
  mode is left first), heartbeat loss, or an ocbmd restart. The receiver sends its mDNS goodbye, the AP goes
  down, `/etc/hostapd.conf` is put back as it was, and the host gets `CT_AIRPLAY_STATE 00 00 00`.
- A second `MODE_SELECT AIRPLAY` replaces the first: AP and receiver come down and up with the new values.
- A `HELLO` from a new host does not end the mode: the ACK says `active_mode = AIRPLAY` with the two state
  bytes, and that host has one grace period to start beating or select another mode.
- `MGMT_INFO` carries `"mode":"projection"|"console"|"airplay"` and `"airplay":{"active":true,"ap":…,
  "session":…,"last_end":…,"ssid":…,"name":…,"hevc":bool,"display":"WxH@F"}` (a missing `hevc`/`display` key means an older `ocbmd`; the state names above; `{"active":false,"supported":bool}`
  outside the mode). The passphrase is in neither, nor in any log.

**The tunnel.** `airplayd` terminates only the control side (pairing, MFi `auth-setup` through the on-board
coprocessor, RTSP). Media crosses OCBM still encrypted, on the existing lanes with the existing seam
messages (*Media transport* below); the box decrypts nothing. What is specific to this mode:

| AirPlay stream | Lane | Key in the key message | Notes |
|---|---|---|---|
| type 110, screen (TCP) | `CH_VIDEO` | HKDF-SHA512(pairing secret, `"DataStream-Salt"` + scid, `"DataStream-Output-Encryption-Key"`), derived on the box | One frame message per screen frame, every opcode. `seq` = the number of opcode-0 frames before it on this data connection: the nonce counter. Opcode 1 (plaintext avcC, once at stream start) and opcode 5 (plaintext statistics) carry the current `seq` and do not advance it |
| type 96, realtime audio (UDP) | `CH_MEDIA_AUDIO` | the same HKDF rule with this stream's scid | `SEAM_PKT` = the datagram verbatim. **The box forwards the first copy of each RTP sequence number** (the phone sends every packet three times; window of 64) |
| type 103, buffered audio (TCP) | `CH_MEDIA_AUDIO` | `shk` from the stream's SETUP, verbatim | `SEAM_PKT` = one packet without its `u16` length prefix: `[RTP 12][ciphertext][tag 16][nonce 8]`, RTP sequence in bytes 1..4 (24 bits). The phone sends ahead of real time (up to the 8 MiB `audioBufferSize`) |

- The pairing secret never leaves the box: the host gets per-stream 32-byte keys only. scid = the SETUP's
  `streamConnectionID` as an unsigned 64-bit value.
- **A new key at every SETUP.** Each stream SETUP is a new scid and a new `SEAM_KEY` (audio: followed by
  `SEAM_FORMAT`) before its first packet. A type-96 stream can end and a new one start mid-session; a
  mirroring session can start without audio. On the video lane a key message also marks a new data
  connection: restart the decoder state and expect `seq` from 0.
- `SEAM_FORMAT` for these streams: `codec` 1 (AAC-LC) for SETUP `ct 4`, 2 for `ct 8`, 0 for `ct 1`, else
  `SEAM_CODEC_UNKNOWN 255`; `rate` = SETUP `sr` (44100 when absent, as type 103 names none); `ch` 2; `bits` 0;
  `audio_type` 0. The payload after decrypt is one **raw AAC access unit** (no ADTS); a 0-byte unit occurs.
- Host decrypt (verified rules, `host/ocbm-host/src/airplay.rs`): video opcode 0 = ChaCha20-Poly1305, nonce
  `00 00 00 00 ‖ seq u64 LE` from the wire, AAD = the 128-byte header, body = ciphertext ‖ tag, plaintext =
  length-prefixed NAL units (length size from the avcC). Audio = nonce `00 00 00 00 ‖` the packet's last 8
  bytes, AAD = RTP bytes 4..12, ciphertext ‖ tag = bytes 12..len-8.
- **Seam reconnects.** `airplayd` keeps one connection per lane. When it has to reconnect (ocbmd restarted),
  the first frame carries `F_NEW_SOURCE` and the seam starts with every live stream's key, format and the
  last avcC frame again, so a host is never left keyless. Video frames are not replayed.
- **Flow control.** `CH_VIDEO` is lossless: ocbmd stops reading the seam while the host is behind, airplayd
  blocks, and the phone's TCP slows its encoder. `CH_MEDIA_AUDIO` is not gated: a host that falls 1 MiB
  behind loses whole OCBM frames (resync on `SEAM_MAGIC`).

**Events** ride `CH_METADATA` as `META_JSON` objects `{"kind":"airplay","ev":…}`, plus `META_ARTWORK`
(`[0x00][JPEG]`) for cover art. Integers are exact and may exceed 2^53 (scid, clock ids): parse them as
unsigned 64-bit. The lanes are queued separately from `CH_METADATA`, so key both by scid and accept either
arriving first; a lane alone is enough to decrypt and decode.

| `ev` | Members | Sent when |
|---|---|---|
| `session` | `state` (`waiting`/`connected`/`streaming`), `reason` (`none`/`teardown`/`peer-closed`/`error`) | the session state changes (the same values as `CT_AIRPLAY_STATE`) |
| `sender` | `name`, `model`, `osName`, `osVersion`, `deviceID`, `timing` (`NTP` = mirroring / `PTP` = audio), `mirroring` (bool), `address` | the session SETUP |
| `stream` | `state:"start"`, `lane` (`video`/`audio`), `scid`, `setup` (the stream SETUP's scalar keys as sent: `type`, `ct`, `audioFormat`, `spf`, `sr`, `latencyMs`, `latencyMin`, `latencyMax`, `redundantAudio`, … never key material) | a stream SETUP, before its reply |
| `stream` | `state:"stop"`, `type`, `scid`, `reason` (`teardown`/`session teardown`/`session end`), `messages`, `bytes`, `dropped` | the stream's TEARDOWN or the session's end |
| `stream` | `state:"unsupported"`, `setup` | a stream type other than 110/96/103 was requested (not tunnelled) |
| `volume` | `db` (0 = full, -30 = slider at 0, -144 = mute) | `SET_PARAMETER volume` |
| `progress` | `start`, `current`, `end` (RTP times) | `SET_PARAMETER progress` |
| `track` | `title`, `artist`, `album`, `genre`, `durationMs` (those present) | DMAP track info |
| `artwork` | `bytes` (0 = cleared) | cover art; the JPEG follows as `META_ARTWORK` |
| `anchor` | the `SETRATEANCHORTIME` plist's scalars (`rate`, `rtpTime`, `networkTimeSecs`, `networkTimeFrac`, `networkTimeTimelineID`) | buffered-audio playout anchor |
| `flush` | the `FLUSHBUFFERED` plist's scalars (`flushUntilSeq`, `flushUntilTS`, …) | buffered-audio flush |
| `sync` | `type` 96, `scid`, `first`, `rtpPlay`, `netSecs`, `netFrac`, `rtpNow` (the 20-byte control-port packet's fields) | about once a second per type-96 stream |

Not in this version: host→box volume or remote control, NTP/PTP clock samples (the box binds the ports and
answers nothing), a keyframe request (AirPlay mirroring sent one IDR per session in the measurements).

## Channels (v1)

| Id | Channel | Payload | Model |
|---|---|---|---|
| `0x0000` | CTRL | handshake / caps / session lifecycle / box→host status (the `CT_*` table above; **no stream open** — see §Self-describing streams) | all |
| `0x0001` | MFI | `[op u8][plen u16 BE][payload]` (verbatim bridge frame) | all |
| `0x0002` | CONSOLE | raw PTY byte stream (root shell) | rescue |
| `0x0010` | IP | `[type u8][conn_id u16 LE][data]` stream-mux (userspace L3/L4 relay) — **diagnostic/utility** | — |
| `0x0011` | FILE | `[type u8][…]` — verified host↔box file push / pull (manual single-file transfer; not an OCBM install/update path) | all |
| `0x0012` | ETH | one raw L2 ethernet frame bridged from a box netdev — **diagnostic** | — |
| `0x0020` | VIDEO | box→host: main-screen video stream (key handoff + forward-encrypted frames; box seam `:9001`) | projection |
| `0x0021` | MEDIA_AUDIO | box→host: media-audio streams (box seam `:9002`) | projection |
| `0x0022` | ALT_AUDIO | box→host: voice-sink streams — telephony / speechRecognition / alert / default (box seam `:9003`, same seam framing as media) | projection |
| `0x0023` | METADATA | box→host: session metadata, **plaintext** (box seam `:9004`; `[u32 BE "META"][u32 BE len][marker][payload]` v2 — the magic lets the host resync after a truncated frame, audit Fix #17 — with `META_CMD 0x01` (the phone's `/command` plists; the phone's RTSP `FLUSH` also arrives here as a `flushAudio` command, docs/carplay/06_AV_PIPELINE.md §4) / `META_JSON 0x02` (`kind` values include `iapStart` / `iapStop` / `iapTxResult` / `iapIdentified`, docs/carplay/05_METADATA_AND_CONTROLS.md §5.9, and `sessionState`, same doc §4.2) / `META_ARTWORK 0x03` / `META_CORNERMASK 0x04` `[u32 BE display_width_px][PNG]`, iOS's own `topLeftCornerMask`, docs/carplay/06_AV_PIPELINE.md) | projection |
| `0x0024` | ALT_VIDEO | box→host: the ALT / navigation (instrument-cluster) screen stream, decoded host-side on a **dedicated** decoder (box seam `:9005`) | projection |
| `0x0030` | INPUT | host→box: **binary `INPUT_*` sub-frames** — `INPUT_TOUCH 0x01` (normalized u16 coords) / `INPUT_KEYFRAME 0x02` / `INPUT_MEDIA_BTN 0x03` (Consumer-Control HID uid 2) / `INPUT_COMMAND 0x04` / `INPUT_NAV 0x05` (D-Pad HID uid 3, `NAV_*`) / `INPUT_KEYFRAME_ALT 0x06` (re-IDRs the ALT/cluster stream **specifically**; a bare `INPUT_KEYFRAME` only re-IDRs main) / `INPUT_KNOB 0x07` (Knob HID uid 4) / `INPUT_TELEPHONY 0x08` (Telephony HID) / `INPUT_PLAYOUT 0x09` (`[0x09][scid u64 LE][sampleTime u32 LE]`, 13 B, host audio playout position, not a HID event; use: docs/carplay/02_SESSION_LIFECYCLE.md §8). `INPUT_COMMAND`'s payload is the `CMD_*` set — `CMD_REQUEST_UI 0x01`, `CMD_REQUEST_SIRI 0x02` *(deprecated, iOS ignores it)*, `CMD_SIRI_DOWN 0x03` / `CMD_SIRI_UP 0x04`, `CMD_NAV_START 0x05` / `CMD_NAV_STOP 0x06` / `CMD_NAV_CARD 0x07` / `CMD_NAV_APP 0x0A`, `CMD_LIMITED_UI_ON 0x08` / `CMD_LIMITED_UI_OFF 0x09`, `CMD_NAV_APPEARANCE 0x0B`, `CMD_NAV_ZOOM_IN 0x0C` / `CMD_NAV_ZOOM_OUT 0x0D`, `CMD_UI_APPEARANCE 0x0E` / `CMD_MAP_APPEARANCE 0x0F` / `CMD_NIGHT_MODE 0x10`, `CMD_VIEW_AREA 0x11` (`[cmd][index]` → `updateViewArea` for the MAIN display, refused if `/info` never declared the index; 2026-09-07). ocbmd relays every sub-frame opaquely to carplayd; carplayd taps the iPhone HID devices for touch/media/nav/knob/telephony, dispatches `INPUT_COMMAND` as an AirPlay `/command`, records `INPUT_PLAYOUT` for `/feedback`, and turns `INPUT_KEYFRAME` / `INPUT_KEYFRAME_ALT` into a `forceKeyFrame` on the event channel (main / `VideoStream.Alt1`). Constants are authoritative in `crates/ocbm-proto/src/lib.rs` | all |
| `0x0031` | MIC | host→box: mic uplink in the CT_UPLINK-negotiated format; ocbmd relays to carplayd's mic-ingest seam → RTP uplink to the iPhone | projection |
| `0x0032` | IAP_TX | host→box: one host-authored iAP2 accessory message, `[msg id u16 BE][TLV body]` (`iap_tx_encode` / `iap_tx_decode`). Relay, gate, result records: docs/carplay/05_METADATA_AND_CONTROLS.md §5.9 | projection |
| `0x0033` | DATASTREAM | box↔host: relayed CarPlay DataStreams (SETUP stream type 130) of the client types the app lists in the pushed `data_streams.relay`. ocbmd is a byte pipe (box seam `:9118`, `receiver::ds_relay`); endpoint framing `[u32 BE "DSTR"][u32 BE len][msg]` carrying the `DS_*` messages below. Rides **out_hi** | projection |
| `0x0040` | MGMT | box management, request/response (the app's adapter/management tab): host→box `MGMT_GET_INFO 0x01` / `MGMT_REBOOT 0x02` / `MGMT_FORGET_ALL 0x03` / `MGMT_FORGET_DEVICE 0x04` / `MGMT_RESTART_WIRELESS 0x05` / `MGMT_ENTER_NCM 0x06` (added 2026-09-03: box arms the persistent `/script/ncm_only` flag, drops any `/script/ocbm_trial` dead-man, ACKs, reboots into NCM maintenance mode; sticky — return over ssh with `rm /script/ncm_only; reboot`. Reachable from the app's adapter/management tab (confirmed) and from `open -a <carlink_macOS.app> carlink://box/enter-ncm` while the app holds the USB interface (the `-a` form is required for a bundle in a build directory: LaunchServices does not bind the `carlink` scheme for it, so a bare `open carlink://…` fails with kLSApplicationNotFoundErr). A box with no writable `/script` (the CCPA mainline baseline, the C2Air) runs the launcher's `OCBM_ENTER_NCM_CMD` instead: on the CCPA baseline it persists `usb-mode default ncm`, undone with `usb-mode default ocbm`); box→host `MGMT_INFO 0x81` / `MGMT_ACK 0x82` | all |
| `0x0041` | RTSP | box↔host: the **app-driven SETUP relay** (box seam `:9106`, `receiver::relay`). ocbmd is a dumb byte pipe; the endpoint framing is `[u32 BE "RTSP"][u32 BE len][msg]` (len ≤ 512 KiB, magic-resync) carrying the `RS_*` messages below. Rides **out_hi** with the control plane (timing-critical pair/SETUP/RECORD phase) | projection |
| `0x0042` | LOG | **box→host only:** the box's own logs, streamed live. Payload = one or more back-to-back entries, `[source u8][flags u8][seq u16 LE][unix_ms u64 LE][len u16 LE][text]`, packed up to a 4096 B payload per frame. Off until the host sends `CT_LOG_CTL`. See below | all |
| `0x00FF` | ECHO | benchmark echo / CT_SRC flood target | all |
| `0x0FFF` | DISCARD | box parses + drops silently (uplink benchmark sink) | all |
| `0xF000–0xFFFF` | reserved: **experimental / vendor** | — | — |

### Host-encoded wireless CarPlay microphone uplink (C2Air trial)

For box-owned wireless CarPlay, AAC-ELD encoding moves to the host; the iPhone-facing RTP, encryption
and socket state stay on the box. The existing PCM `CH_MIC` contract remains the compatibility path.
Wired PCM and Android Auto HFP keep their existing formats.

**Enabling.**
- C2Air: the launcher enables `CAP_MIC_HOST_ELD` (`0x00000100`).
- i.MX6ULL CCPA on the mainline baseline: the overlay launchers enable the capability only when
  `/run/persist/ocbm/mic-host-eld` exists. In NCM, create that file, run `persist save`, and reboot into
  OCBM. To return to box-side encoding, remove the file, save, and reboot.
- The `carplayd` in the CCPA's OCBM set must be built with `carplayd/mic-uplink-eld` (its default feature)
  for the FDK fallback.
- **Required of every projection host (owner rule, 2026-11-30):** state the top-level `mic_host_eld`
  setting in each `CT_SUBSCRIBE`, exactly once. Leaving it out is not allowed.
  - `false`: the host sends PCM and the box encodes AAC-ELD with its own encoder.
  - `true`: the host takes over encoding and must ship its own AAC-ELD encoder that produces exactly
    16 kHz mono, 480 samples per access unit, ASC `f8 f0 30 00`. It may send `true` only after verifying
    that encoder, and only on a box advertising `CAP_MIC_HOST_ELD`. Android's built-in encoder does not
    qualify: it only makes 512-sample frames (ASC `f8 f0 20 00`, measured 2026-11-30). Rust hosts build the payload with
  `ocbm_proto::subscribe_payload`; the macOS app writes it in `OCBMClient`, the Android app in
  `OcbmClient.withMicHostEldOff`. `gm_ccpa` is exempt: it uses the adapter only for Bluetooth pairing,
  and its CarPlay session and mic never pass through the adapter.
- Tested: the macOS app with its "Encode mic on this Mac" setting off (`mic_host_eld: false`), C2Air
  encoding, Siri answered (2026-11-30). The Android app in the AAOS emulator sending
  `mic_host_eld: false`, C2Air encoding, Siri answered (2026-11-30).

**Negotiation.** The box selects host encoding for negotiated wireless type-100 AAC-ELD at 16 kHz mono
and requests 480 samples per access unit. The Mac probes hardware, then software, for that exact
profile, including 48 kbps and the no-SBR AudioSpecificConfig `f8 f0 30 00`. The tested Mac exposed
Apple's software encoder.

**Frame format.** Each encoded `CH_MIC` payload is a nonzero generation (little-endian `u32`) followed
by one raw AAC-ELD access unit of 1–1024 bytes. The box checks the generation against the active
encoded gate and advances the iPhone-facing RTP timestamp by 480 samples per unit. Encoded frames carry
OCBM frame flag `0x10` (`MIC_FLAG_HOST_ELD`); debug fixture frames also carry `0x20` (`MIC_FLAG_SYNTHETIC`). These flags keep queued encoded data out of a
legacy PCM or mSBC gate.

**Test record.**
- C2Air, 2026-11-28: the Mac sent a synthetic weather question at a nominal 30 ms cadence. Host and box
  captures contained 63 identical AAC-ELD access units in order, with no sequence or timestamp gaps.
  Decoded audio correlated 0.99975 with the input after aligning 15 ms of codec delay. Siri spoke the
  weather. After the Enhanced Siri experiment was rolled back, the rebuilt `carplayd` and `ocbmd`
  matched the restored C2Air binaries byte for byte; the repeat run again carried all 63 access units
  unchanged, with zero RTP sequence or timestamp discontinuities, and CarPlay returned to live
  microphone mode on the existing pairing. The fixture bypassed live capture and conversion.
- i.MX6ULL CCPA with IW416 radios, 2026-11-28, hardware MFi: both encoder-selection checks passed.
  Marker absent: Siri opened a 16 kHz PCM gate and the on-box FDK encoder sent AAC-ELD RTP. Marker
  present: the Mac encoded the weather fixture and the CCPA sent all 63 access units byte for byte with
  zero RTP sequence or timestamp gaps; Siri answered correctly; decoded audio correlated 0.99975 with
  the original after aligning 15 ms of codec delay.
- Unverified: live microphone / speech clarity; the second CCPA.

**Next.** Verify Siri and calls on C2Air before enabling the new path on CCPA. Compare first mic packet,
gaps, voice latency and box CPU. Cover permission denial, teardown and reconnect, and independently
verify old hosts and boxes with the legacy contract.

`gm_ccpa` already runs its CarPlay receiver and AAC-ELD encoder on the head unit through JNI; its local
PCM seam can remain. Keep encoder behaviour and test vectors shared where practical. See
[GM microphone uplink](../../host/gm_ccpa/docs/13_AUDIO_ROUTING.md#4-microphone-uplink).

### Proposed MGMT verbs — NOT assigned (2026-09-25)

Two verbs the Android host's Settings controls are waiting on. **No id is assigned and none may be
put on the wire until the box implements them**; the app hooks are capability-gated
(`OcbmClient.supportsPhoneDisconnect`, false on every box today). Problem, evidence and acceptance
tests: [../ops/04_OPEN_ITEMS.md](../ops/04_OPEN_ITEMS.md), "Host-app controls waiting on box verbs".

| Proposed | Direction | Payload | Semantics |
|---|---|---|---|
| `MGMT_DISCONNECT_PHONE` | host→box | *(none)* | Transport-aware. Wired: end the CarPlay session and soft-detach / re-attach the phone-facing USB gadget so iOS sees an unplug. Wireless: drop that phone's BT ACL + Wi-Fi session WITHOUT restarting the stack (not `wireless_down`). Both: a reconnect hold-off window, then `MGMT_ACK` 0/1. Advertised by a new `CAP_*` bit in `HELLO_ACK` so a host can enable its button. |
| `MGMT_CONNECT_DEVICE` | host→box | `[ascii MAC "AA:BB:.."]` | Relay to btd's control port `{"cmd":"connect","address":…}` (`crates/vendor/wireless/src/control.rs`, already implemented there, next to the `pair_answer` verb `CT_PAIR_CONFIRM` relays); `MGMT_ACK` 1 when the MAC is not bonded. |

### Media transport — committed model (encrypted forward + session-key handoff) — VALIDATED

In the committed architecture the box does the AirPlay **pairing** and derives the ChaCha20 keys, then
forwards the **encrypted** media untouched and hands the app the **ephemeral session key**; the app
decrypts + decodes. So the media that crosses OCBM is **ciphertext**, not decoded typed streams.

**Implemented + hardware-validated (2026-07-10; four lanes since).** Two VIDEO lanes — **`0x0020`
CH_VIDEO** (main, box seam `:9001`) and **`0x0024` CH_ALT_VIDEO** (cluster, `:9005`) — and two AUDIO
lanes — **`0x0021` CH_MEDIA_AUDIO** (`:9002`) and **`0x0022` CH_ALT_AUDIO** (voice, `:9003`). Each lane
is a byte stream of length-prefixed messages. The video and audio families share the `SEAV` envelope
(audio since 2026-09-03) but define different messages, and the audio lanes have a pre-magic legacy
form; a host must implement both.

**ocbmd does not preserve message boundaries.** It reads up to 64 KiB off the box seam and emits it as
one OCBM frame with `F_SOM|F_EOM` always set and the daemon-global `seq`. On the media channels the
OCBM flags and seq therefore say nothing about seam messages: reassemble by the seam length prefix
across frames (a 4K IDR is ONE message of several MB spanning many frames), and never cap a message at
`MAX_PAYLOAD`.

**Video lanes** (`receiver::session::forward_screen2`). Envelope
`[u32 BE len][SEAM_MAGIC "SEAV" 4B][marker u8]…`, `len` counting every byte after itself (magic
included). Two messages:
- key   — `[len=45]["SEAV"][0x00][key.output 32B][scid u64 LE]`
- frame — `[len=141+body]["SEAV"][0x01][seq u64 LE][hdr 128B][body]`

`hdr` is the plaintext `AirPlayScreenHeader`: `bodySize u32 LE @0`, `opcode u8 @4`, sync-sample
(keyframe) flag `hdr[5] & 0x10`. **opcode 1 = VideoConfig — `body` is plaintext avcC/hvcC: do not
decrypt it and do not advance the counter.** (In plain AirPlay mirroring the phone also sends opcode 5, a
plaintext binary-plist statistics message about once per second; it is not encrypted and does not advance
the counter either: [02_AIRPLAY_ONLY_MODE.md](02_AIRPLAY_ONLY_MODE.md) §4.6, 2026-11-12.) opcode 0 = VideoFrame: nonce = `[0,0,0,0]‖seq_le64`
**taken from the wire `seq` field**, AAD = the whole 128-B `hdr`, ciphertext‖tag = `body`. `seq` is the
iPhone's own per-VideoFrame nonce counter and advances on opcode-0 messages only; the box advances it
even for cluster frames it gates away, so **a host that increments a local counter instead of reading
`seq` desyncs permanently at the first gap and fails every Poly1305 tag thereafter** (the `ocbm-host`
#678 fix). A `seq` jump is the loss signal — resync the counter from it and request a keyframe.
An opcode-0 body of 1..15 bytes (shorter than the 16-byte Poly1305 tag, so not AEAD output) is not
forwarded and does not advance `seq`; the on-box decrypt path (`OCBM_FWD_ENC=0`) skips it without advancing
its counter (`receiver::session::classify_screen_frame`). The key message is re-sent on the open connection
after a host re-subscribe: docs/carplay/06_AV_PIPELINE.md §2.
`SEAM_MAGIC` is these lanes' only resync marker: on a torn message, scan forward for it and re-align on
`magic − 4`.

**Audio lanes** (seam framing v2). Envelope `[u32 BE len][SEAM_MAGIC "SEAV" 4B][marker u8]…`: the
SAME envelope as the video lanes, `len` counting the magic. Every message is scid-tagged so concurrent
streams sharing the voice sink (telephony + alert) cannot clobber each other. The markers,
`SEAM_MAGIC`, the `SEAM_CODEC_*` values and the `META_*` markers are constants in `crates/ocbm-proto`
(since 2026-11-12), and `ocbm_proto::seam` builds and parses every message below.
- `SEAM_KEY    0x00` — `[len=45]["SEAV"][0x00][key.output 32B][scid u64 LE]`  *(scid TRAILS the key here)*
- `SEAM_PKT    0x01` — `[len=13+pkt]["SEAV"][0x01][scid u64 LE][raw encrypted RTP datagram]`
- `SEAM_FORMAT 0x02` — `[len=21]["SEAV"][0x02][scid u64 LE][codec u8][rate u32 LE][ch u8][bits u8][audio_type u8]`
  (codec 0 PCM · 1 AAC-LC · 2 AAC-ELD · 3 reserved (Opus, not supported: docs/carplay/06_AV_PIPELINE.md "Codec vocabulary") · 4 mSBC; `bits` 16 for PCM else 0; audio_type 0 media ·
  1 telephony · 2 speechRecognition · 3 alert · 4 default · 5 compatibility — the PCM media
  fallback, split out of 4 so a consumer cannot misroute it by format alone; same values as the
  `:9003` `atype` table above)
- `SEAM_PKT_PLAIN 0x03` — `[len=13+pcm]["SEAV"][0x03][scid u64 LE][payload]` — an **UNENCRYPTED**
  access unit: no RTP header, no tag, no nonce, and **no `SEAM_KEY` is ever sent for that scid**.
  Added 2026-09-03 for the Android Auto **telephony** lane.
  - **Narrowband.** The call's audio reaches the box over Bluetooth HFP/SCO (CVSD, 8 kHz mono S16LE),
    where there is no AirPlay stream to encrypt it with. The box forwards 320 B (= 160 samples = 20 ms)
    per frame verbatim on `CH_ALT_AUDIO` after a `SEAM_FORMAT` of
    `codec 0 PCM, rate 8000, ch 1, bits 16, audio_type 1`. The payload is **little-endian**
    (Android-native), unlike the big-endian PCM inside the CarPlay RTP; a host that byte-swaps it plays
    full-scale white noise. A `SEAM_PKT_PLAIN` arriving before its `SEAM_FORMAT` is dropped (the rate is
    unknowable) and counted; the host must not run the RFC 2198 demux over it. Uplink for the same call
    is the existing mic path: the box's `CT_UPLINK` gate asks for `uplink on 8000 1` and the host
    answers with S16LE 8 kHz mono on `CH_MIC` in 20 ms (320 B) frames.
  - **Wideband (codec 4 mSBC), added 2026-09-04 behind the box lever `BT_HFP_WBS` / `/tmp/hfp_wbs`.**
    When the AG negotiates mSBC the controller stops decoding, and the box forwards each transparent
    eSCO read VERBATIM as one `SEAM_PKT_PLAIN` (no 320 B aggregation, H2 headers untouched) under a
    `SEAM_FORMAT` of `codec 4, rate 16000, ch 1, bits 16, audio_type 1`, where `rate`/`bits` describe
    the DECODED audio and the payload is a bitstream. The host resynchronises on the H2 header
    (`0x01` then `0x08`/`0x38`/`0xC8`/`0xF8`), never on message length, and must drop the stream rather
    than play it if it cannot decode mSBC. The gate then reads `uplink on 16000 1 msbc` → `CT_UPLINK`
    codec 4, and the host returns whole 60 B packets (H2 + 57 B frame + 1 pad) on `CH_MIC`; the box
    writes them to the SCO socket unmodified and SKIPS a write it has no whole packet for.
  - **Box producer:** `crates/vendor/wireless/src/sco_audio.rs`. It connects to ocbmd's voice seam
    `:9003` when the phone opens SCO and uses a FIXED scid `0x4846_5053_434F_0001` (ASCII `HFPSCO` +
    an ordinal), because there is exactly one SCO channel at a time; a scid in a host log therefore
    names its own origin. The uplink half needs no ocbmd change: ocbmd's `CH_MIC` relay already
    connects to `127.0.0.1:9112`, and during an Android Auto session (when carplayd is not running)
    `btd` listens there itself and speaks carplayd's protocol verbatim.
  - **Scope.** The lane is owner-gated box-side to a wired- or wireless-AA projection owner
    (`sco_audio.rs`'s `:9112` serve check). It never carries CarPlay call audio, which stays inside
    the AirPlay session end to end.

  **Client status, 2026-09-18 (CarlinkAndroid `:app`; box side unchanged):** `AudioSeam.kt` handles
  `SEAM_PKT_PLAIN` for this lane: narrowband passthrough plus a ported mSBC decoder/encoder
  (`telephony/Msbc.kt`, `telephony/MsbcFramer.kt`, resynchronising on the H2 header, never on message
  length, and dropping rather than rendering an undecodable stream). The voice router carries the codec
  through instead of assuming AAC-ELD for every voice stream. **Test-green only** (JVM unit tests,
  `AudioSeamPlainTest.kt`), **not yet hardware-verified**: no phone call has exercised it. See
  `host/CarlinkAndroid/docs/av-matrix.md` "CarPlay audio routing in the app" (codec dispatch) and "Microphone uplink".

The datagram is the iPhone's packet verbatim: `[12B RTP hdr][ciphertext][16B tag][8B nonce]`. Nonce =
`[0,0,0,0]‖pkt[len-8..]`, AAD = `pkt[4..12]` (ts‖ssrc), ciphertext‖tag = `pkt[12..len-8]`. **This lane
has no sequence and no counter** — the nonce rides every packet.

**Audio-lane `SEAM_MAGIC` (since 2026-09-03).** Before 2026-09-03 the audio lanes had no magic, and a
torn seam could re-frame only by length plausibility. That failed on re-SETUP: ocbmd replaces a seam
producer without draining the old one, so the host's reassembly could still hold a partial message when
the new producer's `SEAM_KEY` landed mid-message, desyncing the lane for the rest of the session.
Device-proven: 18 bogus `received audio key (scid=…)` lines, an `audio format … 1469658167Hz 232ch`,
and no media audio on 3 of 4 streams. The fix is the magic above
(`receiver::session::seam_audio_key_msg` / `seam_audio_format_msg`, the `SEAM_PKT` write in the audio
thread) plus `F_NEW_SOURCE` (see §Envelope) telling the host to drop the stale partial before
appending. A host must accept a **pre-magic box build** by falling back to the legacy
`[u32 BE len][marker]` parse when the magic is absent on the first message of a seam buffer (macOS
`OCBMAVDecrypt.nextAudioMessage`, Android `AudioSeam.drain`).

Multibyte fields: seam length prefixes are **big-endian**; every other seam field (`seq`, `scid`,
`rate`, the screen header's `bodySize`) is **little-endian**.

The key handoff is **not one-shot**: the video lanes re-hand it on every seam (re)connect, the audio
lanes whenever a sink write fails (re-sending `SEAM_FORMAT` with it), so a late-joining or reconnecting
host consumer is never left keyless or format-blind. The trigger is the **box-local seam socket**, not
the OCBM channel: ocbmd holds its accepted seam across a host detach, so a host re-attaching to a
still-running session depends on the presence teardown/re-arm, not on a fresh hand. A Rust debug
receiver (`ocbm-host avdec`) validated the model live (hundreds of video frames + thousands of audio
packets, **0 auth failures**) on CH_VIDEO and both audio lanes; CH_ALT_VIDEO is exercised by the macOS
host only.

**All of the above is the `OCBM_FWD_ENC` (default-on) wire.** With `OCBM_FWD_ENC=0` the box decrypts
on-box and none of it applies: the video seam carries `[u32 BE len][Annex-B]` with no magic, marker, key
or seq, and the audio seams carry the legacy `:9002` bare-ADTS / `:9003` 11-byte-tag framing described
above. The two are wire-incompatible with no discriminator on the wire.
The relayed-RTSP channel now exists — **`0x0041` CH_RTSP**, below; media-port coordination stays an
open design item (see `../ops/04_OPEN_ITEMS.md` §Open design items).

### RTSP channel (`0x0041`) — app-driven SETUP relay (plan P1)

The box runs its unmodified `AvSession` first (**pre-bind + oracle**: every side effect happens
box-side and the local response doubles as the report), then relays the decrypted request *plus that
local response* to the host, which authors the response the phone actually sees. Any relay failure
(timeout 3 s / `RS_ERR` / non-200 / seam death) falls back to the in-hand local response — sticky for
the rest of that phone connection. The relay runs on both transports (wireless since 2026-08-10); the
host preserves the box-only `iAPChannel`/`sessionManagement` tokens that only the
wireless arm emits.

ocbmd chunks the `:9106` seam bytes into ≤64 KiB OCBM frames both ways; **all message framing is
endpoint-to-endpoint** (carplayd ↔ host app): `[u32 BE 0x52545350 "RTSP"][u32 BE len][msg]`, receiver
resyncs by magic scan. Messages share the header `[op u8][conn u32 LE][cseq u32 LE]`; `conn` is
monotonic per carplayd process (hijack ⇒ new conn, and the serve FIFO guarantees `RS_CLOSE(old)`
precedes `RS_OPEN(new)`), the host drops messages for a non-current conn. Constants are authoritative
in `receiver::relay` and mirrored in `ocbm-proto`/Swift (the META_* pattern).

| Op | Message | Direction | Payload after the common header |
|---|---|---|---|
| `0x01` | RS_OPEN | box→host | `[ver=1][flags b0=wireless][cfg_crc u32 LE][ctx_len u32 LE][ctx bplist {peer, displayWidth, displayHeight}]` — `cfg_crc` = crc32 of the YAML this connection's `/info` was built from (0 = built-in default); host compares vs what it pushed at SUBSCRIBE |
| `0x02` | RS_REQ | box→host | `[route u8][flags b0=NOTIFY][local_len u32 LE][local-resp bplist][req bplist]` — routes: 1 = SETUP, 2 = RECORD, 3 = TEARDOWN (always NOTIFY); 4–7 reserved. Phase 1 vs 2 SETUP is distinguished by the `streams` key, same as the box |
| `0x03` | RS_RESP | host→box | `[status u16 LE][response body]` — non-200 = host-reject → local fallback (v1) |
| `0x04` | RS_CLOSE | box→host | `[reason u8]` — 0 eof · 1 hijack · 2 error · 3 reset |
| `0x05` | RS_ERR | host→box | `[code u8]` — box falls back to its local response |

Harness: `ocbm-host setup-relay [vid pid] [secs] <cfg.yaml> [--author] [--mute-once]`. Default is
Stage-0 transparency: it echoes every local response verbatim. `--author` is Stage 1 (plan P2): author
each response host-side and diff it against the box's local one. `--mute-once` deliberately DROPS the
first `RS_REQ` (authors and sends nothing) to exercise the box's 3 s timeout → sticky-local fallback.
The YAML must set `accessoryConfig.appDrivenSetup: true`, see `tools/setup_relay_cfg.yaml`.

### DATASTREAM channel (`0x0033`) — relayed type-130 DataStreams

For each type-130 stream whose `clientTypeUUID` is in the pushed `data_streams.relay`
(`docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §What's applied vs parse-only), carplayd decrypts the phone's RemoteControlSession
messages and passes the envelope fields and the payload to the host unparsed; it builds the 32-byte
envelope from the fields the host sends, encrypts and writes. The box reads no payload. Protocols on
these streams are implemented in the host app (macOS: `docs/host/00_MACOS_HOST_APP.md`).

ocbmd connects to the `:9118` seam while a host is subscribed (the phone sends first on a relayed
stream), chunks the seam bytes into ≤64 KiB OCBM frames box→host and writes host payloads to the seam
verbatim. Endpoint framing (carplayd ↔ host app): `[u32 BE 0x44535452 "DSTR"][u32 BE len][msg]`,
`len` ≤ 512 KiB (`DS_SEAM_MAX`), receivers resync by magic scan. All fields big-endian. Constants are
defined in `receiver::ds_relay` and mirrored in `ocbm-proto` (`box/carplayd` asserts equality at
compile time), Swift `OCBMFraming` and the Android `OcbmProto.kt` files.

| Op | Message | Direction | Payload |
|---|---|---|---|
| `0x01` | DS_OPEN | box→host | `[stream u32][session u32][clientTypeUUID, 36 ASCII, upper case]` |
| `0x02` | DS_CLOSE | box→host | `[stream u32][reason u8]`, 0 = the stream ended |
| `0x03` | DS_DATA | both | `[stream u32][kind 4CC][type 4CC][messageID u64][status u32][payload]` (25-byte header incl. the op byte). box→host: the phone's envelope fields and payload as received. host→box: framed with exactly these fields; `kind` must be `asyn`, `sync` or `rply` |
| `0x04` | DS_ERR | box→host | `[stream u32][code u8]`: a host `DS_DATA` that was not sent. 1 no stream (unknown id or key schedule not yet known), 2 malformed (not `DS_DATA`, short, other `kind`), 3 write to the phone failed (stream closed), 4 queue full, 5 too large (envelope + payload > 256 KiB, `datastream::MAX_RCS`) |

- `stream` = the `streamID` of the SETUP answer; `session` = carplayd's phone-session counter.
- A host connection that attaches while streams are open receives one `DS_OPEN` per open stream; the
  macOS host ignores a repeated `DS_OPEN` for a known id.
- Per stream, host messages are queued to a writer thread (cap 1 MiB unsent, then `DS_ERR` 4) and
  written in arrival order.
- A phone message whose RCS envelope does not parse is logged and not relayed. A phone message whose declared
  RCS length exceeds `MAX_RCS` (256 KiB): `session.rs` `drain_rcs` drops the buffered bytes, nothing relayed.

Because the A/V channels are the **live-UI** path, ocbmd carries them on dedicated **per-stream**
queues (video / alt-video / audio) with **backpressure, not drop**: the poll loop only pulls a
stream's next seam chunk once that stream's queue has drained, so a slow USB/host propagates back
through the seam → carplayd → the iPhone's TCP screen socket. (That iOS then adapts its encode rate is
the design expectation, not a measured result.) **Video only:** `CH_MEDIA_AUDIO` and `CH_ALT_AUDIO`
share one **ungated** queue, because their source is RTP over UDP and there is no transport flow control
to propagate. A long host stall grows that queue to its cap and then drops whole frames, so in practice
`av_dropped` is an audio counter. On the video lanes the cap is unreachable by construction and is an OOM
backstop, not a drop policy (see [`../carplay/02_SESSION_LIFECYCLE.md`](../carplay/02_SESSION_LIFECYCLE.md)).

Ids `0x0022` / `0x0031` / `0x0040` are **real wire channels** (CH_ALT_AUDIO / CH_MIC / CH_MGMT, see the
table above). An early draft used them for a *decoded* stream taxonomy (VOICE_AUDIO / DUCK / METADATA,
payloads from the `carplayd` IPC contract); that taxonomy is not part of this spec. What the host app
produces internally after decrypt/decode is an app-side concern, not an OCBM wire format.

### LOG channel (`0x0042`) — the box's logs, live

**Why it exists.** The box writes what it knows about a failure to files in `/tmp`. Without this
channel the only ways to read them are a debug UART, an NCM/SSH route the shipped head-unit link does
not have, or a `FILE_PULL` after the fact.

**`/tmp/box.log` is the box's universal log**, and the one the box OWNS: every daemon and script whose
output nothing else parses appends to it with `O_APPEND` (the run scripts redirect stdout/stderr there,
ocbmd's own included), and lines carry their own `[ocbmd]` / `[carplayd]` / `[sup]` prefixes. `/tmp` is
tmpfs on a no-swap box (MemTotal 124,552–124,600 kB), so it is a bounded **staging area, never storage**: the tailer
`ftruncate`s it back to 0 at the cap. The file is small by construction, so "stream from offset 0" IS
the backfill: everything since boot, with no separate dump opcode.

**Per-daemon logs stay separate.** `session_supervisor.sh` and `projection_up.sh` PARSE the per-daemon
logs as IPC (the pair-verify `grep -q`, the `tail -1` stall checks, `bound_logs`' own reap list), so
those files keep their own identity and lifecycle. The tailer follows them **tail-only**
and never writes to them; only source 0 is rotated. Sources:

| `source` | Name | Path | Policy |
|---|---|---|---|
| `0` | `box` | `/tmp/box.log` | **staged** — streamed, then `ftruncate`d at `cap_kb` |
| `1` | `carplayd` | `/tmp/carplayd.log` | tail-only |
| `2` | `carplayd_wl` | `/tmp/carplayd_wl.log` | tail-only |
| `3` | `iap2d` | `/tmp/iap2d.log` | tail-only |
| `4` | `aa-bridge` | `/tmp/aa-bridge.log` | tail-only |
| `5` | `rx-connect` | *(none)* | **RETIRED 2026-09-08** (merged into carplayd; output is in `carplayd.log`). Id reserved, never reused, not emitted |
| `6` | `bt` | `/tmp/bt.log` | tail-only |
| `7` | `radio_ap_dhcp` | `/tmp/radio_ap_dhcp.log` | tail-only |
| `8` | `radio_bt_attach` | `/tmp/radio_bt_attach.log` | tail-only |
| `9` | `rx-connect-wl` | *(none)* | **RETIRED 2026-09-08**, as source 5. Id reserved, not emitted |
| `10` | `wl` | `/tmp/wl.log` | tail-only (btd stdout) |
| `255` | `internal` | — | the tailer itself: rotation / restart notes and drop reports |

An **unknown source id is a display concern, never a reason to drop the entry**: a newer box may
follow sources a client does not know. Ids are fixed by agreement with the host apps; renumbering
would silently relabel every line a shipped client renders.

**Entry**, back-to-back, packed to at most `LOG_MAX_FRAME` = 4096 B of payload per frame:

```
off 0:  source  u8         ; the table above
off 1:  flags   u8         ; bit0 LOG_F_DROPPED, bit1 LOG_F_TRUNCATED, bit2 LOG_F_BACKFILL
off 2:  seq     u16 LE     ; per-channel entry counter, wraps; advisory ordering only
off 4:  unix_ms u64 LE     ; wall clock — bogus until CT_SETTIME lands (no RTC battery)
off 12: len     u16 LE     ; <= LOG_MAX_LINE (1024)
off 14: text    [len]      ; UTF-8 (lossy-converted box-side), NO trailing newline
```

- `LOG_F_TRUNCATED` (`0x02`): the source line was longer than 1024 B and `text` is its prefix.
- `LOG_F_DROPPED` (`0x01`): this entry is a **drop report**, not a line: `len` is exactly 4 and
  `text` is a `u32 LE` count of lines lost to the box's queue cap since the previous report, for the
  `source` named in the entry. Reports are **prepended** to the next frame, so a host renders the gap
  where it happened. A decoder must reject a `LOG_F_DROPPED` entry whose `len` is not 4, a `len` above
  1024, and a `len` past the end of the payload: entries are self-delimiting, so one tolerated bad
  length walks the reader off the end of every entry behind it.
- `LOG_F_BACKFILL` (`0x04`): this line was already on disk when the tailer (re)opened its source at
  offset 0 (the enable-time backfill, or any restart forced by an in-place truncation or a
  replaced/reaped file, § above). Never set on a line the tailer read after that point. Reason
  (device-proven): without it, a reconnect re-streamed the same history with a FRESH `unix_ms` each
  time (one line looked like 5 live events across 5 app launches), and a host could not tell backfill
  from live. A reader should render `LOG_F_BACKFILL` lines distinctly (dimmed / filterable), not as new
  activity.

**`unix_ms` write-time vs. read-time.** By default `unix_ms` is stamped when the tailer READS the
line, which collapses an entire burst written between two ticks onto the one millisecond it was
read at. A writer that knows its own wall-clock time may instead prefix the line itself with
`@<unix_ms> `: ASCII decimal digits, then exactly one space, before the rest of the text (e.g.
`@1758382920123 [iap2] numeric-comparison code = 874736`). The tailer recognizes this convention on
any source, parses the digits as the entry's `unix_ms`, and strips the prefix from `text` before
encoding the entry; a line that does not open with it keeps the read-time stamp. Central Rust log
helpers that funnel a daemon's own log lines (`iap2d`, `bt-common`'s `sdp_server`/`ssp_agent`,
`btd`'s `main`/`bt_driver`/`control`/`sdp_client`/`reconnect`/`arbiter_client`,
`receiver`'s `iap_tunnel`) emit this prefix on every line; ocbmd's own `eprintln!`s into `box.log`
and the shell-script writers (`session_supervisor.sh`, `ocbm_boot.sh`, `radio_hal.sh` et al.,
`aa-bridge`'s and carplayd's ad hoc `eprintln!`s) do not, and stay read-time-stamped. Reason: the
prefix is a cheap `SystemTime::now()` in a handful of central Rust helpers; a per-line shell pipe in
the supervisor, which is CPU-bound, is not acceptable.

**Box-side discipline.** The tailer runs on ocbmd's single dispatch thread on the same `Instant`-gated
tick as the `/tmp/bt_phase` mirror (~250 ms), never blocks (`O_NONBLOCK`), and reads at most **8 KB per
tick across all sources**, round-robin so a chatty file cannot starve the rest; leftover budget goes
to whoever still has data, so one active source still gets the whole 8 KB. A source that **shrinks**
(in-place `bound_logs` rewrite) or is **replaced** (reaped and recreated; detected by inode, one path
`stat` per tick, rotating) restarts at offset 0 with a `source 255` note saying why; an absent file is
polled for. `CH_LOG` drains **below `CH_CONSOLE` and above the bulk queue**: a
diagnostic must never delay the control plane, A/V, or an interactive rescue console, but it must not
sit behind a 32 MiB file pull either. The whole log path is capped at 64 KiB of RAM; over it the
**oldest** pending entries are dropped and counted, because the newest lines are the ones describing
whatever is going wrong now.

**Cap enforcement runs whether or not a host is streaming**: the file grows most on an idle box with
no host. Disabled and over cap, the box `ftruncate`s `/tmp/box.log` to 0
and appends one `[log] rotated <N> bytes (not streamed)` marker with `O_APPEND`. (This is why ocbmd's
poll no longer blocks indefinitely when fully idle: it wakes at 2 s to run that one `stat`.)

### FILE channel (`0x0011`) — verified single-file transfer

The stock box rootfs is a tiny jffs2 and the shipped head-unit link is OCBM-only (no NCM/SSH), so
moving a single file onto the box otherwise means base64-over-UART, which drops bytes without hardware
flow control and silently corrupts. The FILE channel carries the transfer over the reliable accessory
pipe. The **box** advertises `CAP_FILE` (`0x10`) in its `HELLO_ACK` caps.

> **Not an install or update path.** OCBM is installed, updated and flashed only as the one complete
> set (`baseline/common/shared/ocbm-set`, via `tools/ocbm_install.sh` or `tools/ocbm_overlay.sh`).
> Pushing an OCBM binary or script over `CH_FILE` is a MANUAL development transfer, done only with the
> owner's direct authorization; a unit with hand-pushed parts is INCOMPLETE (a replaced set file makes
> its bundle state read `mixed`) and must not be distributed.

One transfer is active at a time. Payload = `[type u8][…]`:

| Type | Message | Direction | Payload after the type byte |
|---|---|---|---|
| `0x01` | `FILE_OPEN` | host→box | `[mode u32 LE][path bytes]` — box creates `<path>.ocbm.part` |
| `0x02` | `FILE_DATA` | host→box (and box→host during a pull) | `[chunk bytes]` — box appends, updates a running CRC-32 |
| `0x03` | `FILE_CLOSE` | host→box | `[crc32 u32 LE][size u32 LE]` — box verifies, `chmod`s, renames |
| `0x04` | `FILE_ACK` | box→host | `[status u8][crc32 u32 LE][size u32 LE]` |
| `0x05` | `FILE_PULL` | host→box | `[path bytes]` — box→host retrieval, the mirror of push (below) |

**Pull flow:** the box validates the path like `FILE_OPEN` (absolute, no `..`) plus regular-file-only
and ≤ 32 MiB, then streams the file back as box→host `FILE_DATA` sub-frames, paced to the host's
drain rate with a per-chunk stall deadline so a dead host cannot wedge the dispatch loop. It
terminates with a `FILE_ACK` carrying (`FILE_OK`, crc32, size), which the host verifies end-to-end
against its reassembly. A bad path / open failure gets a single `FILE_ACK(FILE_ERR_OPEN|FILE_ERR_NOFILE)`.

`FILE_ACK.status`: `0` ok · `1` open failed · `2` crc/size mismatch · `3` no open file ·
`4` write/read/rename failed. The box acks `FILE_OPEN` and `FILE_CLOSE`; `FILE_DATA` is acked **only on
error** (silent on success, so the pipe stays full). On `FILE_CLOSE` the box compares the
end-to-end CRC-32 (zlib/IEEE, matches `python3 -c "import zlib;…"`) and byte count, `fchmod`s to the
requested `mode`, then **atomically renames** the temp onto the final path: a mismatched or aborted
transfer leaves neither a half-written binary nor a stale non-executable one. `mode` carries the
exec bits (e.g. `0o755`), so a transfer cannot drop the +x bit (the cause of an earlier "deploy
dropped the +x bit → unbootable rcS" failure). It moves one file at a time and is no substitute for the `FIRMWARE_UPDATE` mode (Modes,
above), which, like every OCBM update, would write the complete set.

## Self-describing streams (how features stay data, not protocol)

**There is no `STREAM_OPEN`/`STREAM_CLOSE`, on CTRL or anywhere else.** An earlier draft of this
document sketched a `STREAM_OPEN { streamId, streamType, codec, params (TLV) }` on CH_CTRL. It was
never implemented: no such opcode exists in `crates/ocbm-proto/src/lib.rs` (the `CT_*` space,
`0x01`-`0x1E`, is handshake, mode selection, session lifecycle, box->host status, pairing confirmation and the
log-stream arm only), and nothing in the
workspace emits or parses one. It is recorded here so it is not re-derived; **do not implement
against it.**

Its goal (the envelope never learns about features; a stream's role, codec and parameters travel as
data) is met by four mechanisms:

1. **Channel id = stream role**, fixed at design time rather than assigned at runtime.
   `CH_VIDEO 0x0020` main screen, `CH_ALT_VIDEO 0x0024` cluster, `CH_MEDIA_AUDIO 0x0021`,
   `CH_ALT_AUDIO 0x0022` voice sink. The box binds AirPlay stream types to lanes statically
   (`receiver::session`: type 110 -> seam `:9001`, type 111 -> `:9005`; audio routes by
   `audioType == "media"` -> `:9002`, else `:9003`), and ocbmd maps seam port -> channel from a fixed
   table. A lane's identity is structural, so a receiver needs no stream registry.

2. **Audio: `SEAM_FORMAT` is the per-stream descriptor** - `[0x02][scid u64 LE][codec u8]
   [rate u32 LE][ch u8][bits u8][audio_type u8]`, on the media lane itself (see §Media transport for
   the byte-exact framing). Codec `0 PCM / 1 AAC-LC / 2 AAC-ELD / 3 reserved / 4 mSBC`; `audio_type`
   `0 media / 1 telephony / 2 speechRecognition / 3 alert / 4 default / 5 compatibility`. Every
   `SEAM_KEY`/`SEAM_PKT` is scid-tagged too, so **N concurrent audio streams share one channel** and
   a host keeps per-scid key/format/decoder tables. New codecs are new enum values; an unknown value
   is logged and its AUs dropped, never fatal. This is the sketch's "audio descriptor", on the data
   lane rather than CTRL.

3. **Video: the codec is in-band and implicit.** There is no codec field on any OCBM video message.
   Screen-header **opcode 1 = VideoConfig** carries a plaintext `avcC` (H.264) or an ISO
   `hvc1`/`hev1` VisualSampleEntry wrapping `hvcC` (HEVC); under `OCBM_FWD_ENC` the box forwards it
   untouched and **the host sniffs which it is** and (re)configures its decoder. Switching codec
   mid-session therefore needs no protocol change, and nothing on the wire *names* the codec.

4. **`CH_RTSP 0x0041` is the real dynamic stream-open channel.** With `appDrivenSetup`, the phone's
   own decrypted SETUP request - its `streams[]` array of `{type, streamConnectionID, audioFormat,
   input, dataPort}` - is relayed box->host as `RS_REQ`, and the host authors the per-stream response
   the phone sees (`RS_RESP`). That is a self-describing, dynamic, per-stream open/close negotiated
   in Apple's own vocabulary, with no re-encoding into an OCBM TLV.

**Not supported (open item).** Video lanes are **fixed and capped at two** - one
main, one alt/cluster. The box dispatches only AirPlay stream types 110 and 111, each to its own
seam, queue and channel; `videoStreamsConfig.altVideoStreams[]` is parsed as an array but only its
first entry is ever used, and `/info` advertises at most two `displays[]`. The video seam's key
message does carry an `scid`, but the host discards it and keys nothing by it. A third video stream,
or two multiplexed on one video channel, would need new channel ids (or adopting the audio lanes'
scid tagging on the video lanes) - **not** a new CTRL message. Audio has no such limit.

Consequently:

- **HEVC** is not a codec enum on OCBM. It is `accessoryConfig.enablesHEVC` in the pushed YAML ->
  the receiver's HEVC lever -> `hevcInfo = {}` in `/info` + `"hevc"` in the SETUP-response
  `enabledFeatures`, after which iOS's choice arrives as the opcode-1 config record the host sniffs.
- **Alt/cluster screen (type-111)** is not "a second VIDEO stream with `streamType=altScreen`". It is
  a second `displays[]` entry (own uuid/dims/viewAreas + `altScreenURLs`) gated on the YAML's
  `altVideoStreams[]`, echoed as `"altScreen"` in `enabledFeatures`, carried on its own channel
  `CH_ALT_VIDEO`, and forward-gated default-OFF box-side until the host sends
  `CMD_NAV_START/CARD/APP`. It is addressed by that display's **uuid**, never by a stream id.
- **`viewAreas`/`safeArea` are not stream params.** They are `/info` `displays[].viewAreas`
  structures built from the pushed YAML and negotiated with iOS (honoured only when `"viewAreas"` is
  echoed in `enabledFeatures`) *before any stream exists*. They could not ride a host<->box stream
  open even in principle.
- **Wireless / buffered audio** is a `SEAM_FORMAT` codec byte plus the YAML `audio` block, which
  chooses which formats `/info` advertises.
  > **Format lists in this document are OCBM extensibility illustrations, NOT CarPlay capability
  > claims.** **CarPlay negotiates none of DDP, QAAC or Atmos** - `kAirPlayAudioFormat_*` tops out at
  > stereo AAC-LC 48 kHz, with no channel count above 2 and no object-based entry in any SDK
  > revision. See [`../carplay/06_AV_PIPELINE.md`](../carplay/06_AV_PIPELINE.md).

## Extensibility rules (the "no rewrite, ever" contract)

1. **Frozen envelope.** The 16-byte header never changes; `length` makes unknown content skippable.
2. **Broad channels**, never codec-specific — honoured for the transport-shaped lanes, but
   `CH_ALT_VIDEO` / `CH_ALT_AUDIO` / `CH_MIC` are **role**-specific by deliberate decision, because a
   shared lane would have forced host-side demux and a second decoder off one buffer.
3. **Capability negotiation** mirroring CarPlay's `features:[]` + `audioFormats` bitmask; operate on
   the intersection; graceful fallback.
4. **Self-describing streams — as data on the stream's own lane, not as a CTRL stream-open.** Audio
   carries a per-stream `SEAM_FORMAT` descriptor inline on the media channel, and every audio message
   is scid-tagged so one channel carries N concurrent streams. Video carries its codec in-band as the
   plaintext opcode-1 avcC/hvcC config the host sniffs. Per-stream *negotiation* is relayed verbatim
   on `CH_RTSP` (`RS_REQ`/`RS_RESP`) in Apple's own SETUP vocabulary. A stream's *role* is its channel
   id, fixed at design time — which is why video is capped at `CH_VIDEO`/`CH_ALT_VIDEO` and a third
   video stream would need a new channel id, not a new message. **There is no `STREAM_OPEN`.**
5. **TLV / keyed metadata + control**; hard rule: **skip unknown TLVs/keys/streamTypes/codecs**,
   never fatal.
6. **Reserved + experimental ranges** — add channels/enums without collision or a version bump.
7. **`IP` tunnel as the universal escape hatch** — any un-modeled CarPlay feature works day one as
   opaque bytes; later *promote* it to a typed channel by emitting a decoded stream instead of
   tunneling, **with no protocol change** (progressive enhancement).

Only an envelope change could force a rewrite, and capability versioning avoids even that.
