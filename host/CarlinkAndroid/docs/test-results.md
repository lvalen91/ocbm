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

## Open items (observed, cause not established)

| Item | Environment |
|---|---|
| Android Auto: audio focus / `MEDIA_PAUSE` at audio start unexplained | Not attributed |
| USB read saturation: 955 of 4666 reads (20.5%) in one session; 0 of 11515 reads in an earlier session of the same log (`saturatedReads`) | B |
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

Code changes in the working tree at the time of testing, built and unit-tested but not verified on a device in this session: Android Auto link-staleness watchdog, off-main-thread manager release (`releaseOffMain`), artist/album metadata mapping, metadata coalescing, manifest `enableOnBackInvokedCallback`, wired "phone detected" status text, diagnostics logging.
