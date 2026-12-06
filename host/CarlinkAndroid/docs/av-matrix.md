# Projection and audio/video matrix

"Code" = behavior present in `:app` source. "Verified" = observed in runtime logs of the 2026-12-06 session ([test-results.md](test-results.md)). Anything else is stated as unverified.

## Projection support

| Protocol | Transport | Code | Verified (2026-12-06) |
|---|---|---|---|
| CarPlay | Wireless (adapter BT + WiFi AP) | Yes (`PM_WIRELESS_CP`) | Yes, both test environments |
| CarPlay | Wired (iPhone cabled to the adapter) | Yes (`PM_WIRED_CP`) | No. iPhone cabled to the adapter produced `PHONE_PRESENT` only; no session started (environment A). Cause unverified; box side, see [`../../../docs/ops/04_OPEN_ITEMS.md`](../../../docs/ops/04_OPEN_ITEMS.md) |
| Android Auto | Wireless | Yes (`PM_WIRELESS_AA`, needs the AA credential in the APK) | Yes, both test environments, Pixel 10 |
| Android Auto | Wired | Yes (`PM_WIRED_AA`) | No (not tested) |

## Video

| Item | Behavior |
|---|---|
| Codecs | H.264 or HEVC; `VideoRenderer` latches the codec from the first parameter set (`VideoCodecs.sniff`). HEVC csd = VPS+SPS+PPS; H.264 csd-0 = SPS, csd-1 = PPS |
| Advertisement | `enablesHEVC` = `VideoCodecs.probe(width, height, fps)` finds an HEVC decoder for the content-area geometry |
| CarPlay observed | Environment A: HEVC. Environment B: H.264 3840x1320 (that environment exposes no HEVC decoder) |
| Android Auto | See [android-auto.md](android-auto.md) |
| Cluster / alt video | `CH_ALT_VIDEO` counted, not decoded; the app declares no alternate video stream |
| Keyframes | `INPUT_KEYFRAME` throttled in `OcbmClient`; requested on epoch open and after overlay close (750 ms watchdog rebuilds the decoder if the frame counter does not advance) |

## CarPlay audio routing in the app

`AudioSeam` receives `SEAM_FORMAT` per stream (`codec`, `rate`, `channels`, `bits`, `audio_type`) and routes by `audio_type`, then by codec:

| `audio_type` | Meaning | Lane | Sink purpose / `AudioAttributes` usage |
|---|---|---|---|
| 0 media, 5 compatibility | Media | `MediaAudioPlayer` | `USAGE_MEDIA`, `CONTENT_TYPE_MUSIC` |
| 1 | Telephony | `VoiceRouter` CALL | `USAGE_VOICE_COMMUNICATION`, idle release 3 s |
| 2 | Speech recognition | `VoiceRouter` ASSISTANT | `USAGE_ASSISTANT`, hold 4 s |
| 3 | Alert | `VoiceRouter` ALERT | `USAGE_VOICE_COMMUNICATION_SIGNALLING`, idle 3 s |
| 4 | Default | `VoiceRouter` NAV if rate >= 44100 Hz and 2 channels, else ASSISTANT | NAV: `USAGE_ASSISTANCE_NAVIGATION_GUIDANCE`, idle 2 s |

Codec dispatch (`AudioDecoders`):

| `SEAM_CODEC` | Id | Handling |
|---|---|---|
| PCM | 0 | Pass-through. Big-endian AirPlay PCM is byte-swapped to little-endian by `AudioSeam`; PCM in `VoiceTag` is always little-endian. Non-16-bit streams are dropped with a diagnostic |
| AAC-LC | 1 | `MediaCodec` AAC, raw access units |
| AAC-ELD | 2 | `MediaCodec` AAC ELD, synthesized AudioSpecificConfig |
| Opus | 3 | Unsupported: dropped with a one-time warning |
| mSBC | 4 | HFP telephony only (`SEAM_PKT_PLAIN`); decoded in `telephony/MsbcFramer.kt` |

`VoiceTag` (12 bytes): `[u32 BE rate][u16 BE channels][u8 audio_type][u8 codec][u32 BE length]` followed by the access unit.

## Box audio presets (box source)

From `crates/vendor/receiver/src/info.rs`; selected by the box, not by the app.

| Transport | Preset | Entries |
|---|---|---|
| Wired | `preset_wired_pcm` | Type 100: output PCM 48 kHz stereo or 16 kHz mono; type 101: output PCM 48 kHz stereo |
| Wireless | `preset_wireless_8` | Type 102 `media` AAC-LC 48 kHz stereo; type 100 `default`/`telephony`/`speechRecognition` AAC-ELD 16 kHz mono; type 100 `alert` and type 101 `default` AAC-ELD 48 kHz stereo; `compatibility` PCM entries on types 100/101 |

Verified: wireless CarPlay audio AAC-LC 48 kHz 2 channels in both environments. Wired CarPlay audio, navigation, Siri and telephony routes: not verified in the 2026-12-06 session.

## Playback

| Item | Behavior (`MediaAudioPlayer`, `VoiceRouter`) |
|---|---|
| Media track | One `AudioTrack` at the stream's rate/channels; buffer 4x minimum, `PERFORMANCE_MODE_NONE`, pre-fill 250 ms before `play()`; rebuilt on `ERROR_DEAD_OBJECT`; underrun count logged |
| Media focus | `AUDIOFOCUS_GAIN` held; focus change maps to gain (duck 0.2, transient or permanent loss 0); effective gain = min(focus gain, commanded duck) |
| Voice sinks | One `AudioTrack` per purpose; `AUDIOFOCUS_GAIN_TRANSIENT` for CALL/ASSISTANT/ALERT, `GAIN_TRANSIENT_MAY_DUCK` for NAV |
| Release after assistant | Transient focus released on: media audible again while suppressed; `CT_UPLINK` off plus 1000 ms grace; idle timers above |
| Resume fade-in | 1000 ms equal-power ramp on the PCM samples after a hard interruption (`ResumeRamp`) |
| Lane overflow | Media and voice pipes drop oldest messages when full |

AAOS audio focus behavior at audio start during Android Auto sessions (MEDIA_PAUSE) is an open item; see [test-results.md](test-results.md).

## Microphone uplink

| Item | Behavior |
|---|---|
| Gate | Box sends `CT_UPLINK` `[0x14][state][rate u32 LE][channels][codec]` (codec byte optional, default 0; 4 = mSBC); capture starts and stops on it; a format or codec change restarts capture |
| CarPlay | PCM S16LE 16 kHz mono on `CH_MIC`, chunked to `MIC_CHUNK` frames under one lock; the box encodes for the phone |
| HFP (Android Auto telephony) | mSBC 60-byte packets, each its own `CH_MIC` message; capture refused for an unknown codec |
| Android Auto | PCM 16 kHz mono on AA's microphone channel (`AaController`) |
| Source | `AudioSource.VOICE_COMMUNICATION`; needs `RECORD_AUDIO`; foreground service types include `microphone` |

Wired CarPlay microphone and HFP/mSBC paths: JVM-tested only (`OcbmMicUplinkTest`, `MicUplinkCodecTest`, `MsbcCodecTest`, `MsbcFramerTest`); not verified on a device in the 2026-12-06 session.

## Metadata

`META_JSON` kinds consumed: `nowPlaying` (title, artist, album, genre, composer, track number/count, app name, playback status), `callState`, `routeGuidance`. `META_ARTWORK` feeds the album-art cache. `META_CMD` (binary plist of an inbound phone command) is parsed by `BinaryPlist`; only `requestUI` is acted on, other verbs are logged and dropped. Metadata updates are coalesced in a fixed window before publishing to the MediaSession (`MetadataCoalescer`).
