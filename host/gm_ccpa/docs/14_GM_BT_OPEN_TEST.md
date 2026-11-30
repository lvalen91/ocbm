# 14 — Open test handoff: CarPlay over the GM radio's own Bluetooth

**Status: ANSWERED, and shipped as Mode B (2026-11-29).** §1's question is settled: an unprivileged app can use
the GM radio's own Bluetooth stack, end to end, for a real CarPlay session, leaving the CCPA out of the picture
entirely. The probe work this file tracked (§2, §5, §8) became `zeno.gmccpa.bt.BtDirectController` and
`Iap2Driver`, now a selectable, experimental second connection mode (`AppMode.BT_DIRECT`) in the shipping app —
see [`04_SYSTEM_MODEL.md`](04_SYSTEM_MODEL.md) §1a for the architecture. Unlike the BENCH rows below (§2.5-§2.8,
§8), which used a Raspberry Pi/BlueZ peer and no Apple hardware, **Mode B has been device-proven against a real
iPhone**: Bluetooth pairing, MFi cert/sign (the app's own bundled AuthV3 test signer), the Wi-Fi handoff and a
full live CarPlay session (real video, audio and touch) over the vehicle hotspot, with a self-generated,
non-Apple-issued test credential. That closes stages P1-P5 of §5 for the no-real-iPhone caveat; P2's remaining
open half (whether a real iPhone offers "Use CarPlay" unprompted, vs. being paired through the radio's own
Bluetooth settings) and P6 (reconnect reliability) are current limitations, listed in §9. The rest of this file
(the BlueZ/Pi BENCH rows) stands as the platform-mechanics record that Mode B was built from; it is not
superseded, only completed.

## 1. Question

Can an unprivileged app use the GM radio's Bluetooth stack for CarPlay discovery and iAP2, leaving the CCPA as the
MFi source only? (The original framing of this question kept the CCPA for MFi; Mode B, below, went further and
answered the larger question of dropping the CCPA for MFi too, with its own bundled signer.)

## 2. What is known

Evidence labels: **CODE** = decompiled from a Y181 system image (not run); **CODE-Y175** = decompiled from a Y175
system image (not run); **VALUES** = calibration databases and override payloads; **LOG** = a saved Y181 truck log;
**RECORD** = owner notes or recollection; **EXTERNAL** = another project's reports; **INFERRED** = not shown directly;
**BENCH** = live-tested this session (2026-11-28) against the real Y175 bench radio, via ADB, with an installed
unprivileged test APK and external Bluetooth-capable devices — not inferred, not decompiled, actually run and
observed. The BENCH testing was done from a separate Claude Code session attached to this same physical hardware,
working in a different project's tree (`gminfo_resources`, not this `ocbm` repo); it used no real iPhone — the
external peer was a Raspberry Pi running stock BlueZ and a Linux workstation. Firmware images, logs and notes are
kept outside this repo. Many reader apps differ between Y175 and Y181: match the label to the radio under test.
Confirmed build fingerprint for the BENCH results below: `gm/full_gminfo37_gb/gminfo37:12/W213E-Y175.5.2-SIHM22B-383.1/213:user/release-keys`.

### 2.1 GM publishes CarPlay discovery with the public Android API (CODE)

`CarService`, `com.gm.bluetooth.impl.BtWPTransportImpl` and `BtRfcommServer`, call
`BluetoothAdapter.listenUsingRfcommWithServiceRecord` under the service name `iAP2`:

| Use | UUID | Same as `05` §1 |
|---|---|---|
| Extra listener, opened first (CarPlay marker, passed as an EIR UUID) | `d31fbf50-5d57-2797-a240-41cd484388ec` | yes, EIR marker |
| Accepting listener (accessory iAP2) | `00000000-deca-fade-deca-deafdecacaff` | yes, EIR iAP2 UUID |
| Outbound `createRfcommSocketToServiceRecord` to the phone | `00000000-deca-fade-deca-deafdecacafe` | separate use |

- The Java socket path in `Bluetooth.apk` (`BluetoothSocketManagerBinder`) checks the calling user (system, active or
  managed) and the Bluetooth connect permission. No package allowlist or privileged permission was seen there. Native
  code and SELinux enforcement were not checked (code-level claim, unchanged).
- BENCH: this is now confirmed end-to-end on the Y175 bench unit, not just read from code. An ordinary sideloaded app
  holding only `BLUETOOTH_CONNECT`, `BLUETOOTH_SCAN`, `BLUETOOTH_ADVERTISE` (no privileged/signature permission, no
  shared UID) called `BluetoothAdapter.listenUsingInsecureRfcommWithServiceRecord()` under the real accessory iAP2
  UUID `00000000-deca-fade-deca-deafdecacaff` and it worked: the SDP record was externally discovered via
  `sdptool browse` from a bonded external Linux BlueZ device and connected over RFCOMM, with bidirectional data
  confirmed byte-for-byte both ways. The reverse direction also worked: the same app, as client, called
  `fetchUuidsWithSdp()` against the bonded peer (confirmed live, not cached, by receiving a just-added UUID — see
  §2.5), then `createRfcommSocketToServiceRecord(...deafdecacaff)` + `.connect()` against the peer's own
  iAP2-UUID-advertising service, with data flowing both ways. So an unprivileged app can be both RFCOMM server and
  RFCOMM client under the real iAP2 UUID, with only ordinary runtime permissions. Only `...caff` (accessory/accepting)
  was exercised this way; `...cafe` (outbound to phone, §2.1 table) was not separately tested — see §2.5 note E.
- `libbluetooth.so` has custom-UUID EIR functions. That an app's UUIDs reach the EIR over the air is still INFERRED
  (not directly re-checked by the BENCH session, which worked at the SDP/RFCOMM layer, not EIR/advertisement bytes).
- The RFCOMM channel is assigned, not fixed at 1 as on the CCPA. **BENCH-confirmed**: observed channel 4 in one run
  and channel 23 in another, both via standard BlueZ-side SDP registration reading the record correctly; the SDP
  record did carry the assigned channel and was externally readable.
- Pairing/bonding: **BENCH-confirmed**. The radio's own native "Add Phone" UI flow (radio makes itself
  connectable+discoverable and waits) was exercised end-to-end against the external Linux BlueZ device: SSP
  numeric-comparison pairing completed (matching 6-digit passkey, confirmed with a live tap on the radio's own
  touchscreen), reaching full `Paired: yes` / `Bonded: yes` state on both sides (`dumpsys bluetooth_manager` on the
  radio, `bluetoothctl` on the peer). No privileged credential, GM-specific software, or special access was needed —
  it behaved exactly like pairing an ordinary phone. This upgrades the previous "No package allowlist or privileged
  permission was seen there" note from a code-reading observation to a BENCH-confirmed result across the full chain:
  bonding, SDP advertise (both directions), SDP discovery (both directions), RFCOMM connect (both directions).
- An ordinary app has no public API to set the device class or raw EIR. The radio's device class was not established.
  Not tested by the BENCH session either — no new information here.

### 2.2 Calibrations (CODE unless marked)

| Calibration | Effect found |
|---|---|
| `Apple_CarPlay_enableWireless` (`GIS337_ConsumerDeviceProjection`) | **Gates GM's CarPlay RFCOMM listener.** Also gates wireless startup paths, the Bluetooth transport and `BTOOBPairing` in GM's USB iAP2 declaration, and one hotspot condition. Code fallback `false`. |
| `Enable_Application_Apple_Carplay` (`GIS513_DeviceProjection`) | Read by the connection manager and USB services. Does not gate the listener. |
| `APPLICATION_HOMESCREEN_APPLECARPLAY_ENABLED` (`GIS501_HomeScreenUI`) | Described as home screen / app tray display. Code not traced. |
| `WiFiEnable`, `WiFiP2PEnable` | Both required for the hotspot. `WiFiP2PEnable` is logged as the "Wi-Fi hotspot calibration". |

- RECORD: the Y181B vehicle baseline lists `Apple_CarPlay_enableWireless` = true (slot 05) and
  `Enable_Application_Apple_Carplay` = true (base default). Re-read the live values; do not assume them.
- LOG (Y181 truck): GM's WLAN service logged Wi-Fi, hotspot, wireless CarPlay and wireless Android Auto all true.
- VALUES (Y175 bench with the stock LTZ set, read from a copy of an eMMC dump): `Apple_CarPlay_enableWireless` and
  `AndroidAuto_enableWireless` true (slot 05; both false in the image database), both projection feature enables true,
  `WiFiEnable` and `WiFiP2PEnable` true. The 14 applied override payloads match the stock set, and all 685
  single-value overrides compared match the live database (297 complex entries not compared). Stored values do not
  show what a running process read.

Further gates (CODE-Y175):

- `Enable_Application_Apple_Carplay` also gates **wired iPhone handling**: when false, `UsbBroadcastReceiver` does not
  send an Apple attach to its Apple state machine (log `RDMSAppleStateMachine disabled`). The system property
  `test.usb.rdms.CP`, if set, overrides the calibration. This does not show any effect on a kernel NCM driver (§6).
- The system property `persist.carplay.disable` = 1 skips CarPlay service initialisation, independently of the
  calibrations.
- With `Apple_CarPlay_enableWireless` true, CarPlay initialisation waits for a Bluetooth ID and the GM WLAN service.
  It also gates adding non-USB, wireless-capable devices to the CarPlay device list (USB-connected and current
  projection devices can be listed anyway).
- Home screen: the CarPlay tile needs `APPLICATION_HOMESCREEN_APPLECARPLAY_ENABLED` and the CarPlay feature enable.
  The hotspot tile needs `APPLICATION_HOMESCREEN_WIFIHOTSPOT_ENABLED`, `WiFiEnable`, `WiFiP2PEnable` and
  `APPLICATION_HOMESCREEN_ONSTAR_ENABLED`. RECORD (recollection, possibly incomplete): the Y175 bench shows a GM
  projection app and a hotspot app. No setting was changed for that observation.
- With wireless on, GM's code starts its listener when Bluetooth is on, so an app would publish the same UUIDs beside
  it. Which one the iPhone reaches is unknown.
- The listener's calibration is read when `WPService` is created: **reboot after any change.**
- RECORD (2026-11-16): with the CarPlay and Android Auto **feature** enables false, both left the radio UI, but
  `CarPlayService` and `RemoteDeviceService` kept running. No phone connection was tried and that change had no
  cold-power-cycle test. `Apple_CarPlay_enableWireless` = false has not been tried.
- BENCH (2026-11-28, separate session, `gminfo_resources` repo, same Y175 bench unit): this is now confirmed live,
  not just recollected. With `Enable_Application_Apple_Carplay` and (that session's name) `Enable_application_google_
  Automotive_link` both set **false**, `CarPlayService` and its sibling processes (`RemoteDeviceService`,
  `GALService`, plus a `CarPlayMediaService`/`CarPlayConnectionService` family) were confirmed still running,
  persistent, system-UID, actively bound to `CarService`. **Naming flag**: the bench session's Android Auto
  calibration name (`Enable_application_google_Automotive_link`) does not match any name in this doc's §2.2 table
  (which only has `AndroidAuto_enableWireless`, the *wireless* gate, not a feature-enable analogous to
  `Enable_Application_Apple_Carplay`). Treat these as plausibly-but-not-confirmed equivalent rather than assuming
  it; re-check the calibration database's own name list before relying on it.

### 2.3 Hotspot stays available with wireless projection off (CODE)

`GMWlanServiceImpl.canWifiApEnabled()` requires `WiFiEnable`, `WiFiP2PEnable`, `fid_hotspot_disable_status` = 0,
Wi-Fi usable, a country that allows it and an active system state (it returns false on an emulator). It then needs
one of: wireless CarPlay on, wireless Android Auto on, or `hmi_hotspot_disable_status` = 0. With both wireless
calibrations off, **leave the hotspot enabled on screen.** This covers starting the AP, not whether the iPhone can
reach the app over it.

- CODE-Y175: GM Settings makes its **Wi-Fi services** menu available only when **both** wireless calibrations are
  off. While either is on, the menu is hidden and Settings shows the hotspot options regardless of
  `hmi_hotspot_disable_status`. A previously saved value can therefore start to matter in a both-off state: check the
  menu and the value.
- LOG: the allowed path was seen through `Entered createWifiHotspot` to `Soft AP is started`. The false branches were
  not observed.

### 2.4 Platform and outside evidence

- Android documents `BLUETOOTH_CONNECT` for paired devices and both RFCOMM directions. The pages checked neither
  promise nor prohibit third-party RFCOMM on Android Automotive. `ACTION_ACL_CONNECTED` is allowed to a manifest
  receiver; it does not by itself permit a background activity launch. AAOS companion-device support was not checked.
- EXTERNAL: OpenAutoLink (`github.com/mossyhub/openautolink`) publishes an Android Auto RFCOMM service from an
  ordinary app and reports its Bluetooth wireless setup exercised on a Blazer EV. Its lab notes report outbound iAP2
  to `…cafe`, MFi authentication and wireless CarPlay on an Android 13 tablet, not on a GM radio. Its README says
  wireless CarPlay does not work in the maintainer's car.
- No account of CarPlay discovery from an ordinary app on a GM radio was found (searches were not exhaustive).

### 2.5 Native CarPlay stack passivity under live Bluetooth activity (BENCH)

BENCH (2026-11-28, separate session, `gminfo_resources` repo, same Y175 bench unit, fingerprint as above). With the
feature enables false (§2.2) and `CarPlayService`/siblings confirmed still running, the radio's Bluetooth stack was
bonded to the external BlueZ peer, which independently registered itself (via its own `ProfileManager1`) as an
RFCOMM server advertising the exact real iAP2 UUID `00000000-deca-fade-deca-deafdecacaff` on a fixed channel — i.e.
presenting as iAP2/CarPlay-capable at the SDP/UUID level. A live ACL connection was held open for 25+ seconds.
Across this and several provocations (power-cycling the radio's Bluetooth adapter off/on, revisiting the native
Settings "Phones" screen), **zero reaction was observed** from GM's native CarPlay/Cinemo stack: no outbound
connection attempt toward the peer, no SDP lookup, nothing.

- Caveat on logging: the radio's own Bluetooth-stack logging is suppressed at the OS level on this build (zero log
  lines for the bare substring "bluetooth" across all logcat buffers over a large capture window), so absence of log
  evidence is partly a logging limitation, not purely behavioural. This was cross-checked instead via
  `dumpsys bluetooth_manager` state and the peer's own connection log, both solid evidence of a passive native stack.
- Caveat on scope: the "iPhone-like identity" presented here was only an SDP/UUID-level signal (a properly
  BlueZ-registered iAP2 service) plus ordinary bonding+trust. It did **not** attempt to replicate any
  Apple-proprietary EIR/BLE manufacturer-specific advertisement data (Apple's Company ID `0x004C`
  continuity/proximity signalling) that a genuine iPhone might also broadcast and which could be a separate,
  untested detection trigger. "No reaction" is solid for the tested signal, not an exhaustive negative for every
  conceivable Apple-specific identity signal.
- Note E (UUID precision): §2.1's table lists `...deafdecacaff` as the accessory/accepting iAP2 UUID and
  `...deafdecacafe` (ends `cafe`, not `caff`) as the outbound-to-phone UUID. All BENCH testing (§2.1, this section)
  used only `...deafdecacaff`, in both directions (advertised by the test app, and advertised by the external peer
  that the app's client code connected out to). `...deafdecacafe` was not separately tested. Do not conflate the two.

### 2.6 Native "Phones" UI / HFP auto-connect (BENCH)

BENCH (2026-11-28, same session/repo/unit as §2.5). The externally-bonded test peer never appeared in the radio's
native "Phones" Settings list (shows "No Phones Connected") despite being fully bonded and later marked Trusted.
Per the radio's own `dumpsys bluetooth_manager` per-device profile connection-policy metadata, the Hands-Free
(`HEADSET_CLIENT`) profile policy stayed at `-1` (undecided/not auto-connected) even after the peer was given a
genuine HFP Audio-Gateway SDP record (UUID `0000111F`) and the radio's cached SDP view of it was confirmed refreshed
(a live `fetchUuidsWithSdp()` call from the test app independently confirmed returning that UUID). Two other
profiles, `PBAP_CLIENT` and `MAP_CLIENT`, *did* auto-enable to policy `100` at initial bonding time, before any HFP
service existed — this looks like generic default behaviour for those two read-only contact/message profiles, not
related to HFP/call-audio.

Practical implication: native HFP auto-connect (and by extension the native Phone/Call UI and voice-assist
activation it would trigger) does **not** appear to fire merely from a bonded+trusted device presenting an
AG-capable SDP record — something else (very plausibly GM's own `com.gm.hmi.connection` "Add Phone" wizard
completion logic specifically) appears to set that connection policy, not a generic system-level reaction. This is
favourable for a design that wants to keep its own Bluetooth phone relationship fully contained within an app,
without triggering GM's native call-handling UI — but it was only tested with bonding driven externally (via the
peer's own `bluetoothctl`), not via an app-driven bonding flow on the radio itself. If OCBM's own app ever drives its
own bonding UI flow, that specific path has not been separately verified not to also flip this policy.

Device class / raw EIR control: not tested (unchanged from §2.1 — still no public API for this on an ordinary app).

### 2.7 Wi-Fi SoftAP and data-plane (BENCH)

BENCH (2026-11-28, same session/repo/unit as §2.5), directly relevant to §2.3 and the softAP-handover part of §1.

- GM's own native SoftAP was confirmed live and fully functional during testing: SSID of the form
  `"myChevrolet " + 4 hex-ish characters` matching the last two bytes of the unit's own AP interface MAC, WPA2,
  dual-band (2.4/5 GHz on separate interfaces bridged into `br0`). The password is shown in plaintext on the native
  Settings "Change Wi-Fi Password" screen (`com.gm.hmi.connection/.ui.activities.WifiHotspotPasswordActivity`) for
  manual entry; it is not reproduced here (bench-only test artifact, kept out of the repo on principle). An external
  device joined it, got a DHCP lease, and showed up as a connected client in the radio's own `dumpsys wifi` SoftAp
  state.
- The privileged permission needed to drive *that* SoftAP (`TETHER_PRIVILEGED`) is held only by GM's own system app
  (`com.gm.domain.server.delayed`, confirmed via `dumpsys package`) and is categorically unavailable to a sideloaded
  third-party app.
- However: an unprivileged third-party app successfully used the **standard public API**
  `WifiManager.startLocalOnlyHotspot()` to stand up its own, fully independent AP, confirmed requiring only the
  ordinary runtime permission `ACCESS_FINE_LOCATION`:
  - Works even from a fully-off main Wi-Fi radio state (`wifi_on=0`) — the API brings the radio up itself.
  - Must be called from a foreground Activity; called from a background `BroadcastReceiver` it fails with a
    `SecurityException` ("does not have Coarse/Fine Location permission") even with the permission granted — stock
    Android foreground/background location enforcement, not GM-specific.
  - Fails with `ERROR_INCOMPATIBLE_MODE` while GM's own tethered SoftAP is active (exact platform `WifiService` log
    line: `"Cannot start localOnlyHotspot when WiFi Tethering is active."`) — stock Android's no-two-simultaneous-APs
    restriction via this API, not GM-specific; succeeds cleanly with GM's hotspot off. `isStaApConcurrencySupported`
    reports `true` but governs STA+AP concurrency, not AP+AP.
  - An external device joined the resulting AP (`AndroidShare_XXXX` SSID, random WPA2 passphrase, both
    platform-generated), got a DHCP lease, and was confirmed as a connected client in the radio's own
    `mSoftApLocalOnlyEvents` log — verified end-to-end twice, in separate runs.
  - GM's own native SoftAp state (when running, from the earlier test) was confirmed byte-for-byte unaffected by
    this whole LocalOnlyHotspot sequence.
  - Data-plane: the same unprivileged app opened a plain `java.net.ServerSocket` bound to the LocalOnlyHotspot
    interface; an external device on that AP connected and exchanged data bidirectionally, confirmed byte-for-byte,
    across multiple sequential connections.
- **On the scanned path, `br0` passed only a few TCP ports.** A full scan of all 65535 TCP ports from an external
  device on that network (Y175) found only these reachable at all: 53 (open, DNS), 5000, 5001, 6030, 7000, 30515
  (the rest of these reported "connection refused": nothing listening, not firewalled). Every other port, including an
  arbitrary port the test app first tried (7900), was silently dropped; the app then used 7000. The record does not say
  whether the scan used IPv4 or IPv6. Do not read it as "an app must bind one of these ports": the shipping app
  receives sessions on `:7011` over IPv6 link-local, which `ip6tables.rules` accepts on any port while the IPv4 rules
  do not ([`01_FINDINGS.md`](01_FINDINGS.md) §2, read from the truck's Y181 image). That this scan was IPv4 is an
  inference. `:5000`/`:7000` are the usual AirPlay ports.

## 3. Before any write

1. Capture state A (§4) in full.
2. Keep the stock calibration set ready for recovery. Slot 05 holds many unrelated settings: change only the target
   value and read the live values back (`CalSets.db`) afterward. The write procedure is not part of this repo.
3. Bench radio only. Work parked.
4. Keep the CCPA's own Bluetooth from advertising or reconnecting during radio-BT tests, or its results are
   ambiguous. The app's `CT_SUBSCRIBE` is what wakes the box radios (`05` §1); how to keep MFi without them is
   **not established**.

## 4. Test matrix

Change one thing at a time, with a cold boot after each change.

| State | `Enable_Application_Apple_Carplay` | `Apple_CarPlay_enableWireless` |
|---|---|---|
| A: baseline | on | on (verify) |
| B: first test | on | **off** |
| C: second test | **off** | off |

Leave `AndroidAuto_enableWireless` as found and record it; its Bluetooth listener is gated separately.

Keeping Android Auto wireless on also keeps the Wi-Fi services menu hidden and satisfies the hotspot's wireless
condition (§2.3).

In each state:

1. **Values:** `CalSets.db`, the properties `persist.carplay.disable` and `test.usb.rdms.CP`,
   `hmi_hotspot_disable_status`, `fid_hotspot_disable_status`, whether Settings shows the Wi-Fi services menu, plus
   the log lines `CalibrationManager return WCP:`, `Calibration CP enabled:`, `wireless Carplay calibration is`,
   `Wi-Fi calibration is`, `Wi-Fi hotspot calibration is`.
2. **Processes:** whether `CarPlayService` and `RemoteDeviceService` run; `dumpsys bluetooth_manager`.
3. **Over the air, no probe app:** with the car discoverable, record EIR, SDP records and device class from a Linux
   host.
4. **Over the air, probe listening:** repeat step 3.
5. **Hotspot:** confirm it starts after the cold boot.

## 5. Probe stages

The probe is a small app. This app has no iAP2 stack of its own (the box runs iAP2 today), so P4 needs one on the
radio. `crates/` is static (`11`, governing constraints). Stop at the first failure and keep the exact error.

| Stage | Action | Pass |
|---|---|---|
| P1 | Open the marker listener, then the `…caff` listener, service name `iAP2`; **keep both open** | Both open; both UUIDs and the SDP record visible over the air |
| P2 | Forget the pairing on both ends and pair afresh in the radio's own Bluetooth settings | iPhone offers **Use CarPlay**, or connects RFCOMM to the probe; record which app receives it |
| P3 | With a paired phone, connect out to `…cafe` (can run independently of P1-P2) | Socket connects |
| P4 | iAP2 identification and MFi authentication, signing by the CCPA over `CH_MFI` | Phone reports authentication succeeded |
| P5 | CarPlay availability, Wi-Fi handoff, endpoint exchange, AirPlay | Video and touch over the vehicle hotspot |
| P6 | Car restart; calls and media connected; reconnect; automatic app launch | Reconnects; record what needed a tap |

**P1 — substantively attempted, partially passed (BENCH, 2026-11-28, separate `gminfo_resources` session, same Y175
unit).** The `…caff` (accessory/accepting) listener was opened by an unprivileged app, its SDP record was visible
over the air to an external BlueZ device (`sdptool browse`), and RFCOMM connected both ways with data flowing (§2.1,
§2.5). This is real progress on P1, but **not a full pass**: P1's own text calls for the marker listener
(`d31fbf50-5d57-2797-a240-41cd484388ec`, passed as an EIR UUID) and the `…caff` iAP2 listener **kept open together**.
The BENCH session only exercised the iAP2 UUID (`…caff`) alone — the EIR marker listener was not opened, and the
"both open simultaneously, both visible over the air" condition was not tested. Also, discovery was via external
SDP tooling against a bonded peer, not via an iPhone-style scan. Treat P1 as "iAP2-UUID half confirmed", not closed.

**P2 — still fully untested.** No real iPhone was used anywhere in the BENCH session (by that session's own explicit
scope decision, independent of this project's own MFi authorization — it simply had no Apple hardware physically
present). Pairing/bonding mechanics were exercised against a Raspberry Pi running stock BlueZ, which proves the
radio's pairing flow and permission model work for an ordinary peer (§2.1), but says nothing about whether a real
iPhone offers "Use CarPlay" or attempts an iAP2 RFCOMM connection to an app-hosted service. P3 (real MFi exchange),
P4 (actual CarPlay session), P5 (Wi-Fi handoff with iOS's real AirPlay-CarPlay client) and P6 (reconnect) are
likewise untouched — all require genuine Apple hardware.

**P2 decides whether the CCPA radio can be dropped for first-time setup.** P3-P5 alone would show only that
reconnecting a paired phone is practical.

Also needed: the radio's Bluetooth address for iAP2 identification. Ordinary apps cannot read it, so expect manual
entry.

Networking is separate from Bluetooth. This app has received the phone's connection over the Silverado hotspot.
OpenAutoLink reports that on its validated GM setup the head unit could not accept the phone's inbound projection
connection directly. The difference is unexplained (untested hypothesis: IPv4 versus IPv6 link-local, §2.7).

## 6. Wired side check (separate)

Owner recollection, no record found in the searches made: on a GM bench radio the iPhone's NCM interface was claimed
by the system, with the CarPlay service idle even while disabled, and the iPhone could not then be used.

In each state, with an iPhone cabled to the radio, record: the driver bound to each USB interface, whether `usb0` or
`usb1` appears, kernel and GM service logs, USB control requests if capturable, and the iPhone's USB configuration
before and after. These calibrations are not expected to stop a kernel driver binding NCM (INFERRED).

State C turns the CarPlay feature enable off, which on Y175 code should stop the attach reaching GM's Apple state
machine (§2.2). Compare it with state B to separate GM's wired handling from whatever else claims the interface. Log
`RDMSAppleStateMachine disabled` or `ATTACH to AppleStateMachine sent`, and record `test.usb.rdms.CP`.

## 7. Emulators (optional, wired only)

- RECORD (2026-10-06, static study of an arm64 470.3 image): full wired CarPlay is not feasible on the emulators
  studied (no USB device controller, hub or dummy controller), and no Bluetooth radio the phone can reach.
- A virtual device posing as an iPhone (vendor `05ac`, product `12a8` or name `iPhone`) could show whether GM admits
  it and sends vendor request `0x51` (CODE: calls found, normally value 1). It would stop at the role switch. QEMU
  support for such a device is unverified.
- The code in §2 is from Y181 (x86_64). 470.3 is a different platform; an x86_64 Y181B VM is a closer match, with USB
  support unchecked. Bluetooth tests need the bench radio.

## 8. Results

All BENCH rows below are from a separate Claude Code session working in the `gminfo_resources` repo (not this
`ocbm` repo), against the same physical Y175 bench unit (fingerprint in §2). No real iPhone was used in any of them.

| Date | State | Stage / check | Result | Evidence |
|---|---|---|---|---|
| 2026-11-28 | n/a (feature enables unchanged for this check) | SDP register + RFCOMM server, `…caff` UUID, unprivileged app | `listenUsingInsecureRfcommWithServiceRecord()` succeeded; SDP record externally visible (`sdptool browse`) and carried the assigned channel (observed 4, then 23 in a separate run); RFCOMM connect + bidirectional data confirmed byte-for-byte | BENCH |
| 2026-11-28 | n/a | SDP discover + RFCOMM client, `…caff` UUID, unprivileged app | `fetchUuidsWithSdp()` returned a live (just-added) UUID from the bonded peer; `createRfcommSocketToServiceRecord(…caff)` + `.connect()` succeeded against the peer's own iAP2-advertising service; data flowed both ways | BENCH |
| 2026-11-28 | n/a | Native "Add Phone" pairing/bonding flow vs. external BlueZ peer | SSP numeric-comparison pairing completed; `Paired: yes` / `Bonded: yes` on both sides; no privileged credential or GM-specific step needed | BENCH |
| 2026-11-28 | Feature enables false (`Enable_Application_Apple_Carplay`, and that session's `Enable_application_google_Automotive_link` — name not confirmed equivalent to any name in this doc's §2.2 table, see note there) | Native stack passivity under live, bonded, iAP2-UUID-advertising Bluetooth peer, incl. adapter power-cycle and revisiting native "Phones" screen | `CarPlayService`/siblings confirmed still running; zero reaction (no outbound connect, no SDP lookup) across all provocations; caveat: BT logging suppressed at OS level, cross-checked via `dumpsys bluetooth_manager` and peer's own log instead; signal was SDP/UUID-level only, not Apple EIR/BLE manufacturer data | BENCH |
| 2026-11-28 | n/a | Native "Phones" UI / HFP auto-connect policy after external bonding + HFP AG SDP record (`0000111F`) added | Peer never appears in native "Phones" list; `HEADSET_CLIENT` policy stays `-1`; `PBAP_CLIENT`/`MAP_CLIENT` auto-enable to `100` at bond time regardless; HFP auto-connect appears gated by GM's own "Add Phone" wizard logic, not a generic system reaction — untested via an app-driven bonding flow | BENCH |
| 2026-11-28 | n/a | Native GM SoftAP behaviour and reachability | SSID pattern, WPA2, dual-band confirmed live; external client joined, got DHCP lease, confirmed in `dumpsys wifi`; `TETHER_PRIVILEGED` confirmed held only by `com.gm.domain.server.delayed`, unavailable to third-party apps | BENCH |
| 2026-11-28 | n/a | `WifiManager.startLocalOnlyHotspot()` from an unprivileged app | Succeeded with only `ACCESS_FINE_LOCATION`, from Wi-Fi-off state, from a foreground Activity (fails from background `BroadcastReceiver`); fails with `ERROR_INCOMPATIBLE_MODE` while GM's native hotspot is active (stock Android restriction); external device joined, got DHCP lease, confirmed in `mSoftApLocalOnlyEvents`; GM's own SoftAp state unaffected; `ServerSocket` data-plane test passed bidirectionally over multiple connections | BENCH |
| 2026-11-28 | n/a | Full TCP port scan of hotspot-side client network (`br0`) from a joined external device | Only 53 (DNS, open), 5000, 5001, 6030, 7000, 30515 reachable at all (connection-refused, not firewalled); every other port including an arbitrary test port (7900) silently dropped; 5000/7000 match standard AirPlay/CarPlay data-plane ports | BENCH |
| 2026-11-28 | n/a | P1 (marker + `…caff` listener kept open together) | Only `…caff` alone was exercised and passed its own sub-test; the marker-listener-plus-`…caff`-simultaneously condition from §5's P1 was not attempted | BENCH (partial) |
| 2026-11-28 | n/a | P2 onward (real iPhone behaviour, MFi, CarPlay session, AirPlay handoff, reconnect) | Not attempted — no real iPhone was available to or used by the BENCH session | n/a |
| 2026-11-29 | Mode B (`AppMode.BT_DIRECT`) in `gm_ccpa` itself, real iPhone, Y175 bench radio | P2-P5: iPhone paired over the radio's own Bluetooth, iAP2 link reached Identified via the app's bundled AuthV3 signer (MFi cert/sign), `0x5703` handed the iPhone the vehicle hotspot, and the existing `CarPlayRx` pipeline carried a full live CarPlay session (video, audio, touch) with a self-generated test credential | DEVICE (this app, not the external probe) |

## 9. Current limitations (Mode B)

Three limitations stand as of 2026-11-29, tracked as `BTD-1`..`BTD-3` in [`11_HARDENING_PLAN.md`](11_HARDENING_PLAN.md):

1. **Native BT/telephony audio-focus contention.** In Mode B the phone bonds directly to the radio's own
   Bluetooth adapter (unlike Mode A, where only the CCPA is bonded to the phone), so AAOS's native
   Bluetooth/telephony backend can claim HFP/A2DP audio routing for that device. This can pause/resume
   CarPlay media around Siri- or call-like audio-focus events. CINEMO's own, authoritative behaviour
   (`docs/carplay/02_SESSION_LIFECYCLE.md` §3.1) on receiving `disableBluetooth` is to recognise and log it
   without tearing down the BT iAP2 link, and to instead broadcast `gm.carplay.intent.action.disableBT` at the
   platform's BT/telephony stack so it releases that routing claim. Mode B does not yet send that broadcast.
2. **Reconnect auto-launch, unconfirmed on hardware.** `BtReconnectReceiver` is a manifest-declared receiver,
   matched to the one remembered CarPlay phone address, that starts `MainActivity` on `ACTION_ACL_CONNECTED` so
   a reconnecting phone finds the iAP2 listeners already open (Mode B answers nothing otherwise — the app must
   already be running before the phone's Bluetooth connects). Whether this build's start actually surfaces the
   app, given Android's background-activity-launch restrictions, has not been confirmed on this hardware.
3. **GM's own production MFi path is not reachable from this app.** A direct Binder call to
   `com.gm.carplay.service.BINDER` (`ICarPlayService.startAuth()`), which would let Mode B ride GM's
   already-implemented MFi path instead of the bundled signer, was investigated: the platform's service lookup
   for that binder returns null at this app's (unprivileged) privilege level. The bundled AuthV3 signer is
   therefore the only currently viable MFi path for Mode B.
