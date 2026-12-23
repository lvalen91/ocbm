# CarPlay A/V + input pipeline

> **STATUS:** CURRENT · single owner for audio, video, cornerMasks and touch/HID. Consolidated
> 2026-08-31 from docs 12, 15, 16, 23, 24, 27, 52, 62 (pre-consolidation numbering; originals in git
> history and the 2026-08-31 backup). Correct this file in place; do not add a sibling.

**Contents:** audio capability → audio pipeline → video (resolution, cluster, multi-stream, loss
recovery) → cornerMasks → touch/HID uplink.

## Audio — advertised capability (formats, YAML, presets)

<!-- absorbed: ../carplay/06_AV_PIPELINE.md -->

The CarPlay audio capabilities the box advertises to iOS are **authored in the VehicleConfig YAML**
(the document the macOS app pushes at OCBM SUBSCRIBE). One YAML selects the codecs / rates / stream
types the box offers; iOS negotiates against that set. A working session tests the config and shows
that OCBM + App support it end-to-end, so the box doubles as a configurable head-unit (HU) test rig.

The `CARPLAY_WIRELESS_AUDIO` env (set by the wireless launcher) is the **transport indicator**: it
selects which per-transport arm of a pushed `audio:` section applies, and selects the default only when
the YAML says nothing. The env selector is interim and box-side; it retires once the app always pushes
`audio:` (docs/carplay/04_CAPABILITIES_AND_CONFIG.md).

### The `audio:` YAML section

Defined in `VehicleConfig` (`crates/vendor/receiver/src/vehicle_config.rs`). Absent = the
transport-gated default: PCM over wired, the 8-entry AAC set over wireless. This default is an interim
box-side floor (docs/carplay/04_CAPABILITIES_AND_CONFIG.md); it retires once the app always pushes the set.

```yaml
audio:
  preset: wireless_8            # optional named baseline: wired_pcm | wireless_8 (alias wireless_full)
  formats:                      # optional explicit list — when present, REPLACES preset/default entirely
    - {type: 102, audioType: media, out: aac_lc_48k_stereo}
    - {type: 100, audioType: speechRecognition, in: aac_eld_16k_mono, out: aac_eld_16k_mono}
    - {type: 100, audioType: compatibility, in: pcm_16k_mono, out: "pcm_48k_stereo|pcm_16k_mono"}
  wired:                        # per-transport arms (2026-08-10, docs/carplay/04_CAPABILITIES_AND_CONFIG.md B5): one pushed YAML serves
    preset: wired_pcm           # whichever transport connects next; the box presents the matching arm.
  wireless:                     # The app's "Auto — match transport" mode pushes exactly this pair,
    preset: wireless_8          # byte-equivalent to the old box default, so auto sessions are unchanged.
```

Resolution order (`AudioConfig::resolve`):

1. The per-transport arm (`wired:`/`wireless:`) matching the session transport
   (`CARPLAY_WIRELESS_AUDIO` acts only as transport indicator).
2. The flat keys: an explicit non-empty `formats` list, else a named `preset`.
3. The transport-gated default (interim safety floor, docs/carplay/04_CAPABILITIES_AND_CONFIG.md; the
   design state is app-always-pushes, with the box default retired).

An all-invalid `formats` list or unknown `preset` falls to the next level (inside an arm: the flat keys,
then the default; in the flat form: the default). The box never advertises an empty `audioFormats`,
which would fail iOS activation. An unknown codec name skips only that entry (logged), so a typo cannot
invalidate the whole advertised set.

#### Entry fields

| Field | Meaning |
|-------|---------|
| `type` | Stream type: **100** MainAudio (bidirectional — carries the mic uplink), **101** AltAudio, **102** MainHighAudio (high-latency media, AAC-LC; R14G17 `AirPlayCommon.h`/`AudioUtils.h` documents `kAirPlayStreamType_MainHighAudio`/`kAudioStreamType_MainHighAudio` as "RTP payload type for **high-latency** audio output"). |
| `audioType` | The route iOS selects against: `media`, `default`, `telephony`, `speechRecognition`, `alert`, `compatibility`. Omitted = the wired PCM **catch-all** (no `audioType` key — this is what lets iOS map `audioType:"media"` onto a type-100 PCM entry over USB). |
| `in` | Input (mic capture) codec name, or omitted/`none` = output-only stream. |
| `out` | Output (playback) codec name. Multiple names may be OR'd with `\|`. |

### The complete `kAirPlayAudioFormat_*` enum (authority: R14G17 `AirPlayCommon.h`)

*Added 2026-08-02.* The token table under "Codec vocabulary" is the subset this project implements,
not the full matrix (`receiver::info`'s comment still calls it the full matrix). Apple's enum is
larger; the bits the project omits are not gaps in the protocol.

Source: `AppleCarPlay/Sources/AirPlayCommon.h` lines 335–368 in the licensed R14G17 drop —
**34 defines, top bit 32.** Path: the copy docs/carplay/02_SESSION_LIFECYCLE.md §1 designates,
`$OCBM_CARPLAY_SDK/reference/apple_carplay_sdk_R14G17/AppleCarPlay/Sources/AirPlayCommon.h`. A second
copy of `reference/…` exists on the maintainer's machine, outside the repo, byte-identical over this
range; it is not the designated drop. The line range and every table row were re-verified
define-for-define against the designated copy.

| Bits | Formats | In this project? |
|---|---|---|
| 0, 1 | `Reserved1`, `Reserved2` | n/a — Apple placeholders, never assigned |
| 2–17 | **PCM, 16 variants**: 8 / 16 / 24 / 32 / 44.1 / 48 kHz × mono/stereo at 16-bit (2–11, 14, 15), **plus 24-bit at 44.1 and 48 kHz** × mono/stereo (12, 13, 16, 17) | only **2 of 16** (bits 4, 15) |
| 18–21 | `Reserved3` … `Reserved6` | n/a |
| 22, 23 | AAC-LC 44.1 / 48 kHz stereo | ✅ both |
| 24, 25 | AAC-ELD 44.1 / 48 kHz stereo | ✅ both |
| 26, 27 | AAC-ELD 16 / 24 kHz mono | ✅ both |
| 28, 29, 30 | Opus 16 / 24 / 48 kHz mono | ❌ not supported ("Codec vocabulary") |
| 31, 32 | AAC-ELD 44.1 / 48 kHz mono | ✅ both |
| 33+ | **do not exist in R14G17** | — see bit 43 below |

**27 real formats** (34 defines − `Invalid` − 6 `Reserved`). This project implements **10 of them**, plus
one that postdates R14G17. The 17 unimplemented formats are 14 PCM variants and the 3 Opus formats; every
AAC format in Apple's enum is in the token table.

#### Two findings from diffing against the current SDK

The CarPlay Simulator bundle ships Apple's **current** format-name table
(`$OCBM_CARPLAY_SIMULATOR/Contents/Frameworks/CarPlaySDK.framework/Versions/A/CarPlaySDK`,
extractable with `strings`). Diffed against R14G17:

*(Path rooted 2026-08-16. The bundle is the copy `$OCBM_CARPLAY_SIMULATOR` names (the original
Additional-Tools-for-Xcode image is no longer mounted; the "Carplay WWDC" download folder copy is gone
as of 2026-10-19), indexed in [`../ops/03_REFERENCE_INDEX.md`](../ops/03_REFERENCE_INDEX.md) §C.
Xcode's `CarPlaySimulator.devicekitplugin` ships a separate copy of `CarPlaySDK.framework`
(docs/carplay/02_SESSION_LIFECYCLE.md order of authority §1); do not treat the two as interchangeable
when quoting a `strings` extraction.)*

- **`AAC-ELD/32000/1` was added.** This is the source of **bit 43** (`aac_eld_32k_mono`) in the table
  below; it is **absent from R14G17**. Bits 33–42 are a deliberate hole.
- **Every 24-bit PCM entry is absent.** R14G17 defines `PCM/44100/24/{1,2}` and `PCM/48000/24/{1,2}`
  (bits 12, 13, 16, 17) and names them in `AirPlayAudioFormatToString`; the Simulator binary contains no
  `PCM/*/24/*` string. 24-bit/48 kHz stereo is the highest-fidelity format the protocol defined. A
  `strings` diff is strong evidence but not a symbol table: confirm before relying on it by advertising
  bit 17 and checking whether iOS negotiates it.

#### The ceiling, stated plainly

The bitmask is flat — codec × rate × channels — with **no channel count above 2 and no entry for ALAC,
AC-3/E-AC-3, or any object-based format**. Atmos and multichannel audio cannot be expressed on this
wire in any SDK revision on disk (R11B 27 defines → intermediate 32 → R14G17 34 → current 35). **The
best media path CarPlay offers is AAC-LC 48 kHz stereo.** Revisions add mono voice codecs, not higher
fidelity.

**Apple's sessions agree** (`reference/wwdc_transcripts/`, indexed at
[`../ops/03_REFERENCE_INDEX.md`](../ops/03_REFERENCE_INDEX.md) §E; the old "Carplay WWDC" download
folder is gone as of 2026-10-19). Apple's only public statement on CarPlay audio formats is three
sentences, `wwdc2016-722.txt:80-82`:

> "LPCM is used for wired CarPlay. Wireless CarPlay requires compressed audio. AAC-LC is used for media,
> and you have a choice between OPUS and AAC-ELD for other audio."

(Opus: not supported here, "Codec vocabulary".)

That matches the enum exactly. The preceding paragraph (`wwdc2016-722.txt:71-73`) states numeric
*video* requirements (24-bit colour, 60 Hz, a specific H.264 profile, "this is a hard requirement");
the sessions state no equivalent audio-fidelity requirement. **Across all five CarPlay sessions (2016 ×2, 2017,
2019, 2023) there are zero mentions of Atmos, spatial, surround, multichannel, lossless, hi-res, bit
depth, or sample rate.**

> Do not read the `{codec: PCM|AAC-LC|AAC-ELD|Opus|DDP|QAAC|Atmos, …}` list in
> [`../ocbm/00_PROTOCOL.md`](../ocbm/00_PROTOCOL.md) §"Self-describing streams" as a CarPlay capability claim.
> It is an *OCBM extensibility* illustration — what our own stream descriptor could carry if a future
> format existed. CarPlay does not negotiate DDP, QAAC, or Atmos.

### `mainBuffered` — where Apple's audio effort actually went

Apple's one substantive CarPlay audio improvement is a buffered delivery path, not a codec
(`wwdc2023-10150.txt:136-142`):

> "Audio apps are now adopting AirPlay enhanced audio buffering… The audio is provided as an additional
> stream to the vehicle system, called **main buffered audio**. **The CarPlay communication plugin
> contains an up to 2 minute audio buffer**, where audio from iPhone is streamed in **faster than
> real-time speeds**. This makes for improved responsiveness, and audio content can **continue playback
> through an intermittent disconnection**." … "Enhanced buffering is **the preferred platform for
> streaming audio like music** to your car's speakers."

**The buffer is in the head unit, not the phone.** "The CarPlay communication plugin" is the
*accessory-side* component (`wwdc2016-723.txt:9` defines it as such). The phone pushes audio downstream
ahead of playout; the vehicle accumulates up to two minutes and drains it against its own clock.

Every related symbol in the Simulator is receiver-side
(`$OCBM_CARPLAY_SIMULATOR/Contents/Frameworks/CarPlaySDK.framework/Versions/A/CarPlaySDK`, via
`strings`; see the path note under "Two findings from diffing against the current SDK"; do not
substitute Xcode's separate `CarPlaySimulator.devicekitplugin` copy):

| Symbol | What it proves |
|---|---|
| `_BufferedAudioEnquePacketInBuffer(AirPlayReceiverSessionRef, AirTunesBufferNode *, size_t)` | the **receiver** holds a node-list buffer |
| `_receiveBufferedRTP(AirPlayReceiverSessionRef, NetSocketRef)`, `_bufReadPacketLength`, `_bufProcessPacket`, `_BufferedAudioThread` | dedicated receiver read thread + state machine (`unknown buffered machine state = %d`) |
| `_BufferedAudioSkewUsingRamstadASRC(...)` | asynchronous sample-rate conversion — only needed if *we* drain against our own clock |
| `_BufferedAudioTrackNetworkPacketLosses(...)` | receiver-side loss accounting |
| `HTTPStatus _requestProcessFlushBuffered(AirPlayReceiverConnectionRef, HTTPMessageRef)` + RTSP verb **`FLUSHBUFFERED`** + `AirPlayAudioStreamFlushBufferedAudio(..., const AirPlayFlushPoint *, ...)` | **decisive** — the phone must be able to tell the car to discard what it already sent (skip/seek/pause). Only meaningful if the car holds the buffer |
| `Failed to read from buffered audio socket: %d, bytesRead this time: %d; expected %d`, `_bufReadPacketLength` | length-prefixed **stream** reads, not datagrams — consistent with `docs/carplay/03_SDK_GROUND_TRUTH.md` §7 calling MainBuffered "media/music, **TCP**" |
| `_BufferedAudioParseFormatInfoFromSetupMessage(CFDictionaryRef, …, AirPlayCompressionType *, …)` + `Unsupported compression type for mainBuffered` | the buffered path negotiates its own **compression type** in SETUP, separate from the `audioFormat` bits — and **fails loudly**, which is rare in this protocol |

This is AirPlay 2's long-standing realtime-UDP vs buffered-TCP split arriving in CarPlay.

> **`enablesMainBufferedAudio`** (`../carplay/04_CAPABILITIES_AND_CONFIG.md`) does **not** change the
> codec; the same `audioFormat` bitmask applies. It improves delivery integrity: **better delivery of
> the same stream, not higher fidelity.** Reasoning:
> [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-27-1`.

Scope limit (untested): WWDC says "intermittent disconnection" without defining the boundary; the
strings do not state what happens on a full session teardown versus a transient link stall.

### Codec vocabulary (`in`/`out` tokens)

The subset this project implements — every AAC format Apple defines, plus two PCM variants. Tokens
map to the CarPlay `audioFormat` bitmask (`receiver::info::audio_format_bit`).

Opus is not supported (CarPlay and Android Auto; supported: PCM, AAC-LC, AAC-ELD). Config apply (`receiver::vehicle_config::parse_format_mask`) refuses every
`opus_*` token in `in:` and `out:` with `[config] audio format opus_* refused: not supported (PCM/AAC
only)`; the row keeps its other tokens, and a row left without an output format is dropped (logged).
`/info` never carries bits 28–30. The app offers no Opus token; an imported or persisted profile row
with an Opus input gets `none`, a row with an Opus output is dropped, each with a validation note
(`CarPlayExtensions.AudioFormat.refusingOpus`, applied through `refusingUnserved`; other `in:` rules: `docs/carplay/04_CAPABILITIES_AND_CONFIG.md`). Host decoders refuse codec 3 with a log line and drop
its AUs (macOS `CompressedAudioDecoder`, CarlinkAndroid `AudioDecoders`).

| Token | Bit | Codec / rate / channels | Status |
|-------|-----|-------------------------|--------|
| `pcm_16k_mono` | 1<<4 | PCM S16 16 kHz mono | ● verified |
| `pcm_48k_stereo` | 1<<15 | PCM S16 48 kHz stereo | ● verified |
| `aac_lc_44k_stereo` | 1<<22 | AAC-LC 44.1 kHz stereo | ○ advertisable (not seen in CarPlay; iOS 27.3 sent it in plain AirPlay, stream types 96 and 103, `ct 4`, 1024 samples/packet: 2026-11-12, [../ocbm/02_AIRPLAY_ONLY_MODE.md](../ocbm/02_AIRPLAY_ONLY_MODE.md)) |
| `aac_lc_48k_stereo` | 1<<23 | AAC-LC 48 kHz stereo (media) | ● verified |
| `aac_eld_48k_stereo` | 1<<25 | AAC-ELD 48 kHz stereo | ○ advertisable |
| `aac_eld_44k_stereo` | 1<<24 | AAC-ELD 44.1 kHz stereo | ○ advertisable |
| `aac_eld_16k_mono` | 1<<26 | AAC-ELD 16 kHz mono (Siri/mic) | ● verified |
| `aac_eld_24k_mono` | 1<<27 | AAC-ELD 24 kHz mono | ○ advertisable |
| `aac_eld_32k_mono` | 1<<43 | AAC-ELD 32 kHz mono | ○ advertisable — **post-R14G17**, see above |
| `aac_eld_44k_mono` | 1<<31 | AAC-ELD 44.1 kHz mono | ○ advertisable |
| `aac_eld_48k_mono` | 1<<32 | AAC-ELD 48 kHz mono | ○ advertisable |

**● verified** = proven end-to-end on the box today (PCM wired media, AAC-LC wireless media, AAC-ELD
wireless mic). **○ advertisable** = the box advertises it and iOS will negotiate it, but on-box
decode/forward for that exact variant is not yet device-confirmed. Both the box decoder
(`receiver::info` / `session::decode_audio_format` — PCM, AAC-LC, AAC-ELD arms; bits 28–30 decode to a named
`AudioCodec::Opus` only, never advertised) and the app's
`AVAudioConverter` path accept PCM, AAC-LC and AAC-ELD; ○ marks what has not been *run*, not a parser limitation.

**Adding a PCM variant:** the 14 unimplemented bits are all PCM, and `decode_audio_format` already has
a PCM arm. A new variant needs the mask constant, a token in `audio_format_bit`, and a
`(rate, channels)` mapping. An unrecognised mask is rejected and the stream skipped, so a missing bit
fails loudly rather than mis-decoding. Two source comments overstate coverage: `info.rs`'s *"The full
codec/rate/channel matrix the box + app support"* and *"This table is the box's DOCUMENTED audio
capability surface — every codec/rate/channel it can advertise."* Both describe this project's surface,
not CarPlay's.

### Named presets

- **`wired_pcm`** — PCM only, types 100/101, no `audioType` (catch-all). Byte-exact to the stock CCPA's
  `WiredAudioFormats`. Advertising AAC over the USB link makes iOS find no usable PCM media format and
  borrow no MainAudio → no audio, so this is the wired default *value* (held app-side; the box's
  transport-gated fallback to it is interim per docs/carplay/04_CAPABILITIES_AND_CONFIG.md).
- **`wireless_8`** — the 8-entry set from the working carplayd-rs reference (`_BuildAudioFormatsArray`):
  media on type-102 AAC-LC 48k stereo, Siri/mic on type-100 AAC-ELD 16k mono, alerts AAC-ELD 48k stereo,
  plus PCM compatibility. Device-verified: media plays through the box + Siri mic captures.

### App UI

macOS Settings ▸ Vehicle ▸ **Audio formats** (`host/MacHost/carlink_macOS/App/Settings/VehicleTab.swift`; the tab was called Configuration until 2026-09-04):

- **Audio formats** mode picker: *Auto — match transport* / *Wired — PCM* / *Wireless — AAC (full 8)* /
  *Custom…*. Non-custom modes show a one-line summary of the resolved set.
- **Custom** mode: an add/remove list of format entries, each with stream-type / audioType / input /
  output codec pickers (codecs marked ● verified vs ○ advertisable).
- **Supported audio formats** reference — the full vocabulary above, so the configurable capabilities
  are visible in-app.
- The generated `audio:` YAML appears live in the "Generated YAML" disclosure and is what pushes to the
  box on the next connection.

### Data flow

App authors YAML → OCBM SUBSCRIBE → ocbmd lands `/tmp/carplay_cfg.yaml` → carplayd
`load_device_config()` → `VehicleConfig::apply()` resolves `audio:` onto `DeviceConfig.audio_formats` →
`build_info()` emits the `/info` `audioFormats` array. The config is re-read per control connection; a
config push applies from the next session.

---

## Audio — the end-to-end pipeline

<!-- absorbed: ../carplay/06_AV_PIPELINE.md -->

Scope: CarPlay only. Android Auto negotiates its own audio sinks — see the Android Auto doc.

### 0 · The path in one line

```
iPhone ──RTP/UDP (ChaCha20-Poly1305)──▶ carplayd (box)
        └─ per-stream key + format + raw encrypted RTP ──seam :9002/:9003──▶ ocbmd
              └─ CH_MEDIA_AUDIO 0x21 / CH_ALT_AUDIO 0x22 ──USB accessory──▶ host app
                    └─ OCBMAVDecrypt (host-side decrypt) ──▶ AudioPlayer (AVAudioEngine)

mic: MicCapture ──CH_MIC 0x31──▶ ocbmd ──seam :9112──▶ receiver::uplink ──RTP/UDP──▶ iPhone
```

**The box never decodes audio in the shipping configuration.** It decrypts nothing, transcodes
nothing, and holds no jitter buffer; it hands the host the per-stream key and forwards ciphertext.
All decode, buffering and mixing is host-side.

### 1 · Negotiation — what arrives is decided before any audio flows

1. **Advertise.** `receiver::info::build_info` emits `/info` `audioFormats` from the resolved
   capability set (`AudioFormatSpec`; YAML-driven per docs/carplay/06_AV_PIPELINE.md) plus `audioLatencies` as a single
   catch-all entry (no `type`/`audioType`/rate keys ⇒ applies to every stream).
2. **iOS SETUPs streams** against that set. `session.rs` phase 2 handles stream types **100**
   (MainAudio, bidirectional), **101** (AltAudio) and **102** (MainHighAudio). MainBuffered / AuxIn /
   AuxOut fall through to the "NOT IMPLEMENTED — omitted" arm (see §7).
3. **Format decode.** `decode_audio_format(fmt)` maps the SETUP's `audioFormat` bitmask to
   `(AudioCodec, sample_rate, channels)`. An unrecognised mask **rejects the stream** and logs —
   it never silently mis-decodes.
4. **Routing is by `audioType`, not by stream type.** `is_media = audioType == "media"` selects the
   media sink; everything else goes to the voice sink. **Wired media arrives on stream type 100 as
   PCM**, not on 102.
5. **`atype` tagging.** The SETUP's `audioType` is mapped to one byte carried on the seam:

   | `atype` | `audioType` |
   |---|---|
   | 0 | `media` |
   | 1 | `telephony` |
   | 2 | `speechRecognition` (Siri) |
   | 3 | `alert` |
   | 4 | `default` / absent |
   | 5 | `compatibility` |

   `compatibility` is deliberately **not** folded into 4: it is a media-carrying PCM fallback, and at
   48 kHz stereo it is byte-indistinguishable from alt-audio/nav. See §6 for the host-side gap here.

Each audio stream gets its own UDP socket (`dataPort`) and a thread from `spawn_audio`.

### 2 · Downlink on the box (`crates/vendor/receiver/`)

**Crypto** (`stream.rs`). Keys are HKDF-SHA512 of the pair-verify shared secret, salt
`"DataStream-Salt<scid>"`, info `DataStream-{Output,Input}-Encryption-Key`. The **output** key
decrypts iPhone→box. Packet layout is `[12B RTP header][ciphertext][tag 16][nonce 8]`; the nonce
rides every packet (no counter, no sequence state) and the **AAD is `ts‖ssrc` = header bytes 4..12
for every audio stream** on a modern iOS client — verified live, including type-100 ELD.
`MIN_AUDIO_PACKET` = 12 + 16 + 8; anything shorter is dropped.

**Forward-encrypted is the default and the committed model** (`levers::fwd_enc`, env `OCBM_FWD_ENC`;
absent ⇒ true, and only an explicit `0`/`false`/`off`/empty selects the legacy on-box path). In this
mode `spawn_audio` writes three message kinds to the sink, all length-prefixed `[u32 BE len][SEAM_MAGIC
"SEAV" 4B][marker]` (magic added 2026-09-03, `len` counting it — same envelope shape as the video
seams; see `../ocbm/00_PROTOCOL.md` for why) and all **scid-tagged** so concurrent streams
sharing one sink cannot clobber each other:

- `0x00 SEAM_KEY` — `[key 32][scid 8 LE]`
- `0x02 SEAM_FORMAT` — `[scid 8 LE][codec][rate u32 LE][ch][bits][atype]`, codec `0 PCM · 1 AAC-LC ·
  2 AAC-ELD · 3 reserved (Opus, not supported)`, `bits` = 16 for PCM else 0
- `0x01 SEAM_PKT` — `[scid 8 LE][raw encrypted RTP packet]`

Key + format are **re-handed on every seam (re)connect** (`key_sent` is cleared when a write fails),
so a mid-stream reconnect never leaves the host keyless or format-blind. They are also re-handed **on the
open connection** after a host re-subscribe: ocbmd keeps the seam connections across a host app relaunch,
so carplayd's host-present watcher bumps a re-issue epoch on each `/tmp/host_present` 0→1 edge
(`receiver::session::reissue_av_keys`, before the keyframe request), and every forward-encrypted audio
thread re-sends `SEAM_KEY` + `SEAM_FORMAT`, and every screen thread its key message, on its next
packet/frame. Same framing as the reconnect re-send; no host change. Not tested on device (wireless C2Air: not
reachable; `docs/ops/04_OPEN_ITEMS.md`).

**Two persistent sinks, shared across every SETUP** — `MEDIA_SINK` :9002 and `VOICE_SINK` :9003. They
are process-lifetime connections. A fresh `TcpStream::connect` per `spawn_audio` starved later,
content-bearing connections during Siri turns (iOS re-SETUPs MainAudio ~4×/turn) and produced voice
silence.

**Legacy on-box path** (only with `OCBM_FWD_ENC=0`): decrypt, then frame per sink —
- media :9002 — AAC-LC wrapped in a 7-byte ADTS header (`forward::adts_from_aac_lc`); wired PCM
  forwarded **verbatim** (fixed 48k/16/stereo, network-order samples);
- voice :9003 — every AU tagged `[rate u32 BE][ch u16 BE][atype u8][len u32 BE][AU]`
  (`forward::tag_voice`), because one socket multiplexes mixed formats.
  **Voice tag v2 (plan v5.8 V1a, 2026-10-07; receiver feature `voice-tag-v2`, enabled ONLY by the
  gm_ccpa app's `carplay-jni`, so box builds keep v1):** same 11-byte head; an AU frame has
  `atype | 0x80` and `len` = 23 + AU, the 23 bytes being `[scid u64][rx_us u64][seq u16][rtp_ts u32]
  [stream_type u8]` (BE; `rx_us` on the receiver's `voice_clock_us()`, which the app reads in-process
  via `nativeVoiceClockUs()`); a control frame has `atype = 0xFF` and carries BEGIN (written on entry
  to the stream's thread, re-sent after a seam reconnect, `begin_seq` counting re-sends) or END
  (reason teardown | session reset | superseded | socket error, frame/drop/seq-gap counts) — END only
  on the connection that carried that stream's BEGIN, never opening one. Voice streams only, on this
  on-box path; media (:9002) is byte-identical. Non-media AAC-LC is v2-tagged instead of raw ADTS.
  Golden vectors: `forward.rs` `voice_v2_golden_vectors` = the app's `VoiceFrameTest`.

### 3 · ocbmd — seam to USB

`box/ocbmd/src/main.rs` listens on the local A/V seams and maps port → channel from a fixed table:
`9002 → CH_MEDIA_AUDIO (0x0021)`, `9003 → CH_ALT_AUDIO (0x0022)` (`9001/9005` are the video lanes).

- **Both audio lanes share one out-queue** (`out_audio`) and are **never read-gated**. The
  per-stream backpressure that keeps the video lanes honest is video-only; `OUT_QUEUE_CAP` on the
  audio queue is an **OOM backstop that drops**, counted in `av_dropped`.
- A complete frame on an idle wire takes the `write_vectored` fast path straight to
  `/dev/usb_accessory`, skipping the queue copy.
- On host teardown the audio queues are cleared with the rest of the session state, and the mic /
  input / RTSP seams are dropped (they belong to the departed session's carplayd).

### 4 · Host playback (macOS, `host/MacHost/carlink_macOS/`)

**Decrypt** — `OCBM/OCBMAVDecrypt.swift`. Media and voice payloads share `audioQueue` (both touch the
scid-keyed `audioKeys`/`audioFormats` tables), reassemble their seam buffer, and decrypt each
`SEAM_PKT` with `nonce = [0,0,0,0] ++ pkt.suffix(8)`, `AAD = pkt[4..12]` — the mirror of the box's
`encrypt_audio_aad`, round-trip-tested against the Rust implementation in
`host/ocbm-host` (`audio_decrypt_replica_roundtrip`).

**Route** — `OCBM/OCBMAVBridge.swift::avDidReceiveAudio`:
- no `SEAM_FORMAT` yet (legacy box build) → treat as wired media PCM 48k/16/2 **big-endian**;
- `isPCM` → `feedPCM(..., bigEndian: true)` (wire samples are network order);
- compressed → the per-scid `CompressedAudioDecoder` (AudioToolbox `AVAudioConverter`, AAC-LC /
  AAC-ELD; codec 3 refused, "Codec vocabulary"), created the moment `SEAM_FORMAT` announces the codec so the converter is warm
  before the first AU, then `feedPCM(..., bigEndian: false)`. **Prestaged, not live-validated** —
  decode errors log and drop the AU.

**Play** — `Audio/AudioPlayer.swift`, one `AVAudioEngine` with a **pre-warmed player node per
rate×channel combo**, attached and connected at engine setup, so a new stream (Siri chime 16k mono,
alert 48k stereo) starts with zero graph mutation. Media-role nodes hang off `mediaMixer`, voice-role
nodes off `navMixer`. Everything that touches the engine runs on the serial `engineQueue`.

Delivery policy differs by stream class:

| Class | Streams | Queue cap | Pre-roll |
|---|---|---|---|
| Voice / telephony | MainAudio 100, AltAudio 101 | 250 ms (150 ms until 2026-09-04; raised so Android Auto prompt bursts are not dropped, `AudioPlayer.swift` `voiceMaxQueuedSeconds`) | none for CarPlay voice — arrival-paced is correct |
| Media | MainHighAudio 102 | 1000 ms | 400 ms |

Media is delivered in **bursts ahead of realtime** (~750 ms fast, then a ~200 ms pause). A uniform
150 ms cap starved the node every cycle: 1062 underruns / 10 min on hardware, Apple Music chopping
while Siri and telephony stayed clean. A deep cap alone does not fix this, because an
`AVAudioPlayerNode` drains as fast as it fills; media buffers are therefore **held until 400 ms is
staged** and then released in order. On overflow the packet is **dropped**; there is no rate-matched
ring buffer for clock drift (§7).

**Ducking is host-side and energy-gated.** iOS's `duckAudio`/`unduckAudio`/`flushAudio`/`setVolume`
arrive as `POST /command` and are only logged/classified (`MetadataWindow.swift` → `.audioControl`;
`CARPLAY_CMD_DUMP` writes full plists). The phone's RTSP `FLUSH` is answered `200` with no body and is
also forwarded to the host as a `flushAudio` command plist on the same `META_CMD` path
(`receiver::playout::flush_command_plist`): `params.source = "rtspFlush"`, plus `rtpInfo` /
`rtpInfoSeq` / `rtpInfoRtptime` from an `RTP-Info: seq=..;rtptime=..` header and the integer keys
`flushFromSeq` / `flushFromTS` / `flushUntilSeq` / `flushUntilTS` from a plist body, each only when
present. When the command carries `flushUntilTS` or `rtpInfoRtptime`, the app arms `RTPFlushGate`
(`Audio/AudioBacklog.swift`): non-voice packets whose RTP timestamp is before that point (serial
arithmetic) are dropped until the first packet at or after it. Device run (C2Air V821B, wireless; overlay `20261208T1307Z` (`1b95da1`); macOS app CFBundleVersion 17; iPhone19,2 iOS 27.3): pause (media
button index 2) with media stream 102 open, 2 of 2 → box `[receiver] FLUSH -> host flushAudio (RTP-Info
Some("seq=…;rtptime=…"), 0 B body)`, app `phone flush point rtp=<rtptime>` and `phone flushAudio — discarded 490 ms` /
`511 ms of queued media`, then partial TEARDOWN of stream 102; next track (index 4) → partial TEARDOWN and re-SETUP of
stream 102, no FLUSH. Audible effect of the gate: not observed. The actual duck fires on **voice-stream activity**: a voice
buffer whose int16 peak clears ≈ −32 dBFS drops `mediaMixer.outputVolume` to `0.2`, with a watcher
restoring it. The energy gate is needed because iOS keeps voice streams alive with continuous digital
silence; gating on packet flow alone ducked media permanently (2026-07-12).

### 5 · Mic uplink

The uplink is the **input leg of the type-100 MainAudio stream** and dies with it.

The SDK evidence distinguishes `audioInputFormats` from the general
`audioFormat` catalog. Use the input capability table and the actual
`SETUP` together when deciding what to capture or encode:

- **Current wireless microphone path:** AAC-ELD 16 kHz mono, 480 samples per
  access unit, plain ASC `f8 f0 30 00`. This is the initial host-encoder
  interoperability target for standard Siri and voice.
- **Current PCM microphone path:** the receiver supports PCM input when
  negotiated, including the 16 kHz mono compatibility profile. Wired PCM
  remains supported independently of wireless AAC-ELD.
- **Other catalog entries:** the SDK and Simulator lists include wider
  rate/channel and codec sets. Those tables alone do not prove an iPhone
  will select them for microphone input. The newer Enhanced Siri AuxIn
  path has separate evidence for low-rate mono AAC-ELD, Opus and PCM.
  It needs its own integration and on-device tests (AAC-ELD and PCM variants only; no Opus).

  The C2Air AuxIn experiment negotiated Enhanced Siri and a 16 kHz Opus
  preparation buffer. A synchronized trigger reached iOS within 13 ms,
  but the phone issued no AuxIn SETUP. A 24 kHz AAC-ELD fixture passed local
  encode/decode only. The experiment was rolled back to the verified
  16 kHz host-encoded MainAudio path.

The [SDK evidence index](03_SDK_GROUND_TRUTH.md#7-audio--siri-e)
separates the input fields from the catalog. The Simulator material cited
above provides format identifiers; the WWDC material describes input
and output roles; the [GM reference comparison](#10--per-stream-lifecycle-signals-timing-and-the-stock-gmcinemo-reference-2026-10-07)
documents observed stream behavior. None substitutes for an iPhone
`SETUP` trace when adding an input profile.

Host encoder selection: prefer a verified hardware component for the
exact negotiated profile, then a verified host software component. An
encoder listing is only a candidate. Confirm the frame size, ASC and actual
encoding before advertising support. On the tested Mac, AudioToolbox listed
only the Apple software AAC-ELD component, which passed the synthetic
16 kHz mono / 480-sample check. During the later i.MX6ULL phase, preserve
an explicit box-encoder option for the existing PCM-to-box path. A box
with no local encoder cannot use that fallback.

1. **Arming.** At SETUP, if the stream dict carries `input=true` and a `dataPort`,
   `uplink::configure` takes the stream's **INPUT** key, the control peer's address with the port
   swapped (IPv6 scope preserved) and the negotiated codec.
2. **Gate.** The box pushes `uplink on <rate> <ch>` / `uplink off` **back** over the mic seam, so the
   app gates capture on the real SETUP edge. Siri wants the mic *before* any downlink audio, so a
   downlink-activity gate would clip the onset. No timer closes the gate: it closes on TEARDOWN /
   session end, or when a replacing SETUP has no usable input (`uplink.rs` `arm`, `clear_host_eld`).
   A reconnecting peer is told the armed format immediately.
3. **Capture.** `Audio/MicCapture.swift` runs `AVAudioEngine` + `AVAudioConverter` to the
   box-negotiated rate/channels and emits **S16LE**; the engine only runs during a live turn — never
   a hot mic between turns.
4. **Transport.** `CH_MIC 0x0031` → ocbmd `forward_mic` → carplayd's mic seam **`127.0.0.1:9112`**
   as `mic <len>\n<pcm…>` lines (`receiver::uplink::read_control`). The seam is established
   **eagerly**, because the `uplink on/off` gate travels back over it.
5. **Encode + send.** `push_pcm` packetizes and `send_au` builds the RTP header (`ssrc = 0`, seq
   incrementing), encrypts with `encrypt_audio_aad` (same `ts‖ssrc` AAD as the downlink) and sends to
   the iPhone's port. Codec is transport-determined:
   - **wired** — raw **big-endian** PCM in fixed sample-count packets, no encoder (feature `mic-uplink`);
   - **wireless** — AAC-ELD via `crates/vendor/eld-codec` (libfdk-aac shim), feature
     `mic-uplink-eld`. carplayd builds **both legs by default** (`box/carplayd/Cargo.toml`:
     `default = ["mic-uplink-eld"]`, libfdk-aac statically linked; owner decision: stays default-on). The
     Raspberry Pi (aarch64) build (`boards/rpi4-aaos/tools/build_pi_binaries.sh`) builds carplayd with
     `mic-uplink-eld` (both legs), linking the arm64 libfdk-aac from
     `boards/rpi4-aaos/tools/build_fdk_aac_arm64.sh` (`scratchpad/fdk/install-android-arm64`); only when that
     prefix is missing does it fall back to `--no-default-features` and warn that the mic uplink will be
     silent. The C2Air (riscv32) build (`./build.sh --target riscv32`) builds carplayd with its default
     features, linking the riscv32 libfdk-aac from `tools/build_fdk_aac_riscv32.sh` (`mic-uplink-eld` is a
     compile-time feature of the carplayd binary, not an install choice: any install on any board carries
     carplayd and every other part of the set, and a leg not built reports unsupported at run time; it is never
     a reason to leave a part out. The Pi 4 AAOS install path refuses until a complete set exists for it). 16 kHz
     mono produces ASC `f8f03000`, byte-identical to the iPhone's own `speechRecognition` stream
     (`eld_16k_mono_asc_matches_iphone`).
6. **One uplink at a time.** iOS re-SETUPs MainAudio each Siri turn; the newest instance's
   key/port/codec supersede the prior, mirroring the downlink sink policy. The INPUT key is derived from
   the session secret and the scid, so a re-SETUP with the same scid in the same session yields the same
   key: the uplink then continues the AEAD nonce, RTP seq and ts where the superseded or cleared uplink
   under that key stopped, instead of restarting at 0 (no nonce reuse under one key). A new key starts
   at 0. The last 4 keys' counters are kept (`uplink.rs` `CounterMemory`). Not tested on device.

### 6 · Android host parity

`host/CarlinkAndroid/` mirrors the same contract: `audio/AudioRingBuffer.kt` (lock-free SPSC,
monotonic cursors, CAS-advanced read cursor) absorbs USB jitter (P99 ~7 ms, max 30 ms) on playback
and on mic capture; `audio/MicProfile.kt` derives the capture profile from the box-negotiated
`(rate, channels)` with a **20 ms tick matching the box's own RTP packetization**. It is pure logic
because a mismatch is silent: capture opens at 16 kHz mono while the box expects another format, and
the only symptom is Siri hearing a pitch-shifted stream. `ProjectionService` must hold
`RECORD_AUDIO` **before** iOS arms the uplink or capture returns zeroed buffers, and it declares the
`microphone` FGS type conditionally to avoid taking video and input down with a `SecurityException`.

**Voice-lane codec is carried, not assumed (client capability, 2026-09-18, box unchanged).** Voice-sink
streams are CarPlay Siri/telephony `SEAM_PKT` AAC-ELD and the Android-Auto-only `SEAM_PKT_PLAIN` HFP
lane (`../ocbm/00_PROTOCOL.md` §Audio lanes). `VoiceRouter` previously hardcoded an AAC-ELD decoder.
The Android client now carries the codec through its internal voice tag (`ocbm/seam/VoiceTag.kt`) and
branches:

- `CODEC_PCM` → straight to the `AudioTrack` as S16LE (no `MediaCodec`).
- `CODEC_AAC_ELD` → existing path.
- Anything else → refused: the router drops it and warns once, naming the codec, **before** any
  audio-focus request or sink is touched, so an undecodable stream cannot hold a focus slot.

CarPlay: robustness fix, no behavior change (the box only sends AAC-ELD on that lane). Android-Auto HFP
lane: required for `SEAM_PKT_PLAIN` PCM/mSBC audio to play; see `../ocbm/00_PROTOCOL.md` for the wire
shape and why that lane is Android Auto only, never CarPlay. Test-green (`AudioSeamPlainTest.kt`),
**not hardware-verified**: no phone call has exercised either path on a device.

### 7 · Known gaps (open, verified against the tree at this commit)

- **`compatibility` (atype 5) is routed as voice on the host.** `OCBMAudioStreamFormat.isVoice` is
  `audioType != 0`, so a `compatibility` stream — a **media-carrying** PCM fallback by the box's own
  reasoning in `forward::tag_voice` — lands on `navMixer` with the voice queue cap (250 ms, §4), no pre-roll, and
  counts as a ducking trigger. Wired sessions never hit it (media is atype 0 there); it is reachable
  from the `wireless_8` preset. The box tags it correctly; only the host mapping is wrong.
- **`mainBufferedAudio` Phase B is unbuilt** — advertise+echo landed, but SETUP phase 2 still omits
  MainBuffered, so no buffered audio can arrive. Shape and stream-type number unknown **for CarPlay**. (docs/carplay/04_CAPABILITIES_AND_CONFIG.md,
  `../ops/04_OPEN_ITEMS.md`.)
  *Refined 2026-11-12:* the same iPhone's plain-AirPlay buffered stream was measured in the AirPlay-only probe:
  stream type **103**, TCP, `[u16 BE len counting itself][RTP 12][ciphertext][tag 16][nonce 8]`, key = the
  stream SETUP's `shk` (not HKDF), AAD = RTP 4..12; the SETUP reply must carry `audioBufferSize` and
  `controlPort` or iOS tears the stream down. The payload is raw AAC-LC access units (no ADTS); a 187-s
  session (14200/14200 packets) decoded offline to 329.7 s of audio, i.e. delivered ahead of real time. The
  realtime type 96 that accompanies AirPlay mirroring uses exactly this section's key rule (no `shk`:
  `DataStream-Salt<scid>` output key, AAD = RTP 4..12; 20504/20504) and sends each packet three times
  (`redundantAudio 2`). Whether CarPlay MainBuffered uses the same type number and layout is INFERRED, not
  measured. Detail: [../ocbm/02_AIRPLAY_ONLY_MODE.md](../ocbm/02_AIRPLAY_ONLY_MODE.md) §4.5–§4.6.
- **Compressed decode is prestaged, not device-run.** AAC-LC/ELD decode exists on the host and
  the box advertises the formats, but the ○-marked entries in docs/carplay/06_AV_PIPELINE.md have never been through a live
  wireless session on this bench.
- **No rate-matched ring buffer for long-session clock drift; the behaviour on drift is to DROP.**
- **`OCBMAudioStreamFormat.bits` is parsed and stored but not used for decode** (it is read only for the rx-telemetry byte arithmetic in `OCBMAVBridge.swift`).

### 8 · Bench levers and evidence

| Lever | Effect |
|---|---|
| `OCBM_FWD_ENC=0` | legacy on-box decrypt/decode path (ADTS + tagged voice) instead of forward-encrypted |
| `CARPLAY_AUDIO_CAPTURE=<path>` | dumps `shared‖scid‖key‖type‖first packet` per stream — the offline decrypt kit |
| `CARPLAY_AU_DUMP=<path>` | length-prefixed decoded-AU dump per `type`/`scid` (on-box path only); read once at spawn, never per-AU |
| `CARPLAY_CMD_DUMP` | full plists for every `POST /command`, incl. the audio-focus signalling |

Offline/replica coverage: `forward.rs` (`aac_lc_adts_header`, `eld_tagging`), `stream.rs`
encrypt→decrypt round-trips, `eld-codec` ASC test, `host/ocbm-host`
`audio_decrypt_replica_roundtrip`, `setup_driver.rs` `phase2_media_audio_keeps_control_port`, and the
Swift `tests/main.swift` OCBM framing + `StreamMetrics` audio cases. Live validation to date: wired
PCM media, Siri/telephony voice and the mic uplink on hardware; `ocbm-host avdec` decrypted thousands
of audio packets on both lanes with **0 failures**.

### 9 · Corrections applied while writing this document (2026-08-31)

Comment-only fixes, no behaviour change:

- `crates/vendor/receiver/src/uplink.rs` — `start_control_listener`'s doc said "the control-in
  (`:9110`) listener". `:9110` is the **HID input** seam; carplayd passes `127.0.0.1:9112`
  (`MIC_INGEST_ADDR`). Corrected to name the caller-supplied address.
  That signature has since changed — see §9a.
- `crates/ocbm-proto/src/lib.rs` — the `SEAM_FORMAT audio_type` legend stopped at `4 default`,
  omitting `5 compatibility`, which `session.rs` has emitted since the compatibility split.
- `host/MacHost/carlink_macOS/OCBM/OCBMAVDecrypt.swift` — same legend, same omission; the
  `isVoice` comment now names the misrouting recorded in §7 rather than implying it is intended.

### 9a · Mic-ingest auth on the `:9112` seam (F136, 2026-10-07) — a behaviour change

Unlike the comment-only fixes in §9, this changes behaviour. (Moved here 2026-10-07 from the §9
`start_control_listener` bullet.)

`start_control_listener` is now
`start_control_listener(addr: &str, token: Option<[u8; 16]>) -> io::Result<ControlListener>`. The bind
is **synchronous**, so a held port returns `Err` to the caller instead of being logged on a
background thread.

- **carplayd** passes `None`: no auth. The protocol ocbmd sees is unchanged apart from the line and
  connection caps.
- **The gm_ccpa Android app** (`carplay-jni` `JNI_OnLoad`) passes a per-process 128-bit `getrandom`
  token. It publishes the listener, and with it the token, only after the bind returns `Ok`. If
  another app holds `:9112`, the app never hands the token out.

**Token-mode handshake:**
1. `MicUplink` binds its socket to `127.0.0.1:0`.
2. It calls `NativeCore.micAuth(localPort)`, which reserves that source port through
   `ControlListener::admit` and returns the token. The reservation matches only a peer at exactly
   `127.0.0.1:<port>`. On Linux another app can bind `127.0.0.2:<port>`, so `is_loopback()` would not
   be enough.
3. It connects and sends `auth <32 hex>\n`.
4. The listener replies `auth ok\n`, always before any `uplink on/off` line.
5. `MicUplink` counts the seam as up only after that ack. If the token is wrong or both live slots
   are taken, the listener closes the connection without sending the ack.
6. Every attempt ends with `NativeCore.micRelease(localPort)` **before** the socket closes. A
   reservation left by a failed connect cannot outlive our hold on the port. The 5 s reservation
   TTL is only the backstop for a stale `.so`.

**Connection budgets.** Only authenticated peers count against the cap of 2 live connections.
Unauthenticated connections are limited separately:
- 4 slots for reserved source ports, with a 1 s auth window. Only this process can create a
  reservation.
- 4 slots for all other ports, with a 250 ms auth window. A flood can fill this pool but never the
  reserved one.

Rejections are logged at most once per second, with a count.

### 10 · Per-stream lifecycle signals, timing, and the stock GM/Cinemo reference (2026-10-07)

Read-only research, no code changed. Scope: whether CarPlay tells the receiver when each audio stream
starts and ends, what timing it carries, and how stock GM CarPlay (Cinemo) acts on it.
Evidence tags: **[J]** decompiled Java, **[N]** native strings or disassembly, **[L]** live bench
log. **[1-src]** marks a claim with only one line of evidence (not cross-checked); treat it as
provisional.

**Sources.**
- **Silverado/AAOS12 (bench-class).** The CarPlay service lives in
  `com.gm.domain.server.delayed.apk`, running as process `com.gm.domain.server.delayed:CarplayService`
  (`gminfo_resources/enumeration/Y181/jun2026/raw/processes.txt`). The APK was taken from
  `GM_research/.../2024_Silverado_ICE/emu/hy/re/apks/`, which is the Y181 image the hybrid emulator
  uses. To reproduce the decompile, run
  `jadx --no-res -d /tmp/cin_audio/delayed_jadx <apk>`. In this section, "SD:" stands for
  `sources/com/gm/server/carplay/service/internals/`. **`GMCarPlay.apk` (the jadx tree in
  `reference/gm_cinemo`) is only the HMI shell. The audio logic is in this APK.**
- **Native layer.** Silverado r14 `libNmeCarPlay.so` (x86-64). Offsets below are file
  virtual addresses as reported by r2.
- **CT5/AAOS14.** "CT5:" stands for
  `reference/gm_cinemo/jadx_GMCarPlay_CT5_AAOS14/sources/com/gm/server/carplay/service/internals/`.
- **Bench.** `/tmp/ccpa_sess/logcat_cp8.txt` (the gm_ccpa receiver's clock) and
  `/tmp/ccpa_sess/ios/ios_cp6.txt` (the iPhone's clock, about 0.1 s ahead).
- **Cross-check.** Apple R14G17 (`$OCBM_CARPLAY_SDK/reference/apple_carplay_sdk_R14G17/AppleCarPlay/`).
  Cinemo r14 embeds this receiver core. Where a native finding matches R14G17 source, it is cited as
  confirmed.

#### 10.1 · Explicit per-stream signals (yes, they exist)

| Signal | Marks | Timing vs. audio packets (bench, gm_ccpa receiver) |
|---|---|---|
| RTSP **SETUP** (phase 2) carrying a `streams[]` entry with `type` (100 Main / 101 Alt / 102 MainHigh), `audioType`, `audioFormat`, `audioLatencyMs`, `input`, `supportsRTPPacketRedundancy`, `supportsHighAccuracyTimestamps` (102 also carries `controlPort` and `spf`) | **Start** of a stream, plus its purpose. A Siri turn is a fresh SETUP of type 100 with `audioType=speechRecognition`. A call is type 100 with `telephony` and `input=true`. Nav is type 101 with `default`. Media is type 102 with `media` | First RTP is not logged. The proxy, rust's `first AU forwarded`, comes **39–109 ms** after SETUP on 101 (103–109 ms at 18:32:12.015, 18:32:45.223 and 18:33:19.683, all during a call), **60–136 ms** on 100 and **49–105 ms** on 102, over every SETUP in cp8 **[L]**. Typical values, not bounds. *Corrected 2026-10-07 (plan v5.8 review round 1, reviewer 1); previously given as 40–56 ms (101), 57–132 ms (100), 49–105 ms (102) for the first RTP packet.* |
| RTSP **TEARDOWN** carrying `streams[{type}]`, i.e. a *partial* teardown | **End** of that stream. The session stays up | Arrives after the stream's last packet. Example: Siri SETUP 100 at 17:04:20.250, TEARDOWN [100] at 17:04:26.754 **[L]** |
| `POST /command` **`modesChanged`** (`appStates`: `speech` with `speechMode`, `phoneCall`, `turnByTurn`; `resources`: `mainAudio`/`screen`) | Ownership and app state. It does **not** describe any single stream | Comes before the Siri SETUP. modesChanged reporting speech "iOS (Speaking)" was logged at iOS 17:04:20.287. The iPhone switched `media -> speechRecognition` at 17:04:20.301 and raised IsActive at 20.340 (`ios_cp6.txt` around line 3043927). On the receiver, the SETUP followed the last modesChanged by about 67 ms **[L]** |
| `POST /command` **`duckAudio`** (`durationMs`, `volume`) / **`unduckAudio`** (`durationMs`) | A request to duck or unduck *other* audio, almost always for nav on 101 | `duckAudio` comes **17–126 ms before** the SETUP of 101 in 51 of 57 SETUPs, and `unduckAudio` comes **1.88–1.99 s before** the TEARDOWN of 101 in 51 of 57 (cp8) **[L]**. Counts cover cp8 up to 20:10; the log grew afterwards (60 SETUP-101s to 20:19, 54 with duck). Exceptions: (1) 6 SETUP-101s had no duckAudio, all 6 between 18:31:20 and 18:33:20 (18:31:20.349, 18:31:42.327, 18:32:12.015, 18:32:42.836, 18:32:45.223, 18:33:19.683). At SETUP time, 2 fall inside a live CALL or ASSISTANT stream (18:31:42.327, 18:32:42.836) and 4 fall between streams (derived from the type-100 SETUP/TEARDOWN and phone edges). Of those 4, two later overlap a CALL/Siri stream (18:31:20.349 → phone=1 18:31:22.292, telephony SETUP 18:31:23.059; 18:32:12.015 → Siri SETUP 18:32:17.144), 18:32:45.223 receives a duck later (18:32:49.731), and 18:33:19.683 stays between. (2) One unduck→TEARDOWN took 27.0 s (TEARDOWN 18:33:19.640; 101 kept delivering, 3432 frames). (3) 5 TEARDOWNs had no unduck; those are the TEARDOWNs of the duck-less streams, so no duck was ever left without an unduck; (4) back-to-back prompts reuse one 101 stream, with a duckAudio and no new SETUP (e.g. 18:20:33.807). Key names come from `libNmeCarPlay` strings near 0x2c61c **[N]**. Values on the bench are not logged and remain **unknown**. *Corrected 2026-10-07 (plan v5.8 review rounds 1–3, reviewers 1–3; counts re-checked by the planner): replaced "17–56 ms", "about 1.96–1.99 s (n≈30)" and the round-2 "4 inside / 2 between".* |
| `audioType` change on a live stream | No separate wire signal was observed. The log line "HALCarAudioDevice-AudioMain Changing Audio Type: media -> speechRecognition" (`ios_cp6`) is internal to the **sender**. On the receiver, the change appears as a new SETUP whose `audioType` differs | — |

Stream classes seen in cp8, counted once per SETUP dict **[L]**:

| Type | `audioType` | Format | `audioLatencyMs` |
|---|---|---|---|
| 101 | `default` | ELD 48k/2 | 80 |
| 100 | `telephony` | ELD 16k/1 | 80 |
| 100 | `speechRecognition` | ELD 16k/1 | 80 |
| 102 | `media` | AAC-LC 48k/2, spf 1024 | **1000** |

These values were sent while gm_ccpa advertised one catch-all `audioLatencies` entry of 0/0
(`info.rs` `build_info`, `audioLatencies`). **Unknown:** whether iOS sends different `audioLatencyMs` values to a receiver
that advertises the stock per-type latencies below.

#### 10.2 · Timing the streams carry, and the targets the stock receiver uses

- **Per packet.** Each packet carries an RTP timestamp in the sample clock, plus a sequence number.
  - Stock Main/Alt playout is timestamp-driven. `_MainAltAudioProcessPacket`
    (fcn 0xd9860) feeds `RTPJitterBuffer` put (fcn 0xdc300), which logs "%s: Starting audio in %u
    ms".
  - Reads happen in fcn 0xdc780, which is called from fcn 0xd45a0. They log "Buffering complete",
    "Gap", "Late", "Skip", and "Re-buffering … missing … nowTS".
  - fcn 0xdc510 ("Jitter Buffer Discard Excess, prevSize … newSize") trims buffered audio down to
    the high watermark W = max(bufferMs + 20, 200) ms, not to the target. It is called from both put
    and read **[N]**.
    - *Corrected 2026-10-07 (plan v5.8 review rounds 1-2, three reviewers): this line said "trims
      buffered audio above target".*
    - R14G17 AirPlayUtils.c:657-660 computes highWatermarkMs, :662 sets desired = W × rate, and the loop at :673 stops at
      `BufferedSamples <= desired`. Cinemo computes the same, max(+20, 200) × rate, at 0xdc563–0xdc570,
      and exits at 0xdc618.
    - It runs only at the buffering → playing transition (:1063) and when the node pool is nearly
      exhausted (:757; pool = max(50, 2 × packets(bufferMs)) nodes, :503-505; trigger at
      nodesUsed ≥ allocated − 3, :755). Main/Alt does not maintain the size continuously (the FIXME at
      :753; line refs re-anchored 2026-10-07, review round 3).
    - **The transition trim does not cut delay.** *Added 2026-10-07 (plan v5.8 review round 3, reviewer 3;
      re-checked by the planner in R14).*
      - AirPlayUtils.c:1058 takes the head node BEFORE the discard. :1063 discards from the head. :1065
        then sets the play position `nowTS` from that pre-discard node's timestamp.
      - The next reads therefore find the surviving nodes "too early" and output silence for the
        discarded span. Playout delay stays at stall + bufferMs; the trim only frees memory.
      - Cinemo has the same order: head loaded at 0xdc7e0–0xdc7ec, discard called at 0xdc804, ts read
        from the pre-discard node at 0xdc809. That its read loop also fills silence is inferred by
        analogy with R14 **[N][1-src]**.
  - Policy: **late packets are skipped, gaps are concealed, and excess is discarded**.
- **Main/Alt jitter target** (`_MainAltAudioSetup`, fcn 0xd1660, at 0xd1967–0xd19b6) **[N]**,
  confirmed against Apple R14G17 `AirPlayReceiverSession.c:3340-3370` and `AirPlayCommon.h:154-156`:
  - `bufferMs` is taken from SETUP `audioLatencyMs` (CFString key at 0x2d31b, which points to the
    text at 0x2d323).
  - If the key is absent or negative, the default is **32 ms** for `kNetTransportType_DirectLink`
    (0x10, wired; `NetUtils.h:621`) and **80 ms** for any other transport (WiFi).
  - The result is clamped to **at least 32 ms**, then passed to `RTPJitterBufferInit`.
  - With iOS sending 80, the stock receiver buffers about **80 ms** on 100 and 101.
- **MainHigh (102) uses a different path.** The SETUP dispatch (fcn 0xd02a0) sends types 100–101 to
  `_MainAltAudioSetup`, 0x66 (102) to `_GeneralAudioSetup` (fcn 0xd0a20), and 0x6e (110) to the
  screen setup **[N]**.
  - The General path ("audio set up for %s on port %d, **RTCP** on port %d") converts
    `audioLatencyMs × rate / 1000` into a sample latency (0xd0c87–0xd0cae).
  - If `audioLatencyMs` is absent, it falls back to `latencyMin`/`latencyMax`. It reads
    `controlPort` with a default of 6001 **[N]**. Confirmed by R14G17
    `AirPlayReceiverSession.c:1970-1984`, where 6001 is `kAirPlayFixedPort_RTCPLegacy`.
  - With iOS's value this means a **1000 ms buffered** media target.
- **Session clock.** The stock binary contains an NTP **client**: `_TimingNegotiate`,
  `_TimingSendRequest`, "### NTP send request failed", and `_TimingThread` **[N]**. gm_ccpa only
  *answers* timing packets 210→211 (`session.rs`, the 210→211 timing handler) and plays audio on arrival.
  **Unknown:** whether the stock client is exercised on CarPlay sessions. No stock runtime log
  exists.
- **Advertised `audioLatencies` (stock).** Built by Silverado `SD:CarPlayManager.java:868-976`.
  Values are µs, outputLatency / inputLatency, non-Bose, with the Bose ext-amp value in brackets:

  | Stream | Output µs | Input µs |
  |---|---|---|
  | Main/default | 160000 [200000] | 150000 |
  | alert | 100000 [180000] | — |
  | media | 120000 [270000] | — |
  | telephony | 180000 [290000] | 150000 |
  | speechRecognition | 160000 [220000] | 200000 |
  | compatibility | 120000 [270000] (*corrected 2026-10-07, review round 1: Bose-dependent, LATENCY_MEDIA_EXT_AMP*) | — |
  | Alt/default and Alt/compatibility | 100000 [200000] | — |

  - Silverado has **no** entry for 102.
  - CT5 differs (`CT5:CarPlayManager.java:1534-1556`): media and 102 143000, alert 86000, Alt 93000,
    telephony 105000, speech 96000, default 160000, input 58000.
  - Whether the bench radio is Bose-flagged (`isBoseAmplifier`) is **unknown**.
- **Device (AAudio) buffer and period, per type.** Both builds use Cinemo `NmeDeviceAsyncAAudio`
  and `NmeAudioCaptureAAudio` (Silverado `SD:GMCinemoManager.java:246-247`; CT5
  `GMCinemoManager.java:216-217`) **[J]**. Silverado defaults are set in
  `SD:resmanagement/CarPlayAudioManager.java:227-268`. Each can be overridden by a
  `persist.sys.carplay.*` property, and the bench values are **unknown**:

  | Type | Playback buffer / period (ms) | Capture buffer / period (ms) |
  |---|---|---|
  | media | 256 / 8 | — |
  | phone | 32 / 8 | 64 / 16 |
  | Siri | 128 / 8 | 32 / 8 |
  | alert | 48 / 8 | — |
  | alt | 48 / 8 | — |
  | other | — | 50 / 25 |

  - `frames_per_burst` (`:394-428`): phone 320 at 16k or 480 at 24k; Siri 480 at 24k;
    media, alt and alert 384 at 48k.
  - CT5 is tighter (`CT5:resmanagement/CarPlayAudioManager.java:779-832`): music 64 ms, call 32 ms,
    alert/alt/Siri 16 ms, all with an 8 ms period.

#### 10.3 · How stock GM acts on it (Silverado [J] unless noted; CT5 differences inline)

- **Callback chain.**
  1. Cinemo `NmeCarPlayAudio::PrepareInternal` (fcn 0xe6a70) calls `OnAudioPrepare`. It also starts
     an "Audio feeding thread %s running on prio %I64d; AudioStream %s".
  2. `StartInternal` (fcn 0xe7540) initialises capture and the sink, then calls `OnAudioStart`.
  3. Stop (fcn 0xe7bd0) calls `OnAudioStop` **[N]**.
  4. In Java, Prepare is handled by `SD:cinemoWrapper/CarPlayCinemoHandler.java:147-157`, which
     calls `onPhoneAudioInit`, which calls `CarPlayAudio.startAudio`. Stop is handled at `:122-130`,
     which calls `onPhoneAudioStopped`, which calls `stopAudio`. Silverado has no Start handler. CT5
     has one, and uses it only to set Siri `setPrivacySensitive`
     (`CT5:resmanagement/CarPlayAudioManager.java:1059-1067`).
  5. The stream-level platform handler (fcn 0xc8390) logs "Main audio setting up %s for %@, input
     %s, loopback %s", "Alt audio setting up %s", and "Main/Alt audio torn down".
- **Sinks are bound to SETUP and TEARDOWN, not to data.** This comes from R14G17, and Cinemo r14
  carries the same log strings in fcn 0xc8390:
  1. The SETUP handler calls `PlatformControl(setUpStreams)` (`AirPlayReceiverSession.c:962`).
  2. That reaches `_UpdateStreams` (`AirPlayReceiverPOSIX.c:677-790`), which logs "Main/Alt audio
     setting up" and calls **`AudioStreamPrepare`**.
  3. **`AudioStreamStart`** follows at once if the session is already started (after RECORD).
  4. Partial TEARDOWN sets the type to Invalid, which calls `AudioStreamForget` and logs "… audio
     torn down".
  - **Not traced** inside the Cinemo binary: the edge from `AudioStreamPrepare` to
    `NmeCarPlayAudio::PrepareInternal`, which is reached through function pointers **[1-src]**.
- **Type mapping.**
  - `getAudioType(streamType, audioType)` (`SD:…/CarPlayAudioManager.java:208-225`):
    MainAudio, MainHighAudio or GeneralAudio map to Phone (`telephony`), Siri
    (`speechRecognition`), Alert (`alert`), or else Media. AltAudio maps to Alt.
  - CT5 does the same with ints: 2 is telephony, 3 is speech, 4 is alert, and 103 is included
    (`CT5:…:629-647`).
- **Audio attributes** (`prepareAudioAttributes` `:108-138`), confirmed identically in CT5
  `:728-755`:

  | Type | Usage | Content type |
  |---|---|---|
  | Phone | 2 VOICE_COMMUNICATION | 1 SPEECH |
  | Siri | 16 ASSISTANT | 1 SPEECH |
  | Alert | 6 NOTIFICATION_RINGTONE | 0 |
  | Media | 1 MEDIA | 2 MUSIC |
  | Alt | 12 NAVIGATION_GUIDANCE | 0 |

  Output is an AAudio device string,
  `?usage=..&content_type=..&use_audio_format=1&use_buffer_conf=1&frames_per_burst=..`, passed
  through `SetMainAudioParams` or `SetAlternateAudioParams` (`:348-392`).
- **Permanent Media loss -> MainAudio Take (added 2026-10-08).** Stock answers a permanent `AUDIOFOCUS_LOSS` on Media with a MainAudio Take (owner ACCESSORY, TAKE, USER_INITIATED, take constraint USER, borrow ANYTIME: `SD:resmanagement/AudioStateMachine.java:81-100,572-577`; `ResourceMode.java:279-316`) and returns it with an Untake on GAIN. The Cinemo-enum -> wire-value step is native and was not read; gm_ccpa sends Apple's constants for the same names (`events.rs` `main_audio_mode_body`).
- **Focus** (`startAudio` `:936-1022`, `requestFocus` `:744-813`).
  - Phone, Siri and Alert use `GAIN_TRANSIENT` and a mono device.
  - Media uses `GAIN`, or `GAIN_TRANSIENT` when the accessory owns permanent audio.
    `setAcceptsDelayedFocusGain` is set only for Media while another CarPlay focus is held.
  - **Alt (nav) never requests Android focus:** "requestAudioFocus(): skipped for Alt" at `:750`,
    and abandon is skipped at `:888`. CT5 does the same for every non-main type
    (`CT5:…:236-242`).
  - A Siri request first abandons a held-but-idle telephony focus (`:751-756`).
  - Focus is requested once per stream, inside `startAudio` (reached from Prepare through `onPhoneAudioInit`), and only if `!hasFocus()` (`:997-998`). *Wording corrected 2026-10-07 (plan v5.8 review round 2): it said "once per Prepare".*
  - `stopAudio` (`:1024-1054`) abandons focus as follows:
    - Phone and Alert: only when `callMode == 0`.
    - Siri: unless the state is `CONTROLLER_WITHMIC`.
    - Media: not on stop, so focus follows `modesChanged`.
- **Nav during Siri.** Because Alt holds no focus, Siri's `GAIN_TRANSIENT` cannot pause or kill
  nav. Nav plays on its own AAudio stream, usage 12. While Alt streams and is not ducked, it switches
  GM's volume knob route (`setCPMainVolumeRoute(true)`, `:1087-1159`). How the two are mixed is left
  to the platform audio policy. This is **unmeasured** on the stock radio.
- **Ducking** (`onPhoneAudioRampVolume` `:540-557`, Cinemo `RampVolume` fcn 0xe7e20 **[N]**).
  1. On any ramp below 1.0, Alt's ducking flag is set.
  2. If any non-Alt stream is streaming, the GM platform `setDuckingState(true)` is set and the
     handler returns `NotImplemented` (=16).
  3. On 0x10, Cinemo ramps its own sink (0xe7ea6–0xe7ed9). `NoError` means the app handled it.
  4. The `duckAudio` parameters are parsed as in R14G17 `AirPlayReceiverPOSIX.c:387-418`.
     `durationMs` defaults to 500. `volume` is in **dB**, converted with `DBtoLinear`; it defaults to
     0.2 linear and is clamped to 0..1.
  5. The R14G17 handler only delegates. Cinemo r14 (fcn 0xc7b40) adds a second branch. It ramps
     internally ("Ducking audio to %f within %f seconds") when `[ctx+0x40]` is non-null and the byte
     at `[ctx+0x48]` is set. Otherwise it delegates ("Delegating ducking…"). What those two fields
     represent is **unknown** **[N][1-src]**.
  6. CT5 is similar: `setPlatformDucking`, and "Cinemo handles duck" only when a non-media main
     stream plays (`CT5:…:1039-1057`).
- **Call path.**
  - Input params come from `setCinemoInputParams` `:270-292`:
    - Phone uses device `Voice_Uplink` + `input_preset=7` (VOICE_COMMUNICATION).
    - Siri uses `input_preset=6` (VOICE_RECOGNITION) + `use_channel_count=2`.
  - Output is forced to `&samplerate=48000` for Phone (`:383`).
  - ECNR is selected by rate (`setECNRUseCase` `:904-934`): 8k is NB, 24k is FaceTime, otherwise
    wideband, with separate wireless variants.
  - CT5 uses exclusive AAudio on `bus4_call_out` with `Call_In_Mic`.
- **Threads and priority.**
  - `startAudio` sets Cinemo `SCHED_POLICY_AUDIO_DEVICE=RR`, `PRIO_AUDIO_DEVICE=49`, and channels
    mono or stereo per type.
  - Native threads: `_MainAltAudioThread` ("MainAltAudio select() %d, %d ms") for 100/101,
    `_GeneralAudioThread` for 102, and the per-AudioStream feeding thread **[N]**.
  - **Unresolved:** whether one MainAlt thread serves both streams or each stream has its own.

#### 10.4 · What gm_ccpa does differently (rewritten 2026-10-08 against the v5.8/v5.9 working tree; the 2026-10-07 table described the pre-v5.8 build)

Paths are under `host/gm_ccpa/app/src/main/java/zeno/gmccpa/av/`.

| Area | Stock GM/Cinemo | gm_ccpa now |
|---|---|---|
| Stream start/end | Acts on SETUP and TEARDOWN through the Prepare/Stop callbacks | Acts on them too: voice-tag v2 carries a BEGIN per stream and an END (reason, counts) from the receiver (`VoiceFrame.kt`); a sink lives BEGIN..END. A 3 s no-AU stall (`VoiceLatency.STREAM_STALL_MS`) infers a missing END. The per-purpose idle timers, `ASSISTANT_HOLD_MS` and `DUCK_RELEASE_MS` are gone |
| `audioLatencyMs` | Sets the jitter target | Read: target = value, absent/negative -> 80 ms, floor 32 ms (`VoiceLatency.targetMs`, `VoiceStreams.kt`) |
| Playout clock | RTP-timestamp jitter buffer: late skip, gap conceal, dry re-buffer, Discard Excess to W | Same model per stream (`VoiceJitterBuffer.kt`), with two owner-directed departures: re-anchor on the first surviving node after a trim, and a continuous trim to W while playing. Start-stall allowance paid back from silence only (`VoiceJitterBuffer.kt`) |
| Device buffer | 32 ms phone, 128 Siri, 48 alert/alt, 8 ms period | The same values (`VoiceLatency.deviceBufferMs`, `PERIOD_MS`), primed with silence; `TRACK_BUFFER_MIN_MS` no longer exists |
| Nav (Alt) focus | **None** | **None** (OD-8C). CALL, ASSISTANT and ALERT request focus (`FocusSlot.kt`) |
| Usage per purpose | As in §10.3 | Call `VOICE_COMMUNICATION`/SPEECH, Siri `ASSISTANT`/SPEECH, alert `NOTIFICATION_RINGTONE`/SONIFICATION, nav `ASSISTANCE_NAVIGATION_GUIDANCE`/SPEECH (`VoiceRouter.kt` `Usage` enum). Content type still differs from stock's 0 for ALERT and NAV |
| `duckAudio` / `unduckAudio` | Platform duck plus a Cinemo ramp | Followed with their volume (dB, default 0.2) and duration (default 500 ms) through one shaper (`DuckRamp.kt`); an unduck returns media to 1.0 at once and the platform duck carries the tail; stock-style lift of our own duck once the nav track plays (`VoiceStreams.kt`, owner 2026-10-08); `NAV_UNDUCK_HOLD` off |
| Permanent Media focus loss | Answers with a MainAudio Take and returns it on GAIN | Same since OD-9C (`MainAudioHandover.kt`; `events.rs` Take {resourceID 2, transferType 1, priority 500, take 500, borrow 100} / Untake {2, 2}; JNI `nativeTakeMainAudio` / `nativeReleaseMainAudio`). UNKNOWN until bench (plan B-MED-9): whether iOS pauses on the take and whether a HID PLAY alone resumes |

---

## Video — resolution negotiation (800×480 → 1920×720)

<!-- absorbed: ../carplay/06_AV_PIPELINE.md -->

Why every CarPlay session negotiated **800×480 H.264** although `info.rs` defaults to 1920×720, the fix,
and the on-hardware proof. Source: a 6-agent parse of the Rust stack (unanimous) plus live validation.

### Root cause — a hardcoded override (EVIDENCED, 5 of 6 agents)
`ocbm/box/carplayd/src/main.rs` (the daemon the box actually runs)
constructs `DeviceConfig::default()` (1920×720) and then **overrides it to 800×480** before building `/info`:
```rust
let mut dev = DeviceConfig::default();   // 1920×720 (`impl Default for DeviceConfig` in `crates/vendor/receiver/src/info.rs`)
dev.display_width  = 800;                // ← the override
dev.display_height = 480;                // ←
let info = build_info(&dev);
```
`build_info` (live copy: `crates/vendor/receiver/src/info.rs`; at the time
`ncm_carplayd/receiver_core/crates/receiver/src/info.rs`, now archived outside the repo) writes those into
three iPhone-facing `/info` fields (anchors are symbols since 2026-10-28; the 2026-07-10 line numbers were
the old tree's):
- `displays[0].widthPixels`/`heightPixels` — **`build_info`, the main `displays[]` block in `info.rs`** (the field the iPhone reads
  to choose the H.264 coded resolution)
- the `viewAreas`/`safeArea` rect — `info.rs::view_areas()` (defined in `info.rs`, inserted by `build_info`)
- the HID touchscreen descriptor X/Y logical maxima — `info.rs::touchscreen_descriptor()` /
  `touchscreen_multi_descriptor()` (`info.rs`), fed `cfg.display_width/height` in `build_info`'s `hids` vec

The iPhone encodes exactly what `/info` advertises: advertised 800×480 = observed SPS 800×480.

### Ruled out (EVIDENCED)
- **iAP2** carries no display geometry (identification 0x1D01, CarPlayStartSession — none). `box/iap2d`.
- **AirPlay SETUP/RTSP** carries no dimensions — the box does not generate SPS/PPS; it receives the avcC
  (VideoConfig) from the iPhone's encoder and forwards it. `receiver/src/session.rs setup_phase2` (screen
  110 response = only `type` + `dataPort`).
- **The docs/carplay/02_SESSION_LIFECYCLE.md "iOS cache pin / requires forget" theory is DISPROVEN.** The box
  advertised 800×480 from `carplayd`; it was not an iOS cache artifact. (docs/carplay/02_SESSION_LIFECYCLE.md
  §"Video resolution" reasoned from the 1920×720 *struct default*, not the carplayd override.) The
  "forget" done on 2026-07-09 was unnecessary.
- No competing 800×480 literal existed anywhere else at the time of this sweep (2026-07-10, exhaustive):
  the only `800`/`480` / `0x320`/`0x1E0` were the `carplayd` display override (since removed) and a
  `hid.rs` unit-test constant (now in `touch_is_little_endian_xy` and `multi_report_matches_apple_fill_order` in
  `crates/vendor/receiver/src/hid.rs`). The sweep's "nowhere else" is a
  statement about the 2026-07-10 tree: features added since carry their own 800×480 (the ALT/cluster
  fallback dims in `info.rs` `build_info`).
  **Resolved (checked 2026-10-28):** the earlier "latent, not fixed" note about `uplink.rs::set_display` and a
  receiver `DISPLAY_WH` no longer applies: neither exists in `uplink.rs`. Touch scaling uses carplayd's own
  `DISPLAY_WH` static, set from the loaded `DeviceConfig`.

### The fix (deployed + validated)
Changed the `carplayd/src/main.rs` override to **1920×720**, cross-compiled (armv7-musl), deployed to
`/usr/sbin/carplayd` (old binary backed up `/usr/sbin/carplayd.res800bak`). *(That deploy was a manual
single-binary copy on the owner's bench unit: an incomplete install that predates Rule #1 and is not a
supported configuration. OCBM is installed or updated only as the whole set by the one installer; a unit
with hand-copied parts is INCOMPLETE and must not be distributed.)*

**On-hardware proof (2026-07-10):** a fresh session, *no iPhone "forget"*, produced:
```
[com.carlink.video:H264] Format updated from SPS/PPS — 1920×720
```
`session_healthy=1, phase=STREAMING`. The same iPhone that streamed 800×480 minutes earlier used
1920×720 on the next connection, from the changed `/info` alone. This matches the original-firmware
behavior: a changed advertised resolution is honored on the next connect, with no re-pairing.

### Why no forget is needed — the protocol model (see docs/carplay/03_SDK_GROUND_TRUTH.md)
`/info` is re-served on every control connection; a config pushed at SUBSCRIBE = a fresh session = `/info`
re-read. Resolution (`displays[].widthPixels/heightPixels`) is in the reconnect-consumed class, so a new
session adopts it. (A mid-session change would use the `updateDisplayPanels` `/command` — task #21/#5.)

*(The 2026-07 follow-up list is dropped: the YAML/VehicleConfig path landed and 1920×720 now
survives only as the app-less fallback in `base_device_config()`.)*

---

## Video — the alternate / cluster stream

<!-- absorbed: ../carplay/06_AV_PIPELINE.md -->

Ground truth for the CarPlay **instrument-cluster video** (second AirPlay screen stream). Evidence tags: **[E]** = evidenced (symbol / string / template / SDK constant), **[I]** = inferred.

Primary sources:
- Apple templates: `.../CarPlaySimulator.devicekitplugin/Contents/Resources/VehicleConfigs/Configs/{Standard,Widescreen} {Instrument Cluster,Navigation}.yaml`, `.../VehicleDataConfigs/Navigation/Navigation.vdc.json`.
- `CarPlaySDK.framework/Versions/A/CarPlaySDK` (arm64e) — sourced from SDK symbols/strings/templates.
- `CarPlaySimulator` binary (sender side).
- Receiver: then `ncm_carplayd/receiver_core/crates/receiver/src/{session.rs, info.rs, events.rs}` — that
  tree is now archived outside the repo and the LIVE copy is vendored
  in this repo at `crates/vendor/receiver/src/{session.rs, info.rs, events.rs}`. All `session.rs`/`info.rs`/
  `events.rs` anchors below were re-verified against the vendored copy on 2026-08-16 except those marked
  historical in §4.
- `../carplay/03_SDK_GROUND_TRUTH.md` §3/§4/§6, `../carplay/05_METADATA_AND_CONTROLS.md`.

---

### 0. What the alt/cluster video stream IS

**[E]** The cluster video is a **second AirPlay screen stream** — a distinct `(AirPlayStreamType, UUID, port)` triple SETUP alongside the main screen. In the templates it is `VideoStream.Alt1`, painted onto `DisplayPanel.Alt1` whose `displayProperties: [showsInstruments]`, and seeded with `initialURL: maps:/car/instrumentcluster/map`. It carries the Apple Maps **cluster map** (turn-by-turn map + instruction card) rendered by iOS/Maps and H.264/HEVC-encoded to the accessory.

Three things must not be conflated:

| Channel | What it is | Identity | Evidence |
|---|---|---|---|
| **Main screen** | The CarPlay app UI (springboard, apps) | `VideoStream.Main`, `DisplayPanel.Main`, display `type` **110**, screen stream **type 110** | `mainVideoStream`/`DisplayPanel.Main` in every YAML; `info.rs` `build_info` `type=110`; SDK `getPlatformLayer` @type 0x6e **[E]** |
| **Alt / cluster video** | Second screen = the Maps cluster map | `VideoStream.Alt1`, `DisplayPanel.Alt1 {showsInstruments}`, screen stream **type 111** | `altVideoStreams`/`altDisplayPanels` in cluster+nav YAMLs; SDK `getClusterLayer:` @type 0x6f **[E]** |
| **VDC nav telemetry** | Turn/route data over the Vehicle Data / CARP channel — *not video* | `carpConfig.carpIdentifier: Navigation`, `Navigation.vdc.json` (RouteStatus, Legs, Destination…) | `Navigation.yaml` `carpConfig`; `Navigation.vdc.json` **[E]** |

Template split: **Instrument Cluster** configs provide the alt video **without** the CARP nav channel; **Navigation** configs add `carpConfig` (the VDC nav-telemetry accessory) **on top of** the same alt video panel. "Cluster video" and "nav telemetry" are orthogonal; a car can have either or both. **[E]**

`ClusterDP.*` (speed/range/battery, `CommonStates.lua`) and TBT audio (the `turns` AirPlay mode) are *separate again* from the video — see docs/carplay/03_SDK_GROUND_TRUTH.md §6. **[E]**

---

### 1. Decisive protocol constants (all [E])

**AirPlay screen stream types** (from `ScreenStreamStart` dispatch, SDK `otool -tvV`):
- `0x6e` = **110 = MainScreen** → receiver calls selector **`getPlatformLayer`** (cfstring @0x3ee030).
- `0x6f` = **111 = AltScreen / cluster** → receiver calls selector **`getClusterLayer:`** (cfstring @0x3ee050); stop notification `STScreenStreamAltStopped` @0x3ee070.

**SETUP per-screen-stream keys** (resolved cfstrings inside `_AirPlayReceiverSessionScreen_Setup`):
- **`type`** (int64) — the stream type (110 or 111).
- **`uuid`** — the stream UUID (retained; matches log `screen stream for type: %u, uuid: %@ set up on port: %d`).
- **`latencyMs`** (int64, default **0x46 = 70**).

**changeModes / resource model** (from `_AirPlayReceiverSessionMakeModeStateFromDictionary` + `Modes changed:` log + events.rs shipped wire):
- Modes dict = `appStates[]{appStateID, entity, speechMode}` + `resources[]{resourceID, entity, permanentEntity}`.
- Live resource ownership entities logged: **`screen` (+ `permScreen`), `mainAudio` (+ `permMainAudio`), `speech`, `phone`, `turns`**.
- **resourceID 1 = MainScreen, resourceID 2 = MainAudio** (`events.rs::send_take_screen`, shipped). `transferType` **1 = Take, 2 = Untake**; `transferPriority` (500 = UserInitiated); `takeConstraint`/`borrowConstraint` (100 = Anytime); reason under `reasonStr`.
- **There is NO separate `resourceID` for the alt/cluster screen.** `MainScreen/MainAudio/MainHighAudio/Speech/Phone` are the only resource entities; `altScreen`/`AltScreen` appear **only** as a SETUP *feature* name and a *stream-type* name — never as a modes resource. **[E]**

**Command surface** (SDK exported symbols):
- `_AirPlayReceiverSessionChangeModes`, `_AirPlayReceiverSessionChangeResourceMode` (thin wrapper: validates a 1/2 selector then calls `ChangeModes`), `_AirPlayReceiverSessionRequestUI` (`requestUI`), `_AirPlayReceiverSessionStopUI` (`stopUI` / `changeUIContext`), `_AirPlayReceiverSessionCopyAltScreenURLs`, `_AirPlayReceiverSessionHasFeatureAltScreen`. **[E]**

**/info advertisement keys** (confirmed strings): `altScreenURLs`, `altScreenSuggestUIURLs`, `supportsAltScreen` (SETUP-feature bool, logged `AirPlay supportsAltScreen - %{bool}d`), `approvedClusterURLs`, `mapAppearance`/`enablesMapAppearance`, `initialVideoStreams`, `uiContextLastOnDisplayURLs`/`uiContextNowOnDisplayURLs`, `showsInstruments`. Cluster URL namespace: `maps:/car/instrumentcluster`, `maps:/car/instrumentcluster/map`, `maps:/car/instrumentcluster/instructioncard`. **[E]**

---

### 2. (a) SUBSCRIBE / ENABLEMENT CHAIN — ordered checklist

#### Step A — VehicleConfig (declarative, drives everything)  [E]
From the four cluster/nav YAMLs — the fields that turn the alt video on:
1. `displayPanelsConfig.altDisplayPanels[]` → one panel `displayPanelID: DisplayPanel.Alt1` with **`displayProperties: [showsInstruments]`**. This is the flag that makes it a *cluster* panel.
2. `videoStreamsConfig.altVideoStreams[]` → `videoStreamID: VideoStream.Alt1`, `pixelDimensions`, `viewAreas[]` (may be multiple candidate rects, e.g. widescreen offers 1920×720 / 800×480 / 1024×600), **`initialURL: maps:/car/instrumentcluster/map`**. Note: alt video stream has **no `hidConfig`** — it is display-only (no touch/knob input routed to it).
3. `accessoryConfig.enablesMapAppearance: true` — required capability for the cluster map to render.
4. (Navigation variants only) `carpConfig.carpIdentifier: Navigation` — adds the VDC nav-telemetry accessory; **not** required for the cluster video itself.

#### Step B — `/info` advertisement (accessory → iPhone)  [E]
The accessory must expose the superset:
5. A second **`displays[]`** entry for the cluster (built by `AirPlayAltScreenDictCreate` vs `MainScreenDictCreate`) — a display with a cluster role (`Cluster_Display`/`Secondary_Cluster_Display`) whose `uuid` matches a HID/`displayUUID`, plus its own `viewAreas`/`safeArea` (typically an inset safeArea, unlike the full-bleed main). Mirror in `displayPanels`.
6. **`altScreenURLs`** (and optionally `altScreenSuggestUIURLs`) listing the permitted cluster URLs (must include `maps:/car/instrumentcluster/map`). iOS reads these via `AirPlayReceiverSessionCopyAltScreenURLs`.
7. `enablesMapAppearance`/`mapAppearance` capability advertised.
8. The alt-screen feature bit in the `features`/`extendedFeatures` superset so it can survive the SETUP intersection.

#### Step C — SETUP feature-intersection gate  [E]
9. The SETUP **request** `features:[…]` from iOS is intersected with the accessory's advertised set; `AirPlayCopyAccessoryEnabledFeatures` = the live set. The **`altScreen`** feature must survive this intersection, logged `### Alt Screen supported: %s` / `supportsAltScreen - %{bool}d`. Advertising alone is insufficient — it must survive the intersection (docs/carplay/03_SDK_GROUND_TRUTH.md §3).

#### Step D — SETUP the second screen stream  [E]
10. Once `altScreen` is live, iOS issues a screen-stream SETUP whose `streams[]` entry carries **`type: 111`** (AltScreen) + a fresh **`uuid`** + `latencyMs`. Receiver allocates a data port and answers (same shape as the main type-110 screen SETUP).
11. On stream start, the receiver's `ScreenStreamStart` sees type 111 and binds the frames to the **`getClusterLayer:`** layer (vs `getPlatformLayer` for 110). Log: `screen stream for type: 111, uuid: … set up on port: …`.

#### Step E — Trigger to actually encode cluster video  [I/E]
12. **[I]** iOS begins encoding the cluster once there is cluster content to present on the `showsInstruments` display — i.e. Maps presents a cluster URL. `initialURL`/`initialVideoStreams` seed the first URL (`maps:/car/instrumentcluster/map`); thereafter presentation is driven by `requestUI`(cluster URL) / the Maps app being active. The type-111 stream carries frames only while a cluster URL is presented on that display.

---

### 3. (b) LIVE ENABLE / DISABLE — exact values

**The cluster is NOT toggled by a take/untake of a dedicated modes resource**; there is no alt-screen `resourceID` (see §1). resourceID 1 (MainScreen) take/untake controls **main-app foregrounding**, not the cluster. Two mechanisms gate the cluster at runtime, with no reconnect:

#### Mechanism 1 — present / dismiss the cluster content (primary)  [E]
The CarPlay Simulator's content picker uses **`showUI`/`stopUI`, keyed by `params["uuid"]`**, not
`requestUI` and not `streamID` (`events.rs` `send_show_ui`/`send_stop_ui`; confirmed
2026-07-30 by disassembling `_AirPlayReceiverSessionShowUI`/`_AirPlayReceiverSessionStopUI`; corrected
2026-08-01 from `requestUI`/`stopUI`).
- **Show:** `showUI` with the cluster stream's uuid (+ optional url) → `AirPlayReceiverSessionShowUI`. Wire: `{ type: "showUI", params: { uuid: <cluster stream uuid>, url: "maps:/car/instrumentcluster/map" } }`. `uuid` is REQUIRED; `url` optional. The URL must be in the advertised `altScreenURLs`/`approvedClusterURLs` allowlist or it is rejected. **[E]**
- **Hide:** `stopUI` → `AirPlayReceiverSessionStopUI` → `{ type: "stopUI", params: { uuid: <cluster stream uuid> } }` (no url — a url here is ignored). **[E]**
- `suggestUI` is the softer variant (`altScreenSuggestUIURLs`).
- `requestUI` still exists in `events.rs` as **`send_request_ui()`** — the no-URL, no-uuid "bring our UI forward" nudge emitted after RECORD, wire `{type:"requestUI", params:{}}` — but it is NOT what the Simulator's content picker sends for cluster content.
  (The URL-addressed `send_request_ui_url`/`send_stop_ui_url` pair was deleted in a dead-code sweep;
  today's only cluster-addressed emitters are `send_show_ui` and `send_stop_ui`.)

#### Mechanism 2 — SETUP / partial-TEARDOWN the type-111 stream  [E]
- Because iOS SETUPs the alt screen as its own `streams[]` entry, the stream can be torn down independently via a **partial TEARDOWN** (a TEARDOWN whose body carries a `streams` array → tears only those streams, session stays alive — `session.rs::teardown`, the `streams`-array branch) and re-SETUP later. This is the hard on/off of the video pipe itself. Receiver `STScreenStreamAltStopped` marks the stop.

#### On `changeResourceMode` / `changeModes` and the cluster
- `AirPlayReceiverSessionChangeResourceMode(session, selector∈{1,2}, resourceID, …)` → builds a one-resource modes dict and calls `ChangeModes`. Valid **only** for resourceIDs 1 (MainScreen) / 2 (MainAudio) / speech / phone. **You cannot Take/Untake "the cluster" this way — no such resourceID exists.** Use Mechanism 1/2. **[E]**
- Shipped Take template (for reference, MAIN screen focus): `{type:"changeModes", params:{ resources:[{ resourceID:1, transferType:1, transferPriority:500, takeConstraint:100, borrowConstraint:100 }], reasonStr:"video focus" }}` (`events.rs::send_take_screen`). The cluster relies on this main-screen focus being held (see §5), but toggling it is done via showUI/stopUI (§3 Mechanism 1).

---

### 4. (c) What the box (`receiver_core`) must ADD to negotiate + forward a 2nd screen

> **STATUS: SHIPPED.** The list below is the original build plan, kept as the record. The type-111
> cluster path is built and validated: the SETUP arm, the second screen socket, the `displays[]` cluster
> entry with `altScreenURLs`, and the host-side per-lane decode all exist; the box forward is gated
> behind `events::nav_forward()` (default-OFF). The `ncm_carplayd` line numbers in §4 are historical.
> Full account: [../ops/06_CORRECTIONS_LEDGER.md](../ops/06_CORRECTIONS_LEDGER.md) `R-23-2`.

Before this work the receiver was a **single flat main display** (`info.rs` had one `displays[]` type-110 entry; `session.rs` `setup_phase2` handled screen type **110** + audio 100/101/102 only; type-111 hit the `_ => … not yet handled` arm). To carry the cluster:

1. **`/info` (info.rs):**
   - Add a **second `displays[]` entry** with a cluster role and a distinct `uuid` (+ matching HID `displayUUID`), its own `viewAreas`/`safeArea` (inset), and appropriate feature bits (display-only, no touch needed).
   - Add **`altScreenURLs`** (incl. `maps:/car/instrumentcluster/map`) and advertise `enablesMapAppearance`/`mapAppearance`.
   - Add the **`altScreen`** feature bit to the advertised `features`/`extendedFeatures` superset. (the then-current `info.rs` *deliberately* kept `altScreen` OUT of the negotiated echo because ncm is single-display — that guard must be lifted and the type-111 path built first.)

2. **SETUP negotiation (session.rs `setup_phase2`):**
   - Handle `streams[]` entry `type == 111`: open a **second screen data socket** (TCP listener, same as the 110 leg in `setup_phase2`), spawn a **second screen receive/decode loop**, and echo `{type:111, dataPort, …}`.
   - Keep the `uuid` from the SETUP so frames on that stream are tagged as cluster vs main.
   - Support **partial TEARDOWN** of just the 111 stream (the partial-teardown path already existed in `session.rs::teardown` — extend it to close the alt screen loop).

3. **SETUP-phase1 feature echo (`session.rs` phase-1 SETUP):** include `altScreen` (and `viewAreas`) in the negotiated features **only** once 1+2 exist — otherwise iOS may SETUP a 111 stream the receiver can't service.

4. **Forwarding (forward.rs / IPC):** route the type-111 decoded frames to a **second sink** (a second IPC video port / a "cluster" surface) distinct from the main-screen sink, so the head unit can paint the cluster display separately.

5. **Live control (events.rs):** add `requestUI{url:"maps:/car/instrumentcluster/map"}` and `stopUI` emitters to present/dismiss the cluster on demand (mirrors existing `send_take_screen`/`requestUI` helpers). The box only *emits* these; whether/when to present or dismiss is the app's decision (docs/carplay/04_CAPABILITIES_AND_CONFIG.md).

---

### 5. (d) Runtime KEEP-ALIVE / focus requirements

- **`enablesMapAppearance` capability** must be present and negotiated — without the map-appearance capability iOS will not render the cluster map into the type-111 stream. **[E]** (`enablesMapAppearance` template flag; `mapAppearance`/`mapAppearanceModes`/`SessionClusterMapAppearanceView` in the simulator.)
- **Main-screen focus held.** The cluster is secondary to the CarPlay session; the accessory must hold the **MainScreen resource** (changeModes Take resourceID 1) so iOS keeps an app/Maps foregrounded and producing cluster content. If the receiver *untakes* the screen, iOS stops encoding (this exact regression is documented in `events.rs::send_take_screen`'s doc comment, for the main stream). **[E]**
- **URL presented.** The type-111 stream only carries frames while a cluster URL from the `altScreenURLs`/`approvedClusterURLs` allowlist is presented (`initialURL`/`requestUI`); `stopUI` blanks it. **[E/I]**
- **AirPlay keep-alive.** Same session keep-alive as the main stream (`keepAlive{SendStatsAsBody,LowPower}` `/info` keys, event-channel liveness). `forceKeyFrame` is available per-stream to recover a decoder. **[E]** (docs/carplay/03_SDK_GROUND_TRUTH.md §3; events.rs ForceKeyFrame.)
- **Data staleness.** Receiver stamps last-A/V activity into ONE session-wide `activity: Arc<AtomicU64>` (the `activity` field of the session struct in `crates/vendor/receiver/src/session.rs`) that is cloned into every stream thread, the alt loop included (`spawn_screen(… 9005 …, self.activity.clone())`, `session.rs` `setup_phase2`), while per-stream liveness rides its own `stream_flag`. The stamp is session-wide, not per-stream, so the requirement that the alt loop feed the same liveness is met: the idle watchdog sees cluster traffic (verified 2026-08-16).

---

### Appendix — evidence index
- Stream types 110/111 + selectors: `otool -tvV CarPlaySDK` `ScreenStreamStart` @0x1d04c/0x1d08c → cfstrings `getPlatformLayer`(0x3ee030)/`getClusterLayer:`(0x3ee050)/`STScreenStreamAltStopped`(0x3ee070).
- SETUP keys `type`/`uuid`/`latencyMs`: `_AirPlayReceiverSessionScreen_Setup` @0x12cdc, cfstrings 0x31ae43/0x319525/0x3213e2.
- Modes struct: `_AirPlayReceiverSessionMakeModeStateFromDictionary` cfstrings `appStates/appStateID/entity/speechMode/resources/resourceID/permanentEntity`; `Modes changed:` log string.
- resourceID 1/2 + transferType 1/2: `crates/vendor/receiver/src/events.rs::send_take_screen` (shipped wire).
- ChangeResourceMode→ChangeModes: `_AirPlayReceiverSessionChangeResourceMode` @0xb618 tail-calls `_AirPlayReceiverSessionChangeModes`.
- /info + capability strings: `strings CarPlaySDK`/`CarPlaySimulator` → `altScreenURLs`, `altScreenSuggestUIURLs`, `supportsAltScreen`, `approvedClusterURLs`, `enablesMapAppearance`, `maps:/car/instrumentcluster{,/map,/instructioncard}`.
- Templates: `Standard/Widescreen Instrument Cluster.yaml`, `Standard/Widescreen Navigation.yaml`, `Navigation.vdc.json`.
- Receiver gaps (HISTORICAL — old `ncm_carplayd` line numbers; the gaps themselves are CLOSED, see the §4
  STATUS block). Current anchors, `crates/vendor/receiver/src/`: `session.rs::setup_phase2`, its
  type-111 arm (`spawn_screen(… 9005 …)`) and the partial-TEARDOWN branch (`session.rs::teardown`);
  `info.rs::build_info` main type-110 display, alt type-111 entry and `altScreenURLs`;
  `events.rs::send_take_screen`, `send_show_ui`/`send_stop_ui`, `nav_forward()`.

---

### ADDENDUM 2026-07-12 — VERIFIED trigger (corrects the [I] inference above)

The body above inferred the cluster trigger was `requestUI{url:"maps:/car/instrumentcluster/map"}`
and that there is no dedicated altScreen focus. A cross-source trace (old Carlinkit firmware + live
wired [CAP], `ncm_carplayd/docs/14_WIRED_CARPLAY_PROTOCOL.md` §4.3 & §8.1, archived outside the repo)
corrects this:

- **The old firmware's "two nav commands"** = adapter Command `0x08` opcodes **508
  `RequestNaviScreenFocus`** (START) / **509 `ReleaseNaviScreenFocus`** (STOP). Live-verified
  2026-06-13: 508 → iPhone spins up its 2nd encoder and streams cluster video; 509 → it stops within
  ~seconds; main video keeps flowing. (Main-screen pair for contrast = 500/501 RequestVideoFocus.)
- Those are **USB-adapter** opcodes. `ocbm` IS the AirPlay receiver, so it does not send 508;
  it emits the AirPlay operations 508 maps to. VERIFIED wired handshake order (docs/carplay/04_CAPABILITIES_AND_CONFIG.md [CAP]):
  `SETUP type:111 → Modes: screen accessory → RequestNaviScreenFocus → SETUP type:110 → RequestVideoFocus
  → Modes: screen controller, mainAudio accessory`.
- **Implications for OCBM:**
  1. **Advertising `altScreen`** (2nd `displays[]` type-111 entry + `enabledFeatures:[altScreen]`)
     makes iOS AUTO-SETUP the type-111 stream. The offer is the trigger; there is no separate
     "create the stream" command. (Genuine CCPA also echoes `viewAreas`; OCBM holds that until /info
     carries the backing viewArea structures.)
  2. The screen **focus** is a `changeModes` screen **Take** — exactly `events::send_take_screen()`
     (resourceID 1), already issued after RECORD.
  3. `requestUI(maps:/car/instrumentcluster/map)` is a **complementary content step** (foreground
     Maps' cluster view into the 111 stream; URL must be in advertised `altScreenURLs`), NOT the
     encoder gate. Kept as a content nudge.
- **Open item:** the capture shows RequestNaviScreenFocus as a screen-focus DISTINCT from
  RequestVideoFocus, but the 320.17 SDK only defines one screen resourceID (mainScreen=1); a dedicated
  altScreen resourceID is net-new (later SDK, not in source). If type-111 sets up but sends no frames,
  the missing piece is that distinct alt focus — experiment with resourceID candidates then.
- **Evidence:** old firmware host app (legacy `carlink_macOS`, outside the repo) `carlink_macOS/Protocol/{MessageTypes.swift:436-443
  (`aaRequestNaviScreen = 508` / `aaReleaseNaviScreen = 509` at :442-443), AdapterProtocol.swift:174-201}`
  (the OLD-firmware companion app — NOT this repo's `host/MacHost/carlink_macOS`);
  `$OCBM_CARPLAY_SDK/MAP/tbox_map/libSdCarplay.md:150` (changeModes altScreen dimension);
  `ncm_carplayd/docs/14` §4.3, §8.1.

#### VALIDATED 2026-07-12 — end-to-end, live session
Deployed (carplayd `180e796d`) + fixed host YAML generator + session reset. *(The carplayd deploy was a
manual single-binary copy on the owner's bench unit: an incomplete install that predates Rule #1 and is
not a supported configuration; a unit with hand-copied parts is INCOMPLETE and must not be distributed.)*
Live box log:
```
[carplayd] cfg: /tmp/carplay_cfg.yaml (1711 B) → 1280×720@30 hevc=true dpad=true
[session] SETUP phase2 ALT screen(111) scid=… → dataPort 49454 (→ :9005)
[session] SETUP phase2 screen(110) …        [session] SETUP phase2 audio(100) …
[screen] iPhone connected … forwarding video → 127.0.0.1:9005   [screen] carlink :9005 connected
```
Host log: `[alt] hvcC parsed: VPS 24B, SPS 42B, PPS 7B` (cluster stream is **HEVC**); `A/V decrypt —
video fail=0` throughout (main session NOT torn down); floating "Nav / Alt Video" window opened and
stayed up (sustained alt frames). **Confirmed: advertising `altScreen` alone makes iOS auto-SETUP the
type-111 stream (111 before 110, matching the [CAP] capture); no explicit start command is needed.** The
dedicated alt decoder and isolated floating window behave as specified.

---

## Video — multi-stream, view areas, dynamic resize

<!-- absorbed: ../carplay/06_AV_PIPELINE.md -->

Status: **IMPLEMENTED for the main-screen second view area and runtime switching (box + macOS Settings arm, device-proven 2026-09-05 / 2026-09-09); REFERENCE ONLY for the type-112 third stream.** Grounded in WWDC 2019-252 & 2023-10150 + the local Xcode 27 CarPlay
Simulator (`CarPlaySimulator.devicekitplugin`, BuildVersion 456) + the CarPlaySDK protocol reference notes and the wired
CPC200-CCPA session capture (`ncm_carplayd/research/**`, that tree archived outside the repo). Labels: [CAP] wire-verified · [SIM] in the local
Simulator · [SDK] SDK-symbol reference · [I] inferred.

- **Box:** runtime view-area switching is implemented (`events::switch_view_area` answers an inbound
  `requestViewArea` with `updateViewArea`), armed from the macOS Settings arm (`ViewArea2Rule`,
  ControlServer `viewarea`). The Dock-button resize is device-proven (see "Bench lever" below).
- **macOS host:** parses and logs the in-band view-area rect and exposes it through ControlServer
  `get viewarea` (`OCBMAVDecrypt.swift` `ScreenGeometry`). No code was found that applies it to rendering
  (**UNVERIFIED** beyond that search).
- **Android host:** the other consumer to design for.
- **3rd stream (type 112):** documented with its implementation cost + teardown risk.

### 1. How many video streams (the "three streams" clarified)
- Stream/display discriminator on the wire = the integer **`type`** on both the `/info` `displays[]`
  entry and the RTSP SETUP: **110 = main console**, **111 = instrument cluster #1** (`showsInstruments`),
  **112 = instrument cluster #2** (`DisplayPanel.Alt2`/`VideoStream.Alt2`). [SDK]/[SIM]
- The Simulator states: **"CarPlay supports up to two Instrument Clusters."** The max is
  **3 video streams = main + 2 clusters.** [SIM]
- **The "instruction card" is NOT a third stream** — it is a **content type** a cluster can display:
  `maps:/car/instrumentcluster/instructioncard` vs `maps:/car/instrumentcluster/map` (Simulator content
  labels "Instrument Cluster Map" / "Instrument Cluster Instruction Card", `setAllowedContentTypes:`,
  constraint "Only one cluster UI stream should display a map"). WWDC's "map + card in two parallel
  streams" = using BOTH clusters (111 map + 112 card) to show them simultaneously. [SIM]
- Type 112 is **[SDK]/[SIM] only — never observed on the CCPA wire**
  (`ncm_carplayd/research/ios27_sdk_inventory/10_video.md:207`; the genuine box ran 110+111).
  Advertising a 3rd display is the HIGHEST teardown risk (incomplete display dict →
  RECORD `-17483`); validate against a hand-authored 2-cluster Simulator config first.

### 2. Static multiple view areas per stream

> **`viewArea` and `safeArea` are different keys that solve different problems. Do not conflate them**
> (owner directive, 2026-09-05; they are nested keys with adjacent names). **Apple defines both in
> WWDC 2019-252**, in this order, before it introduces resizing
> (`reference/wwdc_transcripts/wwdc2019-252.txt`):
>
> > "some car displays are fitted with pieces of trim that may obscure parts of the CarPlay user
> > interface" (:11) — "First, your system defines a view area." (:13) — "A view area can also contain
> > a safe area. The safe area is also a rectangular area and **must be a subset of the view area**.
> > The safe area represents the portion of the display that will contain interactive content."
> > (:15-17) — "Displays themselves may be non-rectangular or portions of the display may be occluded
> > by other elements. With iOS 13, CarPlay can use safe areas to better support non-rectangular
> > shaped displays. … The view area rectangle in this case would be made up of the **widest and
> > tallest points** of the display. Then a safe area rectangle will be declared for the part of the
> > display where a CarPlay UI is guaranteed to be visible and interactable." (:21-26)
>
> Apple's own worked example is the instrument cluster (:50-57): behind two virtual tachometers the
> VIEW area is the whole rectangle between and behind them, and the SAFE area is the strip between
> them where nothing is occluded. For content inside a round tachometer, the view area is the square
> bounding the circle and the safe area is the rectangle inscribed within it. Resizing is then
> introduced as a SEPARATE capability built on the first (:62, :70-71): "the size of the CarPlay UI
> can change on the fly at the user's request by declaring multiple view areas for that display …
> declare the first view area for the widest configuration and include a safe area as discussed
> earlier" — i.e. multiple view areas, each carrying its own safe area.
>
> | | **`viewArea`** | **`safeArea`** |
> |---|---|---|
> | Answers | WHERE on the panel CarPlay draws at all | WHERE INSIDE that, interactive UI must stay |
> | Shape | origin + size — a sub-rect of the display | inset box within the view area |
> | Problem it solves | CarPlay occupying part of a larger panel — shrink/collapse or enlarge/extend into a defined region | a **non-rectangular or partly occluded physical display** — rounded corners, curved edges, a bezel intrusion. CarPlay shifts its elements inward to keep them reachable and visible |
> | Runtime | switchable mid-session (§3) — this is the resize feature | static for a given view area |
> | Cardinality | a LIST; each entry is a selectable layout | exactly one, NESTED INSIDE each view area |
>
> Every view area carries its own safe area: changing the view area changes the safe area, because a
> smaller region of the same physical panel has different occluded edges. Video always fills the whole
> view area; the safe area constrains UI placement only, never the picture.
>
> The safe area is ONE of two mechanisms for non-rectangular panels, and they are **mutually
> exclusive per display**: `cornerMasks` (per-corner opaque bitmaps) is the other, and declaring both
> hard-fails the iPhone's validator (see "Mutual exclusion — REAL and per-display" below). A safe
> area insets a rectangle; corner masks paint over shaped corners. Pick per display.

- `displays[].viewAreas[]` is a LIST; multiple entries = selectable layouts (e.g. wide full-screen +
  narrow split-screen), each with its own `safeArea`. Identified by **array index** (no `viewAreaID`
  on the wire). [CAP]/[SIM]
- Sibling keys on the display: **`initialViewArea`** (starting index) and **`adjacentViewAreas`** (array
  of indices you may transition to; `[]` = no runtime switching). The genuine box sent one area,
  `initialViewArea:0`, `adjacentViewAreas:[]`. [CAP]
- **The three per-area flags and `drawUIOutsideSafeArea` are emitted ONLY for a type-110 (main)
  screen dict** — `_AirPlayScreenDictSetViewAreas` gates them on `cmp x8, 0x6e` (@0x273cc0/0x273da8),
  so Apple's own SDK never sends them for a cluster display. Settled 2026-09-05 [SDK]: Apple does not
  express cluster multi-area declaration.
- Per-view-area keys: `originXPixels/originYPixels/widthPixels/heightPixels`, **`viewAreaTransitionControl`**
  (bool — participates in animated resize), **`viewAreaStatusBarEdge`** (int; **0 = Auto, 1 = Bottom,
  2 = Driver**, settled 2026-09-05 from the Simulator's `CarPlayConfigs.StatusBarEdge` rawValue
  getter @0x26eca8 and its identity `airPlayValue` @0x2eab4; GM's CT5 sends 2 on both areas,
  `CPDisplay.java:149`) — which edge the CarPlay
  status bar pins to for this area; 2023 status-bar override), and the nested `safeArea`. [CAP]
- Simulator ships multi-area templates (`Widescreen Instrument Cluster.yaml` main=2 areas, cluster=3;
  `Portrait.yaml` main=2). ncm currently emits a single-element array only. [SIM]
- Status: `info.rs::view_areas()` now emits a second MAIN area when the pushed YAML carries `viewAreas[1]`
  (`vehicle_config.rs::second_main_view_area`), with `initialViewArea` and a derived `adjacentViewAreas`; cluster
  displays still emit one area. Risk remains if an index is out of range, a value is odd, or a safeArea exceeds
  the panel (see the bench-lever record below).
- `/info` display extras (`viewAreaStatusBarEdge`, `widthPhysical`/`heightPhysical`): key mapping,
  validation and refusal logs in `04_CAPABILITIES_AND_CONFIG.md` §3 `physicalDimensions`, §5 `statusBarEdge`.
  carplayd logs one line per control connection: `[carplayd] session=<n> /info display extras: main
  viewAreaStatusBarEdge=<e> [area[1]=<e>] main physical=<w>x<h> mm [alt physical=<w>x<h> mm (alt
  viewAreaStatusBarEdge not emitted)]` (`area[1]` only with two main areas, `alt` only with the alt display declared).

  Device: C2Air V821B, wireless CarPlay, iPhone19,2 iOS 27.3, 2000×720 main panel. Emitted = the
  non-`[backfill]` `/info display extras` line of each box log. Box logs and frame captures are not archived in the repo.

  | Pushed | Box log:line | Emitted | Phone layout |
  |---|---|---|---|
  | `bottom`, LHD | `box-20261207-221217.log:1174` | `viewAreaStatusBarEdge=1` | dock/status bar along the bottom edge (frame capture) |
  | `driver`, `rightHandDrive: true` | `box-20261207-221421.log:1364` | `viewAreaStatusBarEdge=2` | right edge (frame capture) |
  | `auto`, LHD | `box-20261207-221729.log:1748` | `viewAreaStatusBarEdge=0` | left edge (frame capture) |
  | `driver` LHD, `bottom` RHD, `auto` RHD | `-221319.log:1272`, `-221524.log:1505`, `-221627.log:1539` | `2`, `1`, `0` | not inspected |
  | `physicalDimensions` 150×54 mm, 300×108 mm | `-221831.log:1861`, `-221933.log:1902` | `main physical=150x54 mm`, `300x108 mm` | session streamed (`HEVC format ready — 2000×720`), no lockout card (frame capture); layout not inspected |

  Effect of non-zero `widthPhysical`/`heightPhysical` on the phone's rendering: unverified.

### 3. Dynamic resizing / runtime view-area switching (DOCUMENT-ONLY here; for the Android port)
> **Direction (corrected 2026-09-05):** `requestViewArea` and `updateViewArea` are different messages
> travelling in OPPOSITE directions; `AirPlayReceiverSessionViewAreaUpdate` does not emit
> `kAirPlayCommand_RequestViewArea` and does not carry a rect. `05_METADATA_AND_CONTROLS.md` §1.1 agrees.

- **Request (iPhone → accessory):** `/command` **`requestViewArea`** — "the user asked to switch
  display X to view area N". iPhone side: `carEndpoint_RequestViewArea(FigEndpointExtendedRef,
  CFStringRef displayUUID, CFIndex viewAreaIndex)` logging `requested viewArea %d for display %@`
  (`reference/ios27_extract/mined/AirPlaySender.strings.txt:11259-11262`). The Simulator, acting as the
  accessory, RECEIVES it: `kAirPlayCommand_RequestViewArea received` → `Transitioning from %u to %ld`
  (CarPlaySimulator strings 3890-3892). [SDK]/[SIM]
- **Update (accessory → iPhone):** `OSStatus AirPlayReceiverSessionViewAreaUpdate(session,
  CFStringRef displayUUID, uint32, uint32, uint32, const uint32 *, completion, ctx)` emits the
  `/command` **`updateViewArea`**, whose keys are `viewAreaIndex`, `animationDurationMillis` and
  `adjacentViewAreas` — an INDEX and a duration, **not** a rect. **Argument order settled
  2026-09-05** from the unstripped `CarPlaySDK.framework` (@0x273258-0x2732d4), replacing the
  earlier `[I]`: `AirPlayReceiverSessionViewAreaUpdate(session, uuid, animationDurationMillis,
  viewAreaIndex, adjacentCount, adjacentArray, completion, ctx)` — arg3 → `animationDurationMillis`,
  arg4 → `viewAreaIndex`, arg5 is the loop count over arg6, appended as `adjacentViewAreas`.
  **The display key in `params` is `uuid`, NOT `displayUUID`** (cfstr @0x3eb470, the same key
  `setNightMode` / `setLimitedUI` / `hidSendReport` use; the `displayUUID` string nearby belongs to
  the HID dictionary). Inbound `requestViewArea` carries `uuid` + `viewAreaIndex` likewise.
  Corroborated by CINEMO's own log line `UpdateViewArea(uuid: %s, duration: %ums, area id %u)`.

  **`animationDurationMillis` DEVICE-PROVEN 2026-09-09** (wired CarPlay, 1920x1080 panel with a
  second view area). Before this the field was only sent at a hardcoded 3000 ms (measured
  2.978/2.988 s, honoured literally). Swept from the app via the `view_area_anim_ms` config key:
  - **10 ms — instant.** The switch between the two view areas is a flicker; no perceptible
    animation.
  - **10000 ms — takes the full 10 s.** iOS honours it end to end.
  - **No floor and no cap in 10 ms – 10 s.** The value is used literally at both extremes; iOS does
    not clamp a short duration to a minimum.
  - **The duration is the ANIMATION ENVELOPE, not the geometry change.** At 10000 ms the UI reaches
    the target resolution at roughly the 5 s mark, then holds that geometry showing CarPlay's own
    transition blur until the declared duration expires. The geometry settles before
    `animationDurationMillis` elapses; the remainder is presentation. Normal behaviour, not a stall.
  - INFERRED, not tested: with a LARGER delta between the two areas the stretch would likely
    occupy more of the envelope. Only a near-square pair of rects was swept; a large aspect/size
    change has not been.

  The accessory fully controls the pacing of a Dock resize and can make it instant; 3000 ms only
  matches Apple's Simulator.

  **Shipped range is 1000–10000 ms (owner, 2026-09-09) — a PRODUCT limit, not a protocol one.** iOS
  has no floor; 10 ms works. The app omits sub-second values because they read as abrupt in a vehicle.
  The clamp is OCBM's, in `levers::VIEW_AREA_ANIM_MS_RANGE` and in the app's emitter + `clampInPlace`.
  The DEFAULT remains 3000 (absent key).
  iPhone handler:
  `carEndpoint_updateViewArea` logging `viewAreaUpdate for display %@: viewArea %d adjacentViewAreas
  %@ animationDurationMillis %d` (AirPlaySender 10767-10772); CarKit `CARSession
  -_sessionUpdatesQueue_handleViewAreaChangeWithPayload:`. The accessory may emit this on its own
  (native trigger) or in answer to a `requestViewArea`. [SDK] (the three `uint32` ordering is [I] —
  the symbol is stripped.)
- **During the animation (iPhone → accessory): the rect rides IN-BAND on the screen stream, in the
  128-byte `AirPlayScreenHeader` of every opcode-1 (VideoConfig) record.** Not a `/command`, not
  RTSP, not RCS. Settled 2026-09-05 by disassembling `CarPlaySDK.framework`; the binary is **not**
  stripped (`nm` lists `_ScreenStreamSetViewArea` @0x1ca30, `_AirPlayReceiverSessionViewAreaUpdate`
  @0x2731fc), so this is read from the code, not inferred.

  `_AirPlayReceiverSessionScreen_ProcessFrames` @0x1300c-0x13070 branches on `hdr[4] == 1`, builds a
  0x38-byte record from the header floats and hands it to `__…ConfigStreamQueue` @0x27b370, which
  calls `ScreenStreamSetWidthHeight(...)` then `ScreenStreamSetViewArea(...)`. Header layout:

  | offset | type | meaning |
  |---|---|---|
  | `+0x10` / `+0x14` | f32, f32 | coded width, height (R14G17 `AirPlayReceiverSessionScreen.c:549` params[1]) |
  | `+0x20` / `+0x24` | f32, f32 | view-area **originX, originY** |
  | `+0x28` / `+0x2c` | f32, f32 | view-area **width, height** |

  **Signature:** `void ScreenStreamSetViewArea(ScreenStreamRef, width, height, originX,
  originY)` — @0x1ca90-0x1cae8 boxes arg2→`width`, arg3→`height`, arg4→`originX`, arg5→`originY`
  before invoking the delegate `handleViewAreaDimensionsChanged:toRect:`. It is not `(x, y, w, h)`
  (an earlier revision had both the order and the first pair wrong). WWDC 2019-252 :76-77 agrees on
  intent: "CarPlay is telling the native system the size of the encoded image in the H.264 frame".

  **Consequence for OCBM.** The box already forwards the WHOLE 128-byte header: the SEAV frame is
  `[hdr 128B][body]` (`docs/ocbm/00_PROTOCOL.md`), and the header is also the AEAD AAD
  (`OCBM/OCBMAVDecrypt.swift`), so the host always has it. `session.rs` `forward_screen` reads
  only `body_size` and `opcode` and forwards the rest verbatim. **The view-area rect already reaches
  the app.** The macOS host reads it (`OCBMAVDecrypt.swift` `ScreenGeometry`, logged and exposed via
  ControlServer `get viewarea`). Since macOS app build 26 it is applied: a view area that is a sub-rect of
  the coded frame sets the window to the view area's aspect (`ScreenGeometry.onChange` →
  `MainWindowController.applyResolution`), scales the coded frame so the view area fills the view and maps
  touch into the coded frame (`ViewAreaCrop`, `App/UltraPresentation.swift`; `CarPlayView`); excluded: the
  app's own declared second main area and Android Auto. No new OCBM opcode, relay route or box-side change.
  Device result (C2Air overlay `20261209T1151Z`, macOS app build 26, iPhone19,2 iOS 27.3, wireless; Ultra lever
  set, `themegeometry` off, no second area armed): coded 1920×1080, phone-reported view area 1920×720@0,0,
  crop active (`get session` `ultraPresentation.mainCrop`). With `themegeometry` on: coded 1920×720, view area
  full frame, no crop. Theme geometry: ../host/00_MACOS_HOST_APP.md CarPlay Ultra presentation.

  Apple's receiver tolerates BOTH candidate iOS behaviours; OCBM hosts must too:
  `_ScreenStreamSetSampleEntryAtom` @0x282098 `memcmp`s a new avcC/hvc1 against the stored one —
  identical ⇒ no-op (constant coded size, moving crop); different ⇒ `_ScreenStreamProcessData`
  @0x282314 runs `VTDecompressionSessionCanAcceptFormatDescription`, else Invalidate + Create, all
  in line with **no TEARDOWN**. This is why the session survives a resize.
  **STILL OPEN:** which one iOS actually does. CINEMO's `InsertViewArea crop:%u,%u,%u,%u
  aspect:%u,%u` favours constant-size-with-crop, but that is CINEMO's CHOICE of downstream
  representation, not an observation of iOS. The first capture answers it: log `hdr[0x10..0x30]`
  plus the SPS dimensions of every opcode-1 across one animation. [SDK]
- **Bench lever, 2026-09-05 — what is device-proven and what broke.** `CARPLAY_VIEWAREA2=WxH@X,Y[:initial]`
  (or `/tmp/carplay_viewarea2`; `info.rs::ViewArea2`) declares a second MAIN area with
  `viewAreaTransitionControl: true` on both, `initialViewArea` = 1 only with `:initial`, and
  `adjacentViewAreas` DERIVED as "the other index". Unset ⇒ the byte-pinned single-area default.
  **APP-DRIVEN since later the same day (2026-09-05):** the pushed YAML's
  `mainVideoStream.viewAreas[1].viewArea` (+ our `initial: true` extension key) is the source
  (`vehicle_config.rs::second_main_view_area` → `DeviceConfig::main_view_area_2`); the lever is
  consulted ONLY when NO host config is in force (`DeviceConfig::host_configured` false — absent or
  rejected config), and a config rect that fails containment declares one area rather than falling
  through to the lever. With a host config in force the lever is ignored and carplayd logs
  `CARPLAY_VIEWAREA2 bench lever … IGNORED` (owner decision D3, 2026-10-19; before that the lever was
  read whenever the pushed config carried no second area). With the app connected, arm a rect with the
  ControlServer's `viewarea arm` + `save`; `:initial` has no app equivalent and is app-less only. Host: `VehicleConfigModel.viewArea2*`
  (App/SettingsWindow.swift) + `ViewArea2Rule` (App/VehicleConfig.swift). Every rule below holds for both sources.
  - **What `ViewArea2Rule` enforces, in severity order** (the `385 * 0.65 * scale` formula is not
    the floor: it is refuted below and is not in the code): (1) containment, (2) ALL FOUR values
    EVEN, (3) positive dimensions — each a session TEARDOWN — then (4) the PRODUCT FLOOR
    (800x480 landscape / 480x800 portrait, owner decision, see the bullets below), a lockout the
    session survives. The verdict names the failing value and quotes the bound for the typed
    orientation. iOS reports none of the four at declaration time, so the app validates up front;
    the box re-checks containment only.
  - GOOD (`box-20260905-033634.log`, 2400x960, wireless): `1600x960@800,0` — iOS negotiated
    `viewAreas`, rendered the Dock button, sent `requestViewArea` per press, and the box's
    `updateViewArea` answer moved the picture (255 in-band rect updates, coded size constant, animated
    crop — strong evidence for constant-size-with-crop, but NOT settled: that is ONE wireless run on ONE 2400x960 panel with one area pair. A different panel, a coded size that is not the panel size, or the re-encode path Apple's own receiver also supports (`_ScreenStreamSetSampleEntryAtom` @0x282098 memcmps the new avcC and rebuilds the decoder when it differs) could still show the other behaviour — build for both).
  - BAD, same date (`-034729.log` wireless on a 1416x842 panel, `-035236.log` wired on 2400x960):
    `1416x842@492,59:initial`. iOS issued TEARDOWN in the same millisecond as RECORD's session-focus
    handshake, before its own screen SETUP (wired: nothing after RECORD; wireless: only the
    DataStream-130 SETUP). The `RTSP/1.0 400` on the event channel is one of `requestUI`/`changeModes`
    being answered by an endpoint already tearing down (the same two commands succeeded in the good
    run): a SYMPTOM of a refused declaration, not a command fault. The wired run's config
    CRC equalled the good run's, isolating the lever spec.
  - PORTRAIT + cornerMasks A/B, 2026-09-05 (`box-20260905-051923.log`, 1080x1920 wireless):
    `1080x1600@0,160` ACCEPTED with `cornerMasks` **off** — declared, projected, Dock button pressed,
    picture resized. Findings: (a) every earlier bench row ran cornerMasks ON, where `view_areas()`
    SUPPRESSES `safeArea` in every entry; this run is the first hardware execution of the second
    area's nested panel-coordinate `safeArea`, and iOS accepts it. (b) cornerMasks is ORTHOGONAL to
    view-area acceptance: the same rect passes in both mask states. The arm requires
    `enablesViewAreas: true` explicitly: the `viewAreas` token is
    `enablesViewAreas || enablesCornerMasks || safeAreaInsetPresent`, so clearing cornerMasks alone
    drops the feature and tests nothing. Portrait `1080x1600@0,160` (floating — touching NO panel
    edge) also refutes the "an area must touch a vertical edge" rule inferred from three landscape
    points. [DEV]
  - Two declaration faults, now enforced in code: (1) the area must fit the panel (the wireless
    arm's 1416x842 area at 492,59 reached 1908x901 on a 1416x842 panel — refused with a `***` log);
    (2) adjacency is derived from the initial area and can never contain it (the old constant `[1]`
    with `:initial` declared the start area adjacent to itself — CarKit holds a single
    `CARScreenInfo.adjacentViewArea` beside `currentViewArea`).
  - **SOLVED 2026-09-05 — every `-16720` in this project was an ODD PIXEL VALUE.** The error
    originates in **`carEndpoint_copyScreenInfo:7001`** and propagates up through
    `setupScreenStreams:8536` -> `setupStreams:8957` -> `activateInternal:9987` ->
    `Activate_block_invoke_2:10117`. Earlier captures held only the TOP frame (`:10117`);
    `carEndpoint_Activate` itself contains no geometry check. Device-proven, one-pixel isolation on a
    1080x1920 panel:
    `356x400@240,760` renders; `357x400@240,760` tears down with the chain above; `601x400@240,760`
    (odd width, 245 px ABOVE the size floor, so size cannot be the cause) tears down identically.
    Retrospective fit: `1600x960@800,0` passed (all even), while `1416x842@492,59` and
    `1600x842@800,59` both failed with an odd ORIGIN Y. HEVC 4:2:0 chroma subsampling cannot express
    an odd extent, so this is an encoder-level invalid parameter, not a geometry judgement.
    **Two distinct failure classes, do not conflate them:** an odd value is a TEARDOWN (the session
    dies); an undersized area is a `viewAreaTooSmall` LOCKOUT (black area, session survives). [iOS]/[DEV]
  - **PRODUCT FLOOR (owner decision, 2026-09-05) — 800x480 landscape / 480x800 portrait.** This is
    the app's HARD minimum for any view area, in BOTH CarPlay and Android Auto, and it OVERRIDES
    everything measured below. iOS tolerates far smaller areas (measured: 350x304 on a 1080x1920
    panel), but tolerance is not support: 800x480 is the documented CarPlay/AA minimum display
    resolution and a resizable second area must never take the projected surface below it. The
    Settings validator REFUSES anything smaller. This is a product rule, not a device limit; do not
    "correct" it against the measured numbers below. Orientation is chosen by the area's own
    aspect: w >= h uses 800x480, w < h uses 480x800. [OWNER]
  - **iOS's OWN tolerance, measured — RECORDED FOR PROTOCOL UNDERSTANDING ONLY, not the
    shipping rule (see the product floor above).** iOS locks the display out
    with `[DBLockOut] lockOutMode updating to viewAreaTooSmall` and the string
    `LOCKOUT_VIEW_AREA_TOO_SMALL_MESSAGE` -> "CarPlay does not support this display resolution."
    Measured on the 1080x1920 panel (even values only): width floor in **(348, 356]**, height floor in
    **(300, 312]**. Passes: 356x400, 366x400, 384x400, 400x400, 480x400, 600x400, 600x312.
    Locked out: 240x400, 312x312, 348x400, 480x300, 600x300, 1080x180.
    The extracted `385 * 0.65 * scale` by `240 * 0.65 * scale` formula (500.5 x 312 at scale 2) is
    **REFUTED as the gate**: it predicts 400x400 and 480x400 would fail, and both render. Its 385 term
    is above the measured width floor. Treat these as MEASURED BOUNDS FOR THIS PANEL, not a formula to
    extrapolate — no single scale reconciles a width floor near 350 with a height floor near 312. [DEV]
  - **The floor is panel-dependent (2026-09-07, wired).** On a
    **2160x3840** panel — exactly twice the 1080x1920 above in each dimension — `480x800` LOCKS OUT,
    while `720x1280` renders (mean luma 76.6). On the 1080x1920 panel a 480x800 area sits far above
    both measured floors and would render. **So the same rect renders on one panel and locks out on a
    larger one: the floor scales with the panel.** Consequence for the product: the owner floor of
    800x480 landscape / 480x800 portrait is NOT panel-independent, and on a 4K portrait panel the
    portrait value is below iOS's lockout floor. The 2160x3840 floor lies in (480x800, 720x1280] and
    is unbisected. The `385 * 0.65 * scale` formula stays refuted on its own mispredictions; a floor
    quoted without its panel is meaningless. [DEV]
  - **Method note.** Three earlier hypotheses for the `1416x842` failure were refuted: (a) a SIZE
    FLOOR (every bench rect clears the real floor); (b) an area must TOUCH A VERTICAL EDGE (refuted by
    a floating portrait area); (c) a feature/structure check (`focusTransfer` /
    `cornerMasks`+`safeArea` / `adjacentViewAreas`) (both levers are orthogonal and accept). The cause
    was an ODD ORIGIN Y (SOLVED bullet above). Each hypothesis was inferred from a few points sharing an
    incidental property and fell once a test varied ONE thing. When a rect is rejected, capture the
    phone's own log (`tools/va_limit_probe.sh`, wireless only) and read the reason; do not infer a rule
    from which rects passed. Over WIRED CarPlay there is no phone log on the Mac; the ControlServer's
    `shot` dumps the decoded frame and a LOCKOUT is read from the pixels
    (docs/host/00_MACOS_HOST_APP.md, 2026-09-07). [DEV]
- **Out-of-range indices are CLAMPED by iOS, not rejected** — CarKit logs `Resetting to first view
  area … out of range` and `Request for view area index … out of range` (`CarKit.strings.txt:605-606`).
  A bad index is a silent snap to area 0, not a teardown; do not rely on a rejection to catch it.
  Size floors exist (`minAcceptableViewAreaSizeLandscape/Portrait`, `minViewAreaPixelSize`) but their
  VALUES are silent in the strings. [iOS]
- **Validator strings — our error oracles.** `viewAreas or initialViewArea or adjacentViewAreas
  structures not found` (**fail**), `… structures found but feature not declared in setup response`
  (**warning only — the session comes up healthy and the feature is silently dead**; grep for this
  rather than trusting a green session), `cornerMasks flag set but a safeArea
  defined in viewAreas` (fail), plus the parallel `focusTransfer` pair
  (`AirPlaySender.strings.txt:10905-10914`). The Simulator's own `Invalid View Area` /
  `not a valid power of 2` / `Safe Area rectangle exceeds View Area` checks are the SIMULATOR'S
  choice and are enforced locally — they never reach the phone, so passing them proves nothing about
  iOS. [iOS]/[SIM]
- **Trigger:** the "Always Available" resize button is **in the CarPlay UI, on the iPhone side** —
  WWDC 2019-252 (`reference/wwdc_transcripts/wwdc2019-252.txt:64`): "CarPlay can provide an Always
  Available button for the user to trigger a resize request from within the CarPlay UI." The accessory
  ENABLES it per area with **`viewAreaTransitionControl: true`** (iOS: `CARScreenViewArea
  .displaysTransitionControl`, `CARScreenInfo.currentViewAreaTransitionControlType`). The Simulator's
  `__selectedViewAreaPicker` is the SIMULATOR'S OWN accessory-side control for driving an update
  natively; it is not the CarPlay Dock button. A vehicle may
  also switch natively with no button at all: GM's CT5 sets `transitionControl=false` and calls
  `UpdateViewArea` itself. Only areas listed in `adjacentViewAreas` may be requested. [SIM]/[WWDC]/[CT5]
- The OCBM AA hosts select their codec geometry at service discovery. No equivalent of the
  CarPlay dock's runtime transition between view areas has been demonstrated. Both AA hosts can
  send content insets at service discovery; see [AA session and A/V](../androidauto/01_SESSION_AND_AV.md)
  "Safe area and content insets".
- Distinct nearby feature (do NOT couple): **Focus Transfer** (`viewAreaSupportsFocusTransfer` /
  `enablesFocusTransfer`) — knob focus moving between CarPlay and native UI; not required for resize.
- **Local Simulator coverage:** all three (2nd cluster/112, static multi-area, runtime ViewAreaUpdate)
  are present in the Xcode 27 Simulator and testable there — except exercising type-112 needs a
  hand-authored 2-cluster config (no stock template ships two clusters). [SIM]

### 4. Order of implementation (steps 1 and 2 are done; step 3 is open)
1. Static multi-view-area (LOW risk) — additive `/info`, Simulator-testable with a stock template.
2. Runtime `ViewAreaUpdate` switching (MED risk) — needs the command emitter + the dimensions-changed
   inbound callback; only meaningful with non-empty `adjacentViewAreas`. **← the Android-port feature.**
3. 3rd stream / 2nd cluster type-112 (HIGH risk, unverified on CCPA wire) — new `displays[]` entry +
   `session.rs` 112 SETUP arm + new sink; validate on a 2-cluster Simulator config before the CCPA.

---

## Video — loss detection and recovery

<!-- absorbed: ../carplay/06_AV_PIPELINE.md -->

How the box↔host video path detects and recovers from a lost frame, mapped to Apple's own CarPlaySDK
behavior. Governing rule (user): **adhere to the SDK; any deviation must be verified and justified.**

### What Apple's CarPlaySDK does (evidenced, from the `CarPlaySDK` binary)
The screen stream is real-time RTP with active loss recovery — NOT buffered playback, NOT loss-ignorant:
- **RTP with per-packet sequence numbers** — `_receiveBufferedRTP`, `APSRTPPacketHandler`,
  `AirPlayReceiverSessionScreenProcessStreamQ`, `Final packet length … withoutRTPHeader …`.
- **NACK retransmission** of lost packets from a bounded buffer — `### Abort retransmit`,
  `### Aborting retransmits <= %u`, `### No free retransmit nodes, dropping retransmit of seq %u#%u`,
  `### Retransmit seq %u not found`.
- **Loss tracking, recovered vs unrecovered** — `### Burst packet loss %u-%u`,
  `### Unrecovered packets: %u-%u`, `RTP Buffer: %3d ms` (a millisecond-scale reorder/retransmit
  window, not a playback jitter buffer for video).
- **Flow control** — `Flow control exceeded max`.
- **forceKeyFrame** as the last-resort resync when a loss is unrecoverable.

Apple's layered order: **sequence every packet → detect a gap → retransmit to recover → if
unrecoverable, drop that frame and `forceKeyFrame` to repaint.**

### Our mapping (adhere / deviate + justification)
| Apple mechanism | Our implementation | Adheres / Deviates |
|---|---|---|
| Per-packet RTP **sequence number** | Per-**frame** `seq` (u64) in the box's forward wrapper | **Deviates (granularity), justified:** our decode + decrypt unit is the whole frame, and OCBM reassembles each frame reliably. The box does not drop as policy (task #33: it gates the seam read instead), so `seq` is not a drop-tracker: it is the **decrypt-counter resync** and the recovery marker after a seam teardown. The live loss mode is the 2 s `SO_SNDTIMEO` on the box→app seam write, which can tear a message mid-write; each forwarded message therefore carries `SEAM_MAGIC` for the host to re-align on. Frame-level `seq` + `SEAM_MAGIC` detect the loss that remains; packet-level would be finer than our architecture needs. |
| **Flow control** (limit outstanding) | Reliable forward + backpressure to the iPhone | **Adheres — LANDED** (task #33; the per-seam `gated` test in ocbmd's poll-build loop, `box/ocbmd/src/main.rs`, `for (idx, (s, ch)) in d.av_conns.iter().enumerate()` → `let gated = match *ch`). Each video lane is limited to one outstanding frame: ocbmd stops reading that seam until its queue drains, blocking carplayd's screen thread, which stops it reading the iPhone's screen socket and closes the phone's TCP window. Two caveats: **video only** (audio is UDP-sourced and ungated, so no backpressure can reach its sender), and **bounded at ~2 s** by the seam's `SO_SNDTIMEO`, past which carplayd tears the seam down and requests a keyframe. That iOS responds by lowering its encode rate is the design expectation and is **not yet measured**. Apple flow-controls; the stock firmware sustained 4K@60 this way. |
| **NACK retransmit** (recover the packet) | Deferred | **Deviates, justified:** retransmit needs a bidirectional low-latency NACK channel + a sender retransmit buffer — a large transport addition. Apple's own fallback for *unrecovered* loss is `forceKeyFrame`, which we implement. seq + keyframe = Apple's unrecovered-loss path. Retransmit is a documented follow-on. |
| **forceKeyFrame** on unrecovered loss | Box relays a keyframe request when the host detects a gap (reuses `events::send_force_key_frame`) | **Adheres.** |
| Loss tracking / logging | Box logs drops; host logs seq gaps | **Adheres.** |

### Split (box = forwarder, host = recovery) — per the committed architecture
- **Box (carplayd):** stamps a per-frame `seq` in the forward wrapper (the RTP-seq equivalent; the box
  already tracks this counter). Relays a `forceKeyFrame` to the iPhone when signaled (only the box holds
  the encrypted event channel + keys). The box never decodes/buffers/caches — it sequences what it forwards.
- **Box (ocbmd):** a dumb byte-forwarder. It never parses a seam length prefix and does not
  forward/drop at whole-frame boundaries (that design was superseded and never implemented). Its
  `Kind::AvConn` poll arm (`box/ocbmd/src/main.rs`) reads raw bytes into `avbuf` (a `MAX_PAYLOAD` =
  64 KiB buffer) and emits each chunk as its own `F_SOM|F_EOM` OCBM frame. The torn-frame case is
  handled host-side by `SEAM_MAGIC` re-alignment (see "Phased implementation" item 1 below), which also
  survives a USB hiccup, not only a backpressure drop.
- **Host (OCBMAVDecrypt):** reads `seq`; a gap ⇒ a frame was lost ⇒ (1) resync the decrypt counter to
  `seq` (no more permanent desync), (2) discard any partial frame, (3) signal the box to `forceKeyFrame`.
  The decoder repaints on the next IDR. All detection/resync/refresh logic is host-side.

### Wire format
- Fwd-enc key message: `[len u32 BE][SEAM_MAGIC "SEAV" 4B][0x00][key.output 32B][scid 8B LE]`
  (session.rs `SEAM_MAGIC`/`km`).
- Fwd-enc **frame** message: `[len u32 BE][SEAM_MAGIC "SEAV" 4B][0x01][seq u64 LE][hdr 128B][body]`.
  `seq` is added by the box; hdr+body (the iPhone's frame, encrypted) pass through byte-for-byte.
- Host→box keyframe request: an OCBM control sub-frame the box relays to `events::send_force_key_frame`.

### Phased implementation
1. **Core — IMPLEMENTED + hardware-validated at 4K@60 (2026-07-10).** Box stamps `SEAM_MAGIC` +
   per-frame `seq` in the fwd-enc wrapper (`session.rs`); host re-aligns on the magic after a torn
   packet and sets its decrypt counter from `seq` (`OCBMAVDecrypt` —
   `nextVideoMessage`/`resyncVideoToMagic`/`drainVideo`). Eliminates both failure modes (torn framing +
   counter desync). Decision: a **self-delimiting magic frame** instead of ocbmd whole-frame drops, so
   it also survives a torn packet from a USB hiccup, not only a backpressure drop (verified, justified
   deviation from the docs/carplay/06_AV_PIPELINE.md draft: host re-aligns, ocbmd stays a dumb
   byte-forwarder).
2. **Keyframe relay — IMPLEMENTED.** Host gap → `OCBMClient.requestKeyframe` (throttled ≤1/500 ms) →
   `CH_INPUT[INPUT_KEYFRAME]` → ocbmd relay → carplayd `events::send_force_key_frame` → iOS. Prompt repaint.
3. **Efficiency (separate track):** reliable forward + backpressure so genuine drops are rare (stock
   firmware ran 4K@60 with no drops on this hardware; 72% CPU idle / load 0.90 while the box was dropping).
4. **Follow-on (fuller SDK parity):** NACK retransmit to recover the lost frame before falling back to keyframe.

---

## cornerMasks — protocol and wire format

<!-- absorbed: ../carplay/06_AV_PIPELINE.md -->

**Status: Phase 1 device-proven.** The accessory advertises `cornerMasks`, the session survives, and
iOS streams the corner-mask bitmap. Off by default; armed primarily by the app config switch
`accessoryConfig.enablesCornerMasks` (§4), with the env `CARPLAY_CORNERMASKS` as an app-less
bench fallback (no-config-only since 2026-10-19). Verified on
iOS 27.0 build `24A5390f` (iPhone18,4), wireless transport, at both 1920×1080 and 1280×480.

Commits: "cornerMasks: advertise + capture the CarPlay corner-mask (device-proven)" (850bccb) and the Apple-faithful `/info` cleanup that followed (original hashes no longer resolve after the history rewrite).

---

### 1. What cornerMasks is

`cornerMasks` declares that **the accessory** will handle corner masking, so iOS should hand off corner
responsibility. It is a **post-2017 feature** — absent from the licensed R14G17 SDK, so the authority
here is the iOS 27 image + `CarPlaySDK.framework` disassembly + the live wire.

**What it actually changes on screen (device A/B, 2026-08-02):**
- **OFF (default):** iOS rounds its *own* UI corners at the Apple radius and **black-fills** out to the
  sharp video-frame corner — it assumes it owns the corner shape.
- **ON:** iOS **stops** rounding/black-filling and **extends the wallpaper to the full rectangle**,
  delegating the corner shape to the accessory. It also ships a **coverage bitmap** (`topLeftCornerMask`)
  — the per-pixel corner shape the accessory may optionally apply to mask/curve the decoded frame to a
  physically rounded/curved panel (or leave full-bleed).

`cornerMasks` does NOT add a curve to the received video. It *removes* iOS's own curve+black-fill and
gives the accessory the shape to do its own masking.

The phone always offers it: the SETUP-request `features` array includes `cornerMasks` (sibling of
`viewAreas`, `focusTransfer`). The accessory opts in.

### 2. Declaration — TWO required sites (device + disasm confirmed)

1. **SETUP response `enabledFeatures`** must contain the string `"cornerMasks"` (the master
   enable). iOS logs `displayCornerMasksEnabled = 1` when it reads it back. → `session.rs`.
2. **`/info` `displays[]` — a per-SCREEN boolean `cornerMasks: true` on the DISPLAY dict** (sibling of
   `widthPixels`/`heightPixels`/`viewAreas`), NOT inside a `viewAreas` entry. → `info.rs::build_info`
   (main display), gated by `crate::levers::cornermasks()`.

**The validator (`carEndpoint_checkCarPlayFeatureAcceptance`, inlined in `carEndpoint_Activate…`,
`AirPlaySender` arm64e) reads the flag ONLY from `displays[]`** — offsets from
`reference/ios27_extract` (in-repo; the earlier raw `ios27_extract_24A5390f` copy is gone; whether a `split/AirPlaySender` is in it is unchecked):
- enumerates `infoDict["displays"]` (`@0x2516cfd60`); per display dict it tests the `"cornerMasks"` key
  and sets a run-wide SEEN flag (`@0x2516cfff8`). Same object also yields `widthPixels`/`viewAreas`/… →
  it is the display dict, not a viewArea entry.
- FAIL `"cornerMasks flag not set for any view."` fires when the feature is DECLARED but SEEN==0
  (`@0x2516d03c4`). **One display with the flag is enough** (the SEEN flag is set-only, never reset).
- Header corroboration (iOS 27 extract): `CARScreenInfo.h:20 _Bool wantsCornerMasks` (screen-level);
  `CARScreenViewArea.h:36` merely takes `wantsCornerMasks:` as an init param fed down from the screen —
  the viewArea never parses it from its own dict. (`_TtC6CarKit12CRCornerMask.h` is a pure factory.)

#### Mutual exclusion — REAL and per-display
A display that declares `cornerMasks` must **not** carry a `safeArea` in its viewArea, or the validator
hard-fails `"cornerMasks flag set but a safeArea defined in viewAreas."` (`@0x2516d0030`). On the
cornerMasks display OCBM **omits** `safeArea` (`info.rs::view_areas`, `masks` branch). The exclusion is
scoped to the display carrying the flag: the alt (type-111) display keeps its `safeArea` and has no
`cornerMasks` key.

The sender-side validator disassembly and live hardware both confirm the exclusion: dropping
`safeArea` is what makes it pass. An earlier receiver-side note claiming no exclusion is wrong; trust
the validator.

#### Why they're exclusive — two strategies for one problem
`safeArea` and `cornerMasks` are two **opposite** solutions to the *same* problem: the physical panel is
**not a clean rectangle** (a curve, notch, cutout, or overlapping cluster obscures part of the decoded
frame). Per display you pick one:
- **`safeArea` = avoidance.** "Part of this rectangle will be physically obscured — keep *interactive* UI
  inside this smaller safe rectangle." iOS **insets** its tappable layout (the WALLPAPER still bleeds out
  via `drawUIOutsideSafeArea`, but nothing touchable lands in the bad region).
  **CONFIRMED ON HARDWARE 2026-09-09:** `drawUIOutsideSafeArea` is what lets CarPlay RENDER THE
  WALLPAPER into the inset band. With it OFF (the default) that band renders **BLACK**; with it ON the
  wallpaper extends to fill it. Interactive UI stays inside the safe rectangle either way; the flag
  moves only the backdrop, so it is safe to enable on a panel whose inset exists for a curve or notch
  rather than for an obstruction. Observed wired, 1920x1080, insets 100/100/100/100.
- **`cornerMasks` = masking/delegation.** "Render the whole rectangle full-bleed; *I* (the accessory)
  will cut it to the panel's real shape using the bitmap you give me." iOS renders full and hands off.

They give contradictory instructions for the same corner region (inset-and-leave vs render-and-trim);
declaring both on one display hard-fails. Different displays can each choose (OCBM's alt/cluster keeps
`safeArea`; the main takes `cornerMasks`).

#### Real-world reference: Ford Sync 4+
Ford Sync 4+ ships `cornerMasks` for **windowed** (non-fullscreen) CarPlay: it declares the feature, iOS
renders full-bleed, Sync applies the corner cutout, and CarPlay appears as a **rounded card floating**
over Ford's card-style OS UI, with no black-fill-to-sharp-corner. It is a shipping-OEM example of the
pipeline implemented here and the model for the host-side Phase 3 (§6).

### 3. The mask — wire format (captured off the live wire)

Delivered in the **type-110 screen-stream SETUP dict**, key **`topLeftCornerMask`** (NOT a runtime
SET_PARAMETER, NOT the video ES). Value = an **8-bit grayscale PNG**, one corner (top-left), **mirror to
all four corners** accessory-side. `hasAlpha: no` — **luma is the coverage** (not an alpha channel).
Absent / NSNull = no mask.

Size scales with resolution (proportional to display **width**, ≈ **5.31%**):

| display    | mask PNG | bytes |
|------------|----------|-------|
| 1920×1080  | 102×102  | 4163  |
| 1280×480   | 68×68    | 3906  |

(102/1920 = 68/1280 = 0.05313.) A resolution change does **not** break the feature — iOS recomputes the
mask for the new radius. The accessory-side `CarPlaySDK` never decodes the buffer (it `memcpy`s the
opaque `CFData` to the app delegate `handleCornerMaskDataReceived:maskBuffer:length:`), so the byte
format is defined only by the sender; it was captured from the wire, not read from any SDK.

### 4. Arming (config-driven toggle — device-verified)

**Primary: the macOS Settings switch "Corner masks (cutout)"** (Settings ▸ Vehicle). It writes
`accessoryConfig.enablesCornerMasks: true` into the pushed YAML; `carplayd` reads it via
`VehicleConfig::corner_masks_enabled()` (`levers::SubordinateLevers::from_config`) and arms it through
`SubordinateLevers::to_arm(...).arm()`, which calls `levers::set_cornermasks`. **Persistent** — the app re-pushes config on every connect, so it survives box reboots
(unlike `/tmp`). Verified end-to-end 2026-08-02: toggle ON → wallpaper extends to full frame + iOS
streams `topLeftCornerMask`; toggle OFF → Apple radius + black corner fill.

**App-less bench fallback (subordinate):** the env `CARPLAY_CORNERMASKS`, injected at both spawn
sites (`tools/session_supervisor.sh`, `crates/vendor/wireless/src/av.rs`) when the on-box file
`/tmp/cornermask_test` exists (tmpfs → cleared on reboot), arms the lever ONLY when no host config
is in force (no / empty / oversized / unreadable / rejected config — carplayd's `clear_levers`). Any
parsed pushed config sets it from `enablesCornerMasks` alone, in both directions
(`levers::SubordinateLevers::resolve`), and an armed flag that loses is logged as
`[carplayd] bench lever(s) CARPLAY_CORNERMASKS IGNORED`. The env does not force-arm (owner decision
D2, 2026-10-19; previously `set_cornermasks(vc.corner_masks_enabled() || env)`): a cornerMasks display
must OMIT the main view's `safeArea` (§2), so a stale `/tmp/cornermask_test` silently stripped the
app's pushed curved-panel inset. `CARPLAY_CORNERMASK_CAPTURE` still rides the same flag and is
independent of arming.

- `CARPLAY_CORNERMASK_CAPTURE=<dir>` — debug only: dumps `topLeftCornerMask` to
  `<dir>/cornermask_<route>.bin` + logs `len`/magic; also dumps the served `/info`
  (`served_info.bplist`). → `server.rs`. Independent of arming.

### 5. How it was cracked (reusable method)

The AirPlay/CarPlay negotiation logs are os_log `<private>` and **not** in the legacy syslog relay, so
`idevicesyslog` shows nothing useful. What worked:
1. **Skip the CarPlay/AirPlay logging profile** (corrected 2026-09-05). No Apple profile unredacts
   `com.apple.car*`, and on iOS 27 a hand-rolled logging payload is rejected unless Apple-signed
   (`../ops/02_TESTING.md` gate 4). The rejection string below came from step 2 without a profile.
   Keep the Bluetooth profile if you need `com.apple.bluetooth`.
2. Capture the **unified** log with **`pymobiledevice3 syslog live`** (uses `os_trace_relay`; captures
   os_log — `idevicesyslog` does not). Grep for `cornerMask` / `displayCornerMasksEnabled` /
   `carEndpoint_…`. This surfaced iOS's exact rejection string.
3. Box side, while the macOS app owns OCBM: drive commands over the **UART root console**
   (`/dev/cu.usbserial-0001`, 115200) — helper `scratchpad/uart_cmd.sh`. Single test files were moved
   over UART with `tools/uart_push.sh` (or `ocbm-host push` with the app closed). These are MANUAL
   single-file transfer tools for owner-directed development, used only with the owner's direct
   authorization; they are not an install or update path. A unit with hand-copied parts is INCOMPLETE
   and must not be distributed; OCBM is installed or updated only as the whole set:
   `tools/ocbm_install.sh` on stock firmware, `tools/ocbm_overlay.sh` on the baseline image.

The rejection `carEndpoint_checkCarPlayFeatureAcceptance failed: cornerMasks flag not set for
any view` identified the display-vs-viewArea placement directly. Method: ask the phone, don't bisect.

### 6. Phase 3 — floating rounded card on the macOS host (DONE)

With the toggle ON, iOS ships **full-bleed wallpaper** and hands the corner shape to the accessory, so
the host owns the corner treatment. The host renders CarPlay as a **rounded card floating on the
desktop** (the Ford Sync 4+ treatment): the video windows are **non-opaque** and the video layer is
clipped to Apple's corner curve, so the cut corners show the desktop.

The host does NOT compute a `cornerRadius`. The mask is a continuous-curvature **squircle**, not a
circular arc (its coverage ramps over ~15px, not a 1–2px tangent), which is why Apple ships a bitmap.
`host/.../App/CornerMask.swift` uses Apple's **actual `topLeftCornerMask` bitmap** (bundled as the
`carplay_corner_mask` asset) and builds a full-frame alpha mask: opaque center, all four corners cut to
the exact curve, each corner scaled to `width × 0.0531`. This width-fraction is a two-point fit
(1280/1920) and is NOT exact at other resolutions; iOS sizes the mask by physical `screenScale`, not
width (§6c). The bundled bitmap is the **fallback only**; the primary path renders iOS's actual streamed
mask, forwarded box→host. `CarPlayView`/`AltVideoView` install it in `layout()`; the mask is 4-fold
symmetric, so image orientation does not matter.

The radius is Apple's, so on a very **wide/short** aspect (e.g. 1280×480, 2.67:1) the curve is
proportionally large by design; a 16:9-ish resolution looks subtle, as on Ford. A deliberate
smaller-than-Apple deviation would scale `CornerMask.cornerFraction`.

### 6c. Phase 3c — render iOS's STREAMED mask, forwarded box→host (DONE, device-verified 2400×960)

Phase 3 (§6) rendered the corner from the BUNDLED `carplay_corner_mask` asset scaled by a fixed
`cornerFraction = 68/1280 ≈ 0.0531`. That matched iOS at 1280/1920 but **diverged at higher resolutions**
(e.g. 2400×960 the app's curve cut INTO the CarPlay UI), because the width-fraction model is wrong:

- **iOS sizes the mask by `screenScale`, not width.** iOS-27 `+[CRCornerMask
  cornerMaskDataWithScreenScale:]` = `34pt × pointScale`, a DISCRETE value (102px @3× / 68px @2×) keyed to
  the display's **physical size (mm) + pixels** (`CRDisplayScaleInfo`/`CRScreenScaleHeuristics`), quantized
  to 2×/3×. The corner is 68 or 102 px, NOT `0.0531·width` (which gives 127 at 2400, hence the cut-in).
- **No accessory-side geometry exists.** CarPlaySDK/CINEMO/SpeedPlay all treat `topLeftCornerMask` as
  opaque bytes (Apple's SDK `memcpy`s it to `handleCornerMaskDataReceived:` — see §3). The curve law lives
  only on the iPhone, so the exact approach is to render iOS's own streamed bitmap, not to reverse a formula.

**The fix (the box→host corner-mask forwarding commit, 2026-08-07; original hash no longer resolves):** the
box FORWARDS iOS's streamed `topLeftCornerMask` to the host and the app renders from it:
- Box: `server.rs::forward_corner_mask` extracts the PNG from the type-110 SETUP dict AND the runtime
  SET_PARAMETER (`carEndpoint_updateDisplayCornerMasks`), gated on `levers::cornermasks()`, and sends it
  over `CH_METADATA` marker **`0x04 META_CORNERMASK` = `[u32 BE display_width][PNG]`** via
  `iap2_core::metadata::emit_cornermask` (try_lock, control-thread safe). `ControlServer` carries the
  advertised main-display width (a `.display_width(w)` builder set from `DeviceConfig.display_width`).
- App: `CornerMask.swift` (`@MainActor`) installs the streamed corner (`setSessionCorner`) and sizes it
  EXACTLY as `cp = view_width × (png_n / display_width)` — reproducing iOS's discrete 68/102 at any
  resolution. `MetadataWindow` decodes 0x04; `CarPlayView`/`AltVideoView` re-apply on arrival (it can land
  after first `layout()`); cleared on session reset. The **bundled asset + `cornerFraction` remain the
  FALLBACK** for the (rare) case iOS sends no mask.

Device-verified 2026-08-07: corners match CarPlay at 2400×960; 1280/1920 unchanged; non-cornerMask
sessions byte-identical (nothing forwarded).

FUTURE (not done): a no-image fallback that COMPUTES the curve from Apple's law (`34pt × pointScale`, shape
captured once). It requires an empirical resolution sweep to pin the 2×↔3× threshold and confirm the
squircle shape; tracked separately. The current fallback is the fixed-fraction bundled asset.

---

## Input — touch / HID uplink

<!-- absorbed: ../carplay/06_AV_PIPELINE.md -->

Host → box → iPhone input. Grounded in the CarPlay-SDK ground truth (docs/carplay/03_SDK_GROUND_TRUTH.md §8)
and an audit of the box + host code. **The audit found the emitter and capture already present on both
ends and only the transport between them missing; that transport landed 2026-07-25 (task #20, §2).**

### 1. Ground truth (docs/carplay/03_SDK_GROUND_TRUTH.md §8, Apple CarPlaySimulator)
- **Uplink command:** `AirPlayReceiverSessionSendHIDReport(session, uuid, report, len)` → encrypted
  `POST /command` `{type:"hidSendReport", uuid:<hex>, hidReport:<bytes>}` on the event channel.
- **Coordinate space:** absolute **16-bit little-endian in `[0, LogicalMaximum]`**, NOT normalized.
  `LogicalMaximum` = the advertised display resolution. No report-ID prefix; devices keyed by `uuid`.
- **Report layouts:** single-touch **5 B** `[tip][Xlo Xhi][Ylo Yhi]` (down: tip=1+coords; move: tip=1;
  up: tip=0). Multi-touch **12 B** `[0][tip0][X0lo Xhi][Y0..][1][tip1][X1..][Y1..]`. Media buttons 1 B `[index]`.
- **Binding:** the touchscreen `hidDevices[]` entry's `displayUUID` must equal the display's `uuid`, and
  its descriptor's X/Y Logical Maximum = the display resolution.

### 2. What already exists (audit)

#### Box — carplayd already SENDS touch; it just has no input source
- **`receiver/hid.rs`** (compiled into carplayd, not gated): `touch_report(buttons,x,y)` → the exact 5-B
  `[buttons][x LE16][y LE16]`; `touch_report_normalized(buttons,nx,ny,w,h)` scales 0..1 → absolute; media
  buttons too. Unit-tested (LE order, clamping).
- **`receiver/events.rs`** (compiled in, not gated): `send_hid_report(uid, report)` → the exact
  `{type:"hidSendReport", uuid, hidReport}` `POST /command` over the encrypted event channel. The event
  channel is wired at RECORD (`events::setup`) — **confirmed live** this session (`session-focus handshake
  sent` uses the same channel).
- **`receiver/info.rs`** already advertises the touchscreen HID descriptor (`uuid=1`) with X/Y logical max
  = the config resolution and `displayUUID` = the display; since task #5 that tracks the pushed
  VehicleConfig resolution. The macOS app defaults to **1920×1080** (`VehicleConfig.swift`
  `mainWidth`/`mainHeight`); the box's app-less fallback is **1920×720** (`info.rs`, the `display_width`
  default). 2400×960 was a one-session bench config; it survives only as a receiver unit-test constant
  and the 2026-07-10 capture (corrected 2026-08-16). Media-buttons descriptor (`uuid=2`) is advertised too.
- **Missing at audit time (closed):** anything that *fed* `send_hid_report`. The only ingest in
  receiver_core was `uplink.rs::handle_touch`, fed by a local TCP control-in (`:9110`), and `uplink.rs`
  was behind the `mic-uplink` feature (it also holds the eld mic encoder), which carplayd then built
  **without**. carplayd had the touch *emitter* but not the *ingest*.
  **Current:** carplayd builds `receiver` with `default-features = false, features = ["mic-uplink",
  "local-mfi"]` plus its own default `mic-uplink-eld` (`box/carplayd/Cargo.toml`), so `uplink.rs` IS
  compiled in. Touch ingest is not in `uplink.rs`: carplayd owns its own dependency-free HID seam that
  binds `127.0.0.1:9110` directly (`box/carplayd/src/main.rs`, log line `HID input ingest on
  127.0.0.1:9110 (task #20)`), as §3 planned.

#### Host — CarPlayView already reads local touch/trackpad input; it just goes nowhere
- **`CarPlayView.swift`** converts mouse down/drag/up, trackpad two-finger scroll, pinch/magnify, and the
  keyboard into **normalized 0..1** coordinates, letterbox/videoRect-aware, Y already flipped to top-left
  origin (HID convention). Emits via `CarPlayViewDelegate`: `didMultiTouch` (single), `didMultiTouchTwo`
  (two points w/ ids), `didTouch` (AA), `didPressCommand`.
- **`AppDelegate`** implements the delegate but routes to the **legacy** `adapter?.sendMultiTouch(...)` —
  the original carlink USB protocol. In OCBM/CarPlay mode `adapter` is nil, so **touch is captured and
  dropped**. `ocbmClient` has no input path.
  **FIXED 2026-07-25 (task #20):** `AppDelegate.carPlayView(_:didMultiTouch:x:y:)` now guards on
  `ocbmClient` and calls `client.sendTouch(phase:nx:ny:)`. `carPlayView(_:didMultiTouchTwo:)` sends one
  `INPUT_TOUCH` per finger (ids 0/1) when the pushed config arms `hidConfig.touchScreenSupportsMultiTouch`
  (Settings ▸ Vehicle "Touchscreen: multi-touch", default OFF); otherwise nothing is sent. Status:
  docs/host/00_MACOS_HOST_APP.md Tier 1 #5.

#### The gap (only this) — ALL FOUR CLOSED (2026-07-25, task #20)
1. ~~No host→box **OCBM input channel**.~~ `CH_INPUT = 0x0030` + `INPUT_TOUCH` (`crates/ocbm-proto/src/lib.rs`).
2. ~~No **ocbmd → carplayd** relay for input.~~ `INPUT_INGEST_ADDR = "127.0.0.1:9110"` (`box/ocbmd/src/main.rs`).
3. ~~No **carplayd ingest** feeding `send_hid_report`.~~ carplayd's own `:9110` listener →
   `hid::touch_report_normalized` (scaled by the `DISPLAY_WH` cell that `load_device_config` sets) →
   `events::send_hid_report`.
4. ~~Host delegate routes to the legacy adapter, not OCBM.~~ `AppDelegate.carPlayView(_:didMultiTouch:x:y:)`
   → `OCBMClient.sendTouch`.

### 3. Design decisions
- **Scaling rides the pushed config's resolution (box renders app values).** Host sends **normalized**
  coords (u16 fixed-point 0..65535); carplayd scales with `touch_report_normalized` using the SAME
  resolution it advertised in `/info` — itself the app-pushed VehicleConfig value (from
  `load_device_config`, task #5). One resolution authority, so the values cannot drift; the box renders
  an app-authored value here and owns no policy (docs/carplay/04_CAPABILITIES_AND_CONFIG.md). Open
  tension: docs/host/00_MACOS_HOST_APP.md Tier-2 #8 wants host-side touch aspect derived from the
  decoded frame; any move there follows the docs/carplay/04_CAPABILITIES_AND_CONFIG.md earned-fallback path.
- **Reuse the emitter as-is.** `hid.rs` + `events.rs::send_hid_report` are done and correct — no changes.
- **Do NOT un-gate `uplink.rs` for touch.** It drags in eld/mic. Add a tiny, dependency-free `input`
  ingest in carplayd instead (calls the existing `hid`/`events`). (Mic will reuse the transport later —
  see §5 — un-gating only the PCM path then.)
- **MVP = single-touch** (tap/drag/swipe): covers the core interaction with the descriptor already
  advertised. Multi-touch (pinch/two-finger) needs the 12-B multi-touch descriptor added to `/info`
  first — Phase 2. (Which HID descriptors `/info` advertises is a `hidConfig` value from the pushed
  config per docs/carplay/04_CAPABILITIES_AND_CONFIG.md — the app selects the set; the box advertises it.)

### 4. Plan — Phase 1 (single-touch MVP)
1. **`ocbm-proto`**: add `CH_INPUT = 0x0030` (host→box) with sub-frames `[kind u8][…]`:
   `INPUT_TOUCH(0x01) = [phase u8][nx u16 LE][ny u16 LE][finger u8]` (nx/ny normalized 0..65535,
   phase 0=down/1=move/2=up). (Reserve `INPUT_MBUTTON`, `INPUT_CMD` for later phases.)
2. **`ocbmd`**: on `CH_INPUT` frames, relay the payload to carplayd over a local socket (connect to
   `127.0.0.1:9110` on demand, mirror of the A/V seam but reverse). Small, in the existing poll loop.
3. **`carplayd`**: new `input` module — a process-lifetime `TcpListener 127.0.0.1:9110`; parse
   `INPUT_TOUCH`; `buttons = (phase==up ? 0 : 1)`; `report = hid::touch_report_normalized(buttons,
   nx/65535, ny/65535, W, H)`; `events::send_hid_report(1, &report)`. `W,H` from a shared cell updated by
   `load_device_config` (so scaling == advertised `/info`). No eld, no `uplink.rs`.
4. **Host**: `OCBMClient.sendTouch(phase,nx,ny,finger)` frames `CH_INPUT`; `AppDelegate.carPlayView(
   didMultiTouch:)` calls it when `ocbmClient != nil` (keep the legacy `adapter` path for the old protocol).
5. **Validate on hardware**: tap a CarPlay button → registers; drag/scroll a list → tracks; confirm no
   stuck touch on drag-out (the host already clamps to the video edge on up).

### 5. Follow-on phases (after MVP) — status 2026-08-16
- **Phase 2 — multi-touch + gestures: BOX SIDE hardware-verified 2026-08-15; macOS host tested on device,
  wireless CarPlay (`docs/host/00_MACOS_HOST_APP.md` bench verbs).** The box advertises the 12-byte two-finger descriptor
  (`info.rs::touchscreen_multi_descriptor`, gated by `levers::multi_touch()` ←
  `hidConfig.touchScreenSupportsMultiTouch` / `CARPLAY_MULTITOUCH`), builds the report
  (`hid.rs::touch_report_multi` / `touch_report_multi_normalized`, unit-tested against Apple's fill
  order) and reassembles the one-finger-per-`INPUT_TOUCH` wire framing into a single two-contact report
  (carplayd's `CONTACTS` slots + `contact_slot`; a third finger is dropped, as Apple's descriptor holds
  two). The **Android** host already drives it end-to-end (`CarlinkAndroid`'s `CarlinkManager` sends one
  `INPUT_TOUCH` per pointer with the finger id). The macOS host sends one `INPUT_TOUCH` per finger when
  armed (`AppDelegate.carPlayView(_:didMultiTouchTwo:)`).
- **Phase 3 — buttons/commands: DONE** (task #35). `INPUT_MEDIA_BTN` (media buttons, HID uid 2),
  `INPUT_NAV` (D-Pad, uid 3, flag-gated), `INPUT_KNOB` (uid 4), `INPUT_TELEPHONY` and `INPUT_COMMAND` all
  ride `CH_INPUT`; Siri is dispatched box-side as the `/command` `requestSiri`. See
  `crates/ocbm-proto/src/lib.rs` and `AppDelegate.carPlayView(_:didPressCommand:)`.

### 6. Microphone (next task, same transport) — DONE (2026-08-16 status)
**Shipped as its own channel and its own seam, not as a `CH_INPUT` sibling:** `CH_MIC = 0x0031` → ocbmd
`forward_mic` → carplayd's dedicated `MIC_INGEST_ADDR = "127.0.0.1:9112"`, kept separate from the `:9110`
HID seam so a mic fault cannot disturb working HID. The "un-gate just the PCM path" route below was not
taken: carplayd builds `mic-uplink-eld`, so both the wired PCM leg and the wireless AAC-ELD encoder are
compiled in. The original plan text below is kept as the record.

Mic is the same host→box→iPhone shape, audio instead of HID, and the box code already exists in
`uplink.rs` (`mic <len>\n<pcm>` → RTP → iPhone). **Wired mic = raw PCM 16 kHz mono big-endian, no eld
encoder** (only wireless AAC-ELD needs eld), so carplayd can do it **without** the eld dependency by
un-gating just the PCM path. Reuse the CH_INPUT sibling (or `CH_MIC`) → ocbmd → carplayd → the PCM uplink
framing. Host mic capture already exists (`MicCapture.swift`). This is a clean Phase-4 once the input
transport (§4) is proven.

### 7. Touchpoints (files)
- `crates/ocbm-proto/src/lib.rs` — `CH_INPUT` + sub-frame consts.
- `box/ocbmd/src/main.rs` — relay `CH_INPUT` → `127.0.0.1:9110`.
- `box/carplayd/src/main.rs` (+ small `input` fn) — ingest → `hid`/`events`; share `W,H` from `load_device_config`.
- Host `OCBM/OCBMClient.swift` (send), `App/AppDelegate.swift` (delegate → OCBM), reuse `CarPlayView.swift` as-is.
- Emitter unchanged: `receiver/hid.rs`, `receiver/events.rs`, `receiver/info.rs`.

### 10.x · Stock runtime observations on the bench (2026-10-07)

Runtime evidence for §10 from a stock (Cinemo) wireless CarPlay session on the gminfo3.7 bench. Extracts and line pointers: `/tmp/ccpa_sess/stock_runtime/` (README.md; radio = logcat, iPhone = idevicesyslog, iPhone clock = radio + 0.90-0.92 s for T1, + 2.41-2.43 s for T2/T3 (radio TIME_SET at radio 21:23:28), + 2.44 s for T5, ≈ + 0.1 s for BG (corrected 2026-10-07, 3-Opus check); the radio clock free-runs without NTP, so the offset is derived per segment from matched stream start/stop pairs).

- **Nav prompt over music (T1).** Stock ramps CarPlay media to 0.2 on `duckAudio`, about 60 ms before the AltAudio SETUP, and disables the GM platform duck. AltAudio is unmuted with no CarAudioFocus request (matches SD:CarPlayAudioManager.java:748-750, "nav requests no focus"). On `unduckAudio` media ramps to 1.0 and the GM platform duck (~-14 dB) is enabled until AltAudio TEARDOWN; full volume returns 1.87-1.90 s after the unduck (n=3).
- **Nav while Siri is recording (T2).** The iPhone drops the prompt itself: `Announcement not spoken, MNAudioCompletionStatus code=Not Played - Busy - Recording` (2 events); no AltAudio stream is opened and nothing is replayed after Siri.
- **Nav during a call (T3).** The iPhone replaces speech with a short tone (`Finished sound effect announcement in 1.74 seconds`). It arrives on AltAudio; stock unmutes it without a focus request; the Harman HAL activates `bus1_navigation_out` with action `MIX` while `bus4_call_out` stays routed, so the tone is mixed over the call and the call's focus is untouched.
- **Call end (T3).** Telephony TEARDOWN → `phoneOwner=NONE` (+0.32 s) → media unmuted and focus regained (+0.33 s from TEARDOWN).
- **Texts, missed call, answered call (T5).** The duck ramp level differs by source (whether it is iOS's duckAudio parameter or a Cinemo choice: UNKNOWN): nav speech gives `onPhoneAudioRampVolume(0.2)` and the SMS alert (iOS system sound `SMSReceived_Alert`, played on AltAudio) gives `0.1` (n=2 each). The Alt path is otherwise the same as T1, with the platform duck at -15.80 dB. Ringing: on `phoneOwner=CONTROLLER`, stock calls `requestFocusWithoutStream(callMode=1)`, which takes GAIN_TRANSIENT `USAGE_NOTIFICATION_RINGTONE` and mutes Media *before* any stream exists. The ringtone (callservicesd `Ringtone` session) then arrives as MainAudio/alert, usage=6, on `bus3_call_ring_out` MIX. On answer, `speechOwner=CONTROLLER` leads to `callMode=2`, a GAIN_TRANSIENT `USAGE_VOICE_COMMUNICATION` request, and Alert being abandoned. Telephony (usage=2, input_preset=7) goes to `bus4_call_out` about 0.8 s after the request. In-call nav prompts are tones on AltAudio (no focus request; `requestAudioFocus(): skipped for Alt` is logged only on the first, answer-time Alt open at radio 21:42:14.001, whose sound effect was interrupted; the later two log `hasFocus(Alt):3` — corrected 2026-10-07, 3-Opus check), no ramp). Media comes back after a missed call 0.15 s after DISCONNECTED and after an answered call 0.28 s after the telephony TEARDOWN (focus regained + unmute; the media stream follows 0.4-0.5 s later). Telecom labels both disconnects `LOCAL`.
- **Backgrounded (stock).** On HOME, stock sends `changeModes` with display owner ACCESSORY ("take screen", `RequestUi=false`); the iPhone stops video (`notifyPhoneVideoStopped`), the surface is released and the HW decoder idles (0 % CPU, Wi-Fi rx 298 kbit/s = audio/control only). On reopen it sends a changeModes UNBORROW (Cinemo log: "untake screen") and video resumes (rx 3.2 Mbit/s). The rx/CPU figures are UNVERIFIED (raw samples not saved). gm_ccpa sends `send_take_screen` only at session start (receiver `session.rs`, at RECORD) and has no background/foreground screen handover; whether the iPhone keeps streaming video while gm_ccpa is backgrounded is UNKNOWN until measured.
