# Open items and roadmap

> **STATUS:** CURRENT · single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs OPEN, 06; the originals are in git history and in the 2026-08-31 backup. Correct this file in place; do not add a sibling.

Every known-open item in one place, plus the ordered roadmap. An item leaves this file only when it is closed with evidence.

## Wireless bring-up can be skipped for a whole host session (IW416 CCPA, revision 14, 2026-12-22)

Seen once, cause not found. Boot of 02:11:19 UTC (boot default `ocbm`, overlay `20261223T0046Z af54f4b`):
1. At uptime ~65 s a host session pushed its config and sent `CT_STOP` at once; the supervisor then logged
   `host PRESENT + wireless enabled -> CLEAN bring-up` and the detached bring-up exited with no log line
   (`projection_config_ready || exit 0` in `tools/session_supervisor.sh`, because the host-present flag was 0).
2. A second host session (02:13:15-02:16:00) logged `host_config_committed` and `session: host PRESENT`, but the
   supervisor logged no bring-up. No SDIO device, no `mlan0`/`uap0`, no `btd` and no bring-up wrapper process were
   seen; the box was not in the Bluetooth list. `MGMT_RESTART_WIRELESS` (verb 5, acked) did not change it.
3. After a power cycle the same app brought the whole stack up and wireless CarPlay worked.

The `wireless_running` guard is not the cause (no process held `/usr/sbin/btd` in its argv). To do: find why a
host-present edge after a cancelled bring-up does not start a new one; reproduce with connect + immediate close +
reconnect; make the silent exit log a reason; consider making `MGMT_RESTART_WIRELESS` restart the whole stack.
A user sees "no Bluetooth" with a power cycle as the only fix.

## Wired CarPlay does not work on any baseline CCPA (known gap, 2026-11-30)

A box on the mainline baseline (`baseline/`, revision 10 at this date) is wireless-only for CarPlay at run time.
`iap2d` and `iap_role_switch` are installed there like every other part of the one OCBM set
(`baseline/common/shared/ocbm-set`; `tools/ocbm_overlay.sh`, `tools/ocbm_install.sh` and the `baseline/build.sh`
links all take the whole set), but they cannot work: mainline has no `/sys/class/android_usb` / `/dev/android_iap2`
gadget and the phone port is a host port (`baseline/README.md` §7.0e). `projection_up.sh` reports it unsupported
("wired CarPlay not supported on this kernel", exit 2). Closing it needs a mainline phone-port gadget path for
`iap2d`; it is never a reason to leave a part out of an install.

Related fix, same day: the supervisor ran a wired `arm()` with no phone attached on the first ticks after a
host-present edge or a wireless session ending (its gate keyed off a 3-tick-debounced "absent", and a live wireless
session counts as present). `arm()` now requires `wired_phone_present` (`tools/session_supervisor.sh`), and the
presence logs say "over wireless" when the phone is not on the bus.

## SBC/Pi wired CarPlay is not fully documented (2026-11-27)

The owner states it was tested on SBC/Pi. Record in the owning documents: the tested boards and OS/kernel, how the
phone-facing port switches between host and gadget (kernel and device-tree settings, commands), the gadget functions, the
`iap2d` transport used (the in-tree `box/iap2d` opens `/dev/android_iap2`), the MFi source and the power arrangement.
Current statement: [../ocbm/01_ROLES_AND_MFI_SOURCE.md](../ocbm/01_ROLES_AND_MFI_SOURCE.md#projection-support-and-hardware-requirements).

## CarlinkAndroid has no Android Auto engine (2026-11-27)

(superseded 2026-11-30: `:app` has an Android Auto engine, package `com.carlink.aa` (`AaController`, `AaSession`,
`AaTls`, `AaWire`, `AaCapability`, ported from `host/MacHost/carlink_macOS/AA/`); `CarlinkManager` starts it on the
box's `PM_WIRED_AA` / `PM_WIRELESS_AA` mode event, and `VehicleConfigYaml.kt` pushes `android_auto: true` only when
the build carries the head-unit credential (`AaTls.credentialPresent`), else `android_auto: false`. See
[../ocbm/01_ROLES_AND_MFI_SOURCE.md](../ocbm/01_ROLES_AND_MFI_SOURCE.md#projection-support-and-hardware-requirements).)
Still open: no wired or wireless Android Auto run of this engine is recorded in this file.

## State at 2026-10-28

Commits on `main` that day: `bd78cef` (licence and credit: `baseline/` is derived from f-io/LIVI and is
GPL-3.0-or-later; the rest of the repository is Unlicense), `b4fd149` (documentation corrections across the
corpus), `c9fbbb9` (comments only, no code change), `6eb4e92` (`tools/sync_mirror.sh` now publishes
`git archive HEAD`, has `--dry-run` and an explicit `--push`, and protects three kept baseline images under
`ccpa/backup/base/` from `--delete`; that folder moved to `boards/ccpa-imx6ul/stock/` on 2026-11-03, see
`tools/README.md` for the one-time mirror rename).

The publication mirror (`$OCBM_MIRROR`, outside the repo) holds one local sync commit that is not pushed. The
baseline project is judged ready for OCBM work (owner, 2026-10-28).

Not part of those commits: the owner's in-flight uncommitted work (`crates/vendor/receiver/src/events.rs`,
the `host/gm_ccpa` app, `docs/04_SYSTEM_MODEL.md` and `docs/06_BRINGUP_RUNBOOK.md`, the new `assist/`
directories).

Open as of this date, one line each (detail stays with the owning document):

- Publication of the mirror: three already-published commits contain session-scratch paths and need a history
  scrub, then either a force-push or a plain push. Awaiting the owner's go.
- Removal of the 36 session-trailer commits (see Settled) from ocbm by a local rewrite. Last step;
  it changes every cited commit hash.
- NCM PID `1314:2d10` is decided but not in the host tables (`USBDeviceManager.swift`, `MessageTypes.kt`,
  the Android `usb_device_filter.xml`) nor in `baseline/common/usb-ids.conf`, which still sets
  `USB_NCM_PID=0x1520`.
- D14 usb-mode persist/trigger file (design in the C2Air research repo `docs/userspace-spec.md`): on the CCPA
  mainline baseline it is implemented as `usb-mode default ncm|ocbm` (a `usb-mode` file in the persist archive,
  revision 8, `baseline/README.md` §2.8); `ocbmd` `MGMT_ENTER_NCM` runs `OCBM_ENTER_NCM_CMD` when set (the overlay's
  `ocbmd-launch` sets it to `usb-mode default ncm`) and still writes the sticky `/script/ncm_only` elsewhere (stock
  firmware, C2Air).
- musb RX-flush upstream patch, and `ocbmd` queued reads for FunctionFS.
- Baseline OCBM mode (revision 6 kernel + revision 7 rootfs, 2026-10-30, `baseline/README.md` §2.8/§7.0c/§7.0d):
  FLASHED on the IW416 unit; the OCBM link is proven end-to-end against the GM radio's `gm_ccpa` app (HELLO/ACK, CH_MFI
  cert + sign, MGMT_INFO, SETTIME, SUBSCRIBE, heartbeats, CH_LOG, CH_FILE pulls, CT_STOP) and against `ocbm-host` on a Mac
  from the flashed revision-7 image (ECHO incl. every 512-multiple frame size up to 64 KiB, RTT, MFI, CH_CONSOLE, CH_FILE
  push + pull, CH_IP, session, a 13-minute soak; revision 6's relay lost a lone 512-byte host → device frame, fixed in 7).
  **Revision 8 (2026-10-30, `baseline/README.md` §7.0e): OCBM is the boot default**, ocbmd/btd/carplayd + the stock
  supervisor and radio seam came from the separate OCBM overlay in the rootfs MTD's last 0x460000 B *(that overlay
  was an incomplete install, predating Rule #1, and is not a supported configuration; the overlay now carries the
  whole OCBM set)*, and the GM radio
  app links automatically after every boot (8 consecutive hands-off reboots); a SUBSCRIBE brings Bluetooth up and starts `btd`
  (`BOX_HEALTH 0x51/0x53`). Wireless CarPlay end to end, the 0x5703 WIFI_HANDOFF to the vehicle
  hotspot and the bond store across a reboot were measured on the baseline with a bonded iPhone (`baseline/README.md`
  §7.0f, 2026-10-30: first video frame +21.9 s, Bluetooth auto-connect with the bond restored by `rc.ocbm`, then
  WIFI_HANDOFF). Left: a fresh iPhone pairing on the baseline; HFP SCO
  setup after `btd`'s controller reset has no baseline mapping; wired CarPlay (`iap2d`) cannot run on the mainline
  gadget stack; host-driven MGMT_ENTER_NCM not exercised end to end (its command, `usb-mode default ncm`, was).
- Every MFi signing path must handle both signature lengths (CCPA 128-byte RSA, C2Air 64-byte ECDSA).
  The local signing paths handle both: MFi-SAP (`crates/vendor/mfi/src/sap.rs`) signs a SHA-256 digest and requires
  a 64-byte signature for a compact AuthV3 certificate; `carplayd`, `iap2d`, `ocbmd`, `mfi_local.rs` and
  `mfi-i2c-local` read the protocol major (register 0x02, `mfi_wire::hardware_auth_v3`) and accept only 64 bytes on
  major 3; `gm_ccpa`'s relay signer maps a 20-byte digest to 128 and a 32-byte digest to 64. `SIG_LEN` = 128 remains
  only as the 20-byte-digest (major 2) length. Remaining gap: the MFI1 remote transport (`mfi_wire::client::sign`,
  `box/mfid`) accepts only 20-byte digests, so `CARPLAY_MFI_ADDR` cannot serve AuthV3 (64-byte) signing.
- Android Auto TLS issuer check is log-only in all three AA hosts (`log_peer_certificate_issuer` in
  `host/aa-headunit/src/tls.rs`; macOS `AATLS.logPeerCertificateIssuer`, called from `AASession`; CarlinkAndroid
  `AaTls.logPeerIssuer`, called from `AaSession`). Owner decision 2026-10-28 (`docs/androidauto/00_ARCHITECTURE.md`):
  enforce it; not implemented.
- USB DMA test on the C2Air (specified in the C2Air research repo).
- The `radio` script `MODS` unload-list fix (`bd78cef`, Bluetooth core modules) is untested on hardware.


## Settled — do not re-raise

- **`boards/rpi4-aaos/evidence/hostapd_5g.conf` carries a `wpa_passphrase`, and that is accepted.** The value is
  a deliberate placeholder for a bench AP and protects nothing. Accepted by the owner 2026-08-31, including the
  case where either repo gains a remote. No rotation, no history scrub. Flagging the key *name*
  `wpa_passphrase` without reading the value is not a finding (three audits have done so).
  Different case (2026-10-08): gm_ccpa's head-unit credential was NOT a placeholder; it is removed from source
  (OD-7A) and the owner chose no rotation/scrub.
- **ocbm history carries assistant-session trailers and conversation links from the gm_ccpa
  subtree import, until a planned local history rewrite removes them.**
  - Source: `host/gm_ccpa` was imported as a subtree on 2026-09-08 (`b049810`) with 36 commits dated
    2026-08-09 to 2026-08-14 that carry both a session trailer and a conversation link; `git log --all` on
    main finds them. The former sibling gm_ccpa repo is no longer a working tree; it is kept as an archived standalone checkout
    outside the repo, the archive of record for `evidence/` and the pre-merge history.
  - Owner decision 2026-10-28: the owner removes them with a later local rewrite of ocbm, which is not pushed
    anywhere. The publication mirror blocks them through its pre-push hook.
  - Never push the working repository itself (only the mirror is published).
  - Write neither pattern out literally in a doc: the hook scans added CONTENT as well as commit messages, so a
    sentence quoting them blocks the push.
  - The rewrite does not resolve the gm_ccpa credential question in the item above; that stays the owner's
    recorded decision.
  - (2026-10-28 correction: this entry previously said there were none, verified 2026-08-31.)

## Open items

<!-- absorbed: ../ops/04_OPEN_ITEMS.md -->

**Index for the CCPA / CarPlay / host-app workstream: one line per item plus a back-pointer. Not a spec
and not a plan.** Detail, reasoning and wire evidence stay in the owning documents; nothing here
supersedes, replaces or closes anything. (Source: a 58-document flat corpus, consolidated 2026-08-31 into
the categorized `docs/` tree, seven categories today.)

**Other open lists, not duplicated here:** `baseline/README.md` section 7 (the mainline-kernel
baseline image: open items, measurements, verification); `docs/boards/00_PI_AAOS_PORT.md` section 6 and
`docs/boards/03_BRINGUP_RUNBOOK.md` section 5 ("What is NOT done", the Raspberry Pi / AAOS port); and, for
the C2Air (a different box: Allwinner V821, riscv32), `boards/c2air-v821b/README.md`, plus the C2Air research
repo's `docs/kernel.md` section 9 (outside this tree; path not located on 2026-10-28, so UNVERIFIED from
here).

**Verification:** every item below was re-verified against the working tree on 2026-08-16 by the
command on its `Verified open` line, and re-audited against code and git on 2026-10-28. The 2026-10-28
pass closed or corrected the items marked so below (inline, dated). At the first pass the source
documents were up to five weeks old and many of their "open" items had shipped.
- Items the documents still call open but the code shows closed: [Found closed](#found-closed--documents-still-call-these-open).
- Items not settled either way: [Unverified](#unverified).

**Conventions:** anchors are **symbols and greppable strings, not line numbers** (line numbers drift and
were the corpus's largest source of false claims). Grouping is by subsystem. The former "DO NOT" section
and "Phase 1-4" catalogue that some items below refer to no longer exist in this file.

**Scope note.** Owner-decided WONTFIX items are recorded under
[Closed by decision](#closed-by-decision--do-not-re-plan-these) so they are not re-planned as work.
Superseded *design positions* (box-owned `/info` policy, the `/tmp/carplay_metadata` lever as a
canonical control, box-autonomous page-on-boot) are **not** open items and are not listed;
[06_CORRECTIONS_LEDGER.md](06_CORRECTIONS_LEDGER.md) carries those. Statements below about the box
(I2C MFi chip, jffs2 rootfs, supervisor) are about the CPC200-CCPA (NXP i.MX6UL, ARMv7) unless they say otherwise.

---

### Box daemons — `ocbmd` / `carplayd` / `iap2d` / the supervisor

> *(2026-10-28: this block referred to a "Phase 4" catalogue of ten code defects that is not in this file.
> Of the three it named: the missing `iap_role_switch` install is CLOSED (`tools/ocbm_install.sh` manifest
> lists `boards/ccpa-imx6ul/tools/iap_role_switch.armv7` -> `/usr/bin/iap_role_switch`); the CT_HELLO
> `out_console` resync and `boards/ccpa-imx6ul/rootfs/script/custom_init.sh` calling
> `/script/start_bluetooth_wifi.sh` (the call exists) were not re-evaluated and are UNVERIFIED. The other
> seven defects are not recorded anywhere recoverable.)*

- **F4/F5 lever tranche — IN TREE 2026-10-19, NOT DEPLOYED, bench checks pending.** (F5) every
  env / flag-file lever is no-config-only: `/tmp/cornermask_test`, `/tmp/logtransfer_test`,
  `/tmp/mainbuffered_test`, `CARPLAY_APP_SETUP=1` (`receiver::levers::SubordinateLevers`) and
  `/tmp/carplay_viewarea2` (`DeviceConfig::host_configured`) — owner decisions D2/D3,
  docs/carplay/04_CAPABILITIES_AND_CONFIG.md §2. (F4) Android Auto is explicit opt-in on the box
  (D1, `box_common::cfg::aa_requested` / `aa_withdrawn`, supervisor `aa_enabled`, btd SDP record +
  channel-4 accept); the Android host then emitted `android_auto: false` + `wifi_ap: true` (since 2026-11-30
  `android_auto: true` when its AA engine's credential is present), the macOS host emits `wifi_ap:` unconditionally. Close with the hardware checks (iPhone wired + wireless,
  Pixel wired AA, AA toggle off mid-session, ocbmd restart during AA, stale `/tmp/cornermask_test` /
  `/tmp/logtransfer_test` with the app pushing `false`, SDP browse with `android_auto: false`).
  Known limits left open: btd evaluates the AA SDP record when its SDP server starts, so turning AA
  ON with the radios already up needs a wireless restart before Android phones see the record (the
  channel-4 accept re-checks every connect regardless); a resident `aa-bridge --wireless` is not
  reaped when AA is turned off (it refuses every phone; wireless_down reaps it).
- **`wireless_up` held for wired Android Auto left wireless CarPlay down — FIXED IN TREE 2026-10-19
  (extra to F4/F5), bench check pending.** `wireless_up` returned at its AA choke point without
  recording anything, and every caller is an edge, so unplugging the Android phone left wireless
  CarPlay down until the app reconnected. It now sets `_wl_held_for_aa`, and the supervisor main
  loop re-runs `wireless_up` once the hold has been clear for `WL_AA_RETRY_TICKS` consecutive
  ticks and no `wireless_rebring_at` settle is pending (log: `wired Android Auto hold clear for 15
  ticks -> retrying the suppressed wireless bring-up`). `WL_AA_RETRY_TICKS` = `AA_ACCESSORY_WAIT_S + 3` = 15:
  during a slow AOAP switch the phone is off the bus and no owner flag is set for up to aa-bridge's 12 s
  `wait_for_accessory`, so 5 ticks (the first cut, review 2026-10-19) was too short; recovery after a real
  unplug takes ~15 s. Waiting for the pending post-restart settle keeps the retry from racing
  wireless_down's detached rmmod. NOT fixed, and UNVERIFIED (code read only): the sibling case looks equally unrecorded —
  a host-present edge that arrives while a WIRED iPhone is already plugged (Hot-Handover off) is
  suppressed by the same function, A2's rising edge then finds no stack to tear down and so never
  sets `radios_yielded_to_wired`, and the falling edge restores nothing after the unplug. A2's own
  comment says the restore claim is conditional on purpose, so this needs an owner call, not a patch.
- **Host-app controls waiting on box verbs (2026-09-25, from the Android Settings → OCBM audit;
  app side landed in `host/CarlinkAndroid`, see `host/CarlinkAndroid/docs/ui-and-controls.md` "Dashboard actions").**
  The app hooks exist and are capability-gated; NOTHING below is implemented box-side, and no verb
  id is assigned. Proposed shapes:
  [../ocbm/00_PROTOCOL.md](../ocbm/00_PROTOCOL.md) ("Proposed MGMT verbs").
  1. **`MGMT_DISCONNECT_PHONE`, transport-aware, plus a capability bit.** Problem: the app's
     Disconnect Phone has no matching verb. OCBM's six MGMT verbs are
     the `MGMT_*` constants in `crates/ocbm-proto/src/lib.rs`, dispatched by `handle_mgmt` in `box/ocbmd/src/main.rs`; the
     Android button used to send `MGMT_RESTART_WIRELESS` instead (nothing for a wired phone, a
     whole-stack bounce for a wireless one). Proposed semantics: WIRED: end the CarPlay session and
     soft-detach / re-attach the phone-facing USB gadget so iOS sees an unplug (the un-CONFIGURED
     edge `iap2d` already exits on, per docs/carplay/05_METADATA_AND_CONTROLS.md §5.2; `projection_up` respawns it);
     WIRELESS: drop that phone's BT ACL + Wi-Fi session WITHOUT `wireless_down` (btd's control port
     already addresses one phone, the protocol header of `crates/vendor/wireless/src/control.rs`); BOTH: a reconnect
     hold-off so the phone does not re-page at once, `MGMT_ACK` 0/1, and a `CAP_*` bit in
     `HELLO_ACK` so a host can enable the button. App hook waiting: `OcbmClient.supportsPhoneDisconnect`
     (one line: `caps and CAP_<bit> != 0`) → `OcbmClient.disconnectPhone()` →
     `CarlinkManager.disconnectPhone()` → the Control-tab button enables itself and its
     "Requires adapter firmware support" line disappears; no UI edit. Acceptance: wired session,
     press Disconnect Phone → iOS ends CarPlay within ~2 s, box emits `SEV_PHONE_ABSENT` then
     `SEV_PHONE_PRESENT`, no re-arm during the hold-off, the phone reconnects on its own afterwards;
     wireless session, same press → `BT_PHASE IDLE`, `PROJ_MODE NONE`, hostapd and hci stay up
     (no `wireless_down` in the supervisor log), the phone re-pages after the hold-off.
  2. **`MGMT_CONNECT_DEVICE [ascii MAC]` — targeted connect.** Problem: a Phones-tab card tap used
     to send `MGMT_RESTART_WIRELESS` (wrong with two bonds, a radio bounce for a wired phone); the
     cards are information-only until this exists. The macOS Phones pane (`OCBM/PhonesModel.swift`; bonded and
     identified phones, session history from `sessionState` records, forget / restart wireless) is information-only
     for the same reason (`docs/host/00_MACOS_HOST_APP.md`). Evidence: btd's control port already has
     `{"cmd":"connect","address":..}` (`crates/vendor/wireless/src/control.rs`, `handle_request` `"connect"` arm)
     next to the `pair_answer` verb (its `"pair_answer"` arm) that ocbmd already relays (`send_pair_answer`,
     `box/ocbmd/src/main.rs`); the MGMT relay is the only missing piece. Semantics: forward
     to btd, `MGMT_ACK` 1 when the MAC is not bonded. App hook waiting: re-add
     `CarlinkManager.connectToDevice(mac)` → `mgmtAction(MGMT_CONNECT_DEVICE, mac)` and the card's
     `onTap`. Acceptance: two bonded phones in range, tap B → `BT_PHASE LINK_UP` →
     `CT_PHONE_IDENT.deviceID == B`.
  3. **"Phone drop on host re-SUBSCRIBE" (`PROJ_MODE NONE` then `SESSION_EVENT PHONE_ABSENT` after
     an app relaunch) — NOT reproduced, 2026-09-25.** Three timelines, all wired, the phone never
     left the bus in any: (a) kill-without-STOP relaunch (`adb install -r`): SUBSCRIBE → stale
     `WIRED_CP` replay → `NONE` +2.5 s (the box's forced re-arm teardown) → `WIRED_CP` +4.5 s →
     video +6.8 s; (b) clean CT_STOP then a 27.6 s gap (activity destroyed, relaunched): SUBSCRIBE →
     `NONE` immediately (box already idle) → `WIRED_CP` +2.5 s → video +4.3 s; (c) the app's
     clean-slate reset (CT_STOP, 6 s wait, new nonce): SUBSCRIBE → `NONE` immediately →
     `WIRED_CP` +5.2 s → video +7.1 s. After a clean STOP plus ≥ 6 s the box is idle at
     re-SUBSCRIBE and `PROJ_MODE NONE` is the replayed CURRENT state, not a transition. The host
     returning "before teardown completes" is only the (a) shape, which still kept the phone.
     If `PHONE_ABSENT` recurs, look at the supervisor's L1 `phone_reset` rung
     (`tools/session_supervisor.sh`, `escalate`) and the gadget un-CONFIGURED edge, not at host timing.
  4. **A/V session key re-issue to a re-SUBSCRIBE — implemented, not tested on device.** Mechanism:
     `docs/carplay/06_AV_PIPELINE.md` §2. Device test: with carplayd alive, starve the
     heartbeat past `HEARTBEAT_GRACE` (10 s), let the client re-SUBSCRIBE, and check that a fresh seam key
     arrives (`onSessionKeyed`, the lanes' `keys=` counter) before any A/V frame. Wireless C2Air (overlay
     `20261208T1307Z` (`1b95da1`), macOS app CFBundleVersion 17): not reachable; an app relaunch, graceful or
     `kill -9`, tears down the whole wireless stack (ocbmd `host instance changed while present … will re-arm`,
     `[sup] host GONE (or wireless disabled) -> tearing down COMPLETE wireless stack`), so the re-issue branch does
     not run. Wired path: not tested on device.

- **No inbound `stopSession` handler.** The box declares a five-value `stopSessionReasons`
  vocabulary and then ignores the command; `disconnectReason` plumbing to the supervisor follows
  from the same gap. Both halves sit behind `CARPLAY_SESSION_MGMT`, so shipping the declaration
  without the handler would be worse than not declaring it.
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §10 ("the single highest-value fix"). Verified open 2026-08-16:
  `grep -rn "stopSession" crates ccpa` → three hits, all declaration-side (`info.rs`
  `stopSessionReasons`, an `av.rs` comment); nothing in `session.rs`'s `fn command`.

- **`isRemoteControlOnly`, `sessionUUID`, `sessionCorrelationUUID`, `hijackID` are never read.**
  `isRemoteControlOnly` is a protocol-native holding pattern where ours is improvised, and
  `sessionCorrelationUUID` is confirmed live on the wire.
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §10. Verified open 2026-08-16:
  `grep -rn "isRemoteControlOnly\|sessionWillBeHijacked\|sessionCorrelationUUID\|hijackID" crates ccpa host`
  → zero hits; `sessionUUID` appears only in a doc comment.

- **P2 lifecycle: `CT_SESSION_EVENT` was never widened to `[state][reason]`.** Every emitter and
  every consumer on all three hosts still sends and parses exactly two bytes, so the box cannot
  stream real lifecycle state or a failure reason to the app.
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §Phasing, [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-11-1`. Verified open 2026-08-16:
  `grep -rn "CT_SESSION_EVENT" --include="*.rs" --include="*.swift" --include="*.kt" .` → all
  emitters are `&[p::CT_SESSION_EVENT, sev]`, all consumers gate on `l >= 2`.

- **P2 lifecycle: no single reason-carrying finalize.** `AvSession::teardown` takes only the request
  plist and `reset()` only `&self` — no `OSStatus`-style reason is threaded from clean stop, failure
  or `Drop`, so a failed teardown is indistinguishable from a clean one.
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §"Supporting layers", `R-11-1`. Verified open 2026-08-16:
  `grep -n "fn teardown" crates/vendor/receiver/src/session.rs` → no reason argument on either arm.

- **P2 lifecycle: the `ccpad` Rust supervisor daemon does not exist.** Supervision is still the
  hardened shell loop; the strategic endpoint (dependency DAG, real `fork`/`waitpid`, one
  `::respawn:` entry) has no crate and no binary.
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §"Formalization & strategic direction", `R-11-1`. Verified open 2026-08-16:
  `grep -rn "ccpad" --include="*.rs" --include="*.sh" --include="*.toml" .` → zero hits.

- **Multi-second blocking I2C still runs with the tunnel's `SESSION` mutex held.** The structural fix
  (compute the action, drop the guard, run the MFi op, re-acquire, re-validate) was never written, so
  a chip stall blocks the RCS reader, the event handler, `POST /command` and teardown.
  Source: `docs/ops/05_AUDITS.md` §8 "Still open". Verified open 2026-08-16:
  `grep -n "SESSION\|execute(" crates/vendor/receiver/src/iap_tunnel.rs` → `execute` is called inside
  the `plock(&SESSION)` guard and calls `mfi_retry("cert", …)` straight into the chip.

- **Artwork duplicate-fragment corruption — the iAP2 link layer still has no duplicate-sequence
  suppression.** An over-length buffer is emitted as a corrupt JPEG and acknowledged `Success`, with
  only an `[art] OVERLONG` log line; the fix was designed and deferred to a Phase 2 that never ran.
  Source: `docs/ops/05_AUDITS.md` §4, `docs/ops/05_AUDITS.md` §"Where the agents corrected the audit" (I2). Verified open
  2026-08-16: `grep -ni "duplicate\|dup_seq\|seen_seq" crates/vendor/iap2-core/src/link.rs` → no
  dedupe; `peer_seq` is only assigned.

- **`CT_INPUT_NACK` was never built.** The box still silently discards `CH_INPUT` while the host is
  GONE, with no instant notification back to the host.
  Source: `docs/ops/05_AUDITS.md` §"Also deferred", `docs/wireless/01_BT_AND_RADIO.md` §3. Verified open 2026-08-16:
  `grep -rn "CT_INPUT_NACK\|INPUT_NACK" crates ccpa host` → zero hits.

- **`av_dropped` / `lo_dropped` are stderr-only.** The app's adapter/management tab polls `MGMT_GET_INFO`, so the
  two backpressure counters that matter most for diagnosing A/V loss are invisible to the only UI
  that polls the box.
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §3. Verified open 2026-08-16:
  `grep -n "fn box_info_json" -A45 box/ocbmd/src/main.rs` → neither counter is in the emitted JSON.

- **`wireless_down` may orphan the bring-up's forked children — PARTLY STALE (2026-10-28).** The
  teardown branches `pkill` only `btd`, `carplayd` and the `btmon` bench lever (`rx-connect` was merged
  into `carplayd` 2026-09-08). The 2026-08-16 wording named `wlan_on.sh`, `bt_on.sh` and
  `attach_bluetooth.sh` as survivors, but `wireless_up` no longer calls the first two: bring-up runs
  `radio_hal.sh wifi_ap_on` and `radio_hal.sh bt_on` in a detached wrapper (`tools/session_supervisor.sh`).
  Whether children forked by `radio_hal.sh` (the vendor attach helper) can survive a teardown was not
  checked: UNVERIFIED. A plain `pkill` fix triggers the IW416 wedge the file warns about elsewhere; a lock is
  the likely fix.
  Source: `docs/ops/05_AUDITS.md` Finding B. Verified open 2026-08-16:
  `grep -n "pkill" tools/session_supervisor.sh`; re-read 2026-10-28.

- **Sub-16-byte opcode-0 screen bodies — not tested on device.** Rule: `docs/ocbm/00_PROTOCOL.md` (`seq` paragraph).
  Open: no capture shows a phone sending such a body.

- **`POST /feedback` reply schema — implemented opt-in, schema unverified.** Reply conditions:
  `docs/carplay/02_SESSION_LIFECYCLE.md` §8. Open: the `{streams: [...]}` schema is [3P] (LIVI `feedback.rs`); which
  CarPlaySDK message owns `timestampRawNs`, `streamConnectionID`, `sampleTime` is not established; iOS handling of the
  reply is not tested on device.

- **Resource arbitration is a one-shot `takeScreen` at RECORD and is never revisited.** There is no
  untake, no release and no re-negotiation, where both reference implementations model this as a
  stateful two-party negotiation.
  Source: `docs/carplay/05_METADATA_AND_CONTROLS.md` §II.2, `docs/carplay/02_SESSION_LIFECYCLE.md` §Summary item 2. Verified open 2026-08-16:
  `grep -rn "send_take_screen" crates ccpa` → one definition, one call site, no untake emitter.

- **`send_command` does not enforce Apple's `sessionStarted` gate.** Deliberate and documented, but a
  known deviation from `AirPlayReceiverSession.c`'s `require_action_quiet(inSession->sessionStarted, …)`
  that has never been tested either way, and one of the two remaining explanations for the
  `limitedUI` no-op.
  Source: `docs/carplay/03_SDK_GROUND_TRUTH.md` §10 ("untested rather than refuted"). Verified open 2026-08-16:
  `grep -n "session_started" crates/vendor/receiver/src/events.rs` → checked only inside
  `modes_changed_tunnel_nudge()`; `pub fn send_command` has no check.

- **The `carplayd → :9001 → ocbmd` forward path is still local TCP loopback.** The copy elimination
  (unix socket / `splice`) that the 4K@60 track lists as "next" has not started.
  Source: `docs/host/00_MACOS_HOST_APP.md` §"4K@60 optimization track" item 4. Verified open 2026-08-16:
  `grep -n "TcpListener\|UnixListener" box/ocbmd/src/main.rs` → all five A/V seams are
  `TcpListener::bind(("127.0.0.1", port))`; no `UnixListener`, no `splice`.

---

### CarPlay capability surface — the app-pushed config the box does not yet act on

> The machine-readable inventory of this workstream is the `EMITTED_BUT_UNREAD` constant
> asserted by `every_emitted_key_is_parsed_or_knowingly_ignored` in
> `crates/vendor/receiver/src/vehicle_config.rs`. It names every key both host apps emit that nothing
> on the box reads. Grep that first.

- **Box-side `in:` token validation refuses only `opus_*`.** Other unserved `in:` tokens are refused only by the macOS
  app. Rule: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §2a.

- **Seven `accessoryConfig` capability keys are still dropped by the box serde gate.**
  `enablesVideoPlayback`, `enablesEnhancedSiri`, `enablesUIContext`, `enablesUISync`,
  `enablesFileTransfer`, `enablesVehicleDataProtocol` and `enablesDCX` reach the box in YAML from
  both host apps and are silently discarded. Adding a field is one line; it must land only in the
  commit that makes the box act on it.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` TL;DR, [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-53-2`. Verified open 2026-08-16:
  `grep -n "serde(default, rename" crates/vendor/receiver/src/vehicle_config.rs` → `AccessoryConfig`
  declares exactly nine keys, and the same seven are listed under `EMITTED_BUT_UNREAD`.

- **`focusTransfer` is advertise-half-armed — no SETUP `enabledFeatures` echo.** The lever and the
  per-view `/info` flag landed, but no SETUP author pushes the `"focusTransfer"` token, so iOS can
  never negotiate it; runtime focus (`accessoryAcquireFocus` / `deviceOfferFocus` /
  `initialFocusOwner`) is entirely absent.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §1, `R-49-4`. Verified open 2026-08-16:
  `grep -n "feats.push" crates/vendor/receiver/src/session.rs` → eight tokens, none of them
  `focusTransfer`; the same six-token list appears in `VehicleConfig.swift` and `setup_driver.rs`.

- **`uiContext` is completely unimplemented on the box.** No serde field, no lever, no
  `uiContext*URLs` keys in `/info`, no echo, no `changeUIContext` emitter — only an app UI stub.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §3, `docs/carplay/03_SDK_GROUND_TRUTH.md` §5. Verified open 2026-08-16:
  `grep -rn "uiContext\|changeUIContext" --include="*.rs" crates ccpa` → zero hits outside
  `vehicle_config.rs` test fixtures.

- **RCS stream-130: LogTransfer and CarPlayClusterControl frames are not routed.** Their SETUPs are
  accepted as streams; frames are logged and dropped. Admission per client type:
  `docs/carplay/05_METADATA_AND_CONTROLS.md` §1.2.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §"Shared infrastructure" 2. Check:
  `grep -n "fn admits_130\|fn relays" crates/vendor/receiver/src/ds_relay.rs` (a client type listed in the
  pushed `data_streams.relay` is relayed to the host instead).

- **`mainBufferedAudio` Phase B (accept + forward the stream) is unbuilt.** Phase A advertise+echo
  landed and is wired-device-proven; SETUP phase 2 still falls through to the "NOT IMPLEMENTED —
  omitted" arm for MainBuffered/AuxIn/AuxOut, so no buffered audio can arrive. For CarPlay the
  `mainBufferedInfo` shape and the MainBuffered stream-type number are unmeasured; the same iPhone's
  plain-AirPlay buffered stream is measured as type 103 with a known packet layout
  (`docs/carplay/06_AV_PIPELINE.md` `mainBufferedAudio` item, `docs/ocbm/02_AIRPLAY_ONLY_MODE.md` §4.5–§4.6).
  The wireless CarPlay arm was never captured. Unverified: CarPlay uses the same type and layout.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §5, `docs/ops/04_OPEN_ITEMS.md` step 6. Verified open 2026-08-16:
  `grep -n "Still unimplemented and therefore omitted" -A3 crates/vendor/receiver/src/session.rs`.

- **`vehicleDataProtocol` / VDC route-sharing: Navigation accessory answered; open items below.**
  State: capability status row 4 in `docs/carplay/04_CAPABILITIES_AND_CONFIG.md`; reply layout and
  device results: `docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6.

  | Item | Status |
  |---|---|
  | `vehicleStateProtocolInfo` value shape | Partly [3P]; Apple value types not extracted (`docs/carplay/03_SDK_GROUND_TRUTH.md` §6) |
  | [3P]-only reply points (−6735 for an unknown command and the other [3P] rows) | No Apple source read (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6) |
  | `caraccessoryd` `echo timeout` lines with echo sent | 0 lines in two wireless runs with the echo carrying the phone's value bytes (overlay `20261208T1203Z`, app build 16; overlay `20261208T1307Z`, app build 17); lines present in runs with a re-encoded echo (app build 14). Attribution to re-encoding: inference, unverified. Counts: `docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6 device results |
  | `locationThreshold` meaning | Unknown (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6) |
  | `'rply'` to an inbound VDP `'sync'` | Open: the app logs it and sends none; the relay carries `'rply'` (`DS_DATA` kind) but the payload shape is unresolved (`docs/carplay/05_METADATA_AND_CONTROLS.md` §5 item 1) |
  | RCS message ceiling | ceiling = `datastream::MAX_RCS`, behaviour both directions: `docs/ocbm/00_PROTOCOL.md` DATASTREAM (`DS_ERR` 5); observed message sizes: `docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6. Longer routes: not tested |
  | macOS app restart mid-session | Phone registrations and stream lanes are app memory: a restarted app has none until the phone registers again; `updateNotify` for car-side changes is not sent meanwhile. Phone re-registration behaviour: not tested |
  | Android hosts | `CH_DATASTREAM` constants only (`OcbmProto.kt`); no relay end, no VDP responder, no push of the three keys |
  | Host-side raw frame capture | None: neither the box nor the macOS app writes VDP messages to disk; `get vdp` / log lines only |
  | Frames on VehicleDataProtocol (low priority) | Not observed (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6) |
  | Catalog and add-on accessories (VehicleMotion … NowPlayingInformation 768–2830; Seat 3840, Media 4096, ClusterContent 3072, ClusterNotifications 3328), writable / controls, `uiSync` | Opt-in in code (`set ultraprobe.*`); every type id, format, unit code [3P] LIVI only, no Simulator schema. On device: VehicleMotion / DriveState not allocated; in an Ultra session with every add-on on (app build 29) Climate / Seat, Media / NowPlayingInformation, ClusterContent, ClusterNotifications and Navigation allocated, caraccessoryd `accessoriesCount=6` for 7 advertised (absent one not determined); `uiSync` stream opened, no responder (CarPlay Ultra item below); the other catalog accessories not tested. Catalog and results: `docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6 |

  OPACK width/nesting caveats: `docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6.

- **`videoPlayback` is inert and blocked on an Apple-approval-only entitlement.** No lever, no
  `/info` advertisement, no `lunaConfig`/`videoPresetSizes`, no echo. The non-code action is
  requesting `com.apple.developer.carplay-video`; the `/info` wire shape is also uncaptured.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §7. Verified open 2026-08-16:
  `grep -rn "videoPlayback\|lunaConfig\|videoPresetSizes" --include="*.rs" crates ccpa` → only
  `vehicle_config.rs` test fixtures.

- **`fileTransfer` (theme asset receive): open points.** Transfer works on device (macOS app option, wireless;
  `docs/carplay/05_METADATA_AND_CONTROLS.md` §1.9). Open: `fileTransferInfo` expected keys (`{}` accepted); the
  data the header `signature` covers and verification of `certificate` / `signature`; `additions` content; use of
  the received package by the accessory; wired run; Android hosts (no receiver).

- **CarPlay Ultra (cluster / `uiSync` / theme): the phone reports `ultraEnabled=YES` with lever set B below; Climate,
  Radio and Vehicle apps shown on the CarPlay home screen with the VDP add-ons on; cluster stream stalls after 11–53
  frames, cluster window black; open.**
  In code (all off by default; pushed keys `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §What's applied vs parse-only):
  `/info` `displayPanels` / `uiSyncInfo` / `fileTransferInfo` via `info_extensions` (served whenever pushed);
  `uiSync` / `fileTransfer` SETUP tokens when proposed; `CarPlayUpdateData` theme asset receive in the macOS app
  (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.9); `data_streams.relay_unlisted_except` client-type probe
  (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.2); `display_uuids`; `0x4300` → `0x4301` with `theme_asset` and
  Identify `TransportSupportsThemeAssets` (Bluetooth and AirPlay-tunnel arms) under `carplay_start_session` (`docs/carplay/02_SESSION_LIFECYCLE.md` §4.5);
  manual theme catalog fetch in the macOS app (`docs/host/00_MACOS_HOST_APP.md`). Owner decision D7: the catalog fetch
  is a manual test tool; the target source of theme assets is the iPhone. macOS app builds 25–28: cluster display
  identifier probe `ultraprobe.clusteridentifier panel|info` and cluster knob HID `cluster_knob`
  (`docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §What's applied vs parse-only); theme display geometry, cluster video
  window, main view-area fit (`docs/host/00_MACOS_HOST_APP.md` CarPlay Ultra presentation); VDP add-ons
  `climate.full`, `radio`, `clusterContent` (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6).

  Device results, build-18 run (C2Air overlay `20261208T1439Z`, `fc60057`; macOS app CFBundleVersion 18; iPhone19,2 iOS 27.3, wireless):

  | Step | Result |
  |---|---|
  | D4 vehicleMotion, driveState; D5 audioSettings | phone registered only the 16 Navigation iids; iPhone log `should not allocate accessory … ultraOnly=YES`, `ultraEnabled=NO` (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6) |
  | D6 `displayPanels` on | main video unaffected |
  | D7 `uisync` + `uisyncwithouttheme` | iPhone did not propose `uiSync`; `uiSyncInfo` was served; box `command response NOT OK: 'RTSP/1.0 400 Bad Request'` (twice), iPhone TEARDOWN before A/V; no new session until the macOS app was relaunched |

  D7: `uiSyncInfo` is not gated on the proposal (`/info` precedes SETUP; `docs/carplay/04_CAPABILITIES_AND_CONFIG.md`
  §What's applied vs parse-only); the 400 / TEARDOWN above is the recorded result of the `uisync` option with no
  `uiSync` proposal. The 400 line names CSeq and command type; the app requests `MGMT_RESTART_WIRELESS` after a
  failed wireless session (`docs/host/00_MACOS_HOST_APP.md` Session failures and wireless recovery).

  Device results, build-19 run (C2Air overlay BUNDLE `commit=777db82`; macOS app build 19; iPhone19,2 iOS 27.3,
  wireless; pushed `carplay_start_session.wireless`, `theme_assets`, `theme_asset` `44C9FA31EC:985` from the catalog
  fetch, `display_uuids` `Center_Display`/`Cluster_Display`, `displayPanels`):

  | Observation | Evidence |
  |---|---|
  | Identify 309 B accepted; phone reports theme support | box `RX 0x4300 … themeAssets{available=1}`; iPhone CarKit `vehicle supports theme assets: YES` (SpringBoard, CarPlay, carkitd, …) |
  | iOS CarPlay settings offered "CarPlay Ultra" for the vehicle | owner observation (verified) |
  | `0x4301` sent only with AP IPv6 enabled by hand; session reached SETUP | `docs/carplay/02_SESSION_LIFECYCLE.md` §4.5 device table |
  | phone proposed `uiSync` and `fileTransfer`; neither negotiated (pushed `if_proposed` = `vehicleStateProtocol` only; no `uiSyncInfo` / `fileTransferInfo`) | box `SETUP proposed features: [… "fileTransfer", "uiSync", …]`, `SETUP negotiated: … features=["hevc", "altScreen", "viewAreas", "vehicleStateProtocol", "iAPChannel", "sessionManagement"]` |
  | ALT screen stream for the cluster id | box `SETUP stream dict (type 111): … uuid=Cluster_Display` |
  | not Ultra | iPhone caraccessoryd `CAFCarConfiguration … ultraEnabled=NO` |

  iPhone log lines from that session (observed; meaning not established):
  carkitd `starting wireless session with mutual auth disabled (supportsMutualAuth absent, defaulting to NO); HU may reject the session.`;
  carkitd `evaluate asset transfer: session doesn't support file transfer`;
  CarPlay(DashBoard) `Theme Controller not found`; `DBAssetLibrary: No asset library available for wallpaper readiness check`;
  CarKit `No cluster display identifier found in capabilities for screen with identifier <private>`;
  after the AirPlay tunnel identified: assistantd `Updating vehicle transportation type from: BT to: AirPlay`, then
  `vehicle supports theme assets: NO`. With `TransportSupportsThemeAssets` on the AirPlay-tunnel Identify the line
  stays `YES` after that transition (`docs/carplay/02_SESSION_LIFECYCLE.md` §4.5 AirPlay-tunnel result).

  Current state. Test conditions: C2Air overlay `20261209T0855Z` (`6d6b790`), macOS app build 24, iPhone19,2
  iOS 27.3, wireless; box log, app log, iPhone syslog, not archived in the repo. Lever set A = `startsession.wireless`,
  `startsession.themeassets`, `ultraprobe`, `ultraprobe.displaypanels`, `ultraprobe.themedisplays
  Center_Display,Cluster_Display`, `ultraprobe.themeasset 44C9FA31EC:985:19.0`, `ultraprobe.filetransfer` (reply
  `empty`), `startsession.mutualauth` off. Lever set B (gives `ultraEnabled=YES`) = `startsession.wireless`,
  `startsession.themeassets`, `ultraprobe`, `ultraprobe.displaypanels`, `ultraprobe.displayplugins`,
  `ultraprobe.themedisplays Center_Display,Cluster_Display`, `ultraprobe.themeasset 44C9FA31EC:985:19.0`
  (`filetransfer`, catalog accessories, `uisync` off). Counts below are iPhone CarAccessoryFramework
  `ultraEnabled=` lines within the run's session (lines from the previous session's teardown excluded).

  | Run | Result |
  |---|---|
  | set A (`displayplugins` off, no catalog accessories; two sessions, theme asset version 1 and 985) | 0 `ultraEnabled=YES`, 167 `ultraEnabled=NO` lines; theme package transferred (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.9) |
  | set B | 99 `ultraEnabled=YES`, 0 `ultraEnabled=NO` |
  | I1: set B + `filetransfer` + vehicleMotion / driveState, `displayplugins` off | 0 `ultraEnabled=YES`, 99 `ultraEnabled=NO` |
  | I2: set B + `filetransfer` (accessories off) | 59 `ultraEnabled=YES`, 0 `ultraEnabled=NO` |
  | I3: set B + vehicleMotion / driveState (`filetransfer` off) | 30 `ultraEnabled=YES`, 0 `ultraEnabled=NO` |
  | I4: I1 levers with `displayplugins` on, `startsession.themeassets` off | iPhone `vehicle supports theme assets: NO`; SETUP proposal without `fileTransfer` / `uiSync`; box `command response NOT OK: 'RTSP/1.0 400 Bad Request'`, then iPhone TEARDOWN after RECORD (app failure kind `iphoneTeardown`, three consecutive attempts); no `ultraEnabled` line in those attempts. Cause of the 400: not determined |
  | U1: I4 levers with `themeassets` on + `ultraprobe.uisync` | 80 `ultraEnabled=YES`, 0 `ultraEnabled=NO`; `uiSync` proposed and its stream opened (CarPlayClusterControl `07D9F906-…`, `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` enablesUISync); accessory allocation unchanged |
  | set A + `displayplugins` + vehicleMotion / driveState + `startsession.mutualauth` on | MFi4 mutual auth requested; `auth-setup FAILED: BadInput`, session failed before RECORD (`docs/carplay/02_SESSION_LIFECYCLE.md` §4.5) |

  Lever effects: `ultraprobe.displayplugins` switches `ultraEnabled` (I1 vs I2/I3); `startsession.themeassets` is
  required for the session to reach streaming with this set (I4); `filetransfer`, the catalog accessories and
  `uisync` do not change `ultraEnabled`. `ultraprobe`, `displaypanels`, `themedisplays`, `themeasset`: not removed
  individually (not tested).

  Common to every `ultraEnabled=YES` session (B, I2, I3, U1): caraccessoryd
  `-[CAFCarConfiguration configureDisabledASCFromSessionConfig:featureDenyList:]`, then
  `-[CAFASCAvailability isDisabledForSessionConfig:featureDenyList:] … capabilityMode=2`; Navigation
  `shouldAlloc=NO disabledASC=NO ultraOnly=NO`; with the accessories advertised (I3, U1) VehicleMotion / DriveState
  `shouldAlloc=NO disabledASC=NO ultraOnly=YES` (not allocated, `docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6);
  CarKit `No cluster display identifier found in capabilities for screen with identifier <private>, using default
  showsInstruments: NO` in every capture (110–142 lines), `Found a cluster display identifier` 0; screen classic
  CarPlay. Without `uisync` (B, I2, I3) the phone retries the CarPlayClusterControl remote control session about
  once per second: CarKit `createRemoteControlSession for channel uuid: 07D9F906`, airplayd
  `carEndpoint_CreateRemoteControlSession:10968: false condition` (46–78 lines per session); I1 (`ultraEnabled=NO`)
  and U1: 0 such lines in the session.

  Device results, builds 25–27. Test conditions: C2Air overlay `20261209T1151Z`, iPhone19,2 iOS 27.3, wireless, lever
  set B (with `displaypanels`, `displayplugins`) plus the options named per row; box log, app control-socket replies,
  iPhone syslog, not archived in the repo.

  | App build, run | Result |
  |---|---|
  | 25, B (baseline), B + `clusteridentifier panel`, B + `clusteridentifier info`, B + `clusterknob`, B with main 1920×720 (five sessions) | every session streamed; `ultraEnabled=YES`; `info` run: box `[info] extensions served: [… "showsInstrumentsIdentifier"]`. CarKit in every capture: `No cluster display identifier found in capabilities for screen …` with `using default showsInstruments: NO` and `: YES` in equal counts (one per screen); `Found a cluster display identifier` 0 in all five. Alt stream: SETUP type 111 `uuid=Cluster_Display` (alt 1280×480, displayPanels cluster entry `showsInstruments = 1`); iPhone log screen description `initialURL = "maps:/car/instrumentcluster/map"`; box `ALT screen(111): default-OFF (box forward-gated until nav toggled on)`, alt frames forwarded only after the cluster Map command. Main 1920×720: video fills the frame |
  | 26, B + `themegeometry` + `clustervideo on` (three sessions) | theme geometry in force: main and cluster 1920×720, 311×116 mm, density 157 (`get session` `ultraPresentation.themeGeometry`); main video full frame; cluster gate opened at session start; cluster window decoded 1920×720, 51 / 49 / 11 frames, then `stalled`, window black |
  | 26, B, `themegeometry` and `clustervideo` off (user main 1920×1080) | coded 1920×1080, phone view area 1920×720@0,0; main window fitted to the view area (`mainCrop.active`; `docs/carplay/06_AV_PIPELINE.md` multi-stream §3) |
  | 27, classic: `climate` only, `startsession` / `displaypanels` / `displayplugins` off | Climate not allocated (`ultraOnly=YES`); 10 Climate iids registered; no climate control in the CarPlay UI (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6) |
  | 27, B + `themegeometry` + `clustervideo on` + `climate`, `climate.full`, `nowPlayingInformation`, `radio` (two sessions) | `ultraEnabled=YES`; Climate / Seat allocated, driver / passenger temperatures on the main screen, `veh set climate.driverTargetC 25` shown live; NowPlayingInformation title / artist / album and transport controls `should not allocate … ultraOnly=YES forCarPlay=NO`; radio tune controls: no log line; cluster window 49 / 53 frames then `stalled`, black (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6) |

  | 28, B + `themegeometry` + `clustervideo on` + `climate`, `clusterContent` | `climate.full` with them: config 67017 B > 65514, save refused (`docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §What's applied vs parse-only); ClusterContent / ClusterNotifications iids registered; cluster window 52 frames then `stalled`, black (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6) |
  | 29, B + `themegeometry` + `clustervideo on` + every VDP add-on (config saved, 58474 B on the box) | 67 iids registered; Radio, Climate and Vehicle apps on CarPlay home page 3; Radio app tunes the OCBM FM stations; climate target shown; `uiSync` stream opened, 1 phone message, DashBoard UISync session on `Cluster_Display`, no reply; cluster window 46 frames then `stalled`, black, with a Maps route active (`docs/carplay/05_METADATA_AND_CONTROLS.md` §1.6) |

  CarKit (iPhone19,2 iOS 27.3 (24C5049f), Xcode iOS DeviceSupport symbols, `docs/ops/03_REFERENCE_INDEX.md` §D):
  `-[CARDisplayInfo _showsInstrumentsFromCapabilitiesWithIdentifier:defaultValue:]` @0x1c30e0c84 takes only the
  screen identifier and the default; it obtains the capabilities through a class-level message (process-global
  object; selector stubs not resolved in this image) and compares the identifier with its
  `showsInstrumentsIdentifier` entry; the per-screen `/info` dictionary is not an argument.
  Source of that object: unverified; candidate: the per-vehicle capabilities carkitd fetches from Apple
  (`fetchCapabilitiesWithCertificateSerialNumber:clusterAssetIdentifier:`); no carkitd binary read.
  [3P] LIVI: Ultra cluster content through VDP accessories (`cluster.rs`), not URLs; classic cluster through
  `initialURL` / `showUI` `maps:/car/instrumentcluster…`.

  Open: cluster stream stall (11–53 frames received, then none; window black; also with a Maps route active and
  ClusterContent allocated; cause not determined); `uiSync` responder (the phone's first message gets no reply;
  message content not decoded); caraccessoryd `accessoriesCount=6` for 7 advertised accessories (absent one not
  determined); OEM icon set (base64 cap 48000 B) plus every Ultra lever can exceed the 65514 B SUBSCRIBE limit; the source of
  the capabilities CarKit reads `showsInstrumentsIdentifier` from (neither `/info` placement changed the log line);
  the allocation gate for `ultraOnly` accessories (Climate / Seat allocated in build 27 Ultra sessions,
  VehicleMotion / DriveState not allocated in build 24 runs; condition not determined); NowPlayingInformation
  title / artist / album and transport controls (`forCarPlay=NO` in build 27 runs; build 29 extracts carry no such
  line, not checked against the full log); radio tune controls from the phone: no control request received in build 27 runs, build 29 not checked.
  Not determined: the cause of the I4 400. MFi4 mutual
  authentication: not implemented (`docs/ocbm/01_ROLES_AND_MFI_SOURCE.md`). Theme package structure: `docs/carplay/05_METADATA_AND_CONTROLS.md` §1.9.
  Not run: wired `0x4301`; AP IPv6 marker and link-local wireless classification (main `6132057`) on device.
  [3P] LIVI session path: 0x4301 param 7 theme asset `{identifier, version}` taken from Apple's asset catalog; a
  theme with Center + Cluster displays; `uiSyncInfo` only with a theme.
  [3P] GM Silverado EV 470 (Cinemo r17) GMCarPlay: no `uiSync` / `vehicleStateProtocol` in GM code or the Cinemo
  SDK; SDK theme-asset fields (`SUPPORTS_THEME_ASSETS`, `CarPlayAvailability` `ThemeAssetsAttributes`,
  `CarPlayStartSession` `AssetInformation`) unused by GM; GM 0x4301 sets public key, port, source version, device
  id, wired/wireless attributes only; cluster = `displayPanels` MainPanel / ClusterPanel (`showsInstruments`,
  displayType 2) + alt screen `CARPLAY_SCREEN_URLS_INSTRUMENT_CLUSTER` URL.
  **L07 desk comparison (0x4300/0x4301, recorded pre-OCBM wired run vs LIVI [3P]).** Recorded wired run (pre-OCBM
  `ncm_carplayd` activity log outside the repo, `ACTIVITY_LOG.md:303-347`): NCM was up, the phone ND-resolved the
  0x4301 address on ncm1, sent no SYN to :5000 (code comment `crates/vendor/iap2-core/src/message.rs:15-22` matches).
  Candidate causes, and the current OCBM `0x4301` (§4.5 there):

  | # | Recorded run | LIVI / Apple spec | OCBM now |
  |---|---|---|---|
  | C1 | variant A lacks params 3, 4, 5 | 3, 4, 5 required [APPLE] | 3, 4, 5 always sent |
  | C2 | param 4 = 32 raw bytes | utf8; LIVI sends the pairing-id UUID string [3P] | pairing id UTF-8 |
  | C3 | address = bridged third host, proxy ND | fe80 of the interface facing the phone [3P] | own `ncm0` / AP-interface fe80 |
  | C4 | srcvers "320.17", placeholder device id | "950.7.1"; id = Bonjour deviceid [3P] | `320.17` unless pushed; Bonjour deviceid |
  | C5 | BT: pair declared, 0x4300 never answered | 0x4301 always answers 0x4300 [3P] | answered once an address exists (Bluetooth: device-observed) |

- **DCX is investigation-only — no spatial/APAC pipeline exists anywhere in the tree.** The acronym,
  the `/info` placement and the exchange's wire shape are all open; the doc says write no code
  before the iOS-27 disassembly lands.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §10. Verified open 2026-08-16:
  `grep -rn "DCXEnabled\|APAC\|spatial" --include="*.rs" crates ccpa` → only test fixtures.

- **`altDisplayPanels[]` is parsed but never emitted; `showsInstruments` and `initialURL` are
  hardcoded box constants on a legacy `displays[]` entry.** This is a doctrine gap (box-decided where
  the app authors the value). **Caveat:** the code's own comment records docs/carplay/03_SDK_GROUND_TRUTH.md §5's
  "root cause" framing as REFUTED — cluster content already works via `showUI` query parameters; anyone reviving the emission must first establish what it adds.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §Roadmap item 4, `docs/carplay/03_SDK_GROUND_TRUTH.md` §5, `R-26-2`, `R-49-2`. Verified open 2026-08-16:
  `grep -rn "alt_display_panels\|displayPanels" crates/vendor/receiver/src/{vehicle_config,info}.rs`
  → parsed with the comment "PARSED since 2026-08-10; still not emitted"; `info.rs` has no
  `displayPanels` key and a test named `alt_display_panels_are_parse_only_today`.

- **Second main view area is APP-DRIVEN (2026-09-05, later the same day); the bench lever is the
  app-less fallback.** `vehicle_config.rs::apply` now carries `mainVideoStream.viewAreas[1].viewArea`
  (+ the OCBM `initial` extension key) into `DeviceConfig::main_view_area_2`, `info.rs::view_area_2`
  prefers it over `CARPLAY_VIEWAREA2` / `/tmp/carplay_viewarea2` (which since 2026-10-19 is read ONLY
  when no host config is in force, `DeviceConfig::host_configured`, D3) and refuses an uncontained rect with
  the same `***` log the lever gets (a refused config area declares ONE area — it does not fall
  through to stale lever state), and `view_areas_enabled()` auto-arms `viewAreas` for a declarable
  second area the way a real inset does. Host side: `VehicleConfigModel.viewArea2{Enabled,X,Y,W,H}`,
  validated by `ViewArea2Rule` in severity order (containment → all four values EVEN → positive dims,
  each a teardown → the PRODUCT floor 800x480 landscape / 480x800 portrait, a lockout) and emitted
  only when enabled AND legal, so the OFF document
  is byte-identical (fixture guard). `events::request_view_area` answers the Dock button with
  `updateViewArea` — device-proven with `1600x960@800,0` on 2400x960 and `600x400@240,760` /
  `1080x1600@0,160` on 1080x1920 (`docs/carplay/06_AV_PIPELINE.md` §3, "Bench lever, 2026-09-05").
  Still open: the Settings VIEW for the five keys (model half landed, view half in flight),
  `initial` authoring from the app (box parses it; the model does not emit it), `updateDisplayPanels`
  live re-negotiation, and the type-112 second cluster.
  Source: `docs/carplay/06_AV_PIPELINE.md` §2–§4, `docs/carplay/03_SDK_GROUND_TRUTH.md` §10, `docs/carplay/02_SESSION_LIFECYCLE.md` §"Apple's session/lifecycle model".

- **`displays[].features` is a hardcoded `if levers::dpad() { 0x1A } else { 0x0A }`, and four parsed
  `hidConfig` keys drive nothing** (`touchpadSupport`, `steeringWheelSupport`, `mediaButtonsSupport`,
  `touchScreenMode`). `0x02` claims Knobs and `0x10` claims Touchpad with no backing `hidDevices[]`
  entry, while `dPadSupport` — the only input the emission consults — contributes nothing to that
  word in Apple's own mapping. The current value is hardware-validated, so correcting it is a wire
  change needing a session. Tracked as workstream C-7/C-8.
  Source: `docs/carplay/03_SDK_GROUND_TRUTH.md` §8 item 5, `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §3. Verified open 2026-08-16:
  `grep -n "disp_features" crates/vendor/receiver/src/info.rs`;
  `grep -rn "touchpad_support\|steering_wheel_support\|media_buttons_support\|touch_screen_mode" --include="*.rs" crates ccpa`
  → every hit is a struct field or a test.

- **HID uids are hardcoded 1–5; Apple's runtime allocator is not replicated.** The descriptors
  themselves are done and byte-verified, but `steeringWheelID` consumes an ID while emitting no
  device, and the uid-4/uid-5 entries still await hardware validation.
  Source: `docs/carplay/03_SDK_GROUND_TRUTH.md` §8 item 4 and §2 trap 1. Verified open 2026-08-16:
  `grep -n "HID_UID" crates/vendor/receiver/src/info.rs` → five `const` literals, no counter and no
  allocator.

- **Video lanes are fixed and capped at two.** `altVideoStreams[]` parses as an array but only its
  first entry is used, and the video seam's key message carries an `scid` the host discards; a third
  stream would need new channel ids or scid tagging. Audio has no such limit.
  Source: `docs/ocbm/00_PROTOCOL.md` §"What is genuinely not supported (open item)". Verified open 2026-08-16:
  `grep -n "CH_VIDEO\|CH_ALT_VIDEO" crates/ocbm-proto/src/lib.rs` → exactly two video channels.

- **Accessory-side NMEA/GPS (`location` row): iOS never sent 0xFFFA, so 0xFFFB was never sent.** One
  AirPlayTunnel run: `location` declared and accepted, no 0xFFFA. Open: the condition under which iOS sends
  0xFFFA; `location` on the Usb arm. Open questions (hypotheses, no evidence): (a) locationd requests
  accessory NMEA only when its own fixes are unavailable or poor; (b) the `StartLocation` decision is
  taken once at the Bluetooth Classic endpoint's connect and not re-evaluated for the tunnel endpoint.
  Box, host sender, device evidence: `docs/carplay/05_METADATA_AND_CONTROLS.md` §5.9.

- **App-owned CarPlay pairing peer store.** Today `carplayd`'s `DiskPeers`
  (`box/carplayd/src/main.rs`, `struct DiskPeers`) persists `id → Ed25519 LTPK` on box flash, and
  `PeerSaver::save_peer` (`crates/vendor/pairing/src/setup.rs` ~:29-30) is infallible because
  pairing is already cryptographically complete when it runs. Owner decision (2026-09-02): the
  host app owns the store, per app install (macOS `UserDefaults`-class storage; Android app
  storage), cleared on app uninstall; the box keeps peers in memory only — no box-side disk
  fallback, so an app-less bench boot re-pairs; the app supports removing a peer, and the box
  refuses pair-verify for any peer not in the last pushed list. Mechanism: a `peers:` list in the
  `CT_SUBSCRIBE` YAML the app already re-pushes on every SUBSCRIBE (`crates/ocbm-proto/src/lib.rs`
  `CT_SUBSCRIBE`), staged by `ocbmd` next to the existing config file and read by carplayd's
  `load_device_config`; a new box→host `SEV_PEER_ADDED{id, ltpk}` on `CT_SESSION_EVENT` when
  pair-setup completes; `DiskPeers` → `MemPeers` (trait shape unchanged). Touch list: `ocbm-proto`,
  `ocbmd`, `carplayd`, `host/MacHost` (VehicleConfig/Settings push + event handling),
  `host/CarlinkAndroid`. Status: planned, not started.

---

### iAP2 & metadata

> *(2026-10-28: this block pointed at a non-existent "Phase 4" for two `iap2-core/src/message.rs`
> defects, the params-6/7 "closed dead end as a class" self-contradiction and the hardcoded Identify
> serial. Not re-evaluated; UNVERIFIED. `message.rs` now derives the accessory name suffix from the Wi-Fi MAC,
> falling back to the box serial, so the serial half may be stale.)*

- **Identify param 30 limit subs 2-8 — app-pushed; AirPlayTunnel arm accepted on device, Usb arm not tested on
  device.** Arms, keys and emitter: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §2a; device result:
  `docs/carplay/05_METADATA_AND_CONTROLS.md` §5.8. Open: Usb arm; whether sub 8 gates 0x5204 (0x5204 arrived without
  sub 8: live 2026-10-19, tier extended, tunnel arm; no archived capture, UNVERIFIED as a file).

- **Route guidance absent after a mid-route reconnect — observed, cause unknown.** Wireless CarPlay, Apple Maps route
  active (C2Air V821B; overlay `20261208T1307Z` (`1b95da1`); macOS app CFBundleVersion 17; iPhone19,2 iOS 27.3): in 2
  of 3 reconnects iPhone Maps(CarPlay) logged `navigationOwnershipChangedTo: None` and the box received no route
  guidance (no `route_guidance:` line) in that session; in the third, ownership returned to `iOS` and guidance resumed.
  Cause: unknown, under investigation. Route model: `docs/carplay/05_METADATA_AND_CONTROLS.md` §5.8.

- **RouteGuidance selectors — selector 3 (ExitInfo) VERIFIED LIVE 2026-10-19; selectors 4/5 untested.**
  *(Supersedes the 2026-10-19 morning code-read entry "subscribes selectors 0/1/2 only, so ExitInfo ...
  cannot arrive". The subscribe is the gate; proven for id 3.)*
  Live (tier extended, AirPlay-tunnel arm via carplayd, highway route): with selectors 1,2 only (30 B
  tunnel frame) a 13-maneuver 0x5202 burst carried ids 0..11, no 12/13; after adding selector 3
  (`metadata.rs:350-365`, 0x5200 body 14 -> 18 B, frame 30 -> 34 B) iOS delivered ExitInfo — the app's
  "Exit Info (raw)" card showed `exitInfo: Exit 9` on maneuver idx 6 (type 53) of an 18-maneuver
  route in two bursts; box logged 36x 0x5202, 16x 0x5204. Gate real, selector 3 suffices, parser
  (0x5202 id 13: `metadata.rs:732`, `crates/vendor/metadata/src/tlv.rs:308`) works end to end. Selectors 4/5: 25 wire 0x5201 frames
  had ids 0..20 only while carkitd's dict held 21 and 23 => they gate ids 21+ (not yet sent). Full
  record: `docs/carplay/03_SDK_GROUND_TRUTH.md` "Latent correctness bugs" item 4 (RouteGuidance selector gap). Code state: selector 3
  sent unconditionally (interim placement, committed in `bbf3325`). Logs/screenshots hold route data and are not
  archived: UNVERIFIED (no archived evidence) beyond the box-parser JSON. Parsers still drop 0x5201 ids
  15/16/17/18/20/22/23/25/26 and 0x5202 ids 10/11/12; `tlv.rs` is narrower (0x5201 ids 1-12 and 19,
  0x5202 ids 1-7 and 13). Follow-ups are the six items below.
  - **OPEN (i) make selectors 3/4/5 app-driven (doctrine).** Selector set is hardcoded; per the
    app-pushed-config doctrine (`docs/carplay/04_CAPABILITIES_AND_CONFIG.md`) it should be pushed by the app.
  - **OPEN (ii) archive a redacted raw capture of 0x5202 id 13 and 0x5204** into `docs/ops/captures/`
    (arm `/tmp/carplay_rg_hex` or `CARPLAY_RG_HEX`; lever at `metadata.rs:367-423`; strip route/road/destination names).
    *(2026-10-19 later: raw id-13 wire bytes were also seen on a second accessory type, a stock CPC200 with patched ARMiPhoneIAP2 v6, ledger R-49-13; that raw hex is likewise NOT archived, so this item stays OPEN.)*
  - **OPEN (iii) test selectors 4 and 5** by sending them; check whether ids 21 (timezone) and 23 (charging list) appear.
  - **OPEN (iv) test an off-ramp route** (maneuver type 8/22/23); only one highway exit (type 53) seen, and
    NEXT MANEUVER card rendering of exit text was not observed. *(The stock-CPC200 v6 test, R-49-13, also saw
    only one numbered highway exit; off-ramp types remain untested there too.)*
  - **OPEN (v) 0x5202 id 12 absence / lane-to-maneuver linking.** Pre-change 13-maneuver burst had no id 12
    though 5 lane records (LaneGuidanceIndex 0..4) arrived; no wire link. The app's "for maneuver #N"
    (`MetadataWindow.swift:1082`) is its own reading of the 0x5204 index. Does id 12 appear with other selectors/routes?
  - **OPEN (vi) iPhone-side capture drops burst frames.** The accessoryd/carkitd capture missed the
    0x5202/0x5204 burst (stream drop), so id 13 was never seen as raw wire bytes. Find the drop cause or capture another way.
    *(2026-10-19: on a stock CPC200 the same iPhone-side capture DID catch the 0x5202 frames and id 13 as raw wire
    bytes, R-49-13, so the drop is not universal. Open for the OCBM box; cause still unknown.)*

- **C-3 — RESOLVED 2026-09-01: `iap2d` now passes the app-pushed vehicle identity on the wire.**
  `box/iap2d/src/main.rs` calls `message::build_ident_info_with` (`Action::SendIdentify`) and
  `build_ident_info_excluding_with` (`Action::RetryIdentify`) with the app-pushed
  `vehicle_identity()` (docs/carplay/04_CAPABILITIES_AND_CONFIG.md C-3). `iap2d` still passes
  `message::accessory_name("CarLink")` at both Identify sites (unchanged). The tunnel and BT drivers
  still pass the baseline identity.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §3 row C, the former "§4" of this file (no longer exists). Verified open 2026-09-01:
  `grep -rn "build_ident_info_with" crates box boards/ccpa-imx6ul` → hits both `box/iap2d/src/main.rs` call sites
  plus a `#[test]` in `config.rs`; `grep -n "accessory_name" box/iap2d/src/main.rs` → two
  hardcoded call sites, unchanged.

- **C-4 — vehicle status (Identify param 21, `0xA100`/`0xA101`/`0xA102`) not declared on a device.** Box
  half in code (`features.rs` opt-in row `vehicle_status`, `docs/carplay/05_METADATA_AND_CONTROLS.md`
  §2.1, §5.9). App half in code: the macOS app emits `metadata.add: [vehicle_status]` with `iapConfig.vehicleStatus`
  and answers `0xA100` with `0xA101` (`host/MacHost/carlink_macOS/Vehicle/AccessoryFeeds.swift` `VehicleStatusFeed`).
  Open: a device run that declares `vehicle_status`, checking for `0x1D03`, which is unrecoverable within a session.
  Verified: `grep -n "AccessoryFeed" crates/vendor/iap2-core/src/features.rs`.
  - **`0xA101` params 26 `ChargingParameter` / 27 `ConsumptionParameter` (O03) — host-authored in code; not tested on device.**
    Builder, keys, estimate rules, override: `docs/carplay/05_METADATA_AND_CONTROLS.md` §5.9 "EV routing".
    Evidence for the JSON shape:

    | Source | Fact |
    |---|---|
    | Simulator spec archive (`tools/i2mspec_dump.py --message 0xA101 --text`) | 26/27 `utf8`, "JSON encoded as string"; the EV `model_id` must be present. No key list, no `model_id` value |
    | Apple `INGetCarPowerLevelStatusIntentResponse` `chargingFormulaArguments` / `consumptionFormulaArguments` (developer.apple.com) | `[String: Any]`; "`model_id` is a mandatory key"; no other key documented |
    | [3P] egmp-carplay-ev-routing `docs/CONTRACTS.md`, `docs/PROFILE.md` | `model_id` 12582922 (26) / 12582921 (27), `vehicle_parameters` key names, array lengths, compact UTF-8 JSON + trailing NUL in every `0xA101`; `efficiency_factor` 0.95, `vehicle_auxiliary_power_w` 400 W |
    | [3P] OpenAutoLink | same ids and keys; 4096-byte limit; flat estimate; 26/27 under param-21 sub 21 |

    Unresolved (both [3P] sources): meaning of `energy_w_per_h` and `efficiency_factor`; index axis of
    `vehicle_consumption_values_wh_per_m`. Build-18 device run: iOS received the 0xA101 and Maps reported EV routing
    available; route attributes built without a vehicle (`No vehicle selected in VirtualGarage`); open: onboard the
    vehicle in the Maps UI (owner action), then check arrival battery (log lines: `docs/carplay/05_METADATA_AND_CONTROLS.md` §5.9).
    GM firmware [3P]: Silverado EV 470 (Cinemo r17) GMCarPlay `com/gm/server/iap2/feature/VehicleStatus.java`
    sends `OutsideTemperature` only (`publishIdentity` bitmask 2; Cinemo `IAP_VEHICLE_STATUS_PARAM_BITS`: RANGE 1,
    OUTSIDETEMPERATURE 2, RANGEWARNING 4, ELECTRICCHARGEINFO 8, MAXRANGEINFO 16); no 26/27 setter callers outside
    `com/cinemo/sdk`; no `model_id` in the image's apk/jar dex or `os/*/etc`. CT5 GMCarPlay
    (`reference/gm_cinemo/jadx_GMCarPlay_CT5_AAOS14/`): `OutsideTemperature` only. Y175/Y177/Y181B images are
    Cinemo r14 pre-EV SDK builds, not EV data points.
- **`0x5003` SetNowPlayingInformation seek and `0xAE03` PowerSourceUpdate — 0x5003 applied by iOS on the AirPlayTunnel
  arm (`docs/carplay/05_METADATA_AND_CONTROLS.md` §5.9 "Device run — build 17"); 0x5003 Usb arm and 0xAE03 not tested
  on device.**
  Opt-in rows `now_playing_set` (both table-driven arms; adds subscribe selector 13 and the `setElapsedAvailable`
  record) and `power_source` (Usb arm only), each changing only param 6 (`message.rs` test
  `add_now_playing_set_and_power_source_change_only_param6`). The app authors both bodies
  (`Vehicle/AccessoryFeeds.swift` `NowPlayingSetter`, `PowerSourceFeed`). Detail: `docs/carplay/05_METADATA_AND_CONTROLS.md` §5.9.

- **What flips `CarPlayAppListAvailable` from 0 Unknown to 2 Accepted is still UNDETERMINED, and the
  proposed Simulator experiment was never run.** It needs no box work. Related known difference,
  recorded not resolved: the box omits sub 1 `CarPlayAppListMax` where Apple's Simulator always emits it.
  Source: `docs/carplay/03_SDK_GROUND_TRUTH.md` §6, corroborated by `docs/ops/05_AUDITS.md` §2 ("`0xAD01` remains uncaptured"). Verified open
  2026-08-16: `grep -n "CarPlayAppListAvailable" crates/vendor/iap2-core/src/features.rs` → still
  reads "remains UNDETERMINED by every normative source"; no matching capture in `docs/ops/captures/`.

- **Nine `communications` (0x4158) capability keys are emitted by the box and read by nothing.**
  `cellularSupported`, `faceTimeAudioEnabled`, `initiateCallAvailable`, `endAndAcceptAvailable`,
  `holdAndAcceptAvailable`, `swapAvailable`, `mergeAvailable`, `holdAvailable`,
  `faceTimeVideoEnabled`. The raw-record fallback renders the payload, so this is a pane-mapping gap,
  not data loss.
  Source: `docs/ops/05_AUDITS.md` §1 ("Live gap"). Verified open 2026-08-16:
  `grep -rn "cellularSupported\|faceTimeAudioEnabled\|initiateCallAvailable" host/MacHost/` →
  zero hits; the same grep over `--include="*.rs"` hits `iap2-core/src/metadata.rs`.

- **`0x4E0D WirelessCarPlayUpdate` and `0x5700`/`0x5701` are declared but not acted on.**
  - `0x5702`/`0x5703` ARE acted on (narrowed 2026-10-28): `crates/vendor/wireless/src/bt_driver.rs` answers
    `RequestAccessoryWiFiConfigurationInformation` (0x5702) with `AccessoryWiFiConfigurationInformation`
    (0x5703) carrying the live AP config, and `av::ensure_av_layer` follows it. That is the Wi-Fi handoff.
  - The accessory-initiated pair 0x5700/0x5701, scaffolded in `wifi_handoff.rs`, is unused.
  - `0x4E0D` is parsed (2026-10-19): the `0x4E0D =>` arm of the device-update parser in
    `crates/vendor/iap2-core/src/metadata.rs` turns it into a metadata record forwarded to the host pane.
    Nothing on the box ACTS on it (no state change, no behaviour).
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §10. Verified open 2026-08-16:
  `grep -rn "0x4E0D" --include="*.rs" crates ccpa` → every hit is a spec-table entry or a declaration
  list; no acting handler.

---

### Wireless transport — the RCS DataStream and the BT→WiFi path

- **An inbound RCS `'sync'` obliges a `'rply'`; the box logs and does not send one — BLOCKED, not
  merely unstarted.** `_controlServer_sendResponseInternal` writes `messageType = 0` while the
  phone's only RCS inbound dispatch accepts `'cmnd'`/`'died'`; both cannot be true, and a malformed
  accessory frame has already wedged this link once, so a wrong guess is costly.
  Source: `docs/carplay/05_METADATA_AND_CONTROLS.md` §5 item 1, the former "§5 (#15b)" of this file (no longer exists). Verified open
  2026-08-16: `grep -n "sync" crates/vendor/receiver/src/session.rs` → logs
  `inbound 'sync' … expects a 'rply' — NOT IMPLEMENTED`; `KIND_RPLY` has no non-test consumer.

- **The tunnel SYN declares 2 link sessions at session version 1 where Apple's transport-type-2
  template declares 3 at version 2, and post-`Identified` frames bypass `state::on_message`.** Both
  were deferred so the first hardware test had one variable; that test has since run. A re-`0x1D00`,
  re-`0xAA00` or `0xAA04` after Identify falls through to the generic dispatcher.
  Source: `docs/carplay/05_METADATA_AND_CONTROLS.md` §5 items 2–4. Verified open 2026-08-16:
  `grep -n "SYN_PARAMS_ZERO_ACK_TUNNEL" -A2 crates/vendor/iap2-core/src/link.rs` → leading version
  byte 1 and two 3-byte session blocks.

- **The event capture still watches the `POST /command` carrier that docs/carplay/05_METADATA_AND_CONTROLS.md refuted.**
  `/tmp/carplay_event_capture.bin` is written from the event-channel plist path, a channel now proven
  not to carry wireless iAP2 (that rides the RCS DataStream, stream type 130).
  Source: `docs/ops/05_AUDITS.md` §8 "Still open". Verified open 2026-08-16:
  `grep -rn "carplay_event_capture" --include="*.rs" crates` → one hit, inside
  `events.rs::handle_inbound_event`'s RTSP-body path; no equivalent in `datastream.rs`.

- **`/tmp/carplay_transport` is claimed at `ensure_av_layer` entry rather than in the
  `carplayd_up` success branch — ACCEPTED DESIGN (owner decision 2026-10-28), not a defect.** The flag is
  written before the spawn is confirmed, with a rollback on failure instead. The early write is
  deliberate: it closes a race where the wired supervisor's `arm()` guard saw no flag and could replace a
  correctly configured wireless `carplayd` mid-handoff (comment `#1.6` in `ensure_av_layer`). Moving it
  to the success branch would reintroduce that race. Kept listed so the audit finding is not re-raised.
  Source: `docs/ops/05_AUDITS.md` §"2026-08-01" Finding B. Verified open 2026-08-16:
  `grep -n "carplay_transport" crates/vendor/wireless/src/av.rs` → written at the top of
  `ensure_av_layer`, rolled back only in the `else` of `if carplayd_up`.

- **An absent `clientTypeUUID` is treated as iAP, diverging from Apple's teardown path.** Apple's
  `_DataStreamSessionSetup` sends an absent UUID to `-6735` teardown identically to an unrecognised
  one. Kept deliberately (permissive, harmless); listed for completeness.
  Source: `docs/carplay/03_SDK_GROUND_TRUTH.md` §3. Verified open 2026-08-16:
  `grep -n "clientTypeUUID" crates/vendor/receiver/src/session.rs` →
  `let is_iap = client_type.is_empty() || client_type.eq_ignore_ascii_case(IAP_CLIENT_TYPE);`.

- **`iAPChannel` and `sessionManagement` were never migrated to per-transport app config.** Both are
  still env-gated box-only SETUP tokens with no config key, and the host's phase-1 authoring must
  UNION them back in from the box's own response or silently kill the wireless iAP2 tunnel.
  Source: `docs/ops/04_OPEN_ITEMS.md` §Building blocks step 8 (workstream C/D debt). Verified open 2026-08-16:
  `grep -n "hostAuthorableFeatures" -A4 host/MacHost/carlink_macOS/OCBM/AirPlaySetupSession.swift`
  → six tokens, neither of the two present.

- **Pair-RESUME is absent.** Only pair-setup and pair-verify exist; there is no persisted-session-id
  resume and no resume→verify fallback, so a known device always pays the full pair-verify round trip.
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §"Apple's session/lifecycle model", `R-11-1`. Verified open 2026-08-16:
  `grep -rni "pair-resume\|pair_resume\|pairResume" --include="*.rs" --include="*.swift" --include="*.kt" .`
  → zero hits.

- **The Siri and TEARDOWN fixes from the docs/carplay/03_SDK_GROUND_TRUTH.md pass have never been individually exercised on
  hardware.** Structurally verified only; the third member of that trio (cluster content) has since
  been hardware-confirmed. The remainder needs its own hardware session: under `R-49-7` the same pass
  silently broke wireless metadata for ten days because whole-session health was read from A/V alone.
  Source: `docs/carplay/03_SDK_GROUND_TRUTH.md` §10, `R-49-7`. Verified open 2026-08-16:
  `ls crates/vendor/receiver/tests/` → `control.rs net.rs r4_c2_schema.rs setup_stream_130.rs`; no
  Siri or TEARDOWN test and no capture named for either.

- **RCS DataStream DETECT-shaped first frame and BT `0x4E0A`/`0x4E0B`/`0x4E0D` are unhandled.** Required
  response unknown. Facts: `docs/carplay/05_METADATA_AND_CONTROLS.md` §4 "Unhandled inbound frames".

---

### Radios, box identity & bring-up

- **Broadcom and NXP mappings are refused, not resolved — those units report `unsupported` and get no
  wireless.** Closing it means slicing the dispatcher to the unit's own SDIO branch and resolving
  that branch's literal `var=value` assignments. Emitting the raw text instead is the documented
  silent-false-success failure (docs/wireless/01_BT_AND_RADIO.md §6d).
  Source: `docs/wireless/01_BT_AND_RADIO.md` §7. Verified open 2026-08-16:
  `grep -n "safe_cmd" -A8 boards/ccpa-imx6ul/rootfs/script/radio_detect.sh` → the refusal is still
  `case "$_c" in *'$'*|*'`'*|…) echo "" ;;`, which blanks any vendor line carrying an unexpanded
  variable; no closed-form Broadcom/NXP mapping has been added beside it.

- **Broadcom is entirely untested, and RTL8733BS / SD8987 are unexercised.** The seam resolves them
  from their own dispatchers by design, but this is measured only on 0xc822. On Broadcom, `wlan0` does not exist until explicitly created on top of `sta0`, and
  no Broadcom hardware is available to this project.
  Source: `docs/wireless/01_BT_AND_RADIO.md` §7, and §5's hardware-validated results (RTL8822CS only). Verified open
  2026-08-16: `grep -n "c822" boards/ccpa-imx6ul/rootfs/script/radio_detect.sh` → `0xc822) CHIP=realtek_rtl8822cs`
  is the id §5 validated; this is a hardware-coverage gap, so no grep can close it.

- **`RADIO_BT_PRELOAD_CMD` is consumed by `radio_hal.sh` but never emitted by `radio_detect.sh`.** A
  mapped-path unit needing `fw_loader_linux` before BT attach would silently never run it. Moot while
  IW416 resolves to the `owned` (stock kernel) or `baseline` (mainline) backend, latent otherwise
  (`radio_detect.sh` checks the `baseline` tier first).
  Source: `docs/wireless/01_BT_AND_RADIO.md` §7. Verified open 2026-08-16:
  `grep -rn "RADIO_BT_PRELOAD_CMD" box/ boards/ccpa-imx6ul/ tools/ boards/rpi4-aaos/` → three hits, all in `radio_hal.sh`; zero in
  `radio_detect.sh`.

- **"One box, one name" is not achieved — the Rust side never reads `/etc/carplay_ident`.** It no longer
  hardcodes `wlan0`: since 2026-10-30 `av.rs`, `box_identity.rs`, iap2-core `device_suffix()` and `ocbmd`
  `wifi_mac()` enumerate `/sys/class/net/*/phy80211` (`box_common::net::wlan_iface()` or the same rule inline), and
  `WLAN_IFACE` is gone. `btd`, `bt_on.sh` and `ocbmd`'s `bt_name_from()` each derive a
  name independently, and because the supervisor execs `btd` after `radio_hal.sh bt_on`
  the controller advertises `CarLink-<suffix>` rather than the seam's `ccpa-<4hex>`. The suffixes can
  diverge too, not just the prefixes.
  Source: `docs/wireless/01_BT_AND_RADIO.md` §6c/§7, `R-57-1`. Verified open 2026-08-16:
  `grep -rn "carplay_ident" ccpa crates tools pi host` → four hits, all in
  `radio_hal.sh`/`radio_ap_up.sh`, none in Rust; `grep -n "wlan0" crates/vendor/wireless/src/av.rs crates/vendor/wireless/src/box_identity.rs crates/vendor/iap2-core/src/message.rs box/ocbmd/src/main.rs`
  → `const WLAN_IFACE: &str = "wlan0"` plus three `/sys/class/net/wlan0/address` reads (the 2026-08-16
  result; superseded for `wlan0` by the 2026-10-30 enumeration, see `docs/wireless/01_BT_AND_RADIO.md` §7).

- **There is no reversible radio verification GATE in the baseline, run while still on NCM — ACCEPTED
  DESIGN (owner decision 2026-10-28).** The baseline installs the seam and *reports* the resolved
  platform, but nothing gates the install on a pass/fail radio result or reverts on failure. This is
  deliberate: `tools/ncm_base_install.sh` says the report is "Informational only - nothing gates on it",
  because an unrecognised variant must still install (it keeps its own vendor dispatcher) and a failing
  report line must never skip the safety checks that follow it. Kept listed so it is not re-raised.
  Source: `docs/wireless/01_BT_AND_RADIO.md` §7. Verified open 2026-08-16:
  `grep -n "radio_detect" tools/ncm_base_install.sh` → the only invocation pipes
  `sh /script/radio_detect.sh` into a `grep -E "CHIP|SDIO_DEVICE|…"` summary print, with no exit-code
  test and no revert path.

- **`ocbm_install.sh` has no generic manifest cross-reference assertion.** The specific Realtek
  failure it would have caught is closed (the installer always installs the whole OCBM set, seam included), but a
  future shipped script referencing a path the target lacks would still slip through.
  Source: `docs/wireless/01_BT_AND_RADIO.md` §7. Verified open 2026-08-16:
  `grep -n "assert" tools/ocbm_install.sh` → one hit, a comment about the inittab; `manifest()` emits
  `local|remote|mode` lines (boot glue plus every `ocbm-set` line) consumed by `push_file` with no cross-reference check.

- **The startup decode transient described in `docs/wireless/01_BT_AND_RADIO.md` §6b is unexplained and unfixed.**
  Source: `docs/wireless/01_BT_AND_RADIO.md` §7. Verified open 2026-08-16: no code carries a fix or a tracking marker —
  `grep -rn "decode transient\|startup transient" crates ccpa` → zero hits.

- **C2Air HFP (`AT+CLIP` failure, no SCO mapping) and restored-bond `AUTH_FAILED` re-pair.** Causes
  unknown. Facts: `docs/wireless/01_BT_AND_RADIO.md` "C2Air radio tests" (C2Air Bluetooth table).

---

### macOS host app

- **AA stream self-restart (landed 2026-09-04, `AppDelegate.scheduleAARestart`).** ocbmd forwards only
  changes of the owner flag on a 500 ms poll, and a wireless-AA re-bootstrap flips it
  `wireless-aa → '' → wireless-aa` within 2 ms, so a session that ended on its own got no new mode
  edge and the pump dropped the phone every 30 s ("no host app opened the AA stream"). The app now
  reopens the stream itself (2/4/8/10 s back-off) while the last reported mode is still an AA mode.
  Exercised on device the same day: after the phone refused a tier-4 H.264 declaration and closed
  the transport, the app logged "reopening the stream in 2 s" and the phone re-attached on the retry.
- **HFP uplink clock drift (open, minor).** During a call the box pads about one 20 ms silence
  packet per 5 s on the SCO uplink (`uplink underrun: 1 packets ... in the last 5 s`): the app's
  48 kHz→8 kHz capture delivers ~49.8 frames/s against the controller's 50. Inaudible so far; if
  needed, resample against the SCO clock rather than the capture clock.
- **AA telephony-over-Wi-Fi experiment — CLOSED 2026-09-04**, see `docs/androidauto/03_WIRELESS.md`
  §6: declaring a type-4 sink makes the phone drop the transport right after service discovery.
  `AA_TELEPHONY_SINK` must never ship on.
- **Video P-chain holes (V6 renderer-off-main-thread fix): LANDED, measured on the 2026-09-04 03:21Z session: 1 eviction and 1 keyframe request at session start, 0 decode failures (down from 30 evictions with V5 alone).** V5
  (bounded IDR-protecting `AVCCFastPath.FrameFIFO`, depth 3, both decode/enqueue hand-offs) fixed the
  original depth-1 latest-wins drop and was measured on device: drops collapsed to a start-of-session
  burst of 30 `evict-oldest-P`, all on the ENQUEUE hand-off, in the first 25 s, then none — pointing at
  the main thread as the consumer stalling on window/appearance/format-ready work during that window.
  V6 moves the renderer hand-off (`drainEnqueue`) off main onto a dedicated `renderQueue`, so nothing
  on the frame path touches main any more; latency fields were renamed in the same pass
  (`wrapLatencyMs`/`handoffLatencyMs`, `wraplat=` in `AVmon`, replacing the V5 `declat`/`decodeLatencyMs`
  names, which measured a buffer wrap, not decode). **Next relaunch must confirm:** the start-of-session
  enqueue-queue burst is gone, `dropFps`≈0 in steady state, and `handoffLatencyMs` stays inside one
  frame interval. Detail: [`../host/00_MACOS_HOST_APP.md`](../host/00_MACOS_HOST_APP.md) "Host decode
  pipeline".

> *(2026-10-28: this block pointed at a non-existent "Phase 4" for three host-app defects. Of them,
> `host/ocbm-host` `do_hello` now sends `host_instance_nonce()` rather than a constant, so that one looks
> CLOSED; `sendHello()` in `OCBMClient.swift` and `FieldInfo.inertKeys` were not re-evaluated, UNVERIFIED.)*

- **Multi-touch handler (macOS), `AppDelegate.carPlayView(_:didMultiTouchTwo:)`.** CarPlay: two-finger
  points go out as `sendTouch` per finger when the pushed config arms `touchScreenSupportsMultiTouch`
  (`OCBM.configArmsMultiTouch`); otherwise one log line and nothing sent. Android Auto: the same points become
  multi-pointer TouchEvents (`AAMultiTouch`, `docs/androidauto/01_SESSION_AND_AV.md`). Bench verbs `drag`, `pinch`, `scroll` (two-finger: CarPlay only) and
  `set multitouch` drive it (`docs/host/00_MACOS_HOST_APP.md`). CarPlay device result: `docs/host/00_MACOS_HOST_APP.md`
  bench verbs; Android Auto: not tested on device.

- **Touch aspect is still derived from the advertised/persisted resolution, not from the decoded
  frame.** `CarPlayView.videoAspect` — which defines `videoRect` and therefore every normalized touch
  coordinate — is seeded and updated only from `VehicleConfigModel.persistedMainResolution()`.
  Source: `docs/host/00_MACOS_HOST_APP.md` Tier 2 #8. Verified open 2026-08-16:
  `grep -rn "updateVideoAspect" host/MacHost/carlink_macOS --include="*.swift"` → one caller,
  `MainWindowController.applyResolution`, itself driven by `persistedMainResolution()`.

- **The bounded resubscribe with an atomic `OCBMAVDecrypt.reset()` never landed.** `OCBMAVDecrypt` has
  no `reset()` at all, so a resubscribe cannot re-lockstep the ChaCha counter; the retry rides the
  1 Hz heartbeat and is bounded only by session lifetime.
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §"Supporting layers" (P1 residue), `R-11-1`. Verified open 2026-08-16:
  `grep -n "func reset" host/MacHost/carlink_macOS/OCBM/OCBMAVDecrypt.swift` → zero hits. *(2026-10-28:
  that grep now hits one `static func reset()`, which only clears the cached screen geometry for
  `get viewarea`; it does not reset the ChaCha counter, so the item stands.)*

- **The session log still carries no build stamp — only `Version: 1.0`.** docs/ops/05_AUDITS.md called
  this "the cheapest fix here" after three sessions were lost to a stale binary; not landed.
  Source: `docs/ops/05_AUDITS.md` §1. Verified open 2026-08-16:
  `grep -rn "CFBundleVersion\|buildStamp\|buildDate" host/MacHost/carlink_macOS/App/` → nothing;
  `FileLogger.preamble()` prints `CFBundleShortVersionString` only.

- **`CT_RADIO` (0x16) is complete box-side but has no app-side caller.** Until the Settings-toggle
  wiring lands, the app's only radio controls are quit, `wireless: false` at next connect, and the
  automatic off-on-app-loss.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §3. Verified open 2026-08-16:
  `grep -rn "sendRadio" host/MacHost host/CarlinkAndroid tools` → exactly one hit, the definition
  in `OCBMClient.swift`.

- **`FileLogger` has no in-session size or rotation cap.** Only an age-based sweep exists (delete
  files older than 14 days at startup), so one long session can grow a file unbounded.
  Source: `docs/ops/05_AUDITS.md` §"FIXES APPLIED — DEFERRED". Verified open 2026-08-16:
  `grep -n "prune\|fileSize\|truncate\|maxFile" host/MacHost/carlink_macOS/App/FileLogger.swift`
  → only `pruneOldLogs()`.

- **Media-port coordination — the app still cannot choose the media ports.** The box pre-binds and its
  own local response doubles as the oracle; the host copies `dataPort`/`controlPort` verbatim and
  passes non-authorable types straight through. This is the only open clause left in this file's
  "Open design items".
  Source: `docs/ops/04_OPEN_ITEMS.md` §"Open design items", `docs/ocbm/00_PROTOCOL.md` §"RTSP channel". Verified open 2026-08-16:
  `grep -n "Pre-bind + oracle" -A4 crates/vendor/receiver/src/relay.rs`;
  `grep -n "copyPort" host/MacHost/carlink_macOS/OCBM/AirPlaySetupSession.swift`.

- **No NACK retransmit.** Recovery is keyframe-request-on-seq-gap only; there is no bidirectional NACK
  channel on either end.
  Source: `docs/host/00_MACOS_HOST_APP.md` Tier 4. Verified open 2026-08-16:
  `grep -rni "nack\|retransmit" --include="*.rs" --include="*.swift" .` → every hit is iAP2
  link-layer; zero in any A/V or OCBM path.

- **Decoder color attachments (709 / 601-4 / sRGB) are not set.** Color is left to VideoToolbox
  inference; the only attachment touched is the per-sample NotSync flag.
  Source: `docs/host/00_MACOS_HOST_APP.md` Tier 4 ("cheap insurance"). Verified open 2026-08-16:
  `grep -rn "ColorPrimaries\|TransferFunction\|YCbCrMatrix" host/MacHost/carlink_macOS --include="*.swift"`
  → zero hits.

- **No rate-matched ring buffer for long-session A/V clock drift; the behaviour on drift is to DROP.**
  The audit said "add one if it appears"; the audio player's own comment names clock drift as the
  reason it caps and drops.
  Source: `docs/host/00_MACOS_HOST_APP.md` Tier 4 (conditional). Verified open 2026-08-16:
  `grep -rni "drift\|ringBuffer\|rateMatch" host/MacHost/carlink_macOS --include="*.swift"` → one
  hit, `AudioPlayer.swift`'s drop comment.

- **The OCBM frame header's `seq` (offset 12, u32) is written by every endpoint and read by none.**
  Distinct from the `SEAM_MAGIC` per-video-frame `u64` seq, which *is* read. The audit flagged it
  as a dead field.
  Source: `docs/host/00_MACOS_HOST_APP.md` Tier 4 OCBM cleanup. Verified open 2026-08-16:
  `grep -rn "\.seq" --include="*.rs" crates/ocbm-proto box/ocbmd host/ocbm-host | grep -v "self.seq\|seq: "`
  → one hit, a unit assertion.

- **The SOM/EOM single-frame contract is neither asserted on the host nor implemented as coalescing.**
  `OCBMReassembler` surfaces `flags` on `OCBMFrame` and does not validate SOM/EOM, so a fragmented
  frame would be delivered silently truncated. `OCBMClient.deliver` reads `frame.flags & OCBM.fNewSource`
  for the video, alt-video, audio and voice feeds; only the SOM/EOM bits are unread (2026-10-28).
  Source: `docs/host/00_MACOS_HOST_APP.md` Tier 4 OCBM cleanup. Verified open 2026-08-16:
  `grep -rn "\.flags" host/MacHost/carlink_macOS --include="*.swift"`; re-read 2026-10-28.

---

### Tests, tooling & install

> *(2026-10-28: this block pointed at a non-existent "Phase 4" items 3 and 10. Item 3,
> `ocbm_install.sh` not installing `iap_role_switch`, is CLOSED (see the box-daemons note above). Item 10, a
> documentation coverage gap, is undefined and dropped.)*

- **The Swift config emitter has no unit-level coverage — PARTLY MITIGATED (2026-10-28).**
  `host/MacHost/tests/run_tests.sh` now runs `tools/check_app_yaml_fixture.py` first, which fails the suite when the
  Rust-side literal copy of the app's emitted document is stale (regenerated by
  `tools/regen_app_yaml_fixture.py`); that guards the emitted document, not the emitter's code paths.
  `host/MacHost/tests/run_tests.sh` still compiles `VehicleConfig.swift` but not `SettingsWindow.swift`, where the emitter
  lives. App/box schema drift is the recurring failure mode on this workstream;
  docs/carplay/04_CAPABILITIES_AND_CONFIG.md calls this the highest-value open item on workstream C. A built,
  mutation-verified proof of concept is preserved in `scratchpad/`; its golden string is stale.
  Source: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §3 row C. Verified open 2026-08-16:
  `grep -n "VehicleConfig.swift\|SettingsWindow" host/MacHost/tests/run_tests.sh` → one hit;
  `grep -n "iapConfigYAML" host/MacHost/carlink_macOS/App/SettingsWindow.swift` → the emitter is
  in the uncompiled file.

- **`EMITTED_KEYS` is an allowlist, not a contract — 36 keys pinned against 77 the host reads.**
  Renaming any of the ~41 unpinned keys blanks a pane with the suite green. Count `EMITTED_KEYS` rows with
  `awk '/const EMITTED_KEYS/,/^\];/' crates/vendor/iap2-core/src/metadata.rs | grep -c '^\s*("'` (36 on 2026-10-19).
  Source: `docs/ops/05_AUDITS.md` §6. Verified open 2026-08-16: the `const EMITTED_KEYS` table in
  `crates/vendor/iap2-core/src/metadata.rs` has **36** `("kind", "key")` rows, against
  `grep -oE '(str|int|dbl|num|bool)\("[a-zA-Z]+"\)' host/MacHost/carlink_macOS/App/MetadataWindow.swift | grep -oE '"[a-zA-Z]+"' | sort -u | wc -l`
  → **76** on 2026-08-16, **77** on 2026-10-19.

- **`host_app_reads_every_emitted_key` still scans the whole Swift file unscoped.** The key half of
  the assertion is a bare whole-file `contains("\"key\"")`, so an unrelated literal anywhere in
  `MetadataWindow.swift` satisfies it.
  Source: `docs/ops/05_AUDITS.md` §6. Verified open 2026-08-16:
  `grep -rn "host_app_reads_every_emitted_key" --include="*.rs" .` → the body is
  `if !src.contains(&format!("\"{key}\""))` against the entire file.

- **`skip_list_narrows_the_declaration` is still tautological, and `file_setting()` has no test.** The
  skip lever itself now has genuine coverage via `active_with_skip`, but the named test is unchanged
  and the `/tmp/carplay_metadata` parser has one caller and zero tests.
  Source: `docs/ops/05_AUDITS.md` §6. Verified open 2026-08-16:
  `grep -rn "skip_list_narrows_the_declaration\|file_setting" --include="*.rs" crates` → the test is
  still an `Iterator::filter` assertion; `file_setting` has a definition and one caller, no test.

- **`stream.rs` key derivation is unpinned — no known-answer test for the HKDF salt, info labels or
  nonce layout.** Encrypt/decrypt are exact inverses tested only for determinism, so a typo in
  `"DataStream-Salt"` passes the whole suite and kills every session.
  Source: `docs/ops/05_AUDITS.md` §6. Verified open 2026-08-16:
  `grep -rn "salt" crates/vendor/receiver/src/stream.rs crates/vendor/receiver/tests/*.rs` → the
  literals appear only in `derive_stream_keys`, never in an assertion.

- **The cross-language ChaCha20 known-answer test is half written — PARTLY CLOSED (2026-10-28).**
  The Swift half exists: the section "OCBMAVDecrypt — ChaCha20-Poly1305 known-answer (external CryptoKit
  vectors)" in `host/MacHost/tests/main.swift` opens a vector sealed by CryptoKit, not by `OCBMAVDecrypt`. There is
  no Rust-side vector (the same hex appears in no Rust test), so the Swift decrypt is not pinned against
  the Rust encrypt that the box runs.
  Source: `docs/ops/05_AUDITS.md` §"Desk-side prep". Verified open 2026-08-16:
  `grep -rn -i "known_answer\|chacha" host/MacHost/tests/main.swift` → no matches; re-read 2026-10-28.

- **`ocbmd` is still built at `opt-level = "z"`; the "measure first" decision was never taken.**
  `chacha20`, `poly1305`, `chacha20poly1305`, `ocbm-proto` and `receiver` are speed-tuned; the daemon
  that runs the poll loop and the per-frame forward is not.
  Source: `docs/ops/05_AUDITS.md` §"Also deferred", `docs/wireless/01_BT_AND_RADIO.md` §3. Verified open 2026-08-16:
  `grep -n "profile.release.package" Cargo.toml` → five overrides, none for `ocbmd`.

- **No swiftlint config.** The optional config from the structural batch was never created.
  Source: `docs/ops/05_AUDITS.md` §"Structural". Verified open 2026-08-16:
  `find . -name '.swiftlint.yml' -o -name 'swiftlint.yml'` → no matches.

- **The `/info` diff of a live Simulator session against ours on the same phone has never been
  performed.** docs/carplay/03_SDK_GROUND_TRUTH.md §11 names it as the productive move after concluding no further accessory-side
  RE explains why iOS ignores well-formed commands. **Read with `R-49-1`:** the diff as an
  *investigation* survives; "then tune it box-side" does not — `/info` content is app-authored.
  Source: `docs/carplay/03_SDK_GROUND_TRUTH.md` §11, `R-49-1`. Verified open 2026-08-16:
  `grep -rn "diff a live Simulator" docs/*.md` → only docs/carplay/03_SDK_GROUND_TRUTH.md's own lines; no follow-up doc or capture.

- **`CARPLAY_EVENTS_LOG` is set by no spawn site, so docs/ops/02_TESTING.md's byte-level discriminator greps read 0
  on a healthy box.** Reviving them means setting it in the `carplayd` spawn env first.
  Source: `docs/ops/02_TESTING.md` §"The discriminator", `R-46-1`. Verified open 2026-08-16:
  `grep -rn "CARPLAY_EVENTS_LOG" --include="*.rs" --include="*.sh" . | grep -v docs/` → four hits,
  all readers; `grep -n "carplayd" tools/session_supervisor.sh` → the spawn env is
  `OCBM_FWD_ENC=1 $CM $LT $MB`.

- **`tools/ocbm_boot.sh` stale duplicate — CLOSED 2026-11-02:** the file was deleted in the reorganisation (phase 1); `boards/ccpa-imx6ul/rootfs/script/ocbm_boot.sh` is the only copy.

- **`carplay-status.sh` — the reader for the `/tmp/carplay_state` verdict — CLOSED (2026-11-30).** It is
  a line of the one OCBM set (`baseline/common/shared/ocbm-set`), so every installer places it with the rest.
  History: on 2026-08-16 only the removed subset tool `install_fhs.sh` placed it and `ocbm_install.sh`'s
  manifest did not list it (an incomplete install, predating Rule #1; not a supported configuration).
  Source: `docs/carplay/02_SESSION_LIFECYCLE.md` §"Supporting layers" (Observability).
  Verify: `grep -n "carplay-status" baseline/common/shared/ocbm-set`.

- **The stock-derived CCPA rootfs network surface is unhardened — weak default PSK, unauthenticated
  `telnetd`, bare dropbear, no AP isolation, no iptables.** (Scope, 2026-10-28: this is the production
  rootfs. The separate `baseline/` image differs: telnetd is rescue-only and bound to the NCM address, and
  dropbear takes a key or a documented dev password; see `baseline/README.md`.) `radio_ap_up.sh` refuses to BLANK the passphrase but only
  writes one when the existing key is absent or under 8 chars, so an existing `12345678` is never
  replaced. **Deliberate development posture** (telnetd is the documented rollback channel): an owner
  decision, not a defect or oversight.
  Source: `docs/ops/05_AUDITS.md` §7 ("Outside the review's scope, for the owner"). Verified open 2026-08-16:
  `grep -n "wpa_passphrase" boards/ccpa-imx6ul/rootfs/script/radio_ap_up.sh` → the guard is `[ "${#PSK}" -lt 8 ]`;
  `cat boards/ccpa-imx6ul/rootfs/etc/init.d/rcS` → `busybox telnetd -l /bin/sh -p 23 &`;
  `grep -rn "ap_isolate" box/ boards/ccpa-imx6ul/` → no matches.

### AirPlay-only mode (experimental; implemented 2026-11-12)

Detail, evidence and the plan: `docs/ocbm/02_AIRPLAY_ONLY_MODE.md` (§3 is the verified/open table; §9 the
implementation notes). Wire: `docs/ocbm/00_PROTOCOL.md` *AirPlay-only mode*. Closed with evidence: the type 96
key, offline decode, session length (probe runs); the box tunnel with a real iPhone (`ocbm-host airplay`, 0
failed frames/packets); live playback in the macOS AirPlay Test Host for mirroring (video + type 96) and for
Music-only (type 103); capcheck / `pull_and_check.sh` HEVC labelling (reads the `hvc1`-wrapped `hvcC`; 4K captures: hevc Main 994 × 2160, 485 frames decode; B7 h264 High 498 × 1080, 1584 frames; commit 78867b3). Open, one line each:

- **MFi license coverage** for an AirPlay (non-CarPlay) receiver is unconfirmed with Apple. Owner item;
  `docs/ops/07_AUTHORIZATION.md` (AirPlay-only mode).
- **Live check of the new test-host build** (readout, pacing, HEVC) with a real iPhone and box: not done. The
  earlier `video.fps: 0` could not be reproduced (best explanation, INFERRED: it covered only the 0.5 s between
  status polls while iOS sends no frames on a still screen); the new 2 s / average / header-timestamp readout is
  a different measurement, offline-verified only.
- **Display pacing evaluation.** The test host now measures inter-frame jitter against the header timestamps and
  has optional pacing ("Smooth playback", default off, 100 ms buffer, not remembered). Whether it improves what
  the owner saw (some sluggish video; the phone also encodes only on screen change) is not evaluated.
- **Type 103 underruns** (2 in one snapshot of a Music-only session): isolate (playout start, backlog, the
  ungated audio lane).
- **A/V sync and PTP/NTP.** No sync in the test host; the box answers no NTP and follows no PTP. Whether real
  sync or long sessions need it is open (nothing failed in up to 4.5 min).
- **Keyframes / loss recovery.** One IDR per mirroring session and no keyframe request: a decoder that loses
  a frame or starts late cannot recover within the session.
- **HEVC / larger canvas.** Answered on the wire (`02_AIRPLAY_ONLY_MODE.md` §4.10): HEVC Main only with bit 42
  **and** a 3840 × 2160 canvas; `maxFPS` drives the rate. **Implemented** on the box and protocol (commit
  78867b3: request TLV `0x06`, validated display, `ocbm-host airplay --hevc`) and in the test host (working
  tree), verified on the box with a synthetic HEVC sender and offline in the host. Still open:
  - **Live HEVC check:** a real iPhone with `--hevc` through the test host and through `ocbm-host airplay`, and
    the mDNS record as seen from the Mac.
  - **Identity per feature set (INFERRED risk):** `airplayd` keeps one identity across HEVC on/off; if iOS caches
    features per identity, a phone that saw the receiver without bit 42 might stay on H.264. The probe used a
    fresh identity per feature set. Decide after the live check.
  - **Reserved flag bits:** the box ignores them, the test host refuses them; align later.
  - The HEVC size threshold (only 720p, 1080p, 2160p tried), why D4k60m ran 49.8 fps and D4kn 30 fps while
    advertising 60, 120 fps, HDR/444 `displays` keys (formats unknown), sustained box load and Mac decode load
    at 4K.
- **Protected video.** Mirroring went near-black while an Apple Music music video played, while first-party
  iOS UI mirrored bright in another session (INFERRED: DRM withheld). Isolate in one session.
- **Power loss vs RAM-only deploys (ops note).** Files replaced in `/opt/ocbm` at run time are lost when the
  box loses power (seen 2026-11-12: it came back on the older flashed overlay without AirPlay mode). Hand-replacing
  files there is a manual development step, only with the owner's direct authorization, and a unit carrying
  hand-copied parts is INCOMPLETE and must not be distributed. Flash the complete overlay (`ocbm-overlay write`)
  before any test that may power-cycle the box. Recorded in `docs/ops/00_BUILD_AND_DEPLOY.md` (OCBM overlay).
- **Mode across reboot (decision record).** The box always boots into projection; AirPlay-only mode exists
  only while a host requests it and keeps beating. Decide whether that is the intended product behaviour.
- **AP credentials are not persisted** (host-supplied per request, heartbeat-driven). Decide whether they
  should ever be; today they are in neither `MGMT_INFO` nor any log.
- **Control surface.** Host → phone volume, remote commands (no DACP in AirPlay-2 sessions; path unknown),
  touch/HID: none built.
- **MFi chip wake-up.** The first transaction after idle NAKs and a retry succeeds (seen repeatedly);
  confirm the cause and that the retry budget covers it under the chip lock shared with CarPlay daemons.
- **Probe captures.** The 12 MB per-stream cap fills in about a minute of busy video; three UDP packets from
  the phone to unlistened box ports (16403, 3492, 3485) in one session are unexplained.
- **Coverage.** Several sessions in a row and audio ↔ mirroring switching under one daemon, Wi-Fi
  coexistence, apps other than Music and Screen Mirroring, an MFi 3.0 chip, other iOS versions.

---

### Closed by decision — do NOT re-plan these

Owner decisions, not unfinished work.

- **LogTransfer Tier-2 (serving the archive) will NOT be implemented** — owner directive 2026-08-07,
  no upside. Tier-1 advertise/negotiate is landed and device-proven. The byte-level unknowns
  (numeric `messageType`/`payloadType`, checksum algorithm and width, chunk-dict serialization,
  default/max `TransferChunkSize`) are recorded in `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §2.
- **Enhanced Siri is OUT OF SCOPE** — owner directive 2026-08-07; it needs a full hot-word and
  voice-analysis stack outside an A/V adapter's remit. The box stays advertise-inert and the app
  tooltip already says so (`docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §6). Button-Siri works; the always-listening path does not exist.
- **The docs/carplay/03_SDK_GROUND_TRUTH.md §8 item 3 task "Emit `displayPanels[]` — the alt-content root cause" is REFUTED as a
  causal claim** (`R-49-2`, owner-confirmed on hardware 2026-08-11): cluster content works and its
  elements are toggleable via `showUI` query parameters. The *emission* remains unimplemented and is
  listed above under the capability surface as a schema-completeness item, not as the cluster fix
  docs/carplay/03_SDK_GROUND_TRUTH.md §8 still presents it as.
- **The old "Phase 1" (device identifiers and the vendor firmware backups) is closed in full** by
  owner decision. Nothing from it belongs in this index. (2026-10-28: the phase list itself is not in
  this file; this bullet is its only trace.)
- **The `MGMT_ENTER_NCM` second-reboot (2026-09-03) is CLOSED BY OWNER DECISION — not to be
  investigated.** A second, unexplained reboot ~60 s into the resulting NCM boot happened once in
  three cycles that hour and `/tmp` did not survive to record a cause; kept for the record only.
- **Numeric-comparison SSP: box-initiated interactive answer is NOT the default, by owner decision
  after measurement (2026-09-04).** iOS refuses to hold a box-initiated numeric-comparison request
  open for a human to answer on the accessory (`pairingComplete result:162` instantly). The box
  confirms its own side immediately by default; the interactive wait lives on only behind
  `BT_SSP_INTERACTIVE=1` / `pairing: numeric_comparison_interactive` as a bench lever. Full
  measurement: [`../wireless/01_BT_AND_RADIO.md`](../wireless/01_BT_AND_RADIO.md).

---

### Found closed — documents still call these open

Each entry was listed as open, planned or deferred by a source document (or a status banner) and is
shipped in the current tree. Listed here to retire the stale "open" claims.

**Moved here from "Open items" by the 2026-10-28 audit (code and git evidence):**

- **`connect_seam` is numeric-only.** `connect_seam` in `box/ocbmd/src/main.rs` parses a `SocketAddr` and its
  doc comment reads "Literal addresses ONLY". Introduced in `949112b` (2026-09-03).
  Verified: `git log -S'Literal addresses ONLY' -- box/ocbmd/src/main.rs`.
- **W9 and the "hardcoded Raspberry Pi BT MAC" are closed in code.** `ACCESSORY_BT_MAC` no longer exists;
  `accessory_bt_mac()` in `crates/vendor/wireless/src/bt_driver.rs` reads this unit's own
  `/sys/class/bluetooth/<hci>/address` once and falls back to a locally-administered placeholder, so a
  foreign address never goes on the wire (`949112b`). No archived hardware run of the byte-pinned BT
  Identify with the new value: hardware validation UNVERIFIED.
  Verified: `grep -n "fn accessory_bt_mac" crates/vendor/wireless/src/bt_driver.rs`.
- **`nightMode` / `rightHandDrive` — CLOSED.** `nightMode` was dropped from the emitted YAML by owner
  decision (2026-09-02); no key exists on the wire for the box to drop. `rightHandDrive` is a CarPlay `/info`
  boolean (`kAirPlayKey_RightHandDrive`, `AirPlayCommon.h:1103` in R14G17); `info.rs` emits it, the app derives
  it from `driverPosition == right`, and it was DEVICE-VERIFIED 2026-09-05 (2400x960 wireless, iOS moved the
  app rail, status bar and app-grid button to the right edge, owner-confirmed). `FeatureMatrix.swift`'s
  `(.driverPosition, .carPlay)` arm is `.supported`/`.proven("2026-09-05", ...)`. Full account:
  `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` §rightHandDrive.
  Verified: `grep -n "right_hand_drive" crates/vendor/receiver/src/info.rs`.
- **The macOS app pushes `hidConfig.touchScreenSupportsMultiTouch`** (default `false`, emitted in the
  `hidConfig` block of the `yaml` document in `host/MacHost/carlink_macOS/App/SettingsWindow.swift`, not by
  `iapConfigYAML`). Host handler: `AppDelegate.carPlayView(_:didMultiTouchTwo:)` (see above).
  Verified: `grep -n "touchScreenSupportsMultiTouch" host/MacHost/carlink_macOS/App/SettingsWindow.swift`.
- **The USB read loop no longer clears the pipe on a timeout.** `USBTransport.swift` takes the
  `kUSBTransactionTimeout` arm with `continue` and an explicit "NO ClearPipeStallBothEnds" comment; the error
  branch clears, then sleeps 20 ms before retrying. Residual: the error branch clears on any non-timeout
  read error, not only `kIOReturnPipeStall`.
  Verified: `grep -n "ClearPipeStallBothEnds\|usleep" host/MacHost/carlink_macOS/USB/USBTransport.swift`.
- **Metadata seam deltas keep their order.** `MetadataWindow.swift` hops to the main actor with a
  FIFO-preserving `assumeIsolated` (comment: an unstructured `Task { @MainActor }` "has no cross-task
  ordering guarantee"). Verified: `grep -n "assumeIsolated\|cross-task ordering" host/MacHost/carlink_macOS/App/MetadataWindow.swift`.
- **`OCBMAudioStreamFormat.bits` is read** (`OCBMAVBridge.swift`, `Int(fmt.bits) / 8`).
  Verified: `grep -rn "fmt.bits" host/MacHost/carlink_macOS/OCBM/`.
- **`ocbm_install.sh` installs `iap_role_switch`** (the manifest lists `boards/ccpa-imx6ul/tools/iap_role_switch.armv7` ->
  `/usr/bin/iap_role_switch`). Verified: `grep -n "iap_role_switch" tools/ocbm_install.sh`.

**From this file's own tracking (previously listed above under "Box daemons"):**

- **Pairing-hold latch is DEPLOYED, not staged.** `rfcomm_uspace::pairing_aware_connect` (now
  `crates/bt-common/src/rfcomm_uspace.rs`) is on the box and measured against iOS 27
  (2026-09-03/04): [`../wireless/01_BT_AND_RADIO.md`](../wireless/01_BT_AND_RADIO.md) §"Connect hold".

**From `docs/ops/05_AUDITS.md` §DEFERRED and §"DEAD CODE inventory":**

- **MicCapture re-wired, not retired.** `AppDelegate` instantiates it and pipes `onPCMData` to
  `client.sendMicPCM`, started and stopped from `onUplinkGate`.
  Verified 2026-08-16: `grep -rn "MicCapture\|onPCMData" host/MacHost/carlink_macOS`.
- **NowPlayingManager and CallManager retired by deletion** (which also closes M-h).
  Verified: `find host -name 'NowPlayingManager*' -o -name 'CallManager*'` → no matches.
- **The legacy `AdapterProtocol` subsystem is gone**, with `TouchAction`/`CommandID`/the LE helpers
  extracted to `InputTypes.swift` exactly as docs/ops/05_AUDITS.md §Structural planned.
  Verified: `find host -type d -name Protocol` → nothing.
- **`ProtocolSessionRecorder` closed by deletion**, not by arming.
  Verified: `find host -name 'ProtocolSessionRecorder*'` → no matches.
- **The staged box deploy of the video fix happened** and was hardware-validated 2026-08-01.
  Verified: `grep -n "struct OutQueue\|out_video" box/ocbmd/src/main.rs`.
- **M-k stereo PCM uplink RTP timestamp fixed** — the advance is per-channel sample-frames on both
  codec arms. Verified: `grep -n "SAMPLE-FRAMES\|per_ch" crates/vendor/receiver/src/uplink.rs`.
- **Three ocbmd LOWs fixed** — blocking `forward_input`, the 30 s `CT_SRC` srcbench, and the CH_IP
  `conns` leak across sessions. Verified: `grep -n "fn forward_input" -A20 box/ocbmd/src/main.rs`
  and the `conns.clear()` calls on both teardown paths.
- **`net.rs` no longer tears down after one pre-A/V read timeout** — the `WouldBlock` arm consults an
  A/V-activity backstop. Verified:
  `grep -n "av_idle_ms\|AV_IDLE_TEARDOWN_MS" crates/vendor/receiver/src/net.rs`.
- **`AltVideoStream.max_fps` and `HidConfig.knob_support` are applied, not dropped**, and the dead
  `MBTN_*`/`ACODEC_*`/`ATYPE_*`/`sevHostGone`/`videoCounter`/`etaEpoch` symbols are swept.
  Verified: `grep -n "alt_max_fps" crates/vendor/receiver/src/vehicle_config.rs`;
  `grep -rn "MBTN_\|ACODEC_\|ATYPE_" crates/ocbm-proto/src/lib.rs` → none.
- **Communications 0x4158 and List 0x4171 are no longer structurally unreachable** — both are
  Extended-tier features in the generated table and `message.rs` unions `RCV_MSG_IDS` with
  `features::received_ids`. Verified: `grep -n "communications\|call_history" crates/vendor/iap2-core/src/features.rs`.

**From `docs/ops/05_AUDITS.md` (its Phase-2 banner is the source of most of these):**

- **eld-codec `AACENC_SBR_MODE=0` landed**; the root cause also included a wrong bitrate. Verified: `grep -n "AACENC_SBR_MODE" crates/vendor/eld-codec/csrc/eld_shim.c`.
- **The desk-side batch shipped verbatim** — `frame_into`/`try_frame_into`, the `OutQueue` cursor,
  `enum SendOutcome { sent, droppedNotSubscribed, writeFailed }`, and the
  `OCBMSessionCoordinator.swift` split. Verified: `grep -n "fn frame_into" crates/ocbm-proto/src/lib.rs`;
  `grep -rn "SendOutcome\|onSubscriptionState" host/MacHost`.
- **C1 timeout shrink + C4 blind-retry removal landed**, tagged in-source by audit id.
  Verified: `grep -n "C1\|C4" host/MacHost/carlink_macOS/USB/USBTransport.swift`.
- **V1 AVCC fast path + V4 backpressure landed** as `Video/AVCCFastPath.swift`.
  Verified: `grep -rn "V1\|V4" host/MacHost/carlink_macOS/Video/`.
- **W1 RFCOMM reassembly landed** — a persistent accumulator with a bounded desync drop.
  Verified: `grep -n "reassembl" crates/vendor/wireless/src/bt_driver.rs`.
- **The W-set landed** — ordered thread joins before A/V teardown, and the AV latch vouches for the
  A/V process by tracked pid: `carplayd` through `AV_AIRPLAYD_PID` (2026-10-28). `AV_RX_CONNECT_PID` was
  removed with the `rx-connect` merge into `carplayd` on 2026-09-08.
  Verified: `grep -n "AV_AIRPLAYD_PID" crates/vendor/wireless/src/av.rs`.
- **The TSan scheme is enabled.** Verified: `grep -rn "enableThreadSanitizer" host/MacHost/` → two
  `YES` entries in the shared xcscheme.
- **Finding B's direction 3 landed** (reap `rx-connect` by both name forms) — docs/ops/05_AUDITS.md's own inline
  note says "only fix direction 3 is unlanded", which is off by one; direction 2 is the open one.
  (2026-10-28: moot; `rx-connect` no longer exists, so nothing is left to reap by name.)
  Verified: `grep -n "pkill" crates/vendor/wireless/src/av.rs`.

**From `docs/carplay/02_SESSION_LIFECYCLE.md` / `docs/carplay/06_AV_PIPELINE.md` / `docs/host/00_MACOS_HOST_APP.md` / `docs/ops/04_OPEN_ITEMS.md` (their banners under-report):**

- **Partial-stream teardown SHIPPED** — `AvSession::teardown` branches on stream count exactly as
  `AirPlayReceiverSession.c` does, with the empty-array-is-a-FULL-teardown correction applied. Both
  `docs/carplay/02_SESSION_LIFECYCLE.md` and `R-11-1` list it under "P2 — NONE SHIPPED".
  Verified: `grep -n "Partial teardown\|outDone=false" crates/vendor/receiver/src/session.rs`.
- **The control-channel inactivity watchdog gated on A/V-active flags SHIPPED** — neither the doc nor
  the ledger records it either way. Verified: `grep -rn "av_idle_ms" --include="*.rs" .`.
- **The 24 kHz mic rate SHIPPED on both ends** — the box negotiates AAC-ELD 24 k mono and the
  host takes the box-negotiated rate rather than hardcoding 16 k.
  Verified: `grep -rn "24000" --include="*.rs" crates/vendor/receiver box/carplayd`;
  `grep -rn "startCapture(" host/MacHost/carlink_macOS --include="*.swift"`.
- **Backpressure-not-drop is in the tree**, not "BUILT … staged" — per-stream out-queues, video gated
  on its own backlog, audio never gated. Verified: `grep -n -i "backpressure\|never gated" box/ocbmd/src/main.rs`.
- **The knob/telephony descriptors, `lane_guidance` and param 30 all shipped**, so `R-06-1`'s
  remaining-work list is itself partly stale. Verified:
  `grep -n "fn knob_descriptor\|fn telephony_descriptor" crates/vendor/receiver/src/info.rs`;
  `grep -rn "lane_guidance" crates/vendor/iap2-core/src/features.rs`;
  `grep -n "ident_info_wireless_transport_declares_route_guidance_param30" crates/vendor/iap2-core/src/message.rs`.
- **AltVideo shipped in full** — `CH_ALT_VIDEO 0x24`, seam `:9005`, dedicated host decoder and window
  — although `docs/host/00_MACOS_HOST_APP.md` Tier 4 still bundles it into one open bullet with VDC and NMEA GPS.
  Verified: `grep -rn "CH_ALT_VIDEO" crates/ box/ host/MacHost`.
- **This file's other two "Open design items" are resolved** — the `receiver_core` rootfs
  footprint (≈3.8 MiB measured) and the SETUP-relay latency (p99 2.36 ms, GO). Neither carries a
  surviving "Still open" clause; only media-port coordination does.

**From `docs/carplay/03_SDK_GROUND_TRUTH.md` / `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` / `docs/carplay/05_METADATA_AND_CONTROLS.md` / `docs/carplay/04_CAPABILITIES_AND_CONFIG.md` / `../wireless/00_WIRELESS_CARPLAY.md`:**

- **`enablesUIAppearance` / `enablesMapAppearance` ARE parsed**, and `uiAppearanceUpdate`,
  `mapAppearanceUpdate` and `changeMapZoomLevel` all exist — docs/carplay/03_SDK_GROUND_TRUTH.md §5's body text still calls them
  absent. Verified: `grep -n "enablesMapAppearance" crates/vendor/receiver/src/vehicle_config.rs`;
  `grep -n "changeMapZoomLevel\|uiAppearanceUpdate" crates/vendor/receiver/src/events.rs`.
- **`knob_support` is wired end to end** (docs/carplay/03_SDK_GROUND_TRUTH.md §8 item 6 already marks this STALE). Verified: `grep -rn "set_knob_advertised" --include="*.rs" crates ccpa`.
- **focusTransfer's lever and per-view `/info` flag DID land** — docs/carplay/04_CAPABILITIES_AND_CONFIG.md's "no `focustransfer()`
  lever exists / hard-false" is refuted. Only the SETUP echo is still missing (listed above).
  Verified: `grep -n "focus_transfer" crates/vendor/receiver/src/{info,levers}.rs`.
- **docs/carplay/04_CAPABILITIES_AND_CONFIG.md Mechanism B** — wired and AirPlayTunnel Identify param 20
  carries `EngineType`, `SupportedChargingConnectors` and `PowerForConnectorType` from the pushed
  `iapConfig.vehicleInfo`; param 21 is emitted when the app pushes a `vehicleStatus:` block;
  `features.rs` has the opt-in `vehicle_status` row; device run open (C-4). Verified:
  `grep -n "engine_types\|SUPPORTED_CHARGING_CONNECTORS\|status_caps" crates/vendor/iap2-core/src/message.rs`.
- **docs/carplay/05_METADATA_AND_CONTROLS.md §5 item 5 shipped on both halves** — `viewAreas` IS echoed in the SETUP feature list, and
  `extendedFeatures` was hoisted out of the HEVC block. Verified:
  `grep -n "viewAreas" crates/vendor/receiver/src/session.rs`;
  `grep -n "extendedFeatures" crates/vendor/receiver/src/info.rs`.
- **docs/carplay/04_CAPABILITIES_AND_CONFIG.md's "a real fix would have the app retry HELLO until HELLO_ACK" shipped**, as did the
  "durable hardening" loss-tolerant decrypt counter (the box now stamps a per-frame `seq`).
  Verified: `grep -n "helloAcked\|HELLO_ACK" host/MacHost/carlink_macOS/OCBM/OCBMClient.swift`.
- **The wireless research's "Still open" items 1 and 3 are closed** — the Bonjour responder on `wlan0`
  ships in `carplayd` (was `rx-connect`; that crate no longer exists), and the link-key store reuses `carplay_peers.bin`. Verified:
  `grep -n "_airplay._tcp" box/carplayd/src/discovery.rs`;
  `grep -rn "carplay_peers" --include="*.rs" crates ccpa`.
- **docs/wireless/01_BT_AND_RADIO.md's radio re-gating is CLOSED** (`R-51-3`) — the guard sits on `wireless_up` itself, and the
  two call-site strategies that failed must not be retried.
- **docs/ops/00_BUILD_AND_DEPLOY.md's "`host/CarlinkAndroid` … not yet merged to `main`" is stale** — it is on `main`.
  Verified: `git ls-tree -d --name-only main host/`.

---

### False claims found while verifying

Three documents assert something the code or the project's own captures contradict. Recorded here,
not fixed: this index changes no other document.

- **docs/carplay/05_METADATA_AND_CONTROLS.md's banner says "the host-side pane defect is still open". It is not a defect.**
  `docs/ops/05_AUDITS.md` §1 (four days later) diagnosed the empty Telephony/Power/Device panes as a **stale
  binary**: the session log began before either Release build existed, and a string probe confirmed
  `batteryChargeLevel`, `wirelessCarPlayAvailable` and `battery.100.bolt` were absent from the
  binaries that existed at that moment. The real residue is the nine unread `communications`
  capability keys, listed above. Verified 2026-08-16:
  `grep -n "stale binary" ../ops/05_AUDITS.md` → §1's heading and its
  `LogStoreManifest.plist` build-timestamp evidence.

- **docs/carplay/03_SDK_GROUND_TRUTH.md §8.1 — and the `message.rs` comment repeating it verbatim — assert that "iOS can never
  send `0x5204`" without param 30 sub 8. Live observation contradicts it.**
  - `docs/ops/05_AUDITS.md` §9 records the 2026-07-29 session as delivering `0x5204 LaneGuidanceInformation` ×12
    alongside `0x5201` ×574, as the first live confirmation that a subscribe-less `Trigger::RidesOn` feature
    receives data. That capture is not in `docs/ops/captures/` (`rg -c '5204|LaneGuidance' docs/ops/captures` →
    only the 07-25 declaration line; the wired 07-24 log carries `0x5201`/`0x5202` RX but no `0x5204`), so the
    ×12/×574 counts are a recorded claim, not a checkable fact: UNVERIFIED (no archived evidence) (2026-10-19).
  - Live 2026-10-19: 0x5204 delivery without param 30 sub 8 was observed (9 and 16 messages in two bursts;
    Lanes card populated); no archived raw capture.
  - The tree supports that `lane_guidance` is declared and rides `route_guidance` (`features.rs:496-499`);
    `message.rs:771` carries a "CORRECTED" note and no longer asserts "can never send" as fact.
  - The param-30 limit subs 2-8 are app-pushed ([iAP2 & metadata](#iap2--metadata)); 0x5204 arrived without sub 8 (`R-49-10`).
  Verified 2026-08-16: `grep -n "0x5204" ../ops/05_AUDITS.md ../carplay/03_SDK_GROUND_TRUTH.md`;
  `grep -n "iOS can never send" crates/vendor/iap2-core/src/message.rs`.

- **docs/ops/05_AUDITS.md's Phase-2 banner over-closes.** It reads "⚠️ EVERYTHING IN THIS SECTION SHIPPED — do not
  treat any item below as outstanding work", but `R-50-2`'s evidence covers only the desk-side batch
  and the `Protocol/` deletion. At least six items in that same section have not shipped: I2 link
  dedupe, W9 BT MAC, `CT_INPUT_NACK`, `connect_seam` numeric-only, ocbmd `opt-level=2`, and the
  cross-language ChaCha20 KAT — listed above as of 2026-08-16; `connect_seam` and W9 have since closed
  and the KAT is half written (2026-10-28). Separately, docs/ops/05_AUDITS.md's Finding-B inline note
  ("only fix direction 3 is unlanded") is off by one: direction 3 landed, direction 2 did not.
  Verified 2026-08-16: the six `Verified open` commands in the sections above.

Two further items are open with a **wrong stated cause** (do not plan work from the stated cause):

- **Multi-touch cause (docs/host/00_MACOS_HOST_APP.md Tier 1 #5).** The box ships Apple's two-finger descriptor
  with a unit test against Apple's fill order; the macOS host handler `didMultiTouchTwo` sends per-finger
  `INPUT_TOUCH` when armed (device result: `docs/host/00_MACOS_HOST_APP.md` bench verbs). No in-code comment beside it blames the box.
  `grep -n "touchscreen_multi_descriptor\|multi_touch()" crates/vendor/receiver/src/info.rs`.
- **`crates/vendor/eld-codec/csrc/eld_shim.c`'s opening comment still narrates `AACENC_SBR_MODE` as
  "left at -1 (auto)"** eighteen lines above the call that pins it to 0. The comment describes the old
  bug; the code below contradicts it.

---

### Unverified

Listed with exactly what was tried. None of these can be settled by reading the tree.

- **`R4` — "pre-auth gate (Apple 470)"** (`docs/ops/05_AUDITS.md` §"Hardware session 1"). docs/ops/05_AUDITS.md names the item only
  by tag, the underlying fix proposal is in no document in the tree, and no code carries the marker.
  Tried: `grep -rn "470" --include="*.rs" crates ccpa` → nothing; `grep -rn "pre-auth\|preauth" docs/*.md`
  → only docs/ops/05_AUDITS.md's own line. The one in-code "audit R4" tag (`session.rs`, a `/tmp` size cap) is a
  different finding, so the Phase-2 R-numbering does not map onto the in-code audit tags.
- **`R2` — SESSION-lock chip-op restructure** (`docs/ops/05_AUDITS.md` §"Hardware session 2"). The MFi lock
  discipline in `mfi_local.rs` looks sound (bounded non-blocking acquire, held across the whole
  stateful sign sequence), but nothing establishes whether that IS the restructure or the state it
  wanted changed. Tried: `grep -n "flock\|MfiLock::acquire" crates/vendor/wireless/src/mfi_local.rs`;
  the in-code "audit R2" tag is in `events.rs` and is a different finding.
- **`U9` / `U13b` input changes** (`docs/ops/05_AUDITS.md` §"Hardware session 3"). Named only by tag, with no
  description anywhere in the tree. Tried: `grep -rn "U9\|U13" host/MacHost/ ../ops/05_AUDITS.md`
  → one hit, docs/ops/05_AUDITS.md's own line. Contrast V1/V4 and C1/C4, which ARE tagged in-source.
- **Hardware-observation gaps that no grep can settle.** The ACL-drop outcome (plan_A test 3), the
  remaining app/phone checklist steps (plan_A §5 tests 2–8 and 10), the app-pushed metadata tier
  (landed in `f3fa61d` 2026-08-10, which adds `iap2-core/src/config.rs` with the `metadata.tier` push and
  `features.rs` arming, confirmed 2026-10-19; hardware validation UNVERIFIED (no archived evidence)), and `docs/carplay/06_AV_PIPELINE.md`'s ○-marked audio formats
  (advertisable, decode not device-confirmed). Tried: reading the documents only; settling any of them
  needs the box and a phone.
- **`docs/carplay/02_SESSION_LIFECYCLE.md` §7 items 2–4 — three open protocol questions.** Whether `disableBluetooth` arrives before
  or after session-start on a real device; the literal bytes CINEMO puts in its first tunnelled
  message; and whether iOS honours a subscribe for an id the *tunnel* Identify declared but the *BT*
  Identify did not. Each needs a device capture or vendor observation, not a code read. Tried:
  `grep -rn "disableBluetooth" --include="*.rs" crates ccpa` → the handler exists, but nothing records
  its observed arrival order.

---

## Roadmap

<!-- absorbed: ../ops/04_OPEN_ITEMS.md -->

### Proven (on hardware)

*(Scope, 2026-10-28: unless a line says otherwise, these are CPC200-CCPA results — NXP i.MX6UL, ARMv7.
The C2Air (Allwinner V821, riscv32) and the Pi / AAOS port are tracked in `boards/c2air-v821b/` and `docs/boards/`. OCBM has
run on the C2Air's new mainline baseline (2026-11-28/29, from an INCOMPLETE bench bundle that must not be
distributed); the C2Air install and run paths now refuse until a complete riscv32 OCBM
set exists (`boards/c2air-v821b/README.md`).)*

- **OCBM transport** — `/dev/usb_accessory` bulk (VID `0x1314` PID `0x2d00`, IF0, EP IN `0x81` / OUT
  `0x01`, 512 MPS, USB 2.0 HS) *(enumerate; do not hard-code either pair: an earlier build enumerated
  `0x83`/`0x02`. Authority: docs/carplay/00_ARCHITECTURE.md §"Endpoint-address correction" and §GM-AAOS
  below. Live confirmation, every OCBM session in 2026-08: `IF0 bulk IN=0x81 OUT=0x01`.)*, **339 Mbps
  down / 90 Mbps up** *(authority: docs/carplay/00_ARCHITECTURE.md's measured table, which attributes the
  asymmetry to an i.MX6UL `acc_read` limit; the earlier "~335 / 222 up" is wrong. The 220 Mbps figure
  elsewhere is a round-trip echo push, not a raw OUT rate)*, non-blocking priority scheduler. Channels
  live: CTRL `0x00` (incl. session-control SUBSCRIBE/heartbeat/presence), MFI `0x01` (chip service),
  CONSOLE `0x02` (root PTY), IP `0x10` (TCP/UDP mux), **FILE** `0x11` (verified file transfer —
  `ocbm-host push`, md5-matched; not an OCBM install/update path), **ETH** `0x12` (raw-frame bridge — diagnostic),
  **VIDEO/MEDIA_AUDIO** `0x20`/`0x21` (encrypted A/V forward), **ALT_AUDIO** `0x22` (voice sink,
  seam `:9003`), **METADATA** `0x23` (seam `:9004`), **ALT_VIDEO** `0x24` (cluster screen, seam
  `:9005`), **INPUT** `0x30` (HID uplink), **MIC** `0x31` (mic uplink), **MGMT** `0x40` (box
  management / the app's adapter/management tab), **RTSP** `0x41` (app-driven SETUP relay, seam `:9106`), ECHO
  `0xFF`, DISCARD `0x0FFF`. `CT_SETTIME` clock-sync verified. Authoritative constants:
  `crates/ocbm-proto/src/lib.rs`.
- **Root + deploy** — open telnet/SSH over USB-NCM (no password set as shipped; no keys or certificates), UART console (persistent 115200), live
  overlay iteration (on a CCPA: NXP i.MX, ARMv7; there is no FEL and no U-Boot console, and no
  recovery except a kernel-initramfs recovery boot or an SPI programmer, so a brick without one is
  permanent — see `01_RECOVERY.md`; no SPI-programmer restore has been run, so that route is not proven
  (2026-11-28)); plus OCBM `push` for single files once `ocbmd` is running (a manual
  development transfer, only with the owner's direct authorization, not an install or update path: a unit
  with hand-copied parts is INCOMPLETE and must not be distributed). **Persistent FHS install**
  (daemons in `/usr/sbin`, tools in `/usr/bin`, scripts in `/script`) + turnkey boot: a cold boot comes
  up with a live OCBM link, zero bootstrapping (reboot-proven). **The installer:** on stock firmware the current path is
  `tools/ncm_base_install.sh` then `tools/ocbm_install.sh` (reversible trial before finalize); on the baseline image it
  is `tools/ocbm_overlay.sh`. Both always
  install the whole OCBM set (`baseline/common/shared/ocbm-set`, `btd` and the `radio_detect.sh`/`radio_hal.sh`/
  `radio_ap_up.sh` seam included); neither has options that install less. `tools/install_fhs.sh` was a subset
  installer (`ocbmd`/`iap2d`/`carplayd`, `iap_role_switch` and boot/supervisor scripts — once also `rx-connect`,
  merged into `carplayd` 2026-09-08 — with no wireless stack and no radio seam) and is removed. A box it built
  is an incomplete install (predating Rule #1) and not a supported configuration. See [`../ops/01_RECOVERY.md`](../ops/01_RECOVERY.md).
- **MFi** — a genuine Apple MFi coprocessor drives authentication; the project is MFi-version agnostic.
  On a CCPA it is the 2.0C part at `/dev/i2c-1 @0x11` (DeviceVersion 0x03, 945 B certificate, 128 B
  signature), driven from userspace by five users (`iap2d`, `btd`, the receiver's AirPlay-tunnel handshake,
  `carplayd`'s `LocalMfiSigner`, and `ocbmd`'s `CH_MFI` relay), all serialised on `/tmp/carplay_mfi.lock`.
  With `CARPLAY_MFI_ADDR` set, three of them instead reach a CCPA acting as an MFi oracle over USB-NCM
  (`box/mfid`); a Raspberry Pi 4 AAOS host and a Linux workstation reached full CarPlay A/V that way. The
  C2Air's chip reads DeviceVersion 0x07 (608 B certificate, 64 B ECDSA signature).
- **Phone-side iAP2 handshake — reaches Identified** against a real iPhone (SYN-ACK → cert/0xAA01 →
  sign/0xAA03 → 0xAA05 → 0x1D01 → 0x1D02), and holds the link. Unblocked by the `link.rs::parse`
  coalesced-read fix.
- **Adapter pairing + key derivation** — `box/carplayd` on `ncm0` completes pair-setup/pair-verify +
  MFi-SAP (local chip) and derives the ChaCha20 session key against a real iPhone. **Disk-backed
  PeerStore** (`/etc/carplay_peers.bin`) persists pairing — a known device reconnects pair-verify-only.
- **Forward-encrypted A/V** — the box forwards the **encrypted** video + audio + hands the per-stream
  key over OCBM (`CH_VIDEO`/`CH_MEDIA_AUDIO`); a Rust debug receiver (`ocbm-host avdec`) decrypted
  host-side: hundreds of video frames + thousands of audio packets, **0 decrypt failures**.
- **Session lifecycle** — host-app-driven (SUBSCRIBE → IDLE→projection → ARM; STOP/crash → TEARDOWN →
  holding pattern), hardware-validated across a reboot. Full spec: [`../carplay/02_SESSION_LIFECYCLE.md`](../carplay/02_SESSION_LIFECYCLE.md).
- **Foundation-hardening pass (2026-07-10)** — a 12-agent code analysis checked the crypto/protocol
  implementation against Apple's `CarPlaySDK` reference behavior and the published specification:
  byte-for-byte correct. Its robustness findings were addressed in follow-up work.
- **CH_ETH bridge** proved the iPhone's live link-local (mDNS/NDP) traverses OCBM to the Mac — kept as
  a diagnostic (not the A/V path in the committed model).
- **Receiver** — `ncm_carplayd/receiver_core` reached a sustained genuine CarPlay session (iOS 27),
  HEVC confirmed; reused (its pairing/session path now runs on the box).

### Building blocks (committed order)

1. ~~OCBM v1 framed multiplexer + channels~~ **DONE.**
2. ~~Phone-side iAP2 handshake to Identified~~ **DONE.**
3. ~~**Adapter pairing path.**~~ **DONE.** `box/carplayd` reuses receiver_core's `ControlServer`
   (pair-setup/verify + `/info`) + `pairing`/`rtsp`/`mfi`, backed by a `LocalMfiSigner` on the local i2c
   chip. Full pair-setup → pair-verify → MFi-SAP → ChaCha20 session key ran end-to-end against a real
   iPhone; mDNS `_airplay._tcp` on `ncm0` via `rx-connect` (since 2026-09-08 a thread inside `carplayd`). **Disk-backed PeerStore**
   (`/etc/carplay_peers.bin`) persists pairing — known device reconnects pair-verify-only.
4. ~~**Session key + encrypted A/V over OCBM.**~~ **DONE.** The box forwards the encrypted media
   untouched + hands the per-stream key over `CH_VIDEO`/`CH_MEDIA_AUDIO`; a Rust debug receiver
   (`ocbm-host avdec`) decrypted host-side (video + audio, 0 failures).
9. ~~**Session lifecycle & host-presence management.**~~ **DONE.** (Note: this item and "Metadata"
   below are both numbered `9.` in the original list; the duplicate is left as written. "Item 9" in the
   banner above means **Metadata**.) Host-app-driven: SUBSCRIBE (CH_CTRL)
   → IDLE→projection (`projection_up.sh`) → ARM (`session_supervisor.sh` starts carplayd);
   STOP/crash → TEARDOWN → holding pattern (iap2d stays up). Live-UI = backpressure, not drop (per-stream queues,
   gated seam reads; see docs/carplay/02_SESSION_LIFECYCLE.md); ocbmd tracks presence via `/tmp/host_present`. Hardware-validated across a reboot.
   Full spec: [`../carplay/02_SESSION_LIFECYCLE.md`](../carplay/02_SESSION_LIFECYCLE.md).

**Roadmap items 1–10 below are all complete** (5/9/10 hardware-validated; item 8 wired 2026-08-08 and
wireless 2026-08-10). Kept as the record of how each was validated; open work is §4 of this file, not
this list.

5. **Host app (THE critical path).** ✅ DONE 2026-08-01 (built + hardware-validated). Rebuild from `carlink_macOS` / `ncm_carplayd/macos` carplay-app:
   claim `1314:2d00`, SUBSCRIBE over CH_CTRL, decrypt with the handed-over key, **decode HEVC + render
   pixels** (VideoToolbox), play audio, and **send touch input back** (the input uplink — CH_INPUT,
   ✅ wired: `CarPlayView` touch → `OCBMClient.sendTouch` → CH_INPUT; box-side touch/media HID arrival
   confirmed 2026-07-12). This replaces the
   debug receiver and closes the loop to a usable head unit.
6. **Nav voice / mic.** ✅ **DONE (marked 2026-08-10).** Nav voice has
   its channel: `forward.rs` tags every AU on `:9003` (`[rate:u32 BE][ch:u16 BE][atype:u8][len:u32 BE][AU]`) and
   `crates/vendor/receiver/src/session.rs` routes **by `audioType`, not stream type** — media → media
   sink (:9002), everything else (telephony/speechRecognition/alert/default) → the voice sink (:9003)
   (search `Route by audioType`; ~`:871`/`:880` as of 2026-08-16). The mic
   uplink exists too: host `MicCapture.swift` → OCBM → carplayd's `MIC_INGEST_ADDR 127.0.0.1:9112`.
   **Owner-confirmed on hardware 2026-08-10: nav prompts audible, Siri invocable and spoken to, phone
   calls working BOTH ways.**
   **Enhanced Siri remains open.** The C2Air experiment was rolled back
   after the phone did not open AuxIn (107). The active standard Siri path
   uses MainAudio. Production Enhanced Siri still needs continuous mic
   processing, ECNR, audio history, and wake-word and voice-activity
   detection.
7. **YAML config consumption.** ✅ **DONE — marked 2026-08-10** (shipped earlier; the marker was missing).
   App-side truth (`VehicleConfig.swift` + `SettingsWindow`), pushed subset consumed by
   `vehicle_config.rs` and applied per control connection by `carplayd::load_device_config` — runtime
   feature flip, no recompile; `base_device_config()` is the app-less fallback template.
8. **Move SETUP app-side.** ✅ DONE 2026-08-08 (wired, hardware-validated; the
   `accessoryConfig.appDrivenSetup` toggle default was flipped **ON** 2026-08-09) — commits `84d2b80` (P0 RTT harness + P1 box CH_RTSP relay
   + transparency proof), `692cc80` (P2 Rust-harness authoring + live oracle), `89c457b` (P3 Swift
   port). (The hashes `c5af75f`, `b09aee7`, `3d56e28` printed here before 2026-08-16 exist in no ref.)
   The host app
   drives the post-pairing SETUP/RECORD negotiation over the OCBM `CH_RTSP` relay; the box's local
   response is the always-available fallback. Latency gate PASSED (docs/carplay/02_SESSION_LIFECYCLE.md: p99 2.36 ms under A/V load,
   ~21× inside the 50 ms bar). Go/no-go recorded in **docs/carplay/02_SESSION_LIFECYCLE.md**. Box-driven SETUP (`receiver::session`)
   is now the selectable fallback — app-driven SETUP is the default on BOTH transports (wired flipped
   ON 2026-08-09, wireless 2026-08-10 by owner directive; the docs/carplay/04_CAPABILITIES_AND_CONFIG.md
   earned-fallback pattern). The selection gate is `appsetup() && seam_up()` — the `!wireless` term is gone. The
   wireless flip required a phase-1 feature-token union (the host preserves the box-only
   `iAPChannel`/`sessionManagement`); stripping `iAPChannel` would have killed the iAP2 tunnel
   (docs/carplay/04_CAPABILITIES_AND_CONFIG.md). **Remaining follow-up:** migrate those two tokens to per-transport app config
   (workstream C/D debt, recorded in docs/carplay/04_CAPABILITIES_AND_CONFIG.md).
   Current pick-up: the "Open items" section of this file. This
   realizes the future-proofing target of README §7 (SDK-evolving SETUP logic app-side).
9. **Metadata** (NowPlaying / Nav) — ✅ DONE (surfaced via `features.rs`-generated params 6/7 + subscribes; see docs/carplay/05_METADATA_AND_CONTROLS.md).
10. **Wireless CarPlay** (BT-RFCOMM iAP2 + WiFi SoftAP + credential handover). ✅ DONE for transport,
    pairing and A/V (see docs/carplay/05_METADATA_AND_CONTROLS.md).
    - **Metadata-plane regression 2026-07-31 → 2026-08-10, RESOLVED:** a scid guard rejected the type-130
      DataStream SETUP (tunnel stuck at `Init`, zero NowPlaying). Fix: commit `9a5e38e` (2026-08-10, "stop
      refusing iOS's type-130 DataStream SETUP"), now `crates/vendor/receiver/src/session.rs:928`
      `if scid == 0 && matches!(ty, 100..=102 | 110 | 111)` (`git cat-file -t` → commit). The guard's
      introducing commit `5ce9d1c` resolves in no ref; it was squashed into `f88989d`.
    - **Validation gate** (a soak showing `0x5001` records arriving): recorded as met 2026-08-11 (Identify
      accepted, `decryptFail=0`, NowPlaying and route/lane guidance arriving; README §Status, 2026-08-11).
      UNVERIFIED (no archived evidence) (2026-10-19): the former top-level `README.md` Status
      (`git show a6d176c:README.md`) carries no 2026-08-11 date or `decryptFail` figure (only the undated
      "metadata (NowPlaying, route and lane guidance, call state)" line), and no capture after 2026-08-10 is
      archived.
    - Regression evidence retained: `docs/ops/captures/2026-08-10_REGRESSION_datastream130_scid_rejected.txt`.

### Open design items

- **OCBM media framing (how encrypted stream payloads + the key handoff are carried) — RESOLVED.**
  Per-stream channels each carry a key handoff then raw encrypted frames; validated 0-failure host-side
  decrypt. (The video lanes additionally carry `SEAM_MAGIC` + a `u64 LE seq`, and the key is re-handed on
  every seam reconnect — see docs/ocbm/00_PROTOCOL.md §"Media transport" for the byte-exact framing.)
  **RTSP framing the box relays vs the app parses (the SETUP box↔app boundary) — RESOLVED 2026-08-16 for
  the framing half**; it shipped with step 8: `CH_RTSP 0x0041` carrying the v1 `RS_OPEN`/`RS_REQ`/`RS_RESP`/
  `RS_CLOSE`/`RS_ERR` sub-frames (`crates/ocbm-proto/src/lib.rs`, constants authoritative in
  `receiver::relay`; wire spec in docs/ocbm/00_PROTOCOL.md §"RTSP channel (`0x0041`)"). **Still open: media-port
  coordination only** — the box pre-binds and its local response doubles as the oracle, so the app
  cannot yet choose the media ports (docs/ocbm/00_PROTOCOL.md §"RTSP channel" / §"Media transport").
- **`receiver_core` footprint on the 6 MB rootfs (crypto crates; run-from-tmp; size-opt/UPX) — RESOLVED.**
  Measured
  2026-07-10 and re-measured 2026-08-16: the pairing/session path cross-compiles clean, and the whole
  shipped set is ≈**3.8 MiB unpacked** at that date (`carplayd` ~1.71 MiB, `rx-connect` ~574 KiB — since merged into `carplayd` — `iap2d` ~551 KiB,
  `btd` ~537 KiB, `ocbmd` ~443 KiB; the set today, `baseline/common/shared/ocbm-set`, also carries `aa-bridge`,
  `airplayd` and the scripts, which this measurement did not include), roughly half that UPX-3.96-packed, inside the ~6 MB
  free; run-from-`/tmp` was never needed. Numbers and method:
  [`../ops/00_BUILD_AND_DEPLOY.md`](../ops/00_BUILD_AND_DEPLOY.md).
- **SETUP relay latency (app-side SETUP relays the control connection box↔app over USB; must not
  destabilize the timing-sensitive pair/SETUP/RECORD phase) — RESOLVED 2026-08-08
  (docs/carplay/02_SESSION_LIFECYCLE.md): PASS** — p99 2.36 ms under real A/V load (upper-bound path), ~21× inside the 50 ms gate,
  zero timeouts/cap-clears. Go/no-go in docs/carplay/02_SESSION_LIFECYCLE.md.

### Host-app / integration (not adapter firmware)

- **Box presence reads a wired Android as ABSENT.** `phone_on_bus` (`tools/session_supervisor.sh`)
  matches only the iPhone USB id and the `android0` gadget, so a wired Android phone (a USB device
  toward the box) makes the box emit `SEV_PHONE_ABSENT` ~1.3 s into a wired AA session. The app now
  ignores that while AA owns the view (fixed 2026-09-04), but the box should not emit it at all —
  `phone_on_bus` should return present when a wired Android or an AA owner holds the session. Until
  then any other consumer of box presence is wrong during wired AA.
- **Planned (not defects) — see [`08_FUTURE_TASKS.md`](08_FUTURE_TASKS.md):** projection-aware,
  vehicle-centric Settings redesign (T1, raised 2026-09-04 — today the Configuration tab is a
  CarPlay-shaped list and every Android Auto setting is an `AA_*` environment lever); Android Auto
  metadata services (T2); wideband HFP (T3).
- **GM AAOS USB permission prompt — current route: an adb-written persistent grant** (bench-verified
  2026-10-07; `docs/host/01_ANDROID_AND_AAOS.md`). The package squat described below is superseded
  (2026-10-08): it never removed the prompt (owner, 2026-09-10), and gm_ccpa used `zeno.gmccpa`
  from 2026-09-08 to 2026-10-15. Since 2026-10-15 (owner request) its x86_64 head-unit build installs as
  `android.car.usb.handler` again (classes stay `zeno.gmccpa.*`; the fixed-handler component is an activity-alias onto
  `UsbAttachActivity`; the persistent adb grant is still the permission route); only the arm64 emulator bench build
  installs as `zeno.gmccpa`. The rest of this item is the 2026-08-17 record, kept as history; its "Landed in the
  gm_ccpa receiver" sentence is no longer true. Original: **"SOLVED and DEVICE-TESTED (2026-08-17)."** The reappearing permission
  dialog on GM AAOS (`gminfo37`) is a head-unit bug — `framework-res`'s
  `config_UsbDeviceConnectionHandling_component` points at the stripped `android.car.usb.handler`, so
  the third-party implicit-grant path dead-ends (native CarPlay/AA/storage are unaffected; they route
  around it via system privilege). Fix, proven on a 2024 Silverado: ship the host app **UNDER package
  `android.car.usb.handler`, installed in user 10** → the framework grants USB permission to its UID
  **silently on every attach, no dialog, no root.** A controlled on-vehicle A/B (handler present → no
  dialog; handler removed → dialog returns) confirmed the squat is the sole cause. The grant is
  **per-UID**, so the claiming app must itself BE that package (a separate app still prompts; `MANAGE_USB`
  to re-grant needs priv-app / `/system` write the locked GM lacks — `adb pm grant` refuted). Landed in
  the `gm_ccpa` wireless receiver (`zeno.gmccpa` re-packaged to `android.car.usb.handler`, NoDisplay
  `UsbHostManagementActivity` trampoline). A standalone proof module also exists in
  `host/CarlinkAndroid/usbhandler`. Full analysis, evidence, refuted alternatives and the endpoint
  correction (`0x81/0x01`, not `0x83/0x02`):
  [`../host/01_ANDROID_AND_AAOS.md`](../host/01_ANDROID_AND_AAOS.md).
  Adapter side needs no change (the `0x1314:0x2d00` identity is already correct — docs/carplay/00_ARCHITECTURE.md).

### Android host app (`host/CarlinkAndroid`) — 2026-09-18 session

No box or protocol change in this session; Android client capability only. `:app:assembleDebug :app:testDebugUnitTest :app:detekt :app:ktlintCheck` PASS and
`python3 tools/proto_check.py` OK gate this batch; see `docs/ops/06_CORRECTIONS_LEDGER.md` for the
per-claim corrections this session produced and retracted.

CLOSED or materially advanced (test-green; **NOT hardware-verified** unless stated):
- **`SEAM_PKT_PLAIN` (0x03) and mSBC decode landed for the Android Auto telephony lane.**
  `Msbc.kt` / `MsbcFramer.kt` (ported from macOS `MSBCCodec.swift`/`MSBCFramer.swift`) decode the
  marker, and mSBC uplink encode honours the `CT_UPLINK` codec byte. Scope (see ledger):
  `mic_seam_serve` in `crates/vendor/wireless/src/sco_audio.rs` gates `:9112`/`:9003`→`CH_ALT_AUDIO` to
  `ProjectionOwner::WirelessAa`/`WiredAa` only. This lane never carries CarPlay call audio; the work is
  Android-Auto-only client capability. Test-green only; no on-vehicle HFP/mSBC call has exercised it.
- `CT_PROJ_MODE` and `CT_BOX_HEALTH` no longer fall into the client's unknown-type log branch —
  both are parsed and surfaced now.
- `CMD_VIEW_AREA = 0x11` is now defined in the Kotlin client, closing one of two `proto_check`
  Kotlin gaps (verified: `python3 tools/proto_check.py` — CarlinkAndroid's only remaining gap is a
  local `F_BOTH = 0x03`, absent from `ocbm-proto`, shared with `gm_ccpa`; superseded: `proto_check` now reports 12
  non-core CarlinkAndroid gaps, `F_BOTH` plus the host-ELD, `AIRPLAY_*` and `CAP_MFI_TEST_SIGNER` constants, see
  docs/ocbm/00_PROTOCOL.md "Client currency"). **The mid-session
  `CMD_VIEW_AREA` PUSH is still NOT wired**; only the constant exists.
- Cutout/safe-area geometry now reaches the wire, computed relative to the display CONTENT area
  rather than the app window (`app/.../ocbm/VehicleConfigYaml.kt`) — see the content-area correction
  in the ledger for why the window measurement was wrong.
- The voice lane no longer hardcodes AAC-ELD: it branches on the declared codec and refuses an
  undecodable stream before any sink or audio focus exists.
- The UI is resolution/orientation-agnostic via `WindowSizeClass` breakpoints, in place of the prior
  single-2400x960-landscape-panel assumption — verified on 9 panel shapes and one real 800x1280/120
  portrait AVD. **The `PanelRule`/`ViewAreaRule` portrait acceptance is a defect this exposed, not a
  feature** — see ledger.

STILL OPEN (re-checked, not newly found this session — carried forward): the host-side `mgmtLock`
gap; `CH_MGMT` typed surface (`MgmtInfo`) and `CH_FILE` `FILE_PULL` for config readback; `META_CMD`
only partly consumed; the FGS microphone-type issue. Wireless pairing (the Android client received
`CT_PAIRING_CODE` but never answered with `CT_PAIR_CONFIRM`) is **CLOSED app-side 2026-09-25:**
`OcbmClient.sendPairConfirm` + a Pair / Cancel prompt on the main screen (bytes pinned by
`OcbmClientTest`; not yet exercised against a real wireless pairing).

NEW open items:
- **`:app` cannot use `CarProjectionManager`/`ProjectionStatus`, `CAR_NAVIGATION_MANAGER` cluster
  turn-by-turn, or `ClusterHomeManager`** — all `signature|privileged`, verified on a running AAOS 15
  image, and the app is required to stay third-party. `CH_ALT_VIDEO` on a cluster display is
  therefore out of reach for this client, not a missing feature to schedule.
- **`dpi`/`diagonalInches` are detected by the Android client but never emitted.**
  `crates/vendor/receiver/src/vehicle_config.rs` has no slot for either, `/info` hardcodes
  `widthPhysical: 0` (comments in `host/CarlinkAndroid/app/src/main/kotlin/com/carlink/ocbm/VehicleConfigYaml.kt` and
  `host/CarlinkAndroid/projection/src/main/kotlin/com/carlink/projection/VehicleConfigGenerator.kt`), and the macOS
  host's own field help says `diagonalInches` is not sent to either phone
  (`host/MacHost/carlink_macOS/App/SettingsWindow.swift`, panel physical description). Open question, not a defect.
- `DisplayMode` `STATUS_BAR_HIDDEN` / `NAV_BAR_HIDDEN` are wired but not exercised on hardware —
  only `SYSTEM_UI_VISIBLE` and `FULLSCREEN_IMMERSIVE` were.
- No available panel has a cutout, waterfall edge or rounded corner, so those safe-area arms are
  JVM-test-proven only, never device-proven.
- **`host/CarlinkAndroid` ships launcher icon assets byte-identical to `carlink_native`'s** —
  confirmed by md5 (`ic_launcher_foreground.png`, `ic_launcher_background.png` match across
  `host/CarlinkAndroid/app/src/main/res/mipmap-xxxhdpi/` and the sibling repo's same path) despite
  distinct `applicationId`s (`zeno.carlink.ocbm` vs. the `carlink_native` flavor id) — the two
  installable builds are visually indistinguishable in the launcher and on the CarPlay home screen.

### Contingencies (future — if/when measurements demand it)

- **Adapter-driven SETUP — ALREADY THE SHIPPED FALLBACK, not a future contingency.** App-driven SETUP is
  step **8**; step 6 is nav voice/mic.
  - When `appsetup() && seam_up()` is false the box drives SETUP locally from the app-pushed config
    (the `else` arm of the `levers::appsetup() && receiver::relay::seam_up()` gate in
    `box/carplayd/src/main.rs`; grep the condition, not a line number, as that file moves often).
  - Pushing `appDrivenSetup: false` forces it. `CARPLAY_APP_SETUP=0` is no-config-only since D2 and no
    longer beats a pushed config.
  - The fallback stays bounded to rendering the app-pushed config; adapter-owned SETUP capability does not
    grow (docs/carplay/04_CAPABILITIES_AND_CONFIG.md directive 4). It keeps the negotiation next to the
    iPhone (no relay latency) at the cost of some future-proofing (the adapter carries SETUP logic that
    evolves with SDK versions).
  - Original contingency: if app-driven SETUP (step 8) added too much latency and risked session
    stability, have the **adapter drive the SETUP negotiation locally from the on-box YAML** (the config
    pushed down); only if the SETUP-relay-latency measurement above showed a real problem. See `README.md` §7.
- **Decode-on-adapter fallback** (deep contingency): the box could decode/re-emit typed A/V (the
  original CCPA model) — retained only as a last resort; the i.MX6UL has no VPU, so video is forwarded
  either way and this buys little.

## HANDOFF 2026-09-05 → 09-07 — CarPlay view-area resize: the rules, the matrix, and what is left

**STATE: the resize matrix is COMPLETE (9 ACCEPTED / 1 LOCKOUT, both orientations, floor to 4K) and
the whole loop is unattended** — the app arms the rect through its own model fields, commands the
transition over the control socket, and judges the result from the decoded frame. Three things are
open and none of them block using resize: the LOCKOUT detector is wrong (Known-open 7), the
per-panel floor is unbisected (8), and the animation duration is not yet a variable (6).

Device-proven on a **CPC200-CCPA, iPhone18,4 / iOS 27.0 (24A5430a)**. The 09-05 work was **wireless**
CarPlay; everything dated 09-07 is **WIRED** (the phone is plugged into the box, so there is no
phone-side log in that arm at all). Where a claim is arm-specific it says so; the rule set below
holds in both.

### The rule set (settled)

1. **ALL FOUR values must be EVEN** — `x`, `y`, `width`, `height`. An odd value is a **TEARDOWN**:
   `kFigEndpointError_InvalidParameter -16720` originating in **`carEndpoint_copyScreenInfo:7001`**,
   propagating `setupScreenStreams:8536` -> `setupStreams:8957` -> `activateInternal:9987` ->
   `Activate_block_invoke_2:10117`. Isolated to one pixel: `356x400@240,760` renders,
   `357x400@240,760` tears down; `601x400@240,760` (odd w, far above any floor) tears down;
   `600x400@240,761` (odd origin Y only) tears down. Cause (almost certainly): HEVC 4:2:0 chroma
   subsampling. **This explains every earlier `-16720` in the project:** the old
   `1416x842@492,59` and `1600x842@800,59` failures both carry an odd origin Y and nothing else wrong. Prior explanations (size floor, "must touch a vertical edge",
   `focusTransfer`, `cornerMasks`) are all REFUTED; see docs/carplay/06_AV_PIPELINE.md.
   **SCOPE, narrowed 2026-09-07 (wired, 4K panel): parity binds what the accessory DECLARES, not what iOS puts
   back on the wire.** iOS's own transition animation streams odd rects freely — 275 of 292 geometry
   records in one round trip carried an odd origin or extent (`3826x2152@7,4`, `3834x2158@3,1`) with
   no teardown — and a SETTLED rect can be odd too (see "What the wired arm added" below). Do not
   "fix" a harness or a validator to reject those; the gate is on the declaration.
2. **Containment** — `x+w <= panelW && y+h <= panelH`. Violation is a TEARDOWN.
3. **PRODUCT FLOOR (owner, non-negotiable): 800x480 landscape / 480x800 portrait**, CarPlay AND
   Android Auto, orientation chosen by the area's own aspect. This OVERRIDES what iOS tolerates.
4. **No origin constraint** beyond parity + containment. No evenness-of-position rule beyond (1), no
   edge-contact requirement (a floating portrait area touching no edge renders). **Re-proven
   2026-09-07 on a 3840x2160 panel over WIRED CarPlay (previously only assumed there)**: `1280x720@200,180` (off-centre upper-left), `800x480@3040,1680` (flush into the
   bottom-right corner, `x+w`/`y+h` exactly equal to the panel) and `2560x1440@640,360` each
   transitioned and settled at exactly the armed rect, no refusals, no teardowns. Diagonal offsets
   are not a special case. Rule: even, contained, at or above the floor, anywhere.
5. `cornerMasks` and `viewAreaSupportsFocusTransfer` are both **orthogonal** to acceptance.

**iOS's own tolerance, for protocol understanding only — NOT the shipping rule.** Measured floors on
a 1080x1920 panel: width **350**, height **304** (`350x400` renders, `348x400` locks out;
`600x304` renders, `600x302` locks out). The extracted `385 * 0.65 * scale` / `240 * 0.65 * scale`
formula is REFUTED as the gate — it mispredicted `480x400`, `400x400` and `384x400`, all of which
render. Do not resurrect it.

**Two failure classes, never conflate:** an odd/oversized/non-positive value is a **TEARDOWN**
(session dies). Below the floor is a **LOCKOUT** — `[DBLockOut] lockOutMode updating to
viewAreaTooSmall`, string `LOCKOUT_VIEW_AREA_TOO_SMALL_MESSAGE` -> "CarPlay does not support this
display resolution." Black area, session SURVIVES.

### What the WIRED arm added (2026-09-07)

Same box, same iPhone, but the phone is plugged into the BOX — so there is no phone-side log at all
(docs/ops/02_TESTING.md). Every verdict below came from the app's control socket, the app log and the
pixels. The matrix runs unattended end to end:

- **The resize button is the pill at the TOP of the CarPlay Dock rail** — two arrows pointing inward,
  above the clock, not among the app icons. Pressing it from the socket works:
  `tap 133 179` (the app's 0..10000 space, area 0 on a 1200x675 window) -> the phone sends
  `requestViewArea index=1` -> the box answers `updateViewArea index=1` -> the picture animates into
  the sub-rect. **The button moves WITH the area**, so the return press is at different coordinates
  (`tap 4109 4039` for `800x480@1520,840` in a 3840x2160 panel). A harness cannot use one constant.
- **A settled rect is not always the declared rect, and it can be ODD.** `1920x1080@1900,1060` settled
  at `1921x1081@1899,1059` and STAYED there — polled every 2 s for 24 s, geometry-record counter
  frozen at 154, so the animation had finished. The far edges landed exactly (`1899+1921 = 1900+1920
  = 3820`); iOS converged one pixel out toward the origin. Three other rects the same session landed
  byte-exact, so this is a per-rect rounding artifact of the transition's final interpolation step,
  not a correctable offset. **Compare settled rects with a ±2 px tolerance** (`rect_close` in
  `tools/va_wired_sweep.sh`); exact string equality scores a good case NO-MOVE.
- **iOS self-transitions at session start.** Unprompted, it shrank into area 1, held ~2.4 s, and grew
  back to area 0 (answered `updateViewArea -> index=0`). A harness that samples one geometry record
  instead of the settled rect reads this as a pass.
- **THE LOCKOUT FLOOR SCALES WITH THE PANEL — the product floor is not panel-independent.**
  `480x800` inside a **2160x3840** panel LOCKS OUT: iOS renders
  `LOCKOUT_VIEW_AREA_TOO_SMALL_MESSAGE` ("CarPlay does not support this display resolution") and the
  session survives, exactly as the two-failure-classes rule predicts. But the wireless measurements
  above found areas as small as `350x400` RENDERING on a **1080x1920** panel — the same panel at half
  the linear size. The same rect can render on one panel and lock out on a bigger one, and
  `480x800`, the declared portrait product floor, is NOT safe on a 4K portrait panel. On
  2160x3840 the floor lies between `480x800` (lockout) and `720x1280` (renders, mean luma 76.6);
  it has not been bisected. This does NOT resurrect the refuted `385 * 0.65 * scale` formula — that
  mispredicted specific rects and stays refuted — but a floor quoted without its
  panel is meaningless. Bisect before treating 800x480/480x800 as universally shippable.
- **A LOCKOUT is not a black area — do not detect it by luminance.** The banner card is sized to
  FILL the view area, so the armed rect reads mean luma 40.0 / darkFrac 0.01 (content!), while the
  panel *around* it is 95% dark. `tools/va_wired_sweep.sh`'s first thresholds (`BLACK_MEAN=12`,
  `BLACK_DARK=0.85`) therefore scored a lockout as ACCEPTED; an eye check caught
  it. The usable discriminator is CHROMA, not brightness: a real CarPlay UI is full of coloured app
  icons, the lockout card is flat achromatic grey with white text.
- **`animationDurationMillis` is honoured literally.** Against the hardcoded 3000 the box sends, measured
  **2.978 s** (shrink) and **2.988 s** (grow) at ~48 geometry records/s. It is a real duration, not a
  hint. Its LIMITS are unmeasured — see "Known-open" below. (superseded: the box sends the pushed
  `view_area_anim_ms`, default 3000, clamped 1000–10000; the limits were measured in item 6 below, CLOSED
  2026-09-09: no iOS floor or cap, 10 ms to 10000 ms honoured literally.)

### Tooling left behind

- `tools/va_limit_probe.sh SPEC LABEL [cornermasks] [focustransfer]` — arms a view-area spec,
  captures the PHONE's log across the attempt, classifies ACCEPTED / DEGRADED / REJECTED /
  REFUSED-LOCALLY. Requires WIRELESS CarPlay (the iPhone's USB must be free).
  - Since 2026-10-19 it arms through the app door (`viewarea arm` + `save`) and enters the area with
    `viewarea request 1` once the session is up (unattended). It previously pushed `:initial` specs to
    the box lever `/tmp/carplay_viewarea2` so the session STARTED in the area; that lever is
    no-config-only since D3 and ignored while the app it relaunches is connected.
  - It refuses `:initial` specs. Rects the app's `ViewArea2Rule` rejects (including everything below the
    800x480 / 480x800 product floor) score REFUSED LOCALLY: sub-floor limit probing is app-less-only and
    this probe cannot do it. Not re-run on hardware since the migration.
  - ACCEPTED requires (tightened 2026-10-19, review): the `viewarea request 1` reply is `{"ok":true}`,
    the observed rect (`get viewarea`, within `RECT_TOL`) reaches the armed rect after the geometry has
    settled from iOS's own session-start resize, no box `host viewArea index=1 REFUSED`, and no teardown
    for 10 s; otherwise INCONCLUSIVE. Early exits clean up the app it launched and the phone-log capture.
- `tools/va_limit_sweep.sh` — drives panel AND area together, floor-to-4K, both orientations
  (calls the repo `va_limit_probe.sh`, no `:initial`, since 2026-10-19).
- Two traps already fixed in these, do not reintroduce: the capture must NOT be `-pn carplayd`
  (the lockout is logged by CarPlay's UI process, not carplayd), and the app-restart dwell must be
  **12s** — the supervisor's wireless teardown SIGTERM lands ~6s late and kills the bring-up
  that follows it.
- **2026-09-07, WIRED arm:** `tools/va_wired_sweep.sh` — same matrix and even-centring arithmetic,
  but no phone capture exists in a wired session, so it verdicts from the control socket
  (`viewarea arm` + `save`, then `viewarea request 1` or a `TAP` on the Dock button), the app log,
  and the pixels of the armed rect (`shot`, or `tools/winshot.sh` — window capture by CGWindowID,
  occlusion-proof). Verdicts: ACCEPTED / LOCKOUT (black rect, session alive) / TEARDOWN /
  REFUSED-LOCALLY / INCONCLUSIVE; PNGs under `/tmp/valog/wired/<label>/`. Procedure and the two
  bench traps it encodes (sandboxed-shell launch kills the app; never score a screen region) are in
  docs/ops/02_TESTING.md "Wired view-area resize matrix". **The Dock TAP coordinates are pinned but
  no longer needed** (`tap 133 179` in area 0; the button moves WITH the area, so it is never a
  constant — `viewarea request` replaced it). **The LOCKOUT thresholds are still WRONG — see
  Known-open 7.**
- **Three harness defects from the first runs; each makes a case LOOK measured when it is not. Do not
  reintroduce any of them:**
  1. **Triggering before the geometry settles.** iOS runs its own view-area round trip at session
     start, so a trigger fired in the same second the session comes up lands inside that animation
     and is swallowed; the BEFORE frame shows an unrequested rect. `settle_geometry`
     waits for the `changes` counter to hold still.
  2. **Reading `[backfill]` as this session's evidence.** The app replays box log history on
     connect, tagged `[backfill]`. A backfilled `host viewArea index=1 REFUSED` from the PREVIOUS
     case decided `P-720x1280`'s verdict. Verdict-producing scans go through `live_log`.
  3. **Trusting a panel the app silently clamped** — the `PanelRule` bug below. The sweep now
     compares `armed.panel` against what the case asked for and fails it REFUSED-LOCALLY with
     "measures nothing" rather than measuring a rewritten panel.
- **The `PanelRule` bug, fixed 2026-09-07.** The app's panel envelope was per-axis
  (`VehicleConfigModel.minHeight/maxHeight` 480–2160), so `set height 3840` was silently clamped to
  2160 on `save`, every portrait area failed containment against a 2160-tall panel, the emitter
  dropped `viewAreas[1]`, and the box declared one area — while the landscape half passed 5/5 and
  the run looked healthy. The envelope is now `PanelRule` (orientation-agnostic, floor by the
  panel's own aspect) and clamps are reported (`clampNotes` in `save`/`get viewarea`,
  `pendingClamp` in `set`) instead of being silent.

### The matrix — COMPLETE as of 2026-09-07 (wired)

Both orientations, floor to 4K, **9 ACCEPTED / 1 LOCKOUT**. Every case armed through the app door
(`viewarea arm` + `save`, no bench lever) and triggered by `viewarea request` (no tap, no human).
PNGs per case under `/tmp/valog/wired/<label>/`.

| Panel | Area | Verdict |
|---|---|---|
| 3840x2160 | 800x480@1520,840 | ACCEPTED (also OWNER-CONFIRMED by eye, wireless, 09-05) |
| 3840x2160 | 1280x720@1280,720 | ACCEPTED |
| 3840x2160 | 1920x1080@960,540 | ACCEPTED |
| 3840x2160 | 2560x1440@640,360 | ACCEPTED |
| 3840x2160 | 3840x2160@0,0 | ACCEPTED (area [1] == area [0]) |
| 2160x3840 | 480x800@840,1520 | **LOCKOUT** — below iOS's floor FOR THIS PANEL |
| 2160x3840 | 720x1280@720,1280 | ACCEPTED |
| 2160x3840 | 1080x1920@540,960 | ACCEPTED |
| 2160x3840 | 1440x2560@360,640 | ACCEPTED |
| 2160x3840 | 2160x3840@0,0 | ACCEPTED (area [1] == area [0]) |

Plus four off-centre landscape cases proving the free origin at 4K (see rule 4):
`1280x720@200,180`, `800x480@3040,1680` (flush into the corner), `2560x1440@640,360`, and
`1920x1080@1900,1060` (the ±1 settled-rect case).

**The largest panel previously driven was 2400x960**, so 4K panel config in BOTH orientations is
new. The only failure is the portrait floor case, and it is a real device result, not a harness or
config fault — see the panel-scaling finding above and Known-open 8.

The WIRELESS matrix (`tools/va_limit_sweep.sh`) is still one case deep. Nothing here contradicts it
(wired and wireless differ only in carrier). Complete it if a wireless-specific view-area difference is
suspected.

### Known-open, in priority order

1. **DONE — `ViewArea2Rule` corrected and verified.** Carries the owner product floor
   (800x480 landscape / 480x800 portrait, orientation by the area's own aspect) and the parity rule,
   reported in severity order: containment, parity, positivity, floor. The refuted
   `385 * 0.65 * scale` derivation is gone. `run_tests.sh` 1300 passed (at that date; `host/MacHost/tests` 1562 on 2026-11-30); receiver PASS; docs OK.

   **Parity is enforced in the APP ONLY, and that is deliberate — do not "fix" it box-side.**
   CLAUDE.md's design doctrine: anything configurable about CarPlay is app-driven, the box presents
   app-pushed config, and box placement is EARNED (measured app-driven failure + owner approval),
   never designed-in. A box-side parity gate was written, tested and then REVERTED on owner
   direction — the app is where the logic and the options live. There has been no measured
   app-driven failure to earn a box-side copy. The app-less `CARPLAY_VIEWAREA2` bench lever
   therefore still accepts an odd rect and tears the session down; it is a BENCH tool for an
   operator who knows the rule, not a product path.

2. **DONE — transition path commandable, VERIFIED ON DEVICE 2026-09-07.** `:initial` proves iOS
   accepts STARTING in an area; it does not prove iOS animates INTO one on request. Owner-confirmed
   twice by eye — `600x400` on a 1080x1920 panel, and `800x480` inside 3840x2160. The clean fix
   landed: `viewarea request <index>` on the ControlServer → `CMD_VIEW_AREA 0x11` →
   carplayd → `events::switch_view_area`, the same policy function that answers the phone's own
   `requestViewArea` (docs/host/00_MACOS_HOST_APP.md, "Bench control surface"). Two companions for
   the WIRED arm, where there is no phone log: `viewarea arm <WxH@X,Y>` writes the rect through the
   model's own fields (replacing `defaults write` against a stopped app and the `/tmp/carplay_viewarea2`
   lever), and `shot [path]` dumps the decoded frame as PNG — the only LOCKOUT detector this side owns.
   **The rebuilt carplayd was pushed** (2026-09-07, `tools/ocbm_push.sh … /usr/sbin/carplayd 755`,
   md5 verified against the local cross-build; ocbmd unchanged) *(a single-binary hand push: an incomplete
   install, predating Rule #1, and not a supported configuration. `tools/ocbm_push.sh` is a removed subset
   tool; an OCBM update is always the whole set through `tools/ocbm_install.sh` / `tools/ocbm_overlay.sh`)*. Device-proven the same evening:
   `viewarea request 1` → `[events] host viewArea index=1 accepted` → `updateViewArea -> index=1
   duration=3000ms` → the rect settles at the armed area; `request 0` returns; `request 5` is
   REFUSED box-side (`only 2 area(s) declared`) with the session healthy. All ten matrix cases ran
   on this path.
   **This also proves the accessory can drive a transition UNILATERALLY** — nothing asked. The
   earlier finding was that the phone's `requestViewArea` is advisory and the accessory is the
   authority (events.rs); this extends it: no request need exist at all. An old carplayd logs
   `unknown INPUT_COMMAND 0x11 — dropped`, so a box that has not been updated needs
   `TRIGGER_MODE=tap` in the sweep, or the trigger silently looks accepted while nothing moves.
3. **Supervisor teardown/bring-up is not serialised** and reports success for a stack that is dead
   6s later — this is the same defect as the "Restart Wireless stack" button being a destructive
   no-op. Two fixes: serialise on child reap, and verify the bring-up instead of asserting it.
4. `viewArea2*` keys are UserDefaults-only — not in the neutral profile document, so Import/Export
   does not round-trip them. Deferred because the profile schema is shared with the Settings view
   work in another session.
5. `initial` is parsed box-side but not authored by the app model.
6. **CLOSED 2026-09-09 — `animationDurationMillis` is fully characterised; there is no iOS floor or cap.** Swept on hardware (CPC200-CCPA, wired, 1920x1080, second view area): **10 ms renders the switch as an instant flicker; 10000 ms runs the full 10 s.** Honoured literally at both extremes. Note: at 10000 ms the UI reaches the target geometry at roughly 5 s and then idles showing CarPlay's transition blur until the envelope expires — the duration is the ANIMATION window, not the geometry change, so the accessory gets its settled geometry earlier than the declared duration. Untested: whether a larger area delta occupies more of the envelope instead of finishing early. The shipped range is now **1000–10000** by owner decision — a product limit (sub-second reads as abrupt in a car), NOT a protocol one; 10 ms works and is not offered. Record of the earlier work follows.

   **Record.** The item previously read "limits are unmeasured; its FLOOR is the open question" and
   "hardcoded 3000, not yet a variable"; both are false (corrected 2026-09-09). On the bench 3000 → 1000 was
   DEVICE-PROVEN to visibly speed up the Dock resize (first variation on hardware), and it is a pushed
   value: top-level `view_area_anim_ms` in the vehicle config (OCBM extension; absent = 3000, the app emits it only when it differs — the idiom `wifi_ap`
   also used until 2026-10-19, when the macOS app began emitting `wifi_ap:` on every push),
   parsed by `receiver::vehicle_config`, armed per connection into `levers::view_area_anim_ms`, and
   consumed by `events::switch_view_area` for BOTH the inbound `requestViewArea` answer and the
   `viewarea request <index>` door. Out of range CLAMPS to 0..=10000 (logged by carplayd, never a
   rejection), so the ladder below past 10000 — 30000, 60000, `INT32_MAX`, a negative — is NOT
   reachable from the app without widening that clamp deliberately; 0, 1, 100, 250, 1000, 3000, 10000
   are. iOS never acknowledges the field, so the `[events] updateViewArea -> … duration=Nms` line
   (post-clamp value) plus a stopwatch on the geometry stream is the whole measurement. What the
   sources give: `CarPlaySDK.framework` carries the key name only;
   CarKit has an explicit clamp message for the INDEX (`Resetting to first view area … out of range`)
   but **no duration-validation string anywhere in the iOS 27 CarKit or AirPlaySender extracts**;
   R14G17 predates view areas entirely; CINEMO logs it as `duration: %ums`, unsigned, so a negative
   is outside a shipping vendor's own model. Apple's Simulator and WWDC 2019-252 both use 3 s.
   Since iOS honours the value literally (measured above), the proposed ladder was 0, 1, 100, 250,
   1000, 3000 (known good), 10000, 30000, 60000, plus `INT32_MAX` and a negative — watching for
   whether 0 snaps or is refused, whether a long duration blocks a second `requestViewArea` mid-flight,
   and whether anything tears the session down. The per-value recompile that ladder needed is gone
   (push a config with `view_area_anim_ms: N` and reconnect); a per-request `[ms]` argument on the
   `viewarea request` door would only matter for sweeping values within one session.
7. **The sweep's LOCKOUT detector is WRONG and currently scores a lockout as ACCEPTED.** Device-proven
   2026-09-07 on `480x800@840,1520` in a 2160x3840 panel: `BLACK_MEAN=12` / `BLACK_DARK=0.85` never
   fired because **the lockout card is sized to FILL the view area** — the armed rect reads mean luma
   **40.0**, darkFrac **0.01** (i.e. content), while the panel *around* it is 95% dark. The verdict
   was caught only by looking at the PNG. No luminance threshold can fix this: a real render and a
   lockout are both "not black". The discriminator is **CHROMA** — a real CarPlay UI is full of
   coloured app icons, the lockout card is flat achromatic grey with white text. `tools/winshot.swift`
   `stats` needs a saturation metric and the classifier needs to use it. Until then, **every ACCEPTED
   verdict near a floor must be checked by eye** against `$OUT/<label>/after_frame.png`.
8. **Bisect the lockout floor per panel — the shipping floor may be wrong.** `480x800` locks out on
   2160x3840 but the wireless data has `350x400` RENDERING on 1080x1920, so the floor scales with the
   panel and the declared portrait product floor is not safe on a 4K portrait panel. On 2160x3840 it
   lies between `480x800` (lockout) and `720x1280` (renders). Bisect both orientations at 4K, then
   decide whether the product floor stays a constant or becomes panel-relative. Do item 7 first: a
   bisect with a detector that cannot see a lockout produces a wrong number.

**`:projection` Gradle module (2026-11-02, Q32): does not compile at baseline; left as is.** `:projection:compileDebugKotlin` failed on the two dangling `shared/com/carlink/av/{AacPlayer,HevcRenderer}.kt` symlinks, and with them removed it fails on unresolved references (`ProjectionSeamServer.kt:6-7` import both; `VoiceRouter.kt` lacks `VoiceTag`, `AudioDecoders`, `MsbcTelephonyDecoder`, `TransientFocusPolicy`); not fixed in the reorganisation and not one of its gates.
