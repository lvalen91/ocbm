//! Opt-in Classic page-scan tuning for the verified mainline CCPA IW416.

use box_common::radio_identity::{is_ccpa_iw416, uptime};
use bt_common::mgmt_fast_connectable as mgmt;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;
use std::time::Duration;

const OPT_IN: &str = "/tmp/ocbm-iw416-bt-fast-connectable";
const LOCK: &str = "/run/ocbm/bt-fast-connectable.lock";
const RESTORE: &str = "/run/ocbm/bt-fast-connectable.restore";
const INDEX: u16 = 0;
const MANUFACTURER: u16 = 0x0048;
const COMMAND_TIMEOUT: Duration = Duration::from_millis(200);
const APPLIED: PageScan = PageScan {
    interval: 0x0100,
    window: 0x0012,
    scan_type: 1,
};
const BASELINE: PageScan = PageScan {
    interval: 0x0800,
    window: 0x0012,
    scan_type: 0,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct PageScan {
    interval: u16,
    window: u16,
    scan_type: u8,
}

/// Holds ownership of the change until the wireless worker goes quiet. A boot-local
/// recovery marker is written before the kernel request so SIGKILL leaves intent
/// for the next worker. Power loss clears the controller policy and the marker.
pub struct Lease {
    _lock: File,
}

impl Drop for Lease {
    fn drop(&mut self) {
        if is_ccpa_iw416("hci0") && verified_firmware() && restore().is_ok() {
            event("restore", "verified", Some(BASELINE));
        } else {
            event("restore", "pending_recovery", None);
        }
    }
}

pub fn select(hci: &str) -> io::Result<Option<Lease>> {
    let opted_in = trusted_file(OPT_IN).unwrap_or(false);
    let recovery = trusted_file(RESTORE);
    if !opted_in && matches!(recovery, Ok(false)) {
        return Ok(None);
    }
    if hci != "hci0" || !is_ccpa_iw416(hci) {
        event("selection", "hardware_mismatch", None);
        return Ok(None);
    }
    match prepare(opted_in) {
        Ok(lease) => Ok(lease),
        Err(err) if matches!(trusted_file(RESTORE), Ok(true)) => Err(err),
        Err(_) => {
            event("selection", "unavailable", None);
            Ok(None)
        }
    }
}

fn prepare(opted_in: bool) -> io::Result<Option<Lease>> {
    let lock = lock()?;
    let info = mgmt::read_info(INDEX, COMMAND_TIMEOUT)?;
    if info.manufacturer != MANUFACTURER
        || !info.fast_connectable_supported
        || !info.powered
        || !verified_firmware()
    {
        event("selection", "unsupported_controller", None);
        return Ok(None);
    }
    if trusted_file(RESTORE)? {
        restore()?;
        event("recovery", "verified", Some(BASELINE));
        return Ok(None);
    }
    if !opted_in {
        return Ok(None);
    }
    let prior = page_scan()?;
    if info.fast_connectable || prior != BASELINE {
        event("selection", "existing_policy", Some(prior));
        return Ok(None);
    }
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(RESTORE)?;
    // On an uncertain completion the kernel can still have ON queued, while an
    // OFF request sees the old false flag and succeeds as a no-op. Keep the
    // marker and let the next bring-up drain the controller before restoring.
    if let Err(err) = mgmt::set(INDEX, true, COMMAND_TIMEOUT) {
        event("apply", "pending_recovery", None);
        return Err(err);
    }
    let lease = Lease { _lock: lock };
    if page_scan().ok() != Some(APPLIED) {
        event("apply", "verification_failed", None);
        drop(lease);
        if trusted_file(RESTORE)? {
            return Err(io::Error::other("Fast Connectable recovery pending"));
        }
        return Ok(None);
    }
    event("apply", "verified", Some(APPLIED));
    Ok(Some(lease))
}

fn restore() -> io::Result<()> {
    mgmt::set(INDEX, false, COMMAND_TIMEOUT)?;
    if page_scan()? != BASELINE {
        return Err(io::ErrorKind::InvalidData.into());
    }
    fs::remove_file(RESTORE)
}

fn lock() -> io::Result<File> {
    let file = OpenOptions::new()
        .write(true)
        .create(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(LOCK)?;
    if !valid_meta(&file.metadata()?) {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(file)
}

fn trusted_file(path: &str) -> io::Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(meta) if valid_meta(&meta) => Ok(true),
        Ok(_) => Err(io::ErrorKind::PermissionDenied.into()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(err),
    }
}

fn valid_meta(meta: &fs::Metadata) -> bool {
    meta.is_file() && meta.uid() == 0 && meta.mode() & 0o022 == 0
}

fn verified_firmware() -> bool {
    // Read Local Version reply: HCI 0x0d, revision 0x8300, LMP 0x0d, manufacturer
    // 0x0048, subversion 0x1097. Pin this bench profile to the validated firmware.
    hci_read("0x04", "0x0001", [0x01, 0x10])
        .is_ok_and(|version| version == [0x0d, 0x00, 0x83, 0x0d, 0x48, 0x00, 0x97, 0x10])
}

fn page_scan() -> io::Result<PageScan> {
    let activity = hci_read("0x03", "0x001b", [0x1b, 0x0c])?;
    let scan_type = hci_read("0x03", "0x0046", [0x46, 0x0c])?;
    parse_page_scan(&activity, &scan_type).ok_or_else(|| io::ErrorKind::InvalidData.into())
}

fn parse_page_scan(activity: &[u8], scan_type: &[u8]) -> Option<PageScan> {
    let &[i0, i1, w0, w1] = activity else {
        return None;
    };
    let &[scan_type] = scan_type else {
        return None;
    };
    Some(PageScan {
        interval: u16::from_le_bytes([i0, i1]),
        window: u16::from_le_bytes([w0, w1]),
        scan_type,
    })
}

fn hci_read(ogf: &str, ocf: &str, opcode: [u8; 2]) -> io::Result<Vec<u8>> {
    let response = box_common::process::run_bounded(
        Path::new("/usr/bin/hcitool"),
        &["-i", "hci0", "cmd", ogf, ocf],
        1024,
        COMMAND_TIMEOUT,
    )
    .ok_or(io::ErrorKind::Other)?;
    let response = std::str::from_utf8(&response).map_err(io::Error::other)?;
    completion_payload(response, opcode).ok_or_else(|| io::ErrorKind::InvalidData.into())
}

fn completion_payload(response: &str, [low, high]: [u8; 2]) -> Option<Vec<u8>> {
    response.lines().find_map(|line| {
        let data = line
            .split_whitespace()
            .map(|byte| u8::from_str_radix(byte, 16).ok())
            .collect::<Option<Vec<_>>>()?;
        match data.as_slice() {
            [_, opcode_low, opcode_high, 0, payload @ ..]
                if *opcode_low == low && *opcode_high == high =>
            {
                Some(payload.to_vec())
            }
            _ => None,
        }
    })
}

fn event(action: &str, outcome: &str, scan: Option<PageScan>) {
    let observed = scan.map_or_else(String::new, |scan| {
        format!(
            " interval_slots={} window_slots={} scan_type={}",
            scan.interval, scan.window, scan.scan_type
        )
    });
    crate::log(&format!(
        "[radio_startup] event=bt_fast_connectable uptime_s={} action={action} outcome={outcome}{observed}",
        uptime()
    ));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn controller_completion_requires_matching_opcode_and_success() {
        let output = "< HCI Command\n> HCI Event: 0x0e plen 8\n  01 1B 0C 00 00 01 12 00";
        assert_eq!(
            completion_payload(output, [0x1b, 0x0c]).unwrap(),
            [0, 1, 0x12, 0]
        );
        assert!(completion_payload(output, [0x46, 0x0c]).is_none());
        assert!(completion_payload("01 1B 0C 01", [0x1b, 0x0c]).is_none());
    }

    #[test]
    fn records_actual_scan_configuration() {
        assert_eq!(parse_page_scan(&[0, 1, 0x12, 0], &[1]), Some(APPLIED));
        assert_eq!(parse_page_scan(&[0, 8, 0x12, 0], &[0]), Some(BASELINE));
        assert!(parse_page_scan(&[0, 1, 0x12], &[1]).is_none());
    }
}
