# Test results

Session date: 2026-12-06. Evidence: runtime logcat captures from both environments (`NETPROBE` and `CARLINK` tags). Items not listed here are unverified.

## Environments

| Id | Platform | Display | Decoders | Adapter attach |
|---|---|---|---|---|
| A | Android Studio AAOS 15 emulator (API 35) | 2400x788 | goldfish H.264 and HEVC | USB passthrough |
| B | GM AAOS 14 VM (VCUUM-470.3, CT5 Luxury profile) | 3950x1320 | `c2.qti.avc.decoder` only; no HEVC decoder exposed | USB passthrough |
| Phones | iPhone (CarPlay); Pixel 10 (Android Auto) | | | |

## Adapter link

| Check | Result |
|---|---|
| USB descriptor | Interface 0 class 0xff, bulk IN 0x81, bulk OUT 0x01, max packet 512 |
| Handshake | No AOA handshake; OCBM raw byte pipe |
| `CT_HELLO_ACK` | `v1 caps=0x1ff mode=PROJECTION` (CONSOLE, ECHO, MFI, IP, FILE, ETH bits set) |

## CarPlay

| Check | A | B |
|---|---|---|
| Wireless: BT pairing, then `PROJ_MODE WIRELESS_CP` | Pass | Pass |
| Video codec | HEVC | H.264, 3840x1320 |
| Audio | AAC-LC 48 kHz 2 channels | AAC-LC 48 kHz 2 channels |
| Touch | Not logged | Not logged |
| Wired (iPhone cabled to the adapter) | Box event `PHONE_PRESENT` only; no session started | Not tested |

Cause of the wired failure: unverified (box side); see [`../../../docs/ops/04_OPEN_ITEMS.md`](../../../docs/ops/04_OPEN_ITEMS.md).

## Android Auto (wireless, Pixel 10)

| Check | A | B |
|---|---|---|
| Version exchange | VERSION_REQUEST 6.1, VERSION_RESPONSE 6.2 | same |
| TLS | TLSv1.2 `TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256` | same |
| Service discovery | 2560x1440 H.265 | 1920x1080 H.264 |
| Channels observed | Video, input, sensor | Video, input, sensor, microphone, media audio, guidance audio, system audio |
| Touch events delivered | Yes | Yes |

Wired Android Auto: not tested.

## Session rebuild on display mode change

Changing the display mode between `SYSTEM_UI_VISIBLE` and `FULLSCREEN_IMMERSIVE` rebuilds the session. Recovery took about 30 s in both environments; about 22 s of that is the phone re-linking.

## Verification of working-tree changes (environment B)

Build with the link watchdog and `releaseOffMain` installed 2026-12-06; logcat of the same day. Main thread tid 5011 (= pid).

| Test | Phone | Result | Evidence |
|---|---|---|---|
| Manager release on display-mode rebuild (`FULLSCREEN_IMMERSIVE` -> `SYSTEM_UI_VISIBLE`) | iPhone, wireless CarPlay | Pass: release off the main thread | Before the change: CT_STOP, USB close and manager release on the main thread, 236-245 ms. After: video stop, CT_STOP and USB close on tid 5759; `[REINIT] Old CarlinkManager released (175 ms, off the main thread)` |
| Rebuild ordering | same | Pass | `[REINIT] Begin` 02:28:19.026; surface destroyed on main 19.033; USB closed 19.200; manager released 19.203; rebuild 19.405; interface claim and `CT_HELLO_ACK` 19.485-19.489 |
| Recovery time | same | About 30 s to `FIRST FRAME RENDERED`; app-side rebuild 0.45 s, about 22 s phone re-link | logcat |
| USB read saturation, same session | same | 225 of 2940 reads (7.7%) | `read loop ended — 2940 reads, 17871949 B, 225 saturated` |
| Link watchdog, live session with low traffic | Pixel 10, wireless AA | Pass: no stale event | `ping=N` rises 10 per 10 s (phone ping 1 Hz) for the whole session; media audio stopped about 4.2 min with video 0.4-1 frame/s; no `AA link stale` line |
| Link watchdog, phone disconnect | same | Pass: last frame hidden 3 s after the last box data | Last box data about 02:38:45.97 (inferred); `AA link stale: no box data for 3000 ms — hiding the last frame` 02:38:48.973; `Active screen: Dashboard` 02:38:49.052 (+79 ms); media artist `Phone not responding...` 02:38:49.088 |
| Hard session end after disconnect | same | Unchanged: 15 s stall | `read stall — no box data for 15s, giving up` 02:39:00.805. Before the change the last frame stayed on screen until this line |
| `PHONE_ABSENT` log label | - | Present | `SESSION_EVENT PHONE_ABSENT (box: no wired phone, no wireless session)` |

Not verified: visual confirmation of the hidden frame on the display (log only); an 84 ms Active-screen change to Projection at AA session end (seen in the log, cause not established); phone re-link after disconnect and the `AA link data resumed` transition (not exercised).

## Open items (observed, cause not established)

| Item | Environment |
|---|---|
| Android Auto: audio focus / `MEDIA_PAUSE` at audio start unexplained | Not attributed |
| USB read saturation: 955 of 4666 reads (20.5%) in one session; 0 of 11515 reads in an earlier session of the same log; 225 of 2940 (7.7%) in a later session (`saturatedReads`) | B |
| Audio underruns at the first CarPlay audio start | A |
| Android Auto session ended by phone BYEBYE after 74 s | A |
| Wired CarPlay: no session after `PHONE_PRESENT` | A |
| Concurrent `CH_MGMT` calls can consume each other's ACK (no lock) | Code review |
| Dashboard "Disconnect Phone" disabled: no OCBM verb | Code |
| Seam decrypt cost at 60 fps on target hardware: not measured (unverified) | - |

## Build status of the working tree

| Check | Result |
|---|---|
| Unit tests | 343 pass |
| ktlint | Pass |
| detekt | 17 findings, reported as pre-existing |

Code changes in the working tree, built and unit-tested but not verified on a device: artist/album metadata mapping, metadata coalescing, manifest `enableOnBackInvokedCallback`, wired "phone detected" status text, diagnostics logging. Verified on environment B: Android Auto link-staleness watchdog and off-main-thread manager release (`releaseOffMain`), see the verification section above.
