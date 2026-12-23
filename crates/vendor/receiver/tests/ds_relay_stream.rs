//! DataStream relay end to end over real sockets: a "phone" on the stream's dedicated socket, the
//! box relay in the middle, a "host" on the relay seam. The recorded device messages
//! (`fixtures_vdp/*.bin`, iPhone19,2, iOS 27.3, stream FF4A6720) are used as opaque payloads: the
//! relay must hand them to the host byte for byte and must frame what the host sends with the
//! envelope fields the host gave.
//!
//! Own integration binary: it uses the process-wide seam and stream table.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::time::Duration;

use receiver::datastream;
use receiver::ds_relay::{self, FrameBuf, DATA_HEADER_LEN, DS_CLOSE, DS_DATA, DS_ERR, DS_OPEN};
use rtsp::control::{ControlChannel, ControlKeys};

const CONFIG: &[u8] = include_bytes!("fixtures_vdp/config_request.bin");
const REGISTER: &[u8] = include_bytes!("fixtures_vdp/register_request.bin");
const DESTINATION: &[u8] = include_bytes!("fixtures_vdp/route_destination_write.bin");
const HIGH: &str = "FF4A6720-F2BE-4F56-A3E1-DB3B4E37D634";

struct Host {
    sock: TcpStream,
    fb: FrameBuf,
}

impl Host {
    fn connect(addr: std::net::SocketAddr) -> Self {
        let sock = TcpStream::connect(addr).unwrap();
        sock.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        Self { sock, fb: FrameBuf::default() }
    }

    fn next(&mut self) -> Vec<u8> {
        let mut buf = [0u8; 65536];
        loop {
            if let Some(m) = self.fb.next() {
                return m;
            }
            let n = self.sock.read(&mut buf).expect("seam read");
            assert!(n > 0, "seam closed");
            self.fb.push(&buf[..n]);
        }
    }

    fn send(&mut self, stream: u32, kind: &[u8; 4], ty: &[u8; 4], id: u64, status: u32, payload: &[u8]) {
        let mut m = vec![DS_DATA];
        m.extend_from_slice(&stream.to_be_bytes());
        m.extend_from_slice(kind);
        m.extend_from_slice(ty);
        m.extend_from_slice(&id.to_be_bytes());
        m.extend_from_slice(&status.to_be_bytes());
        m.extend_from_slice(payload);
        self.sock.write_all(&ds_relay::frame_msg(&m)).unwrap();
    }
}

struct Phone {
    sock: TcpStream,
    chan: ControlChannel,
    acc: Vec<u8>,
    rcs: Vec<u8>,
}

impl Phone {
    /// The next RCS message the box wrote, decrypted with the stream key.
    fn next(&mut self) -> Vec<u8> {
        let mut buf = [0u8; 65536];
        loop {
            // A message above the 1024-byte write chunk spans several crypto frames: reassemble
            // on the RCS totalLength, as the phone does.
            while let Some((pt, used)) = self.chan.decrypt_frame(&self.acc).expect("decrypt") {
                self.acc.drain(..used);
                self.rcs.extend_from_slice(&pt);
            }
            if self.rcs.len() >= 4 {
                let total = u32::from_be_bytes([self.rcs[0], self.rcs[1], self.rcs[2], self.rcs[3]]) as usize;
                if self.rcs.len() >= total {
                    return self.rcs.drain(..total).collect();
                }
            }
            let n = self.sock.read(&mut buf).expect("read");
            assert!(n > 0, "stream closed");
            self.acc.extend_from_slice(&buf[..n]);
        }
    }
}

#[test]
fn messages_cross_the_relay_unchanged_in_both_directions() {
    let seam = TcpListener::bind("127.0.0.1:0").unwrap();
    let seam_addr = seam.local_addr().unwrap();
    ds_relay::serve(seam);
    let mut host = Host::connect(seam_addr);

    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let phone_sock = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
    let (box_sock, _) = listener.accept().unwrap();
    phone_sock.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let write_key = [0x5Au8; 32];
    let keys = ControlKeys { read: [0x11; 32], write: write_key };
    let mut phone = Phone {
        sock: phone_sock,
        chan: ControlChannel::new(ControlKeys { read: write_key, write: [0x11; 32] }),
        acc: Vec::new(),
        rcs: Vec::new(),
    };
    // The seam connection is installed by the accept thread; wait for it by sending a message the
    // box must refuse and reading that refusal.
    host.send(999, b"asyn", b"cmnd", 0, 0, &[1]);
    assert_eq!(host.next(), [DS_ERR, 0, 0, 3, 231, ds_relay::ERR_NO_STREAM]);

    // ---- stream up: DS_OPEN names the stream, the session and the client type ------------------
    let mut stream = ds_relay::Stream::accepted(41, 7, &HIGH.to_lowercase());
    let open = host.next();
    assert_eq!(open[..9], [DS_OPEN, 0, 0, 0, 41, 0, 0, 0, 7]);
    assert_eq!(&open[9..], HIGH.as_bytes());
    // Before the key schedule is known nothing can be written.
    host.send(41, b"asyn", b"cmnd", 0, 0, &[1]);
    assert_eq!(host.next(), [DS_ERR, 0, 0, 0, 41, ds_relay::ERR_NO_STREAM]);
    stream.register_sink(box_sock, keys);

    // ---- phone → host: envelope fields and payload bytes as received ---------------------------
    for recorded in [CONFIG, REGISTER, DESTINATION] {
        stream.on_message(recorded);
        let m = host.next();
        assert_eq!(m[0], DS_DATA);
        assert_eq!(m[1..5], 41u32.to_be_bytes());
        assert_eq!(&m[5..9], &recorded[4..8], "kind as sent by the phone");
        assert_eq!(&m[9..13], &recorded[16..20], "message type as sent by the phone");
        assert_eq!(&m[13..21], &recorded[20..28]);
        assert_eq!(&m[21..25], &recorded[28..32]);
        assert_eq!(&m[DATA_HEADER_LEN..], &recorded[32..], "payload unchanged");
    }
    // A buffer that is not an RCS message is not relayed.
    stream.on_message(&[1, 2, 3]);

    // ---- host → phone: framed with the fields given, payload unchanged -------------------------
    host.send(41, b"asyn", b"cmnd", 0, 0, &CONFIG[32..]);
    let rcs = phone.next();
    assert_eq!(rcs, datastream::wrap(&CONFIG[32..]), "same envelope as the iAP path builds");
    host.send(41, b"rply", b"comm", 0x0102_0304_0506_0708, 0xFFFF_E5C9, &[]);
    let rcs = phone.next();
    let f = datastream::unwrap(&rcs).expect("envelope");
    assert_eq!((&f.kind, &f.msg_type, f.message_id, f.status), (b"rply", b"comm", 0x0102_0304_0506_0708, 0xFFFF_E5C9));
    assert!(f.payload.is_empty());

    // The size of the largest recorded device write (235,703 B) followed at once by a small
    // message: both arrive whole, in order, the large one byte for byte.
    let large: Vec<u8> = (0..235_703u32).map(|i| (i.wrapping_mul(2_654_435_761) >> 24) as u8).collect();
    host.send(41, b"asyn", b"cmnd", 0, 0, &large);
    host.send(41, b"asyn", b"cmnd", 0, 0, &REGISTER[32..]);
    let rcs = phone.next();
    assert_eq!(rcs.len(), 32 + large.len());
    assert_eq!(&rcs[32..], &large[..]);
    assert_eq!(phone.next(), datastream::wrap(&REGISTER[32..]));
    // …and the same size phone → host.
    stream.on_message(&datastream::envelope(b"asyn", b"comm", 0, 0, &large));
    let m = host.next();
    assert_eq!(&m[DATA_HEADER_LEN..], &large[..]);

    // ---- refusals ---------------------------------------------------------------------------------
    host.send(42, b"asyn", b"cmnd", 0, 0, &[1]);
    assert_eq!(host.next(), [DS_ERR, 0, 0, 0, 42, ds_relay::ERR_NO_STREAM]);
    host.send(41, b"none", b"cmnd", 0, 0, &[1]);
    assert_eq!(host.next(), [DS_ERR, 0, 0, 0, 41, ds_relay::ERR_MALFORMED]);
    host.sock.write_all(&ds_relay::frame_msg(&[DS_OPEN, 0, 0, 0, 41, 0, 0, 0, 0])).unwrap();
    assert_eq!(host.next(), [DS_ERR, 0, 0, 0, 41, ds_relay::ERR_MALFORMED]);

    // ---- a host that attaches later is told the open streams -----------------------------------
    let mut late = Host::connect(seam_addr);
    let open = late.next();
    assert_eq!(open[..9], [DS_OPEN, 0, 0, 0, 41, 0, 0, 0, 7]);
    stream.on_message(CONFIG);
    assert_eq!(&late.next()[DATA_HEADER_LEN..], &CONFIG[32..], "the newest seam connection receives");

    // ---- stream down: DS_CLOSE; later host messages have no stream -----------------------------
    drop(stream);
    assert_eq!(late.next(), [DS_CLOSE, 0, 0, 0, 41, 0]);
    late.send(41, b"asyn", b"cmnd", 0, 0, &[1]);
    assert_eq!(late.next(), [DS_ERR, 0, 0, 0, 41, ds_relay::ERR_NO_STREAM]);
}
