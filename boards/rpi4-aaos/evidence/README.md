# Captured device state — 2026-08-16, immediately before shutdown

These files existed only on the running Pi. `/tmp` is tmpfs, so the box log and the generated
`VehicleConfig` do not survive a power cycle and cannot be regenerated.

The accessory stack on this Pi was a hand-copied subset of OCBM parts in `/data/local/tmp`
(incomplete install — predates Rule #1; not a supported configuration). These files record that
unit's state; they are not an install recipe. OCBM on any board, the Pi included, is the complete
`baseline/common/shared/ocbm-set`; a unit with only some parts is INCOMPLETE and must not be
distributed.

| File | What it is | Why it matters |
|---|---|---|
| `device_state_2026-08-16.txt` | Kernel version and config, SELinux labels, video4linux nodes, registered HEVC decoders, codec2 properties, audio cards, car-audio mode, occupant zones, process and socket state | The baseline for any future image comparison. `CONFIG_BT_RFCOMM is not set` and `Run in legacy mode? true` are both here. |
| `carplay_cfg.generated.yaml` | The `VehicleConfig` the projection app generated from the live display | The exact document the box parsed. Base64 icon payloads elided (~40 KB). |
| `stack_launch_env.txt` | The accessory stack's launch environment, read from `/proc/<pid>/environ` | The authoritative copy of that (incomplete) stack's environment at capture time. `start_stack.sh`, which now refuses (Rule #1), uses today's lever names (`BT_*`/`BOX_*`; the captured `CARPLAY_*` names are still accepted as aliases) and binaries (`btd`, `carplayd`). |
| `airplayd_key_lines.log` | The load-bearing lines from the box log | Contains `ASC f8f03000` (the fixed ELD config) and the SETUP dicts iOS sent. |
| `app_session_log.txt` | The app's own log tail | Session establishment through to steady state. |
| `hostapd_5g.conf` | The 5 GHz AP configuration in use | Framework SoftAP is blocked by the Wi-Fi HAL; the AP runs from this file. |

## Two things worth reading directly

**ELD fix on the wire.** `airplayd_key_lines.log` shows `ASC f8f03000`, the 4-byte plain-ELD
configuration iOS negotiates. Before the fix it was the 7-byte `f8f0312c00bc00` (LD-SBR); iOS discarded it
silently, so Siri received no audio while every counter read healthy. Access units grew from 87-97 B to
179 B (Apple's budget for this stream: 180 B).

**Car audio is in legacy mode.** `device_state_2026-08-16.txt` records
`CarAudioService: Run in legacy mode? true` and `Configured using audio control? false`, so
`car_audio_configuration.xml` is not parsed and there are no volume groups. This is the most likely
cause of the observed volume behaviour; the fix is at image level.
