//! BlueZ management commands for the Classic Bluetooth page-scan policy.

use crate::ssp_agent::{build_cmd, open_mgmt_socket};
use std::io::{self, Read};
use std::os::fd::AsRawFd;
use std::time::{Duration, Instant};

const READ_INFO: u16 = 0x0004;
const SET_FAST_CONNECTABLE: u16 = 0x0008;
const POWERED: u32 = 1;
const FAST_CONNECTABLE: u32 = 1 << 2;
const BR_EDR: u32 = 1 << 7;

pub struct ControllerInfo {
    pub manufacturer: u16,
    pub fast_connectable_supported: bool,
    pub fast_connectable: bool,
    pub powered: bool,
}

/// Read live controller capabilities and settings. Consume only the completion for this request.
pub fn read_info(index: u16, timeout: Duration) -> io::Result<ControllerInfo> {
    let response = command(index, READ_INFO, &[], timeout)?;
    parse_info(&response).ok_or_else(|| io::ErrorKind::InvalidData.into())
}

/// Change the policy and verify the returned current settings against the requested value.
pub fn set(index: u16, enabled: bool, timeout: Duration) -> io::Result<()> {
    let response = command(index, SET_FAST_CONNECTABLE, &[u8::from(enabled)], timeout)?;
    if response.len() != 4 || ((read_u32(&response) & FAST_CONNECTABLE) != 0) != enabled {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(())
}

fn parse_info(response: &[u8]) -> Option<ControllerInfo> {
    let info = response.get(..17)?;
    let supported = read_u32(&info[9..13]);
    let current = read_u32(&info[13..17]);
    Some(ControllerInfo {
        manufacturer: u16::from_le_bytes([info[7], info[8]]),
        fast_connectable_supported: supported & (FAST_CONNECTABLE | BR_EDR)
            == (FAST_CONNECTABLE | BR_EDR)
            && current & BR_EDR != 0,
        fast_connectable: current & FAST_CONNECTABLE != 0,
        powered: current & POWERED != 0,
    })
}

fn read_u32(bytes: &[u8]) -> u32 {
    u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
}

fn command(index: u16, opcode: u16, params: &[u8], timeout: Duration) -> io::Result<Vec<u8>> {
    let mut socket = open_mgmt_socket()?;
    let fd = socket.as_raw_fd();
    // The management socket is a packet socket. A short send cannot be retried as a stream.
    let packet = build_cmd(opcode, index, params);
    let sent = unsafe { libc::send(fd, packet.as_ptr().cast(), packet.len(), libc::MSG_DONTWAIT) };
    if sent < 0 {
        return Err(io::Error::last_os_error());
    }
    if sent as usize != packet.len() {
        return Err(io::ErrorKind::WriteZero.into());
    }

    let deadline = Instant::now() + timeout;
    let mut buffer = [0u8; 512];
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(io::ErrorKind::TimedOut.into());
        }
        let mut event = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        match unsafe { libc::poll(&mut event, 1, remaining.as_millis().max(1) as _) } {
            0 => return Err(io::ErrorKind::TimedOut.into()),
            -1 if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted => continue,
            -1 => return Err(io::Error::last_os_error()),
            _ => {}
        }
        let length = socket.read(&mut buffer)?;
        if let Some(result) = completion(&buffer[..length], index, opcode) {
            return result.map(<[u8]>::to_vec);
        }
    }
}

fn completion(frame: &[u8], index: u16, opcode: u16) -> Option<io::Result<&[u8]>> {
    let head = frame.get(..9)?;
    let event = u16::from_le_bytes([head[0], head[1]]);
    let controller = u16::from_le_bytes([head[2], head[3]]);
    let length = u16::from_le_bytes([head[4], head[5]]) as usize;
    let request = u16::from_le_bytes([head[6], head[7]]);
    if controller != index || request != opcode || length < 3 || frame.len() != 6 + length {
        return None;
    }
    match (event, head[8]) {
        (1, 0) => Some(Ok(&frame[9..])),
        (1 | 2, status) => Some(Err(io::Error::other(format!(
            "Bluetooth management command 0x{opcode:04x} returned status 0x{status:02x}"
        )))),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_fast_connectable_only_on_bredr() {
        let mut response = [0u8; 17];
        response[7..9].copy_from_slice(&72u16.to_le_bytes());
        response[9..13].copy_from_slice(&(FAST_CONNECTABLE | BR_EDR).to_le_bytes());
        response[13..17].copy_from_slice(&(POWERED | FAST_CONNECTABLE | BR_EDR).to_le_bytes());
        let info = parse_info(&response).unwrap();
        assert_eq!(info.manufacturer, 72);
        assert!(info.powered && info.fast_connectable && info.fast_connectable_supported);
        response[13..17].copy_from_slice(&POWERED.to_le_bytes());
        assert!(!parse_info(&response).unwrap().fast_connectable_supported);
        assert!(parse_info(&response[..16]).is_none());
    }

    #[test]
    fn accepts_completion_for_only_our_index_and_opcode() {
        let response = [1, 0, 0, 0, 7, 0, 8, 0, 0, 4, 0, 0, 0];
        assert_eq!(completion(&response, 0, 8).unwrap().unwrap(), &[4, 0, 0, 0]);
        assert!(completion(&response, 1, 8).is_none());
        assert!(completion(&response, 0, 4).is_none());
        assert!(completion(&response[..12], 0, 8).is_none());
        let rejected = [2, 0, 0, 0, 3, 0, 8, 0, 0x0a];
        assert!(completion(&rejected, 0, 8).unwrap().is_err());
    }
}
