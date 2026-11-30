# 2026-07-25 — inbound tunnel traffic arrives on the CONTROL connection (live capture)

Archived evidence for the central claim of `docs/carplay/03_SDK_GROUND_TRUTH.md` §Conformance corrections 1. The source log, `/tmp/airplayd_wl.log` on the box, was on tmpfs and is lost on reboot.

**Session:** first successful wireless CarPlay session after the BT pairing fix (docs/wireless/01_BT_AND_RADIO.md). Box
`CarLink-b0df`, iPhone `64:31:35:8C:29:69`. HEVC video and audio streamed normally throughout
(`video ok=3964 fail=0, audio ok=5526 fail=0` at capture time).

**Deployed binaries at capture time:** `airplayd 3ce47fbde4b0a1baadeb3fa36bad71a0`,
`ocbmd 52ae8bf981e09ebc33f3cdb73b8e4bba`, `iap2d 3a9eb1a1057702b07844231d729e6ad1`,
`carplay-wireless 6a9574bc8ffae0cf1cc621e9f316e80c`.

## The evidence

`grep -E "iPhone POST /command type=|iap-tunnel|^\[events\]" /tmp/airplayd_wl.log`:

```
[events] encrypted command channel ready
[iap-tunnel] TX detect+SYN over AirPlay tunnel (detect_sent=true syn_sent=true) — starting fresh iAP2 session
[command] ← iPhone POST /command type='modesChanged' (287 B)
[command] ← iPhone POST /command type='modesChanged' (287 B)
[command] ← iPhone POST /command type='disableBluetooth' (115 B)
[command] ← iPhone POST /command type='modesChanged' (287 B)
[command] ← iPhone POST /command type='modesChanged' (287 B)
[command] ← iPhone POST /command type='modesChanged' (287 B)
[command] ← iPhone POST /command type='modesChanged' (287 B)
[command] ← iPhone POST /command type='modesChanged' (287 B)
```

Session totals:

| Source | Count |
|---|---|
| `[command] ← iPhone POST /command type='modesChanged'` (CONTROL connection, `session.rs`) | **8** |
| `[command] ← iPhone POST /command type='disableBluetooth'` (CONTROL connection) | **1** |
| `POST /command` total (control) | **18** |
| `[events]` lines (EVENT channel, `events.rs`) | **1** — its own `encrypted command channel ready` startup line |
| Inbound iAP frames matched by the tunnel (`iAPSendMessage` / link frames) | **0** |
| `/tmp/carplay_event_capture.bin` size | **224 bytes** |

## What it establishes

1. **All phone→accessory commands arrived on the control connection.** The event channel received
   nothing inbound for the session. This matches Apple's R14G17 source, where the event socket's
   unsolicited-inbound mode (`kHTTPClientFlag_Events`) is never enabled (docs/carplay/03_SDK_GROUND_TRUTH.md §1).
2. **The tunnel's DETECT+SYN was sent and drew no reply.** At capture time the handshake machinery
   was wired only to the event channel. The control-channel path routed iAP frames directly to the
   post-Identify metadata parser, so a `FF 5A` SYN-ACK arriving there would have been dropped as an
   unrecognised shape. Fixed in commit `0eacf27` ("Tunnel inbound arrives on the CONTROL channel, not
   the event channel"), originally recorded as `bef6561` (see the SHA note below).
3. **The one-shot `modesChanged` tunnel nudge never fired** despite 8 `modesChanged`, because it also
   lived only on the event channel. Fixed in the same commit (shared atomic, called from both paths).

## What it does NOT establish

It does not show iOS sending an `iAPSendMessage`: zero arrived on either channel. The capture proves
where inbound commands land and that the handshake could not have progressed. It does **not** prove
the phone would answer a correctly routed SYN. This stays OPEN until a wireless session runs on
hardware with both fixes (`0eacf27`, `c4f90fa`) deployed; no such run is recorded here.
(Superseded: the wireless iAP2 carrier is the RCS DataStream, SETUP stream type 130, not
`iAPSendMessage` in `POST /command`; see `docs/carplay/05_METADATA_AND_CONTROLS.md` and
`docs/ops/06_CORRECTIONS_LEDGER.md` `R-43-2`.)

> **SHA note (re-identified 2026-08-16).** The commits originally recorded here, `bef6561` and
> `cd1ac62`, are **not valid objects in this repo**. A history rewrite left `18ba44b` ("Baseline before
> 2026-07-25 QC remediation batch") as the earliest reachable commit, so `git show` on either SHA fails.
> Both were recovered by commit message and content, and both replacements are ancestors of `HEAD`:
>
> | Recorded | Current | Commit |
> |---|---|---|
> | `bef6561` | **`0eacf27`** | "Tunnel inbound arrives on the CONTROL channel, not the event channel" |
> | `cd1ac62` | **`c4f90fa`** | "Zero-Ack link params for the tunnel, plus the /command reply body": `link.rs: SYN_PARAMS_ZERO_ACK`, the peer-disagreement fallback, and the `/command` empty-dict bplist body. This is the commit `docs/carplay/03_SDK_GROUND_TRUTH.md` §Conformance corrections 2 and 8 describe. |
>
> On 2026-08-16, `docs/carplay/03_SDK_GROUND_TRUTH.md` cited the dead `cd1ac62` in three places (`:87`,
> `:288`, `:310`). It no longer cites it (checked 2026-11-30).
