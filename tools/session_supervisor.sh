#!/bin/sh
# session_supervisor.sh — docs/carplay/02_SESSION_LIFECYCLE.md lifecycle state-machine ACTOR (box side). Launched at boot by
# ocbm_boot.sh and then IDLE-WAITS: post-boot the box does nothing to the phone until a HOST APP
# commands it. It reads ocbmd's presence signal /tmp/host_present and:
#
#   host PRESENT (1) -> go projection-ready + ARM:
#        projection_up.sh (iAP2 handshake -> Identified, if not already) THEN carplayd (which now
#        carries mDNS discovery in-process; the separate rx-connect binary was merged into it 2026-09-08).
#   host GONE   (0) -> TEARDOWN: kill carplayd -> HOLDING PATTERN (iap2d stays up).
#
# ocbmd supplies the one grace before it ever moves the flag: HEARTBEAT_GRACE=10s (beat loss), in
# box/ocbmd/src/main.rs; a blip inside it never reaches here. A clean CT_STOP gets NO grace (changed
# 2026-09-03, was STOP_GRACE=5s) — it drops the flag at once so this loop runs a full teardown. Since
# we sample at 1 Hz and act on EDGES, ocbmd holds that 0 for REARM_HOLD=2s before honouring a
# re-SUBSCRIBE, so a quit->relaunch inside one tick cannot hide the GONE edge from us.
# NOTE: this file defines no heartbeat constant of its own — it is edge-triggered on the flag.
#
# P0 lifecycle hardening (docs/carplay/02_SESSION_LIFECYCLE.md,§2 — tasks #22,#23): the supervisor no longer treats "carplayd
# process alive" as healthy. It derives a real HEALTH signal from establishment milestones in
# carplayd.log (pair-verify OK -> RECORD = Apple's "session established" edge), publishes it to
# /tmp/session_healthy, and tracks STUCK counters (establishment stalls + presence flaps) that SURVIVE
# teardown and reset only after a session has been confirmed-established for a hold period. This closes
# the docs/carplay/02_SESSION_LIFECYCLE.md stall, where "ARMED + carplayd-alive" masked a session that never streamed and the one
# counter was wiped by teardown() on every GONE edge. The phone_reset escalation LADDER that ACTS on
# health=STUCK lands in task #24; here we detect, publish, bound the retry, and log the verdict.
#
# BENCH LEVER (2026-09-03): if /tmp/carplay_btmon exists (or CARPLAY_BTMON=1) AND `btmon` is on
# PATH, wireless_up() starts `btmon` for the wireless session's HCI traffic, prefixed "[btmon] "
# into /tmp/box.log, and wireless_down() kills it at teardown. Opt-in and harmless when btmon is
# absent (unknown on the CCPA rootfs) -- see btmon_start()/the "[b]tmon" pkill lines.
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin:$PATH

# S2 singleton guard: mirrors the mkdir test-and-set + PID-liveness reclaim idiom in
# boards/ccpa-imx6ul/rootfs/script/radio_hal.sh:84-99 (lock_take), so a second supervisor invocation (e.g. a
# stray manual relaunch) never runs concurrently with a live one and races it over /tmp state.
_sup_lock=/tmp/.sup_lock
while ! mkdir "$_sup_lock" 2>/dev/null; do
  _sup_holder=$(cat "$_sup_lock/pid" 2>/dev/null)
  if [ -n "$_sup_holder" ] && [ ! -d "/proc/$_sup_holder" ]; then
    rm -rf "$_sup_lock"; continue
  fi
  echo "[supervisor] already running pid=${_sup_holder:-unknown} — exiting" >> /tmp/box.log
  exit 0
done
echo $$ > "$_sup_lock/pid" 2>/dev/null
trap 'rm -rf "$_sup_lock" 2>/dev/null' EXIT
trap 'rm -rf "$_sup_lock" 2>/dev/null; trap - EXIT; exit 143' INT TERM HUP

FLAG=${FLAG:-/tmp/host_present}
AL=/tmp/carplayd.log
HEALTHY=/tmp/session_healthy
STATE=/tmp/carplay_state          # canonical one-glance lifecycle verdict (task #26)
RING=/tmp/lifecycle.ndjson        # per-transition history ring, uptime-stamped (task #30)
PEER_PENDING=/tmp/peer_pending    # deferred peer-store mutation to apply at the idle boundary (#25)

# --- tunables (seconds / counts). Milestone-aware and deliberately generous so a slow cold pair-setup
# (the human "Allow CarPlay" tap can take tens of seconds, BEFORE pairing) is never falsely torn down.
# The fast presence-flap detector (below) catches the docs/carplay/02_SESSION_LIFECYCLE.md signature quickly regardless. See docs/carplay/02_SESSION_LIFECYCLE.md
# guardrail. Values are unvalidated against measured hardware latency — tune on the box.
ESTAB_CONNECT_GRACE=90   # ARMED -> must reach pair-verify within this (covers the human Allow tap)
ESTAB_STREAM_GRACE=30    # after pair-verify -> must reach RECORD within this (RECORD follows quickly)
CONFIRM_HOLD=15          # a session must stay established this long before STUCK counters are cleared
FLAP_N=5                 # presence 0->1 edges ...
FLAP_WINDOW=20           # ... within this window => flapping (the docs/carplay/02_SESSION_LIFECYCLE.md signature)
STALE_FLAG_N=3           # consecutive ticks (≈s) a "wireless" transport flag may persist with NO
                         # btd AND no carplayd alive before the stale-flag watchdog clears
                         # it (dual-transport self-heal of a crashed/SIGKILLed wireless session)
# escalation ladder (task #24 / docs/carplay/02_SESSION_LIFECYCLE.md):
L1_AT=2                  # establishment stalls before the first phone_reset (L1)
L1_MAX=2                 # max L1 (phone_reset) attempts before escalating to L2
L2_AT=4                  # establishment stalls that force L2 regardless of L1 count
L2_MAX=2                 # max L2 (full daemon restart) before parking IDLE (L3 reboot = task #28)
PROJ_AT=3                # consecutive projection bring-up failures before escalating to L1 (phone_reset)
L3_MAX_REBOOTS=3         # consecutive L3 reboots without a good session before parking (persistent budget)
REBOOT_BUDGET=/etc/ccpa_reboot_count   # persists across reboots (jffs2); a plain count, no RTC needed

armed=0
fails=0                  # consecutive carplayd-death re-ARMs, for backoff
proj_fails=0             # consecutive projection_up.sh failures (pre-ARM), for the #24 ladder fix
backoff_until=0          # epoch(uptime) seconds; while now < this, do not re-ARM
tick=0
stale_flag_ticks=0      # consecutive ticks the transport flag looked orphaned (stale-flag watchdog, C)
last_p=""               # previous DEFINITE presence read, for 0->1 edge detection

# per-session establishment state (reset on ARM / TEARDOWN)
saw_paired=0
saw_record=0
healthy=0
estab_deadline=0
established_since=0

# cross-session STUCK state — INTENTIONALLY survives teardown(); reset only on a confirmed-established
# session (docs/carplay/02_SESSION_LIFECYCLE.md; fixes the teardown() counter-wipe that made the docs/carplay/02_SESSION_LIFECYCLE.md flap uncountable).
stuck=0
stuck_fails=0
edge_ts=""              # space-list of recent present 0->1 edge timestamps (uptime secs)
edge_count=0
l1_tries=0             # phone_reset (L1) attempts this stuck episode
l2_tries=0             # full-daemon-restart (L2) attempts this stuck episode
stuck_reason=""        # last STUCK reason string, surfaced in /tmp/carplay_state
last_state=""          # signature of the last /tmp/carplay_state write (change-detection)
last_phase=""          # last published phase, for the transition ring (#30)

now() { cut -d. -f1 /proc/uptime; }

PHONE_FLAG=/tmp/phone_present     # phone-on-bus signal for ocbmd -> host SEV_PHONE_* (2026-07-12)
phone_flag_state=""
phone_waiting=0

# Is a GENUINE wired iPhone physically enumerated on the USB bus right now — Apple VID 05ac, NORMAL mode
# (before any role switch)? This is the raw bus probe projection_up.sh relies on (projection_up.sh:24),
# expressed against sysfs (the same 05ac idVendor match phone_on_bus has always used), and it is
# INDEPENDENT of /tmp/carplay_transport — so the preempt can see a real cable even while a stale flag
# still says "wireless". A wireless phone is on Wi-Fi and never on this bus, so this is ALWAYS false for a
# wireless-only session (the safety property preempt_wireless_for_wired relies on). Note: once a phone
# role-switches into projection it stops enumerating as 05ac (projection_up.sh:17), so this matches a
# FRESHLY-plugged cable — exactly the preempt trigger — not an already-projected wired session.
wired_iphone_on_usb() {
  grep -q 05ac /sys/bus/usb/devices/*/idVendor 2>/dev/null
}

# Is a non-Apple phone (an Android Auto candidate) on the host-facing bus? Any USB idVendor that is
# neither Apple (05ac) nor a Linux-Foundation root hub/controller (1d6b) — this covers a normal-mode
# Android phone AND its post-AOAP accessory re-enumeration (0x18d1:0x2d0x), so it stays true across the
# switch. Mirrors box_common::phone::classify; the DEFINITIVE Android-Auto test is aa-bridge's AOAP
# getProtocol probe, so this only has to be a cheap selection hint (docs/androidauto/02_ARBITRATION.md).
android_phone_on_bus() {
  for _v in /sys/bus/usb/devices/*/idVendor; do
    [ -f "$_v" ] || continue
    case "$(cat "$_v" 2>/dev/null)" in
      05ac | 1d6b | "") continue ;;
    esac
    # A HUB is not a phone. bDeviceClass 0x09 is mandatory in every hub's device descriptor
    # (USB 2.0 §11.23.1) and is never used by a phone — Apple, Android normal mode and AOAP
    # accessories are all per-interface (0x00). Without this an external hub (or a dashcam, or a card
    # reader) reads as an Android Auto candidate, which launches a bridge that AOAP-probes it forever
    # and suppresses wireless CarPlay for anyone using one. Mirrors box_common::phone::classify_dev.
    case "$(cat "${_v%/idVendor}/bDeviceClass" 2>/dev/null)" in
      09 | 9) continue ;;
    esac
    return 0
  done
  return 1
}

# Is an iPhone attached to the phone-facing port? TWO modes (the role switch flips them):
#   normal mode  — the iPhone is a 05ac USB DEVICE on the box's host controller (sysfs idVendor);
#   projected    — after the 0x51 role switch the iPhone is the USB HOST and the box is a gadget,
#                  so it VANISHES from the device list; presence = the phone-facing gadget
#                  (/sys/class/android_usb/android0, ci_hdrc.0) being CONFIGURED by it.
# Checking only the device list caused the 2026-07-12 deadlock: a projected phone read as "absent",
# the app showed a false "waiting for phone", and after a stall the gate blocked re-arm forever.
#
# wired_phone_present is the USB half alone (both modes) and is the ONLY thing that may lead to a wired
# arm(); phone_on_bus adds the wireless session for the host-facing presence flag.
wired_phone_present() {
  # (B) Check the RAW USB bus for a genuine wired iPhone FIRST, so a live-wireless flag can never MASK a
  # real cable. This ordering is what unblinds the wired preempt: previously the `wireless_owns_session`
  # short-circuit in phone_on_bus returned before the 05ac check ever ran, so a wired iPhone plugged in
  # during (or after a stale) wireless was structurally invisible. Flag-independent, so it still detects
  # the cable while the flag says "wireless".
  wired_iphone_on_usb && return 0
  [ "$(cat /sys/class/android_usb/android0/state 2>/dev/null)" = "CONFIGURED" ]
}
phone_on_bus() {
  wired_phone_present && return 0
  # A live WIRELESS session means the phone IS present — just over Wi-Fi, not USB (#87). Without this,
  # the USB checks report "phone absent" during a wireless session, which ocbmd relays to the host app as
  # SEV_PHONE_ABSENT — making the app's watchdog blank the video / say "waiting for phone" on a perfectly
  # live wireless screen. (Checked after the wired half so it can never mask a real cable.)
  wireless_owns_session
}

# Publish the phone-presence flag atomically on transitions (ocbmd mirrors it to the host app so
# "waiting for phone" is truthful and immediate, not a 20 s watchdog).
write_phone_flag() {  # $1 = 0|1
  [ "$1" = "$phone_flag_state" ] && return
  phone_flag_state="$1"
  printf '%s' "$1" > "$PHONE_FLAG.tmp" 2>/dev/null && mv "$PHONE_FLAG.tmp" "$PHONE_FLAG" 2>/dev/null
}

write_healthy() {  # $1 = 0|1 — atomic publish of the health signal for other consumers
  printf '%s' "$1" > "$HEALTHY.tmp" 2>/dev/null && mv "$HEALTHY.tmp" "$HEALTHY" 2>/dev/null
}

# write_state — publish the canonical one-glance lifecycle verdict /tmp/carplay_state (task #26).
# Edge-triggered: only rewrites when the meaningful signature changes (the uptime is excluded from the
# signature so a healthy session doesn't churn the file every tick), so overhead is a few writes per
# transition on the tmpfs, never per frame/tick. Read it with carplay-status.
write_state() {   # $1 = phase, $2 = reason
  _sig="$1|$armed|$healthy|$stuck|$saw_paired|$saw_record|$edge_count|$stuck_fails|$l1_tries|$l2_tries|$fails|${last_p:-?}|$2"
  [ "$_sig" = "$last_state" ] && return
  last_state="$_sig"
  {
    echo "phase=$1"
    echo "host_present=${last_p:-?}"
    echo "armed=$armed healthy=$healthy stuck=$stuck"
    echo "paired=$saw_paired record=$saw_record"
    echo "flaps=$edge_count stuck_fails=$stuck_fails l1=$l1_tries l2=$l2_tries fails=$fails"
    echo "reason=$2"
    echo "uptime=$(now)"
  } > "$STATE.tmp" 2>/dev/null && mv "$STATE.tmp" "$STATE" 2>/dev/null
}

# Kill any running session daemons (idempotent). iap2d/iAP2 are deliberately left up (holding pattern).
# True while a live WIRELESS session owns carplayd (carplayd writes /tmp/carplay_transport=wireless on
# its control connection). The wired supervisor must NOT touch carplayd in that case — the
# critical QC finding: the old unconditional kill SIGKILLed a healthy wireless projection the moment a
# USB phone appeared, and the establishment-stall ladder then escalated to REBOOTING the box at it.
wireless_owns_session() {
  [ "$(cat /tmp/carplay_transport 2>/dev/null)" = "wireless" ]
}

# The single projection OWNER across all transports (box_common::flags model, /tmp/projection_owner).
# Prefers the unified flag and falls back to the legacy wireless-only /tmp/carplay_transport, so it is
# byte-compatible with the existing wireless arbitration above. A 'wired-aa' owner is LIVENESS-checked:
# if the flag claims AA owns the box but aa-bridge is gone (unclean exit), the flag is stale — clear it
# and fall through, so a crashed Android Auto session can never wedge the CarPlay path. (docs/androidauto/02_ARBITRATION.md.)
# Claim/release the unified owner flag for a WIRED CARPLAY session.
#
# Until now nothing ever wrote `wired-cp`, so `projection_owner()` could not tell "idle" from "CarPlay
# is streaming" — and aa-bridge, which reads the same flag, could re-claim the box out from under a
# live CarPlay session. Its own stand-downs do not cover that: `carplay_session_live` gates only the
# LAUNCH of a bridge (a resident one re-claims without passing it again), and the bridge's
# `apple_on_bus` check goes blind the moment the iPhone role-switches out of 05ac. Writing the flag
# gives the bridge a signal that stays true for the whole session.
claim_carplay_owner() { echo wired-cp > /tmp/projection_owner 2>/dev/null; }
# Only ever clears OUR token, so it can't stomp a wireless or AA claim.
release_carplay_owner() {
  [ "$(cat /tmp/projection_owner 2>/dev/null)" = "wired-cp" ] && rm -f /tmp/projection_owner 2>/dev/null
  return 0
}

projection_owner() {
  o=$(cat /tmp/projection_owner 2>/dev/null)
  case "$o" in
    wired-cp)
      # Same liveness self-heal the wired-aa arm gets: if the flag claims CarPlay owns the box but its
      # daemons are gone (crash, missed release), the claim is stale — clear it and fall through, so a
      # dead CarPlay session can never lock Android Auto out permanently.
      #
      # `iap2d` ALONE, not `carplayd || iap2d` (F2, device-proven 2026-08-27). WIRED CarPlay IS the
      # Identified iAP2 link, and that link is iap2d; carplayd is NOT evidence of one. This very
      # function's caller deliberately leaves carplayd running when the host goes away
      # ("carplayd are wired-owned, left running"), and carplayd is shared with the
      # wireless arm — so an `||` here means a surviving carplayd keeps a dead session's `wired-cp`
      # claim alive FOREVER. Measured: unplug the iPhone mid-session -> iap2d exits, carplayd stays,
      # flag stays `wired-cp` with an EMPTY bus; the box then reported "wired CarPlay" to the app with
      # nothing plugged in, and plugging an Android phone in did nothing at all because arm_aa stands
      # down against the flag. That is exactly the iPhone->Android swap failure.
      if pgrep iap2d >/dev/null 2>&1; then echo wired-cp; return; fi
      rm -f /tmp/projection_owner 2>/dev/null
      ;;
    wired-aa)
      # NAME-based match (comm), not `pgrep -f` — a full-cmdline match false-positives on any process
      # whose args merely mention aa-bridge (the supervisor, a run_aa_bridge.sh wrapper, a debug shell).
      if pgrep aa-bridge >/dev/null 2>&1; then echo wired-aa; return; fi
      rm -f /tmp/projection_owner 2>/dev/null   # stale (aa-bridge gone) — self-heal
      ;;
    wireless-aa)
      # Wireless Android Auto, served BY btd (one Bluetooth identity advertises both
      # protocols; the RFCOMM channel the phone opens decides which — docs/androidauto/03_WIRELESS.md
      # §6b). So the liveness check is the SAME process the `wireless` arm depends on.
      #
      # This arm is load-bearing, not cosmetic. Without it the case fell through to the
      # `carplay_transport` fallback, which is only written by the CarPlay AV arm and is absent
      # during an AA session — so projection_owner() returned "" and the supervisor believed the box
      # was IDLE while a wireless AA session was live. The next wired plug or host-present edge then
      # ran preempt_wireless_for_wired / wireless_down, which `pkill`s btd and takes the
      # AA session down mid-projection. The Rust reader (box_common::flags) decoded this value
      # correctly the whole time; the shell did not, and the shell holds the kill switch.
      if pgrep btd >/dev/null 2>&1; then echo wireless-aa; return; fi
      rm -f /tmp/projection_owner 2>/dev/null   # stale (daemon gone, e.g. pkill -9) — self-heal
      ;;
    wireless) echo "$o"; return ;;
  esac
  [ "$(cat /tmp/carplay_transport 2>/dev/null)" = "wireless" ] && { echo wireless; return; }
  echo ""
}

# True while a live wired Android Auto session (aa-bridge) owns the phone-facing controller ci_hdrc.0.
# The wired-CarPlay supervisor must NOT run projection_up / kill_session / escalate (which includes
# phone_reset.sh's real USB port reset) against it — the same doctrine as wireless_owns_session,
# extended to Android Auto. Without this guard, a spurious SUBSCRIBE during an AA session could burn
# the PROJ_AT ladder and reset ci_hdrc.0 out from under a live AOAP link (docs/androidauto/02_ARBITRATION.md).
aa_owns_session() {
  # BOTH Android Auto transports. The box is first-come-first-served (docs/androidauto/02_ARBITRATION.md
  # §0): whichever session arrived first owns the box regardless of protocol, so a live WIRELESS AA
  # session must inhibit the same wired-CarPlay machinery a wired one does.
  case "$(projection_owner)" in
    wired-aa|wireless-aa) return 0 ;;
    *) return 1 ;;
  esac
}

kill_session() {
  if aa_owns_session; then
    echo "[sup] kill_session suppressed — a live Android Auto session owns the phone port"
    return 0
  fi
  if wireless_owns_session; then
    echo "[sup] kill_session suppressed — a live wireless session owns carplayd"
    return 0
  fi
  pkill -f carplayd 2>/dev/null
  # brief SIGKILL fallback so a stuck carplayd can't double-bind :5000 on the next ARM
  sleep 1
  pkill -9 -f carplayd 2>/dev/null
  release_carplay_owner
}

# (A) Preempt a wireless-owned session when a GENUINE wired iPhone is physically on the USB bus. Called
# ONLY from the main loop's `wireless_owns_session && wired_iphone_on_usb` guard, so it can NEVER fire
# during a healthy wireless-ONLY session: a wireless phone is on Wi-Fi, not the USB bus, so
# wired_iphone_on_usb() (a raw 05ac sysfs probe, flag-independent) is false for it. SIGTERM
# btd so its own teardown_av_layer() (av.rs) clears the transport flag + AV_LAYER_UP latch
# and reaps the wireless carplayd, then WAIT (bounded ~5s) for the flag to actually clear
# before returning, so the caller's arm() takes the wired path cleanly. If btd is already
# gone (a stale flag with no owner), clear the flag directly so the wired takeover is never blocked.
preempt_wireless_for_wired() {
  echo "[sup] PREEMPT: genuine wired iPhone on USB while transport=wireless -> SIGTERM btd, switching to wired"
  # S3: bracket form, as :881/:914 already use, so this pkill doesn't also hit an unrelated wrapper
  # whose argv contains the literal "/usr/sbin/btd" (e.g. the radio_hal.sh bt_on child),
  # which would orphan it.
  pkill -f "[/]usr/sbin/btd" 2>/dev/null
  _i=0
  while [ "$_i" -lt 25 ]; do
    wireless_owns_session || { echo "[sup] PREEMPT: transport flag cleared -- proceeding to wired arm"; return 0; }
    _i=$((_i + 1)); sleep 0.2
  done
  echo "[sup] PREEMPT: flag still 'wireless' after ~5s wait -- clearing stale flag directly so wired can arm"
  rm -f /tmp/carplay_transport
}

# Gated launch of the Android Auto USB bridge (the AA analogue of arm()). aa-bridge is long-lived: it
# listens for the macOS host app, runs the AOAP switch on the Android phone, pumps the raw AA stream,
# and claims /tmp/projection_owner=wired-aa on an active session (step 1). Idempotent — a bridge is
# already running is a no-op; the supervisor loop calls this to (re)launch after a crash while the
# Android phone is still present. Not an inittab respawn: launched ONLY here, gated on AA selection.
AA_BRIDGE=${AA_BRIDGE_BIN:-/usr/sbin/aa-bridge}
# Baseline rootfs revisions <= 10 have no /usr/sbin/aa-bridge link, so the OCBM bundle's copy is found
# in /opt/ocbm/bin, as airplay_mode.sh finds airplayd (2026-11-30: the GM Android app gained an AA engine).
[ -x "$AA_BRIDGE" ] || [ ! -x /opt/ocbm/bin/aa-bridge ] || AA_BRIDGE=/opt/ocbm/bin/aa-bridge
arm_aa() {
  # NAME-based guard, and since 2026-09-04 it also covers the WIRELESS launch below: one aa-bridge
  # process serves both transports, and a resident `aa-bridge --wireless` runs the wired AOAP arm
  # itself when a phone appears (its `wait_for_wired_work`, which is this function's gate in-process).
  # So "already running" is a genuine no-op here, not a missed wired arm.
  if pgrep aa-bridge >/dev/null 2>&1; then
    return 0
  fi
  if [ ! -x "$AA_BRIDGE" ]; then
    echo "[sup] arm_aa: $AA_BRIDGE missing — INCOMPLETE OCBM install (Rule #1): reinstall the complete set"
    return 1
  fi
  echo "[sup] Android phone on bus + AA enabled -> launching aa-bridge (Android Auto)"
  setsid "$AA_BRIDGE" >> /tmp/aa-bridge.log 2>&1 &
}

# The WIRELESS half of the same bridge (docs/androidauto/03_WIRELESS.md §1, "OCBM CH_IP pump").
#
# Launched from wireless_up(), not from the Android-phone-on-bus path: the Bluetooth bootstrap can
# run at ANY time the box is discoverable, so the TCP endpoint it advertises
# (box_common::net::AP_IP : aa_wireless::DEFAULT_PORT) has to be listening whenever the wireless
# stack is up — there is no USB event to key off. `--wireless` also makes the process resident, which
# is why the `pgrep` guard below is a no-op and not a second launch: arm_aa above defers to it.
#
# Gated on wifi_ap_enabled because in the `wifi_ap: false` bridge role the box raises no SoftAP at
# all, so that address never exists and the pump could only spin on a bind that cannot succeed.
# And on aa_enabled (explicit `android_auto: true`, D1 2026-10-19): with Android Auto not requested
# there is nothing for the pump to serve, and btd omits the AA SDP record and drops channel-4 dials
# on the same lever. A pump ALREADY resident when the toggle goes off is not killed here: it refuses
# every phone itself (aa-bridge wireless.rs, `aa_requested`), and wireless_down reaps it.
# $1 non-empty => this is a bring-up, so SAY why we are skipping. Empty (the per-tick self-heal
# call) => stay silent about the standing conditions; one line per second is not a diagnostic.
# `_`-prefixed local, per this script's convention: bare names clobber the main loop's variables.
arm_aa_wireless() {
  _aaw_v="${1:-}"
  if ! wifi_ap_enabled; then
    [ -n "$_aaw_v" ] && echo "[sup] wifi_ap:false -> wireless Android Auto pump NOT started (the box has no SoftAP to listen on)"
    return 0
  fi
  if ! aa_enabled; then
    [ -n "$_aaw_v" ] && echo "[sup] android_auto not requested by the pushed config -> wireless Android Auto pump NOT started"
    return 0
  fi
  if [ ! -x "$AA_BRIDGE" ]; then
    [ -n "$_aaw_v" ] && echo "[sup] arm_aa_wireless: $AA_BRIDGE missing — INCOMPLETE OCBM install (Rule #1): reinstall the complete set"
    return 0
  fi
  # Either a wired arm_aa launch (no --wireless, so no wireless listener — but wireless_up is itself
  # suppressed while a wired AA phone is on the bus, so that state is transient), or our own resident
  # process from an earlier bring-up. Never two. SILENT, because the main loop calls this every tick
  # as a liveness self-heal and a line per tick would drown the log.
  if pgrep aa-bridge >/dev/null 2>&1; then
    return 0
  fi
  echo "[sup] wireless stack up + AP enabled + android_auto requested -> launching aa-bridge --wireless (wireless Android Auto pump)"
  setsid "$AA_BRIDGE" --wireless >> /tmp/aa-bridge.log 2>&1 &
}

# Teardown counterpart, called from wireless_down().
#
# Two guards, both load-bearing. (1) The pattern includes `--wireless`, so a bridge that arm_aa
# launched for a WIRED session is never in scope — wireless teardown has no business touching the
# cable path. (2) Even the resident one is spared while it owns the box as `wired-aa`, because the
# same process serves both arms and a wireless radio teardown must not drop a live wired AA session
# mid-drive (first-come-wins, docs/androidauto/02_ARBITRATION.md §0). It is then reaped by the next
# teardown once that session ends.
aa_bridge_wireless_down() {
  # `[a]a-bridge` for the same self-match reason the btd patterns are bracketed: this
  # text ends up in the detached subshell's own argv.
  pgrep -f "[a]a-bridge --wireless" >/dev/null 2>&1 || return 0
  if [ "$(cat /tmp/projection_owner 2>/dev/null)" = "wired-aa" ]; then
    echo "[sup] wireless teardown: leaving aa-bridge up — it is serving a live WIRED Android Auto session"
    return 0
  fi
  echo "[sup] wireless teardown -> stopping the wireless Android Auto pump (aa-bridge --wireless)"
  setsid sh -c '
    pkill -f "[a]a-bridge --wireless" 2>/dev/null
    sleep 1
    pkill -9 -f "[a]a-bridge --wireless" 2>/dev/null
  ' </dev/null >/dev/null 2>&1 &
  return 0
}

arm() {
  if aa_owns_session; then
    echo "[sup] ARM suppressed — a live Android Auto session owns the phone port (dual-mode, first-come-wins)"
    return 1
  fi
  if wireless_owns_session; then
    echo "[sup] ARM suppressed — a live wireless session owns carplayd (dual-transport, first-come-wins)"
    return 1
  fi
  echo "[sup] host PRESENT -> go projection-ready + ARM"
  env $(mfi_signer_env) /script/projection_up.sh; _pu=$?
  if [ "$_pu" = 2 ]; then
    # Exit 2 = the BOX is missing something (projection_up's prerequisite check), not a phone fault.
    # Propagated so the caller can refuse to count it toward the ladder — see the PROJ_ENV branch.
    echo "[sup] projection bring-up failed on a BOX MISCONFIGURATION — not arming, not escalating"
    return 2
  fi
  if [ "$_pu" != 0 ]; then
    echo "[sup] projection bring-up failed — not arming (will retry while present)"
    return 1
  fi
  kill_session   # idempotent: never leak a duplicate carplayd on re-ARM
  : > "$AL"      # carplayd's in-process discovery thread logs here too (no separate rx-connect log since 2026-09-08)
  # docs/wireless/00_WIRELESS_CARPLAY.md: the wireless-metadata experiment (CARPLAY_WIRELESS_METADATA) is set ONLY at the wireless
  # spawn site (crates/vendor/wireless/src/av.rs::ensure_av_layer) — this is the WIRED launcher, and it
  # deliberately does NOT set that var: info.rs/session.rs's iAPChannelInfo/enabledFeatures echoes it
  # gates are NOT wireless-scoped (only events.rs's actual tunnel send is), so setting it here would
  # silently change the proven wired session's /info + SETUP-response bytes with zero live wired testing.
  # cornerMask experiment (Phase 1): APP-LESS bench flag /tmp/cornermask_test (tmpfs, so a reboot
  # disarms it). It seeds CARPLAY_CORNERMASKS, which since 2026-10-19 (D2) is NO-CONFIG-ONLY: any
  # parsed pushed config takes enablesCornerMasks from the YAML alone, in both directions, and
  # carplayd logs "bench lever(s) CARPLAY_CORNERMASKS IGNORED" when the flag loses. (It used to be
  # ORed over a pushed false, which stripped the app's main-view safeArea.) With the app connected,
  # use Settings ▸ cornerMasks instead. CARPLAY_CORNERMASK_CAPTURE=/tmp rides the flag and dumps any
  # `topLeftCornerMask` the phone streams. Absent = byte-identical to the proven wired spawn.
  CM=
  [ -f /tmp/cornermask_test ] && CM="CARPLAY_CORNERMASKS=1 CARPLAY_CORNERMASK_CAPTURE=/tmp"
  # logTransfer Tier-1 experiment (docs/carplay/04_CAPABILITIES_AND_CONFIG.md Half A): APP-LESS bench flag
  # /tmp/logtransfer_test, same tmpfs philosophy and the same NO-CONFIG-ONLY precedence (D2,
  # 2026-10-19) as the cornermask flag above. Arms `logTransferInfo` in /info + the `logTransfer`
  # enabledFeatures echo only when no pushed config is in force. Absent = byte-identical.
  LT=
  # SETUP_DUMP rides the same flag: each raw SETUP request plist lands at /tmp/setup_req.N, pinning
  # the feature-token array the iPhone actually proposes (the enabledFeatures intersection input —
  # a token we advertise but the phone never proposes can never appear negotiated; docs/carplay/04_CAPABILITIES_AND_CONFIG.md).
  [ -f /tmp/logtransfer_test ] && LT="CARPLAY_LOGTRANSFER=1 CARPLAY_SETUP_DUMP=/tmp/setup_req"
  # mainBufferedAudio Phase-A (docs/carplay/04_CAPABILITIES_AND_CONFIG.md; docs/carplay/04_CAPABILITIES_AND_CONFIG.md B4): the PRIMARY arm is now the pushed config's
  # enablesMainBufferedAudio (app default OFF, applied per connection by carplayd) — this
  # /tmp/mainbuffered_test flag is SUBORDINATE and reaches the wire only on the no-config /
  # parse-failure paths (it seeds the lever via the env; ANY parsed pushed config overwrites it in
  # both directions, so with the app connected it is inert). CARPLAY_SETUP_DUMP rides the flag so
  # the phone's SETUP request (does iOS request a buffered stream / move media off the realtime
  # stream?) is CAPTURED, not inferred. Absent = byte-identical to the proven wired spawn.
  # WARNING: advertising can silence media if iOS switches to a buffered stream we do not serve —
  # bench flag OR config toggle, remove/disable immediately on any audio dropout.
  MB=
  [ -f /tmp/mainbuffered_test ] && MB="CARPLAY_MAINBUFFERED=1 CARPLAY_SETUP_DUMP=/tmp/setup_req"
  # ONE process now: carplayd starts its own mDNS advertise/browse thread after it binds :5000
  # (box/carplayd/src/discovery.rs). That ordering is why the separate launch is gone rather than
  # merely moved — rx-connect used to advertise before the RTSP port was listening.
  env $(mfi_signer_env) OCBM_FWD_ENC=1 $CM $LT $MB setsid carplayd >>"$AL" 2>&1 &   # /usr/sbin/carplayd
  armed=1
  claim_carplay_owner   # tell the box (and aa-bridge) that wired CarPlay owns the port
  # fresh establishment window for this session
  saw_paired=0; saw_record=0; healthy=0; established_since=0
  estab_deadline=$(( $(now) + ESTAB_CONNECT_GRACE ))
  write_healthy 0
  echo "[sup] ARMED (carplayd, discovery in-process) — awaiting pair-verify -> RECORD"
  return 0
}

teardown() {
  echo "[sup] host GONE -> TEARDOWN (holding pattern; iap2d/iAP2 stay up)"
  kill_session
  armed=0
  # per-session establishment state resets; the cross-session STUCK counters (stuck/stuck_fails/edge_ts/
  # fails) DELIBERATELY survive — they clear only on a confirmed-established session (docs/carplay/02_SESSION_LIFECYCLE.md). The
  # old `fails=0` here was the docs/carplay/02_SESSION_LIFECYCLE.md bug: every GONE edge wiped the only counter, so the flap was
  # never counted.
  saw_paired=0; saw_record=0; healthy=0; established_since=0
  write_healthy 0
}

# escalate — the recovery LADDER (task #24 / docs/carplay/02_SESSION_LIFECYCLE.md). Picks a rung by how many stalls/resets have
# accumulated this stuck episode; the counters survive teardown and clear only on a confirmed-established
# session (see the reset in the loop). L3 (reboot, under a persistent budget) is task #28.
escalate() {   # $1 = reason
  # TEST INHIBIT: while /tmp/no_escalate exists, the whole ladder (phone_reset -> ocbmd restart ->
  # REBOOT) is disabled. Bring-up testing produces exactly the signals the ladder is built to punish
  # — repeated app reconnects and sessions that never reach RECORD — and a reboot mid-experiment
  # destroys the state being measured. tmpfs, so it clears itself on the next boot.
  if [ -f /tmp/no_escalate ]; then
    echo "[sup] escalate INHIBITED ($1) — /tmp/no_escalate present (testing)"
    armed=0
    return
  fi
  # NEVER escalate (least of all REBOOT / phone_reset.sh USB port reset) while a live Android Auto
  # session owns ci_hdrc.0 — the wired-CarPlay watchdog must not reset the controller under a live
  # AOAP link it doesn't manage (docs/androidauto/02_ARBITRATION.md).
  if aa_owns_session; then
    echo "[sup] escalate suppressed ($1) — a live Android Auto session owns the phone port"
    armed=0
    return
  fi
  # NEVER escalate (least of all REBOOT) while a live wireless session owns carplayd — the wired
  # establishment watchdog must not act on a wireless session it doesn't manage (critical QC finding).
  if wireless_owns_session; then
    echo "[sup] escalate suppressed ($1) — a live wireless session owns carplayd"
    armed=0
    return
  fi
  if [ "$l2_tries" -ge "$L2_MAX" ]; then
    # L1 + L2 exhausted -> L3: reboot — the ONLY proven deep-wedge recovery (see the 2026-07-10 USB-reset
    # investigation: no VBUS/controller/PHY reset re-enumerates a wedged iPhone). Gated by a PERSISTENT
    # consecutive-reboot budget so a permanently-broken box can't reboot-loop; the count clears on a
    # confirmed-good session (below). No RTC needed — a plain count in jffs2.
    rc=$(cat "$REBOOT_BUDGET" 2>/dev/null || echo 0)
    case "$rc" in ''|*[!0-9]*) rc=0 ;; esac
    if [ "$rc" -lt "$L3_MAX_REBOOTS" ]; then
      # FAIL CLOSED (audit N4): the budget is the ONLY thing bounding L3, and root jffs2 runs near
      # full, so an unchecked write here can silently leave the count unchanged -> unbounded reboots.
      # Read it back after sync and reboot only if it actually persisted; otherwise fall through to
      # the park-IDLE branch below. A reboot into a still-full filesystem is a loop, not a recovery.
      echo $((rc + 1)) > "$REBOOT_BUDGET" 2>/dev/null; sync
      if [ "$(cat "$REBOOT_BUDGET" 2>/dev/null)" = "$((rc + 1))" ]; then
        echo "[sup] health=STUCK reason=$1: L1/L2 exhausted -> ESCALATE L3 REBOOT (#$((rc + 1))/$L3_MAX_REBOOTS)"
        tail -c 262144 /tmp/box.log > /script/box_crash.log 2>/dev/null  # survives the reboot; ocbm_boot.sh streams it
        write_healthy 0; sync; reboot
        return
      fi
      echo "[sup] CRITICAL: reboot budget did not persist to $REBOOT_BUDGET (filesystem full?) — refusing L3 REBOOT"
    fi
    [ "$stuck" = 0 ] && echo "[sup] health=STUCK reason=$1: L3 reboot budget exhausted ($rc) — parking IDLE (needs manual intervention)"
    stuck=1; stuck_reason="$1"; write_healthy 0
    kill_session; armed=0
    backoff_until=$(( $(now) + 120 ))
    return
  fi
  if [ "$l1_tries" -lt "$L1_MAX" ] && [ "$stuck_fails" -lt "$L2_AT" ]; then
    # L1 — clean the phone-facing side (the automated power-cycle equivalent) and re-ARM.
    l1_tries=$((l1_tries + 1))
    echo "[sup] ESCALATE L1 (#$l1_tries): phone_reset then re-ARM ($1)"
    kill_session
    /script/phone_reset.sh >> /tmp/supervisor.log 2>&1
    armed=0; write_healthy 0
    backoff_until=$(( $(now) + 3 ))
  else
    # L2 — software power-cycle short of reboot: phone_reset + restart the OCBM control plane. The host
    # app must re-SUBSCRIBE afterwards. ocbmd restart is verified; if it fails to come back, only a
    # reboot recovers (task #28 adds the inittab respawn safety net + the L3 reboot rung).
    l2_tries=$((l2_tries + 1))
    echo "[sup] ESCALATE L2 (#$l2_tries): phone_reset + restart ocbmd ($1)"
    kill_session
    /script/phone_reset.sh >> /tmp/supervisor.log 2>&1
    restart_ocbmd_daemon
    armed=0; last_p=""; edge_ts=""; stuck_fails=0   # fresh episode after the big hammer
    write_healthy 0
    backoff_until=$(( $(now) + 8 ))
  fi
}

# restart_ocbmd_daemon — the L2 daemon-restart primitive (originally inlined in escalate()'s L2
# branch; extracted so the ocbmd-liveness wedge check below can reuse it verbatim rather than
# duplicating its subtleties). Kill, relaunch, verify. No session-state resets here — those are
# ladder-specific and stay in escalate().
restart_ocbmd_daemon() {
  # -x, not -f (audit N3), and BOTH spawn forms — exactly the `carplayd_alive` idiom below. `-f`
  # also matches the inittab RESPAWN WRAPPER (`{run_ocbmd.sh} /bin/sh /script/run_ocbmd.sh`):
  # killing it decapitates the thing that would bring ocbmd back, and matching it in the check
  # below certifies a DEAD daemon as alive.
  #
  # BOTH forms are load-bearing, NOT belt-and-braces: BusyBox 1.37 `pgrep/pkill -x` match against
  # the full `argv[0]`, not the basename (hardware-confirmed, see `wireless/src/av.rs`'s `running`).
  # Every real launch of this daemon uses the full path — inittab's `exec /usr/sbin/ocbmd` and
  # ocbm_boot.sh's `/usr/sbin/ocbmd &` — so a bare `-x ocbmd` alone would match NEITHER: the kill
  # would spare the live daemon and the relaunch below would make it a SECOND one, and the success
  # check would report CRITICAL against a daemon that had just started fine.
  pkill -x /usr/sbin/ocbmd 2>/dev/null; pkill -x ocbmd 2>/dev/null
  sleep 1
  pkill -9 -x /usr/sbin/ocbmd 2>/dev/null; pkill -9 -x ocbmd 2>/dev/null
  # Full path, matching inittab: the respawn wrapper polls `pgrep -f /usr/sbin/ocbmd` and is blind
  # to a bare-name `setsid ocbmd`, so the old spelling had it start a second daemon ~5 s later.
  #
  # stderr -> /tmp/box.log, NOT /tmp/ocbmd.log (2026-09-05). ocbmd streams a fixed list of files to
  # the host over CH_LOG (`LOG_SOURCES`, box/ocbmd/src/main.rs) and /tmp/ocbmd.log is not on it,
  # so every ocbmd relaunched from here was INVISIBLE to the app for the rest of its life: on
  # 2026-09-05 this L2 fired ("ocbmd wedged (alive mtime stale >=1min, gadget CONFIGURED, pid=71)"),
  # the fresh ocbmd deleted /tmp/carplay_cfg.yaml at startup, carplayd_wl (left running) served the
  # reconnecting phone from compiled defaults (1920x720, H.264) while the app believed 2400x960/HEVC
  # was in force — and the app log carried ZERO box lines for the two minutes that decided it,
  # because everything the new ocbmd said went to a file nobody tails. The inittab respawn path
  # (boards/ccpa-imx6ul/rootfs/script/run_ocbmd.sh) already appends to /tmp/box.log; this now matches it. `>>`
  # opens O_APPEND, which ocbmd's own box.log rotation relies on (see `log_rotate` there).
  setsid /usr/sbin/ocbmd >> /tmp/box.log 2>&1 &
  sleep 2
  if pgrep -x ocbmd >/dev/null 2>&1 || pgrep -x /usr/sbin/ocbmd >/dev/null 2>&1; then
    echo "[sup] L2: ocbmd restarted — host must re-SUBSCRIBE"
  else
    echo "[sup] CRITICAL: ocbmd did not restart — reboot required (L3 = task #28)"
  fi
}

# ocbmd_wedged — liveness escalation (bench finding: ocbmd stuck in an uninterruptible HCI ioctl
# during BT line-discipline teardown never exits, so the inittab respawn, the pid-lock singleton
# and the failover watchdog's first-120s window all do nothing; USB writes to the host stall until
# a manual power cycle). ocbmd (Rust side) touches /tmp/ocbmd_alive (mtime only) once per second
# from its dispatch loop. Contract: mtime stale while the ACCESSORY gadget (Mac/host-facing,
# android_usb_accessory — the OCBM control plane ocbmd owns, NOT the phone-facing android_usb) is
# CONFIGURED means ocbmd is wedged, not merely idle.
#
# Staleness check: BusyBox `find` on this box has no `-newermt`/fractional support (confirmed by
# the ONLY other stale-marker idiom in this repo, radio_hal.sh:92 / radio_ap_up.sh:64, both of
# which use integer `-mmin`). There is therefore no portable way to hit the 15s target precisely;
# `-mmin +0` (>=1 full minute stale) is the finest granularity available and is used here — this
# under-reacts by up to ~45s versus the 15s contract, traded for portability. Absent
# /tmp/ocbmd_alive is a no-op (old ocbmd builds never create it).
ACC_STATE=/sys/class/android_usb_accessory/android0/state
WEDGE_RATE_LIMIT=60     # do not re-escalate a wedge within this many seconds of the last one
wedge_escalate_ts=0     # epoch(uptime) of the last wedge-triggered L2, 0 = never
ocbmd_wedged() {
  [ -e /tmp/ocbmd_alive ] || return 1
  [ -n "$(find /tmp/ocbmd_alive -maxdepth 0 -mmin +0 2>/dev/null)" ] || return 1
  [ "$(cat "$ACC_STATE" 2>/dev/null)" = "CONFIGURED" ] || return 1
  [ -n "$(pidof ocbmd 2>/dev/null)" ] || return 1
  return 0
}

# apply_pending — at an idle boundary (present==0), apply any peer-store mutation that peer_store.sh
# deferred while a host was present (docs/carplay/02_SESSION_LIFECYCLE.md, #25). Runs restart-coupled: the store is only ever
# mutated while idle, and the next ARM's carplayd re-reads it — never the live disk<->memory divergence
# that caused the docs/carplay/02_SESSION_LIFECYCLE.md stall. Safe to call every idle tick (no-op without a pending file).
apply_pending() {
  [ -f "$PEER_PENDING" ] || return
  op=$(cat "$PEER_PENDING" 2>/dev/null)
  case "$op" in
    clear) rm -f /etc/carplay_peers.bin 2>/dev/null; sync
           echo "[sup] applied DEFERRED peer-store op at idle: clear (cold pair-setup next connect)" ;;
    *)     echo "[sup] unknown deferred peer-store op '$op' — ignored" ;;
  esac
  rm -f "$PEER_PENDING"
}

# Latch establishment milestones (grep-once; bound_logs may truncate the line later, so never rely on
# re-grepping — once latched it stays latched for this session). docs/wireless/00_WIRELESS_CARPLAY.md #1.3: transport-scoped — while
# a wireless session owns the box, read ITS log (/tmp/carplayd_wl.log), never the wired $AL. Grepping
# both unconditionally would let a stale, never-truncated wl.log falsely mark an unrelated WIRED session
# healthy (the exact cross-attribution bug per-transport logs were created to prevent).
scan_milestones() {
  if wireless_owns_session; then _ml=/tmp/carplayd_wl.log; else _ml="$AL"; fi
  if [ "$saw_paired" = 0 ] && grep -q "pair-verify OK" "$_ml" 2>/dev/null; then
    saw_paired=1
    estab_deadline=$(( $(now) + ESTAB_STREAM_GRACE ))
    echo "[sup] milestone: pair-verify OK — control encrypted (RECORD grace ${ESTAB_STREAM_GRACE}s)"
  fi
  if [ "$saw_record" = 0 ] && grep -q "RECORD done" "$_ml" 2>/dev/null; then
    saw_record=1; healthy=1; established_since=$(now); write_healthy 1
    echo "[sup] milestone: RECORD — session ESTABLISHED (health=1)"
  fi
}

# Prune edge_ts to the flap window; set edge_count.
prune_edges() {
  _cut=$(( $(now) - FLAP_WINDOW )); _out=""; edge_count=0
  for _t in $edge_ts; do
    if [ "$_t" -ge "$_cut" ]; then _out="$_out $_t"; edge_count=$((edge_count + 1)); fi
  done
  edge_ts="$_out"
}

# Keep the RAM-backed /tmp logs bounded on the 123 MB no-swap box (belt-and-suspenders; the per-frame
# churn was already removed). Best-effort in-place truncate to the tail when a log exceeds the cap.
bound_logs() {
  # docs/wireless/00_WIRELESS_CARPLAY.md #1.5: the wireless-side logs (av.rs's spawn_detached targets + btd's own log)
  # were omitted here — unbounded append on the 123 MB no-swap tmpfs across long-lived wireless sessions.
  # /tmp/aa-bridge.log joined the list 2026-08-25: arm_aa appends every (re)launch to it, and the
  # bridge now retries the AOAP switch on a backoff rather than staying inert, so a phone that never
  # completes the switch (MDM-blocked, charge-only) appends indefinitely.
  for f in /tmp/ocbmd.log /tmp/iap2d.log /tmp/supervisor.log "$AL" \
           /tmp/aa-bridge.log \
           /tmp/carplayd_wl.log /tmp/wl.log; do
    [ -f "$f" ] || continue
    sz=$(wc -c < "$f" 2>/dev/null || echo 0)
    if [ "$sz" -gt 262144 ]; then
      tail -c 65536 "$f" > "$f.lr" 2>/dev/null && cat "$f.lr" > "$f" 2>/dev/null
      rm -f "$f.lr"
    fi
  done
  # transition ring: count-bounded (keep last 200 once it passes 400), NOT byte-tail — transitions are
  # rare so this stays tiny, and the flap ONSET (the diagnostic gold) is never sliced off mid-history.
  if [ -f "$RING" ]; then
    lc=$(wc -l < "$RING" 2>/dev/null || echo 0)
    if [ "$lc" -gt 400 ]; then tail -n 200 "$RING" > "$RING.lr" 2>/dev/null && cat "$RING.lr" > "$RING" 2>/dev/null; rm -f "$RING.lr"; fi
  fi
}

# --- App-driven wireless bring-up (2026-07-16) -------------------------------------------------------
# Wireless CarPlay radios are ON-DEMAND, driven by HOST-APP presence: brought up when the app is present
# AND its pushed config enables wireless (default true), torn down when the host goes away. WIRED is the
# unconditional always-on baseline (ocbmd + this supervisor spawn iap2d/carplayd on iPhone-USB-connect
# regardless) — this only ADDS the wireless option alongside it, so the box waits for whichever transport
# connects FIRST (dual-transport, first-come-wins; the wireless_owns_session guards above keep them from
# fighting). The heavy bring-up (~15 s: WiFi/BT module loads) runs DETACHED so it never blocks the 1 s
# loop, and each stage is internally idempotent (wlan_on/bt_on skip if already loaded; btd
# is pgrep-guarded). NEVER pipe a radio bring-up script to tail/head — a backgrounding daemon inheriting
# the console PTY wedges it; always redirect to a logfile.
WIRELESS_CFG=${CARPLAY_CFG_FILE:-/tmp/carplay_cfg.yaml}
# Default TRUE: only an explicit `wireless: false` in the host YAML disables it (wired-only). A missing
# file / missing key / `wireless: true` all mean enabled. Kept a raw grep so ocbmd + this shell need no
# YAML parser (carplayd's receiver ignores the key; the supervisor is its sole consumer).
wireless_enabled() { ! grep -qiE '^[[:space:]]*wireless:[[:space:]]*false' "$WIRELESS_CFG" 2>/dev/null; }
# Android Auto enable lever (app-driven, docs/carplay/04_CAPABILITIES_AND_CONFIG.md). EXPLICIT OPT-IN since 2026-10-19
# (owner decision D1, docs/androidauto/02_ARBITRATION.md): only a pushed `android_auto: true` (and no
# `android_auto: false` line) enables it. A missing file or a missing key is OFF — until then they
# meant ON, the box deciding a configurable value the app owns.
# This grep gates the LAUNCHES (arm_aa, arm_aa_wireless). It is the shell twin of
# box_common::cfg::aa_requested; tools/run_tests.sh extracts THIS line and runs it against
# crates/box-common/tests/fixtures/aa_lever_cases.txt, which the Rust test reads too — keep the two in step.
# An already-running aa-bridge stands down on its own via box_common::cfg::aa_withdrawn (an EXISTING
# document that stops requesting AA), at every claim point AND mid-session, so turning the toggle off
# ends a live AA session rather than waiting for the phone to be unplugged (02_ARBITRATION.md F3) —
# while a config file DELETED mid-drive (ocbmd restart, go_idle) is left to the host-gone logic.
aa_enabled() { grep -qiE '^[[:space:]]*android_auto:[[:space:]]*true' "$WIRELESS_CFG" 2>/dev/null && ! grep -qiE '^[[:space:]]*android_auto:[[:space:]]*false' "$WIRELESS_CFG" 2>/dev/null; }

# Is a wired CarPlay session LIVE right now? Blocks arm_aa, because Android Auto must never be armed
# on top of a running CarPlay session — aa-bridge would claim /tmp/projection_owner out from under it,
# after which this supervisor treats the still-running CarPlay stack as "handed off" (no kill_session,
# no escalate) and the app is told to switch its window to AA. The session would be orphaned invisibly.
#
# `wired_iphone_on_usb` alone CANNOT carry this gate: it is the raw 05ac probe, and a phone that has
# already role-switched into projection no longer enumerates as 05ac (see its own comment above), so it
# reads FALSE for exactly the live session we must protect. `phone_on_bus` is no good either — its
# android0 CONFIGURED arm describes the HEAD-UNIT-facing gadget, so in OCBM mode it is true merely
# because the host app is attached. So test the session directly: this supervisor's own armed state,
# plus the wired CarPlay daemons it spawns.
carplay_session_live() {
  [ "${armed:-0}" = 1 ] && return 0
  # iap2d ONLY — a bare `carplayd` is NOT a live wired CarPlay session (F2, device-proven
  # 2026-08-27, the same mistake as the `wired-cp` self-heal in projection_owner()).
  #
  # A wired CarPlay session IS the Identified iAP2 link, and that link is iap2d: it exits the moment
  # the iPhone leaves the bus. carplayd does not — this script deliberately leaves it running when
  # the host goes away ("carplayd are wired-owned, left running") and the wireless arm
  # shares it — so testing carplayd here means ONE wired CarPlay session poisons the box for every
  # Android phone that follows it, until something kills carplayd.
  #
  # Measured before this change: iPhone streams, unplug it, plug in a Pixel -> the supervisor logs
  # "no iPhone (05ac) on the bus" and latches to WAITING, and `arm_aa` is never reached at all
  # because this returned true on the surviving carplayd. Android Auto simply never started.
  #
  # The AA-hijack protection this guard exists for is unaffected: a live wired CarPlay session always
  # has iap2d holding the link, so the case it must refuse still reads true.
  pgrep iap2d >/dev/null 2>&1 && return 0
  return 1
}
# App-commanded radio inhibit (ocbmd CT_RADIO, docs/carplay/04_CAPABILITIES_AND_CONFIG.md radio gating): flag present = radios must be
# OFF now. ocbmd owns the flag lifecycle (set/cleared by host CT_RADIO; cleared on fresh SUBSCRIBE,
# app loss, and ocbmd startup) — this is an app-commanded surface, NOT an on-box lever.
radio_off() { [ -f /tmp/radio_off ]; }
# Hot-Handover (NON-STANDARD, opt-in): force a live wireless->wired switch when a cable is plugged into an
# ACTIVE wireless session. DEFAULT OFF (= "Standard", spec-conformant): Apple's R14G17 selects transport
# exactly ONCE at session start (wired-preferred) and never migrates a live session (CarPlayControlClient.c
# _CarPlayControllerCopyBestService); iOS keeps the running wireless session and treats the cable as
# charge-only ("Charge Only" USB mode; WWDC 2017-717 "do not interrupt a running session"). So this preempt
# is a deliberate extension, enabled ONLY by the host YAML `hot_handover: true`. Absent/anything-else => the
# standard "keep wireless on plug" behavior. See docs/ops/05_AUDITS.md and the transport-selection research 2026-08-01.
hot_handover_enabled() { grep -qiE '^[[:space:]]*hot_handover:[[:space:]]*true' "$WIRELESS_CFG" 2>/dev/null; }
# NOT `pgrep -f`: BusyBox pgrep/pkill -f see only the first ~1 KiB of a command line (procps
# PROCPS_BUFSIZE), and wireless_up's bring-up wrapper names /usr/sbin/btd only at the END of a ~5 KiB
# `sh -c` text — measured 2026-10-30 (busybox 1.38): a 1500-byte-prefixed `sh -c` was invisible to
# pgrep -f and visible to grep. So the wrapper's whole radio bring-up (8-14 s) read as "not running":
# a second edge in that window started a SECOND wrapper (reproduced: two btd, the second looping on
# "Address in use"). grep reads the full /proc cmdline; the bracket keeps grep from matching its own.
wireless_running() { grep -qs '[/]usr/sbin/btd' /proc/[0-9]*/cmdline; }
# Is ANY part of the wireless stack still drawing power? The advertiser can be dead while hostapd is
# still beaconing and hci0 is still UP — which is exactly the state that made a wired session crawl
# (owner report 2026-08-11), so all three are checked, not just the daemon.
wireless_stack_up() {
  wireless_running && return 0
  pgrep -f "[h]ostapd" >/dev/null 2>&1 && return 0
  hciconfig hci0 2>/dev/null | grep -q "UP RUNNING" && return 0
  return 1
}
# Is ANY carplayd alive, in EITHER spawn form — the WIRED supervisor's bare-name `setsid carplayd`
# (argv[0]=="carplayd") or the wireless av.rs full-path `/usr/sbin/carplayd`? Exact-match probes for each
# form (deliberately NOT `pgrep -f carplayd`, which would false-match a transient `tail`/`grep` of an
# *carplayd*.log and wrongly report it alive). Used by the stale-flag watchdog to tell a truly-dead
# wireless session from a live one. (Over-reporting alive would only DELAY the watchdog, never mis-clear.)
carplayd_alive() { pgrep -x carplayd >/dev/null 2>&1 || pgrep -x /usr/sbin/carplayd >/dev/null 2>&1; }
# Pairing association model from the host YAML `pairing:` (default just_works — the proven vendor-kernel posture).
# `numeric_comparison` selects SSP DisplayYesNo → the iPhone + box both show a 6-digit code to match.
# Passed to btd as BT_PAIRING_MODE (its ssp_agent reads the env).
# `numeric_comparison_interactive` additionally sets BT_SSP_INTERACTIVE=1: the box waits for the
# head unit's yes/no instead of confirming its own side at once. NOT reachable with iOS as the peer
# (docs/wireless/01_BT_AND_RADIO.md, 2026-09-04) — kept for other peers and bench work.
pairing_interactive() {
  if grep -qiE '^[[:space:]]*pairing:[[:space:]]*numeric_comparison_interactive' "$WIRELESS_CFG" 2>/dev/null; then
    echo 1
  else
    echo 0
  fi
}
pairing_mode() {
  if grep -qiE '^[[:space:]]*pairing:[[:space:]]*(numeric|numeric_comparison)' "$WIRELESS_CFG" 2>/dev/null; then
    echo numeric
  else
    echo just_works
  fi
}
# Should the BOX raise its own SoftAP? Default TRUE (stock behavior); only an explicit `wifi_ap: false`
# in the host YAML suppresses it. This is the gm_ccpa bridge role: the head-unit app is the AirPlay
# endpoint on the VEHICLE's hotspot, so the box must be the Bluetooth radio and the MFi coprocessor
# and nothing else. bt_on.sh is independent of Wi-Fi (IW416 BT is a UART/hci_uart path, not the moal
# SDIO driver), so dropping wlan_on.sh leaves Bluetooth fully working.
wifi_ap_enabled() { ! grep -qiE '^[[:space:]]*wifi_ap:[[:space:]]*false' "$WIRELESS_CFG" 2>/dev/null; }

# The host can select the staged signer. Only the adapter controls its executable path.
mfi_signer_env() {
  if grep -qE '^mfi_test_signer:[[:space:]]*true[[:space:]]*$' "$WIRELESS_CFG" 2>/dev/null; then
    printf '%s\n' 'OCBM_MFI_TEST_SIGNER=/opt/ocbm/bin/authv3-sign'
  fi
}

# Pull one scalar out of the host YAML, stripping any surrounding quotes. Values may contain spaces
# (an SSID like `myChevrolet 32D4`), so everything after the colon is taken verbatim.
cfg_value() {
  # Case-SENSITIVE on purpose: a case-insensitive grep paired with a case-sensitive sed strip would
  # match `WIFI_SSID:` and then strip nothing, leaking the whole line in as the value. Trailing
  # whitespace/CR is removed before the quote strip so a deliberately-quoted trailing space survives.
  grep -E "^[[:space:]]*$1:" "$WIRELESS_CFG" 2>/dev/null | head -1 |
    sed -e "s/^[[:space:]]*$1:[[:space:]]*//" -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

# gm_ccpa bridge role: the 0x5702->0x5703 handoff must hand the iPhone the VEHICLE's hotspot, not the
# box's own AP. `wifi_handoff::read_hostapd_ap_config()` reads /etc/hostapd.conf unconditionally, so
# the cheapest correct intervention is to write the app-supplied credentials into that file before
# btd starts. This is safe precisely BECAUSE wifi_ap:false means no hostapd ever runs
# from it. /etc/hostapd.conf.stock is the pristine base, so repeated runs never drift.
apply_host_wifi_creds() {
  # NOTE the underscore prefixes. The bare names s/p/c would CLOBBER the main loop's presence
  # variables ($p is the current /tmp/host_present value): wireless_up runs from inside the edge
  # handler BEFORE last_p is updated, so overwriting $p manufactures a fresh 0->1 edge on every
  # subsequent tick. That drives concurrent radio bring-ups and then the flap detector, escalating
  # to ocbmd restarts and real reboots. Observed live before this was caught.
  _s=$(cfg_value wifi_ssid)
  [ -n "$_s" ] || return 0
  _p=$(cfg_value wifi_pass)
  _c=$(cfg_value wifi_channel)
  if [ ! -f /etc/hostapd.conf.stock ]; then
    cp /etc/hostapd.conf /etc/hostapd.conf.stock || {
      echo "[sup] WARN: could not snapshot /etc/hostapd.conf — not rewriting credentials"; return 0; }
  fi
  _tmp=/etc/hostapd.conf.new   # same filesystem, so the mv below is atomic (jffs2)
  # Rebuild rather than sed-substitute: an SSID or passphrase can contain regex/delimiter characters.
  # Only strip the keys we are actually going to replace, so an unsupplied channel keeps the stock one
  # (hostapd of this vintage has no ACS and refuses to start with no channel).
  _strip='^ssid='
  [ -n "$_p" ] && _strip="$_strip|^wpa_passphrase="
  [ -n "$_c" ] && _strip="$_strip|^channel="
  grep -vE "$_strip" /etc/hostapd.conf.stock > "$_tmp" 2>/dev/null || {
    echo "[sup] WARN: could not read the stock hostapd.conf — not rewriting credentials"; return 0; }
  echo "ssid=$_s" >> "$_tmp"
  if [ -n "$_p" ]; then
    echo "wpa_passphrase=$_p" >> "$_tmp"
    # read_hostapd_ap_config() reports Wpa2OrWpa3Personal only when a wpa=/wpa_key_mgmt= line is
    # ALSO present; without one it drops the passphrase and advertises the vehicle's WPA hotspot as
    # OPEN in the 0x5703. The phone then fails to join with no error on our side.
    grep -qE '^(wpa|wpa_key_mgmt)=' "$_tmp" || { echo 'wpa=2' >> "$_tmp"; echo 'wpa_key_mgmt=WPA-PSK' >> "$_tmp"; }
  fi
  [ -n "$_c" ] && echo "channel=$_c" >> "$_tmp"
  mv "$_tmp" /etc/hostapd.conf && sync
  echo "[sup] 0x5703 credentials <- host app: ssid='$_s' channel='${_c:-stock}' pass=$([ -n "$_p" ] && echo set || echo none)"
}

wireless_up() {
  if [ "$(cat "$FLAG" 2>/dev/null)" != 1 ] || [ ! -s "$WIRELESS_CFG" ]; then
    echo "[sup] waiting for a host subscription with projection configuration"
    return
  fi
  if radio_off; then
    echo "[sup] radios inhibited (CT_RADIO off) — skipping wireless bring-up"
    return
  fi
  if ! wireless_enabled; then
    echo "[sup] wireless disabled by config (wireless: false) — wired-only"
    wireless_running && wireless_down   # config flipped to false mid-present: honor it
    return
  fi
  # THE CHOKE POINT (owner directive 2026-08-11). Never raise the wireless stack while a WIRED session
  # owns the box and Hot-Handover is off. Guarding the CALLERS was not enough: FOUR paths reach here
  # during a live wired session — the host-presence 0->1 edge (:747), A2's own restore arm, the
  # deferred `wireless_rebring_at` timer (:721, armed by /tmp/wireless_restart or a CT_RADIO edge),
  # and the synthetic 0->1 edge a RESPAWNED supervisor manufactures from `last_p=""`. All four funnel
  # through this function, so the check belongs here.
  #
  # This is what actually delivers "wired => radios off". A2's teardown was already working — the
  # captured log shows it going quiet after two firings, which only happens when `wireless_stack_up`
  # reads false — and then a bring-up put hostapd, wlan0 and hci0 straight back.
  if ! hot_handover_enabled && phone_on_bus && ! wireless_owns_session; then
    echo "[sup] wireless_up SUPPRESSED — a WIRED session owns the box (Hot-Handover off)"
    # RECORD the restore obligation, but ONLY when this is the deferred handler firing a bring-up
    # that wl_up_or_defer parked behind a teardown shell (presence edge / A2 restore) and that was
    # NOT already wired-suppressed when it was parked (2026-10-29). Without this a cable that
    # flickers inside the A2 teardown's life lost the restore for good: the falling edge cleared
    # radios_yielded_to_wired and deferred the restore, the re-plug found the stack already down
    # (nothing to yield again), and this branch then swallowed the deferred restore with no
    # record — wireless CarPlay stayed down until a CT_RADIO cycle. Deliberately NOT unconditional:
    # a cable already plugged when the presence edge fires is suppressed directly and records
    # nothing, exactly as before (see the A2 rising edge: claiming the restore for a stack A2 never
    # touched fought the host-presence edge that owns bring-up).
    [ "${_wl_up_deferred:-0}" = 1 ] && radios_yielded_to_wired=1
    return
  fi
  # Same choke point for Android Auto. TWO conditions, because there is a race: wireless_up() fires on
  # the host-present 0->1 edge (at SUBSCRIBE), but AA only claims the owner flag a few seconds later
  # (after the app opens CH_IP and aa-bridge finishes the AOAP switch). So suppressing on
  # aa_owns_session ALONE let wireless CP start BT pairing in that window even with an Android phone
  # plugged. Also suppress when an Android phone is simply ON THE BUS and AA is enabled — that phone is
  # the wired AA path, exactly as a wired iPhone (phone_on_bus above) suppresses wireless. (docs/androidauto/02_ARBITRATION.md.)
  if aa_owns_session || { android_phone_on_bus && aa_enabled; }; then
    echo "[sup] wireless_up SUPPRESSED — a wired Android Auto phone owns/claims the box"
    # EXTRA (2026-10-19): RECORD the hold. Every caller of this function is an edge, so returning
    # here without a note meant that unplugging the Android phone left wireless CarPlay down until
    # the app reconnected. The main loop retries once the hold has been clear for
    # WL_AA_RETRY_TICKS consecutive ticks (see "_wl_held_for_aa" there).
    _wl_held_for_aa=1; _wl_aa_clear_ticks=0   # every (re)hold starts a fresh clear-streak
    return
  fi
  _wl_held_for_aa=0
  wireless_running && return   # idempotent guard (checked HERE, before the wrapper exists)
  # Clean slate before a fresh bring-up: reap any orphaned A/V children left by a prior session so the
  # new stack can NEVER latch onto / collide with a stale carplayd (the observed
  # "connection unsuccessful" after an app close+reopen). Safe here because this runs only on the
  # host-absent->present edge (app just (re)connected) with wireless enabled, and wlan_on/bt_on below
  # give the SIGTERM'd stragglers a full settle before btd spawns its own children.
  #
  # docs/wireless/00_WIRELESS_CARPLAY.md #1.4 (extended, review finding 2026-07-24): this pkill previously ran UNCONDITIONALLY, which
  # meant the CCPA-tab "Restart wireless"/Forget trigger (`wireless_down` then, ~4s later, THIS
  # function — see the main loop's `wireless_rebring_at` handling) could kill a live WIRED session's
  # carplayd exactly like the bug #1.4 already fixed inside `wireless_down` itself. Only reap
  # here if they are NOT a live wired session: either the transport flag already says "wireless" (a
  # stale, uncleaned prior wireless session — safe and correct to reap), or neither process is even
  # running (nothing to protect).
  _wl_reaped=0
  if wireless_owns_session || ! pgrep -x carplayd >/dev/null 2>&1; then
    _wl_reaped=1
    pkill -f carplayd 2>/dev/null
  else
    echo "[sup] wireless_up: carplayd is wired-owned — leaving it running, skipping the pre-bringup reap"
  fi
  mode=$(pairing_mode)
  if wifi_ap_enabled; then ap=1; else ap=0; fi
  apply_host_wifi_creds
  # In the bridge role the HEAD-UNIT APP is the AirPlay endpoint, so the box must not spawn one.
  # av.rs resolves both daemons through these env vars (av.rs:145-146, 238-239), so pointing them at
  # a no-op suppresses the A/V layer with no Rust change. Note this also means av.rs's rollback path
  # runs and /tmp/carplay_transport is released — which is the behaviour we want for a no-A/V box.
  # DO NOT point these at /bin/true. av.rs's wait_visible polls for the spawned path to become
  # visible to pgrep, and pid_alive requires argv[0] to EQUAL the full path — so a binary that exits
  # immediately (or any shell script, whose argv[0] is the interpreter) can never satisfy it. The
  # result was ~12s stalled under AV_LOCK on EVERY iOS 0x5702 retry, blocking the bt-driver loop;
  # measured on hardware, four retries wedged the control session long enough for the phone to drop
  # Bluetooth — which is the session anchor, so the whole CarPlay attempt died with it.
  #
  # Letting the box's own carplayd start is harmless in the bridge role: with wifi_ap:false
  # there is no wlan0 and the box has no route to the vehicle subnet, so nothing can reach them. They
  # latch AV_LAYER_UP instantly, the stall disappears, and the head-unit app remains the only
  # reachable AirPlay endpoint. Suppressing them properly needs an explicit AV_DISABLED gate in
  # av.rs, which is a Rust change.
  AV_SUPPRESS=''
  echo "[sup] host PRESENT + wireless enabled -> CLEAN bring-up of wireless stack (detached, pairing=$mode, wifi_ap=$ap, av_suppress=no)"
  # Detached session; sequential WiFi AP -> BT radio -> CarLink advertiser, each redirected (not piped).
  # NO inner pgrep guard: the wrapper `sh -c` argv itself contains "/usr/sbin/btd", so an
  # inner `pgrep -f /usr/sbin/btd` self-matches the wrapper and SKIPS the launch (the bug
  # that left btd never started). The outer `wireless_running && return` above is the guard.
  # BT_PAIRING_MODE is inherited through setsid -> sh -c -> the exec'd btd.
  # BOX_WIFI_AP is read by the inner shell at runtime (the body is single-quoted on purpose, so the
  # decision travels as an env var rather than by interpolating into the wrapper's argv).
  # shellcheck disable=SC2086  # AV_SUPPRESS is a deliberate word-split of VAR=VAL assignments
  env $(mfi_signer_env) $AV_SUPPRESS BT_PAIRING_MODE="$mode" BT_SSP_INTERACTIVE="$(pairing_interactive)" BOX_WIFI_AP="$ap" OCBM_WL_REAPED="$_wl_reaped" OCBM_WL_PRESENT="$FLAG" OCBM_WL_CONFIG="$WIRELESS_CFG" setsid sh -c '
    projection_config_ready() {
      [ "$(cat "$OCBM_WL_PRESENT" 2>/dev/null)" = 1 ] &&
        [ -s "$OCBM_WL_CONFIG" ] && [ ! -f /tmp/radio_off ]
    }
    projection_config_ready || exit 0
    radio_event() {
      radio_uptime=$(cut -d " " -f 1 /proc/uptime 2>/dev/null)
      printf "[radio_startup] event=%s uptime_s=%s\\n" "$1" "${radio_uptime:-unknown}" >>/tmp/box.log
    }
    # Radio bring-up goes through the chipset-neutral seam. It resolves this unit'"'"'s own
    # bring-up mapping at runtime, so the supervisor never names a chip, a module or an attach
    # helper. Exit codes: 0 converged / 1 failed / 2 already up / 3 unsupported on this variant.
    if [ "$BOX_WIFI_AP" = "0" ]; then
      echo "[sup] wifi_ap:false -> box SoftAP SUPPRESSED (BT-only bridge role; the head-unit app owns Wi-Fi)" >/tmp/wlan.log
      radio_event external_ap
    else
      sh /script/radio_hal.sh wifi_ap_on >/tmp/wlan.log 2>&1
      ap_rc=$?
      case "$ap_rc" in
        0|2) radio_event ap_ready ;;
        *) radio_event ap_failed; echo "[sup] Wi-Fi AP bring-up stopped (radio HAL status $ap_rc)" >>/tmp/box.log; exit 1 ;;
      esac
    fi
    projection_config_ready || exit 0
    sh /script/radio_hal.sh bt_on >/tmp/bt.log 2>&1
    bt_rc=$?
    cat /tmp/bt.log >>/tmp/box.log
    case "$bt_rc" in
      0|2) radio_event bluetooth_ready ;;
      *) radio_event bluetooth_failed; echo "[sup] Bluetooth bring-up stopped (radio HAL status $bt_rc)" >>/tmp/box.log; exit 1 ;;
    esac
    # BENCH LEVER (2026-09-03): opt-in btmon capture for this wireless session. Armed by either the
    # file flag or the env var -- the outer `env BT_PAIRING_MODE=... setsid sh -c` wrapper
    # above only lists the vars it OVERRIDES, so CARPLAY_BTMON, if exported by the caller, still
    # reaches here through the normal inherited environment. Whether the CCPA rootfs actually ships
    # btmon is unknown, so this must be a no-op (one log line, not a failure) when it is absent.
    if { [ -f /tmp/carplay_btmon ] || [ "${CARPLAY_BTMON:-0}" = 1 ]; }; then
      if command -v btmon >/dev/null 2>&1; then
        echo "[sup] btmon lever armed -- capturing to /tmp/box.log" >> /tmp/box.log
        # One sed per session (only runs when armed): btmon has no simple "prefix every line"
        # option of its own, and this is cheaper than parsing its output to add one.
        ( btmon 2>&1 | sed "s/^/[btmon] /" >> /tmp/box.log & )
      else
        echo "[sup] btmon lever armed but btmon not found on PATH -- skipping" >> /tmp/box.log
      fi
    fi
    # docs/wireless/00_WIRELESS_CARPLAY.md #1.3 (review finding 2026-07-24): truncate the wireless health log HERE, immediately
    # before exec, not right after the (SIGTERM-only, kill-unconfirmed) reap above — truncating early
    # left a window where the OLD carplayd could still flush its buffered stdio (exit-time flush of an
    # O_APPEND-opened, fully-buffered log) and replay the PRIOR session'"'"'s "pair-verify OK"/"RECORD
    # done" lines back in after the truncate, exactly the bogus-instant-health bug this truncation
    # exists to prevent.
    #
    # That fix used to rely on wlan_on.sh + bt_on.sh taking ~15s, which gave the SIGTERM'"'"'d
    # stragglers a real settle window "for free". Behind the seam that assumption is gone in BOTH
    # directions: a variant with nothing to do, an already-converged fast path, or an honest
    # "unsupported" exit all return in milliseconds. So confirm the reap actually completed
    # instead of inferring it from elapsed time — this is strictly stronger than the old timing,
    # under which a SIGTERM-ignoring straggler survived even the 15s.
    #
    # Gated on OCBM_WL_REAPED: in the wired-owned skip branch a live wired carplayd is EXPECTED
    # and writes to its own log, not this one, so it must not burn the bound.
    if [ "$OCBM_WL_REAPED" = 1 ]; then
      _i=0
      while [ "$_i" -lt 25 ] && { pgrep -x carplayd || pgrep -x /usr/sbin/carplayd; } >/dev/null 2>&1; do
        _i=$((_i + 1)); sleep 0.2
      done
    fi
    projection_config_ready || exit 0
    # The HCI control backend for the advertiser, as the radio seam resolved it for this unit:
    # radio_detect.sh writes RADIO_BT_HCI_BACKEND (the board fact, or native where no hciconfig exists)
    # only when the unit needs another than the default, and bt_on above refreshed that descriptor. Absent
    # (every CCPA): nothing is exported and the inherited environment is what it always was.
    hci_backend=$(sed -n "s/^RADIO_BT_HCI_BACKEND=\([a-z]*\)$/\1/p" /tmp/radio_caps 2>/dev/null | tail -n 1)
    if [ -n "$hci_backend" ]; then
      export BT_HCI_BACKEND="$hci_backend"
      echo "[sup] BT_HCI_BACKEND=$hci_backend (radio seam board fact)" >>/tmp/box.log
    fi
    : > /tmp/carplayd_wl.log
    # S5: O_APPEND (>>), not >. The in-place tail-truncate in bound_logs (~:551-555) relies on
    # the writer fd being O_APPEND so writes after truncation land at the new end-of-file; a
    # non-append fd keeps writing at its old offset, leaving a sparse hole and re-truncating to
    # nothing every tick.
    exec /usr/sbin/btd </dev/null >>/tmp/wl.log 2>&1
  ' </dev/null >/dev/null 2>&1 &
  # The wireless Android Auto byte pump, alongside the advertiser that will bootstrap phones to it.
  # Started here rather than inside the wrapper above so its exit status and log line are visible;
  # it binds the AP address with its own retry, so racing the AP bring-up in that wrapper is fine.
  arm_aa_wireless bringup
}

wireless_down() {
  # $1 = why, for the log only. Default keeps the historical host-presence wording; the wired-takeover
  # caller passes its own so the log never claims the app went away when it did not.
  _wd_why="${1:-host GONE (or wireless disabled)}"
  # BEFORE the already-fully-down early return below: that return only inspects the CarPlay-side
  # stack (advertiser, A/V children, hostapd, hci0), and the AA pump can outlive all four.
  aa_bridge_wireless_down
  # COMPLETE wireless-stack teardown, tied to app presence: the advertiser (btd) AND its
  # setsid-detached A/V children (carplayd). pkill-ing ONLY the parent orphans the children,
  # and the next app-connect bring-up then collides with those orphans ("Address in use" on the
  # advertiser / a stale AirPlay receiver) -> iOS reports "connection unsuccessful". No head-unit app
  # means no possible session (wired OR wireless), so reaping the whole A/V stack here is correct and
  # returns the box to the clean waiting state. Reap even if btd already died (the
  # detached children can outlive it).
  # `carplayd_alive` not `pgrep -x carplayd`: BusyBox `-x` matches the FULL invoked path, so a bare
  # `-x carplayd` is BLIND to the wireless spawn form `/usr/sbin/carplayd` (device-proven, docs/wireless/00_WIRELESS_CARPLAY.md).
  # A stranded wireless carplayd would otherwise trip this early return and never be reaped.
  if ! wireless_running && ! carplayd_alive \
     && ! pgrep -x hostapd >/dev/null 2>&1 && ! { hciconfig hci0 2>/dev/null | grep -q "UP"; }; then
    return   # already fully down — processes dead AND radios actually powered off (docs/carplay/04_CAPABILITIES_AND_CONFIG.md: a
             # crashed stack can leave hostapd beaconing / hci0 UP with all three daemons gone;
             # the early return must not skip the radio teardown in that stranded state)
  fi
  if wireless_owns_session; then
    echo "[sup] $_wd_why -> tearing down COMPLETE wireless stack (advertiser + A/V children)"
    # Stop the CarLink advertiser + the A/V daemons + drop the AP (the WiFi beacon is the main drain).
    # BT end-state (docs/carplay/04_CAPABILITIES_AND_CONFIG.md radio gating): module stays ATTACHED (hciattach kept — re-attach is the
    # flaky part) but the radio is POWERED DOWN (noscan, then hci0 down at the end of this block) so
    # an app-less box drops ACLs and answers nothing. SIGTERM first, brief settle, then SIGKILL only the A/V daemons (NOT the BT hci path
    # — heavy -9 on BT bring-up is what wedges the IW416 controller).
    # SELF-MATCH FIX 2026-08-01: the patterns MUST use the `[x]`-char-class form. This block runs as
    # `setsid sh -c '<this text>'`, so its own argv literally contains "/usr/sbin/btd",
    # "carplayd" — a plain `pkill -f /usr/sbin/btd` SIGKILLs THIS subshell
    # before it reaches wlan_off, orphaning the AP (hostapd kept broadcasting → iOS shows the phone still
    # on WiFi with CarPlay inactive). `[/]usr/...` matches the real daemon but NOT this text (verified:
    # busybox pgrep `[h]ostapd` matches, `[z]hostapd` doesn't). Same footgun the wireless_up guard notes.
    setsid sh -c '
      # A bring-up wrapper still in its radio phase is invisible to pkill -f (see wireless_running).
      kill $(grep -ls "[/]usr/sbin/btd" /proc/[0-9]*/cmdline 2>/dev/null | cut -d/ -f3) 2>/dev/null
      pkill -f "[/]usr/sbin/btd" 2>/dev/null
      pkill -f "[c]arplayd" 2>/dev/null
      pkill -f "[b]tmon" 2>/dev/null   # the bench capture lever (2026-09-03); harmless if never armed. NEVER spell its name in this quoted block: the text is the argv of this very shell, and `pkill -f` matched it here (2026-10-30, baseline busybox 1.38: the teardown killed itself after its first pkill, so sleep, -9, wifi_ap_off and bt_off never ran)
      sleep 1
      pkill -9 -f "[c]arplayd" 2>/dev/null
      pkill -9 -f "[/]usr/sbin/btd" 2>/dev/null
      pkill -9 -f "[b]tmon" 2>/dev/null
      # S4: the phase-mirror unlink moved IN HERE, after the backgrounded SIGKILL above, so a
      # still-live btd (killed -9 but not yet reaped) cannot re-publish a stale
      # /tmp/bt_phase after the synchronous outer unlink used to run (audit 3.3: last-write-wins,
      # no other unlink point).
      rm -f /tmp/bt_phase
      sh /script/radio_hal.sh wifi_ap_off >/tmp/wlan_off.log 2>&1
      # docs/carplay/04_CAPABILITIES_AND_CONFIG.md radio gating: POWER the BT radio off (page/inquiry dead, ACLs dropped), not just
      # noscan — an app-less box must not keep the iPhone BT-connected. Through the SEAM bt_off
      # verb, which is exactly this noscan+down and leaves the attach in place (NOT bt_off.sh, whose
      # rmmod path is the wedge-prone one); the next bring_up() does its proven down->up cycle.
      # NOTE: no apostrophes in this block - it is the body of a single-quoted setsid sh -c.
      # Raw `hciconfig hci0 noscan/down` here ran OUTSIDE the radio_hal.sh bt lock, so it could
      # land between a concurrent bt_on attach and its readback and present as a wedged
      # controller; it also hardcoded hci0 instead of the discovered device.
      sh /script/radio_hal.sh bt_off >/tmp/bt_off.log 2>&1
    ' </dev/null >/dev/null 2>&1 &
    wl_down_pids="$wl_down_pids $!"   # ordering barrier for the next bring-up (see wl_prune_teardowns)
    # docs/wireless/00_WIRELESS_CARPLAY.md #1.2/#1.3: this is OUR session ending — clear the health state we own and the transport
    # flag ourselves (value-scoped, so it never fires against a wired session's "wired"/absent value),
    # rather than relying on the (possibly already-dying) child processes to clean up after themselves.
    saw_paired=0; saw_record=0; healthy=0; established_since=0; write_healthy 0
    [ "$(cat /tmp/carplay_transport 2>/dev/null)" = wireless ] && rm -f /tmp/carplay_transport
  else
    # docs/wireless/00_WIRELESS_CARPLAY.md #1.4: carplayd are WIRED-owned right now (or nothing is running at all) — never
    # kill them from here. Previously this function's pkill list had no such guard, so a CCPA-tab
    # "Restart wireless"/Forget action during a live WIRED session killed the wired carplayd too — a
    # real regression, not a wireless-only effect. Only the wireless-specific advertiser + radios are
    # ours to tear down in this case.
    echo "[sup] $_wd_why -> tearing down wireless advertiser + radios only (carplayd are wired-owned, left running)"
    # SELF-MATCH FIX 2026-08-01: `[/]usr/...` so this `sh -c` block doesn't SIGKILL itself before wlan_off
    # (see the COMPLETE-teardown branch above for the full rationale).
    setsid sh -c '
      # A bring-up wrapper still in its radio phase is invisible to pkill -f (see wireless_running).
      kill $(grep -ls "[/]usr/sbin/btd" /proc/[0-9]*/cmdline 2>/dev/null | cut -d/ -f3) 2>/dev/null
      pkill -f "[/]usr/sbin/btd" 2>/dev/null
      pkill -f "[b]tmon" 2>/dev/null   # the bench capture lever (2026-09-03); harmless if never armed. NEVER spell its name in this quoted block: the text is the argv of this very shell, and `pkill -f` matched it here (2026-10-30, baseline busybox 1.38: the teardown killed itself after its first pkill, so sleep, -9, wifi_ap_off and bt_off never ran)
      sleep 1
      pkill -9 -f "[/]usr/sbin/btd" 2>/dev/null
      pkill -9 -f "[b]tmon" 2>/dev/null
      sh /script/radio_hal.sh wifi_ap_off >/tmp/wlan_off.log 2>&1
      # docs/carplay/04_CAPABILITIES_AND_CONFIG.md radio gating: power BT off here too, through the locked seam bt_off
      # verb (see the COMPLETE-teardown branch rationale).
      sh /script/radio_hal.sh bt_off >/tmp/bt_off.log 2>&1
    ' </dev/null >/dev/null 2>&1 &
    wl_down_pids="$wl_down_pids $!"   # ordering barrier for the next bring-up (see wl_prune_teardowns)
  fi
}

# Ordering barrier between a teardown and the next bring-up. Each detached teardown shell above ends
# with the LOCKED `radio_hal.sh bt_off`. A bring-up whose bt_on takes the radio lock FIRST — the
# teardown's bt_off is still behind its `sleep 1`/wifi_ap_off, or queued on the lock behind the
# ~8-10 s probe of a warm bt_on it interrupted — gets hci0 powered DOWN underneath the fresh btd, and
# btd never re-runs bring_up (nothing in btd or the SSP agent watches for a power-off): the box sits
# silently non-connectable until the next down/up cycle. This drops the finished shells from
# wl_down_pids; the deferred bring-up in the main loop waits while any are left (bounded by
# WL_DOWN_WAIT_MAX_S). `$!` IS that shell: busybox setsid only forks when its caller is already a
# group leader, which a background job of this job-control-less script is not. A wrong pid would read
# as "finished" and simply fall back to the old unordered behaviour.
wl_prune_teardowns() {
  _alive=""
  for _pid in $wl_down_pids; do kill -0 "$_pid" 2>/dev/null && _alive="$_alive $_pid"; done
  wl_down_pids="${_alive# }"
}
# Bring wireless up now, or — while a teardown shell from wl_down_pids is still alive — ride the
# deferred handler in the main loop instead (it waits for that shell, capped at WL_DOWN_WAIT_MAX_S).
# Every edge that brings up with a teardown possibly still in flight goes through here; a bare
# wireless_up is only safe where no teardown can precede it. $1 = why, for the log. An
# already-pending deferral keeps its own deadline.
wl_up_or_defer() {
  wl_prune_teardowns
  if [ -n "$wl_down_pids" ] || airplay_busy; then
    echo "[sup] ${1:-bring-up} while the last wireless teardown (or AirPlay-only mode's) is still running -> deferring wireless_up behind it"
    [ -n "$wireless_rebring_at" ] || wireless_rebring_at=$(now)
    # Does the parked bring-up owe an A2 restore if it is wired-suppressed when it fires? Only if
    # it would NOT be suppressed had it run right now (wireless_up's first choke point): then a
    # cable that arrives before it fires is one that an immediate bring-up would have yielded to,
    # and the fire-time suppression must record what A2's rising edge no longer can (the stack is
    # already down). Already suppressed now = the "cable plugged before the presence edge" case,
    # which stays unrecorded exactly like the direct call below. The LATEST edge owns the
    # bring-up, so this overwrites; the deferred handler consumes it when it fires or drops.
    if ! hot_handover_enabled && phone_on_bus && ! wireless_owns_session; then
      _wl_defer_restore=0
    else
      _wl_defer_restore=1
    fi
  else
    _wl_defer_restore=0
    wireless_up
  fi
}

# ---- AirPlay-only mode (OCBM MODE_AIRPLAY, docs/ocbm/02_AIRPLAY_ONLY_MODE.md) ---------------------------
# A second, mutually exclusive use of the box, selected by the host app: ocbmd writes the request to
# /tmp/airplay_mode.cfg (gen=, ssid=, psk=, name=, ...) and removes it when the host leaves the mode or
# goes away. ocbmd keeps /tmp/host_present at 0 for as long as the file exists (it ends a projection
# session before writing it, and a CT_SUBSCRIBE removes it before presence can rise), so everything
# above and below in this file runs its ordinary host-GONE path while the mode is on: the CarPlay
# machinery needs no "AirPlay" case. This tick only adds the mode's own bring-up and teardown:
#   request appears -> the CarPlay stack must be down (carplayd, iap2d, btd, its AP), then
#                      /script/airplay_mode.sh up   (AP with the host's credentials via the radio seam, airplayd)
#   request changes -> down, then up with the new one
#   request gone    -> /script/airplay_mode.sh down (registered in wl_down_pids, so a CarPlay bring-up on
#                      the same edge waits behind it exactly as it waits behind wireless_down)
# One up/down at a time; a failed AP bring-up is retried every 10 s; a dead airplayd is restarted.
AIRPLAY_CFG=/tmp/airplay_mode.cfg
AIRPLAY_APF=/tmp/airplay_ap
# What is applied right now ("" = the mode is off). Adopted from the state file so a respawned
# supervisor neither restarts a running AirPlay session nor leaves a stale one up.
airplay_gen=$(sed -n 's/^gen=//p' "$AIRPLAY_APF" 2>/dev/null | head -1)
airplay_pid=""        # the airplay_mode.sh still running, if any
airplay_cleared=0     # 1 once this entry has asked the CarPlay stack to stop
airplay_wait=0        # ticks spent waiting for it
airplay_retry_at=0    # uptime of the next AP retry (0 = none pending)
airplay_dead=0        # consecutive ticks with the AP up and no airplayd
airplay_warned=0
# True from the moment a request is applied until its teardown has FINISHED: no CarPlay bring-up (wireless
# stack or wired arm) may start inside that window. wl_up_or_defer and the deferred handler wait on it.
airplay_busy() {
  [ -n "$airplay_gen" ] && return 0
  [ -n "$airplay_pid" ] && kill -0 "$airplay_pid" 2>/dev/null
}
airplay_run() {  # $1 = up | down | receiver
  setsid sh /script/airplay_mode.sh "$1" </dev/null >/dev/null 2>&1 &
  airplay_pid=$!
}
airplay_tick() {
  _ag=$(sed -n 's/^gen=//p' "$AIRPLAY_CFG" 2>/dev/null | head -1)
  [ -z "$_ag" ] && [ -z "$airplay_gen" ] && return 0   # not in the mode, none requested: the usual case
  if [ -n "$airplay_pid" ]; then
    kill -0 "$airplay_pid" 2>/dev/null && return 0
    airplay_pid=""
  fi
  if [ -n "$airplay_gen" ] && [ "$_ag" != "$airplay_gen" ]; then
    if [ -n "$_ag" ]; then echo "[sup] AirPlay-only mode: a new request replaces the applied one -> receiver + AP down first"
    else echo "[sup] AirPlay-only mode: request withdrawn -> receiver + AP down, AP config restored"; fi
    airplay_run down
    wl_down_pids="$wl_down_pids $airplay_pid"
    airplay_gen=""; airplay_cleared=0; airplay_wait=0; airplay_retry_at=0; airplay_dead=0
    return 0
  fi
  if [ -z "$airplay_gen" ]; then
    # Entering. A PREVIOUS tick must have seen presence down: its 1->0 edge is what runs the CarPlay
    # teardown (this tick runs before the edges), and a second one beside it would race it for the radio.
    [ "${last_p:-0}" = 1 ] && return 0
    if [ ! -f /script/airplay_mode.sh ]; then
      [ "$airplay_warned" = 0 ] && echo "[sup] AirPlay-only mode requested but /script/airplay_mode.sh is missing — INCOMPLETE OCBM install (Rule #1): reinstall the complete set; request ignored"
      airplay_warned=1
      return 0
    fi
    if [ "$airplay_cleared" = 0 ]; then
      airplay_cleared=1; airplay_wait=0
      echo "[sup] AirPlay-only mode requested (gen $_ag) -> CarPlay stack must be down first (carplayd, iap2d, btd, AP)"
      [ "$armed" = 1 ] && teardown
      pkill -x iap2d 2>/dev/null    # the wired holding pattern ends too; projection_up restarts it on the next arm
      wl_prune_teardowns
      [ -z "$wl_down_pids" ] && wireless_down "AirPlay-only mode"
    fi
    wl_prune_teardowns
    if { [ -n "$wl_down_pids" ] || carplayd_alive || wireless_running; } && [ "$airplay_wait" -lt 15 ]; then
      airplay_wait=$((airplay_wait + 1))
      return 0
    fi
    [ "$airplay_wait" -ge 15 ] && echo "[sup] AirPlay-only mode: the CarPlay stack is still not down after 15 s -> going on"
    echo "[sup] AirPlay-only mode: AP + receiver up (gen $_ag)"
    airplay_run up
    airplay_gen="$_ag"; airplay_dead=0; airplay_retry_at=0
    return 0
  fi
  # Steady state: the applied request is the wanted one.
  _aps=$(sed -n 's/^ap=//p' "$AIRPLAY_APF" 2>/dev/null | head -1)
  if [ "$_aps" = 2 ] && pgrep -x hostapd >/dev/null 2>&1; then
    airplay_retry_at=0
    if pidof airplayd >/dev/null 2>&1; then
      airplay_dead=0
    else
      airplay_dead=$((airplay_dead + 1))
      if [ "$airplay_dead" -ge 3 ]; then
        echo "[sup] AirPlay-only mode: airplayd is not running -> restarting it"
        airplay_run receiver
        airplay_dead=0
      fi
    fi
  elif radio_off; then
    : # CT_RADIO off took the radios down on purpose: no retry until the host lifts it
  elif [ "$airplay_retry_at" = 0 ]; then
    airplay_retry_at=$(( $(now) + 10 ))
    echo "[sup] AirPlay-only mode: the AP is not up (state ${_aps:-none}) -> retry in 10 s"
  elif [ "$(now)" -ge "$airplay_retry_at" ]; then
    airplay_retry_at=0
    airplay_run up
  fi
  return 0
}

write_healthy 0
echo "[sup] up; IDLE — gating the CarPlay session on $FLAG (waiting for a host app)"
WIRELESS_RESTART_FLAG=/tmp/wireless_restart   # ocbmd touches this on the CCPA tab's Restart-wireless / Forget
# Retry window for a wireless_up held for wired Android Auto (see the retry block in the main loop).
# The hold reads CLEAR exactly when no AA owner flag is set AND no AA-enabled Android phone is on the
# bus. During aa-bridge's AOAP switch both are false at once: the owner flag is claimed only AFTER
# prepare_accessory() returns (box/aa-bridge/src/main.rs, the set_owner(WiredAa) after the
# "armed while we prepared" re-checks), and after AOAP_START the phone is OFF the bus until it
# re-enumerates as 18d1:2d0x. aa-bridge tolerates that absence for wait_for_accessory(12 s), polled
# every 300 ms (main.rs `wait_for_accessory(Duration::from_secs(12))`) — so a slow but successful
# switch can look like a departure for up to ~12.3 s. (The other absences in that function are
# shorter: the stale-node reset is 800 ms + wait_for_android_phone(6 s); the ~18 s figure in its
# comments is those two waits back to back, with the phone visible between them.) The ANNOUNCE_WINDOW
# (30 s) and re-announce budget do not matter here: while announcing, the owner flag holds the hold.
# A supervisor tick is AT LEAST 1 s (the unconditional `sleep 1` at the bottom of the loop; loop work
# only lengthens it), so N consecutive clear observations span at least N-1 seconds. Need
# N-1 > 12.3 s plus slack for a slow GET_CONFIGURATION liveness probe -> N-1 = 14 -> N = 15.
# Cost: after a real unplug, wireless CarPlay comes back >= 14 s (typically ~15-16 s) later.
AA_ACCESSORY_WAIT_S=12  # = aa-bridge wait_for_accessory timeout; keep in step if that changes
WL_AA_RETRY_TICKS=$((AA_ACCESSORY_WAIT_S + 3))
_wl_held_for_aa=0       # set by wireless_up when it SUPPRESSED for wired Android Auto; cleared on any real pass
_wl_aa_clear_ticks=0
wireless_rebring_at=""                         # epoch(uptime) to re-bring-up after a requested restart
wl_down_pids=""         # detached wireless_down shells still running (ordering barrier, wl_prune_teardowns)
_wl_defer_restore=0     # the pending wireless_rebring_at deferral owes an A2 restore if it is wired-suppressed
                        # when it fires (set by wl_up_or_defer, consumed by the deferred handler)
_wl_up_deferred=0       # 1 only around the deferred handler's wireless_up call (read by its wired choke point)
WL_DOWN_WAIT_MAX_S=10   # cap on holding a due bring-up behind them: covers a bt_off queued behind a warm
                        # bt_on's ~8-10 s probe (radio_hal.sh do_bt_on). Budget against the app's rung-1
                        # recheck (RUNG1_RECHECK_MS = 35 s, host/gm_ccpa/.../SessionSupervisor.kt): the
                        # measured rung-1 -> iPhone-BT span there is 19.6 s and ALREADY contains the app's
                        # 2 s off->on gap, the on-edge tick and the 4 s deferral, so the bring-up proper is
                        # ~13 s. Worst case with this cap: 2 s + <=1 s edge tick + 4 s deferral + 10 s cap
                        # + <=1 s handler tick + ~13 s = ~31 s, ~4 s under the 35 s (and any BT_PHASE
                        # progress stands the ladder down earlier). Only the cap and the 4 s are ours; do
                        # not grow either.
_wl_dead_ticks=0        # consecutive ticks the wireless stack looked lost while it should be up (liveness)
_wl_live_next=0         # uptime before which the liveness check may not restart the stack again
_wl_live_back=30        # its backoff: 30 s, doubling to 300 s, back to 30 s after 120 s healthy
_wl_live_ok_since=0     # uptime the stack was last seen healthy from (for that backoff reset)
WL_LIVENESS_TICKS=5     # >= 5 s lost before acting: covers btd's own down->up at bring_up
wireless_was_owner=0    # tracks wireless_owns_session across ticks (see the reset check below)
last_r=0                # tracks the CT_RADIO inhibit flag across ticks (docs/carplay/04_CAPABILITIES_AND_CONFIG.md radio gating)

# Startup reconciliation (docs/carplay/04_CAPABILITIES_AND_CONFIG.md radio gating, gap G3): a respawned supervisor starts with
# last_p="" and never sees a 1->0 edge, so a crash between GONE and teardown would strand radios
# ON with no app. If the app is absent but any radio state is up, reconcile once now. No-op on a
# clean boot (boot chain raises no radios).
# A power cut during AirPlay-only mode (stock layout: /etc is flash) leaves that mode's SSID and passphrase
# in /etc/hostapd.conf with the pristine copy beside it. Put it back before any CarPlay bring-up can
# hand those credentials to a phone in 0x5703.
if [ -z "$airplay_gen" ] && [ ! -f "$AIRPLAY_CFG" ] && [ -f /etc/hostapd.conf.pre_airplay ]; then
  mv /etc/hostapd.conf.pre_airplay /etc/hostapd.conf && echo "[sup] restored /etc/hostapd.conf (AirPlay-only mode ended without its teardown)"
fi
# (Not while AirPlay-only mode is on or being left: that AP is airplay_tick's, which adopted its state
# above and takes it down itself when the request is gone.)
if [ "$(cat "$FLAG" 2>/dev/null)" != 1 ] && [ -z "$airplay_gen" ] && [ ! -f "$AIRPLAY_CFG" ]; then
  if wireless_running || pgrep -x hostapd >/dev/null 2>&1 || hciconfig hci0 2>/dev/null | grep -q "UP"; then
    echo "[sup] startup reconciliation: app absent but radio state up -> wireless_down (stranded by a prior crash)"
    wireless_down
  fi
fi

while :; do
  # Read presence, acting only on a DEFINITE 0/1 — an empty/partial read (or missing file) keeps the
  # last state rather than flapping. (ocbmd writes the flag atomically, so this is defensive.)
  p=$(cat "$FLAG" 2>/dev/null)

  # AirPlay-only mode (host-selected, mutually exclusive with everything below). FIRST in the tick, before
  # the presence edges: when the host goes from AirPlay-only back to projection, ocbmd removes the request
  # and then raises presence, and the AP teardown started here must already be in flight (airplay_busy)
  # when the 0->1 edge below asks for the CarPlay stack, or that bring-up would find the AirPlay AP
  # "already converged" and then lose it to the teardown. Entering waits for the opposite order: it
  # starts only once a PREVIOUS tick has handled the 1->0 edge (last_p), i.e. after the CarPlay teardown.
  airplay_tick

  # docs/wireless/00_WIRELESS_CARPLAY.md #1.3 (extended, review finding 2026-07-24): `wireless_down`'s own branch already resets
  # saw_paired/saw_record/healthy when IT tears a wireless session down — but a wireless session can
  # ALSO end via `teardown_av_layer()` (crates/vendor/wireless/src/av.rs, called on preempt/shutdown),
  # which removes /tmp/carplay_transport directly without ever calling wireless_down. Without this
  # edge-detect, that second exit path left stale healthy=1/saw_record=1 latched — the supervisor would
  # keep publishing phase=STREAMING (and /tmp/session_healthy=1) for a session that already ended,
  # until happenstance triggered a wired arm() to reset them (never, if no USB phone is attached).
  # Checked every tick, transport-agnostic of WHICH exit path fired.
  if wireless_owns_session; then
    wireless_was_owner=1
  elif [ "$wireless_was_owner" = 1 ]; then
    wireless_was_owner=0
    echo "[sup] wireless session ended (transport flag cleared) -- resetting health state"
    saw_paired=0; saw_record=0; healthy=0; established_since=0; write_healthy 0
  fi

  # (C) Stale-flag watchdog (dual-transport self-heal): /tmp/carplay_transport is only ever cleared by
  # btd's teardown_av_layer() (av.rs) on a CLEAN SIGTERM. A wireless session that dies
  # WITHOUT that (crash / SIGKILL / OOM — panic=abort does no unwinding) leaves the flag stuck at
  # "wireless" forever, which suppresses the ENTIRE wired path (arm/kill_session/escalate all gate on
  # wireless_owns_session). If the flag says wireless but NEITHER btd NOR any carplayd is
  # alive for STALE_FLAG_N consecutive ticks, the owning session is provably gone — clear the orphaned
  # flag. Consecutive (not instant) so we never race a btd momentarily between claims or an
  # carplayd mid-(re)spawn. Requiring carplayd ALSO dead keeps this maximally conservative: it never
  # clears a flag while any carplayd could still be serving a screen (the preempt edge above handles a
  # live-but-superseded wireless session when a real wired cable appears).
  if wireless_owns_session && ! wireless_running && ! carplayd_alive; then
    stale_flag_ticks=$((stale_flag_ticks + 1))
    if [ "$stale_flag_ticks" -ge "$STALE_FLAG_N" ]; then
      echo "[sup] STALE transport flag: 'wireless' with no btd/carplayd for $stale_flag_ticks ticks -> clearing (self-heal, no reboot)"
      rm -f /tmp/carplay_transport
      stale_flag_ticks=0
    fi
  else
    stale_flag_ticks=0
  fi

  # CCPA-tab wireless restart (ocbmd sets the flag for Restart-wireless, Forget-all, Forget-device): tear
  # btd down now, then re-bring-up a few ticks later (once it's actually gone) if a host is
  # still present. This is how the app's box controls + a forget (reload with cleared keys) take effect.
  if [ -f "$WIRELESS_RESTART_FLAG" ]; then
    rm -f "$WIRELESS_RESTART_FLAG"
    echo "[sup] wireless restart requested (CCPA tab)"
    wireless_down
    wireless_rebring_at=$(( $(now) + 4 ))
  fi
  wl_prune_teardowns   # every tick, so a long-finished shell's pid can never be mistaken for a recycled one
  if [ -n "$wireless_rebring_at" ] && [ "$(now)" -ge "$wireless_rebring_at" ]; then
    # Hold while a teardown shell is still running (its bt_off has not finished) —
    # unless it has overrun the cap, then say so and go anyway rather than never bringing up.
    # ...and never while AirPlay-only mode still holds the AP (airplay_busy), which is not a hung bt_off
    # to give up on after 10 s: its teardown kills hostapd. Bounded all the same, at 30 s.
    if airplay_busy && [ "$(now)" -lt $(( wireless_rebring_at + 30 )) ]; then
      :
    elif [ -z "$wl_down_pids" ] || [ "$(now)" -ge $(( wireless_rebring_at + WL_DOWN_WAIT_MAX_S )) ]; then
      [ -n "$wl_down_pids" ] && echo "[sup] wireless teardown still running ${WL_DOWN_WAIT_MAX_S}s past the deferred bring-up -> not waiting any longer"
      wireless_rebring_at=""
      # Hand wireless_up the parked bring-up's restore obligation (wl_up_or_defer); consumed here
      # whether it fires or is dropped for a host that left, so it can never leak to another caller.
      _wl_up_deferred="$_wl_defer_restore"; _wl_defer_restore=0
      [ "${last_p:-0}" = 1 ] && wireless_up
      _wl_up_deferred=0
    fi
  fi

  # App-commanded radio inhibit edges (CT_RADIO -> /tmp/radio_off, docs/carplay/04_CAPABILITIES_AND_CONFIG.md radio gating). Flag
  # appeared -> radios down NOW (wireless_down's docs/wireless/00_WIRELESS_CARPLAY.md #1.4 guard protects a wired-owned
  # carplayd). Flag cleared -> bring-up rides the existing 4 s wireless_rebring_at deferral, NOT a
  # direct wireless_up: (a) a quick off->on toggle must not race the off-edge's detached teardown
  # (same class the Restart-wireless deferral exists for), and (b) go_idle clears this flag and
  # host_present in the same instant, so an on-edge can arrive on the very tick the app went away
  # with last_p still stale — the deferred handler re-checks presence at fire time.
  if radio_off; then r=1; else r=0; fi
  if [ "$r" = 1 ] && [ "$last_r" != 1 ]; then
    echo "[sup] CT_RADIO off -> tearing radios down (app-commanded)"
    wireless_down
  fi
  if [ "$r" = 0 ] && [ "$last_r" = 1 ]; then
    echo "[sup] CT_RADIO on -> scheduling radio bring-up (deferred past teardown settle)"
    wireless_rebring_at=$(( $(now) + 4 ))
  fi
  last_r="$r"

  # presence 0->1 edge accounting (input to the flap detector) + app-driven wireless bring-up/teardown
  case "$p" in
    0|1)
      if [ "$p" = 1 ] && [ "$last_p" != 1 ]; then
        edge_ts="$edge_ts $(now)"
        # host appeared: bring wireless up alongside the always-on wired path (gated). If the teardown
        # from the last 1->0 is still running (ocbmd's REARM_HOLD and the app's heartbeat re-SUBSCRIBE
        # put this edge ~2 s behind it), ride the deferred handler above instead, which waits for that
        # shell — otherwise this bt_on can beat its bt_off to the radio lock (wl_prune_teardowns).
        wl_up_or_defer "host PRESENT"
      fi
      if [ "$p" = 0 ] && [ "$last_p" = 1 ]; then
        wireless_down    # host went away: idle the wireless radios (wired baseline stays ready)
        _wl_held_for_aa=0; _wl_aa_clear_ticks=0   # the next 0->1 edge owns bring-up again
        # A2 forgets its wired/yielded view too: the returning 0->1 edge owns the bring-up, so an A2
        # falling edge firing on that same return (cable pulled while the app was away) must not
        # run a second, concurrent restore of a stack that edge is already bringing up.
        _a2_state=0
      fi
      last_p="$p"
      ;;
  esac

  case "$p" in
    1)
      # Phone-presence gate (2026-07-12): with a host present, check the bus EVERY tick. No iPhone
      # = a legitimate WAIT state — do NOT attempt projection, do NOT count failures, and above all
      # do NOT escalate the ladder (phone_resets/L2 fired at an intentionally-absent phone were what
      # wedged the staged-timing tests). The moment the phone appears, arm IMMEDIATELY (clear any
      # backoff) — this is the plug-triggered retry that cuts plug→pixels to protocol time.
      if phone_on_bus; then
        phone_absent_ticks=0
        write_phone_flag 1
        if [ "$phone_waiting" = 1 ]; then
          phone_waiting=0
          proj_fails=0
          backoff_until=0
          if wired_phone_present; then
            echo "[sup] iPhone appeared on the bus — arming NOW"
          else
            echo "[sup] phone present over wireless — no wired arm"
          fi
        fi
      else
        # Debounce (3 ticks ≈ 3 s): the role-switch transition briefly reads as absent in BOTH modes
        # (device detached, gadget not yet CONFIGURED) — never flicker a false "waiting for phone".
        phone_absent_ticks=$(( ${phone_absent_ticks:-0} + 1 ))
        if [ "$phone_absent_ticks" -ge 3 ]; then
          write_phone_flag 0
          if [ "$armed" = 1 ]; then
            : # mid-session unplug: let the health/death paths handle teardown naturally
          else
            [ "$phone_waiting" != 1 ] && echo "[sup] host PRESENT, no phone (wired or wireless) — waiting (no escalation)"
            phone_waiting=1
          fi
        fi
      fi
      # (A) Dual-transport preempt edge — GATED on the opt-in Hot-Handover lever (default OFF = Standard,
      # spec-conformant: a cable plugged into a live wireless session is left charge-only, wireless keeps
      # running). Only when the host enables `hot_handover: true` does a genuine wired iPhone on the USB bus
      # preempt a wireless session. The guard's wired_iphone_on_usb() is the RAW 05ac bus probe, NOT
      # wireless_owns_session (the flag that can lie), so this fires ONLY for a real cable and never during a
      # healthy wireless-only session. preempt_wireless_for_wired() returns only once the flag is clear, so
      # the wired arm path below then runs (wireless_owns_session is now false).
      if hot_handover_enabled && wireless_owns_session && wired_iphone_on_usb; then
        preempt_wireless_for_wired
      fi
      # (A2) STANDARD-MODE RADIO GATING — the mirror of (A), owner directive 2026-08-11.
      #
      # (A) stops a cable PREEMPTING a live wireless session when Hot-Handover is off. Nothing did the
      # reverse: `wireless_down` is gated on HOST PRESENCE ("no head-unit app means no possible
      # session"), so once a wireless session ended and a wired one armed, hostapd kept beaconing,
      # wlan0 stayed up and hci0 stayed powered for the whole wired session — observed on a 528 MHz
      # single core as "serious performance issues".
      #
      # EDGE-TRIGGERED, DELIBERATELY. Every other `wireless_down` caller in this file fires on an edge
      # (host 1->0, CT_RADIO, the restart flag, startup reconciliation). An earlier revision of this
      # block evaluated a LEVEL every tick, which is unsafe here: `wireless_down` is a detached
      # `setsid` doing `sleep 1` + `wlan_off.sh` (which `rmmod moal` / `rmmod mlan`), so it stays
      # in-flight for seconds while `wireless_stack_up` is still true. A level trigger therefore
      # spawns a new teardown every second and stacks concurrent rmmods on the same module — the
      # driver-wedge class `wireless_up`'s own `wireless_running && return` guard exists to avoid.
      #
      # PREDICATE: `phone_on_bus`, NOT `wired_iphone_on_usb`. The raw probe greps Apple VID 05ac and
      # its own comment says what that means: "once a phone role-switches into projection it stops
      # enumerating as 05ac ... so this matches a FRESHLY-plugged cable — exactly the preempt trigger
      # — not an already-projected wired session." That is the opposite of the window A2 needs, and
      # using it made A2 a self-cancelling oscillator: tear down on plug, then `projection_up.sh`
      # switches the gadget to 08e4, 05ac vanishes, the falling edge restores the radios for the rest
      # of the wired session. `phone_on_bus` was hardened in July for this same class of bug and
      # covers both modes; its `wireless_owns_session` clause is unreachable under the negation below.
      _a2_want=0
      if ! hot_handover_enabled && phone_on_bus && ! wireless_owns_session; then
        _a2_want=1
      fi
      if [ "$_a2_want" != "${_a2_state:-0}" ]; then
        if [ "$_a2_want" = 1 ]; then
          # RISING edge: a wired session now owns the box. Claim the restore obligation ONLY if a
          # teardown actually ran — setting it unconditionally made A2 "restore" a stack it had never
          # touched, fighting the host-presence edge that owns bring-up.
          if wireless_stack_up; then
            wireless_down "WIRED session active + Hot-Handover OFF (radios yield to the cable)"
            radios_yielded_to_wired=1
          fi
        elif [ "${radios_yielded_to_wired:-0}" = 1 ]; then
          # FALLING edge: cable gone, or Hot-Handover was switched on. Test the guards BEFORE clearing
          # the flag — clearing first meant a restore could be dropped and the radios left down for
          # the rest of the app session with no way back short of an app reconnect.
          if wireless_enabled; then
            radios_yielded_to_wired=0
            echo "[sup] wired session ended -> restoring the wireless stack"
            # Through the teardown barrier: the rising edge's wireless_down is a detached shell, and a
            # cable that appears and vanishes inside its ~2-3 s puts this restore inside it — the
            # same bt_on-beats-bt_off race the presence edge defers around. The deferred handler
            # re-checks last_p (=1 here, set before this case) and wireless_up re-runs every choke
            # point at fire time, so a host that leaves first drops the deferral cleanly.
            wl_up_or_defer "wired session ended"
          fi
        fi
        _a2_state="$_a2_want"
      fi
      # Wireless liveness (2026-10-30 stress test). Every wireless_up caller is an EDGE, so a btd that
      # died while the host stayed present (measured: `kill -9` -> never restarted, hci0 left UP PSCAN
      # ISCAN with no SDP server, RFCOMM listener or SSP agent), or a controller powered off under a
      # running btd (measured: `hciconfig hci0 down` -> the reconnect loop failed "Host is unreachable"
      # every 60 s for good; nothing in btd re-powers it, and a bare re-power would come back with
      # Class 0x000000 and an EIR without the iAP2/CarPlay UUIDs) left the box silent until the next
      # app reconnect. Only when the stack SHOULD be up and nothing is mid-transition; the restart is
      # the Restart-wireless path (full bring-up: radio seam, then btd's own class/name/EIR), with a
      # 30 -> 300 s backoff so a dead controller is retried, never hammered. Never while a WIRED
      # iPhone owns the box: A2 (Hot-Handover off) took the radios down on purpose, and with
      # Hot-Handover on preempt_wireless_for_wired SIGTERMed btd on purpose (the `phone_on_bus &&
      # ! wireless_owns_session` clause; `_a2_state` alone does not cover the Hot-Handover case).
      if [ "${last_p:-0}" = 1 ] && wireless_enabled && ! radio_off && [ -z "$wl_down_pids" ] \
         && [ -z "$wireless_rebring_at" ] && [ "${_wl_held_for_aa:-0}" = 0 ] \
         && [ "${_a2_state:-0}" = 0 ] && ! aa_owns_session \
         && ! { phone_on_bus && ! wireless_owns_session; }; then
        if ! wireless_running; then
          _wl_lost="btd not running"
        elif pgrep -x /usr/sbin/btd >/dev/null 2>&1 && command -v hciconfig >/dev/null 2>&1 \
             && ! hciconfig hci0 2>/dev/null | grep -q "UP RUNNING"; then
          _wl_lost="hci0 not UP RUNNING under a running btd"
        else
          _wl_lost=""
        fi
        if [ -n "$_wl_lost" ]; then
          _wl_dead_ticks=$((_wl_dead_ticks + 1)); _wl_live_ok_since=0
          if [ "$_wl_dead_ticks" -ge "$WL_LIVENESS_TICKS" ] && [ "$(now)" -ge "$_wl_live_next" ]; then
            echo "[sup] wireless stack lost while the host is present ($_wl_lost, ${_wl_dead_ticks}s) -> restarting it (next retry no sooner than ${_wl_live_back}s)"
            wireless_down "wireless liveness ($_wl_lost)"
            wireless_rebring_at=$(( $(now) + 4 ))
            _wl_live_next=$(( $(now) + _wl_live_back ))
            _wl_live_back=$((_wl_live_back * 2)); [ "$_wl_live_back" -gt 300 ] && _wl_live_back=300
            _wl_dead_ticks=0
          fi
        else
          _wl_dead_ticks=0
          [ "$_wl_live_ok_since" = 0 ] && _wl_live_ok_since=$(now)
          [ $(( $(now) - _wl_live_ok_since )) -ge 120 ] && _wl_live_back=30
        fi
      else
        _wl_dead_ticks=0
      fi
      # Liveness self-heal for the wireless AA pump, the analogue of arm_aa's per-tick relaunch.
      # wireless_up() reaches arm_aa_wireless only on a genuine bring-up (its own `wireless_running`
      # idempotence guard returns first otherwise), so without this a crashed pump would stay dead
      # until the next app reconnect. Internally silent + pgrep-guarded, so a tick costs one pgrep.
      wireless_running && arm_aa_wireless
      # EXTRA (2026-10-19): retry a wireless bring-up that wireless_up SUPPRESSED for wired Android
      # Auto, once the hold has been clear (no wired-aa/wireless-aa owner, and no AA-enabled Android
      # phone on the bus) for WL_AA_RETRY_TICKS consecutive ticks. wireless_up re-runs every one of
      # its own choke points (radio_off, wireless:false, wired-iPhone, the AA hold itself), so this
      # can only ever do what a fresh host-present edge would have done. Debounced because the AOAP
      # switch briefly drops the phone off the bus and an undebounced retry would raise BT pairing in
      # exactly the window the AA choke point exists to close; WL_AA_RETRY_TICKS is derived from
      # aa-bridge's own re-enumeration timeout (see its definition above the loop). It does NOT fire
      # while a `wireless_rebring_at` deferral is pending (Restart-wireless / Forget / CT_RADIO on):
      # that deferral exists to let wireless_down's detached rmmod teardown finish, and it calls
      # wireless_up itself when it expires — which either brings the stack up or re-holds (and so
      # restarts the streak).
      if [ "$_wl_held_for_aa" = 1 ]; then
        if aa_owns_session || { android_phone_on_bus && aa_enabled; }; then
          _wl_aa_clear_ticks=0
        else
          _wl_aa_clear_ticks=$((_wl_aa_clear_ticks + 1))
          if [ "$_wl_aa_clear_ticks" -ge "$WL_AA_RETRY_TICKS" ] && [ -z "$wireless_rebring_at" ]; then
            _wl_held_for_aa=0; _wl_aa_clear_ticks=0
            echo "[sup] wired Android Auto hold clear for $WL_AA_RETRY_TICKS ticks -> retrying the suppressed wireless bring-up"
            wireless_up
          fi
        fi
      fi
      if airplay_busy; then
        : # AirPlay-only mode is still coming down (host went back to projection): arm on a later tick
      elif aa_owns_session; then
        # Android Auto owns ci_hdrc.0 right now (aa-bridge holds a live AOAP link + the wired-aa owner
        # flag). Hands off entirely: no projection_up, no arm(), no escalation — aa-bridge self-manages
        # its session and the step-1 guards already suppress kill_session/escalate. (docs/androidauto/02_ARBITRATION.md.)
        :
      elif android_phone_on_bus && ! wired_iphone_on_usb && ! carplay_session_live \
           && aa_enabled && ! wireless_owns_session; then
        # An Android phone (not an iPhone) is on the bus and AA is enabled -> SELECT Android Auto:
        # launch/relaunch the bridge. Runs before the CarPlay arm path so an Android phone never burns
        # a projection_up(05ac) attempt (audit scenario 2), and defers to a live wireless session.
        arm_aa
      elif wireless_owns_session; then
        # docs/wireless/00_WIRELESS_CARPLAY.md #1.3: a live wireless session owns carplayd right now. `armed` stays 0 for the whole
        # duration (arm()/kill_session()/escalate() all suppress themselves against wireless), so
        # WITHOUT this branch the wired logic below would keep calling arm() — which returns 1 here —
        # churn proj_fails, and eventually fire escalate("projection-failure") against a session the
        # wired supervisor doesn't manage; the phase would also misreport ARMING/IDLE instead of
        # STREAMING for a perfectly healthy wireless session. Track ITS health independently instead:
        # no arm attempts, no escalation, just milestone scanning (transport-scoped inside
        # scan_milestones) so `healthy=1` — and therefore the STREAMING phase below — can actually be
        # reached for a wireless session.
        scan_milestones
      elif [ "$armed" = "0" ] && { [ "$phone_waiting" = 1 ] || ! wired_phone_present; }; then
        # Waiting for the phone — publish phase below, skip arm/escalation entirely. A WIRED arm needs a
        # wired iPhone actually on the bus, not merely "absent not yet debounced": `phone_waiting` only
        # sets after 3 absent ticks, and it starts at 0 and is cleared by a live wireless session, so on
        # the first ticks after a host-present edge, or after the wireless transport flag clears, the
        # old gate fell through to arm() with no phone at all (projection_up -> "BOX MISCONFIGURED",
        # 2026-11-30 box log). Role-switch transients cannot hit this: armed=1 by then.
        :
      elif [ "$armed" = "0" ]; then
        if [ "$(now)" -ge "$backoff_until" ]; then
          arm; _armrc=$?
          if [ "$_armrc" = 0 ]; then
            proj_fails=0
          elif [ "$_armrc" = 2 ]; then
            # BOX MISCONFIGURED. Deterministic: it will fail identically on every retry, so counting
            # it toward PROJ_AT would march a healthy phone through phone_reset -> ocbmd restart ->
            # REBOOT and change nothing (measured 2026-08-27, two L1 resets for a missing binary).
            # Retry slowly so a fix pushed to the box is still picked up without a reboot, and say so
            # once a minute rather than every second.
            proj_fails=0
            if [ "$(now)" -ge "${env_fault_log_until:-0}" ]; then
              echo "[sup] NOT escalating: the box is misconfigured, not the phone — see the [proj] line above"
              env_fault_log_until=$(( $(now) + 60 ))
            fi
            backoff_until=$(( $(now) + 15 ))
          else
            # projection bring-up failed (e.g. iPhone not enumerating as 05ac after a disturbance).
            # Count it; after PROJ_AT in a row, escalate into the ladder so phone_reset re-enumerates
            # the iPhone (docs/carplay/02_SESSION_LIFECYCLE.md #1 — the gap that forced a manual reboot during the P0 deploy).
            proj_fails=$((proj_fails + 1))
            echo "[sup] projection bring-up failed (#$proj_fails)"
            if [ "$proj_fails" -ge "$PROJ_AT" ]; then
              escalate "projection-failure"
              proj_fails=0
            else
              backoff_until=$(( $(now) + 4 ))
            fi
          fi
        fi
      elif ! pgrep -x carplayd >/dev/null 2>&1 || ! pgrep -x iap2d >/dev/null 2>&1; then
        # either session daemon died while PRESENT -> re-ARM. Was three (carplayd,
        # iap2d); rx-connect is now a thread inside carplayd, so its death is carplayd's death.
        # (docs/wireless/00_WIRELESS_CARPLAY.md #1.1 hygiene: -x matches the process name, not -f's full-argv substring — avoids the
        # same false-match class already fixed in av.rs's Rust `running()`, e.g. a log tail/grep/editor
        # with "carplayd" in its own argv suppressing a needed re-ARM.)
        dead=""; for d in carplayd iap2d; do pgrep -x "$d" >/dev/null 2>&1 || dead="$dead $d"; done
        fails=$((fails + 1))
        back=$((fails * 5)); [ "$back" -gt 30 ] && back=30
        backoff_until=$(( $(now) + back ))
        echo "[sup]$dead exited while PRESENT -> re-ARM after ${back}s (fail #$fails)"
        armed=0
        write_healthy 0
      else
        # armed + carplayd alive: derive establishment health, detect a stall
        scan_milestones
        if [ "$saw_record" = 0 ] && [ "$(now)" -ge "$estab_deadline" ]; then
          stuck_fails=$((stuck_fails + 1))
          echo "[sup] ESTABLISHMENT STALL (#$stuck_fails): ARMED but no RECORD within grace (paired=$saw_paired)"
          if [ "$stuck_fails" -ge "$L1_AT" ]; then
            escalate "establishment-stall"
          else
            kill_session; armed=0; write_healthy 0   # soft re-ARM (below L1 threshold)
            backoff_until=$(( $(now) + 2 ))
          fi
        fi
      fi
      ;;
    0)
      [ "$armed" = "1" ] && teardown
      apply_pending   # idle boundary — apply any deferred peer-store mutation (#25)
      ;;
    *) : ;;  # empty/unexpected read -> keep last state
  esac

  # --- presence-flap detector (the docs/carplay/02_SESSION_LIFECYCLE.md signature) -> escalation ladder ---
  prune_edges
  if [ "$edge_count" -ge "$FLAP_N" ] && [ "$(now)" -ge "$backoff_until" ]; then
    echo "[sup] flapping: $edge_count present-edges in ${FLAP_WINDOW}s"
    escalate "flapping"
  fi

  # --- counter reset: ONLY on a confirmed-established session held >= CONFIRM_HOLD (never in teardown) ---
  if [ "$healthy" = 1 ] && [ "$established_since" != 0 ] \
     && [ $(( $(now) - established_since )) -ge "$CONFIRM_HOLD" ]; then
    if [ "$stuck" != 0 ] || [ "$stuck_fails" != 0 ] || [ "$fails" != 0 ] \
       || [ "$l1_tries" != 0 ] || [ "$l2_tries" != 0 ]; then
      echo "[sup] session healthy ${CONFIRM_HOLD}s+ — clearing STUCK counters"
    fi
    stuck=0; stuck_reason=""; stuck_fails=0; fails=0; proj_fails=0; edge_ts=""; l1_tries=0; l2_tries=0
    # a confirmed-good session clears the persistent L3 reboot budget (the reboot cycle recovered)
    if [ -s "$REBOOT_BUDGET" ] && [ "$(cat "$REBOOT_BUDGET" 2>/dev/null)" != 0 ]; then
      rm -f "$REBOOT_BUDGET"; sync; echo "[sup] confirmed-good session — cleared L3 reboot budget"
    fi
    established_since=0   # one-shot clear so we don't re-log every tick while healthy
  fi

  # --- publish the canonical lifecycle verdict (#26) ---
  if   [ "$stuck" = 1 ];                                    then ph=STUCK;        rs="$stuck_reason"
  elif [ "$healthy" = 1 ];                                  then ph=STREAMING;    rs=""
  elif [ "$l1_tries" != 0 ] || [ "$l2_tries" != 0 ];       then ph=RECOVERING;   rs="self-heal l1=$l1_tries l2=$l2_tries"
  elif [ "$armed" = 1 ];                                    then ph=ESTABLISHING; rs="paired=$saw_paired"
  elif [ "$phone_waiting" = 1 ] && [ "${last_p:-0}" = 1 ]; then ph=WAITING_PHONE; rs="plug in the iPhone"
  elif [ "${last_p:-0}" = 1 ];                             then ph=ARMING;       rs=""
  else                                                          ph=IDLE;         rs=""
  fi
  # transition ring (#30): one line per PHASE change (never per tick), uptime-stamped for correlation;
  # count-bounded in bound_logs (NOT the lossy byte-tail, so a flap's ONSET survives).
  if [ "$ph" != "$last_phase" ]; then
    printf 't=%s %s -> %s reason=%s\n' "$(now)" "${last_phase:-BOOT}" "$ph" "$rs" >> "$RING" 2>/dev/null
    last_phase="$ph"
  fi
  write_state "$ph" "$rs"

  # ocbmd liveness escalation (rate-limited, independent of the phone-session ladder above — a
  # wedged ocbmd blocks the USB control plane regardless of phone/session state).
  if ocbmd_wedged; then
    _now=$(now)
    if [ $((_now - wedge_escalate_ts)) -ge "$WEDGE_RATE_LIMIT" ]; then
      wedge_escalate_ts=$_now
      _old_pid=$(pidof ocbmd 2>/dev/null)
      echo "[sup] ocbmd wedged (alive mtime stale >=1min, gadget CONFIGURED, pid=$_old_pid) — L2 restart" >> /tmp/box.log
      restart_ocbmd_daemon
      _waited=0
      while [ "$_waited" -lt 10 ]; do
        _new_pid=$(pidof ocbmd 2>/dev/null)
        case " $_new_pid " in
          *" $_old_pid "*) ;;
          *) _old_pid="" ;;
        esac
        [ -z "$_old_pid" ] && break
        sleep 1
        _waited=$((_waited + 1))
      done
      if [ -n "$_old_pid" ]; then
        echo "[sup] ocbmd unkillable (kernel wait) — L3 reboot" >> /tmp/box.log
        tail -c 262144 /tmp/box.log > /script/box_crash.log 2>/dev/null  # survives the reboot; ocbm_boot.sh streams it
        sync; reboot
      fi
    fi
  fi

  tick=$((tick + 1))
  [ $((tick % 30)) -eq 0 ] && bound_logs
  sleep 1
done
