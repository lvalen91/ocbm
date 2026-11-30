# Projection arbitration — CarPlay vs Android Auto

> **STATUS:** CURRENT · single owner for this topic. Split out of the retired host/02 Android Auto doc on 2026-08-31 when Android Auto got its own category (provenance map: docs/README.md). Correct this file in place — do not add a sibling.

**Contents:** how the box detects and arbitrates between CarPlay and Android Auto — iPhone vs
Android, wired vs wireless — so the right path starts and another connecting phone never interrupts
a live session.

Origin: a design note based on a 3-agent code audit and live headless probing of the box (NCM/SSH,
box in NCM mode). §4 and §5 describe shipped, device-tested behaviour. §2 is the pre-fix baseline
that §4 and §5 are written against.

### 0. The model, stated by the owner (2026-09-01)

Everything below implements this rule:

> **The adapter is first-come, first-served.** It idles advertising and listening for *all* of it —
> wireless and wired, iPhone and Android. **The first connection to arrive owns the session, and
> that protocol is the active one for its duration. Every other connection is rejected until it
> ends.** The user can enable or disable wireless mode to force wired-only.

Consequences:

- **A single mutual-exclusion slot is correct, not a limitation.** `control::SessionClaim` is one
  `AtomicBool` behind a `compare_exchange`. Android Auto holding that slot and blocking a CarPlay
  reconnect is first-come-wins working as specified.
- **No preemption in either direction.** CarPlay does not outrank Android Auto and Android Auto does
  not outrank CarPlay. The first arrival keeps the box. The wired path follows the same rule, which
  is why Hot-Handover is opt-in and off by default.
- **`wireless: false` means wired-only for BOTH protocols.** It is the user-facing switch named in
  the rule, so `wireless_up()` gating radio bring-up on the CarPlay `wireless:` key is correct.
  Wireless Android Auto uses the radios that flag raises and has no separate switch. A proposal to
  let AA raise radios on its own was dropped under this rule; it also leaves `wireless_up()`'s
  documented load-bearing choke point unedited.

Not covered by this rule: **SDP browsing.** A phone browses while the box is idle, before any claim
exists, so first-come-wins does not arbitrate it. Two phones in range can contend for the SDP
server, which serves exactly one client at a time — see §6.

### 1. Current reality (what exists)

**Arbitration hub = `tools/session_supervisor.sh`** (installed to `/script/`), driven by `/tmp` flags
written by `ocbmd`:
- `host_present` — master app-session gate (ocbmd, on CT_SUBSCRIBE). Box IDLE until an app connects.
- `carplay_transport` = `wireless` / `wired` for the live CarPlay control peer (`btd` `av.rs` writes `wireless` when it spawns the wireless daemon; `carplayd` `write_transport_flag` rewrites it per control connection and clears it when the connection ends; `av.rs` also clears it on wireless teardown); absent = no CarPlay session being served. The supervisor reads it in `wireless_owns_session()` and as the fallback in `projection_owner()` behind the unified `/tmp/projection_owner` flag (`box_common::flags`).
- `phone_present`, `radio_off` (app CT_RADIO), `carplay_cfg.yaml` (app-pushed YAML config).

**CarPlay wired↔wireless arbitration** (all in session_supervisor):
- `wireless_owns_session()` → first-come-wins; wired `arm()` refuses while wireless owns.
- Hot-Handover **default OFF** → a fresh wired plug does NOT preempt a live wireless session
  (matches Apple WWDC 2017-717 "do not interrupt a running session"). Opt-in `hot_handover: true`.
- Radio-yield mirror parks the wireless radio (hostapd/hci0) for the duration of a wired session.

**Doctrine (docs/carplay/04_CAPABILITIES_AND_CONFIG.md): app-driven.** The box holds no policy of its
own; the app pushes config (wireless on/off, hot-handover, pairing mode, WiFi creds) via CT_SUBSCRIBE →
`carplay_cfg.yaml`. There is **no** host opcode to pick wired-CP / wireless-CP / AA explicitly
(`CT_MODE_SELECT` is unrelated — it selects projection, console debug or plain AirPlay mode). The Rust `/run/proj/arbiter.sock` is a
STUB (always grants standalone); the shell supervisor does all real arbitration.

**Android Auto is explicit opt-in on the box (owner decision D1, 2026-10-19).** Only a pushed
`android_auto: true` (with no `android_auto: false` line) arms it; an absent key or an absent config
file is OFF. Before D1, absent meant ON — a box-side default for a value the app owns. This is a
runtime lever only: `aa-bridge` is installed on every box as part of the complete OCBM set, and the
lever decides only whether it starts. The lever has two readings:
- **Start gates** — `session_supervisor.sh::aa_enabled()` (`arm_aa`, `arm_aa_wireless`, the
  `wireless_up` AA choke point), `box_common::cfg::aa_requested()` (aa-bridge's resident
  `wait_for_wired_work`, the wireless listener's per-phone accept), and btd's Android Auto SDP
  record (`wifi_ap_enabled() && aa_requested()`) plus its RFCOMM channel-4 accept, which drops the
  socket per connect when AA is not requested. Explicit `true` only.
- **Stand-down checks inside a running bridge** — `box_common::cfg::aa_withdrawn()`: an EXISTING
  document that no longer requests AA (explicit `false`, or a new host whose document lacks the
  key). An ABSENT file is not a withdrawal: a restarted ocbmd unlinks it at startup and `go_idle`
  deletes it, both mid-drive, and host departure stays the debounced `host_gone_confirmed` /
  `HOST_GONE_POLLS` decision — so an ocbmd restart ends a live AA session no faster than before.

Both readings are `box_common::cfg::AaGate` (`Launch` / `StandDown`). Every Rust site names its kind
as a constant — aa-bridge in `box/aa-bridge/src/gates.rs` (site table + tests), btd as
`SDP_RECORD_GATE` / `CH4_ACCEPT_GATE` in `crates/vendor/wireless/src/main.rs` — and unit tests pin
each one, so swapping a site's reading fails the suite. Exception: aa-bridge's two claim re-checks in
`run_wired_arm` (after `prepare_accessory`, and the unclaimed-client claim) call
`cfg::aa_withdrawn()` directly by owner decision and are not covered by those tests.
(Added 2026-10-19, tranche-1 review.)

Shell/Rust parity: `tools/run_tests.sh` runs the supervisor's real `aa_enabled()` line and the
Rust matcher against one fixture, `crates/box-common/tests/fixtures/aa_lever_cases.txt`.

Hosts:
- macOS app: emits `android_auto:` in every push (its own default ON).
- Android host: emits `android_auto: true` when its build carries the head-unit credential and so
  can run its AA engine (`com.carlink.aa`, 2026-11-30), else `false`.

**Phone-type detection** was two isolated probes — CarPlay grepping Apple `05ac`, `aa-bridge`
matching Google `0x18d1`, neither aware of the other vendor. It is now one resolver:
`box_common::phone::classify` / `classify_dev`, shared by both paths, with hubs excluded by
`bDeviceClass == 0x09` (see §5, F6).

### 2. Configuration matrix — the state this design started from

**Pre-fix baseline.** Rows 2, 5 and 6 are closed: AA now auto-selects, CP↔AA are mutually exclusive
under one owner flag, and the `phone_reset.sh` hazard is guarded. Current behaviour: §4.

| # | Scenario | Behavior BEFORE the fixes in §4/§5 | OK then? | Gap |
|---|----------|----------------|-----|-----|
| 1 | Wired iPhone + app subscribed | CarPlay projects (projection_up→iap2d→carplayd) | ✅ | — |
| 2 | Wired Android + app subscribed | CarPlay no-ops (no 05ac); **AA never auto-starts**; phone just charges | ❌ | No auto-AA selection |
| 3 | aa-bridge run while iPhone present (normal) | `find_phone` 18d1-guard skips iPhone; **zero control transfers reach it** | ✅ | — |
| 4 | iPhone mid-CarPlay, aa-bridge started | iPhone role-switched to host → invisible to aa-bridge's host bus | ✅ | — |
| 5 | Android mid-AA, app subscribes (projection_up runs) | grep 05ac no-match → exits 1; `phone_waiting` latches; AA undisturbed | ⚠️ | Latent `phone_reset.sh` hazard (see §3) |
| 6 | Wireless CarPlay active + wired AA phone plugged | **No guard.** If aa-bridge runs it grabs ci_hdrc.0 unmediated → collision | ❌ | No CP↔AA arbitration |
| 7 | Wired CarPlay active + phone in BT range | Wireless defers (Hot-Handover off); radio parked | ✅ | CP-only (AA has no wireless) *(superseded: wireless AA exists, see [`03_WIRELESS.md`](03_WIRELESS.md) §1)* |
| 8 | Wireless Android Auto | Does not exist | — | Built and device-run end to end 2026-09-04 (§4, [`03_WIRELESS.md`](03_WIRELESS.md) §1, §6b/§6c) |

Baseline protection: strict per-VID self-filtering (CP=05ac, AA=18d1) and role-switched devices
being invisible to the other path prevented cross-wiring in rows 1, 3, 4, 5. The gaps were **2** (AA
never selected), **6** (no CP↔AA mutual exclusion) and the latent **5** hazard — all closed by §4
and §5.

### 3. The latent hazard — CLOSED

`session_supervisor`'s `PROJ_AT=3` failure ladder → `escalate()` → `phone_reset.sh` does a **real USB
port reset of ci_hdrc.0**. The `phone_waiting` debounce capped failures at 1, so it was never
reached, but that debounce was the only barrier between a live AA session and a port reset.
`escalate()` now returns early while AA owns the session (`session_supervisor.sh`, `aa_owns_session`
guard), mirroring the existing `wireless_owns_session()` guard. `kill_session()` and `arm()` carry the
same check; the `phone_reset.sh` call site is inside `escalate()`, so it is covered transitively.

### 4. How arbitration works today

Single-owner flag in `box-common`, with one definition of the token spellings shared by ocbmd,
aa-bridge and the shell (`box_common::flags::owner()`).

- **CarPlay claims it.** `arm()` calls `claim_carplay_owner()`; `kill_session()` releases. A `wired-cp`
  claim with no `carplayd`/`iap2d` alive is stale, cleared, and falls through, so a crashed CarPlay
  session cannot lock AA out permanently.
- **AA claims it before it can serve.** `aa-bridge` prepares the accessory and claims the flag
  **before `accept()`**, serves one session per prepared accessory, clears at session end, and loops.
  Reason: claiming inside `serve_session` (after a host connected) deadlocked bootstrap — the app
  connects only after seeing `PM_WIRED_AA`, so each side waited for the other and the box sat idle
  with a running bridge and a plugged-in phone. Claiming before `accept()` also keeps the flag
  accurate: `wired-aa` means a live accessory link exists. Every wait on that path is bounded, since
  claiming early turns a hang into a lock-out.
- **Wireless AA claims it in two hops; the second ADOPTS the first.**
  1. The box first raises a headset link (`reconnect::attempt_headset`), because the phone does not
     dial until its own `BluetoothProfile.HEADSET` reports the box connected (§6b). **The headset
     link takes no claim** — it is not a projection session, and claiming for it would lock CarPlay
     out of a box that is only holding a Bluetooth link open. It stands down before dialling if ANY
     owner is set, and releases immediately if another projection claims the box while it waits
     (first-come-wins, §0).
  2. `btd` claims `wireless-aa` when the Bluetooth bootstrap establishes and HOLDS it across the
     Wi-Fi association (`run_aa_bootstrap`), so nothing takes the box mid-handoff. That bootstrap
     runs from the channel-4 ACCEPT path — the phone dials the box, the direction gearhead uses
     ([`03_WIRELESS.md`](03_WIRELESS.md) §2f).
  3. When the phone dials the AP endpoint, `aa-bridge`'s wireless arm finds the flag already set and
     adopts it rather than re-writing it (`pump::decide_wireless_claim`: idle → take, `wireless-aa`
     → adopt, anything else — including `wired-aa` — → refuse and close). Whichever of the two
     reaches session end first releases it.

  Superseded design: a 2026-09-04 intermediate version had `reconnect::attempt_aa` dial the PHONE
  for the AA record and take the claim itself. The phone hosts no such record; that code is deleted.

  **Known limitation:** both processes write the SAME token, so "release only if it is ours" cannot
  tell them apart, and `btd`'s teardown can clear the flag under a live pump. Impact is bounded —
  that teardown means the radio is going, so the session is over anyway. Fixing it requires a pid in
  a flag file that three daemons and the shell parse. See [`03_WIRELESS.md`](03_WIRELESS.md) §6c.
- **The two AA transports also arbitrate in-process**, because the flag cannot express ordering.
  Both arms live in one `aa-bridge` process and both need the app's single `:5277` relay; a shared
  file gives each a read-then-write TOCTOU, and the app's connection would go to whichever polled
  first. The wireless arm therefore registers an in-process intent BEFORE it writes the flag, and the
  wired arm checks that intent both when it takes a client and at the point it would claim. The
  cross-process race (bridge vs `btd` vs this supervisor) is bounded, not eliminated: a wired arm
  that wins the flag race still cannot obtain a client, so it releases after its 30 s announce window
  instead of projecting.
- **`projection_owner()`'s `wireless-aa` liveness probe stays `pgrep btd`** and does NOT also accept
  `aa-bridge`. With `--wireless` the bridge is resident, so `pgrep aa-bridge` is true whenever the
  wireless stack is up; accepting it would make the stale-flag self-heal unreachable, which is worse than the case it
  would cover.
- **The box tells the app which mode is live.** `CT_PROJ_MODE = 0x19`, payload `[CT_PROJ_MODE][PM_*]`:

  | Value | Mode |
  |---|---|
  | `0x00` | `PM_NONE` |
  | `0x01` | `PM_WIRED_CP` |
  | `0x02` | `PM_WIRELESS_CP` |
  | `0x03` | `PM_WIRED_AA` |
  | `0x04` | `PM_WIRELESS_AA` |

  All five are reachable (`PM_WIRELESS_AA` since 2026-09-04). `ocbmd` needed no change for it:
  `proj_mode_tick` is `owner().wire_code()` and `handle_ip` connects to whatever target the host
  names, so the wireless transport uses the existing CH_IP relay to the same `127.0.0.1:5277`.
  `ocbmd::proj_mode_tick` emits on change only, throttled to ~2/s once latched, and re-armed on every
  fresh `CT_SUBSCRIBE` so a re-attaching app learns the current mode immediately (same discipline as
  `CT_BT_PHASE`). Additive per the OCBM extensibility rules — frozen envelope, no version bump.
  Result: plugging an Android phone into a box with a subscribed app projects AA with no env var and
  no user action.

### 5. Failure modes closed, and why each mattered

- **CarPlay hijack.** An already-resident `aa-bridge` could claim the box during a live wired CarPlay
  session; the app would park the CarPlay decoder and switch to AA mid-drive while the supervisor
  treated the still-running CarPlay stack as handed off. Neither existing stand-down covered it:
  `carplay_session_live()` gates only bridge LAUNCH, and `apple_on_bus()` goes blind once the iPhone
  role-switches out of `05ac`. Fix: the bridge stands down on `wired-cp` at every point it could
  claim — loop top, immediately before `set_owner` (CarPlay can arm during the multi-second AOAP
  switch), on the unclaimed→client path, and inside the wait loop so a parked bridge notices within
  250 ms. `release_owner_if_ours()` replaced every blanket `clear_owner()`; the bridge had been
  deleting CarPlay's claim during its own cleanup (found by device test).
- **F6 — a bare hub is not a phone.** `phone::classify()` treated every non-Apple, non-root-hub VID as
  an Android candidate, so a hub, dashcam or card reader launched a permanently resident bridge that
  AOAP-probed it forever (the precondition for the hijack above) and suppressed wireless CarPlay.
  `phone::classify(vid)` stays VID-only; hubs are now excluded by `phone::classify_dev(vid, dev_class)`
  (`USB_CLASS_HUB = 0x09`; any other class falls through to `classify`) and by its shell mirror
  `android_phone_on_bus` in `tools/session_supervisor.sh`. `bDeviceClass 0x09` is mandatory in every
  hub device descriptor (USB 2.0 §11.23.1) and never used by a phone — Apple, Android normal mode and AOAP accessories are all
  per-interface `0x00`. Measured on the box: Pixel `vid=18d1 class=00`, root hub `vid=1d6b class=09`.
  `apple_on_bus()` stays VID-only: over-inclusion there fails toward CarPlay.
- **F4 — a crashed app wedged AA.** ocbmd's `CT_HELLO` reattach cleared the output queues but not
  `self.conns`, so a host that died without `CT_STOP` and relaunched inside the heartbeat grace left
  its dead CH_IP socket being pumped while the new host's `IP_OPEN` sat unaccepted in the bridge's
  backlog.
- **F3 — the Android Auto toggle did not reach a running bridge.** `android_auto: false` was read in
  one place only, `session_supervisor.sh::aa_enabled()`, guarding `arm_aa` (the launch). Turning AA
  off during a live session had no effect until the phone was unplugged. It is now also checked
  inside the session loop. *(2026-10-19: the in-session checks read `cfg::aa_withdrawn`, the launch
  gates `aa_requested` — see §1, D1 opt-in.)*
- **F2 and F5** were settled on hardware 2026-08-27 and are closed.
- **Race: `wireless_up` vs AA ownership** — fixed 2026-08-24.

