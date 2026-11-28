//! Bench experiment for the initial peer browse on the CCPA IW416 access point.

use std::io;
use std::os::unix::net::UnixDatagram;
use std::time::{Duration, Instant};

const PROBE_INTERVAL: Duration = Duration::from_millis(25);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Readiness {
    Authorized,
    Deadline,
    Unavailable,
}

#[cfg(target_os = "linux")]
pub fn before_browse(iface: &str) {
    use box_common::radio_identity::{is_ccpa_iw416, uptime};
    use std::os::unix::fs::MetadataExt;

    if std::env::var("CARPLAY_WIRELESS_METADATA").as_deref() != Ok("1") {
        return;
    }
    let opted_in = std::fs::symlink_metadata("/tmp/ocbm-iw416-mdns-align")
        .is_ok_and(|meta| meta.is_file() && meta.uid() == 0 && meta.mode() & 0o022 == 0);
    let baseline_reason = if !opted_in {
        Some("disabled")
    } else if iface != "mlan0" || !is_ccpa_iw416("hci0") {
        Some("hardware_mismatch")
    } else {
        None
    };
    if let Some(reason) = baseline_reason {
        println!(
            "[radio_startup] event=mdns_browse_gate uptime_s={} profile=baseline outcome={reason}",
            uptime()
        );
        return;
    }

    let start = Instant::now();
    let readiness = open_hostapd()
        .map(|socket| wait_for_authorization(&socket, start + Duration::from_millis(700)))
        .unwrap_or(Readiness::Unavailable);
    let (profile, outcome) = match readiness {
        Readiness::Authorized => ("iw416-mdns-align", "authorized"),
        Readiness::Deadline => ("iw416-mdns-align", "deadline"),
        Readiness::Unavailable => ("baseline", "unavailable"),
    };
    println!(
        "[radio_startup] event=mdns_browse_gate uptime_s={} profile={profile} outcome={outcome} elapsed_ms={}",
        uptime(),
        start.elapsed().as_millis()
    );
}

#[cfg(target_os = "linux")]
fn open_hostapd() -> io::Result<UnixDatagram> {
    use std::os::linux::net::SocketAddrExt;
    use std::os::unix::net::SocketAddr;

    // Linux removes the abstract address on close, even if carplayd is killed during the gate.
    let name = format!("carplayd-mdns-{}", std::process::id());
    let address = SocketAddr::from_abstract_name(name.as_bytes())?;
    let socket = UnixDatagram::bind_addr(&address)?;
    socket.connect("/run/hostapd/mlan0")?;
    Ok(socket)
}

fn wait_for_authorization(socket: &UnixDatagram, deadline: Instant) -> Readiness {
    loop {
        match authorized_station(socket, deadline) {
            Ok(true) => return Readiness::Authorized,
            Ok(false) => {}
            Err(_) => return Readiness::Unavailable,
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Readiness::Deadline;
        }
        std::thread::sleep(PROBE_INTERVAL.min(remaining));
    }
}

fn authorized_station(socket: &UnixDatagram, deadline: Instant) -> io::Result<bool> {
    let mut command = String::from("STA-FIRST");
    let mut reply = [0; 4096];
    // Bound each scan even if the driver or a station list change repeats a cursor.
    for _ in 0..16 {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Ok(false);
        }
        socket.set_write_timeout(Some(remaining))?;
        socket.send(command.as_bytes())?;
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Ok(false);
        }
        socket.set_read_timeout(Some(remaining))?;
        let len = socket.recv(&mut reply)?;
        let response = std::str::from_utf8(&reply[..len]).map_err(io::Error::other)?;
        let Some((station, authorized)) = parse_station(response)? else {
            return Ok(false);
        };
        if authorized {
            return Ok(true);
        }
        command = format!("STA-NEXT {station}");
    }
    Ok(false)
}

fn parse_station(response: &str) -> io::Result<Option<(&str, bool)>> {
    // hostapd 2.12 sends an empty datagram at end of the list. STA-NEXT can
    // also return FAIL if its preceding station disappeared during the scan.
    if response.is_empty() || response.trim_end() == "FAIL" {
        return Ok(None);
    }
    let mut lines = response.lines();
    let station = lines.next().unwrap_or_default();
    if station.len() != 17
        || !station.bytes().enumerate().all(|(index, byte)| {
            if index % 3 == 2 {
                byte == b':'
            } else {
                byte.is_ascii_hexdigit()
            }
        })
    {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let Some(flags) = lines.find_map(|line| line.strip_prefix("flags=")) else {
        return Err(io::ErrorKind::InvalidData.into());
    };
    Ok(Some((station, flags.contains("[AUTHORIZED]"))))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scans_past_unauthorized_station() {
        let (client, server) = UnixDatagram::pair().unwrap();
        let hostapd = std::thread::spawn(move || {
            let mut request = [0; 64];
            server
                .set_read_timeout(Some(Duration::from_secs(1)))
                .unwrap();
            let len = server.recv(&mut request).unwrap();
            assert_eq!(&request[..len], b"STA-FIRST");
            server
                .send(b"00:00:00:00:00:01\nflags=[AUTH][ASSOC]\n")
                .unwrap();
            let len = server.recv(&mut request).unwrap();
            assert_eq!(&request[..len], b"STA-NEXT 00:00:00:00:00:01");
            server
                .send(b"00:00:00:00:00:02\nflags=[AUTH][ASSOC][AUTHORIZED]\n")
                .unwrap();
        });
        assert_eq!(
            wait_for_authorization(&client, Instant::now() + Duration::from_secs(1)),
            Readiness::Authorized
        );
        hostapd.join().unwrap();
    }

    #[test]
    fn waits_when_hostapd_reports_an_empty_station_list() {
        let (client, server) = UnixDatagram::pair().unwrap();
        let hostapd = std::thread::spawn(move || {
            let mut request = [0; 64];
            server
                .set_read_timeout(Some(Duration::from_secs(1)))
                .unwrap();
            let len = server.recv(&mut request).unwrap();
            assert_eq!(&request[..len], b"STA-FIRST");
            server.send(b"").unwrap();
            let len = server.recv(&mut request).unwrap();
            assert_eq!(&request[..len], b"STA-FIRST");
            server
                .send(b"00:00:00:00:00:01\nflags=[AUTH][ASSOC][AUTHORIZED]\n")
                .unwrap();
        });
        assert_eq!(
            wait_for_authorization(&client, Instant::now() + Duration::from_secs(1)),
            Readiness::Authorized
        );
        hostapd.join().unwrap();
    }

    #[test]
    fn nonresponsive_socket_falls_back_to_baseline() {
        let (client, _server) = UnixDatagram::pair().unwrap();
        assert_eq!(
            wait_for_authorization(&client, Instant::now() + Duration::from_millis(50)),
            Readiness::Unavailable
        );
    }

    #[test]
    fn distinguishes_empty_station_list_from_unsupported_command() {
        assert_eq!(parse_station("FAIL\n").unwrap(), None);
        assert!(parse_station("UNKNOWN COMMAND\n").is_err());
        assert!(parse_station("00:00:00:00:00:01 AUTHORIZED\n").is_err());
        assert!(parse_station("00:00:00:00:00:01\n").is_err());
    }
}
