//! Generic DataStream relay (plan item G3): type-130 RemoteControlSession streams whose
//! `clientTypeUUID` the app listed are carried to the host unparsed.
//!
//! The box does the parts the host cannot: the dedicated socket, the per-stream key schedule and
//! the frame codec. It decrypts each RCS message and hands the envelope fields and the payload
//! bytes to the host; it frames, encrypts and writes what the host sends back. It reads no
//! payload: no OPACK, no protocol command, no value is known here.
//!
//! Armed per control connection from the pushed top-level
//! `data_streams: {relay: [<clientTypeUUID>, …]}` ([`parse_data_streams`], [`set_relay_types`]).
//! Absent or empty = nothing is relayed and the type-130 arm is the iAP-only arm it was.
//!
//! # Seam (carplayd `127.0.0.1:9118` ↔ ocbmd ↔ host, `CH_DATASTREAM`)
//!
//! ocbmd is a byte pipe (the `CH_RTSP` pattern); framing is endpoint to endpoint:
//! `[u32 BE "DSTR"][u32 BE len][msg]`, `len` ≤ [`SEAM_MAX`]. Messages, all fields big-endian:
//!
//! ```text
//! 0x01 DS_OPEN   box→host  [stream u32][session u32][clientTypeUUID, 36 ASCII, upper case]
//! 0x02 DS_CLOSE  box→host  [stream u32][reason u8]            0 = the stream ended
//! 0x03 DS_DATA   both      [stream u32][kind 4CC][type 4CC][messageID u64][status u32][payload]
//! 0x04 DS_ERR    box→host  [stream u32][code u8]              a host DS_DATA that was not sent
//! ```
//!
//! `stream` is the SETUP answer's `streamID`. box→host `DS_DATA` carries the phone's envelope
//! fields as received; host→box `DS_DATA` is framed with exactly the fields given
//! (`datastream::envelope`). The values mirror `ocbm_proto::DS_*` (this crate does not link
//! ocbm-proto; `box/carplayd` asserts they agree).

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use rtsp::control::{ControlChannel, ControlKeys};

use crate::datastream::{self, HEADER_LEN, KIND_ASYN, KIND_RPLY, KIND_SYNC, MAX_RCS};

/// The iAP RCS client type (docs/carplay/05_METADATA_AND_CONTROLS.md §1.2). Never relayed: its
/// stream is the box-local iAP2 link.
pub const IAP_CLIENT_TYPE: &str = "E9459FD0-BCAD-4C45-820F-1E72447EF2F2";

/// Loopback seam ocbmd connects to.
pub const SEAM_ADDR: &str = "127.0.0.1:9118";
/// `"DSTR"`.
pub const SEAM_MAGIC: u32 = 0x4453_5452;
/// Largest seam message.
pub const SEAM_MAX: usize = 512 * 1024;

pub const DS_OPEN: u8 = 0x01;
pub const DS_CLOSE: u8 = 0x02;
pub const DS_DATA: u8 = 0x03;
pub const DS_ERR: u8 = 0x04;

/// `DS_ERR` codes.
pub const ERR_NO_STREAM: u8 = 1;
pub const ERR_MALFORMED: u8 = 2;
pub const ERR_WRITE_FAILED: u8 = 3;
pub const ERR_QUEUE_FULL: u8 = 4;
pub const ERR_TOO_LARGE: u8 = 5;

/// Entries a pushed `data_streams.relay` list may hold.
pub const MAX_RELAY_TYPES: usize = 8;
/// Bytes of host messages one stream may hold unsent.
pub const TX_QUEUE_CAP: usize = 1024 * 1024;

/// `DS_DATA` bytes before the payload: op, stream, kind, type, message id, status.
pub const DATA_HEADER_LEN: usize = 1 + 4 + 4 + 4 + 8 + 4;

// ---- pushed configuration ----------------------------------------------------------------------

/// `8-4-4-4-12` hexadecimal.
fn is_uuid(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 36
        && b.iter().enumerate().all(|(i, c)| match i {
            8 | 13 | 18 | 23 => *c == b'-',
            _ => c.is_ascii_hexdigit(),
        })
}

/// Entries a pushed `data_streams.relay_unlisted_except` list may hold.
pub const MAX_EXCEPT_TYPES: usize = 16;

/// A validated `data_streams` block.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RelayConfig {
    /// `relay`: the client types to relay, upper case, in the order given.
    pub types: Vec<String>,
    /// `relay_unlisted_except`: `Some` = every type-130 stream whose `clientTypeUUID` is a UUID,
    /// is not the iAP client type and is not in this list (upper case) is relayed as well.
    /// `None` (key absent) = only `types` are relayed.
    ///
    /// Why this is on the box: admission of a type-130 stream is decided in the box's SETUP
    /// answer (transport token + dedicated socket), before the host sees anything, and a client
    /// type whose UUID no source gives cannot be listed in `relay`. The app pushes the list of
    /// client types it knows and does not want (step D7, uiSync client-type capture); the box
    /// still reads no payload.
    pub unlisted_except: Option<Vec<String>>,
}

/// Validate a pushed `data_streams` block. `Ok` = the client types to relay, upper case, in the
/// order given. `Err` = why the whole block is refused (nothing is relayed). A null block is empty.
pub fn parse_data_streams(v: &serde_yaml::Value) -> Result<Vec<String>, String> {
    parse_relay_config(v).map(|c| c.types)
}

/// [`parse_data_streams`] with the `relay_unlisted_except` key.
pub fn parse_relay_config(v: &serde_yaml::Value) -> Result<RelayConfig, String> {
    if v.is_null() {
        return Ok(RelayConfig::default());
    }
    let map = v.as_mapping().ok_or_else(|| "not a mapping".to_string())?;
    let mut out: Vec<String> = Vec::new();
    let mut except: Option<Vec<String>> = None;
    for (k, val) in map {
        match k.as_str() {
            Some("relay_unlisted_except") => {
                // A null value is the empty list: the key's presence arms the admission.
                let mut list_out: Vec<String> = Vec::new();
                if !val.is_null() {
                    let list = val.as_sequence().ok_or_else(|| "relay_unlisted_except is not a list".to_string())?;
                    if list.len() > MAX_EXCEPT_TYPES {
                        return Err(format!(
                            "relay_unlisted_except lists {} client types (limit {MAX_EXCEPT_TYPES})",
                            list.len()
                        ));
                    }
                    for item in list {
                        let s = item
                            .as_str()
                            .ok_or_else(|| format!("relay_unlisted_except entry is not a string ({item:?})"))?;
                        if !is_uuid(s) {
                            return Err(format!("relay_unlisted_except entry {s:?} is not a UUID"));
                        }
                        let u = s.to_ascii_uppercase();
                        if list_out.contains(&u) {
                            return Err(format!("relay_unlisted_except lists {u} twice"));
                        }
                        list_out.push(u);
                    }
                }
                except = Some(list_out);
            }
            Some("relay") => {
                if val.is_null() {
                    continue;
                }
                let list = val.as_sequence().ok_or_else(|| "relay is not a list".to_string())?;
                if list.len() > MAX_RELAY_TYPES {
                    return Err(format!("relay lists {} client types (limit {MAX_RELAY_TYPES})", list.len()));
                }
                for item in list {
                    let s = item.as_str().ok_or_else(|| format!("relay entry is not a string ({item:?})"))?;
                    if !is_uuid(s) {
                        return Err(format!("relay entry {s:?} is not a UUID"));
                    }
                    let u = s.to_ascii_uppercase();
                    if u == IAP_CLIENT_TYPE {
                        return Err("relay lists the iAP client type".to_string());
                    }
                    if out.contains(&u) {
                        return Err(format!("relay lists {u} twice"));
                    }
                    out.push(u);
                }
            }
            Some(other) => return Err(format!("unknown key {other:?}")),
            None => return Err(format!("non-string key {k:?}")),
        }
    }
    Ok(RelayConfig { types: out, unlisted_except: except })
}

static RELAY_TYPES: Mutex<Vec<String>> = Mutex::new(Vec::new());
static RELAY_UNLISTED_EXCEPT: Mutex<Option<Vec<String>>> = Mutex::new(None);

/// Arm the unlisted-type admission for the connection about to be served (`None` = off).
pub fn set_relay_unlisted_except(except: Option<Vec<String>>) {
    *crate::plock(&RELAY_UNLISTED_EXCEPT) = except;
}

pub fn relay_unlisted_except() -> Option<Vec<String>> {
    crate::plock(&RELAY_UNLISTED_EXCEPT).clone()
}

/// Whether this client type is in the pushed `relay` list.
pub fn listed(client_type_uuid: &str) -> bool {
    let u = client_type_uuid.trim();
    !u.is_empty() && crate::plock(&RELAY_TYPES).iter().any(|t| t.eq_ignore_ascii_case(u))
}

/// Arm the relay list for the connection about to be served (empty = off).
pub fn set_relay_types(types: Vec<String>) {
    *crate::plock(&RELAY_TYPES) = types;
}

pub fn relay_types() -> Vec<String> {
    crate::plock(&RELAY_TYPES).clone()
}

/// Whether a type-130 stream of this client type is relayed to the host.
pub fn relays(client_type_uuid: &str) -> bool {
    let u = client_type_uuid.trim();
    if listed(u) {
        return true;
    }
    // Unlisted admission: a well-formed UUID that is neither the iAP client type (the box-local
    // iAP2 link) nor one the app excluded.
    match crate::plock(&RELAY_UNLISTED_EXCEPT).as_ref() {
        Some(except) => {
            is_uuid(u) && !u.eq_ignore_ascii_case(IAP_CLIENT_TYPE) && !except.iter().any(|t| t.eq_ignore_ascii_case(u))
        }
        None => false,
    }
}

/// Whether a type-130 stream request enters the DataStream arm. `wireless_metadata` =
/// `CARPLAY_WIRELESS_METADATA` is set (the arm's gate without a relay list; unchanged). A listed
/// client type is admitted on either transport; nothing else is added.
pub fn admits_130(wireless_metadata: bool, relayed: bool) -> bool {
    wireless_metadata || relayed
}

// ---- seam messages -----------------------------------------------------------------------------

fn head(op: u8, stream: u32, extra: usize) -> Vec<u8> {
    let mut m = Vec::with_capacity(5 + extra);
    m.push(op);
    m.extend_from_slice(&stream.to_be_bytes());
    m
}

pub fn msg_open(stream: u32, session: u32, client_type: &str) -> Vec<u8> {
    let mut m = head(DS_OPEN, stream, 4 + client_type.len());
    m.extend_from_slice(&session.to_be_bytes());
    m.extend_from_slice(client_type.to_ascii_uppercase().as_bytes());
    m
}

pub fn msg_close(stream: u32, reason: u8) -> Vec<u8> {
    let mut m = head(DS_CLOSE, stream, 1);
    m.push(reason);
    m
}

pub fn msg_err(stream: u32, code: u8) -> Vec<u8> {
    let mut m = head(DS_ERR, stream, 1);
    m.push(code);
    m
}

/// box→host `DS_DATA` for one complete RCS message (32-byte envelope + payload). `None` when the
/// envelope does not parse (`datastream::unwrap`).
pub fn msg_data(stream: u32, rcs_message: &[u8]) -> Option<Vec<u8>> {
    let f = datastream::unwrap(rcs_message)?;
    let mut m = head(DS_DATA, stream, DATA_HEADER_LEN - 5 + f.payload.len());
    m.extend_from_slice(&f.kind);
    m.extend_from_slice(&f.msg_type);
    m.extend_from_slice(&f.message_id.to_be_bytes());
    m.extend_from_slice(&f.status.to_be_bytes());
    m.extend_from_slice(f.payload);
    Some(m)
}

/// A host→box `DS_DATA`, split. The payload is not looked at.
#[derive(Debug, PartialEq, Eq)]
pub struct HostData<'a> {
    pub stream: u32,
    pub kind: [u8; 4],
    pub msg_type: [u8; 4],
    pub message_id: u64,
    pub status: u32,
    pub payload: &'a [u8],
}

impl HostData<'_> {
    /// The RCS message to encrypt and write.
    pub fn rcs_message(&self) -> Vec<u8> {
        datastream::envelope(&self.kind, &self.msg_type, self.message_id, self.status, self.payload)
    }
}

/// Split one seam message from the host. `Err((stream, code))` = the `DS_ERR` to report
/// (`stream` 0 when the message is too short to name one).
pub fn parse_host(msg: &[u8]) -> Result<HostData<'_>, (u32, u8)> {
    if msg.len() < 5 {
        return Err((0, ERR_MALFORMED));
    }
    let stream = u32::from_be_bytes([msg[1], msg[2], msg[3], msg[4]]);
    if msg[0] != DS_DATA || msg.len() < DATA_HEADER_LEN {
        return Err((stream, ERR_MALFORMED));
    }
    let four = |at: usize| [msg[at], msg[at + 1], msg[at + 2], msg[at + 3]];
    let kind = four(5);
    // The three kinds the peer's receiver accepts; anything else is refused there with kFormatErr.
    if &kind != KIND_ASYN && &kind != KIND_SYNC && &kind != KIND_RPLY {
        return Err((stream, ERR_MALFORMED));
    }
    let mut id = [0u8; 8];
    id.copy_from_slice(&msg[13..21]);
    let payload = &msg[DATA_HEADER_LEN..];
    if HEADER_LEN + payload.len() > MAX_RCS {
        return Err((stream, ERR_TOO_LARGE));
    }
    Ok(HostData {
        stream,
        kind,
        msg_type: four(9),
        message_id: u64::from_be_bytes(id),
        status: u32::from_be_bytes(four(21)),
        payload,
    })
}

/// Frame one message for the seam.
pub fn frame_msg(msg: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(8 + msg.len());
    out.extend_from_slice(&SEAM_MAGIC.to_be_bytes());
    out.extend_from_slice(&(msg.len() as u32).to_be_bytes());
    out.extend_from_slice(msg);
    out
}

/// Streaming seam decoder; resyncs on the magic (the `relay::FrameBuf` rules).
#[derive(Default)]
pub struct FrameBuf {
    buf: Vec<u8>,
}

impl FrameBuf {
    pub fn push(&mut self, data: &[u8]) {
        self.buf.extend_from_slice(data);
    }

    /// The next complete message; `None` = more bytes are needed.
    #[allow(clippy::should_implement_trait)]
    pub fn next(&mut self) -> Option<Vec<u8>> {
        let magic = SEAM_MAGIC.to_be_bytes();
        loop {
            match self.buf.windows(4).position(|w| w == magic) {
                Some(0) => {}
                Some(n) => {
                    self.buf.drain(..n);
                }
                None => {
                    let keep = self.buf.len().min(3);
                    self.buf.drain(..self.buf.len() - keep);
                    return None;
                }
            }
            if self.buf.len() < 8 {
                return None;
            }
            let len = u32::from_be_bytes([self.buf[4], self.buf[5], self.buf[6], self.buf[7]]) as usize;
            if len > SEAM_MAX {
                self.buf.drain(..1);
                continue;
            }
            if self.buf.len() < 8 + len {
                return None;
            }
            let msg = self.buf[8..8 + len].to_vec();
            self.buf.drain(..8 + len);
            return Some(msg);
        }
    }
}

// ---- seam connection ---------------------------------------------------------------------------

static SEAM_TX: Mutex<Option<TcpStream>> = Mutex::new(None);
static SEAM_GEN: AtomicU32 = AtomicU32::new(0);
/// box→host messages that found no seam.
static SEAM_DROPPED: AtomicU32 = AtomicU32::new(0);

fn seam_send(msg: &[u8]) -> bool {
    let framed = frame_msg(msg);
    let mut g = crate::plock(&SEAM_TX);
    match g.as_mut().map(|s| s.write_all(&framed)) {
        Some(Ok(())) => true,
        Some(Err(e)) => {
            eprintln!("[ds-relay] seam write failed ({e}) — dropping the ocbmd connection");
            *g = None;
            false
        }
        None => {
            let n = SEAM_DROPPED.fetch_add(1, Ordering::Relaxed) + 1;
            if n == 1 || n.is_multiple_of(64) {
                eprintln!("[ds-relay] no host on the seam — {n} messages not delivered");
            }
            false
        }
    }
}

/// Bind [`SEAM_ADDR`] and serve it. Called once at carplayd start.
pub fn start_listener() {
    match TcpListener::bind(SEAM_ADDR) {
        Ok(l) => {
            eprintln!("[ds-relay] DataStream relay seam listening on {SEAM_ADDR}");
            serve(l);
        }
        Err(e) => eprintln!("[ds-relay] bind {SEAM_ADDR} failed: {e} — DataStream relay unavailable"),
    }
}

/// Accept seam connections on `listener` (its own thread). A new connection replaces the old one
/// and is told every stream that is open.
pub fn serve(listener: TcpListener) {
    std::thread::spawn(move || {
        for conn in listener.incoming() {
            let s = match conn {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("[ds-relay] accept failed: {e}");
                    std::thread::sleep(Duration::from_millis(100));
                    continue;
                }
            };
            let _ = s.set_nodelay(true);
            let _ = s.set_write_timeout(Some(Duration::from_secs(2)));
            let Ok(reader) = s.try_clone() else { continue };
            let gen = {
                let mut g = crate::plock(&SEAM_TX);
                let gen = SEAM_GEN.fetch_add(1, Ordering::Relaxed) + 1;
                *g = Some(s);
                gen
            };
            eprintln!("[ds-relay] ocbmd connected to the seam (gen {gen})");
            let open: Vec<Vec<u8>> = crate::plock(&STREAMS)
                .iter()
                .map(|e| msg_open(e.id, e.session, &e.client_type))
                .collect();
            for m in open {
                seam_send(&m);
            }
            std::thread::spawn(move || read_seam(reader, gen));
        }
    });
}

fn read_seam(mut s: TcpStream, gen: u32) {
    let mut fb = FrameBuf::default();
    let mut tmp = [0u8; 16384];
    loop {
        match s.read(&mut tmp) {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                fb.push(&tmp[..n]);
                while let Some(msg) = fb.next() {
                    host_message(&msg);
                }
            }
        }
    }
    let mut g = crate::plock(&SEAM_TX);
    if SEAM_GEN.load(Ordering::Relaxed) == gen {
        *g = None;
        eprintln!("[ds-relay] ocbmd left the seam (gen {gen})");
    }
}

// ---- streams -----------------------------------------------------------------------------------

struct Entry {
    id: u32,
    session: u32,
    client_type: String,
    /// The writer thread's queue, once the stream's key schedule is known.
    tx: Option<Sender<Vec<u8>>>,
    queued: Arc<AtomicUsize>,
}

static STREAMS: Mutex<Vec<Entry>> = Mutex::new(Vec::new());

/// One seam message from the host: frame it and queue it on its stream.
pub fn host_message(msg: &[u8]) {
    let data = match parse_host(msg) {
        Ok(d) => d,
        Err((stream, code)) => {
            eprintln!("[ds-relay] host message REFUSED ({} B, stream {stream}): code {code}", msg.len());
            seam_send(&msg_err(stream, code));
            return;
        }
    };
    let rcs = data.rcs_message();
    let code = {
        let streams = crate::plock(&STREAMS);
        match streams.iter().find(|e| e.id == data.stream).and_then(|e| e.tx.as_ref().map(|tx| (tx, &e.queued))) {
            None => ERR_NO_STREAM,
            Some((_, queued)) if queued.load(Ordering::Relaxed) + rcs.len() > TX_QUEUE_CAP => ERR_QUEUE_FULL,
            Some((tx, queued)) => {
                queued.fetch_add(rcs.len(), Ordering::Relaxed);
                if tx.send(rcs).is_ok() {
                    return;
                }
                ERR_WRITE_FAILED
            }
        }
    };
    eprintln!("[ds-relay] host message for stream {} not sent: code {code}", data.stream);
    seam_send(&msg_err(data.stream, code));
}

/// Lifetime of one relayed DataStream connection, held by its reader thread.
pub struct Stream {
    id: u32,
    rx_messages: u64,
    rx_bytes: u64,
    unparsed: u64,
}

impl Stream {
    /// Call at accept. Reports `DS_OPEN`.
    pub fn accepted(id: u32, session: u32, client_type: &str) -> Self {
        let client_type = client_type.trim().to_ascii_uppercase();
        seam_send(&msg_open(id, session, &client_type));
        eprintln!("[ds-relay] stream {id} open: clientType {client_type} session {session}");
        crate::plock(&STREAMS).push(Entry {
            id,
            session,
            client_type,
            tx: None,
            queued: Arc::new(AtomicUsize::new(0)),
        });
        Self { id, rx_messages: 0, rx_bytes: 0, unparsed: 0 }
    }

    /// The stream's key schedule is known: start its writer. Host messages are encrypted and
    /// written by that thread, in arrival order, so the seam reader never waits on the phone.
    pub fn register_sink(&mut self, mut sock: TcpStream, keys: ControlKeys) {
        let (tx, rx) = channel::<Vec<u8>>();
        let id = self.id;
        let queued = {
            let mut streams = crate::plock(&STREAMS);
            let Some(e) = streams.iter_mut().find(|e| e.id == id) else { return };
            e.tx = Some(tx);
            e.queued.clone()
        };
        std::thread::spawn(move || {
            let mut chan = ControlChannel::new(keys);
            let (mut messages, mut bytes) = (0u64, 0u64);
            for rcs in rx {
                let framed = chan.encrypt_frame(&rcs);
                let sent = datastream::write_all_retrying(&mut sock, &framed);
                queued.fetch_sub(rcs.len(), Ordering::Relaxed);
                if let Err(e) = sent {
                    // The write counter is already advanced: the stream cannot continue.
                    eprintln!("[ds-relay] stream {id} TX failed: {e} — closing the stream");
                    let _ = sock.shutdown(std::net::Shutdown::Both);
                    seam_send(&msg_err(id, ERR_WRITE_FAILED));
                    break;
                }
                messages += 1;
                bytes += rcs.len() as u64;
                if crate::events::events_log() {
                    eprintln!("[ds-relay] stream {id} TX {} B ({} B on wire)", rcs.len(), framed.len());
                }
            }
            eprintln!("[ds-relay] stream {id} writer ended: {messages} messages, {bytes} B");
        });
    }

    /// One complete decrypted RCS message (32-byte envelope + payload) from the phone.
    pub fn on_message(&mut self, message: &[u8]) {
        self.rx_messages += 1;
        self.rx_bytes += message.len() as u64;
        match msg_data(self.id, message) {
            Some(m) => {
                if crate::events::events_log() {
                    eprintln!("[ds-relay] stream {} RX {} B", self.id, message.len());
                }
                seam_send(&m);
            }
            None => {
                self.unparsed += 1;
                eprintln!(
                    "[ds-relay] stream {} RX {} B — RCS envelope did not parse; first bytes {:02x?} — not relayed",
                    self.id,
                    message.len(),
                    &message[..message.len().min(48)]
                );
            }
        }
    }
}

impl Drop for Stream {
    fn drop(&mut self) {
        // Removing the entry drops the queue's sender: the writer thread ends.
        crate::plock(&STREAMS).retain(|e| e.id != self.id);
        eprintln!(
            "[ds-relay] stream {} ended: {} messages, {} B received ({} without an envelope)",
            self.id, self.rx_messages, self.rx_bytes, self.unparsed
        );
        seam_send(&msg_close(self.id, 0));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const HIGH: &str = "FF4A6720-F2BE-4F56-A3E1-DB3B4E37D634";
    const LOW: &str = "3E2F3C61-AAD0-42CB-A8AA-BF22186DA62E";

    fn yaml(s: &str) -> serde_yaml::Value {
        serde_yaml::from_str(s).expect("yaml")
    }

    #[test]
    fn the_relay_list_is_taken_as_pushed_and_refused_whole_when_malformed() {
        assert_eq!(parse_data_streams(&yaml("~")), Ok(vec![]));
        assert_eq!(parse_data_streams(&yaml("{}")), Ok(vec![]));
        assert_eq!(parse_data_streams(&yaml("relay: []")), Ok(vec![]));
        assert_eq!(parse_data_streams(&yaml("relay:")), Ok(vec![]));
        assert_eq!(
            parse_data_streams(&yaml(&format!("relay: [{HIGH}, {}]", LOW.to_lowercase()))),
            Ok(vec![HIGH.to_string(), LOW.to_string()])
        );
        for bad in [
            "true",
            "[a]",
            "relay: yes",
            "relay: {a: 1}",
            "relay: [1]",
            "relay: [not-a-uuid]",
            "relay: [FF4A6720-F2BE-4F56-A3E1-DB3B4E37D63]",
            "relay: [FF4A6720-F2BE-4F56-A3E1-DB3B4E37D63Z]",
            "relay: [FF4A6720F2BE-4F56-A3E1-DB3B4E37D6340]",
            &format!("relay: [{HIGH}, {HIGH}]"),
            &format!("relay: [{HIGH}, {}]", HIGH.to_lowercase()),
            &format!("relay: [{IAP_CLIENT_TYPE}]"),
            &format!("relay: [{HIGH}]\nother: 1"),
            &format!("Relay: [{HIGH}]"),
            &format!("1: [{HIGH}]"),
        ] {
            assert!(parse_data_streams(&yaml(bad)).is_err(), "{bad}");
        }
        let nine: Vec<String> = (0..9).map(|i| format!("0000000{i}-0000-4000-8000-000000000000")).collect();
        assert!(parse_data_streams(&yaml(&format!("relay: [{}]", nine.join(", ")))).is_err());
        assert!(parse_data_streams(&yaml(&format!("relay: [{}]", nine[..8].join(", ")))).is_ok());
    }

    #[test]
    fn relay_unlisted_except_is_absent_unless_pushed() {
        let cfg = |s: &str| parse_relay_config(&yaml(s));
        assert_eq!(cfg("~"), Ok(RelayConfig::default()));
        assert_eq!(cfg(&format!("relay: [{HIGH}]")).unwrap().unlisted_except, None);
        // Present with no entries arms the admission with an empty exception list.
        assert_eq!(cfg("relay_unlisted_except:").unwrap().unlisted_except, Some(vec![]));
        assert_eq!(cfg("relay_unlisted_except: []").unwrap().unlisted_except, Some(vec![]));
        let both = cfg(&format!("relay: [{HIGH}]\nrelay_unlisted_except: [{}]", LOW.to_lowercase())).unwrap();
        assert_eq!(both.types, vec![HIGH.to_string()]);
        assert_eq!(both.unlisted_except, Some(vec![LOW.to_string()]));
        // The iAP client type may be named in the exception list (it is never relayed anyway).
        assert!(cfg(&format!("relay_unlisted_except: [{IAP_CLIENT_TYPE}]")).is_ok());
        for bad in [
            "relay_unlisted_except: yes",
            "relay_unlisted_except: [1]",
            "relay_unlisted_except: [not-a-uuid]",
            &format!("relay_unlisted_except: [{LOW}, {LOW}]"),
        ] {
            assert!(cfg(bad).is_err(), "{bad}");
            assert!(parse_data_streams(&yaml(bad)).is_err(), "{bad}: the whole block is refused");
        }
        let many: Vec<String> = (0..17).map(|i| format!("000000{i:02}-0000-4000-8000-000000000000")).collect();
        assert!(cfg(&format!("relay_unlisted_except: [{}]", many.join(", "))).is_err());
        assert!(cfg(&format!("relay_unlisted_except: [{}]", many[..16].join(", "))).is_ok());
    }

    #[test]
    fn admission_is_the_pre_existing_gate_plus_listed_types() {
        // No list: exactly the env gate, for every client type.
        for relayed in [false] {
            assert!(!admits_130(false, relayed));
            assert!(admits_130(true, relayed));
        }
        // Listed: admitted on either transport.
        assert!(admits_130(false, true) && admits_130(true, true));
    }

    #[test]
    fn messages_have_the_documented_layout() {
        assert_eq!(SEAM_MAGIC.to_be_bytes(), *b"DSTR");
        let open = msg_open(7, 3, &LOW.to_lowercase());
        assert_eq!(open[..9], [DS_OPEN, 0, 0, 0, 7, 0, 0, 0, 3]);
        assert_eq!(&open[9..], LOW.as_bytes());
        assert_eq!(msg_close(0x0102_0304, 0), [DS_CLOSE, 1, 2, 3, 4, 0]);
        assert_eq!(msg_err(9, ERR_NO_STREAM), [DS_ERR, 0, 0, 0, 9, ERR_NO_STREAM]);
        assert_eq!(frame_msg(&[0xAA, 0xBB]), [b'D', b'S', b'T', b'R', 0, 0, 0, 2, 0xAA, 0xBB]);
    }

    #[test]
    fn a_phone_message_is_relayed_with_its_envelope_fields_and_payload_unchanged() {
        let rcs = datastream::envelope(b"sync", b"comm", 0x1122_3344_5566_7788, 0xFFFF_E5C9, &[0xE0, 0x00, 0xFF]);
        let m = msg_data(5, &rcs).expect("envelope");
        assert_eq!(m[0], DS_DATA);
        assert_eq!(m[1..5], [0, 0, 0, 5]);
        assert_eq!(&m[5..9], b"sync");
        assert_eq!(&m[9..13], b"comm");
        assert_eq!(m[13..21], 0x1122_3344_5566_7788u64.to_be_bytes());
        assert_eq!(m[21..25], 0xFFFF_E5C9u32.to_be_bytes());
        assert_eq!(&m[DATA_HEADER_LEN..], &[0xE0, 0x00, 0xFF]);
        // Not an RCS message: nothing to relay.
        assert_eq!(msg_data(5, &[1, 2, 3]), None);
        let mut bad_kind = rcs.clone();
        bad_kind[4..8].copy_from_slice(b"what");
        assert_eq!(msg_data(5, &bad_kind), None);
    }

    #[test]
    fn a_host_message_is_framed_with_exactly_the_fields_given() {
        let mut m = vec![DS_DATA, 0, 0, 0, 5];
        m.extend_from_slice(b"asyn");
        m.extend_from_slice(b"cmnd");
        m.extend_from_slice(&0u64.to_be_bytes());
        m.extend_from_slice(&0u32.to_be_bytes());
        m.extend_from_slice(&[9, 8, 7]);
        let d = parse_host(&m).expect("parses");
        assert_eq!((d.stream, &d.kind, &d.msg_type, d.message_id, d.status, d.payload), (5, b"asyn", b"cmnd", 0, 0, &[9u8, 8, 7][..]));
        // Same bytes as the iAP path's envelope for the same payload.
        assert_eq!(d.rcs_message(), datastream::wrap(&[9, 8, 7]));

        let mut reply = vec![DS_DATA, 0, 0, 1, 0];
        reply.extend_from_slice(b"rply");
        reply.extend_from_slice(b"comm");
        reply.extend_from_slice(&0xABCDu64.to_be_bytes());
        reply.extend_from_slice(&0xFFFF_E5C9u32.to_be_bytes());
        let d = parse_host(&reply).expect("parses");
        let rcs = d.rcs_message();
        let f = datastream::unwrap(&rcs).expect("envelope");
        assert_eq!((&f.kind, &f.msg_type, f.message_id, f.status, f.payload.len()), (b"rply", b"comm", 0xABCD, 0xFFFF_E5C9, 0));
        // A relayed phone message parses back to the same fields (round trip through the host).
        let back = msg_data(256, &rcs).unwrap();
        assert_eq!(back, reply);
    }

    #[test]
    fn malformed_host_messages_are_refused_with_a_code() {
        assert_eq!(parse_host(&[]), Err((0, ERR_MALFORMED)));
        assert_eq!(parse_host(&[DS_DATA, 0, 0]), Err((0, ERR_MALFORMED)));
        assert_eq!(parse_host(&[DS_DATA, 0, 0, 0, 4, b'a']), Err((4, ERR_MALFORMED)));
        let mut m = vec![DS_OPEN, 0, 0, 0, 4];
        m.extend_from_slice(&[0u8; 20]);
        assert_eq!(parse_host(&m), Err((4, ERR_MALFORMED)), "only DS_DATA comes from the host");
        let mut m = vec![DS_DATA, 0, 0, 0, 4];
        m.extend_from_slice(b"nope");
        m.extend_from_slice(&[0u8; 16]);
        assert_eq!(parse_host(&m), Err((4, ERR_MALFORMED)), "unknown kind");
        let mut m = vec![DS_DATA, 0, 0, 0, 4];
        m.extend_from_slice(b"asyn");
        m.extend_from_slice(&[0u8; 16]);
        m.resize(DATA_HEADER_LEN + MAX_RCS - HEADER_LEN + 1, 0);
        assert_eq!(parse_host(&m), Err((4, ERR_TOO_LARGE)));
        m.pop();
        assert!(parse_host(&m).is_ok(), "the largest RCS message is accepted");
        assert!(m.len() <= SEAM_MAX);
    }

    #[test]
    fn the_seam_decoder_reassembles_and_resyncs() {
        let a = frame_msg(&msg_err(1, 2));
        let b = frame_msg(&[DS_DATA; 40]);
        let mut fb = FrameBuf::default();
        let mut wire = vec![0x00, b'D', b'S'];
        wire.extend_from_slice(&a);
        wire.extend_from_slice(&b);
        for chunk in wire.chunks(7) {
            fb.push(chunk);
        }
        assert_eq!(fb.next(), Some(msg_err(1, 2)));
        assert_eq!(fb.next(), Some(vec![DS_DATA; 40]));
        assert_eq!(fb.next(), None);
        // A magic with an implausible length is skipped.
        let mut junk = SEAM_MAGIC.to_be_bytes().to_vec();
        junk.extend_from_slice(&((SEAM_MAX as u32) + 1).to_be_bytes());
        junk.extend_from_slice(&a);
        fb.push(&junk);
        assert_eq!(fb.next(), Some(msg_err(1, 2)));
    }

    #[test]
    fn the_lever_matches_case_insensitively_and_never_an_empty_type() {
        // Process-global: restored before returning (no other unit test arms it).
        set_relay_types(vec![HIGH.to_string()]);
        assert!(relays(HIGH) && relays(&HIGH.to_lowercase()) && relays(&format!(" {HIGH} ")));
        assert!(!relays(LOW) && !relays("") && !relays(IAP_CLIENT_TYPE));
        set_relay_types(Vec::new());
        assert!(!relays(HIGH));
        assert!(relay_types().is_empty());
    }
}
