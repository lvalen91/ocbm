//! Observation-only record of the sockets a CarPlay session opens, so a failed start can be reported
//! before it is torn down. Nothing reads this to make a decision.
//!
//! It has its own lock, held only for the update or the formatting (never across I/O), so a report can
//! be taken while a session thread is stuck on one of the receiver's other locks.
//!
//! "open" means this process holds the socket. It does not show that the phone can reach it. The
//! current session and the one before it are kept: a redial must not erase the attempt that failed.

use std::sync::Mutex;
use std::time::Instant;

struct Row {
    label: &'static str,
    port: u16,
    state: String,
    packets: u64,
    peer: Option<String>,
    last_at: Option<Instant>,
    error: Option<(String, Instant)>,
}

#[derive(Default)]
struct Session {
    number: u64,
    started: Option<Instant>,
    rows: Vec<Row>,
}

#[derive(Default)]
struct Registry {
    current: Session,
    previous: Session,
}

static REG: Mutex<Option<Registry>> = Mutex::new(None);

/// Rows per session. A phone that re-SETUPs streams for a long drive must not grow this without end.
const MAX_ROWS: usize = 48;

fn with<R>(f: impl FnOnce(&mut Registry) -> R) -> R {
    let mut g = crate::plock(&REG);
    f(g.get_or_insert_with(Registry::default))
}

fn row<'a>(s: &'a mut Session, label: &'static str, port: u16) -> &'a mut Row {
    if let Some(i) = s.rows.iter().position(|r| r.label == label && r.port == port) {
        return &mut s.rows[i];
    }
    if s.rows.len() >= MAX_ROWS {
        s.rows.remove(0);
    }
    s.rows.push(Row {
        label,
        port,
        state: String::new(),
        packets: 0,
        peer: None,
        last_at: None,
        error: None,
    });
    let last = s.rows.len() - 1;
    &mut s.rows[last]
}

/// A new session (a phase-1 SETUP that opens fresh sockets). The old one is kept as "previous".
pub fn new_session() {
    with(|r| {
        let number = r.current.number + 1;
        let fresh = Session { number, started: Some(Instant::now()), rows: Vec::new() };
        r.previous = std::mem::replace(&mut r.current, fresh);
    });
}

/// An existing row, in the current session first. A thread from an older session may still be
/// running after [`new_session`], so traffic and exit reports never create a row.
fn existing<'a>(r: &'a mut Registry, label: &'static str, port: u16) -> Option<&'a mut Row> {
    r.current
        .rows
        .iter_mut()
        .chain(r.previous.rows.iter_mut())
        .find(|x| x.label == label && x.port == port)
}

/// Set a socket's state, creating its row. Port 0 means the bind itself failed.
pub fn state(label: &'static str, port: u16, state: &str) {
    with(|r| row(&mut r.current, label, port).state = state.to_string());
}

/// Record an error. It stays until a newer one replaces it.
pub fn error(label: &'static str, port: u16, what: &str) {
    with(|r| row(&mut r.current, label, port).error = Some((what.to_string(), Instant::now())));
}

/// A TCP peer connected.
pub fn connected(label: &'static str, port: u16, peer: &str) {
    with(|r| {
        let Some(row) = existing(r, label, port) else { return };
        row.state = "connected".to_string();
        row.packets += 1;
        row.peer = Some(peer.to_string());
        row.last_at = Some(Instant::now());
    });
}

/// A datagram arrived. Counted only.
pub fn received(label: &'static str, port: u16) {
    with(|r| {
        let Some(row) = existing(r, label, port) else { return };
        row.packets += 1;
        row.last_at = Some(Instant::now());
    });
}

/// The thread serving a socket exited.
pub fn ended(label: &'static str, port: u16, why: &str) {
    with(|r| {
        let Some(row) = existing(r, label, port) else { return };
        row.state = format!("{} -> ended: {why}", row.state);
    });
}

fn ago(now: Instant, at: Instant) -> String {
    format!("{:.1}s ago", now.saturating_duration_since(at).as_secs_f64())
}

fn describe(out: &mut String, title: &str, s: &Session, now: Instant) {
    let Some(started) = s.started else {
        out.push_str(&format!("  {title}: none\n"));
        return;
    };
    out.push_str(&format!("  {title}: session {} started {}\n", s.number, ago(now, started)));
    for r in &s.rows {
        out.push_str(&format!("    {} :{}: {} | received={}", r.label, r.port, r.state, r.packets));
        if let Some(p) = &r.peer {
            out.push_str(&format!(" peer={p}"));
        }
        if let Some(at) = r.last_at {
            out.push_str(&format!(" last={}", ago(now, at)));
        }
        if let Some((e, at)) = &r.error {
            out.push_str(&format!(" | last error={e} ({})", ago(now, *at)));
        }
        out.push('\n');
    }
}

/// The current and previous session's sockets, one line each.
pub fn report() -> String {
    with(|r| {
        let now = Instant::now();
        let mut out = String::new();
        describe(&mut out, "current", &r.current, now);
        describe(&mut out, "previous", &r.previous, now);
        out
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    // One test: the registry is process-global, so separate tests would race each other.
    #[test]
    fn records_and_keeps_the_previous_session() {
        new_session();
        state("test tcp", 4001, "open, waiting");
        error("test tcp", 4001, "boom");
        connected("test tcp", 4001, "peer-a");
        state("test udp", 4002, "open");
        received("test udp", 4002);
        received("test udp", 4002);
        received("test udp", 4999); // never opened: must not create a row
        let first = report();
        assert!(first.contains("test tcp :4001: connected | received=1 peer=peer-a"), "{first}");
        assert!(first.contains("last error=boom"), "{first}");
        assert!(first.contains("test udp :4002: open | received=2"), "{first}");
        assert!(!first.contains("4999"), "{first}");

        new_session();
        let second = report();
        let previous = second.split("previous:").nth(1).unwrap_or("");
        assert!(previous.contains("test tcp :4001"), "{second}");

        ended("test tcp", 4001, "late exit"); // an older session's thread
        assert!(report().contains("connected -> ended: late exit"));
        assert!(with(|r| r.current.rows.is_empty()));

        for port in 0..(MAX_ROWS as u16 + 5) {
            state("test cap", port, "open");
        }
        assert_eq!(with(|r| r.current.rows.len()), MAX_ROWS);
    }
}
