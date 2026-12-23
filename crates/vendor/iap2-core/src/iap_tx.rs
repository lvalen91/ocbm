//! iap_tx.rs — the box-side gate for host-authored accessory messages (OCBM `CH_IAP_TX`).
//!
//! The host sends `[msg id u16 BE][TLV body]`; the daemon that owns the iAP2 link frames it with
//! `Link::build_msg` and sends it, after [`TxGate::check`] accepts it. Rules:
//!
//! 1. the id is in the param-6 list of the Identify this link sent;
//! 2. the link frame (`9 + 6 + body + 1` bytes) fits the link's maximum packet length;
//! 3. an id governed by a device-sourced Start/Stop pair (`features::Trigger::AccessoryFeed`) is
//!    accepted only while a Start is active.
//!
//! Anything else is dropped and reported to the host as an `iapTxResult` record.

use crate::features;

/// ocbmd → carplayd loopback seam (wireless CarPlay; the AirPlay-tunnel iAP2 link).
pub const SEAM_CARPLAYD: &str = "127.0.0.1:9116";
/// ocbmd → iap2d loopback seam (wired CarPlay; the `/dev/android_iap2` link).
pub const SEAM_IAP2D: &str = "127.0.0.1:9117";

/// Bytes a control-session message adds around its TLV body: 9 link header + 6 `[40 40][len][id]`
/// + 1 payload checksum (`Link::build_msg`).
pub const FRAME_OVERHEAD: usize = 9 + 6 + 1;

/// Why a host-authored message was not sent. [`Refusal::why`] is the `iapTxResult.why` token.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Refusal {
    /// The payload is shorter than the 2-byte message id.
    Malformed,
    /// No identified iAP2 link.
    NoLink,
    /// The id is not in the param-6 list this link's Identify declared.
    NotDeclared,
    /// The framed message exceeds the link's maximum packet length.
    TooLong,
    /// The id is Start/Stop-governed and no Start is active.
    NotStarted,
    /// The link write failed.
    SendFailed,
}

impl Refusal {
    pub fn why(self) -> &'static str {
        match self {
            Refusal::Malformed => "malformed",
            Refusal::NoLink => "no_link",
            Refusal::NotDeclared => "not_declared",
            Refusal::TooLong => "too_long",
            Refusal::NotStarted => "not_started",
            Refusal::SendFailed => "send_failed",
        }
    }
}

/// Per-link gate state. Build one from each Identify body the link sends.
#[derive(Debug, Clone)]
pub struct TxGate {
    declared: Vec<u16>,
    max_packet: usize,
    /// Data ids whose device-sourced Start is active.
    started: Vec<u16>,
}

impl TxGate {
    /// `ident_body` = the `0x1D01` body this link sent; `max_packet` = the largest link packet the
    /// peer accepts (its SYN-ACK `MaxRcvPacketLength`).
    pub fn new(ident_body: &[u8], max_packet: usize) -> Self {
        Self {
            declared: crate::message::declared_sent_ids(ident_body),
            max_packet,
            started: Vec::new(),
        }
    }

    /// Feed every device-sourced message id received on the link. A feed `Start*` activates its
    /// data id; the matching `Stop*` deactivates it. Returns `true` when the id was a feed control.
    pub fn on_device_message(&mut self, id: u16) -> bool {
        match features::feed_for_control(id) {
            Some((data, true)) => {
                if !self.started.contains(&data) {
                    self.started.push(data);
                }
                true
            }
            Some((data, false)) => {
                self.started.retain(|d| *d != data);
                true
            }
            None => false,
        }
    }

    /// The param-6 ids of the Identify this gate was built from, in wire order.
    pub fn declared(&self) -> &[u16] {
        &self.declared
    }

    /// Is a Start active for this governed data id?
    pub fn is_started(&self, data_id: u16) -> bool {
        self.started.contains(&data_id)
    }

    pub fn check(&self, id: u16, body_len: usize) -> Result<(), Refusal> {
        if !self.declared.contains(&id) {
            return Err(Refusal::NotDeclared);
        }
        if body_len + FRAME_OVERHEAD > self.max_packet {
            return Err(Refusal::TooLong);
        }
        if features::feed_for_data(id).is_some() && !self.started.contains(&id) {
            return Err(Refusal::NotStarted);
        }
        Ok(())
    }
}

/// Split a `CH_IAP_TX` payload into `(msg id, TLV body)`.
pub fn decode(payload: &[u8]) -> Result<(u16, &[u8]), Refusal> {
    if payload.len() < 2 {
        return Err(Refusal::Malformed);
    }
    Ok((u16::from_be_bytes([payload[0], payload[1]]), &payload[2..]))
}

/// The peer's `MaxRcvPacketLength` from a SYN-ACK payload (bytes 2..4 of the link parameter block),
/// or `fallback` when the block is not readable.
pub fn peer_max_packet(syn_ack_payload: &[u8], fallback: usize) -> usize {
    match syn_ack_payload.get(2..4) {
        Some(b) if syn_ack_payload.len() >= 10 => {
            let v = u16::from_be_bytes([b[0], b[1]]) as usize;
            if v > FRAME_OVERHEAD { v } else { fallback }
        }
        _ => fallback,
    }
}

/// `{"kind":"iapTxResult","id":<n>,"ok":<bool>,"why":"<token>"}` — `why` is `""` when `ok`.
pub fn result_json(id: u16, result: Result<(), Refusal>) -> String {
    match result {
        Ok(()) => format!("{{\"kind\":\"iapTxResult\",\"id\":{id},\"ok\":true,\"why\":\"\"}}"),
        Err(r) => format!(
            "{{\"kind\":\"iapTxResult\",\"id\":{id},\"ok\":false,\"why\":\"{}\"}}",
            r.why()
        ),
    }
}

/// `{"kind":"iapIdentified","arm":"<usb|tunnel>","sent":[<param-6 ids>]}` — emitted once per
/// iAP2 link when the device accepts the Identify (`0x1D02`). `sent` = the ids `CH_IAP_TX` may carry
/// on this link (rule 1). The host uses it to send messages that have no device-side Start
/// (e.g. `0xAE03 PowerSourceUpdate` after a wired Identify accept, plan L09).
pub fn identified_json(arm: &str, declared: &[u16]) -> String {
    let ids = declared.iter().map(|i| i.to_string()).collect::<Vec<_>>().join(",");
    format!("{{\"kind\":\"iapIdentified\",\"arm\":\"{arm}\",\"sent\":[{ids}]}}")
}

/// Incremental reader for the loopback seam framing `[len u16 LE][CH_IAP_TX payload]` (the `:9110`
/// convention). Feed bytes as they arrive; take complete payloads.
#[derive(Debug, Default)]
pub struct SeamReader {
    buf: Vec<u8>,
}

impl SeamReader {
    pub fn push(&mut self, data: &[u8]) {
        self.buf.extend_from_slice(data);
    }

    /// The next complete payload, if one is buffered.
    pub fn next_payload(&mut self) -> Option<Vec<u8>> {
        if self.buf.len() < 2 {
            return None;
        }
        let len = u16::from_le_bytes([self.buf[0], self.buf[1]]) as usize;
        if self.buf.len() < 2 + len {
            return None;
        }
        let pl = self.buf[2..2 + len].to_vec();
        self.buf.drain(..2 + len);
        Some(pl)
    }
}

/// Frame one payload for the loopback seam. `None` when it does not fit the u16 length.
pub fn seam_frame(payload: &[u8]) -> Option<Vec<u8>> {
    let len = u16::try_from(payload.len()).ok()?;
    let mut v = Vec::with_capacity(2 + payload.len());
    v.extend_from_slice(&len.to_le_bytes());
    v.extend_from_slice(payload);
    Some(v)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::message::{build_ident_info_full, TransportComponent};

    fn ident(add: &[&str]) -> Vec<u8> {
        let mut id = crate::config::VehicleIdentity::baseline();
        id.status_caps = Some(vec![crate::message::vehicle_status::RANGE]);
        id.location_caps = Some(vec![crate::message::location_info::GLOBAL_POSITIONING_SYSTEM_FIX_DATA]);
        let t = features::Tier::Proven;
        build_ident_info_full(
            "CarLink",
            TransportComponent::AirPlayTunnel { bt_mac: [2, 0, 0, 0, 0, 0] },
            false,
            &[],
            features::Policy { sent: t, recv: t, subscribe: t },
            &[],
            add,
            &id,
        )
    }

    /// Rule (a): only ids in this link's param 6.
    #[test]
    fn refuses_an_id_the_identify_did_not_declare() {
        let mut g = TxGate::new(&ident(&[]), 0xFFFF);
        g.on_device_message(0xFFFA); // a Start cannot make an undeclared id sendable
        assert_eq!(g.check(0xFFFB, 10), Err(Refusal::NotDeclared));
        assert_eq!(g.check(0xA101, 10), Err(Refusal::NotDeclared));
        assert_eq!(g.check(0x1D01, 10), Err(Refusal::NotDeclared));
        assert_eq!(g.check(0x5001, 0), Err(Refusal::NotDeclared)); // device-sourced, param 7 only
        assert_eq!(g.check(0x5000, 10), Ok(())); // declared, ungoverned
        // An empty / unparseable Identify declares nothing.
        assert_eq!(TxGate::new(&[], 0xFFFF).check(0x5000, 0), Err(Refusal::NotDeclared));
    }

    /// Rule (b): the framed message must fit the link's maximum packet length.
    #[test]
    fn refuses_a_body_past_the_link_mtu() {
        let mut g = TxGate::new(&ident(&["location"]), 4096);
        g.on_device_message(0xFFFA);
        assert_eq!(g.check(0xFFFB, 4096 - FRAME_OVERHEAD), Ok(()));
        assert_eq!(g.check(0xFFFB, 4096 - FRAME_OVERHEAD + 1), Err(Refusal::TooLong));
        assert_eq!(g.check(0x5000, 5000), Err(Refusal::TooLong));
    }

    /// Rule (c): a governed id needs an active Start; Stop ends it; feeds are independent.
    #[test]
    fn governed_ids_need_an_active_start() {
        let mut g = TxGate::new(&ident(&["location", "vehicle_status"]), 0xFFFF);
        assert_eq!(g.check(0xFFFB, 20), Err(Refusal::NotStarted));
        assert_eq!(g.check(0xA101, 6), Err(Refusal::NotStarted));
        assert!(g.on_device_message(0xFFFA));
        assert!(g.on_device_message(0xFFFA)); // repeated Start is idempotent
        assert_eq!(g.check(0xFFFB, 20), Ok(()));
        assert_eq!(g.check(0xA101, 6), Err(Refusal::NotStarted));
        assert!(g.on_device_message(0xA100));
        assert_eq!(g.check(0xA101, 6), Ok(()));
        assert!(g.on_device_message(0xFFFC));
        assert_eq!(g.check(0xFFFB, 20), Err(Refusal::NotStarted));
        assert!(g.is_started(0xA101));
        assert!(g.on_device_message(0xA102));
        assert_eq!(g.check(0xA101, 6), Err(Refusal::NotStarted));
        assert!(!g.on_device_message(0x5001)); // not a feed control
        // A new Identify (new gate) starts with nothing active.
        let fresh = TxGate::new(&ident(&["location"]), 0xFFFF);
        assert_eq!(fresh.check(0xFFFB, 1), Err(Refusal::NotStarted));
    }

    #[test]
    fn decode_and_result_json() {
        assert_eq!(decode(&[0xFF, 0xFB, 1, 2, 3]), Ok((0xFFFB, &[1u8, 2, 3][..])));
        assert_eq!(decode(&[0xA1, 0x01]), Ok((0xA101, &[][..])));
        assert_eq!(decode(&[0xFF]), Err(Refusal::Malformed));
        assert_eq!(decode(&[]), Err(Refusal::Malformed));
        assert_eq!(
            result_json(0xFFFB, Ok(())),
            r#"{"kind":"iapTxResult","id":65531,"ok":true,"why":""}"#
        );
        assert_eq!(
            result_json(0xA101, Err(Refusal::NotStarted)),
            r#"{"kind":"iapTxResult","id":41217,"ok":false,"why":"not_started"}"#
        );
        for r in [
            Refusal::Malformed,
            Refusal::NoLink,
            Refusal::NotDeclared,
            Refusal::TooLong,
            Refusal::NotStarted,
            Refusal::SendFailed,
        ] {
            assert!(!r.why().is_empty());
        }
    }

    #[test]
    fn identified_record_lists_the_declared_ids() {
        let g = TxGate::new(&ident(&["location"]), 0xFFFF);
        assert!(g.declared().contains(&0xFFFB));
        assert_eq!(g.declared(), crate::message::declared_sent_ids(&ident(&["location"])).as_slice());
        assert_eq!(
            identified_json("usb", &[0x5000, 0xAE03]),
            r#"{"kind":"iapIdentified","arm":"usb","sent":[20480,44547]}"#
        );
        assert_eq!(identified_json("tunnel", &[]), r#"{"kind":"iapIdentified","arm":"tunnel","sent":[]}"#);
    }

    #[test]
    fn peer_max_packet_reads_the_syn_ack_block() {
        // SYN parameter block + trailing checksum, as `Rx.payload` carries it.
        let mut p = crate::link::SYN_PARAMS_ZERO_ACK_TUNNEL.to_vec();
        p.push(0);
        assert_eq!(peer_max_packet(&p, 123), 0xFFFF);
        let mut p = crate::link::SYN_PARAMS.to_vec();
        p.push(0);
        assert_eq!(peer_max_packet(&p, 123), 0x1000);
        assert_eq!(peer_max_packet(&[], 4096), 4096); // header-only SYN-ACK
        assert_eq!(peer_max_packet(&[1, 0, 0, 5, 0, 0, 0, 0, 0, 0], 4096), 4096); // implausible
    }

    #[test]
    fn seam_framing_round_trips_across_split_reads() {
        let a = seam_frame(&[0xFF, 0xFB, 9, 9]).unwrap();
        let b = seam_frame(&[0xA1, 0x01]).unwrap();
        let mut all = a.clone();
        all.extend_from_slice(&b);
        let mut r = SeamReader::default();
        r.push(&all[..3]);
        assert_eq!(r.next_payload(), None);
        r.push(&all[3..]);
        assert_eq!(r.next_payload(), Some(vec![0xFF, 0xFB, 9, 9]));
        assert_eq!(r.next_payload(), Some(vec![0xA1, 0x01]));
        assert_eq!(r.next_payload(), None);
        assert!(seam_frame(&vec![0u8; 70_000]).is_none());
    }
}
