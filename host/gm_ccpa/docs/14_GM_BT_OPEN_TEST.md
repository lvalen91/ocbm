# 14 — Open test handoff: CarPlay over the GM radio's own Bluetooth

**Status: OPEN, not started (written 2026-11-28).** No probe app exists, and no calibration was changed or test run
for this handoff. The shipping design is unchanged: [`04_SYSTEM_MODEL.md`](04_SYSTEM_MODEL.md) still has the CCPA
supplying Bluetooth and MFi, with the GM Bluetooth stack bypassed. Record results here.

## 1. Question

Can an unprivileged app use the GM radio's Bluetooth stack for CarPlay discovery and iAP2, leaving the CCPA as the
MFi source only?

## 2. What is known

Evidence labels: **CODE** = decompiled from a Y181 system image (not run); **CODE-Y175** = decompiled from a Y175
system image (not run); **VALUES** = calibration databases and override payloads; **LOG** = a saved Y181 truck log;
**RECORD** = owner notes or recollection; **EXTERNAL** = another project's reports; **INFERRED** = not shown directly.
Firmware images, logs and notes are kept outside this repo. Many reader apps differ between Y175 and Y181: match the
label to the radio under test.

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
  code and SELinux enforcement were not checked.
- `libbluetooth.so` has custom-UUID EIR functions. That an app's UUIDs reach the EIR over the air is INFERRED.
- The RFCOMM channel is assigned, not fixed at 1 as on the CCPA. The SDP record should carry it (INFERRED).
- An ordinary app has no public API to set the device class or raw EIR. The radio's device class was not established.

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

**P2 decides whether the CCPA radio can be dropped for first-time setup.** P3-P5 alone would show only that
reconnecting a paired phone is practical.

Also needed: the radio's Bluetooth address for iAP2 identification. Ordinary apps cannot read it, so expect manual
entry.

Networking is separate from Bluetooth. This app has received the phone's connection over the Silverado hotspot.
OpenAutoLink reports that on its validated GM setup the head unit could not accept the phone's inbound projection
connection directly. The difference is unexplained.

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

| Date | State | Stage / check | Result | Evidence |
|---|---|---|---|---|
| | | | | |
