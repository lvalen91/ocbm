# Bluetooth bring-up, pairing and the radio HAL

> **STATUS:** CURRENT · single owner for this topic. Consolidated 2026-08-31 from pre-consolidation docs 57, 51, 41, 40; the originals are in git history and in the 2026-08-31 backup. Correct this file in place — do not add a sibling.

**Contents:** radio variants and startup investigations → the chipset-agnostic radio HAL → accessory-initiated reconnect → the HCI event-mask regression → the bring-up race and its health check.

## Radio HAL — chipset-agnostic bring-up

<!-- absorbed: ../wireless/01_BT_AND_RADIO.md -->

**Scope.** The historical vendor-dispatcher work in §§1–7 describes the CCPA running its stock
3.14.52 kernel with the NCM base installed by `tools/ncm_base_install.sh`. The RTL8822CS completed
wireless CarPlay on that image on 2026-08-15. The current mainline CCPA supervisor also calls
`radio_hal.sh`. Its baseline backend delegates driver bring-up to `radio up`, which matches the
SDIO vendor/device pair and validates the Bluetooth device-tree node. It uses `mlan0` on IW416.
The Raspberry Pi / AAOS port and Linux workstation tests used their own radios and a CCPA as
an MFi source. [Supervisor](../../tools/session_supervisor.sh) ·
[HAL](../../boards/ccpa-imx6ul/rootfs/script/radio_hal.sh) ·
[Mainline radio controller](../../baseline/arm-imx6ul/rootfs/usr/sbin/radio)

### Radio variants and startup tuning (2026-11-28)

The live IW416 box supports a Bluetooth page-scan experiment. The longer Wi-Fi handoff
interval still needs event timestamps. Keep measurements common across boards and enable
radio tuning only for an explicitly selected, verified hardware and software combination.
The evidence below covers read-only inspection and two fresh wireless CarPlay attempts.

| Board and radio | Driver and Bluetooth path | Evidence and rollout |
|---|---|---|
| CCPA i.MX6UL, NXP IW416 `02df:9159` | `mwifiex_sdio` and `btnxpuart` with DT `nxp,88w8987-bt`. The live controller reports Marvell HCI and Bluetooth 5.4. NXP lists IW416 as Bluetooth 5.2 certified. | Mainline wireless CarPlay verified (Linux 7.2.15). On Linux 7.3.10 (2026-12-22): radio up/down, scans and the `hostapd` AP verified; CarPlay not re-run. First opt-in tuning target. [Mainline setup](../../baseline/README.md) · [NXP datasheet](https://www.nxp.com/docs/en/data-sheet/IW416.pdf) |
| CCPA i.MX6UL, Realtek RTL8822CS `024c:c822` | Mainline `rtw88_8822cs` and Realtek H5 over `hci_uart`/`btrtl`, with DT `realtek,rtl8822cs-bt`. The stock image reported Realtek Bluetooth 4.2. | End-to-end verified on stock 3.14.52. On 2026-11-28, the GM bench unit booted mainline Linux 7.2.10 with the Realtek DTB and revision-8 rootfs. OCBM logged host configuration, then AP readiness, H5 Bluetooth readiness and RFCOMM listening. On revision 12 (Linux 7.2.15, 2026-12-01) wireless CarPlay and wireless Android Auto tested positive from the macOS host app on an existing pairing. A fresh iPhone pairing and the GM handoff remain unverified. [Stock hardware run](#5-hardware-validated-results-rtl8822cs-2026-08-15) · [Mainline mapping](../../baseline/README.md) |
| CCPA i.MX6UL, Realtek RTL8822BS `024c:b822` | Mainline `rtw88_8822bs` Wi-Fi mapping. This image has no Bluetooth recipe for the part. | Mainline hardware validation pending. [Mainline radio controller](../../baseline/arm-imx6ul/rootfs/usr/sbin/radio) |
| CCPA i.MX6UL, RTL8733BS, BCM4354/4335/4358, SD8987 | Historical vendor dispatcher candidates. Live Bluetooth identity and current mainline mapping are unverified. Generic extraction rejects unresolved Broadcom and NXP dispatcher commands. | Keep existing support and settings. [Stock dispatcher mapping](../../boards/ccpa-imx6ul/rootfs/script/radio_detect.sh) · [Extraction limits](#6d-what-single-line-extraction-cannot-represent--and-why-that-was-dangerous) |
| C2Air Allwinner V821 rv32, AIC8800D80 | Controller reports AIC8820 Bluetooth 5.4. Native HCI over H4 on `ttyS1` at 500000 baud with RTS/CTS. AIC lists Wi-Fi 6 capability up to 80 MHz. The board `radio` command and the shared seam bring it up (backend baseline). | The stock-derived image verified OCBM transport, MFi relay and Bluetooth discovery. Mainline wireless CarPlay reached first video at baseline HT20 and in temporary HE20 and HE40 trials. Sustained-load validation is pending. [C2Air bring-up](../../boards/c2air-v821b/README.md) · AP layer (`radio_ap_up.sh`, AP HT from `iw phy`; board facts in `baseline/riscv-v821b/rootfs/etc/baseline/radio.conf`) · [AIC datasheet](https://serv.aicsemi.com/redmine/attachments/download/2448/AIC8800D80_Datasheet_v1.0.1.pdf) |

#### C2Air radio tests

On 2026-11-28, a C2Air Linux 7.2.13 rescue probe observed SDIO functions
`c8a1:0082` and `c8a1:0182`. The driver advertised HE for AP mode on both
bands and HE MCS/NSS capabilities up to 80 MHz. The regulatory state was
`country 00 / DFS-UNSET`. No AP or phone link was tested. One cold Wi-Fi
and Bluetooth initialization took 3.87 s, with 0.14 s reported for HCI attach.
Fast Connectable changed the controller from 2048/18 slots and standard scan
to 256/18 and interlaced scan. Disabling restored the original values.
The IW416 profile remains scoped to its own hardware.

On 2026-11-29, a product boot on the same C2Air ran channel 36 at HT20.
The adapter's station statistics reported 65 Mbit/s in each direction. Two temporary supervisor trials kept the pairing and primary
channel fixed. HE20 reached 143.3 Mbit/s in each direction. HE40 reached
286.7 Mbit/s, with a later sample of 258.0 Mbit/s TX and 286.7 Mbit/s RX.
Both trials reached first video. The host logged 12.72 s from Wi-Fi handoff
to first video at HE20 and 11.13 s at HE40, one sample per setting. These
are PHY rates and reconnect observations. Throughput and latency benefits
remain unverified. Hostapd needed a full AP restart to change PHY modes.

Fast Connectable could be enabled and disabled on the live controller
while CarPlay streamed. A six-run alternating off/on comparison on the
same saved pairing and HT20 channel 36 reached streaming in all runs.
Median time from adapter reconnect attempt to Bluetooth connection was
0.436 s off and 0.665 s on. Median time to outgoing RFCOMM was 1.136 s
off and 1.201 s on. These runs did not show a benefit for adapter-initiated
reconnect. Phone-initiated reconnect and fresh pairing were not measured.
The box was returned to HT20 with Fast Connectable off and CarPlay
streaming. No firmware or persistent radio settings changed.

**HE20 validation pending.** Repeat matched HT20 and HE20 saved-pairing
reconnects on the same channel. Compare handoff and first-video timing,
station failures and available retry counters, and interruptions during
sustained video, audio, and Siri uplink. Verify one fresh iPhone pairing.
Before enabling an opt-in profile persistently, match the C2Air board
and AIC radio, verify cold boot and host restart, and confirm the box
waits for committed host configuration. Log the selected profile,
negotiated AP mode and width, and fallback reason. Exercise HT20 fallback
after an HE20 startup failure and verify that external-AP mode leaves the
box AP off. HE40 remains experimental, and HE80 remains untested.

**Live IW416.** The AP was on channel 36 at 5180 MHz and 20 MHz width. `iw phy` exposed
HT20, HT40 and short guard intervals at both widths. `btmgmt info` listed Fast Connectable,
BR/EDR, SSP, LE, Secure Connections and PHY Configuration as supported. The current
settings included Classic BR/EDR, SSP, connectable and discoverable. Fast Connectable and LE
were off. NXP documents 1/2/3 Mbit/s BR/EDR, adaptive frequency hopping, interlaced scanning,
automatic ACL packet selection and simultaneous 5 GHz WLAN and BT even with one antenna.
Its 2 Mbit/s LE PHY applies to LE links. CarPlay discovery and setup here use Classic iAP2
over RFCOMM. [NXP datasheet](https://www.nxp.com/docs/en/data-sheet/IW416.pdf) ·
[Bluetooth setup](../../crates/vendor/wireless/src/bt_bringup.rs)

C2Air Bluetooth (C2Air V821B, chipset `0x0082`, iPhone19,2 iOS 27.3; box log `box-20261207-211615.log`,
not archived in the repo):

| Item | Log | Status |
|---|---|---|
| HFP service-level connection | :157 `[wireless] AA: inbound HFP service-level connection failed at AT+CLIP -> ERROR -- dropping the link` | HFP not established; cause unknown |
| SCO mapping | :92 `[bt-bringup] no SCO mapping for this unit -- HFP call audio will not work ([radio_hal] no SCO mapping could be extracted for chipset 0x0082 ...)` | HFP call audio not working |
| Restored bond on reconnect | :3 `[rc.ocbm] restored 2 Bluetooth bond(s) from the persist archive`; :125 `[ssp-agent] AUTH_FAILED ... status=0x05`; :151 `NEW_LINK_KEY ... key_type=auth_p192` | re-paired before the iAP2 link reached `Identified`; cause of the link-key mismatch unknown |

#### The Wi-Fi handoff needs finer timing

| Interval | Hardware MFi | AuthV3 binary |
|---|---:|---:|
| First Wi-Fi configuration reply intent → listener and mDNS advertisement | 0.382 s | 0.638 s |
| First → second Wi-Fi configuration reply intent | 1.520 s | 1.464 s |
| Local mDNS advertisement → peer service discovery | ~7.50 s | ~7.49 s |
| Second Wi-Fi configuration reply intent → first AirPlay pairing request | 6.862 s | 6.664 s |
| First Wi-Fi configuration reply intent → `/auth-setup` | 8.915 s | 9.651 s |

The recorded reply intent precedes the RFCOMM write. `carplayd` starts after the first
successful reply write. These runs used the supervisor path that requested AP bring-up
before Bluetooth and could continue after AP bring-up failed. The AP helper checks
hostapd, the local address, and DHCP when enabled. The 2026-11-28 supervisor change gates
session radio startup on host presence and a nonempty, committed host SUBSCRIBE
configuration. It stops the detached bring-up on failure of a required HAL operation.
The external-AP role keeps its independent Bluetooth path. On 2026-11-28, a live
CCPA IW416 run confirmed that HELLO alone and an empty SUBSCRIBE left the AP and
Bluetooth idle, including while the empty subscription held host presence. With
the macOS host's configuration committed, the AP reported ready after 18.54 s
and Bluetooth after 19.59 s.
The receiver was already advertising well before the second reply, so an earlier
receiver start within a configured session can save at most its observed 0.64 s startup
time unless it also changes when the peer is found. The reason for the repeated Wi-Fi
request is unverified. [Wi-Fi reply and receiver launch](../../crates/vendor/wireless/src/bt_driver.rs) ·
[Host configuration commit](../../box/ocbmd/src/main.rs) ·
[Supervisor](../../tools/session_supervisor.sh) ·
[AP readiness checks](../../boards/ccpa-imx6ul/rootfs/script/radio_ap_up.sh)

The 7.5 s discovery interval is consistent with the approximately 0, 1, 3 and 7 s PTR
query schedule in the pinned `mdns-sd` 0.11.5 implementation. OCBM starts browsing when
it advertises the receiver. This is a hypothesis. The traces lack query/reply and Wi-Fi
association or IP readiness events, so they cannot distinguish that schedule from a
late association, phone advertisement, or other delay. If capture confirms discovery
starts before the peer is reachable, align the first peer browse with link/IP readiness.
Keep the listener and local advertisement early, preserve standard backoff and use a
bounded fallback when readiness is unobservable. The hardware trace
showed an unreachable address falling through immediately to another address. Time lost
to the 3 s per-address connect timeout or 1 s failed-round retry remains unmeasured.
[Discovery code](../../box/carplayd/src/discovery.rs) ·
[Pinned dependency](../../Cargo.lock) ·
[mDNS query implementation](https://github.com/keepsimple1/mdns-sd/blob/d5e9d9caa919f9b4e4e62c6e2b5fb88decca9fc9/src/service_daemon.rs#L1868-L1902) ·
[RFC 6762 §5.2](https://www.rfc-editor.org/rfc/rfc6762.html#section-5.2)

#### Gate tuning on the observed controller

OCBM's existing `CH_LOG` stream reports `[radio_profile]` at USB daemon startup
(`event=hardware_observed`) and at Bluetooth worker startup (`event=profile_selected`).
The events record the board family, SDIO device IDs and bound drivers, observed HCI
controller and device-tree binding, hardware match, and effective policy. This build
reports `profile=baseline tuning=off`. A device that has not enumerated is reported as
unobserved. The IW416 match requires the mainline CCPA model and independent WLAN and
Bluetooth driver evidence. Future tuning must also verify the required controller
capabilities before it reports a profile applied.

The `[radio_startup]` events share the box's monotonic uptime and record the host
configuration commit, AP and Bluetooth readiness or failure, completed Wi-Fi reply
write, and initial peer browse and resolution. Use these timestamps to correlate
startup stages. Station authorization and IP readiness still need instrumentation.

On the mainline RTL8822CS CCPA, a Mac-hosted cold radio start on 2026-11-28
reached AP readiness 20.03 s after host config, Bluetooth readiness at
20.72 s, and RFCOMM listening at 26.39 s. The Wi-Fi driver reported
firmware 9.9.15 (H2C 15); H5 loaded Bluetooth firmware 0x25d77c20.
The PHY advertised two VHT spatial streams. The Mac-hosted AP template
used channel 36, 802.11n and WMM, with no VHT setting. These timings
cover adapter startup only and do not measure the GM handoff.

GPIO1_IO01 is the RTL8822CS Bluetooth reset (high = in reset). Powering the
module off with reg_wlan does not reset the Bluetooth core. After a warm
reboot that followed an H5 session, the chip did not answer the H5 sync
(uart3 rx 0, no `hci0`). A 1 -> 0 pulse on the pin recovered it. Since
2026-12-01, `radio-rtl8822cs.dtsi` passes the pin as `enable-gpios`
(active low), so `hci_h5` resets the chip on every open. This was measured
on the RTL8822CS unit, and Linux 7.2.15 brought up `hci0` after a warm
reboot. The IW416 image does not have the node, and the IW416 reset pin is
unverified.

For `gm_ccpa`, keep the RTL8822CS WLAN driver available for Bluetooth
bring-up and measure the path with the adapter SoftAP disabled. Profile
the driver and HCI readiness waits after host config and check whether
the Bluetooth-only role can skip the box receiver and its mDNS work
after the Wi-Fi configuration reply. VHT width is a separate test for
the adapter-owned AP. IW416 tuning stays off on the Realtek board.

The RTL8822CS fast-HCI trial is opt-in with a root-owned regular marker at
`/tmp/ocbm_rtl8822cs_fast_hci` or `/run/persist/ocbm/rtl8822cs-fast-hci`.
The baseline rootfs helper checks the board, SDIO ID, and the selected
controller's DT binding before attempting a bounded early HCI open. It
falls back to the original delay and the HAL still checks HCI responsiveness.
During the initial warm-reboot trials, the adapter AP started after
host configuration in both modes, but both logged `Bluetooth: no HCI device appeared
(dmesg)`. The fast path is reached only after HCI enumeration. The marker
was initially removed and saved. The later cold baseline and current
trial status are recorded below.

Two more warm-session recovery checks rebound the H5 child and the
dedicated i.MX Bluetooth UART after the host configuration arrived.
Both completed with no HCI device. The existing phone pairing was kept.
Bluetooth reconnection and pairing-latency tests still require a working
HCI after a physical power cycle.

RTL8822CS VHT20 requires a VHT-capable hostapd in the baseline rootfs and
the adapter-owned AP role. A root-owned regular file at
`/run/persist/ocbm/rtl8822cs-vht20` enables it across boots after
`persist save`. The root-owned `/tmp/ocbm_rtl8822cs_vht20` marker is
available for a single boot. To roll back either Realtek profile, remove
its persistent and temporary markers, run `persist save`, and reboot. On a
cold start in the world regulatory domain, the helper can request the
AP configuration's two-letter country code. It waits for the requested
domain and checks that the driver permits the configured channel before
starting VHT20. If either check fails, the original AP setup runs. A RAM-only test reported `state=ENABLED` and
`ieee80211ac=1` on channel 36 at 5180 MHz and 20 MHz width. With stock
hostapd, it logged `hostapd_vht_unsupported` and fell back to an enabled
HT20 AP on the same channel. A host configuration with `wifi_ap: false`
logged `external_ap` and left no adapter hostapd process running. The
RAM overrides were removed after testing. Maximum throughput and a handoff speedup remain unverified.

After a physical power cycle, this unit restored H5 and reconnected on
the existing pairing with the legacy AP. Host config to Bluetooth ready
was 22.99 s. A subsequent warm reconnect with the RAM-only VHT20 trial
also reached RECORD and the first video frame on the same pairing.
First mDNS browse to resolution measured 12.63 s on the cold baseline
and 0.26 s on the warm VHT run. The differing startup conditions mean
this is not a controlled latency comparison. The fast-HCI marker stayed
off for both runs.

A subsequent warm comparison kept the channel, 20 MHz width, and phone
pairing fixed. The 802.11n control and VHT20 trial both reached the first
video frame. First mDNS browse to resolution was 0.81 s and 0.87 s
respectively; the first Wi-Fi config reply to RECORD was 2.85 s and
2.89 s. On VHT20, the driver reported 65 Mbit/s TX (one spatial
stream) and 130 Mbit/s RX (two spatial streams), both VHT MCS 7. These
are PHY rates. Throughput was not measured.

One VHT restart exposed a process ownership race. The AP helper now
allows time for hostapd to publish its PID after daemonizing and checks
the process name and trial configuration before treating it as owned.
The corrected RAM-only run streamed successfully.

Two subsequent 30-second CarPlay media samples on the same pairing
covered video and music. The adapter reported no additional TX retries
or failures, and the Mac reported no stream gaps or decrypt failures
in either mode. The AP reported 130 Mbit/s TX on HT20 and 173.4 Mbit/s
TX on VHT20. The received video and audio traffic differed between runs,
so these are link observations and a light media-load check, rather than
a maximum-throughput comparison.

With fast HCI enabled, both a warm restart and a physical cold start
logged `early_up_confirmed` and reached RFCOMM listening. On the cold
start, host configuration to Bluetooth readiness fell from 22.99 s
to 20.14 s. The same pairing reconnected and CarPlay reached the first
video frame. This is one cold comparison.

The RTL8822CS bench unit now has the VHT-capable hostapd in its baseline
rootfs and both Realtek profile markers saved in its persist archive.
The final flashed overlay applied VHT20 after requesting the configured
country during AP startup.

The same 2026-11-28 run identified `ccpa-iw416` and selected the baseline profile.
Peer resolution took 4.41 s after the first browse. The box reached `RECORD` and the
macOS host enqueued the first video frame. This single baseline run captured no
timestamped station authorization, IP readiness or mDNS packet evidence, so it does
not establish whether changing browse timing would help.

A bonded reconnect on the same running AP showed the station reappear by
uptime 455.05 s after an absent sample at 446.31 s. The next Bluetooth Wi-Fi
configuration replies completed at 460.00 s and 460.02 s. The IPv4 neighbour
entry was present even with no station, so its presence cannot time IP readiness.
The driver's station dump supplied no authorization field. The receiver log
advanced from one to three `RECORD` completions during the observation window,
with no additional initial-browse or first-resolution event in that log. Use a
per-connection marker for future reconnect measurements.

The live CCPA image exposes `/run/hostapd/mlan0`. Temporary bench observers
recorded the following box uptime during a bonded reconnect after relaunching the
macOS host. The packet observer records protocol and direction without retaining
addresses, DNS names, or packet contents. The receiver correlates TCP accept and
local `RECORD` completion by connection ID.

| Event | Box uptime |
|---|---:|
| Host configuration committed | 552.95 s |
| AP ready / Bluetooth ready | 559.79 s / 560.24 s |
| First peer browse | 568.29 s |
| First outgoing mDNS query | 568.301 s |
| hostapd station authorized (`AP-STA-CONNECTED`) | 568.41 s |
| DHCP ACK sent | 568.577 s |
| First incoming mDNS response | 568.691 s |
| Peer service resolved | 569.74 s |
| Control TCP accepted | 569.78 s |
| Local `RECORD` handling complete | 570.25 s |

The host enqueued a first video frame. The first observed mDNS query preceded
authorization by 0.11 s and the DHCP ACK by 0.28 s. The packet observer does not
identify which response supplied the discovered service. DHCP ACK transmission
and received mDNS traffic are observable milestones. The ACK alone cannot prove
the client installed its IPv4 address.

A fresh pair after clearing the iPhone and box pairing state reproduced the
ordering. The first outgoing mDNS query (950.059 s uptime) preceded station
authorization by 0.30 s and the DHCP ACK by 1.63 s. Incoming mDNS traffic arrived
at 950.741 s, before the IPv4 DHCP ACK. Peer discovery took 4.10 s from browse
start. TCP accept to local `RECORD` completion took 1.83 s, and the host
enqueued its first frame. These observations support an A/B test of a bounded
readiness gate. Waiting exclusively for an IPv4 DHCP ACK could delay browsing
even when mDNS traffic is already reaching the AP.

A repeat bonded baseline reached the first frame about 16.6 s after host
configuration, using Mac wall time aligned to box uptime with a UART sample.
The first query preceded station authorization by 0.18 s, and browse-to-peer
resolution was 1.29 s. The packet trace showed outgoing queries at roughly
0, 1, 3 and 7 s after browse began.

#### IW416 initial browse bench experiment

Wireless `carplayd` starts the listener and registers its local advertisement
before the gate. A root-owned regular file at `/tmp/ocbm-iw416-mdns-align` with
no group or world write permission enables the experiment for the next receiver
start. It requires a verified mainline CCPA IW416 and the `mlan0` wireless path.
The gate waits up to 700 ms for hostapd to report an authorized station, then
starts the standard browse. An unavailable control socket falls back to
baseline. `event=mdns_browse_gate` reports the effective profile and outcome.

The 2026-11-28 bonded runs below used the same final receiver build and existing
pairing, with a host relaunch per run. The enabled run logged
`profile=iw416-mdns-align outcome=authorized elapsed_ms=8` and reached the first
frame. The disabled run logged `profile=baseline outcome=disabled`.

| Gate | Browse → peer resolved | Host configuration → first frame, approximate |
|---|---:|---:|
| Enabled | 1.14 s | 18.07 s |
| Disabled | 1.28 s | 16.88 s |

This pair shows a shorter browse interval with the gate enabled and a longer
end-to-end interval. It does not demonstrate an end-to-end gain. The gate
remains off by default.

The enabled fresh-pair run hit the 700 ms deadline and started browsing 0.79 s
before station authorization. Browse-to-resolution took 4.43 s (4.10 s in the
earlier gate-off fresh pair). The enabled run reached `RECORD` and the first
frame. The two fresh pairs are individual observations. The deadline worked as
designed and the results do not support changing the default.

The tested receiver and gate opt-in are installed in this bench box's
flash-backed OCBM overlay. Its boot hook creates the root-owned marker before
the accessory starts. The source build still requires opt-in. Replacing this
box's overlay can remove the boot opt-in and the locally provisioned signer.

1. **Instrument the existing path first.** Use monotonic timestamps and a per-attempt
   correlation ID for actual Bluetooth connect and Wi-Fi reply completion, AP readiness,
   station association and WPA completion, IPv4 lease or usable IPv6 neighbour, mDNS query
   and response, route dial or TCP accept, AirPlay setup, `RECORD`, and first video frame.
   Collect BT/WLAN counter deltas for the same window. Use the hostapd control socket event
   stream when present. `hostapd_cli` is absent on the measured image. Record event types,
   status and durations and omit credentials and device identifiers. Measure USB queue
   latency separately under media/control load. USB carries projection and control traffic
   between the box and the host. [hostapd control events](https://w1.fi/hostapd/devel/wpa__ctrl_8h.html) ·
   [Box and host roles](../ocbm/01_ROLES_AND_MFI_SOURCE.md)
2. **Try Classic Fast Connectable on IW416 only.** Check the board and image, the full SDIO
   vendor/device pair, bound WLAN driver and active AP interface/phy, and separately the
   selected HCI controller, its driver and DT binding, manufacturer and firmware, and
   advertised commands/features. Require an explicit bench opt-in and leave it off by
   default. Apply before pairing from one owner and check command completion, effective
   page-scan state, discoverability and SSP. Preserve the existing HCI scan-enable/EIR
   and HFP setup. Restore and verify the prior policy on failure, shutdown or teardown,
   and reconcile it on restart. BlueZ documents that the setting survives controller
   power cycling. Linux selects a shorter page-scan interval and uses interlaced page
   scan when the controller supports it. A gain here affects incoming Classic link
   establishment and trades for a higher scan duty cycle and power use.
   [BlueZ management API](https://bluez.readthedocs.io/en/latest/mgmt-api/#set-fast-connectable-command) ·
   [Linux HCI implementation](https://github.com/torvalds/linux/blob/master/net/bluetooth/hci_sync.c) ·
   [Existing HCI setup](../../crates/bt-common/src/hci.rs)

   On the live IW416 bench box, BlueZ reported Fast Connectable supported and
   initially off. An enable/disable trial verified the controller's page-scan
   interval change from 2048 to 256 slots (1.28 s to 160 ms). The window stayed
   at 18 slots (11.25 ms) and the scan type changed from standard to interlaced.
   Disabling restored the original interval, window and scan type. Discoverable,
   connectable and SSP flags remained set throughout. The mDNS gate stayed
   enabled for this trial. These are controller measurements, without a
   connection-latency result.

   The bench `btd` build checks the IW416 hardware match, firmware identity,
   and controller capability before applying the opt-in. A bonded reconnect
   verified `action=apply outcome=verified` before RFCOMM listen and reached
   `RECORD` with the mDNS gate held enabled. App shutdown logged a verified
   restore to 2048/18 slots and standard scan, then cleared the recovery marker.
   This bonded run did not produce an incoming RFCOMM accept event. Use fresh
   pairing to measure the incoming link the feature targets. The opt-in is off
   after this test, and the bench `btd` is staged in RAM (a manual, owner-directed
   single-file bench transfer, not an install or update path; a unit carrying a
   hand-copied part is INCOMPLETE and must not be distributed).

   The Fast Connectable-off fresh pair reached the first macOS video frame.
   Incoming RFCOMM accept to the first Wi-Fi configuration reply took 0.29 s,
   to local `RECORD` took 7.31 s, and to first frame took about 8.02 s.
   The 20.34 s listener-to-accept interval includes the operator's wait before
   selecting the box and is not a measurement of Bluetooth paging latency.

   The enabled fresh-pair retry after clearing both stores verified interlaced
   page scan and recorded an incoming RFCOMM accept. Accept to first Wi-Fi
   reply took 0.32 s, to local `RECORD` 7.47 s, and to first frame about
   8.20 s. The mDNS gate stayed enabled. These post-accept intervals do not
   measure the time the phone spent paging before the link came up.
3. **Keep the baseline on other boards.** A different driver/firmware, an unverified
   controller, or a missing or ambiguous match keeps existing settings. Test any AP or
   channel proposal against the active phy and regulatory state on the actual target.
   HT40 increases potential throughput. 802.11r accelerates roaming between APs.
   Neither provides evidence of a shorter first join here. Leave inquiry parameters,
   forced PHY/packet changes, UART speed and AP security alone during the page-scan
   experiment. [NXP datasheet](https://www.nxp.com/docs/en/data-sheet/IW416.pdf) ·
   [Cisco fast-transition documentation](https://www.cisco.com/c/en/us/td/docs/wireless/controller/9800/17-18/config-guide/b_wl_17_18_cg/m_fast_transition_ewlc.html)
4. **Run separate fresh-pair and bonded-reconnect A/B series.** Alternate baseline and
   opt-in with the same phone, image, channel, auth source and controlled RF conditions.
   Compare per-stage medians, high percentiles and failure counts. Check reconnect
   reliability, HFP/coexistence and stable video. Repeat after a reboot and a radio
   restart to verify rollback. Repeat the same checks on each additional CCPA variant
   or C2Air image before enabling tuning there.

### 1. The problem, stated precisely

CCPA ships with at least six WLAN/BT parts. Per the resources repo's
`01_Firmware_Architecture/device_variants_and_conversion.md`, **only the driver tarball for a
unit's own chip is in its rootfs** — there is no fallback set. Delete a variant's WLAN files and
its radios are gone until it is reflashed.

The project's owned bring-up scripts (`wlan_on.sh`, `bt_on.sh`, `attach_bluetooth.sh`,
`wlan_off.sh`) are hardcoded to NXP IW416: `/lib/firmware/nxp/iw416_ko.tar.gz`,
`insmod mlan.ko/moal.ko`, `fw_loader_linux` + `hciattach`.

**Before the seam,** `tools/session_supervisor.sh` called those scripts by literal path at four
sites. On a Realtek unit the files do not exist, so wireless bring-up **failed silently** while
wired projection kept working. The failure was invisible: the calls ran inside a detached
`setsid sh -c` whose output was redirected and whose exit status was not examined. Those four
sites now call `radio_hal.sh` (`session_supervisor.sh`: `wifi_ap_on` and `bt_on` inside
`wireless_up`, `wifi_ap_off` at both `wireless_down` teardown branches). The old paths remain
only in comments recording the change.

#### Why "it's Linux, it should be generic" does not apply here

On a standard distribution, four things make radio bring-up generic. This platform has none of
them:

1. **In-tree drivers.** `88x2cs.ko` (Realtek SDIO), `bcmdhd.ko` (Broadcom FullMAC),
   `moal.ko`/`mlan.ko` (NXP) are out-of-tree vendor forks. Realtek's SDIO 8822 parts are still
   not mainline; `bcmdhd` is Broadcom's out-of-tree driver, not mainline `brcmfmac`.
2. **udev/modalias auto-binding.** Normally the device advertises an ID and udev loads the
   matching module unattended. No such rule exists for these vendor modules, so a shell script
   must read the SDIO ID and choose.
3. **cfg80211/nl80211 as one API.** That layer makes `wlan0` mean the same thing everywhere.
   These drivers each use their own naming parameter instead: `if2name=`, `iface_name=`,
   `uap_name=`.
4. **A standard firmware loader.** Each vendor ships a tarball with its own layout, extracted to
   `/tmp` at boot.

Busybox is not the gap; it provides `ifconfig`/`ip`. The gap is the 2014 kernel (3.14.52), which
has no in-tree support for any of these parts.

**Design consequence:** once the driver is loaded and the controller attached, everything above
is generic: `hci0`, `hciconfig`, BlueZ mgmt and `hostapd` behave uniformly, and an audit of the
Rust sources found **no hard chipset dependency**. The chipset-specific region is the span that
mainline's abstraction would cover. The HAL rebuilds that missing abstraction at that boundary.

### 2. The rule

**Never branch on a chipset whitelist for behaviour.** An unrecognised variant falls off the end
of a `case` and gets no path. The same constraint governs `tools/ncm_base_install.sh`. A
chip-name table for *logging* is allowed; nothing may act on it.

### 3. Adopt the vendor's mapping, not their mechanism

Every unit ships `/script/init_bluetooth_wifi.sh` (the vendor's SDIO-ID dispatcher) and
`attach_bluetooth.sh`. `ncm_base_install.sh` preserves them (`is_radio()` protects them by
explicit basename); its comments state that on non-IW416 units the vendor scripts "are KEPT and
become the on-demand radio path".

Separate the vendor's **observations** from their **choices** (CLAUDE.md doctrine):

* **Observations — adopt verbatim.** The per-chip `insmod` lines with their parameters, the
  attach helper with its baud and protocol, the firmware tarball path, and the *ordering
  constraints* (on 0xc822 and SD8987 the BT attach must wait for the WLAN driver or the chip
  wedges). They are fleet-deployed and working, and cannot be re-derived for parts the project
  does not own.
* **Choices — do not inherit.** Executing the dispatcher wholesale re-imports:
  - `/script/attach_bluetooth.sh &` — **fork-and-return**: the uncoordinated double bring-up
    recorded in "HISTORICAL — bring-up race and health check" below, which did not converge in 7+ minutes;
  - the Broadcom branch backgrounding `brcm_patchram_plus` the same way;
  - the SD8987 branch's `dmesg | grep "woal_request_fw failed" && reboot`, a reboot inside a
    radio bring-up that would bypass `session_supervisor`'s escalation ladder and its persistent
    reboot budget;
  - `tar -xvf … -C /` overlays written into the rootfs per boot;
  - a BT health check that is object existence, which a dead chip passes.

**The AP layer is always ours — never delegate it.** On a stripped box the vendor's
`start_bluetooth_wifi.sh` reads config through `riddleBoxCfg`, which the OCBM base removes. The
calls are *not* `test -e`-guarded, so with it gone that script seds an **empty `wpa_passphrase`
into `/etc/hostapd.conf`** (persistent, on flash) and falls back to `WLANIP=<ADAPTER_IP>`,
which is NCM's own address, then repoints the DHCP pool onto the management subnet. Its teardown
`killall`s every `udhcpd`, including NCM's, which carries the management control channel.

### 4. The two scripts

#### `boards/ccpa-imx6ul/rootfs/script/radio_detect.sh` — read-only, emits `/tmp/radio_caps`

Two phases, split by cost:

* **Cheap, pre-driver (milliseconds):** SDIO `(vendor, device, class)` via a **glob** of
  `/sys/bus/sdio/devices/*/`, never the vendor's hardcoded `mmc0:0001:1` (its host index and
  RCA are enumeration artefacts). Firmware tree, `*_ko.tar.gz`, attach-helper presence, backend
  tier.
* **Post-load:** the interface name and MACs, obtained by **enumerating** `/sys/class/net/*` for
  `wireless`/`phy80211`, never by assuming `wlan0`.

Backend tiers, first match wins:

1. **`baseline`** (added 2026-10-30): the mainline baseline image (`/etc/baseline-release` and
   its own `/usr/sbin/radio`). No vendor dispatcher or module tarball exists there; the image's
   `radio up` identifies the chip by its SDIO id and loads that chip's drivers from the kernel
   module tree. `radio_hal.sh` calls `radio up` for `wifi_ap_on`/`bt_on`, keeps its own
   convergence tests (enumerated interface; a strict real HCI name read) and its own AP layer
   (`radio_ap_up.sh`, shared with `mapped` through `ap_layer_up`), and names no chip. `sco_on`
   has no mapping there (exit 3). Verified on the IW416 unit (`baseline/README.md` §7.0e).
2. **`owned`** (`/script/wlan_on.sh` + `bt_on.sh`).
3. **`mapped`** (the vendor dispatcher).
4. **`none`**.

The mapping is extracted with **no chipset table**: intersect the modules in *this unit's own
tarball* with *this unit's own dispatcher's* `insmod` lines. An unanticipated part still
resolves, because every unit ships a dispatcher that knows its silicon and a tarball that names
its modules.

Two extraction details found in testing:

* Anchor the `insmod` match on `/tmp/` — the dispatcher's success/failure `echo` strings also
  contain `insmod <module>`, and a greedy `sed` picks the echo.
* Anchor the attach-command match at line start, or it matches the `if [ -e … ]` guard above it.

##### The SCO/HFP lines are extracted PER BRANCH, and that is not the same problem (2026-09-03)

`RADIO_BT_SCO_MTU_CMD` and `RADIO_BT_SCO_ROUTE_CMD` join the descriptor, carrying the vendor's own
post-attach SCO setup so `sco_on` can restore it after the daemon's controller reset. The insmod
and attach lines are discriminated implicitly, by which modules the unit's tarball holds and which
attach helper it ships. **The SCO lines are not.** They appear in several chipset branches with
different contents:

| branch | `scomtu` | routing command |
|---|---|---|
| `0xb822` / `0xc822` / `0xb733` (Realtek) | `hciconfig hci0 scomtu 240:32` | **none** — Realtek routes SCO over HCI by default |
| `0x4354` / `0x4335` (BCM4354) | none | none |
| `0x4358` / `0xaa31` (BCM4358) | `hciconfig hci0 scomtu 240:32` | `hcitool -i hci0 cmd 0x3f 0x1c 0x01 0x02 0x00 0x00 0x00` |
| `0x9149` / `0x9141` / `0x9159` (NXP) | `hciconfig hci0 scomtu 240:32` | `hcitool -i hci0 cmd 0x3f 0x1d 0x00` |

A whole-file `head -1` would hand one chip another chip's vendor-opaque HCI command, which breaks
the no-chipset-whitelist rule from the other side. `attach_branch()` therefore selects the branch by
**this unit's own SDIO id** against the dispatcher's own `if/elif` chain. No table or whitelist is
involved; an id the dispatcher does not mention yields nothing, and the seam reports `unsupported`.
Three details the extraction needs:

* **Count `if`/`fi` depth.** The NXP branches close an inner `if [ $configBurned -eq 0 ]` *before*
  their `scomtu` line, so "stop at the first `fi`" drops the lines being extracted.
* **A single-branch attach script is its own branch.** The owned IW416 rewrite has no `sdioCardID`
  dispatch at all; falling back to the whole file is correct there and only there.
* **Strip trailing comments.** The owned rewrite annotates inline
  (`hcitool … 0x3f 0x1d 0x00   # route SCO to HCI`) while the vendor comments the line above. `#`
  only starts a comment in the shell's *input* — the result of a variable expansion is never
  re-scanned — so a captured trailing comment reaches `hcitool` as four extra positional arguments.

The routing command is recognised by the **vendor's own annotation** ("route sco data to hci", same
line or the one above), never by matching raw opcodes, which would be a chipset table in disguise.

Verified against every branch of the stock 2025.10 `attach_bluetooth.sh` and against the owned
rewrite; an unknown SDIO id refuses both lines.

#### `boards/ccpa-imx6ul/rootfs/script/radio_hal.sh` — the seam

Verbs `probe | status | wifi_ap_on | wifi_ap_off | bt_on | bt_off | sco_on`.
Exit `0` converged now · `1` ran and failed · `2` already converged · `3` unsupported on this
unit. Single-flight `mkdir` locks per subsystem; state published atomically to
`/tmp/.radio_wlan_state` and `/tmp/.radio_bt_state`.

Three contract clauses, each from an observed failure:

1. **Convergent on return, never fork-and-return.** When an `_on` verb returns 0 the radio is up
   *and responsive* and nothing it started is still in flight.
2. **Responsiveness, not existence.** Convergence is a real HCI round-trip (read the local name
   back under a timeout), because `hci0` can exist — and even read `UP RUNNING` — with a chip
   that answers nothing.
3. **Never reboot, never touch session daemons.** A backend that believes only a reboot can
   recover says so with an exit code and lets the layer that owns reboot policy decide. The HAL
   never signals `carplayd`/`btd`/`ocbmd` — it cannot know whether a
   live session is wired-owned, which is what the supervisor's conditional reap (`wireless_down` in `tools/session_supervisor.sh`)
   exists to decide.

**Naming is load-bearing.** The supervisor's teardown runs in a detached `sh -c` whose own argv
its own `pkill` patterns can see (2026-08-01: a plain `pkill -f` killed the teardown subshell
before it reached `wlan_off`, orphaning a still-beaconing AP). The script name and every verb
must therefore avoid `carplayd`, `btd`, `ocbmd`, `hostapd`. Audited clear; re-audit before
renaming a verb.
The opposite trap (measured 2026-10-30 on the mainline baseline, BusyBox 1.38): **`pgrep -f` /
`pkill -f` read only the first 1 KiB of a command line**, and `wireless_up`'s bring-up wrapper was then a 4,204-byte `sh -c`
that named `/usr/sbin/btd` at byte 4,157 (it is about 4.4 KiB since the 2026-11-28 `projection_config_ready`/radio-event
additions, with `/usr/sbin/btd` still near its end, far past the 1 KiB window), so `pgrep -f` could not see it during its radio phase and a second edge
started a second `btd`. The supervisor finds `btd` and the wrapper with `grep -qs '[/]usr/sbin/btd'
/proc/[0-9]*/cmdline` (reads the whole command line) and its teardowns `kill` that list before their `pkill`s
(baseline/README.md §7.0f).

**A powered-down adapter skips the "already converged" probe** (`do_bt_on`, 2026-10-30). The teardown leaves hci0
attached but DOWN, where every name read fails at once with ENETDOWN, so the reluctant five-read probe could only miss
and cost ~8 s per bring-up. When `hciconfig` reads DOWN, `bt_on` goes straight to the power-up check below it; any
other state still gets the full probe.

**The owned AP layer is invoked as `/script/radio_ap_up.sh`, never
`/script/start_bluetooth_wifi.sh`.** Every unit already ships a vendor file at that second path,
so an existence test proves the file is there, not that it is ours, and running the vendor copy
is the destructive case in §3.

**AP IPv6.** `radio_ap_up.sh` writes `disable_ipv6=1` for the AP interface on every AP start, except while
`/tmp/carplay_ap_ipv6` exists: then it writes `0` and logs `IPv6 link-local kept on <if>
(carplay_start_session.wireless)`. `btd` owns the marker (`box_common::net::set_ap_ipv6`, called when it arms each
Bluetooth session): pushed `carplay_start_session.wireless` on = create the marker and write `disable_ipv6=0` at once;
lever off with a marker present = remove it and write `1`; lever never on = nothing touched. Reason: `0x4301` hands
the phone the AP interface's `fe80::` address (../carplay/02_SESSION_LIFECYCLE.md §4.5). Without IPv6 on the AP
interface the `0x4301` is not sent (`no link-local address on "wlan0"`, device-observed). Marker path: not tested
on device.

### 5. Hardware-validated results (RTL8822CS, 2026-08-15)

Detection and mapping, on a chipset with **no repo backend**:

    RADIO_CHIP=realtek_rtl8822cs   SDIO vendor=0x024c device=0xc822 class=0x07
    RADIO_FW_TREE=/lib/firmware/rtlbt      KO=rtl8822_ko.tar.gz
    RADIO_WLAN_INSMOD="insmod /tmp/88x2cs.ko if2name=sta0;"
    RADIO_BT_LDISC_KO=rtk_hci_uart.ko
    RADIO_BT_ATTACH_CMD="rtk_hciattach -s 115200 ttymxc2 rtk_h5"
    RADIO_BT_AFTER_WLAN=1
    RADIO_BACKEND=mapped

Bring-up:

* `wlan0` appeared with a valid per-unit MAC. The address is not recorded here (same rationale as
  commit 42f5052: this repo is public and a hardware address is trackable).
* `hci0` converged in ~2 s and answered a real name read (`RTK_BT_4.2`, `UP RUNNING`, 57 events /
  69 commands exchanged).
* The attach helper survived the SSH session closing; `ncm0` and the management channel were
  untouched throughout.
* `sta0` did **not** appear: `if2name=sta0` names the *secondary* interface, which requires
  STA/P2P mode (no `wpa_supplicant` on this unit). `wlan0` is primary on Realtek, consistent with
  the vendor's BT wait being on `wlan0`.

#### Four defects found only by running it

1. **Presence ≠ ownership.** The first `wifi_ap_on` would have run the *vendor's*
   `start_bluetooth_wifi.sh`. Fixed by the unambiguous `radio_ap_up.sh` name. Verified after the
   fix: `hostapd.conf` still `wpa_passphrase=<box default passphrase>`, `ncm0` still `<ADAPTER_IP>`.
2. **`UP RUNNING` does not prove a live controller.** A wedged controller reported `UP RUNNING`
   while every name read timed out (the dead-radio case in "Fix 1" below, reproduced live). The
   responsiveness check caught it.
3. **Reclaim the UART before re-attaching.** Attaching while the previous helper still held
   `ttymxc2` produced `OP_H5_SYNC Transmission timeout` → `Retransmission exhausts`. Recovery
   needs the helper killed, **the line-discipline module rmmod'd**, and the reset GPIO driven
   `1` → `0` (polarity matters; the reverse is a no-op that looks correct in the log), then
   re-insmod and re-attach, retried. With that, the HAL **recovers a wedged controller**; the
   vendor path cannot, because its existence-only check never detects the wedge.
4. **The probe is not a clean oracle.** Measured: this controller intermittently times out a
   name read, roughly one attempt in four, with the next second's attempt succeeding. Rule:
   **strict to declare success, reluctant to destroy.** A false negative on "is it already up?"
   resets a working chip, which during a live session drops the phone. Decisions therefore use a
   spaced multi-attempt probe; poll loops keep the single-shot.

<a id="6-where-it-installs-and-why-not-in-the-ocbm-installer"></a>
### 6. Where it installs

**The HAL is installed by the baseline conversion (`ncm_base_install.sh`) and is also part of the one OCBM set.**
Installing these three set lines on the NCM base is an owner-approved Rule #1 exception (2026-11-30), the only
one: the base is not an OCBM install, and OCBM itself installs only as the complete set.
The baseline conversion strips the vendor stack and installs the owned boot path, so it installs the
seam. `radio_detect.sh`, `radio_hal.sh` and `radio_ap_up.sh` are also lines of `baseline/common/shared/ocbm-set`,
so every OCBM install, update or flash (`ocbm_install.sh`, `ocbm_overlay.sh`) installs them with the rest of the
set. There is no OCBM install without the seam.

**The seam is installed on purpose.** Chipset-specific bring-up, drivers and firmware are never installed from the
repo overlay (those are the IW416 baseline's; each unit keeps its own). `radio_detect.sh`, `radio_hal.sh` and
`radio_ap_up.sh` are the sanctioned exception and ARE installed (the `ncm_base_install.sh` boot path, and every
OCBM installer as part of the complete set). They carry no firmware path, no module name and no attach-helper
invocation, and resolve a unit's bring-up at runtime from that unit's own dispatcher, so they cannot put one chip's
bring-up on another chip's board. `is_radio()` matches `radio_*`, so they are also protected from deletion. Removing
them from an install list to "restore compliance" leaves every non-IW416 unit with callers naming scripts it does
not have, and an OCBM install without them is INCOMPLETE.

The OCBM set ships `session_supervisor.sh`, the HAL's *caller*. The OCBM installer must therefore
**assert** that the seam exists on the target, not assume it. This is the manifest cross-reference
check listed in §7: for every shipped `*.sh`, extract its absolute-path references and require each
to be in the manifest, present on the target (provided by the base conversion), or explicitly
declared an optional reference. Run against the
manifest **as it stood before the seam landed**, on a Realtek unit, that check would have failed on
`wlan_on.sh`, `bt_on.sh`, `wlan_off.sh`, three phases before anything switched.

> **Warning: this class of failure is not closed (it cost a full day on 2026-08-28).** The
> 2026-08-16 re-check is narrow: the supervisor no longer names `wlan_on.sh`/`bt_on.sh` (the old
> paths remain there only as a comment), and the one OCBM set includes the seam. The *mechanism*
> that made those failures silent is narrowed but still live:
>
> - `tools/session_supervisor.sh` calls `sh /script/radio_hal.sh <verb>` inside detached `setsid`
>   wrappers. `wireless_up` checks the `wifi_ap_on` (`/tmp/wlan.log`) and `bt_on` (`/tmp/bt.log`)
>   status: any status other than 0 or 2 logs `[radio_startup] event=ap_failed` or
>   `event=bluetooth_failed` and `[sup] ... bring-up stopped (radio HAL status N)` to `/tmp/box.log`
>   and ends the bring-up before `btd` starts. The `wireless_down` teardown calls (`wifi_ap_off`
>   to `/tmp/wlan_off.log`, `bt_off` to `/tmp/bt_off.log`) have no status check.
> - If `/script/radio_hal.sh` or `/script/radio_detect.sh` is ABSENT from the target, the
>   shell writes `sh: /script/radio_hal.sh: not found` into the verb's log and the bring-up stops
>   with a non-zero status in `/tmp/box.log`. That line reaches the host only through `CH_LOG`,
>   after the host enables it with `CT_LOG_CTL`.
> - **No protocol step detects it.** The OCBM claim, `CT_HELLO_ACK`, the MFi relay (a real 945-byte
>   certificate and 128-byte signature), `CT_SUBSCRIBE` and `HOST_PRESENT` all still succeed,
>   because none of them touch the radio path. The box looks healthy to the host while
>   Bluetooth never comes up.
>
> **When debugging "BT does nothing", check these first:**
> 1. `ls /script/radio_hal.sh /script/radio_detect.sh` on the target. A box that received hand-copied
>    parts (for example from the removed subset tool `ocbm_push.sh`, whose default set was `ocbmd` +
>    `btd`, or a manual `box_deploy.sh`/`scp` transfer) can hold a supervisor that depends on files it
>    never received. Such a box is an INCOMPLETE install and must not be distributed; reinstall the
>    complete set with `tools/ocbm_install.sh` (or reflash the overlay from `tools/ocbm_overlay.sh`).
> 2. `cat /tmp/bt.log /tmp/wlan.log` for the HAL's own output, and `grep radio_startup /tmp/box.log`
>    for the supervisor's stop status.
>
> Then read `CT_BOX_HEALTH` bit 0 (`BH_HCI_PRESENT`), which since 2026-08-29 means `hci0` is UP via
> `HCIGETDEVINFO`. A health of `0x50` (`btd|rootfs-ok`) with bit 0 clear was this fault's exact signature on 2026-08-28;
> since the 2026-11-28 status checks stop the bring-up before `btd` starts, bit 4 (`btd`) is now clear too. Full account: `../ops/06_CORRECTIONS_LEDGER.md` `R-20W-5`.
>
> Two related facts: `hci_uart` is a **loadable module** on the CCPA, shipped inside
> `/lib/firmware/nxp/iw416_ko.tar.gz`; if nothing `insmod`s it, the `n_hci` line discipline is
> never registered and `hciattach` fails `EINVAL`. The box's `/tmp` is a **tmpfs on a USB-powered
> device**, so unplugging it to move it between bench and head unit IS a power loss:
> `/tmp/radio_caps` and any extracted `.ko` vanish on every move. `radio_hal.sh` re-derives both;
> any future step that caches into `/tmp` must assume it starts empty.

Current state: the supervisor names only `radio_hal.sh`, and the one OCBM set includes the seam,
so every installer ships it with the supervisor. The generic assertion is still unwritten (§7).
The warning once in `tools/ocbm_push.sh` for a supervisor pushed to a box missing the seam was
removed with that tool: `ocbm_push.sh` installed a subset of OCBM and has been deleted.

Classification: **a rule gap, not a rule violation.** The WLAN variant rule policed radio *files*
in both directions but had no assertion over radio *references inside non-radio files the
installer ships*.

### 6b. Wireless CarPlay session, RTL8822CS, 2026-08-15

With the radios up through the seam and the macOS host app connected over OCBM:

    SUBSCRIBE sent (36848 B config) -> box session event: PRESENT
    phone ABSENT -> phone PRESENT (~15 s: association + handshake)
    [relay] RS_OPEN conn=1 wireless=true
    HEVC 1920x720, A/V decrypt video ok=690 fail=0, audio codec=1 48000Hz 2ch
    voice=33pps (Siri uplink live)
    100+ iAP2 metadata messages; three album artworks up to 141 KB
    steady state: 33-36 fps, jitter 24-30 ms, AVmon gaps=0 fails=0

**Open: startup decode transient.** During establishment the video decoder produced bursts of
`Frame enqueued with decode failures — requesting keyframe to re-sync`, peaking at 136 in a
single second, with `hvcC` re-parsed repeatedly alongside them. It self-clears within ~90 s and
the session then runs cleanly: a startup-latency issue, not a session failure. The pattern (an
IDR request after each failure, a fresh `hvcC` parse after each IDR) suggests the decoder
session is rebuilt on every re-sync request in a brief feedback loop. The *decrypt* counters
are clean (`fail=0`) throughout, so the fault is downstream of decryption.

**Interface selection (2026-10-30).** This Realtek run used `wlan0`, the name
the Rust side hardcoded at the time. Shared Rust now enumerates wireless interfaces through
`/sys/class/net/*/phy80211`, prefers `wlan0` among multiple candidates and falls back to
`wlan0` if enumeration finds none. Mainline IW416 uses `mlan0`. For radio tuning, identify
the actual AP interface and phy from the live AP state. The compatibility fallback provides
no evidence of hardware capability, and Broadcom remains untested. [Interface selection](../../crates/box-common/src/net.rs) ·
[Receiver setup](../../crates/vendor/wireless/src/av.rs)

### 6c. What the box does with app-pushed config

Only the gm_ccpa app pushes Wi-Fi keys, `wifi_ssid` and `wifi_pass` (`SubscribeConfig.kt`); the macOS app pushes none of them (only `wifi_ap:`). It sent a third, `wifi_channel`, until
2026-10-07, when the owner decided the app sends no channel on purpose. The box still accepts
`wifi_channel` from a host that sends it, and only replaces the stock `channel=` line when one is
supplied. `apply_host_wifi_creds()` rebuilds `/etc/hostapd.conf` from a pristine `.stock` snapshot with
them (rebuild, not sed-substitute, because an SSID or passphrase can contain regex/delimiter
characters). What survives after that depends on the role:

| | bridge role (`wifi_ap:false`) | box-AP role (`wifi_ap:true`) |
|---|---|---|
| SSID | honored | **overwritten** with `ccpa-<4hex>` |
| passphrase | honored | honored (written only when absent or <8 chars) |
| channel | honored | honored (unless `/etc/wifi_use_24G` forces ch 6) |

The box-AP SSID overwrite is long-standing — the old `wlan_on.sh` did the identical `sed` — but
it sits awkwardly against docs/carplay/04_CAPABILITIES_AND_CONFIG.md's doctrine that configurable CarPlay state is app-driven and
the box presents app-pushed config. In box-AP mode the box names its own AP and the app cannot
override it. Status: unchanged, because changing it would also alter IW416 baseline behaviour.
It is a doctrine gap, not a design decision.

**Bluetooth: the app pushes no name at all.** There is no `bt_name` key; the box names itself. The seam's `bt_on`
sets `ccpa-<4hex>`, then `btd` overwrites it with `CarLink-<suffix>` (`accessory_name("CarLink")`), which is what the
phone sees; only the box-AP SSID uses `ccpa-<4hex>` (see "One box, one name" below and §7). Naming is a *box* concern in both roles, so an app that wants to brand the BT
identity currently cannot.

#### One box, one name — the intent, and why it is NOT yet achieved

*(Scope note, 2026-10-08: this intent is the stock box-AP role's, where the box's own SoftAP SSID and its
Bluetooth name should match. In the `host/gm_ccpa` bridge role the AP is the vehicle's hotspot and the box
raises none, so "one name" does not apply there; the adapter still advertises `CarLink-<suffix>` from
`bt_name_from()`. An app-pushed `bt_name` is recorded as an upstream proposal, with its costs, in
`host/gm_ccpa/docs/11_HARDENING_PLAN.md` — D9.)*

Wi-Fi and Bluetooth must advertise the same `ccpa-<4hex>`, and deriving it per-radio does not
achieve that. The sources disagree: on the RTL8822CS unit the Wi-Fi MAC and the BT controller
address share no octets at all (Realtek programs no `bd_addr`, so the controller uses its own
efuse), so the two derivations yield different suffixes. The name a radio picked would depend on
which radio was up when asked. In the BT-only bridge role the WLAN driver is never loaded, so
Bluetooth would silently take the *other* name. The name could also change between boots, and the
phone stores it in its bonded record.

The **shell** side therefore resolves the identity once and persists it to `/etc/carplay_ident`:
`radio_hal.sh`'s `box_name()` writes it and passes it to `radio_ap_up.sh` as `RADIO_BOX_NAME`, and
`radio_ap_up.sh` re-reads the same file when invoked directly, so the SSID and the seam's BT name
come from one decision rather than two derivations. A placeholder is never persisted: if every
source fails, the next call retries rather than writing `ccpa-0000` to flash.

**Controller BD address.** Mainline kernels have no `/sys/class/bluetooth/hci0/address`. `ocbmd`'s Bluetooth probe
thread reads the address with `HCIGETDEVINFO` and, once `hci0` is up, writes it to `/tmp/bt_bdaddr`
(`XX:XX:XX:XX:XX:XX`, tmp + rename). `carplayd` (iAP2 parameter 17), `btd` (Bluetooth identify, SCO bind),
`ocbmd`'s `MGMT_INFO` and the radio seam read sysfs first and fall back to that file; only a real address is cached.
Verified on the IW416 unit (revision 11, overlay `20261130T1242Z`): `/tmp/bt_bdaddr` holds the controller's
`38:BA:B0:…` address while the sysfs attribute is absent. A wireless CarPlay session then ran Bluetooth Identify
(`0x1D02` Identified) and the AirPlay iAP2 tunnel with no placeholder warning in `wl.log` or `carplayd_wl.log`;
wireless Android Auto ran on the same overlay.

**One exception, AirPlay-only mode (2026-11-12).** There the host app names the AP: `tools/airplay_mode.sh`
calls `radio_hal.sh wifi_ap_on` with `RADIO_AP_SSID=<the requested SSID>`, and `ap_layer_up` passes that as
`RADIO_BOX_NAME` instead of `box_name()`, for that bring-up only. Nothing is persisted, the Bluetooth name
is not taken from it (the mode runs no Bluetooth), and with the variable unset every CarPlay path is as
before. Because that name is arbitrary text, `radio_ap_up.sh` now rewrites `ssid=` by rebuilding the file
(`grep -v` + `printf`) instead of a `sed` substitution, in which `/`, `&` or `\` in an SSID would be read
as syntax. The passphrase reuses the `apply_host_wifi_creds()` approach (rebuild `/etc/hostapd.conf` from a
pristine copy, here `/etc/hostapd.conf.pre_airplay`, which is put back when the mode is left, and by the
supervisor at start if a power cut skipped that). Protocol side: [../ocbm/00_PROTOCOL.md](../ocbm/00_PROTOCOL.md),
AirPlay-only mode.

> **⚠️ `/etc/carplay_ident` is not yet the single source of truth.** `radio_hal.sh` and
> `radio_ap_up.sh` are its only readers; `btd`, `bt_on.sh` and `ocbmd` each derive a
> name independently, and `btd` overwrites the advertised BT name every session, so
> the name divergence described above persists. Closing it is tracked in §7.
> Full detail, including the platform split (`hciconfig` on the CCPA, raw HCI only on the Raspberry
> Pi under `BT_HCI_BACKEND=native`) and the correction history behind it:
> [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-57-1`.

### 6d. What single-line extraction cannot represent — and why that was dangerous

The claim in §4 that "a part nobody anticipated still resolves" is **true only where the vendor
branch is closed-form**, and only the Realtek branches are. The NXP and Broadcom branches carry
shell variables resolved elsewhere in the dispatcher:

    insmod /tmp/moal.ko "mod_para=$nxpWiFiConfig"
    brcm_patchram_plus --patchram /lib/firmware/bcm/$bcmBTFirmware ... --bd_addr "$bcmBTMac" &

Captured verbatim, these are not executable commands. Writing them into `/tmp/radio_caps` made
`. "$CAPS"` abort under `set -u` with **status 2**, which this seam defines as *already converged*.
Every verb died inside `caps()` before the backend switch, reporting success, on **every NXP and
Broadcom unit including the IW416 baseline**. Measured: sourcing a poisoned descriptor returns 2 on
the box's own shell.

Fixed in two independent places:

* `radio_detect.sh` refuses to emit a mapping it cannot faithfully execute. A trailing `&` is
  stripped; anything still carrying `$`, a backtick or quotes becomes an empty mapping, so the
  seam reports *unsupported*.
* `caps()` can no longer be killed by any descriptor. The usage-error exit moved off 2, which it
  had collided with.

**Scope of the design claim:** RTL8822BS/CS and RTL8733BS resolve on paper;
Broadcom and NXP currently resolve to "unsupported" rather than to a wrong command.
Making those two families work needs the extraction to resolve the dispatcher's own literal
variable assignments within the unit's branch — tracked in §7, not claimed here.

### 6e. The supervisor keeps the stack alive while a host is present (2026-10-30)

Every `wireless_up` caller is an EDGE (host present, Restart-wireless, CT_RADIO on, A2 restore, the AA retry), so
before 2026-10-30 nothing noticed a stack that died *between* edges. Measured on the IW416 baseline with the GM app
present: `kill -9` of `btd` was never restarted (hci0 left `UP PSCAN ISCAN` with no SDP server, RFCOMM listener or
SSP agent), and `hciconfig hci0 down` under a running `btd` left its reconnect loop failing `Host is unreachable`
every 60 s for good. Re-powering alone does not heal the second case: the controller comes back with class 0x000000
and an EIR without the iAP2 UUID, which only `btd`'s own bring-up writes.

`tools/session_supervisor.sh` now checks every tick, only while the stack SHOULD be up (host present, wireless enabled,
no CT_RADIO inhibit, no teardown or deferred bring-up in flight, no Android Auto hold, no wired iPhone owning the box):
`btd` missing, or hci0 not `UP RUNNING` under a running `btd`, for 5 consecutive ticks → the Restart-wireless path
(`wireless_down`, then the 4 s deferred `wireless_up`), next attempt no sooner than 30 s, doubling to 300 s, reset after
120 s healthy. While the bring-up wrapper runs (before it execs `btd`) the stack counts as healthy. Measured on the
flashed overlay (baseline/README.md §7.0f): both faults heal in 23 s with class 0x200408 and the iAP2 UUID back in the
EIR, and the bonded phone re-links by itself.

In the GM bridge role a CarPlay session does not need Bluetooth once it streams (phone → vehicle hotspot → app): the
video ran on through each of those restarts and through a box reboot. The restart is still required: without it
the box cannot be reached by Bluetooth for the *next* session.

### 7. Not yet done / not yet proven

* Broadcom and NXP mappings are **refused, not resolved** (§6d). Making them work requires
  slicing the dispatcher to the unit's own SDIO branch and resolving that branch's literal
  `var=value` assignments. Until then those units report `unsupported` — correct behaviour, but
  not working wireless.
* `RADIO_BT_PRELOAD_CMD` is consumed by `radio_hal.sh` but **never emitted** by
  `radio_detect.sh`, so a mapped-path unit needing `fw_loader_linux` before attach would never
  run it. Moot while IW416 resolves to the `owned` (stock kernel) or `baseline` (mainline) backend,
  latent otherwise.
* `ocbm_install.sh`: the generic manifest cross-reference assertion (§6). The specific Realtek
  failure it would have caught is now closed — the seam is part of the one OCBM set
  (`baseline/common/shared/ocbm-set`), which every installer ships whole — but a future shipped script referencing a path the target lacks
  would still slip through.
* A reversible radio verification gate in the baseline, run while still on NCM.
* Rust parameterisation: `WLAN_IFACE` (`av.rs`) and `AP_IP` (`box_common::net`) from the seam.
  **Done differently, 2026-10-30:** the Rust side enumerates the interface itself
  (`box_common::net::wlan_iface()`: the first `/sys/class/net/*/phy80211`, `wlan0` first among
  several, `wlan0` when there is none). This is the seam's own rule (`radio_hal.sh` `wlan_iface`),
  so no export was needed. `av.rs` passes it as carplayd's `RX_IFACE` (the `WLAN_IFACE` constant is
  gone). `AP_IP` stays one constant (the AP layer owns the address).
  - **Identity chain — fixed 2026-10-30.** `box_identity.rs` `hardware_id()`,
    `iap2-core/src/message.rs` `device_suffix()`, and the `/sys/class/net/wlan0/address` read in
    ocbmd's `bt_name_from` caller all read `wlan0`. That was a live bug on IW416 too, because
    `/sys/class/net/wlan0/address` is absent whenever the driver is unloaded (most of the time
    under on-demand radios). Fixes: ocbmd's `wifi_mac()`; `hardware_id()` through `wlan_iface()`;
    `device_suffix()` with the same rule inline (test `wlan_mac_path_enumerates_the_wifi_interface`).
    On the mainline baseline (IW416 `mlan0`) the box's BT name, SSID suffix and MGMT_INFO name now
    agree (`ccpa-fe01` / `CarLink-fe01` on the bench unit); before, `btd` named it after the SoC
    serial.
  - **Raspberry Pi BT MAC — fixed 2026-09-03.** The hardcoded value is replaced: `bt_driver.rs`
    `accessory_bt_mac()` reads sysfs.
  - **Fallback marker, 2026-11-02 (reorganisation phase 1c):** a box with none of the three
    hardware-id sources readable hashes the fixed marker `box-fallback` (`FALLBACK_HWID` in
    `box_identity.rs`; it was `ccpa-fallback` before). Only the AirPlay `deviceid`, the HomeKit `pi`
    and the Ed25519 accessory seed derive from it (the BT name, SSID and iAP2 accessory name use the
    MAC/serial suffix instead), so such a box got a new identity once and its iPhone re-pairs once.
    Every box with a readable id is unchanged (golden-vector tests in `box_identity.rs`).
  - **Open (added 2026-08-16): §6c's "one box, one name" is not yet achieved.** `/etc/carplay_ident`
    is read only by `radio_hal.sh` and `radio_ap_up.sh`; `btd` (`main.rs` → `bt_bringup::bring_up`),
    `bt_on.sh` and `ocbmd`'s `bt_name_from()` each derive independently. Because the supervisor
    execs `btd` *after* `radio_hal.sh bt_on`, the controller advertises `CarLink-<suffix>` rather
    than the seam's `ccpa-<4hex>`. In the BT-only bridge role the suffixes can differ too, not just
    the prefixes. Closing it requires the Rust side to read the ident file first; that is a
    behaviour change, so it is listed here rather than done.
* The startup decode transient described in §6b.
* **Broadcom is untested** and is the hardest known case: `wlan0` there does not exist
  until it is explicitly created on top of `sta0` (`iw dev sta0 interface add wlan0 type
  managed`). No Broadcom hardware is available to this project. RTL8733BS has an
  untested stock mapping. SD8987 and Broadcom require dispatcher variable resolution
  that generic single-line extraction currently refuses as described in §6d.

---

## Accessory-initiated BT reconnect

<!-- absorbed: ../wireless/01_BT_AND_RADIO.md -->

Goal: the box reconnects a **known/bonded** iPhone to wireless CarPlay with **no user
interaction**, as native head units and the stock Carlinkit firmware do. This section records the
hardware trials, the models eliminated with evidence, and the implemented path (**Model B**). Do
not re-derive the eliminated models.

---

### ✅ RESOLVED 2026-08-01 — Model B works, device-proven end to end

> **⚠️ The "on boot, with zero user interaction" TRIGGER is superseded; the mechanism is not.**
> Radios power on only on app command and off on app command or app loss; once on, auto-connect to
> a bonded device is correct. The re-gating is CLOSED — the guard is on `wireless_up` itself, and
> the `wired_iphone_on_usb` and per-call-site strategies both failed. Full reasoning:
> [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-51-1`–`R-51-3`.

On 2026-08-01 the box booted, paged the bonded phone, connected OUT, and brought up wireless
CarPlay with **zero user interaction**. Implemented in `crates/vendor/wireless/`: `rfcomm::connect_to` +
`sdp_client.rs` (new) + `reconnect.rs` (new) + `ssp_agent::bonded_addrs` + `main.rs` wiring
(`rfcomm.rs`, `ssp_agent.rs` and `sdp_server.rs` are now in `crates/bt-common`). The
byte-pinned Identify and the accept path are untouched; the change is purely additive.

**Key fact: the phone's iAP2 service UUID differs from the accessory's.** Our
`sdp_server.rs` advertises the accessory-side iAP2 UUID `00000000-deca-fade-deca-deafdeca**caff**`.
Searching the *phone's* SDP server for that UUID returns an empty `35 00`; iOS does not expose it.
Browsing the phone's **full** SDP catalog (L2CAP-UUID `19 01 00` search, 1889 bytes) shows iOS
exposes its iAP2 endpoint as service **"Wireless iAP v2"** under UUID
**`02030302-1d19-415f-86f2-22a2106a0a77`** on **RFCOMM channel 1**. (Do not confuse: the
accessory UUID ends `…caff`; iOS's *"Wireless iAP5"* service is `…deca**cafe**`, one byte off; the
real iAP2-v2 service is the unrelated `02030302…` UUID.) `sdp_client.rs` searches for that UUID,
reads channel 1, and `rfcomm::connect_to` opens it.

**iOS's exposed BR/EDR SDP catalog (device capture 2026-08-01), for reference:**

| Service | ServiceClass UUID128 | RFCOMM ch |
|---|---|---|
| **Wireless iAP v2** (this is the one) | `02030302-1d19-415f-86f2-22a2106a0a77` | **1** |
| Wireless iAP5 | `00000000-deca-fade-deca-deafdecacafe` | 1 |
| MAP MAS-iOS | (0x1132) | 2 |
| Phonebook (PBAP) | (0x112f) | 13 |
| Handsfree Gateway | (0x111f) | 8 |
| GATT / AAP Client / AVRCP / A2DP Source | — | — |

**Working flow captured on the box (`/tmp/wl.log`):**
```
[sdp-client] iAP2 RFCOMM channel on the phone = 1
[reconnect] RFCOMM connected OUT to the phone (ch 1) — starting iAP2 handshake
[bt-driver] SYN-ACK -- link up
[bt-driver] RX 0xAA00 -> CertSent ... AuthSuccess ... RX 0xAA05 -> Authenticated
[bt-driver] TX 0x1D01 IdentificationInformation (301 B, wireless transport)
[bt-driver] IdentifyAccept ... RX 0x1D02 -> Identified
[bt-driver] RX 0x5702 RequestAccessoryWiFiConfig -> replying 0x5703 (ssid="<box stock SSID>" ch=36 …)
[bt-driver] RX 0x4E0E DeviceTransportIdentifier: param0=<phone bdaddr>, param1=<phone UDID>
[av] started /usr/sbin/carplayd (detached) → transport=wireless → CarPlay active
```
Two findings that correct the eliminated-models notes below: **an active SDP transaction TO the phone holds
the ACL** (Model A's idle L2CAP got reaped; a live ServiceSearchAttributeRequest does not), and
**the accessory drives everything**: iOS never self-initiates (accessoryd stays silent until the
outbound RFCOMM + iAP2 SYN arrives), which is why Model A and the bare page could not work.

Everything below is the pre-solution investigation, kept for the record.

---

### Ground truth
- The owner confirms native CarPlay AND the original Carlinkit CPC200-CCPA firmware autoconnect wireless
  on boot. Per CLAUDE.md, "Carlinkit does X" means X can be made to work.
- Test rig this session: box BT bdaddr redacted (the box advertised `CarLink-b0df`); phone bdaddr and
  UDID redacted (iPhone18,4, iOS 27.0). Bond persists at
  `/etc/carplay/bt_link_keys` (25-byte record, JFFS2). iPhone connected to the Mac over USB with Apple's
  CarPlay/iAP2/BT/WiFi diagnostic profiles installed → `idevicesyslog -u <udid>` gives iOS's own view
  (the decisive diagnostic method; keep using it).

  (Addresses redacted 2026-08-16, same rationale as commit 42f5052: this repo is public and a BT
  address is broadcast over the air and trackable.)

### What the working implementations do (stock Carlinkit + SpeedPlay, cited in the session research)
On boot, page the bonded phone by stored MAC, then **the accessory becomes the RFCOMM CLIENT and opens
the iAP2 channel TO the phone**, then drives a fresh iAP2 Identify (never a resume — CINEMO R25 §2.15).
Stock: `FastConnect`/`Bluetooth_ConnectStart` + "Page success | Outgoing page completed" +
`SDPToolSearchEnd` (SDP *client* search of the peer) + literal "BT paging and **RFCOMM connection to the
phone**". SpeedPlay `libCarplayJni.so`: `open_iap_rfcomm`, "start connect iap rfcomm", to `g_remote_addr`
(REMOTE_BTMAC). R14G17 SDK is Bonjour-only at this layer (2017 drop, silent on BT transport).

### Eliminated on hardware (do NOT retry these)
1. **Bare HCI page** (`hcitool cc` / raw Create_Connection). Page works — `DEVICE_CONNECTED`, iOS
   recognizes `SupS < WirelessiAP CarPlay >` and even starts to SDP-query the box — but the ACL is
   **channel-less and BlueZ idle-reaps it** (`DEVICE_DISCONNECTED reason=0x02`, local host) in ~seconds,
   before iOS finishes. iOS does **not** spontaneously start CarPlay from a bare inbound page.
2. **Model A: page + hold via an L2CAP connect to the phone's SDP PSM (0x0001).** Implemented
   `rfcomm::l2cap_connect` (raw `AF_BLUETOOTH`/`SOCK_SEQPACKET`/`BTPROTO_L2CAP`, `sockaddr_l2`,
   `SO_SNDTIMEO`); the connect pages + holds the ACL. iOS **accepts** the channel
   (`RecvConnectReq psm=1`), but then **sits completely idle for the full 12 s hold** — it never
   SDP-queries us, never opens RFCOMM to our server, never starts CarPlay — then the link drops when we
   release. **iOS will NOT self-initiate; the accessory must drive the connection. Model A is refuted.**
   (First cut also had a bug: `mark_connected` latched on our OWN outbound `DEVICE_CONNECTED` — same
   bdaddr — collapsing the hold to ~0 s; fixed to hold the full window, same negative result.)

### THE PATH LEFT — Model B (accessory drives RFCOMM to the phone)
The box must, per the stock firmware: (1) page the bonded phone (or let the RFCOMM connect page it
implicitly); (2) **SDP-query the phone** to discover its iAP2/EA RFCOMM service + channel — the box has
no `sdptool` (only `hcitool`/`hciconfig`), so implement a minimal **SDP client** over L2CAP PSM 0x0001
(the crate already hand-rolls an SDP *server* in `sdp_server.rs` — the encoding is symmetric); (3)
**RFCOMM-connect OUT to the phone's iAP2 channel** (add `rfcomm::connect_to(peer, channel)` mirroring
`open_listener`; the `l2cap_connect` scaffolding from this session — `sockaddr`/`connect`/`SO_SNDTIMEO`
pattern — is the reusable base); (4) hand the connected socket to the existing
`bt_driver::run(File, …)`, which already runs the full iAP2 Identify → 0xAA auth → 0x5702/0x5703 WiFi
handoff over any connected RFCOMM socket. Keep the server/accept-path 100% intact (needed for first-time
pairing and phone-initiated connects); Model B is purely additive. Do NOT touch the byte-pinned Identify
(`bt_driver.rs`/`message.rs`).

Open unknowns for the Model-B session (resolve with the iPhone-log rig):
- Does iOS expose an iAP2/EA **RFCOMM service** for the accessory to connect to on reconnect? The
  session's capture search was inconclusive. The SDP-client query in step (2) answers this directly —
  and if iOS exposes no such service, the stock "RFCOMM connection to the phone" may target a different
  service/UUID, or the whole flow may hinge on the SDP *search* itself keeping the ACL alive long enough
  for a different iOS action. Watch `idevicesyslog -p accessoryd -p carkitd` during each attempt.
- Whether an active SDP *transaction* (a real ServiceSearchAttributeRequest, vs. the idle channel that
  got reaped) is what holds the ACL and prompts iOS forward.

Design notes carried over: retry with bounded backoff (10→60 s), spawn only when bonds exist, keep the
accept-path as the fallback, and remember the "our own outbound connect fires `DEVICE_CONNECTED` for the
peer bdaddr" gotcha — the real connect-success signal is the **RFCOMM accept / iAP2 progress**, not the
mgmt `DEVICE_CONNECTED`.

### Status of the code
The Model-A `l2cap_connect` + reconnect scaffolding was **not committed** and was reverted from the
working tree; the box was rolled back to the item-1 (committed) `btd` (a hand-swapped single binary on a
development box: an incomplete install that predates Rule #1, not a supported configuration, must not be
distributed). The plan at the time: re-create the socket scaffolding from this section for the Model-B session.

---

## HCI event-mask pairing regression

<!-- absorbed: ../wireless/01_BT_AND_RADIO.md -->

STATUS: FIXED in source and at HEAD, verified by review against the real kernel sources. Shipped in
`6425a7a` as part of the 2026-07-25 QC remediation batch (see §5 for the rest of that batch).
**Live-hardware confirmation: strong indirect evidence only — see the note below.**

> **⚠️ The "pending live-hardware confirmation" caveat is DOWNGRADED, not retired (2026-08-16).**
> §6b's 2026-08-15 RTL8822CS session very likely included a fresh SSP pairing (inferred from a
> working session, not a logged pairing). It exercised only the **daemon-side** half of the fix
> (`bt_bringup.rs`); the `attach_bluetooth.sh` half remains reviewed but not retested on IW416. Full reasoning: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-41-1`.

### The symptom

From the 2026-07-24 session notes: the box becomes discoverable and stays so (`hciconfig hci0 name`
reads `'CarLink-b0df'` steadily, `btd` running, SDP/SSP bring-up clean in `/tmp/wl.log`).
The iPhone **sees** the device in Settings > Bluetooth and taps it. Every attempt reports **"Pairing
Unsuccessful."**

Evidence gathered at the time:
- `/tmp/wl.log` shows the phone connecting to the SDP PSM and browsing the "Wireless iAPv2" record —
  `ServiceSearchRequest` → `ServiceAttributeRequest`, three full cycles — then closing.
- **No pairing-related mgmt event is ever logged.** `ssp_agent.rs`'s event loop never fires; only its
  startup `SET_POWERED`/`BONDABLE`/`CONNECTABLE`/`SSP`/`IO_CAPABILITY` lines appear.
- `dmesg` shows zero BT ACL/pairing/auth events.

### Two pieces of that evidence were red herrings — correct the record

1. **"SDP browsed 3× then closed" is NORMAL.** The known-good 2026-07-14 hardware log
   (`scratchpad/boxlogs/wl.log`) shows the identical three-cycle browse-then-close before *every*
   successful session. The regression is entirely in what happens after the close: good = RFCOMM
   connect; broken = nothing.
2. **"No `EV_USER_CONFIRM_REQUEST`" proves nothing.** On this kernel a Just-Works bond with
   NoInputNoOutput is auto-accepted **in-kernel** — `hci_user_confirm_request_evt`
   (`hci_event.c:3144`) sends `HCI_OP_USER_CONFIRM_REPLY` itself and never calls
   `mgmt_user_confirm_request`. That event would not arrive even on a fully successful pairing. Only
   `NEW_LINK_KEY` would.

### Root cause

`boards/ccpa-imx6ul/rootfs/script/attach_bluetooth.sh`'s `attach_bt()` ended with:

```sh
hcitool -i hci0 cmd 0x03 0x0003
```

OGF 0x03 / OCF 0x0003 = **HCI_Reset (0x0C03)**, issued on a raw socket behind the kernel's back, as the
*last* controller operation of the function.

HCI_Reset restores the controller's **spec-default event mask** (`0x00001FFFFFFFFFFF` — events
0x01–0x2D only). The SSP events live above that range:

| Event | Code |
|---|---|
| IO_Capability_Request | 0x31 |
| User_Confirmation_Request | 0x33 |
| User_Passkey_Request | 0x34 |
| Simple_Pairing_Complete | 0x36 |

These are enabled **only** by the kernel's init-time `Set_Event_Mask`, and — verified directly against
the v3.14.52 sources — that call is reachable by exactly one path:

- `hci_setup_event_mask` (`hci_core.c:1081`) sets `events[6] |= 0x01/0x04/0x08/0x20` iff
  `lmp_ssp_capable`.
- It is called only from `hci_init2_req` (`hci_core.c:1174`), reachable only via `__hci_init`
  (`:1364-1391`), reachable only from **`hci_dev_do_open`** (`:1852`) — i.e. an HCIDEVUP on a **DOWN**
  device.
- `hci_dev_reset` (`:2108-2151`) — what `hciconfig hci0 reset` invokes — purges queues and issues a
  bare reset. It does **not** re-init and never touches the event mask.
- `hci_dev_do_open` returns `-EALREADY` when `HCI_UP` is already set (`:1890-1891`), and BlueZ's
  `hciconfig up` swallows `EALREADY` and exits 0 — which is why `bt_bringup`'s existing
  `run(&[hci_dev, "up"])?` "succeeded" while re-initializing nothing.

**Net effect:** SDP and ACL keep working (their events are inside the default mask), the box looks
completely healthy, `sspmode` reads back Enabled, name/class/EIR/piscan are all applied — but when the
iPhone initiates fresh SSP pairing, the controller never delivers IO_Capability_Request to the host,
the kernel never replies, and LMP pairing times out phone-side. "Pairing Unsuccessful", with zero
evidence at the mgmt layer and zero in `dmesg`.

### Why it looked like a regression from a specific date

Bonded **reconnects** use Link_Key_Request (0x17), which *is* inside the default mask — so a
previously-bonded phone reconnects fine with a wiped mask. That is exactly what the 2026-07-14 log
shows. The 30-minute soak on 2026-07-17 (docs/wireless/00_WIRELESS_CARPLAY.md) evidently ran with a bring-up ordering in which a kernel
re-init landed last.

The `bt_on.sh` fix (Fix 2 in "HISTORICAL — bring-up race and health check" below) then made the bring-up
sequence deterministic, and the raw reset became reliably the last write. The pairing failure went from
intermittent to every time. This also explains docs/wireless/00_WIRELESS_CARPLAY.md's "accumulated IW416
controller wedge... cleared by a power-cycle": a power cycle forces a genuine cold `hci_dev_do_open`.

Supporting detail: line 21 also undid the two vendor commands immediately preceding it (SCO routing,
BLE power), which indicates a leftover rather than an intentional command.

### The fix

1. **`boards/ccpa-imx6ul/rootfs/script/attach_bluetooth.sh`** — removed the trailing raw HCI_Reset entirely. Added
   `hciconfig hci0 down` + `up` after the `hciconfig hci0 reset` in the MAC-programming branch, since
   that reset has the same defect. (The `up` also makes the kernel re-read BD_ADDR, so
   `/sys/class/bluetooth/hci0/address` reflects a freshly programmed MAC instead of a stale cache.)
2. **`crates/vendor/wireless/src/bt_bringup.rs`** — `bring_up()` does a best-effort `down` before
   `up`, forcing `hci_dev_do_open` regardless of what the boot scripts did to the controller, so the
   daemon does not depend on script history.

#### Side effect — REPAIRED 2026-09-03 (this section used to say "accepted")

The controller is `hciattach`'d over UART, so it carries `HCI_QUIRK_RESET_ON_CLOSE` — the `down` makes
the kernel issue a real HCI_Reset on close, and the `up` re-reads `Read_Buffer_Size`. That discards
`attach_bluetooth.sh`'s HFP setup (`scomtu 240:32` plus the SCO-routing and BLE-power vendor commands).

CarPlay carries all audio, including telephony, over the AirPlay/Wi-Fi session, never over SCO/HFP.
Wireless **Android Auto** does the opposite: gearhead routes calls AND the Assistant through the
connected Bluetooth headset (`kxr.java:118-150`), so the audio arrives on an (e)SCO channel on our
own HFP link. The discarded setup is therefore required.

**The repair** (`bt_bringup::restore_sco_setup`): after the `up`, the daemon runs
`timeout 20 sh /script/radio_hal.sh sco_on`, which re-applies the *unit's own* extracted SCO lines.
(`scomtu 240:32` is `mtu:pkts`, 240 bytes over 32 packets, so it carries the 60 B
transparent-eSCO writes HFP **wideband** needs; `sco_send_frame` only rejects a write longer than the
MTU. `sco_audio` still logs an `EINVAL`/`EMSGSIZE` uplink write once, with the downlink packet size,
because a unit whose scomtu was reset to something smaller would otherwise be a silent mute.)
Three properties:

* **It never composes raw HCI itself.** Which command a unit needs is a per-chipset fact only that
  unit's dispatcher knows; `0x3f 0x1c …` is BCM4358's and `0x3f 0x1d 0x00` is NXP's, and the seam
  exists to prevent sending either to the wrong controller.
* **It is bounded.** `sco_on` takes radio_hal's `bt` lock, and `bt_on` can legitimately hold that
  lock for minutes; `bring_up` is on the session's critical path, so an unbounded call would stall a
  session start behind a bring-up already doing the work. Exit 124 is logged as a timeout.
* **It is never fatal.** No mapping → exit 3, logged, Bluetooth still comes up. A box with no SCO
  loses call audio; a box that refuses to bring Bluetooth up loses everything.

The BLE-power command is NOT restored: nothing in this stack uses BLE, and re-issuing a
vendor-opaque power write with no consumer is an untested controller write with no benefit.

`bring_up` runs **once per active session** (re-entered from the arbiter loop on every
wired→wireless handback), not once per process. The down/up is safe because within
`run_active_session` the mgmt socket, SDP listener and RFCOMM listener are all spawned *after* it
returns, the previous session's threads are joined *before* re-entry, and `noscan` blocks inbound ACLs
during the quiet period.

### Diagnostics added alongside (`ssp_agent.rs`)

The failure was undiagnosable from the box because the mgmt event loop's `_ => {}` silently dropped
every unrecognized event. Now:

- The catch-all logs event code, name, controller index, param length and hex params.
- Explicit arms log `DEVICE_CONNECTED` / `DEVICE_DISCONNECTED` / `CONNECT_FAILED` / `AUTH_FAILED` with
  bdaddr and reason/status. All byte offsets verified against v3.14.52 `mgmt.h`.
- `LOAD_LINK_KEYS` now reads and logs its completion status. This matters twice: the kernel rejects the
  whole load on the first record whose `addr_type != 0x00` (BDADDR_BREDR), **and** a rejected load also
  skips the kernel's own `hci_link_keys_clear`, leaving stale kernel keys that can then fail BR/EDR auth
  with no local explanation.
- Removed a `param_len < 6` pre-filter that discarded every short event *before* the match — part of why
  the loop appeared never to fire.
- Corrected the module doc, which claimed the agent "auto-accepts every pairing confirmation". On this
  kernel it never sees one; it is the settings setup, the NEW_LINK_KEY persistence path, the
  Numeric-Comparison code publisher, and (now) the connection/auth event logger.

### SSP pairing design (current)

`ssp_agent.rs` (`crates/bt-common`) does more than the connection/auth logging above:

- **Bdaddr redaction.** Any bdaddr in a log line carries only its last two octets, never the full
  address.
- **Link-key load.** One line per persisted record on load: `..<tail> addr_type=<n>
  key_type=<name> (0x<hex>)`, named per the BlueZ mgmt "Link Key Type" values (`0x00` combination,
  `0x03` debug, `0x04` unauth_p192, `0x05` auth_p192, `0x06` changed, `0x07` unauth_p256, `0x08`
  auth_p256). `EV_NEW_LINK_KEY` is logged unconditionally, including `store_hint=0` (controller
  declines storage). `EV_AUTH_FAILED` (`[bdaddr 6][addr_type 1][status 1]`, status at param offset
  7) is a named arm, not just the hexdump fallback.
- **Rejection cap.** `ssp_agent` counts `EV_USER_CONFIRM_REQUEST`s per (bdaddr, connection); it
  still replies to every one, but after 3 rejections with no intervening `NEW_LINK_KEY` it logs
  once and publishes `BTP_PAIR_REJECTED` (`ocbm-proto`) via a callback hook `ssp_agent::run` takes
  (`bt-common` has no dependency on `ocbm-proto`/`bt_driver`; the wireless daemon wires the hook to
  `bt_driver::publish_bt_phase`). The counter resets on `DEVICE_DISCONNECTED` or `NEW_LINK_KEY`.
- **Connect hold.** Both RFCOMM backends' `connect_to` (`bt-common::rfcomm.rs`, which the CCPA
  supervisor runs, and `rfcomm_uspace.rs`) go through `rfcomm_uspace::pairing_aware_connect`:
  connect non-blocking and poll. While `/tmp/pairing_code` is fresh for this attempt (mtime ≥ the
  attempt's start; `ssp_agent` writes it on `USER_CONFIRM_REQUEST`) the deadline stretches to
  `rfcomm_uspace::PAIRING_HOLD_SECS` (60 s) so the phone-side tap can land, latched for the rest of
  the attempt. When the rejection streak fires, `ssp_agent` also clears the code and writes
  `/tmp/pair_rejected`; `connect_to` sees it and returns `PermissionDenied` immediately.
  `reconnect.rs` maps that to `Attempt::PairRejected`: stop paging the remaining bonds, sleep
  `BACKOFF_MAX_SECS` (60 s), then clear the flag so the next attempt is judged on its own.
  `NEW_LINK_KEY` also clears the flag; `DEVICE_DISCONNECTED` clears the code.
- **Bonding intent.** Both backends request `BT_SECURITY_MEDIUM` (general bonding) on the outgoing
  socket (`rfcomm_uspace::request_bonding`) so a box-initiated connect's own side asks for a
  persistent key (`store_hint=1`); without it the kernel reported `store_hint=0` and a freshly
  authenticated key was never written, so the next boot would have prompted again. `ssp_agent`
  still honours whatever hint the kernel returns, as BlueZ does.
- **`SET_DISCOVERABLE`.** `bt_bringup`'s `hciconfig piscan` can be undone by mgmt's
  `SET_CONNECTABLE` rewriting Scan_Enable from its own flags. `ssp_agent` sends
  `SET_DISCOVERABLE=general` (no timeout) after `SET_CONNECTABLE` so a phone-initiated re-pair from
  Settings ▸ Bluetooth can still find the box.
- **`confirm_hint`.** `ssp_agent` honours the mgmt `confirm_hint` byte: `1` means the kernel
  resolved the pairing to Just-Works (auto-accept, no code), `0` means a human comparison is
  required — regardless of our own IO capability, as the SSP rules require. Just-Works is always
  auto-accepted, unaffected by anything below.
- **Numeric comparison: default is to confirm our side immediately.** In numeric mode
  (`confirm_hint == 0`) `ssp_agent` publishes the code to `/tmp/pairing_code` and replies
  `OP_USER_CONFIRM_REPLY` at once — this is the default and needs no app attached. Behind
  `BT_SSP_INTERACTIVE=1` (host YAML `pairing: numeric_comparison_interactive`, app Settings
  "Answer the pairing code in this app") the agent instead waits for a real answer from the head
  unit: it records a pending confirm `{bdaddr, addr_type, deadline = now + 55 s}`
  (`PAIR_CONFIRM_WAIT_SECS`, inside `PAIRING_HOLD_SECS` so the connect hold is still open when the
  answer lands) and replies to nothing until the macOS app sends `CT_PAIR_CONFIRM` (`0x1C`,
  `[accept u8]`, docs/ocbm/00_PROTOCOL.md) → ocbmd → btd's control port
  (`127.0.0.1:9115`, `{"cmd":"pair_answer","accept":true|false}`, `control.rs`). Pair →
  `OP_USER_CONFIRM_REPLY`; Cancel or no answer in 55 s → `OP_USER_CONFIRM_NEG_REPLY`, raising
  `/tmp/pair_rejected` and clearing the code so the connect hold aborts and the reconnect driver
  backs off instead of retrying into the same prompt. `DEVICE_DISCONNECTED` or `NEW_LINK_KEY` for
  that bdaddr drops the pending confirm; a repeat request from the same phone keeps the original
  deadline; a second phone's request supersedes the first (answered NO); an answer with nothing
  pending is dropped, never banked. The rejection cap above still fires at 3 confirms with no bond,
  but in this mode replies NO — the code is already off the screen. This lever is bench-only
  (`tools/session_supervisor.sh` must never set it outside of `pairing_interactive()`'s YAML read).

**Measured against iOS 27 (device captures, 2026-09-03/04):**

| Who initiates the connect | Who confirms | iOS result |
|---|---|---|
| Box (reconnect/re-pair) | Box confirms immediately (default) | iOS shows its code sheet, user confirms on the phone, key = `auth_p192` |
| Box (reconnect/re-pair) | Box waits for the head unit's own yes/no (`BT_SSP_INTERACTIVE=1`) | iOS returns `pairingComplete result:162` ~0.3 ms after its own confirm request — no sheet ever shown, even with Settings ▸ Bluetooth open |
| Phone, from Settings ▸ Bluetooth | — (Just-Works, iOS offers NoInputNoOutput) | Pairs immediately, key = `unauth_p192`, no code anywhere |

iOS will not hold a box-initiated numeric-comparison request open for a human on the accessory side
to answer, so the spec-literal both-humans flow is unreachable with iOS as the peer and lives only
behind the bench lever above. The one path where the human answers on the phone with the box
merely displaying a code is box-initiated + immediate self-confirm (row 1); the only path where the
user pairs from the phone's own Settings is Just-Works (row 3).

### If this does NOT fix it — the discriminating evidence

The added logging discriminates the causes:

- **Only `DEVICE_CONNECTED`/`DEVICE_DISCONNECTED`, nothing else** → still an event-mask problem.
- **`AUTH_FAILED` (0x0011)** → stale/mismatched link key. Check `/etc/carplay/bt_link_keys` and the
  iPhone's **Settings ▸ General ▸ CarPlay** list (CarPlay pairings persist there independently of the
  Bluetooth entry). Moving the key store aside and restarting `btd` clears both sides.
- **Nothing at all, not even 0x000B on tap** → event delivery itself is broken; the mask hypothesis
  gains further weight.

A zero-redeploy on-box probe also exists: `hciconfig hci0 down && hciconfig hci0 up`, then restart
`btd` and retry pairing.

**Do not build an HFP SDP record on the current evidence.** The standing hypothesis that the Class of
Device (`0x200408`, Audio/Video Hands-free) needs a matching HFP/A2DP SDP record — the box serves only
the iAP2 SPP record — cannot be the cause of a *regression*: that exact combination paired and ran a
30-minute session on 2026-07-14/17. It would require the phone's behavior to have changed.

### §5 — the rest of the 2026-07-25 batch

This document covers the blocker. The same batch also fixed, from a 12-agent code audit:

- **`server.rs`** — the pre-pair-verify plaintext accumulator was unbounded; any peer with network
  adjacency to `[::]:5000` could stream header-less bytes until allocation failed and `panic = "abort"`
  killed `carplayd`. Now capped like the encrypted path.
- **`carplayd/main.rs`** — its `LocalMfiSigner` was the only MFi chip user taking no
  `/tmp/carplay_mfi.lock`, while `iap2d`, `btd` and `mfi-i2c-local` all do. Both stateful
  sequences now hold a bounded (10 s) flock.
- **`ocbmd`** — frame splicing: a queue resting mid-frame under USB backpressure (the normal state for
  4K video) let the next `drain()` write a complete CTRL/audio frame into the middle of it. Fixed with a
  `Drain{Done,Partial,Blocked}` result and wire-ownership tracking.
- **`iap_tunnel.rs`/`events.rs`** — the tunnel established a full link session and then abandoned it:
  subscribes went out bare and inbound frames were never ACKed again. Now link-framed (built
  just-in-time so seq/ack are current at transmission) and serviced past Identify.
- Plus: per-stream RTCP flag, stereo RTP timestamp, `CT_SRC` clamp, `Kind::Acc` EOF handling,
  `conns.clear()` on teardown, the removal of two undeclared wired subscribes, and the wired params-6/7
  byte-pin test that had never existed.

---

## HISTORICAL — bring-up race and health check

<!-- absorbed: ../wireless/01_BT_AND_RADIO.md -->

STATUS: SHIPPED 2026-07-24. Written 2026-07-25: the code comments in
`boards/ccpa-imx6ul/rootfs/script/attach_bluetooth.sh` and `bt_on.sh` referenced "docs/wireless/01_BT_AND_RADIO.md" from the day they were
written, but the document had not been created (flagged in a 2026-07-24 session note).

Both fixes are in the box's **shell bring-up scripts**, not in any Rust daemon. Both are pre-existing
vendor-script defects found while investigating an unrelated problem.

### Fix 1 — `attach_bluetooth.sh`: the retry loop had no real health check

`attach_bt()` loads `hci_uart`, pushes the NXP IW416 firmware over `/dev/ttymxc2` via
`fw_loader_linux`, attaches HCI with `hciattach`, and brings the interface up. The retry loop then
decided whether that worked by checking `hciconfig hci0`'s **exit code**.

That only proves the net-device *object* exists. `fw_loader_linux` can report `Download Error` on the
firmware push while `hciattach` and `hciconfig hci0 up` still succeed at the interface level, leaving
a chip that answers no HCI command. Every subsequent read/write then times out at the
kernel HCI layer (~2-3 s each), and the box runs for the rest of boot with a dead radio that looks
alive. Confirmed live via `dmesg`: repeated `hci0 command 0x0c56 / 0x0c24 / 0x0c13 / 0x0c14 tx
timeout`.

**Fix:** added `bt_responsive()`, which reads the local name back —
`timeout 5 hciconfig hci0 name | grep -q "Name:"` — using the exact readback pattern already proven in
`bt_on.sh`, bounded by `timeout` as a backstop to the kernel's own per-command HCI timeout. The retry loop now uses that as its health check instead of the exit code.

### Fix 2 — `bt_on.sh`: two uncoordinated bring-ups fighting each other

`bt_on.sh` backgrounded `attach_bluetooth.sh` with `&` and then waited only for
`/sys/class/bluetooth/hci0` to *exist* (~100 ms) before returning. So `wireless_up()` immediately
exec'd `btd`, which runs its **own independent** Bluetooth bring-up — `killall
bluetoothDaemon hcid sdpd` plus its own `hciconfig` calls (`bt_bringup::bring_up`) — concurrently with
`attach_bluetooth.sh`'s still-in-flight retry loop.

The two bring-ups did not converge. **Observed live: killed after 7+ minutes without converging.**

**Fix:** `bt_on.sh` now waits (up to 500 s) for `/tmp/.hciattach_done` before returning. The flag
was already touched by `attach_bluetooth.sh` as its final statement, and nothing had read it.
`btd` therefore cannot start until BT has converged.

### Result

After both fixes, BT bring-up was clean and fast on every subsequent test: the chip is responsive
within seconds and the two bring-ups no longer collide.

### Important consequence (see docs/wireless/01_BT_AND_RADIO.md)

Fix 2 made the bring-up **deterministic**, including the *order* of the controller's last
configuration write. That last write was a raw `HCI_Reset` at the end of `attach_bt()`, which wiped
the kernel's SSP event mask. Before this fix, the racy interleaving sometimes left a kernel re-init
as the last write, so fresh pairing sometimes worked; afterwards the raw reset always won, and fresh
SSP pairing failed every time.

**This fix did not cause the pairing regression; it made an intermittent latent bug
reproducible.** The defect is documented and fixed in "HCI event-mask pairing regression" above
(`../wireless/01_BT_AND_RADIO.md`).

### Deployed

- `/script/attach_bluetooth.sh` — md5 `642b9a27786232fc8de6afc7e410a837`
- `/script/bt_on.sh` — md5 `2184dbfb23b3a64a52fc77da2bdd9013`

Both are plain shell copied to `/script/` (IW416 baseline bring-up scripts, not lines of the OCBM
set); no rebuild or UPX step.

> **⚠️ BOTH MD5s ABOVE ARE SUPERSEDED.** They record what this fix deployed on 2026-07-24.
> `bt_on.sh` has changed since (2026-08-31 and 2026-09-11; the repo file no longer matches `2184dbfb…`).
> The event-mask fix ("HCI event-mask pairing
> regression" above) changed `attach_bluetooth.sh` the next day, so a box still matching `642b9a27…` runs the
> script from before that fix. Such a box is not necessarily unable to pair; update it to the
> current file rather than reason about which.
> [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-40-1`.
