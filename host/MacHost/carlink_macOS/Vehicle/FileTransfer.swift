// FileTransfer.swift — receiver end of the phone's `CarPlayUpdateData` file transfer (the
// `fileTransfer` option): RCS replies, chunk reassembly, the closing accept message.
//
// Foundation-only (compiled by tests/run_tests.sh).
//
// Sources:
// * Client type `09A8AA2D-8932-4048-9492-6B658D42C2A3` (`CarPlayUpdateData`): device capture
//   (iPhone syslog `RCS ref creation start for: CarPlayUpdateData`, relayed stream DS_OPEN).
// * Message dictionary (OPACK): `messageType`, `sessionID`, `payloadType`, `chunkCount`,
//   `certificate`, `signature`, `additions`, `chunkIndex`, `data`, `checksum`, `accepted`.
//   messageType 1 = header (`AirPlayReceiverSessionSendLogArchive` CarPlaySDK 0xbe98: sets
//   messageType 1, sessionID, payloadType, chunkCount), 2 = payload chunk
//   (`_AirPlayReceiverSessionSendNextLogArchiveChunk` 0x274038: messageType 2, sessionID,
//   chunkIndex, data), 3 = request (`_AirPlayReceiverSessionLogTransferDataReceive` 0x2750b8,
//   `cmp w0, 3`), 5 = accept (same function, `cmp w0, 5`, key `accepted`).
// * Accept message the receiver sends: `{messageType: 5, accepted: status}` (iOS 27 carkitd
//   `-[CRFileReceiver _fileQueue_sendFileAcceptMessageWithStatus:]` 0x10003ba1c: two-entry
//   dictionary, keys `messageType` / `accepted`, messageType value the NSNumber constant 5).
//   Status 0 = accepted (`-[CRFileSender _internalQueue_handleFileAcceptMessage:]` 0x10003defc:
//   value 0 → "file transfer was accepted", else "file was declined with status").
// * RCS reply: `_controlServer_sendResponseInternal` (CarPlaySDK 0x27d3e0): kind `rply`,
//   messageType field 0, the request's messageID, OSStatus; payload = the response object as a
//   binary property list, or no payload when there is no response object.
// * The sender's flow control: `-[CRFileSender didSendMessageForChannel:]` signals the chunk
//   queue; "waiting on chunk to send" times out after 60 s (device capture, no reply sent).
// Not given by any source read: the reply payload the phone's sender expects (if any), the
// `checksum` algorithm, and the data the `signature` covers.

import CryptoKit
import Foundation

enum FileTransfer {
    /// `CarPlayUpdateData` (device capture).
    static let clientType = "09A8AA2D-8932-4048-9492-6B658D42C2A3"

    enum MessageType: Int64 {
        case header = 1
        case payload = 2
        case request = 3
        case accept = 5
    }

    /// Accept status meaning accepted (carkitd `_internalQueue_handleFileAcceptMessage:`).
    static let acceptedStatus: Int64 = 0

    /// The payload of the `rply` sent for each inbound `sync` message (lever
    /// `ultraprobe.filetransfer.reply`).
    enum ReplyMode: String, CaseIterable, Codable, Sendable {
        /// No payload: `_controlServer_sendResponseInternal` with no response object.
        case empty
        /// An empty OPACK dictionary (`0xE0`).
        case opackEmpty = "opack-empty"
        /// OPACK `{messageType, sessionID, chunkIndex}` copied from the request (keys present only).
        case echoKeys = "echo-keys"
        /// No `rply` at all.
        case none

        static func parse(_ s: String) -> ReplyMode? { ReplyMode(rawValue: s.lowercased()) }
    }

    /// RCS reply header message type (`_controlServer_sendResponseInternal`: 0).
    static let replyType: [UInt8] = [0, 0, 0, 0]

    /// The `rply` for one inbound message; nil for a message that owes none or for mode `none`.
    static func reply(to d: DSData, mode: ReplyMode, request: OPACKValue?) -> DSData? {
        guard d.kind == DSData.kindSync, mode != .none else { return nil }
        let payload: [UInt8]
        switch mode {
        case .empty, .none: payload = []
        case .opackEmpty: payload = OPACKValue.dict([]).encoded()
        case .echoKeys:
            var pairs: [OPACKPair] = []
            for k in ["messageType", "sessionID", "chunkIndex"] {
                if let v = request?[k] { pairs.append(OPACKPair(key: .string(k), value: v)) }
            }
            payload = OPACKValue.dict(pairs).encoded()
        }
        return DSData(stream: d.stream, kind: DSData.kindRply, type: replyType, messageID: d.messageID, status: 0, payload: payload)
    }

    /// `{messageType: 5, accepted: status}`, accessory → phone (`asyn` / `cmnd`).
    static func acceptMessage(stream: UInt32, status: Int64) -> DSData {
        DSData.outbound(stream: stream, payload: OPACKValue.dict([
            OPACKPair(key: .string("messageType"), value: .int(MessageType.accept.rawValue)),
            OPACKPair(key: .string("accepted"), value: .int(status)),
        ]).encoded())
    }

    /// Lower-case hex.
    static func hex<S: Sequence>(_ b: S) -> String where S.Element == UInt8 { b.map { String(format: "%02x", $0) }.joined() }

    /// A `checksum` value compared with the chunk data under the digests its length allows.
    /// The algorithm is not given by any source read.
    static func checksumText(_ v: OPACKValue, data: [UInt8]) -> String {
        var sum: [UInt8]
        switch v {
        case .data(let b): sum = b
        case .string(let s):
            let h = s.lowercased()
            guard h.count % 2 == 0, h.allSatisfy(\.isHexDigit) else { return "checksum \(v.text)" }
            sum = []
            var i = h.startIndex
            while i < h.endIndex {
                let j = h.index(i, offsetBy: 2)
                sum.append(UInt8(h[i..<j], radix: 16)!)
                i = j
            }
        case .int(let n): return "checksum int \(n)"
        default: return "checksum \(v.text)"
        }
        let candidates: [(String, [UInt8])] = [
            ("sha256", Array(SHA256.hash(data: data))),
            ("sha1", Array(Insecure.SHA1.hash(data: data))),
            ("md5", Array(Insecure.MD5.hash(data: data))),
        ]
        let match = candidates.first { $0.1 == sum }?.0
        return "checksum \(sum.count) B \(hex(sum.prefix(8)))" + (sum.count > 8 ? "…" : "")
            + (match.map { " = \($0)(data)" } ?? " (matches none of sha256/sha1/md5 of data)")
    }
}

/// One transfer's chunks, in memory until every index of `0..<chunkCount` is present.
struct FileTransferAssembly: Sendable {
    /// Ceiling on the bytes held (the header's chunkCount is the peer's).
    static let maxBytes = 256 * 1024 * 1024

    enum Added: Equatable, Sendable {
        case stored
        /// The index was already present; the new data replaced it.
        case duplicate
        case outOfRange
        case tooLarge
    }

    let sessionID: String
    let chunkCount: Int
    private(set) var chunks: [Int: [UInt8]] = [:]
    private(set) var bytes = 0

    init(sessionID: String, chunkCount: Int) {
        self.sessionID = sessionID
        self.chunkCount = chunkCount
    }

    mutating func add(index: Int, data: [UInt8]) -> Added {
        guard index >= 0, index < chunkCount else { return .outOfRange }
        let old = chunks[index]
        guard bytes - (old?.count ?? 0) + data.count <= Self.maxBytes else { return .tooLarge }
        chunks[index] = data
        bytes += data.count - (old?.count ?? 0)
        return old == nil ? .stored : .duplicate
    }

    var received: Int { chunks.count }
    var complete: Bool { chunkCount > 0 && chunks.count == chunkCount }

    /// Indices of `0..<chunkCount` not received, ascending.
    var missing: [Int] { (0..<chunkCount).filter { chunks[$0] == nil } }

    /// The chunks concatenated in index order; nil while incomplete.
    func assembled() -> [UInt8]? {
        guard complete else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(bytes)
        for i in 0..<chunkCount { out.append(contentsOf: chunks[i]!) }
        return out
    }
}

/// The `CarPlayUpdateData` receiver for one relayed stream: answers every `sync` message with a
/// `rply` (mode `ReplyMode`) before anything else, decodes header and chunks, reassembles, and
/// on completion writes `payload.bin` to the store directory, logs its size and SHA-256 and
/// sends the accept message (status 0). Certificate, signature and additions are written as
/// received; nothing is verified (the signed data is not given by any source read).
///
/// Callable from any thread; file writes run on one serial background queue.
final class FileTransferResponder: @unchecked Sendable {
    /// Chunk lines logged one per message; after that a progress line every `progressEvery` chunks.
    static let chunkLines = 5
    static let progressEvery = 10

    let stream: UInt32
    let mode: FileTransfer.ReplyMode
    private let directory: @Sendable () -> URL?
    private let send: @Sendable ([DSData]) -> Void
    private let log: @Sendable (String) -> Void
    private let io = DispatchQueue(label: "carlink.filetransfer", qos: .utility)
    private let lock = NSLock()
    private var assembly: FileTransferAssembly?
    private var chunkMessages = 0
    private var replies = 0
    private var completed = 0
    /// The current assembly was written and accepted.
    private var finished = false
    private var undecodable = 0
    /// Last completed transfer: file name, size, SHA-256 (tests, `get session`).
    private(set) var lastResult: (file: String, size: Int, sha256: String)?

    init(stream: UInt32, mode: FileTransfer.ReplyMode, directory: @escaping @Sendable () -> URL?,
         send: @escaping @Sendable ([DSData]) -> Void, log: @escaping @Sendable (String) -> Void) {
        self.stream = stream
        self.mode = mode
        self.directory = directory
        self.send = send
        self.log = log
    }

    /// Wait until every file write queued so far ran.
    func flush() { io.sync {} }

    var result: (file: String, size: Int, sha256: String)? {
        lock.lock(); defer { lock.unlock() }
        return lastResult
    }

    func handle(_ d: DSData) {
        let value = try? OPACK.decode(d.payload)
        // The reply first: the phone's sender waits for it before the next message.
        if let r = FileTransfer.reply(to: d, mode: mode, request: value) {
            send([r])
            lock.lock(); replies += 1; lock.unlock()
        }
        guard let value, case .dict = value else {
            lock.lock(); undecodable += 1; let n = undecodable; lock.unlock()
            if n <= 4 { log("file transfer: stream \(stream) id=\(d.messageID) \(d.payload.count) B not an OPACK dictionary") }
            return
        }
        let type = value["messageType"]?.intValue
        switch type.flatMap(FileTransfer.MessageType.init(rawValue:)) {
        case .header: header(value, d)
        case .payload: chunk(value, d)
        default:
            let keys = value.dictValue?.compactMap { $0.key.stringValue }.joined(separator: ",") ?? ""
            log("file transfer: stream \(stream) messageType \(type.map(String.init) ?? "-") id=\(d.messageID) kind=\(String(decoding: d.kind, as: UTF8.self)) keys \(keys) — not handled")
        }
    }

    private func header(_ v: OPACKValue, _ d: DSData) {
        let session = v["sessionID"]?.stringValue ?? ""
        let count = Int(v["chunkCount"]?.intValue ?? 0)
        let cert = v["certificate"]?.dataValue
        let sig = v["signature"]?.dataValue
        let add = v["additions"]?.dataValue
        lock.lock()
        let previous = assembly
        assembly = FileTransferAssembly(sessionID: session, chunkCount: count)
        chunkMessages = 0
        finished = false
        lock.unlock()
        if let p = previous, !p.complete {
            log("file transfer: stream \(stream) new header while session \(p.sessionID) had \(p.received)/\(p.chunkCount) chunks — discarded")
        }
        log("file transfer: stream \(stream) header id=\(d.messageID) kind=\(String(decoding: d.kind, as: UTF8.self)) sessionID=\(session) "
            + "payloadType=\(v["payloadType"]?.text ?? "-") version=\(v["version"]?.text ?? "-") chunkCount=\(count) "
            + "certificate=\(cert?.count ?? 0) B signature=\(sig?.count ?? 0) B additions=\(add?.count ?? 0) B; reply=\(mode.rawValue)")
        let files: [(String, [UInt8]?)] = [("certificate.pem", cert), ("signature.bin", sig), ("additions.bin", add)]
        write(files.compactMap { n, b in b.map { (n, $0) } }, session: session)
    }

    private func chunk(_ v: OPACKValue, _ d: DSData) {
        let index = v["chunkIndex"]?.intValue.map(Int.init)
        let data = v["data"]?.dataValue
        guard let index, let data else {
            log("file transfer: stream \(stream) payload id=\(d.messageID) without chunkIndex/data — ignored")
            return
        }
        lock.lock()
        guard var a = assembly else {
            lock.unlock()
            log("file transfer: stream \(stream) chunk \(index) before any header — ignored")
            return
        }
        let added = a.add(index: index, data: data)
        assembly = a
        chunkMessages += 1
        let n = chunkMessages
        let done = a.complete && !finished
        if done { finished = true }
        lock.unlock()
        let sum = v["checksum"].map { FileTransfer.checksumText($0, data: data) } ?? "no checksum"
        if n <= Self.chunkLines || added != .stored {
            log("file transfer: stream \(stream) chunk \(index) id=\(d.messageID) \(data.count) B \(sum) → \(added) (\(a.received)/\(a.chunkCount))")
        } else if a.received % Self.progressEvery == 0 {
            log("file transfer: stream \(stream) progress \(a.received)/\(a.chunkCount) chunks, \(a.bytes) B")
        }
        if done { finish(a) }
    }

    private func finish(_ a: FileTransferAssembly) {
        guard let bytes = a.assembled() else { return }
        lock.lock(); completed += 1; let n = completed; lock.unlock()
        let digest = FileTransfer.hex(SHA256.hash(data: bytes))
        let name = n == 1 ? "payload.bin" : "payload-\(n).bin"
        lock.lock(); lastResult = (name, bytes.count, digest); lock.unlock()
        log("file transfer: stream \(stream) session \(a.sessionID) complete: \(a.chunkCount) chunks, \(bytes.count) B, sha256 \(digest) → \(name)")
        write([(name, bytes)], session: a.sessionID)
        send([FileTransfer.acceptMessage(stream: stream, status: FileTransfer.acceptedStatus)])
        log("file transfer: stream \(stream) sent accept {messageType: 5, accepted: \(FileTransfer.acceptedStatus)}")
    }

    private func write(_ files: [(String, [UInt8])], session: String) {
        guard !files.isEmpty else { return }
        let dir = directory()
        io.async { [log, stream] in
            guard let dir else { log("file transfer: stream \(stream) no store directory — \(files.map(\.0).joined(separator: ", ")) not written"); return }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for (name, b) in files { try Data(b).write(to: dir.appendingPathComponent(name)) }
            } catch {
                log("file transfer: stream \(stream) write failed: \(error.localizedDescription)")
            }
        }
    }

    /// The stream closed: the closing line (missing chunks of an incomplete transfer).
    func closed() {
        lock.lock()
        let a = assembly
        let r = replies, c = completed
        lock.unlock()
        var line = "file transfer: stream \(stream) closed: \(r) replies, \(c) transfers complete"
        if let a, !a.complete {
            let m = a.missing
            line += "; session \(a.sessionID) incomplete \(a.received)/\(a.chunkCount), missing \(m.count): "
                + m.prefix(16).map(String.init).joined(separator: ",") + (m.count > 16 ? ",…" : "")
        }
        log(line)
    }
}
