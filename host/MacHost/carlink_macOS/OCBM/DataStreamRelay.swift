// DataStreamRelay.swift — host end of CH_DATASTREAM (relayed CarPlay DataStreams, plan item G3).
//
// Foundation-only (compiled by tests/run_tests.sh).
//
// For each SETUP type-130 stream whose `clientTypeUUID` this app listed in the pushed
// `data_streams: {relay: […]}`, the adapter decrypts the phone's RemoteControlSession messages and
// hands envelope fields and payload bytes to this app unparsed; it frames, encrypts and writes
// what this app sends. Every protocol on such a stream (VehicleDataProtocol today) is implemented
// here, in the app.
//
// Seam framing, endpoint to endpoint (carplayd ↔ this app; ocbmd is a byte pipe, like CH_RTSP):
//   [u32 BE "DSTR"][u32 BE len][msg],  len ≤ 512 KiB
// Messages (all fields big-endian; `crates/ocbm-proto` DS_*):
//   0x01 DS_OPEN   box→host  [stream u32][session u32][clientTypeUUID, 36 ASCII, upper case]
//   0x02 DS_CLOSE  box→host  [stream u32][reason u8]
//   0x03 DS_DATA   both      [stream u32][kind 4CC][type 4CC][messageID u64][status u32][payload]
//   0x04 DS_ERR    box→host  [stream u32][code u8]   a host DS_DATA the box did not send

import Foundation

/// One CH_DATASTREAM seam message.
enum DSMessage: Equatable, Sendable {
    case open(stream: UInt32, session: UInt32, clientType: String)
    case close(stream: UInt32, reason: UInt8)
    case data(DSData)
    case error(stream: UInt32, code: UInt8)

    private static func u32(_ m: [UInt8], _ at: Int) -> UInt32 {
        UInt32(m[at]) << 24 | UInt32(m[at + 1]) << 16 | UInt32(m[at + 2]) << 8 | UInt32(m[at + 3])
    }

    /// nil = shorter than its op requires, or an op this build does not know.
    static func parse(_ m: [UInt8]) -> DSMessage? {
        guard m.count >= 5 else { return nil }
        let stream = u32(m, 1)
        switch m[0] {
        case OCBM.dsOpen:
            guard m.count >= 9 else { return nil }
            return .open(stream: stream, session: u32(m, 5), clientType: String(decoding: m[9...], as: UTF8.self).uppercased())
        case OCBM.dsClose:
            guard m.count >= 6 else { return nil }
            return .close(stream: stream, reason: m[5])
        case OCBM.dsData:
            guard m.count >= OCBM.dsDataHeaderLen else { return nil }
            var id: UInt64 = 0
            for b in m[13..<21] { id = id << 8 | UInt64(b) }
            return .data(DSData(stream: stream, kind: Array(m[5..<9]), type: Array(m[9..<13]), messageID: id,
                                status: u32(m, 21), payload: Array(m[OCBM.dsDataHeaderLen...])))
        case OCBM.dsErr:
            guard m.count >= 6 else { return nil }
            return .error(stream: stream, code: m[5])
        default:
            return nil
        }
    }

    /// Text for a DS_ERR code.
    static func errorName(_ code: UInt8) -> String {
        switch code {
        case OCBM.dsErrNoStream: return "no_stream"
        case OCBM.dsErrMalformed: return "malformed"
        case OCBM.dsErrWriteFailed: return "write_failed"
        case OCBM.dsErrQueueFull: return "queue_full"
        case OCBM.dsErrTooLarge: return "too_large"
        default: return "code_\(code)"
        }
    }
}

/// One RemoteControlSession message on a relayed stream: the 32-byte envelope's fields and the
/// payload.
struct DSData: Equatable, Sendable {
    /// Envelope transport kind: a reply is owed for `sync` only.
    static let kindAsyn: [UInt8] = Array("asyn".utf8)
    static let kindSync: [UInt8] = Array("sync".utf8)
    static let kindRply: [UInt8] = Array("rply".utf8)
    /// Message type the phone sends.
    static let typeComm: [UInt8] = Array("comm".utf8)
    /// Message type the accessory sends — the only one the phone's dispatch accepts
    /// (docs/carplay/05_METADATA_AND_CONTROLS.md §1).
    static let typeCmnd: [UInt8] = Array("cmnd".utf8)

    var stream: UInt32
    var kind: [UInt8]
    var type: [UInt8]
    var messageID: UInt64 = 0
    var status: UInt32 = 0
    var payload: [UInt8]

    /// An accessory → phone message with no reply owed: `asyn` / `cmnd`.
    static func outbound(stream: UInt32, payload: [UInt8]) -> DSData {
        DSData(stream: stream, kind: kindAsyn, type: typeCmnd, payload: payload)
    }

    /// The DS_DATA seam message.
    var message: [UInt8] {
        var m: [UInt8] = []
        m.reserveCapacity(OCBM.dsDataHeaderLen + payload.count)
        m.append(OCBM.dsData)
        for s in [24, 16, 8, 0] { m.append(UInt8(truncatingIfNeeded: stream >> UInt32(s))) }
        m.append(contentsOf: kind.prefix(4))
        m.append(contentsOf: type.prefix(4))
        for s in stride(from: 56, through: 0, by: -8) { m.append(UInt8(truncatingIfNeeded: messageID >> UInt64(s))) }
        for s in [24, 16, 8, 0] { m.append(UInt8(truncatingIfNeeded: status >> UInt32(s))) }
        m.append(contentsOf: payload)
        return m
    }
}

/// Seam framing: `[u32 BE "DSTR"][u32 BE len][msg]`. The decoder resyncs on the magic (a frame cut
/// short on the OCBM leg costs that message, not the stream).
struct DSFrameBuf {
    private var buf: [UInt8] = []
    private var head = 0

    static func frame(_ msg: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(8 + msg.count)
        for s in [24, 16, 8, 0] { out.append(UInt8(truncatingIfNeeded: OCBM.dsSeamMagic >> UInt32(s))) }
        for s in [24, 16, 8, 0] { out.append(UInt8(truncatingIfNeeded: UInt32(msg.count) >> UInt32(s))) }
        out.append(contentsOf: msg)
        return out
    }

    mutating func push(_ data: [UInt8]) {
        if head > 0, head == buf.count { buf.removeAll(keepingCapacity: true); head = 0 }
        buf.append(contentsOf: data)
    }

    /// The next complete message; nil = more bytes are needed.
    mutating func next() -> [UInt8]? {
        let magic: [UInt8] = [0x44, 0x53, 0x54, 0x52]
        while true {
            // Resync: drop everything ahead of the first magic; with none, keep the last 3 bytes.
            var found = -1
            if buf.count - head >= 4 {
                var i = head
                let last = buf.count - 4
                while i <= last {
                    if buf[i] == magic[0], buf[i + 1] == magic[1], buf[i + 2] == magic[2], buf[i + 3] == magic[3] { found = i; break }
                    i += 1
                }
            }
            if found < 0 {
                let keep = min(buf.count - head, 3)
                buf.removeFirst(buf.count - keep)
                head = 0
                return nil
            }
            head = found
            if buf.count - head < 8 { compact(); return nil }
            let len = Int(buf[head + 4]) << 24 | Int(buf[head + 5]) << 16 | Int(buf[head + 6]) << 8 | Int(buf[head + 7])
            if len > OCBM.dsSeamMax {
                head += 1
                continue
            }
            if buf.count - head < 8 + len { compact(); return nil }
            let msg = Array(buf[(head + 8)..<(head + 8 + len)])
            head += 8 + len
            return msg
        }
    }

    private mutating func compact() {
        if head > 0 { buf.removeFirst(head); head = 0 }
    }
}

/// The host end of the DataStream relay: reassembles CH_DATASTREAM bytes, tracks the open streams
/// and hands each message to its handler on the caller's thread (the OCBM read queue), so a reply
/// is on its way before anything else is done with the message.
final class DataStreamRelay: @unchecked Sendable {
    /// The relay of the current OCBM link, for `get session` (set by the app; nil = no link).
    nonisolated(unsafe) static weak var active: DataStreamRelay?

    struct Stream: Equatable, Sendable {
        var id: UInt32
        var session: UInt32
        var clientType: String
        var received = 0
        var receivedBytes = 0
    }

    /// Framed seam bytes → CH_DATASTREAM. Prod wires it to `OCBMClient.sendDataStream`.
    private let transmit: @Sendable ([UInt8]) -> Void
    private let lock = NSLock()
    private var frameBuf = DSFrameBuf()
    private var streams: [UInt32: Stream] = [:]
    private var counters = (opened: 0, closed: 0, sent: 0, sentBytes: 0, errors: 0, undecodable: 0)
    private var lastError: String?

    // Every callback runs on the caller's thread (the OCBM read queue; `linkReset` on whichever
    // queue ends the link). `@Sendable` keeps a closure formed in a main-actor context from
    // inheriting that isolation: such a closure traps (`dispatch_assert_queue`) when called here.
    /// A stream came up. Called before any of its data.
    var onOpen: (@Sendable (Stream) -> Void)?
    /// One message from the phone, with the stream it arrived on.
    var onData: (@Sendable (Stream, DSData) -> Void)?
    var onClose: (@Sendable (Stream, UInt8) -> Void)?
    /// The box did not send a message of ours (`DSMessage.errorName`).
    var onError: (@Sendable (UInt32, UInt8) -> Void)?
    var log: (@Sendable (String) -> Void)?

    init(transmit: @escaping @Sendable ([UInt8]) -> Void) {
        self.transmit = transmit
    }

    /// Feed raw CH_DATASTREAM payload bytes (OCBM read queue).
    func feed(_ payload: [UInt8]) {
        var messages: [[UInt8]] = []
        lock.lock()
        frameBuf.push(payload)
        while let msg = frameBuf.next() { messages.append(msg) }
        lock.unlock()
        for msg in messages { dispatch(msg) }
    }

    private func dispatch(_ raw: [UInt8]) {
        guard let msg = DSMessage.parse(raw) else {
            lock.lock(); counters.undecodable += 1; lock.unlock()
            log?("undecodable seam message (\(raw.count) B, op \(raw.first.map(String.init) ?? "-"))")
            return
        }
        switch msg {
        case .open(let id, let session, let clientType):
            let s = Stream(id: id, session: session, clientType: clientType)
            lock.lock()
            let known = streams[id] != nil
            streams[id] = s
            if !known { counters.opened += 1 }
            lock.unlock()
            // The box repeats DS_OPEN for open streams when the seam reconnects.
            if !known {
                log?("stream \(id) open: clientType \(clientType) session \(session)")
                onOpen?(s)
            }
        case .data(let d):
            lock.lock()
            var s = streams[d.stream]
            s?.received += 1
            s?.receivedBytes += d.payload.count
            if let s { streams[d.stream] = s }
            lock.unlock()
            guard let s else {
                log?("data for stream \(d.stream) with no DS_OPEN (\(d.payload.count) B) — dropped")
                return
            }
            onData?(s, d)
        case .close(let id, let reason):
            lock.lock()
            let s = streams.removeValue(forKey: id)
            if s != nil { counters.closed += 1 }
            lock.unlock()
            if let s {
                log?("stream \(id) closed (reason \(reason)): \(s.received) messages, \(s.receivedBytes) B received")
                onClose?(s, reason)
            }
        case .error(let id, let code):
            lock.lock()
            counters.errors += 1
            lastError = "stream \(id): \(DSMessage.errorName(code))"
            lock.unlock()
            log?("box did not send a message for stream \(id): \(DSMessage.errorName(code))")
            onError?(id, code)
        }
    }

    /// Send messages on one stream, in order, as one contiguous run of seam bytes.
    func send(_ messages: [DSData]) {
        guard !messages.isEmpty else { return }
        var framed: [UInt8] = []
        framed.reserveCapacity(messages.reduce(0) { $0 + $1.payload.count + OCBM.dsDataHeaderLen + 8 })
        for m in messages { framed.append(contentsOf: DSFrameBuf.frame(m.message)) }
        lock.lock()
        counters.sent += messages.count
        counters.sentBytes += messages.reduce(0) { $0 + $1.payload.count }
        lock.unlock()
        transmit(framed)
    }

    /// The OCBM link ended: every stream is gone with it.
    func linkReset() {
        lock.lock()
        let open = Array(streams.values)
        streams = [:]
        frameBuf = DSFrameBuf()
        lock.unlock()
        for s in open { onClose?(s, 0xFF) }
    }

    var openStreams: [Stream] {
        lock.lock(); defer { lock.unlock() }
        return streams.values.sorted { $0.id < $1.id }
    }

    /// `get session` → `dataStreams`.
    var snapshot: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return [
            "open": streams.values.sorted { $0.id < $1.id }.map {
                ["stream": Int($0.id), "session": Int($0.session), "clientType": $0.clientType,
                 "received": $0.received, "receivedBytes": $0.receivedBytes] as [String: Any]
            },
            "opened": counters.opened, "closed": counters.closed, "sent": counters.sent, "sentBytes": counters.sentBytes,
            "boxErrors": counters.errors, "lastBoxError": lastError.map { $0 as Any } ?? NSNull(),
            "undecodable": counters.undecodable,
        ]
    }
}
