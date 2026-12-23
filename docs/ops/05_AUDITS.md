# Audits and remediation

> **STATUS:** CURRENT · single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs 50, 48, 25 (originals: git history and the 2026-08-31 backup). Correct this file in place; do not add a sibling.

Record of code audits and their remediation: what was audited and what changed. Open findings live in ops/04_OPEN_ITEMS.md.

## Audit remediation

<!-- absorbed: ../ops/05_AUDITS.md -->

Extends `../ops/05_AUDITS.md` and `../carplay/03_SDK_GROUND_TRUTH.md`. Record of a whole-tree
static-analysis + review pass (all Rust and Swift), its fix proposals, and the landed Phase 0/1
remediation. Phase 2 (hardware-gated) status: see the Phase 2 section below.

### Method

Three fan-outs, each over disjoint file sets:

1. **Audit — 12 agents** (6 Rust, 6 Swift). Each read its subsystem in full, ran the available
   static analysis (`cargo clippy` per crate/target; `xcodebuild`; `swiftlint` is not installed),
   cross-checked the Swift↔Rust wire contracts, and verified every claim at a `file:line`.
2. **Fix proposals — 6 agents**, one per subsystem slice, each producing line-accurate diffs with a
   risk class and a verification plan.
3. **Implementation — 6 agents** for the mechanical, non-hardware batch (Phase 1), on disjoint files.

Not touched: the byte-pinned BT-time Identify, the `features.rs` generation contract,
`SENT_MSG_IDS`/`RCV_MSG_IDS`. The NEON-off decision (`.cargo/config.toml`) and the order-of-authority
rules (CLAUDE.md, docs/carplay/02_SESSION_LIFECYCLE.md) were respected.

### Headline results

- **Rust:** 0 correctness-class clippy findings across all 15 crates (the pre-fix backlog was 15
  style warnings, now cleared). The pairing crypto (HKDF labels/nonces/signing orders), the A/V
  forward-path nonce discipline, and the i2c NAK-retry/timing all verified correct against their
  references.
- **Swift↔Rust:** the OCBM framing (61 constants + every field layout) and the A/V ChaCha20-Poly1305
  crypto framing match field-for-field, and decrypt is loss-immune by construction (seq is the
  nonce). No divergence except the latent sub-16-byte opcode-0 case (see below).
- **Recently-fixed areas verified intact:** TEARDOWN empty-array semantics, EVENT-mutex poison
  tolerance (all four sites), Zero-Ack, and the docs/wireless/00_WIRELESS_CARPLAY.md/41 wireless fixes.
- 266 Rust tests + the Swift build pass after Phase 1 (count as of the 2026-07 pass; on 2026-10-28 a
  static count finds 758 `#[test]` functions in the Rust tree and `host/MacHost/tests/run_tests.sh` passes 1415 checks;
  superseded: as of 2026-11-30 `tools/run_tests.sh` passes 303 and `host/MacHost/tests` 1562).

### The lost-command mechanism (handoff Open item 1) — solved

Symptom: "one `setLimitedUI` left the host, ocbmd's counter climbed, carplayd never saw it, zero
write failures logged." Causal chain, each link confirmed at a `file:line`:

1. Every OCBM send runs `writeQueue.sync` into a blocking USB write whose worst case (~10–11 s, two
   `WritePipeTO` attempts + a `ClearPipeStallBothEnds`) exceeds the box's 10 s heartbeat grace
   (`ocbmd main.rs` `HEARTBEAT_GRACE`). One wedged write therefore makes the box declare the host
   GONE.
2. On GONE the box sets `subscribed=false` and silently discards all CH_INPUT until a fresh SUBSCRIBE.
3. The host's GONE handler re-subscribes but never clears its own `subscribed`, and a failed
   SUBSCRIBE still set `subscribed=true`, so `sendCommand` kept writing and reporting success while
   the box discarded the input.
4. The blind full-frame retry in `writeBulkRaw` could duplicate a partial first write, making the box
   reassembler silently resync (drop a frame) while the host returned `true`. No IOKit sync-write
   error code guarantees zero bytes transferred, so a safe retry is impossible.
5. The UI reported "Sent to iPhone" from a discarded send result.

**Phase 1 closed link 3 (partial: `subscribed` truth landed via the C2 design; timer race C5 done)
and the observability half.** The arithmetic fix (shrink raw-write timeouts so the cumulative gap
stays under 10 s) and the retry removal are Phase 2; they need one device session to confirm the box
does not legitimately NAK > 500 ms under 4K load.

### Where the agents corrected the audit (confidence-raising)

1. **BT MAC is not cosmetic.** `ACCESSORY_BT_MAC` feeds param 17 of the byte-pinned BT Identify —
   reclassified to a hardware session with `idevicesyslog` capture and a ready revert.
2. **The four extra `limitedUIConfig` keys can never be emitted.** The box parses
   `pairedDevices`/`themeCustomization`/`automakerSettings`/`automakerSettingsInfoButton` only for YAML
   round-trip; Apple's `airPlayElements` getter excludes them. They ship (Phase 1) with an explicit
   "never appears in /info" caption, not as capability toggles.
3. **The sub-16-byte opcode-0 divergence is a box-side bug.** Host nonce tracking survives regardless
   (seq rides each message); the real latent bug is the box's legacy decrypt lane not advancing its
   counter on the plaintext-passthrough path (permanent desync if it ever fired). Host half landed
   (V6 classifies it as protocol-invalid); box half deferred to the Rust hardware session.
4. **The metadata timeouts are not the cause.** The loopback connect fails instantly when the
   consumer is absent; shortening timeouts cannot close the artwork-duplication hole. The only
   correct candidate is link-layer duplicate suppression (the code's own comment names it "the real
   fix"), designed with full u8-wraparound analysis and deferred to Phase 2 (I2).

### New finding surfaced during implementation — eld-codec ELD-SBR ASC

The mic-uplink ELD encoder's AudioSpecificConfig is `f8f0312c00bc00`, not the documented
`f8f03000`. Cause, confirmed with a standalone C probe against fdk-aac 2.0.3: `csrc/eld_shim.c` never
sets `AACENC_SBR_MODE`, so fdk's auto-mode (−1) enables ELD-SBR at 16 kHz/mono/24 kbps. Frame length
stays 480 either way; only the ASC changes. Pre-existing (identical on the unmodified file, via
`git stash`), so the shipping box binary plausibly already emits the SBR ASC, diverging from the
"f8f03000" claim in the docs. Fix: one-line shim change (`AACENC_SBR_MODE=0`). It changes wire
behavior and needs the phone to confirm ELD acceptance: **deferred**, not applied. (superseded:
`AACENC_SBR_MODE=0` applied in `536dfb8`, 2026-08-16; eld-codec now emits plain-ELD `f8f03000`, see
docs/ops/06_CORRECTIONS_LEDGER.md `R-13-2`.)

### Phase 0 + Phase 1 — landed (commits on `main`)

| Commit | Area |
|---|---|
| `5ce9d1c` *(see note below table)* | Baseline — the uncommitted 07-29/30 review + Simulator-verification work (92 files) |
| `9022eaf` | Build system — eld-codec cc-rs toolchain lookup + rerun-if-env-changed; build.sh builds all 6 box binaries |
| `1d67278` | ocbmd/ocbm-proto — hoisted 64K per-wake buffers, table CRC-32, poll(POLLOUT) pacing, bounded ssp_enabled, truncated-FILE_CLOSE reject, Pty let-else, one Instant/pass |
| `871384a` | iap2d/carplayd/iap2-core — bounded tx(), fatal i2c-open, empty-challenge Ignore, hermetic policy test, clippy; carplayd plock folded in |
| `de3a46b` | receiver/rtsp — bounded uplink writes, plock sweep, single plist parse, gated RCS hex dumps, wantsDedicatedSocket log, rtsp FrameError taxonomy, clippy |
| `34657a5` | wireless/pairing/mfi/eld — checked setsockopt, bounded flock/arbiter, strict i2c ioctl, reopen-race close, constant-time SRP M1, RNG error variant, M5 replay guard, frame_len-0 guard |
| `75dde09` | host OCBM/USB/audio — heartbeatTimer race, CT_STOP logging, stats Mutex, frame oversize guard, unhandled-frame logs, device-manager logs, Sendable hygiene, V5 decrypt-fail keyframe, V6 short-body, V9 dead code, A1/A2/A3/A5 audio |
| `3e40b90` | host UI — CCPABridge sessionEnded+stale, refresh timeout, committed-config geometry, inert "Name", off-main log export, Siri strong-capture, stderr redirect, captioned limitedUI keys, dPad tooltip, artwork-id byte compare, Adapter Info placeholder |

*Corrected 2026-10-19: none of the eight SHAs above resolves in this repository (`git cat-file -t`
fails for each); they predate the `18ba44b` squash. `5ce9d1c`'s content is in `f88989d`
("Baseline: commit the 2026-07-29/30 review + Simulator-verification work"). Rows are kept as the
record; do not cite these SHAs as checkable.*

Verification (2026-07-30; point-in-time counts): clean tree, all 6 box binaries build, 266 Rust tests
pass (five new regression tests), `xcodebuild` clean.

The harness dispatched duplicate agents on the ocbmd and receiver areas; both converged on identical
verified state and the union was committed.

### Phase 2 — ~~planned (not done)~~ **LANDED (corrected 2026-08-16)**

> **Status (corrected 2026-08-16 and 2026-10-28):** landed: the desk-side batch, the `SendOutcome`
> enum, the `OCBMSessionCoordinator.swift` split, the `Protocol/`-layer deletion; `connect_seam`
> numeric-only and W9 shipped 2026-09-03. Not shipped: I2 link dedupe, `CT_INPUT_NACK`, the
> cross-language ChaCha20 known-answer test (Swift half only), `ocbmd` `opt-level=2`.
> `docs/ops/04_OPEN_ITEMS.md` is authoritative. The text below records the plan. Item-by-item
> detail: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-50-2`.

#### Desk-side prep (unit-testable, no hardware)
- **ocbmd OutQueue/`frame_into` refactor** (proposal B+C): convert `out_hi`/`out_lo` to the OutQueue
  cursor type and add `ocbm-proto::frame_into` to delete `scratch` and one full-frame memcpy per A/V
  frame, plus the last O(n²) drain. Wire-identical; unit-testable.
- **Swift `SendOutcome`/`onSubscriptionState` seam** (C2/C3 + the API U1–U3 consume): the completion
  API, truthful `subscribed`, and the heartbeat-tick SUBSCRIBE retry — all validated by a fake-transport
  unit test. `SendOutcome` enum is `{ sent, droppedNotSubscribed, writeFailed }` (the UI needs to
  distinguish the two failures; the transport side widens its `Bool` to this).
- **New OCBM test suite**: framing round-trip + resync, seam-parser fixtures, the fake-transport
  subscribe state machine, and a cross-language ChaCha20 known-answer test (needs one tiny Rust-side
  fixture-printing test). Requires moving `OCBMSessionCoordinator` to its own file so the CLI harness
  doesn't drag in IOKit.

#### Hardware session 1 — wired box
ocbmd OutQueue refactor + opt-level=2 measurement; R4 pre-auth gate (Apple 470); I2 link dedupe
(artwork transfer regression check); W1 RFCOMM reassembly (unit-validated, then smoke).

#### Hardware session 2 — wireless cycle
W-set (thread supervision, latch/rx-connect respawn) + R2 SESSION-lock chip-op restructure, against the
docs/wireless/00_WIRELESS_CARPLAY.md regression checklist and a byte-compare of the 0x1D01. W9 (real BT MAC) is its own pinned-Identify
session with a ready revert.

#### Hardware session 3 — host device
The lost-command chain (C1 timeout shrink + C4 retry removal, with SendOutcome plumbed to the UI); V1
AVCC fast path + V4 backpressure (forced flush-recovery + main-stall tests); U9/U13b input changes.

#### Structural (after the transport work)
Delete the dormant `Protocol/` layer (~2,097 lines of legacy 0x55AA), extracting `TouchAction`/`CommandID`/
the LE helpers to a new `InputTypes.swift`; then the OCBM test suite, a TSan scheme, and an optional
swiftlint config.

#### Also deferred
- eld-codec `AACENC_SBR_MODE=0` (the ASC finding above) — needs the phone.
- The `CT_INPUT_NACK` protocol addition (box tells the host instantly when it drops input while GONE) —
  cross-component, schedule after the chain fixes prove out.
- `connect_seam` numeric-only (E) — pending a host-app CH_IP usage check.
- ocbmd `opt-level=2` — measure-first, after the hot-path refactor lands.

### 2026-08-01 — on-hardware validation + two new wireless findings

The full Phase 1 + Phase 2-desk batch was deployed to the box (UPX 3.96, backup at
`scratchpad/box_backup_20260801/`) *(manual development transfer, predates Rule #1; not an install/update
path. Such a transfer needs the owner's direct authorization. OCBM is installed only as the one complete set by
`tools/ocbm_install.sh` / `tools/ocbm_overlay.sh`; a unit with hand-copied parts is INCOMPLETE and must not be
distributed)* and validated live: clean cold boot, ocbmd CTRL/FILE/CONSOLE/ECHO
(35 MB, 0 mismatches — the OutQueue refactor proven on-wire), a full **wired** CarPlay session
(video 18,040 / audio 47,239 frames, 0 decrypt failures), and a **wireless** session (BT→WiFi handoff,
A/V flowing, 0 failures). Also fixed: `ocbm-host`'s no-arg default PID (0x1520 → 0x2d00).

Wireless testing found two behavioral gaps, both root-caused by read-only investigation:

> **Finding A's proposed fix is superseded and never landed.** Box-initiated paging conflicts with
> docs/carplay/04_CAPABILITIES_AND_CONFIG.md directive 3; the docs/wireless/01_BT_AND_RADIO.md
> Model-B loop superseded the mgmt-Add-Device fix below, and radios now power on only on app command.
> The diagnosis (accept-only bring-up; bonds persist via `LOAD_LINK_KEYS`) stands.
> Full reasoning: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-50-1`.

**A. The box never BT-autoconnects a known device (accept-only).** Bonds persist: link keys are
written to `/etc/carplay/bt_link_keys` (JFFS2) and reloaded via `LOAD_LINK_KEYS` on bring-up, so bond
loss is not the cause. The gap is initiation: bring-up ends at `hciconfig hci0 piscan` (connectable+
discoverable) and ssp_agent's mgmt setup does only POWERED/BONDABLE/CONNECTABLE/SSP — no mgmt Add
Device / accept-list / auto-connect, and RFCOMM is listen/accept-only (never `connect`). Apple's model
is head-unit-anchored. `docs/wireless/00_WIRELESS_CARPLAY.md` once listed an accessory-initiated "BT connect → raise AP → hand off" as a
supervisor job (the old `:292` cite no longer matches any text there); the page-the-known-device step was never built. **Fix:** mgmt Add Device (0x0021,
action=0x02 auto-connect) for each stored bond right after `LOAD_LINK_KEYS` in `ssp_agent::run`; the
store already has each BD_ADDR, so no persistence change is needed.

**B. Wired↔wireless can't switch without a reboot.** *(Fixed 2026-08-01, `9f67f0d` 08:14 →
`91e9a07` 08:57, 43 minutes after this section was written; noted 2026-08-16. `phone_on_bus()` now
runs `wired_iphone_on_usb && return 0` first, refuting the "short-circuits before checking the USB
bus" diagnosis; `preempt_wireless_for_wired()` exists; the `pkill -x rx-connect` reap landed. Only fix
direction 2 is unlanded, deliberately: `ensure_av_layer` still writes the transport flag at entry, to close
the supervisor `arm()` race. Text below is the record.)* The
dual-transport design assumed a session
arbiter that preempts the loser; that arbiter server was never implemented (`crates/vendor/wireless/src/main.rs`, module header),
so `btd` runs `GrantedStandalone` and only tears down on SIGTERM (host-app-absent or the
CCPA "restart wireless" button) — never on a USB plug. Concrete stale-state:
  1. `/tmp/carplay_transport` sticks at `"wireless"`: `crates/vendor/wireless/src/av.rs` `ensure_av_layer` writes it at entry
     before the spawn is confirmed; the only authoritative clear is `teardown_av_layer()` (SIGTERM-gated).
     And `phone_on_bus()` (`tools/session_supervisor.sh`) short-circuits `true` on flag==`"wireless"` *before*
     checking the USB bus, so the supervisor is structurally blind to a USB plug during wireless →
     `arm()`/`projection_up` never run → wired can't take over while the app stays present.
  2. Leaked wired `rx-connect`: supervisor spawns it bare-name (`arm()` in `tools/session_supervisor.sh`, not `kill_session`'s pkill) but the wireless side reaps by full path
     (`teardown_av_layer` and `ensure_av_layer` in `crates/vendor/wireless/src/av.rs`) → two
     `_airplay._tcp` advertisers. *(`rx-connect` was merged into `carplayd` on 2026-09-08; this finding is history.)*
  **Fix directions:** a supervisor preempt edge (genuine 05ac iPhone on USB + flag==wireless → SIGTERM
  btd → teardown clears flag+latch+daemons → `arm()`; stop `phone_on_bus` short-circuiting
  so the raw USB check is still consulted); write the transport flag only in the `carplayd_up` success
  branch (`ensure_av_layer`), not at entry; reap rx-connect by both name forms. These are their own work items
  (touch the byte-pinned-Identify-adjacent wireless crate + supervisor — validate on a wireless session).

---

## Code review

<!-- absorbed: ../ops/05_AUDITS.md -->

Twelve independent reviewers across the box daemons, the host app, the tests and the docs. Each
finding went to additional reviewers before action; deterministic claims (a parameter id, a parser's
output, a build timestamp) were settled by execution instead.

Acceptance rule: "no findings" was an acceptable result; a finding required an exact file, line,
concrete triggering input, and the resulting wrong behaviour. Three reviewers returned NO FINDINGS on
their primary surface. Two claims were refuted.

---

### 1. The empty panes were a stale binary, not a defect

Telephony, Power and Device read empty during the 2026-07-25 session. Hypotheses tested over three
sessions and rejected: JSON key mismatch, parser bugs, a mid-session reset.

Xcode's `LogStoreManifest.plist` records exactly two Release builds of the host app:
`Jul 25 17:57:16` and `Jul 29 16:40:24`. The session log began at **17:52:42**, before either. A
string probe of the binaries that existed at that moment confirms `batteryChargeLevel`,
`wirelessCarPlayAvailable` and `battery.100.bolt` (the Power category's SF Symbol) were all absent.

The `power` and `device` records reached the app, hit `default:`, and were filed under **Other**.

docs/carplay/04_CAPABILITIES_AND_CONFIG.md already warns that `host/MacHost/build/` is stale and that `strings` is unreliable for
confirming a change landed; both applied here. The app's session log prints only `Version: 1.0`.
Cheapest fix: add a build stamp to the session log.

**Live gap, separate from the above:** `communications` (0x4158) emits 17 keys and the host reads 8.
The nine unread are the capability half — `cellularSupported`, `faceTimeAudioEnabled`,
`initiateCallAvailable`, `endAndAcceptAvailable`, `holdAndAcceptAvailable`, `swapAvailable`,
`mergeAvailable`, `holdAvailable`, `faceTimeVideoEnabled`. If the one observed 0x4158 carried only
those, the pane maps nothing. The raw-record fallback now renders the payload, so this needs no
hardware time to settle.

---

### 2. Repeated groups are encoded flat — `list_update` and `app_discovery` are wrong

`countExpressionEnum` in Apple's spec archive has four values. The legend in `tools/i2mspec_dump.py`
was hand-guessed and wrong. Correct mapping:

| value | meaning |
|---|---|
| 0 | zero or more — repeated |
| 1 | exactly one, required |
| 2 | one or more — repeated |
| 3 | zero or one, optional |

Both 0 and 2 repeat; they differ only in minimum. Three independent lines agree:

1. **Apple's own notes.** `LaneAngle` (count 0): *"Specifies angles (or a single angle)"* against its
   sibling `LaneAngleHighlight` (count 3): *"the angle to highlight"*, singular.
2. **Our own device-accepted Identify.** Params 16 and 17 are count-0 groups, and `message.rs` builds
   each as one TLV whose value holds the fields directly, no index wrapper. iOS accepts it.
3. **CINEMO CT5.** `CinemoIAPCommunicationsListUpdate.java` declares
   `CinemoIAP2RecentsListItem[] RecentsList` — a flat array. `CinemoIAPAppDiscoveryUpdate.java` the
   same. `CinemoIAPLaneInformation.java` has `short[] laneAngle` for the count-0 param and
   `getLaneAngleHighlightValid/Value` for the count-3 one.

So a repeated group is emitted once per entry at the parent level, its value holding the entry fields
directly. `list_update` and `app_discovery` walk one level deeper than that and emit zero records
(confirmed by execution against spec-conformant bodies). `lane_guidance` in the same file parses the
identical shape correctly, so the file is internally inconsistent.

`app_discovery_emits_one_record_per_app` bakes the wrong wire shape into its fixture, so it passes
against the bug. Rewrite it together with the code, or it locks the bug back in.

Also confirmed by execution: `device_update` parses 0x4E0E's two `<utf8>` identifiers with `uint()`
under wrong key names, and `media_library` applies 0x4C04's field layout to 0x4C01, whose single
top-level param is a group.

**Settled by disassembly** of CINEMO's `libNmeIAP.so` (`NmeIAP2Interfaces.cpp`).
`OnListUpdate` iterates the top-level parameter array; each occurrence of param 1 calls
`OnRecentsListItem` once and appends exactly one entry to a realloc-grown array. That function then
runs the generic iAP2 TLV walker directly on the group's value, and the ids it finds are the fields —
Index, RemoteID, DisplayName, Label, AddressBookID, Service, Type, UnixTimestamp, Duration,
Occurrences — at one level, matching our field map exactly. `OnAppDiscoveryUpdate` has the identical
shape for params 1 and 4. Confirmed across two independent builds (aarch64 CT5 and x86-64 reference),
same source, two toolchains.

The two-level reading is incompatible with the shipping decoder: CINEMO enforces strict lengths (Index exactly 2 bytes, UnixTimestamp 8, Duration 4),
so entry-sized nested blobs would fail every check and a GM head unit would show an empty Recents list.

Apple's own parser vocabulary agrees: `accessoryd`'s strings top out at `Param ID` / `Subparam ID`
with no third-level term in the iOS 27 extract.

**Confirmed on the wire, 2026-07-29.** A live iPhone sent this accessory a `0x4171` whose body is:

```
40 40 00 74 41 71 | 00 6e 00 06 | 00 06 00 00 00 00 | 00 16 00 01 "+1 (555) 010-0123"
 \____ iAP2 ____/   \_ id 6 _/   \_ id 0 Index _/   \__ id 1 RemoteID __/
```

The entry's fields sit directly inside the `FavoritesList` group, with no per-entry wrapper. This
confirms the flat encoding on the wire. Archived at
`docs/ops/captures/2026-07-29_iphone_0x4171_listupdate.txt` and pinned as
`real_iphone_favorites_entry_parses`.

Scope: the frame is 126 bytes and the log caps its hex dump at 48, so the archive holds the header
plus the first two entry fields — 28 of the group's declared 106 bytes. The remaining 78 were never
dumped. The encoding question turns on that prefix; the fixture is the visible prefix, not the whole
frame, and the test's doc comment says so.
The phone declared `FavoritesListCount = 1` and exactly one record was emitted; the pre-fix parser
emitted zero from this frame.

SpeedPlay does not implement these messages at all (`libcustomiap.so` is link-layer only). No capture
contained 0x4171 bytes when this was written; one does now (above). `0xAD01` remains uncaptured —
the app-list consent has never been granted, so it has only ever arrived empty. The conclusion rests on the spec archive,
the hardware-proven Identify layout, `now_playing`'s working one-level group parse, and CINEMO's
disassembly — three finder/corroborator agents reached it independently.

**Fixed 2026-07-29.** The inner `walk` is gone from both parsers; `walk` is a linear scanner that
emits every occurrence of a repeated id, so repetition comes from the outer walk. `device_update`
0x4E0E now parses both identifiers as utf8 under correct key names, and `media_library` dispatches on
message id because 0x4C01's single top-level param is a group while 0x4C04's are flat. The two tests
that baked the wrong shape into their fixtures were rewritten, and
`repeated_groups_are_flat_one_tlv_per_entry` now pins the correct shape in both directions.

---

### 3. Fixed this pass

- **32-bit `usize` overflow in `annexb_from_avcc`** (`forward.rs`). On armv7 a 4-byte NAL length of
  `0xFFFFFFFF` wraps `i + len` below `au.len()`, the guard passes, and `&au[4..3]` aborts the daemon
  under `panic = "abort"`. Confirmed by execution on the target; invisible on a 64-bit host, which is
  why the suite never caught it. Now `checked_add`, with a regression test. Not reachable in the
  deployed config (both launchers set `OCBM_FWD_ENC=1` and the unsafe dev script is not on the box),
  but one environment-variable change from reachable.
- **`skip=` dropped tokens after a space.** `skip=power, destination` skipped only `power`, so an
  operator bisecting a rejected declaration would misattribute the next unrecoverable reject.
- **`media_library` declared `0x4C02` without `0x4C00`** — a Stop with no Start, the exact asymmetry
  iOS polices, leaving `0x4C01` unreachable.
- **Five host-app key gaps** (`appIcon.iconTransferId`, destination coordinates/address/source,
  `laneGuidance.laneStatus`, `mediaLibrary.revision`) — emitted by the box, read by nothing.
- **Stale comments in `features.rs` and `message.rs`** claiming `extended` was device-rejected and that
  iOS "has never named param 7". Both were true when written and were refuted within hours by later
  sessions.
  **Correction, 2026-07-29:** this entry was written before the fix was complete. Two of the comments
  survived in `message.rs` (the Extended-tier pin and the `rx-only` rationale); a later verification
  pass found the discrepancy between this document and the tree, and they were then removed.
- **Correction, 2026-08-01:** this entry originally claimed docs/ops/02_TESTING.md's grep string `key probe exhausted`
  "could never match" the emitted `EXHAUSTED`. That claim was wrong: docs/ops/02_TESTING.md (Negative checks list) quotes
  `key probe EXHAUSTED` (uppercase), which matches the string emitted in `crates/vendor/receiver/src/session.rs` verbatim.
  A separate lowercase message, `key probe exhausted with no match —
  closing the undecryptable connection`, exists in the same file; docs/ops/02_TESTING.md never quoted it, so
  there was no mismatch to fix.
- Stale md5s, test counts and line references across the docs.

---

### 3a. The RCS sink demotion — fixed, but not the way it was proposed

`datastream::send` dropped the sink on **any** write error, and `register` has exactly one call site
(`session.rs`, inside `if chan.is_none() && !probed`), which runs once per accepted RCS connection.
Nothing could re-register. The reader half kept working, so a single transient
`WouldBlock`/`TimedOut` (a full kernel send buffer during a 4K video burst on the same wireless link)
left the tunnel one-way for the rest of the session: every ACK, Identify step and subscribe
silently fell back to `POST /command`, which the phone does not route into its iAP2 stack. This is the
same silent-one-way shape as the original `'comm'`/`'cmnd'` blocker.

The reviewer's proposed fix (keep the sink on a transient error) is wrong.
`ControlChannel::encrypt_frame` calls `seal_one`, which advances the ChaCha write counter before the
write is attempted. Once a counter value is burned, those exact bytes are the only ones the peer can
decrypt at that position. "Keep the sink, drop this frame" leaves the phone permanently one frame
behind: a silently desynced channel, worse than the fallback it replaces.

Fix applied: **retry the already-encrypted bytes**. `write_all_retrying` loops on `write`,
tracking progress, tolerating `WouldBlock`/`TimedOut`/`Interrupted` for up to 6 s (3× the socket's own
write timeout). If the bytes cannot go out in that window, the socket is `shutdown`, so the phone sees
a clean close rather than a frame it can never parse.
Regression test `transient_write_stall_does_not_lose_bytes` drives a real socket pair with a slow
reader so the stall is a genuine kernel condition, and asserts every byte arrives in order.

---

### 4. Confirmed, deliberately not fixed

**Artwork duplicate-fragment corruption.** `Artwork::on_session2` accepts a duplicated fragment,
emits a corrupt JPEG and acknowledges Success. Two reviewers confirmed by execution — one captured the
emitted bytes: `artwork id=0x81 4 B = [ff, d8, ff, d8]`, two SOI markers, no EOI.

Not fixed, on the third reviewer's recommendation:

- The proposed fix was self-defeating. Clamping the append to the declared size makes the
  `len != size` rejection unreachable; the two halves cancel, and the result is "truncate and emit",
  not the intended "drop and don't acknowledge".
- Truncation salvages nothing: completion is evaluated after every fragment, so an over-length buffer
  only arises when the boundary-crossing fragment overshoots — the excess is inserted mid-stream, not
  appended after EOI. `&buf[..size]` is corrupt from the duplication point either way.
- The proven wireless path negotiates Zero-Ack and so cannot retransmit. All four transfers on record
  are byte-exact. When the bug fires, the difference is a garbled cover instead of a missing one; both
  self-heal on the next track.
- `len != size` is the only branch capable of dropping an image that renders today.

Applied instead: an explicit `[art] OVERLONG …` log line, so a capture shows the condition directly
instead of two numbers to compare. The root cause is in the link layer: `link::parse` has no
duplicate-sequence suppression, so under the retransmitting SYN profiles any re-sent frame is
re-dispatched. Artwork is the one payload where re-dispatch is not idempotent.

---

### 5. Refuted

- **"Short frames bypass authentication."** The `body_size >= 16` gate is a byte-faithful port of
  Apple's R14G17 `AirPlayReceiverSessionScreen.c`, nonce-advance placement included. Rejecting instead
  would deviate from the normative source. The worst case is ≤11 bounds-checked bytes reaching a
  decoder on a path `OCBM_FWD_ENC=1` makes unreachable.
- **"A peer that has never paired can reach the parser."** The dataPort listener does not exist until
  after pair-verify on the encrypted control channel.

---

### 6. Test suite gives false assurance in specific, named places

Verified by mutation — each change below left the whole suite green:

- `EMITTED_KEYS` is an allowlist, not a contract. The host reads 69 keys; the list covers 27. *(Corrected 2026-08-16: `EMITTED_KEYS` is now 36 and `MetadataWindow.swift` reads 76 distinct keys (77 on 2026-10-19, same grep); §9 records the additions. The finding — an allowlist is not a contract — stands.)* Renaming
  `currentRoadName` and `destinationName` in `route_guidance` blanks the Navigation pane and passes.
- `host_app_reads_every_emitted_key` scans the whole Swift file unscoped, so `("voiceOver","enabled")`
  is satisfied by an unrelated telephony display literal. It reports a contract as satisfied when it is not.
- ~~`proven_tier_reproduces_the_wired_and_tunnel_baselines` compares `SENT_MSG_IDS` to itself; appending
  `0x4157` to the wired floor (growth on a hardware-proven surface) passes all tests.~~ FIXED in §8:
  literal id lists plus an anchor to the captured 290-byte accepted Identify.
- ~~`datastream::outbound_message_type_is_cmnd_not_comm` asserts the constant against itself; changing
  `MSGTYPE_CMND` to `b"cmdn"` passes, reinstating the exact shipped blocker.~~ FIXED in §8: the expected
  value is reconstructed from the two ARM64 immediates quoted in the module docs, so falsifying it
  means editing quoted disassembly.
- `skip_list_narrows_the_declaration` never calls `active()` or `file_setting()`; it asserts that
  `Iterator::filter` works. The field lever it nominally covers has no real coverage.
- `stream.rs` encrypt/decrypt are exact inverses tested only for determinism, so the HKDF salt, the
  info labels and the nonce layout are all unpinned.

---

### 7. Outside the review's scope, for the owner

*(Scope, 2026-10-28: this describes the stock-derived CCPA rootfs. The separate `baseline/` image differs:
its telnetd is rescue-only and bound to the NCM address, and dropbear accepts a key or a documented dev
password; see `baseline/README.md`.)* The box's AP uses the default PSK `12345678` in `/etc/hostapd.conf`, with no AP isolation and no
`iptables` binary present. Busybox `telnetd` listens on `:23` with no authentication, alongside
dropbear with a blank root password. Anyone positioned to reach a session's dataPort already has an
unauthenticated root shell.


---

### 8. Follow-up pass, 2026-07-29 — six proposals verified, three refuted

> **The `/tmp/carplay_metadata` lever is not the canonical control.** Per docs/carplay/04_CAPABILITIES_AND_CONFIG.md the levers are
> interim, box-side scaffolding. App-pushed config landed 2026-08-10 in `f3fa61d`
> (`iap2-core/src/config.rs`) for the metadata `tier` and `skip` list only (`config.rs:112-118`);
> the other levers remain box-side (as of 2026-10-19). (superseded: `config.rs` also parses app-pushed
> `iapConfig.vehicleInfo`/`vehicleStatus` (C-1/C-2, `11ccbbf`/`d1190e5`, 2026-08-10), and since C-3 the wired
> Identify's param 20 comes from that config; see docs/carplay/04_CAPABILITIES_AND_CONFIG.md workstream C.) The app validates before pushing, which
> removes the orphaned-rider hazard class documented in "The live hazard" below. The verified/refuted
> proposals and the landed fixes stand. Full reasoning:
> [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-48-1`.

Each proposed fix went to a dedicated verifier, instructed that a refutation was an equally valid
result. Outcome: one survived intact, two were confirmed with material improvements, three were
wrong (two of those would have made things worse).

#### Landed

| # | Change | Notes |
|---|---|---|
| 1 | `Trigger` enum replaces `start`/`stop`/`extra_sent` | `stop: None` is now unwritable; the exception must be spelled `UnpairedStart { device_evidence }` |
| 2 | `active()` drops riders whose owner was skipped | closes a LIVE hazard, below |
| 3 | Policy + skip list resolved ONCE per process | the Identify and the subscribes can no longer disagree |
| 4 | `av_streams` keyed on `(type, channelID)` | `channelID`, not `streamID` — the latter is fresh per SETUP and would break re-SETUP superseding |
| 5 | Phase-1 SETUP made idempotent | matches `_ControlSetup`'s `controlSetup` guard; subsumes the Arc fix |
| 6 | Catalog-derived Start/Stop enforcement | derives the Stop from `spec::name_of`, so a WRONG Stop is caught too |
| 7 | `mfi_retry` no longer retries a lock timeout | `MfiError::LockBusy` vs `Chip`; 30 s → 10 s |
| 8 | `sign` poll bounded by wall clock | `for _ in 0..200` was ~7.1 s under NAK, not the ~2.1 s its comment claimed |
| 9 | `ocbmd` now takes the MFi lock | it was the fifth chip user and took none at all |
| 10 | Event capture truncates per session | NOT gated — see below |
| 11 | Test hardening | `'cmnd'` derived from the disassembly immediates; params 6/7 anchored to the captured 290-byte Identify; `REQUIRED_IDENT_PARAMS` pinned |
| 12 | `tools/run_tests.sh` | the root `cargo test` never ran most of this project's tests |

#### The live hazard

`lane_guidance` declares `0x5204` in param 7 but has no subscribe — it rides `route_guidance`, a
dependency recorded only in a comment. `echo "extended skip=route_guidance" > /tmp/carplay_metadata`
therefore declared an update whose trigger was absent from param 6: exactly
`OptionalMsgNotValidWithoutRequiredMsgs`, an unrecoverable `0x1D03`, produced by the lever an
operator uses to narrow a failing declaration, and attributed to the wrong feature.
`Trigger::RidesOn` makes the dependency real and `active()` now drops orphaned riders.

#### Refuted, and why it matters that they were

- **Gating the event capture.** A 4 MiB cap exists; the file is 224 bytes over a full session
  because the event channel receives almost nothing inbound; and `docs/wireless/00_WIRELESS_CARPLAY.md` instructs the
  operator that it needs no env var. The severity claim was wrong by three to four orders of
  magnitude, and the fix would have broken two documented procedures and conflated two wire formats.
  Truncate-per-session was applied instead; it also automates a step `docs/wireless/00_WIRELESS_CARPLAY.md` does by hand.
- **Hoisting the MFi lock outside the retry loop.** The real worst case is ~51 s, not 30 s. The
  proposal delivers ~31 s while converting ~21 s of lock-*wait* into lock-*held* time, breaking the
  invariant the 10 s ceilings were sized against and spuriously failing `carplayd`'s own
  `LocalMfiSigner`, so no session starts. It also cannot be written: `MfiLock` is private and
  `receiver` is `#![forbid(unsafe_code)]`.
- **Deferring the `stream_flag` fix.** The reachability argument held, the cost argument did not:
  `session.rs` has an in-file `mod tests` with `AvSession::new()`, so the two-channel case is a plain
  unit test, and on every path any capture shows the change is an identity transform.

#### Still open

- The structural fix for multi-second blocking I2C under `SESSION`: compute the action, drop the
  guard, run the MFi op, re-acquire, re-validate. Needs session re-validation logic on the path where
  every session lives or dies — a separate, separately-tested change.
- The event capture watches the `POST /command` carrier, which docs/carplay/05_METADATA_AND_CONTROLS.md refuted. It monitors a channel
  now proven silent; moving it to the DataStream path is a product decision.
- `docs/carplay/05_METADATA_AND_CONTROLS.md` §5.1 and §5.6 claimed the declaration rules were "structural in `features.rs`". Rules 1
  and 2 now are. Rule 3 is asserted by test. Rule 4 (consent) is not representable as a protocol
  invariant and remains unencoded.


---

### 9. Second pass, 2026-07-29 evening — six verifiers on the pending changes

Three of the four pending changes were verified correct; each verifier also found a real defect.

| Change | Verdict | What the verifier caught |
|---|---|---|
| Unify the two `:9004` writers | CORRECT, framing byte-identical, no deadlock | `reset_sink()` at teardown rested on a false premise — ocbmd's producer slot is CONNECTION-lifetime, not session-lifetime, so a held socket stays valid and the forced reconnect could discard an unread frame tail. Removed. Three comments in `session.rs` still described `META_SINK` carrying command plists on the control thread; corrected. |
| `callListStatus` scalars | CORRECT — ids 0/2/5/7 verified against Apple's dump, disjoint from the group ids, all three captured bodies decode as expected | `EMITTED_KEYS` — the cross-language contract that exists to fail on a rename — had no entries for `callListStatus`, `recentCall` or `favorite`. They worked by coincidence. Added, which immediately exposed that the emitter half never exercised `list_update` at all. |
| Host app | Compiles, main-actor isolation compiler-proven under Swift 6 | The `(first)` marker was not visible: `os_log`'s `.auto` privacy is public for scalars but private for strings, so the unannotated ternary rendered as `<private>` and stamped that onto every sampled line. Also, routing status into `favorites` inflated the badge (5 for one favorite) and permanently suppressed the absence note. Split into its own `callLists` dict, rendered in both panes. |
| Docs vs code | — | docs/ops/05_AUDITS.md §3 claimed a fix that had not landed; docs/ops/02_TESTING.md carried two grep strings that can never match (see the 2026-08-01 correction in §3); docs/carplay/05_METADATA_AND_CONTROLS.md §5.6 overclaimed "structural" for all four rules; the "read at Identify time" lever description was wrong after policy caching. All corrected above. |

#### The seam-eviction bug, recorded

`session.rs` opened a SECOND TCP connection to `127.0.0.1:9004` for inbound `/command` plists while
`metadata.rs` held its own. ocbmd keeps one producer per channel
(`av_conns.retain(|(_, c)| *c != ch)`), so the two connections inside the same `carplayd` process
mutually evicted each other — every command plist killed the JSON sink and vice versa. Observed live
on 2026-07-29 as three `[meta] seam write failed — reconnecting` cycles, each exactly three
`modesChanged` forwards after the previous reconnect. The JSON side logged its losses; the command
side discarded `forward_to_sink`'s return, so its drops were silent. Both now share one connection.

Accepted trade-off, now documented in the code: the RTSP control thread is coupled to the metadata
plane through that one mutex, so a control command can wait behind an artwork write. Bounded at two
contending threads; the alternative is certain, observed loss.

#### `0x5204` confirmed via `RidesOn`

The 2026-07-29 session delivered `0x5204 LaneGuidanceInformation` x12 alongside `0x5201` x574 — the
first live confirmation that a subscribe-less `Trigger::RidesOn` feature receives data. Lane guidance
has no `Start*` of its own; it is declared in param 7 and rides `route_guidance`'s subscribe.

**Corrected 2026-10-19: the x12 / x574 counts are UNVERIFIED (no archived evidence).** The paragraph
above is a recorded claim, not a checkable fact. No file in
`docs/ops/captures/` contains a `0x5204` record (`rg -c '5204|LaneGuidance' docs/ops/captures` → only
`2026-07-25_SUCCESS_metadata_declaration_accepted.txt:22`, which shows `lane_guidance` in the
ACCEPTED DECLARATION, not data received). Archived and checkable: `0x5201`/`0x5202` RX in
`2026-07-24_iap2d_wired_metadata_session.log` (wired). The code design (`features.rs:496-499`,
`Trigger::RidesOn("route_guidance")`) is verified; the "first live confirmation" heading is not. The
Identify still declares param 30 with subs 0/1 only (`message.rs:821-829`), unchanged. App-pushed subs 2-8:
docs/carplay/04_CAPABILITIES_AND_CONFIG.md §2a.

**Update 2026-10-19 (live session, ledger `R-49-10`, `R-49-9`):** on the tunnel arm at tier `extended`, with Identify param 30 still
subs 0/1 only (no sub 8), `0x5204` WAS delivered (9 and 16 messages in two bursts; the macOS Lanes card populated). Live-observed,
**not archived** (no raw capture filed; route data kept out of the repo): the heading's "confirmed" rests on this one
unarchived observation. The x12 / x574 counts above remain UNVERIFIED (no archived evidence).
In the same session ExitInfo (`0x5202` id 13) was VERIFIED gated by `0x5200` selector 3: with selectors 1,2 only the `0x5202`
burst carried ids 0..11; after adding selector 3 the app's Exit Info (raw) card showed `exitInfo: Exit 9` on a Change Highway
Right maneuver (one route, one exit; id 13 as raw wire bytes UNVERIFIED on this OCBM box — the iPhone-side capture dropped the burst frames; seen as raw wire bytes on a stock CPC200 with patched ARMiPhoneIAP2 v6, ledger `R-49-13`, also unarchived).
Maneuvers were not linked to lane records on the wire (no id 12 although 5 lane records arrived).

---

## HISTORICAL — first code audit

<!-- absorbed: ../ops/05_AUDITS.md -->

Read-only audit of ALL Rust + Swift code (18.5k lines) by 12 agents, one per non-overlapping unit.
Every finding is grounded in file:line and marked **CONFIRMED** (traced, certain) or **SUSPECTED**
(needs a further check / unreachable-today). Nothing was modified.

Roll-up: **Critical 0 · High 5 · Medium ~13 · Low ~35 · plus large dead-code inventory.**
No memory-safety defect (no leak, double-free, data race) survived verification. No panic-on-untrusted
-input found. All crypto/counter/framing paths (incl. the recent nav-gate edits) verified CORRECT.

---

### HIGH

> Path note (2026-10-28): citations in this section named files without their directory and with the line
> numbers of the 2026-07 tree. Full paths used below: `box/ocbmd/src/main.rs`, `box/carplayd/src/main.rs`,
> `crates/vendor/receiver/src/{session,uplink}.rs`, `crates/vendor/iap2-core/src/metadata.rs`,
> `host/MacHost/carlink_macOS/{App,USB}/...`. Line numbers are historical; find the code by symbol.

#### H1 — Video cut-out ROOT CAUSE: shared A/V queue couples the streams  `box/ocbmd/src/main.rs` (read-gate on `out_av`) [CONFIRMED coupling / SUSPECTED exact-fps]
The read-gate `if matches!(ch, CH_VIDEO|CH_ALT_VIDEO) && !out_av.is_empty() { continue }` keys on a
**single shared FIFO** (`out_av`) carrying CH_VIDEO + CH_ALT_VIDEO + CH_MEDIA_AUDIO + CH_ALT_AUDIO.
So the main 4K video seam is not read whenever ANY byte from the cluster or audio is still queued. The
low-bitrate cluster (:9005) + audio keep `out_av` almost continuously non-empty → 4K starves (~2fps,
8s stalls). Backpressure was designed for audio-vs-video, never video-vs-video. This is the live
"video cuts in and out" bug. Fix: per-stream queues + per-stream gates + fair drain. Compounded by
**M-a** below (`:1077` av_conns index-shift can misroute bytes onto the wrong channel during :9005
reconnects the toggle triggers).

#### H2 — `setupDevice` has no re-entry guard  `host/MacHost/carlink_macOS/App/AppDelegate.swift` (`setupDevice`) [SUSPECTED]
Overwrites transport/decoders/client/bridge/coordinator with no `endSession()` first. Normal flows are
serialized (detach precedes attach), but a duplicate `usbDeviceDidConnect` would abandon the previous
`OCBMClient` (its bulk-read loop still running) → leak + two clients on the USB pipe.

#### H3–H5 — Three entire subsystems are DEAD (never instantiated) [all CONFIRMED]
- **MicCapture.swift** — Siri/phone **mic uplink never runs**. `micCapture` is only ever `nil`;
  `onPCMData` never assigned. On Siri/call the mic never opens → phone never hears the user.
- **NowPlayingManager.swift** — no Control Center / `MPNowPlayingInfoCenter` / media-key handling.
- **CallManager.swift** — no incoming-call notifications / Accept-Reject / caller-ID / call-duration.
These are the legacy carlink-USB path, superseded by OCBM + MetadataStore. Flagged HIGH for magnitude
(whole advertised subsystems inert), not memory-safety. **Decision needed: retire, or re-wire.**
(Live call state IS shown in the MetadataStore Phone pane; Now-Playing is not surfaced.)

---

### MEDIUM

- **M-a** `box/ocbmd/src/main.rs` (`av_conns`) [CONFIRMED shift] — `av_conns.retain()+push()` during the same
  dispatch pass shifts pre-captured `AvConn(idx)` → same-wake re-accept can frame one stream's bytes
  onto the wrong OCBM channel (e.g. 4K bytes as CH_ALT_VIDEO). Overlaps the :9005 reconnect path.
- **M-b** `box/ocbmd/src/main.rs` (`drain_q`) [CONFIRMED] — `drain_q` uses `q.drain(0..w)` (O(n) front-shift) → O(n²)
  draining a 4K-frame `out_av` on the ARM box. (rx path was fixed with a cursor; tx wasn't.)
- **M-c** `box/carplayd/src/main.rs` (`CARPLAY_ALT_W/H` handling) [CONFIRMED] — `CARPLAY_ALT_W/H` set but **never cleared** on any
  path (else/parse-fail/no-config). Stale cluster dims from a prior connection leak into the next →
  wrong cluster resolution advertised to iOS.
- **M-d** `AppDelegate.swift` [CONFIRMED] — **window-title state machine broken** ("stuck at
  Disconnected"): only the dead `adapterDidDetectPhoneType` sets the phone-type title, so over OCBM it
  never advances; a replug leaves "CarLink — Disconnected". Live user-visible bug.
- **M-e** `crates/vendor/receiver/src/session.rs` (type-111 SETUP) [SUSPECTED] — the type-111 default-OFF **`stopUI` is a no-op at initial
  SETUP** (EVENT channel isn't wired until RECORD, which runs after SETUP) → returns false, never sent.
  iOS keeps encoding the cluster; only the box `nav_forward()` gate drops the frames. Comment claiming
  "iOS sends no frames" is wrong/misleading. (Confirms stopUI never stopped the encoder.)
- **M-f** `host/MacHost/carlink_macOS/App/SettingsWindow.swift` (`save()`) [CONFIRMED] — `nightMode` + `rightHandDrive` **not persisted**
  in `save()`; revert to false on next launch (silent data loss). Bounded today (box doesn't parse them).
- **M-g** `host/MacHost/carlink_macOS/App/MetadataWindow.swift` (`MetadataStore`) [CONFIRMED] — `MetadataStore.resetSession()` **never called**;
  `AppDelegate.resetSession` doesn't clear the store → stale metadata/artwork across a session reset.
- **M-h** `CallManager.handleCallStatusJSON` [CONFIRMED] — doubly unreachable (`onCallStatus` never
  assigned + no external caller). (Moot while CallManager is dead — H5.)
- **M-i** `host/MacHost/carlink_macOS/App/CarPlayView.swift` (AA crop-mode touch mapping) [CONFIRMED] — **Android-Auto** crop-mode vertical touch mapping
  ignores the symmetric top crop (taps land too high, error grows toward the bottom). AA-only; the
  primary CarPlay touch path is correct.
- **M-j** `ProtocolSessionRecorder.swift` [CONFIRMED] — the binary session recorder is **never armed**
  in the shipping app (start/stopRecording only in tests). Dormant infra.
- **M-k** `crates/vendor/receiver/src/uplink.rs` (PCM RTP timestamp) [SUSPECTED] — stereo PCM uplink RTP timestamp advances 2× too fast
  (interleaved count instead of samples-per-channel). Unreachable today (voice uplink is mono).

---

### LOW — behavioral / robustness (selected; ~15 total)
- `box/carplayd/src/main.rs` — `NAV_FORWARD` not reset on session teardown → a `CMD_NAV_START` then disconnect
  leaves the next session forwarding the cluster from the start [CONFIRMED]. `INPUT_NAV` sent to uid-3
  unconditionally regardless of `CARPLAY_DPAD` → silent no-op when D-pad off [CONFIRMED]. Media-btn
  index not range-validated [CONFIRMED].
- `box/ocbmd/src/main.rs` — `av_backpressured` set once never reset; `forward_input` claims non-blocking but
  the socket is blocking (can stall the poll loop); `CT_SRC` srcbench blocks the loop up to 30s; `eth`
  AF_PACKET socket / CH_IP `conns` leak across sessions [all CONFIRMED].
- `crates/vendor/iap2-core/src/metadata.rs` — RouteGuidance param id 24 mislabeled (maps ArrivalBatteryLevel to
  "destTimeZoneOffsetMin"; real tz offset is id 21, never parsed) [CONFIRMED].
- `host/MacHost/carlink_macOS/App/MetadataWindow.swift` — array-index by a negative JSON value would trap (box-generated
  feed, low risk) [SUSPECTED]. Metadata deltas hop to main via fresh unstructured Tasks → possible
  out-of-order apply across chunks [SUSPECTED].
- `host/MacHost/carlink_macOS/USB/USBTransport.swift` — idle-timeout path doesn't reset `consecutiveErrors` (disconnect slightly
  eager) [CONFIRMED]. `FileLogger` — no in-session size/rotation cap [CONFIRMED].
- Validator disagreement `vehicle_config` vs `info.rs` on OOB insets (feature flips on but emits
  full-bleed) [SUSPECTED]. `net.rs:37` pre-A/V idle tears down after one read-timeout [SUSPECTED].

### LOW — DEAD CODE inventory (all CONFIRMED unless noted)
**Whole files / subsystems dead (legacy carlink-USB, superseded by OCBM):**
`AdapterProtocol.swift`, `MessageParser.swift`, `MessageSerializer.swift` (+ its view/safe-area +
naviScreenInfo binary builders), `SessionTokenDecryptor` (only the dead adapter calls it),
`NavWindowController`+`NavVideoView` (~145 lines, removed 0x2C feature), `MicCapture`,
`NowPlayingManager`, `CallManager`, the whole `AdapterProtocolDelegate` extension in AppDelegate
(~200 lines) + orphaned helpers (`resetProjectionState`, `hotAdapter`/hot-ref fast path, `VoiceMode`),
`AppDelegate.vehicleConfigYAML(width:height:)` (old hardcoded template, has a wrong `enablesDPad` key).

**Dead symbols/fields:** `send_take_main_audio` (events.rs); ocbm-proto consts `MBTN_*`/`ACODEC_*`/
`ATYPE_*` (14, values hand-duplicated → drift risk); `OCBM.sevHostGone`, `cmdRequestUI`,
`cmdRequestSiri` (OCBMFraming); `videoCounter`/`altVideoCounter`, `altVideoOK`/`altVideoFail`,
`OCBMAudioStreamFormat.bits` (OCBMAVDecrypt, write-only); `FieldInfo["name"]`/`["altResolution"]`
(SettingsWindow, never rendered); `NavSnapshot.etaEpoch`, `Maneuver.maneuverType`,
`MediaMetadata.MediaAPPName` (MetadataWindow/NowPlaying); vehicle_config `HidConfig.knob_support`,
`AltVideoStream.max_fps`, `ViewAreaEntry.view_area`/`AreaRect` (parsed but never applied); stream.rs
non-`_aad` crypto + `RtpHeader` (test-only); iap2d `group()` (test-only); Communications 0x4158 + List
0x4171 subscribe/parse paths (*corrected 2026-10-19: NOT unreachable — the ids are absent from the
static `RCV_MSG_IDS` (`message.rs:148`), but `communications` and `call_history` are `Tier::Extended`
features (`features.rs:455-468`) and `message.rs:564` unions `received_ids()` into param 7, so they are
declared/subscribed at tier `extended`/`all`; unreachable only at the default `proven` tier*).

**Stale comments (code correct):** ocbm-proto `INPUT_MEDIA_BTN` (claims no 3rd HID device; there is a
uid-3 D-pad); ControlsWindow header (nav on uid2 → actually uid3); CH_METADATA comments
(META_CMD-only → actually 3 markers); `events.rs` setLimitedUI doc misattached to NAV_FORWARD.

---

### VERIFIED CORRECT (checked because flagged; no defect)
- The recent **crypto/counter/nav-gate** change: `enc_seq` stays 1:1 with the iPhone per-VideoFrame
  nonce across the gated span; host resyncs on resume via SEAM_MAGIC + fresh keyframe. (Both the box
  and host agents confirmed independently.)
- The **safe-area/viewAreas** change: `view_areas` validation ⊆ panel + fallback; `safe_area_inset`
  full-frame-vs-inset; `apply` ordering; caller env-lever wiring. 27 receiver tests pass.
- The Settings **YAML `va()` nesting** for BOTH main + alt streams (the prior scalar-fold bug is fixed);
  **forceCustom** resolution state machine; reentrancy guard; **every ControlsBridge opcode**.
- iAP2 parsing is uniformly **bounds-checked** (no untrusted-input panic). IOKit/USB lifecycle balanced
  (no leak/double-release). Audio engine graph single-threaded; ducking generation/deadline correct.
- OCBM framing constants match ocbm-proto end-to-end; dual-lane (main/alt) fully separated.

---

### FIXES APPLIED (2026-07-12, post-audit)

All box daemons cross-build clean (0 warnings); receiver 25 + ocbm-proto 9 + iap2d 5 + ocbmd 2 tests
pass; Swift app builds. Fixes, grounded in the audit:

**Video root cause + ocbmd (H1, M-a, M-b, LOW):**
- Split the shared `out_av` FIFO into per-stream queues (`out_video`/`out_alt_video`/`out_audio`) with a
  new cursor-based `OutQueue` (no O(n²) front-shift). Read-gate now keys each video seam on ITS OWN
  backlog, audio never gated + drained first. → the cluster can no longer starve the main 4K stream.
- Deferred `av_conns` accept to after the dispatch pass (no mid-pass index shift → no misrouting).
- `av_backpressured` now resets on recovery; `eth` socket closed on session teardown.

**carplayd / receiver (M-c, M-e, LOWs):**
- `CARPLAY_ALT_W/H` cleared on every config path (no stale cluster dims).
- `NAV_FORWARD` reset in `events::clear()` (no cross-session cluster-forward leak).
- `INPUT_NAV` gated on `CARPLAY_DPAD`; `INPUT_MEDIA_BTN` index range-checked (1..=5).
- Removed the misleading no-op `stopUI` at type-111 SETUP (the box forward-gate is the real mechanism).
- `clear_sinks` now resets `META_SINK`; `setLimitedUI` doc de-tangled from `NAV_FORWARD`.
- Removed dead `send_take_main_audio`; `iap2d::group()` is now `#[cfg(test)]`.
- `metadata.rs`: fixed RouteGuidance param IDs — id 24 = `arrivalBatteryLevel` (was mislabeled), added
  id 21 = signed `destTimeZoneOffsetMin`.
- Corrected stale/misleading `ocbm-proto` comments (INPUT_MEDIA_BTN 3rd-HID-device claim; CMD_REQUEST_UI).

**Swift host (H2, M-d, M-f, M-g, M-i, LOWs):**
- `setupDevice` re-entry guard (ends a live session before re-setup — no leaked OCBMClient).
- Window title driven by the live OCBM streaming signal (fixes "stuck at Disconnected"); `h264Decoder`
  now nil'd on teardown (symmetric).
- `endSession` clears `MetadataStore` (no stale metadata across a session reset).
- `nightMode`/`rightHandDrive` now persisted in `save()`.
- Android-Auto crop-mode touch mapping unified with the standard path (accounts for the crop offset).
- Negative-index guards on media/call/direction label lookups.
- USBTransport resets the error streak on idle timeouts; AltVideoWindow idle timer stops while hidden.
- Removed dead `NavWindowController`/`NavVideoView` (145 lines), `vehicleConfigYAML`, the dead
  `cmdRequestUI`/`cmdRequestSiri` host constants; fixed stale ControlsWindow / CH_METADATA-adjacent /
  SettingsWindow (`altResolution` key now wired, dead `name` key removed) comments.

**DEFERRED — pending decisions/hardware:**
- **Legacy AdapterProtocol subsystem** (`AdapterProtocol.swift`, `MessageParser.swift`,
  `MessageSerializer.swift`, the `AdapterProtocolDelegate` extension + `adapter`/hot-ref properties):
  ~600 lines of confirmed-dead but deeply-interconnected code. Removal is behaviorally safe (dead) but
  large; recommend a dedicated pass.
- **MicCapture / NowPlayingManager / CallManager** (H3–H5): dead, but they are features (Siri mic
  uplink, Control Center, call notifications). **Retire (delete) or re-wire?** Owner decision.
- **Box deploy of the video fix**: staged (`ocbmd a2a770c8`, `carplayd e7ae805`) but NOT deployed; the
  UART serial adapter was disconnected mid-session. Deploy + on-hardware video-stability test pending.
  *(Historical, predates Rule #1: a two-binary UART push is a manual development transfer, only with the
  owner's direct authorization, not an install/update. A unit with hand-copied parts is INCOMPLETE and
  must not be distributed; ship any fix by installing the complete set with `tools/ocbm_install.sh` /
  `tools/ocbm_overlay.sh`.)*
- Minor: FileLogger in-session size rotation; stereo-PCM uplink timestamp (unreachable today);
  OCBMAVDecrypt write-only `videoCounter`/`altVideoCounter`/`bits` fields.
