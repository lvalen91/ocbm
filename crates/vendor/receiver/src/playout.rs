//! Audio playout timing toward the phone (L14 `POST /feedback`) and the RTSP `FLUSH` forward to the
//! host.
//!
//! Host-first split: the host app plays the audio, so the host owns the playout position. It reports
//! it on `CH_INPUT` as `INPUT_PLAYOUT` (`[0x09][scid u64 LE][sampleTime u32 LE]`, relayed opaquely by
//! ocbmd to carplayd); [`host_report`] records it. The box answers `/feedback` from those reports,
//! falling back per stream to its own RTP receive position (decision D6).
//!
//! DEFAULT IS UNCHANGED ON THE WIRE: [`reply`] returns `None` (the empty `200` the box always sent)
//! until a host has reported a playout position in this session, or the bench lever
//! `CARPLAY_FEEDBACK_TIMING=1` is set. The reply schema is third-party only — LIVI
//! `livi-cp/src/stack/feedback.rs` answers `{streams: [{type, sampleRate, streamConnectionID,
//! timestamp (NTP64), timestampRawNs, sampleTime}]}`; the strings `timestampRawNs`,
//! `streamConnectionID` and `sampleTime` exist in CarPlaySDK but which message owns them is not
//! established (plan U9). Hence opt-in.
//!
//! `FLUSH`: the phone's RTSP `FLUSH` (pause/skip) is answered 200 by the server as before and is
//! additionally forwarded to the host as a `/command`-shaped plist `{type: "flushAudio", params:
//! {source: "rtspFlush", ...}}` on the existing `META_CMD` path, so the app's `flushAudio` handling
//! runs. Range values are copied when the request carries them (`RTP-Info: seq=..;rtptime=..`
//! header, or `flushFromSeq/flushFromTS/flushUntilSeq/flushUntilTS` in a plist body).

use plist::{Dictionary, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

// ---------------------------------------------------------------------------------------------
// FLUSH forward
// ---------------------------------------------------------------------------------------------

/// Plist body keys a FLUSH may carry that are copied verbatim (integers only).
const FLUSH_BODY_KEYS: [&str; 4] = ["flushFromSeq", "flushFromTS", "flushUntilSeq", "flushUntilTS"];

/// Build the `flushAudio` command plist (binary) for one RTSP `FLUSH`.
pub fn flush_command_plist(rtp_info: Option<&str>, body: &[u8]) -> Vec<u8> {
    let mut params = Dictionary::new();
    params.insert("source".into(), Value::String("rtspFlush".into()));
    if let Some(info) = rtp_info {
        params.insert("rtpInfo".into(), Value::String(info.to_string()));
        for part in info.split(';') {
            let Some((k, v)) = part.trim().split_once('=') else { continue };
            let Ok(n) = v.trim().parse::<u64>() else { continue };
            match k.trim() {
                "seq" => params.insert("rtpInfoSeq".into(), Value::from(n)),
                "rtptime" => params.insert("rtpInfoRtptime".into(), Value::from(n)),
                _ => None,
            };
        }
    }
    if !body.is_empty() {
        if let Ok(Value::Dictionary(d)) = Value::from_reader(std::io::Cursor::new(body)) {
            for key in FLUSH_BODY_KEYS {
                if let Some(v) = d.get(key).and_then(Value::as_unsigned_integer) {
                    params.insert(key.into(), Value::from(v));
                }
            }
        }
    }
    let mut top = Dictionary::new();
    top.insert("type".into(), Value::String("flushAudio".into()));
    top.insert("params".into(), Value::Dictionary(params));
    let mut out = Vec::new();
    if plist::to_writer_binary(&mut out, &Value::Dictionary(top)).is_err() {
        out.clear();
    }
    out
}

// ---------------------------------------------------------------------------------------------
// /feedback timing
// ---------------------------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct StreamTiming {
    scid: u64,
    stream_type: i64,
    rate: u32,
    /// Last RTP timestamp received from the phone and when (box-only fallback).
    rx: Option<(u32, Instant)>,
    /// Last host-reported playout sample and when it arrived.
    host: Option<(u32, Instant)>,
}

static STREAMS: Mutex<Vec<StreamTiming>> = Mutex::new(Vec::new());
/// A host reported a playout position in this session: the host opted in to the timed reply.
static HOST_REPORTING: AtomicBool = AtomicBool::new(false);
/// Upper bound on tracked streams (a session has a handful; this only stops unbounded growth if a
/// thread ever failed to unregister).
const MAX_STREAMS: usize = 16;

/// An audio stream thread started.
pub fn register(scid: u64, stream_type: i64, rate: u32) {
    let mut g = crate::plock(&STREAMS);
    g.retain(|s| s.scid != scid);
    if g.len() >= MAX_STREAMS {
        g.remove(0);
    }
    g.push(StreamTiming { scid, stream_type, rate, rx: None, host: None });
}

/// The audio stream thread for `scid` ended.
pub fn unregister(scid: u64) {
    crate::plock(&STREAMS).retain(|s| s.scid != scid);
}

/// An RTP packet with timestamp `ts` arrived for `scid` (header bytes 4..8, plaintext).
pub fn note_rtp(scid: u64, ts: u32) {
    let now = Instant::now();
    if let Some(s) = crate::plock(&STREAMS).iter_mut().find(|s| s.scid == scid) {
        s.rx = Some((ts, now));
    }
}

/// A host `INPUT_PLAYOUT` report: `sample_time` is the RTP sample sounding at the host now.
/// Returns false when no stream with that `scid` is live (the report is dropped).
pub fn host_report(scid: u64, sample_time: u32) -> bool {
    let now = Instant::now();
    let mut g = crate::plock(&STREAMS);
    match g.iter_mut().find(|s| s.scid == scid) {
        Some(s) => {
            s.host = Some((sample_time, now));
            HOST_REPORTING.store(true, Ordering::Release);
            true
        }
        None => false,
    }
}

/// Session ended: the next session starts from the unchanged default again.
pub fn reset_session() {
    HOST_REPORTING.store(false, Ordering::Release);
}

/// Decode `[INPUT_PLAYOUT][scid u64 LE][sampleTime u32 LE]`.
pub fn decode_input_playout(pl: &[u8]) -> Option<(u64, u32)> {
    if pl.len() < 13 {
        return None;
    }
    let scid = u64::from_le_bytes(pl[1..9].try_into().ok()?);
    let st = u32::from_le_bytes(pl[9..13].try_into().ok()?);
    Some((scid, st))
}

/// Extrapolate a sample position taken at `at` to `now` at `rate` Hz (wrapping, like RTP).
fn extrapolate(base: u32, at: Instant, now: Instant, rate: u32) -> u32 {
    let secs = now.saturating_duration_since(at).as_secs_f64();
    base.wrapping_add((secs * f64::from(rate)).round() as u64 as u32)
}

/// Which source answered a stream's `sampleTime`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Source {
    Host,
    BoxRx,
}

/// Pick the sample position for one stream: host report when present, else the box's own RTP
/// receive position, else nothing (the stream is listed without timing).
fn sample_time(s: &StreamTiming, now: Instant) -> Option<(u32, Source)> {
    if let Some((st, at)) = s.host {
        return Some((extrapolate(st, at, now, s.rate), Source::Host));
    }
    s.rx.map(|(ts, at)| (extrapolate(ts, at, now, s.rate), Source::BoxRx))
}

fn ntp64(t: SystemTime) -> u64 {
    const NTP_EPOCH_OFFSET: u64 = 2_208_988_800;
    let d = t.duration_since(UNIX_EPOCH).unwrap_or_default();
    ((d.as_secs() + NTP_EPOCH_OFFSET) << 32) | ((u64::from(d.subsec_nanos()) << 32) / 1_000_000_000)
}

/// Monotonic ns since the first call in this process.
fn mono_ns() -> u64 {
    static START: std::sync::OnceLock<Instant> = std::sync::OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_nanos() as u64
}

/// Build the reply body for `streams` at one instant. Pure; the tests drive it.
fn build_reply(streams: &[StreamTiming], now: Instant, ntp: u64, raw_ns: u64) -> Vec<u8> {
    let list: Vec<Value> = streams
        .iter()
        .map(|s| {
            let mut d = Dictionary::new();
            d.insert("type".into(), Value::from(s.stream_type));
            d.insert("sampleRate".into(), Value::from(u64::from(s.rate)));
            if let Some((st, _)) = sample_time(s, now) {
                d.insert("streamConnectionID".into(), Value::from(s.scid));
                d.insert("timestamp".into(), Value::from(ntp));
                d.insert("timestampRawNs".into(), Value::from(raw_ns));
                d.insert("sampleTime".into(), Value::from(u64::from(st)));
            }
            Value::Dictionary(d)
        })
        .collect();
    let mut top = Dictionary::new();
    top.insert("streams".into(), Value::Array(list));
    let mut out = Vec::new();
    if plist::to_writer_binary(&mut out, &Value::Dictionary(top)).is_err() {
        out.clear();
    }
    out
}

fn lever_on() -> bool {
    std::env::var("CARPLAY_FEEDBACK_TIMING").is_ok_and(|v| v == "1")
}

/// The `/feedback` reply body, or `None` for the unchanged empty `200`.
pub fn reply() -> Option<Vec<u8>> {
    reply_with(HOST_REPORTING.load(Ordering::Acquire) || lever_on())
}

fn reply_with(enabled: bool) -> Option<Vec<u8>> {
    if !enabled {
        return None;
    }
    let g = crate::plock(&STREAMS);
    if g.is_empty() {
        return None;
    }
    let body = build_reply(&g, Instant::now(), ntp64(SystemTime::now()), mono_ns());
    (!body.is_empty()).then_some(body)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn dict(body: &[u8]) -> Dictionary {
        Value::from_reader(std::io::Cursor::new(body)).unwrap().into_dictionary().unwrap()
    }

    #[test]
    fn flush_forward_is_a_flush_audio_command_with_the_range_when_present() {
        let bare = dict(&flush_command_plist(None, &[]));
        assert_eq!(bare.get("type").and_then(Value::as_string), Some("flushAudio"));
        let p = bare.get("params").and_then(Value::as_dictionary).unwrap();
        assert_eq!(p.get("source").and_then(Value::as_string), Some("rtspFlush"));
        assert_eq!(p.len(), 1);

        let hdr = dict(&flush_command_plist(Some("seq=4660;rtptime=305419896"), &[]));
        let p = hdr.get("params").and_then(Value::as_dictionary).unwrap();
        assert_eq!(p.get("rtpInfoSeq").and_then(Value::as_unsigned_integer), Some(4660));
        assert_eq!(p.get("rtpInfoRtptime").and_then(Value::as_unsigned_integer), Some(305_419_896));

        let mut b = Dictionary::new();
        b.insert("flushUntilTS".into(), Value::from(1000u64));
        b.insert("flushUntilSeq".into(), Value::from(7u64));
        b.insert("other".into(), Value::from(1u64));
        let mut body = Vec::new();
        plist::to_writer_binary(&mut body, &Value::Dictionary(b)).unwrap();
        let p = dict(&flush_command_plist(None, &body));
        let p = p.get("params").and_then(Value::as_dictionary).unwrap();
        assert_eq!(p.get("flushUntilTS").and_then(Value::as_unsigned_integer), Some(1000));
        assert_eq!(p.get("flushUntilSeq").and_then(Value::as_unsigned_integer), Some(7));
        assert!(p.get("other").is_none());
        // Garbage body: still a flush, just without range keys.
        let p = dict(&flush_command_plist(None, b"not a plist"));
        assert_eq!(p.get("params").and_then(Value::as_dictionary).unwrap().len(), 1);
    }

    #[test]
    fn default_reply_is_none_so_the_empty_200_is_unchanged() {
        assert_eq!(reply_with(false), None);
    }

    #[test]
    fn host_report_wins_over_box_rx_and_both_extrapolate() {
        let t0 = Instant::now();
        let later = t0 + Duration::from_millis(500);
        let mut s = StreamTiming {
            scid: 9,
            stream_type: 102,
            rate: 48_000,
            rx: Some((1_000, t0)),
            host: None,
        };
        assert_eq!(sample_time(&s, later), Some((25_000, Source::BoxRx)));
        s.host = Some((u32::MAX - 999, t0));
        // Wraps like an RTP timestamp.
        assert_eq!(sample_time(&s, later), Some((23_000, Source::Host)));
        s.host = None;
        s.rx = None;
        assert_eq!(sample_time(&s, later), None);
    }

    #[test]
    fn reply_lists_every_stream_and_times_only_those_with_a_position() {
        let now = Instant::now();
        let streams = vec![
            StreamTiming { scid: 1, stream_type: 102, rate: 44_100, rx: Some((10, now)), host: None },
            StreamTiming { scid: 2, stream_type: 100, rate: 16_000, rx: None, host: None },
        ];
        let d = dict(&build_reply(&streams, now, 0xABCD_0000_0000_0001, 77));
        let list = d.get("streams").and_then(Value::as_array).unwrap();
        assert_eq!(list.len(), 2);
        let a = list[0].as_dictionary().unwrap();
        assert_eq!(a.get("type").and_then(Value::as_signed_integer), Some(102));
        assert_eq!(a.get("sampleRate").and_then(Value::as_unsigned_integer), Some(44_100));
        assert_eq!(a.get("streamConnectionID").and_then(Value::as_unsigned_integer), Some(1));
        assert_eq!(a.get("sampleTime").and_then(Value::as_unsigned_integer), Some(10));
        assert_eq!(a.get("timestampRawNs").and_then(Value::as_unsigned_integer), Some(77));
        assert_eq!(a.get("timestamp").and_then(Value::as_unsigned_integer), Some(0xABCD_0000_0000_0001));
        let b = list[1].as_dictionary().unwrap();
        assert!(b.get("sampleTime").is_none() && b.get("timestamp").is_none());
    }

    #[test]
    fn input_playout_decodes_and_reports_reach_only_live_streams() {
        let mut pl = vec![0x09];
        pl.extend_from_slice(&0x1122_3344_5566_7788u64.to_le_bytes());
        pl.extend_from_slice(&0xDEAD_BEEFu32.to_le_bytes());
        assert_eq!(decode_input_playout(&pl), Some((0x1122_3344_5566_7788, 0xDEAD_BEEF)));
        assert_eq!(decode_input_playout(&pl[..12]), None);

        let scid = 0x5EED_0000_0000_0042;
        assert!(!host_report(scid, 1), "no live stream with that scid");
        register(scid, 102, 48_000);
        note_rtp(scid, 480);
        assert!(host_report(scid, 400));
        unregister(scid);
        assert!(!host_report(scid, 1));
    }

    #[test]
    fn ntp64_carries_the_1900_epoch() {
        assert_eq!(ntp64(UNIX_EPOCH) >> 32, 2_208_988_800);
    }
}
