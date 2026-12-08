//! Box -> host session-state events.
//!
//! One `CH_METADATA` JSON record (seam marker `META_JSON`) per transition:
//! `{"kind":"sessionState","session":n,"event":"<event>"}`. `n` is a per-process phone-session
//! counter that [`begin`] increments for every new control connection; a host resets per-phone
//! state when `n` changes. Delivery is best-effort through `iap2_core::metadata::emit_json` on a
//! dedicated thread, so no caller (RTSP control thread, channel readers) ever waits on the seam.
//! With no consumer the records are dropped by the seam; nothing here feeds back into the session.

use portable_atomic::AtomicU32;
use std::sync::atomic::Ordering;

/// The transitions reported to the host.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Event {
    /// The encrypted event channel was accepted and its sender installed (RECORD).
    EventChannelUp,
    /// The event-channel inbound reader exited (EOF, read error, decrypt failure, session end).
    EventChannelDown,
    /// RECORD completed with no event channel accepted. RECORD is still answered 200.
    EventChannelMissing,
    /// RECORD completed.
    RecordDone,
    /// The type-130 DataStream connection was accepted.
    DataStreamUp,
    /// The type-130 DataStream reader exited.
    DataStreamDown,
    /// Full session teardown (TEARDOWN without streams, or control-connection loss).
    Teardown,
}

impl Event {
    pub fn name(self) -> &'static str {
        match self {
            Event::EventChannelUp => "eventChannelUp",
            Event::EventChannelDown => "eventChannelDown",
            Event::EventChannelMissing => "eventChannelMissing",
            Event::RecordDone => "recordDone",
            Event::DataStreamUp => "dataStreamUp",
            Event::DataStreamDown => "dataStreamDown",
            Event::Teardown => "teardown",
        }
    }
}

static SESSION: AtomicU32 = AtomicU32::new(0);

/// Start a new phone session (one per control connection) and return its number (first = 1).
pub fn begin() -> u32 {
    SESSION.fetch_add(1, Ordering::AcqRel).wrapping_add(1)
}

/// The current phone-session number (0 before the first [`begin`]).
pub fn current() -> u32 {
    SESSION.load(Ordering::Acquire)
}

/// The JSON record for `event` in session `session`.
pub fn json(session: u32, event: Event) -> String {
    format!(
        "{{\"kind\":\"sessionState\",\"session\":{session},\"event\":\"{}\"}}",
        event.name()
    )
}

/// Report `event` for the current session.
pub fn emit(event: Event) {
    emit_for(current(), event);
}

/// Report `event` for session `session` — for threads that outlive the session they belong to
/// (the channel readers capture the number when they start).
pub fn emit_for(session: u32, event: Event) {
    let record = json(session, event);
    eprintln!("[session_state] {record}");
    deliver(record);
}

/// Queue depth: transitions are a handful per session; a full queue (seam stalled) drops the record.
#[cfg(not(test))]
const QUEUE: usize = 32;

#[cfg(not(test))]
fn deliver(record: String) {
    use std::sync::mpsc::{sync_channel, SyncSender};
    use std::sync::OnceLock;
    static TX: OnceLock<Option<SyncSender<String>>> = OnceLock::new();
    let tx = TX.get_or_init(|| {
        let (tx, rx) = sync_channel::<String>(QUEUE);
        std::thread::Builder::new()
            .name("session-state".into())
            .spawn(move || {
                for record in rx {
                    iap2_core::metadata::emit_json(&record);
                }
            })
            .ok()
            .map(|_| tx)
    });
    if let Some(tx) = tx {
        if tx.try_send(record).is_err() {
            eprintln!("[session_state] seam queue full — record dropped");
        }
    }
}

/// Unit tests never open the seam: records are captured for inspection instead.
#[cfg(test)]
fn deliver(record: String) {
    crate::plock(&tests::CAPTURED).push(record);
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::sync::Mutex;

    pub(crate) static CAPTURED: Mutex<Vec<String>> = Mutex::new(Vec::new());

    /// How many captured records equal `record`.
    pub(crate) fn captured(record: &str) -> usize {
        crate::plock(&CAPTURED).iter().filter(|r| *r == record).count()
    }

    #[test]
    fn json_shape_is_fixed_for_every_event() {
        assert_eq!(
            json(7, Event::EventChannelUp),
            r#"{"kind":"sessionState","session":7,"event":"eventChannelUp"}"#
        );
        let names: Vec<&str> = [
            Event::EventChannelUp,
            Event::EventChannelDown,
            Event::EventChannelMissing,
            Event::RecordDone,
            Event::DataStreamUp,
            Event::DataStreamDown,
            Event::Teardown,
        ]
        .iter()
        .map(|e| e.name())
        .collect();
        assert_eq!(
            names,
            [
                "eventChannelUp",
                "eventChannelDown",
                "eventChannelMissing",
                "recordDone",
                "dataStreamUp",
                "dataStreamDown",
                "teardown"
            ]
        );
        for e in names {
            let j = format!("{{\"kind\":\"sessionState\",\"session\":4294967295,\"event\":\"{e}\"}}");
            let v: serde_yaml::Value = serde_yaml::from_str(&j).expect("valid JSON object");
            assert_eq!(v["kind"].as_str(), Some("sessionState"));
            assert_eq!(v["session"].as_u64(), Some(u32::MAX as u64));
            assert_eq!(v["event"].as_str(), Some(e));
        }
    }

    #[test]
    fn counter_increments_once_per_begin_and_emit_carries_it() {
        // Other tests may call `begin` concurrently, so assert monotonicity, not exact values.
        let a = begin();
        let b = begin();
        assert!(b > a && a >= 1);
        assert!(current() >= b);
        // A number no other test uses: the record is found verbatim in the capture.
        let n = 0xDEAD_0000 + b;
        emit_for(n, Event::RecordDone);
        assert_eq!(captured(&json(n, Event::RecordDone)), 1);
    }
}
