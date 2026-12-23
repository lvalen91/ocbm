// CarPlayUpdateData file transfer (host side): the captured header (tests/fixtures/
// filetransfer_header.bin, iPhone `sync`/`comm` payload, 3516 B), the `rply` and accept framing,
// reassembly order and missing chunks, and the responder through `UnownedStreamHandler`.

import CryptoKit
import Foundation
import Synchronization

private func headerFixture() -> [UInt8] {
    guard let d = FileManager.default.contents(atPath: "tests/fixtures/filetransfer_header.bin"), d.count == 3516 else {
        check(false, "fixture filetransfer_header.bin is readable (run from host/MacHost)")
        return []
    }
    return Array(d)
}

private func chunkMessage(session: String, index: Int, data: [UInt8], checksum: [UInt8]? = nil) -> [UInt8] {
    var pairs: [OPACKPair] = [
        OPACKPair(key: .string("messageType"), value: .int(2)),
        OPACKPair(key: .string("sessionID"), value: .string(session)),
        OPACKPair(key: .string("chunkIndex"), value: .int(Int64(index))),
        OPACKPair(key: .string("data"), value: .data(data)),
    ]
    if let checksum { pairs.append(OPACKPair(key: .string("checksum"), value: .data(checksum))) }
    return OPACKValue.dict(pairs).encoded()
}

private func headerMessage(session: String, chunkCount: Int) -> [UInt8] {
    OPACKValue.dict([
        OPACKPair(key: .string("messageType"), value: .int(1)),
        OPACKPair(key: .string("sessionID"), value: .string(session)),
        OPACKPair(key: .string("payloadType"), value: .int(1)),
        OPACKPair(key: .string("chunkCount"), value: .int(Int64(chunkCount))),
        OPACKPair(key: .string("version"), value: .int(985)),
        OPACKPair(key: .string("certificate"), value: .data(Array("-----BEGIN CERTIFICATE-----\n".utf8))),
        OPACKPair(key: .string("signature"), value: .data([0x30, 0x44])),
    ]).encoded()
}

func runFileTransferTests() {
    section("File transfer — captured header (CarPlayUpdateData)")
    let raw = headerFixture()
    let header = try? OPACK.decode(raw)
    do {
        check(header?["messageType"]?.intValue == 1 && header?["payloadType"]?.intValue == 1
                && header?["chunkCount"]?.intValue == 301 && header?["version"]?.intValue == 985,
              "header: messageType 1, payloadType 1, chunkCount 301, version 985")
        check(header?["sessionID"]?.stringValue == "6537794D-003E-4D31-B3A9-06ECCF3C8703", "header: sessionID")
        check(header?["certificate"]?.dataValue?.count == 2408 && header?["signature"]?.dataValue?.count == 70
                && header?["additions"]?.dataValue?.count == 898, "header: certificate 2408 B, signature 70 B, additions 898 B")
        check(header?["certificate"]?.dataValue.map { String(decoding: $0.prefix(27), as: UTF8.self) } == "-----BEGIN CERTIFICATE-----",
              "certificate is PEM text")
    }

    section("File transfer — rply and accept framing")
    do {
        let id: UInt64 = 648518853024772864
        let sync = DSData(stream: 2, kind: DSData.kindSync, type: DSData.typeComm, messageID: id, payload: raw)
        let r = FileTransfer.reply(to: sync, mode: .empty, request: header)
        let idBytes: [UInt8] = (0..<8).map { UInt8(truncatingIfNeeded: id >> UInt64(56 - 8 * $0)) }
        let expected: [UInt8] = [OCBM.dsData, 0, 0, 0, 2] + Array("rply".utf8) + [0, 0, 0, 0] + idBytes + [0, 0, 0, 0]
        check(r?.message == expected, "empty: DS_DATA stream 2, 'rply', type 0, the request's id, status 0, no payload")
        check(FileTransfer.reply(to: sync, mode: .opackEmpty, request: header)?.payload == [0xE0], "opack-empty: 0xE0")
        let echo = FileTransfer.reply(to: sync, mode: .echoKeys, request: header).flatMap { try? OPACK.decode($0.payload) }
        check(echo?.dictValue?.count == 2 && echo?["messageType"]?.intValue == 1
                && echo?["sessionID"]?.stringValue == "6537794D-003E-4D31-B3A9-06ECCF3C8703", "echo-keys on a header: messageType, sessionID")
        let chunkReq = try? OPACK.decode(chunkMessage(session: "S", index: 7, data: [1, 2]))
        let echo2 = FileTransfer.reply(to: sync, mode: .echoKeys, request: chunkReq).flatMap { try? OPACK.decode($0.payload) }
        check(echo2?.dictValue?.map { $0.key.stringValue ?? "" } == ["messageType", "sessionID", "chunkIndex"] && echo2?["chunkIndex"]?.intValue == 7,
              "echo-keys on a chunk: messageType, sessionID, chunkIndex")
        check(FileTransfer.reply(to: sync, mode: .none, request: header) == nil, "none: no reply")
        let asyn = DSData(stream: 2, kind: DSData.kindAsyn, type: DSData.typeComm, payload: raw)
        check(FileTransfer.reply(to: asyn, mode: .empty, request: header) == nil, "an 'asyn' message owes no reply")
        let accept = FileTransfer.acceptMessage(stream: 2, status: 0)
        check(accept.kind == DSData.kindAsyn && accept.type == DSData.typeCmnd && accept.messageID == 0
                && accept.payload == [0xE2, 0x4B] + Array("messageType".utf8) + [0x0D, 0x48] + Array("accepted".utf8) + [0x08],
              "accept: asyn/cmnd, OPACK {messageType: 5, accepted: 0}")
        check(FileTransfer.ReplyMode.parse("ECHO-KEYS") == .echoKeys && FileTransfer.ReplyMode.parse("x") == nil
                && FileTransfer.ReplyMode.allCases.map(\.rawValue) == ["empty", "opack-empty", "echo-keys", "none"], "reply mode names")
        let data: [UInt8] = [1, 2, 3]
        check(FileTransfer.checksumText(.data(Array(SHA256.hash(data: data))), data: data).hasSuffix("= sha256(data)")
                && FileTransfer.checksumText(.data([1, 2]), data: data).hasSuffix("(matches none of sha256/sha1/md5 of data)")
                && FileTransfer.checksumText(.string(FileTransfer.hex(Insecure.MD5.hash(data: data))), data: data).hasSuffix("= md5(data)"),
              "checksum compared with sha256 / sha1 / md5")
    }

    section("File transfer — reassembly order, duplicates, missing chunks")
    do {
        var a = FileTransferAssembly(sessionID: "S", chunkCount: 4)
        check(a.add(index: 2, data: [2, 2]) == .stored && a.add(index: 0, data: [0]) == .stored && a.add(index: 4, data: [9]) == .outOfRange
                && a.add(index: -1, data: [9]) == .outOfRange, "out of order stored; index outside 0..<chunkCount refused")
        check(!a.complete && a.missing == [1, 3] && a.assembled() == nil, "incomplete: missing 1,3; nothing assembled")
        check(a.add(index: 2, data: [2, 2, 2]) == .duplicate && a.bytes == 4, "a repeated index replaces its data")
        _ = a.add(index: 3, data: [3]); _ = a.add(index: 1, data: [1, 1])
        check(a.complete && a.missing.isEmpty && a.assembled() == [0, 1, 1, 2, 2, 2, 3], "complete: concatenated in index order")
        var z = FileTransferAssembly(sessionID: "S", chunkCount: 0)
        check(!z.complete && z.add(index: 0, data: [1]) == .outOfRange, "chunkCount 0 never completes")
    }

    section("File transfer — responder through UnownedStreamHandler")
    do {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("carlink-ft-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let sent = Mutex<[DSData]>([])
        let lines = Mutex<[String]>([])
        let h = UnownedStreamHandler(base: base, now: { Date(timeIntervalSince1970: 0) }, clock: { 0 },
                                     send: { m in sent.withLock { $0.append(contentsOf: m) } },
                                     log: { l in lines.withLock { $0.append(l) } })
        h.opened(stream: 3, clientType: "11111111-2222-4333-8444-555555555555", store: true)
        h.opened(stream: 2, clientType: FileTransfer.clientType.lowercased(), store: true, replyMode: .empty)
        check(h.responder(3) == nil && h.responder(2)?.mode == .empty, "a responder only on CarPlayUpdateData")
        h.opened(stream: 4, clientType: FileTransfer.clientType, store: false)
        check(h.responder(4) == nil, "no responder with the store off")

        var id: UInt64 = 100
        func phone(_ payload: [UInt8]) { id += 1; h.data(DSData(stream: 2, kind: DSData.kindSync, type: DSData.typeComm, messageID: id, payload: payload)) }
        let chunks: [[UInt8]] = (0..<12).map { i in [UInt8](repeating: UInt8(i), count: 100 + i) }
        phone(headerMessage(session: "SESS", chunkCount: chunks.count))
        check(sent.withLock { $0.count } == 1 && sent.withLock { $0[0] }.kind == DSData.kindRply && sent.withLock { $0[0] }.messageID == 101,
              "the header is answered with a rply carrying its id")
        // Out of order, one with a SHA-256 checksum, one repeated.
        let order = [1, 0, 2, 3, 5, 4, 6, 7, 8, 9, 11, 10]
        for (n, i) in order.enumerated() {
            phone(chunkMessage(session: "SESS", index: i, data: chunks[i], checksum: n == 0 ? Array(SHA256.hash(data: chunks[i])) : nil))
            if n == 3 { phone(chunkMessage(session: "SESS", index: 3, data: chunks[3])) }
        }
        let all = sent.withLock { $0 }
        check(all.count == 1 + 13 + 1 && all.dropLast().allSatisfy { $0.kind == DSData.kindRply && $0.type == [0, 0, 0, 0] && $0.payload.isEmpty }
                && all.dropLast().map(\.messageID) == Array(101...114), "every sync message answered once, in order, ids echoed")
        check(all.last == FileTransfer.acceptMessage(stream: 2, status: 0), "accept sent after the last chunk")
        let whole = chunks.flatMap { $0 }
        let digest = FileTransfer.hex(SHA256.hash(data: whole))
        let r = h.responder(2)
        r?.flush()
        check(r?.result?.file == "payload.bin" && r?.result?.size == whole.count && r?.result?.sha256 == digest, "result: payload.bin, size, SHA-256")
        let dir = base.appendingPathComponent(PhoneFileStore.directoryName(Date(timeIntervalSince1970: 0)), isDirectory: true)
        check((try? Data(contentsOf: dir.appendingPathComponent("payload.bin"))) == Data(whole), "payload.bin = chunks in index order")
        check((try? Data(contentsOf: dir.appendingPathComponent("signature.bin"))) == Data([0x30, 0x44])
                && FileManager.default.fileExists(atPath: dir.appendingPathComponent("certificate.pem").path), "certificate and signature stored")
        let ls = lines.withLock { $0 }
        check(ls.contains { $0.contains("chunk 1 id=102") && $0.contains("= sha256(data)") }, "checksum line")
        check(ls.contains { $0.contains("chunk 3 ") && $0.contains("→ duplicate") }, "duplicate logged")
        check(ls.contains { $0.contains("progress 10/12 chunks") }, "progress every 10 chunks")
        check(ls.contains { $0.contains("complete: 12 chunks, \(whole.count) B, sha256 \(digest) → payload.bin") }, "completion line")

        // A second transfer on the same stream that stops short.
        phone(headerMessage(session: "SESS2", chunkCount: 5))
        phone(chunkMessage(session: "SESS2", index: 0, data: [1]))
        phone(chunkMessage(session: "SESS2", index: 3, data: [1]))
        h.closed(stream: 2)
        check(lines.withLock { $0 }.contains { $0 == "file transfer: stream 2 closed: 17 replies, 1 transfers complete; session SESS2 incomplete 2/5, missing 3: 1,2,4" },
              "close line names the missing chunks")
        check(sent.withLock { $0.filter { $0.kind == DSData.kindAsyn }.count } == 1, "no accept for an incomplete transfer")
        check(h.responder(2) == nil, "responder dropped at close")

        // The captured header through the responder (no chunk follows): echo-keys reply.
        let sent2 = Mutex<[DSData]>([])
        let h2 = UnownedStreamHandler(base: base.appendingPathComponent("b"), now: { Date(timeIntervalSince1970: 0) }, clock: { 0 },
                                      send: { m in sent2.withLock { $0.append(contentsOf: m) } }, log: { _ in })
        h2.opened(stream: 2, clientType: FileTransfer.clientType, store: true, replyMode: .echoKeys)
        h2.data(DSData(stream: 2, kind: DSData.kindSync, type: DSData.typeComm, messageID: 648518853024772864, payload: raw))
        let rep = sent2.withLock { $0 }.first
        check(rep?.messageID == 648518853024772864 && (try? OPACK.decode(rep?.payload ?? []))?["sessionID"]?.stringValue == "6537794D-003E-4D31-B3A9-06ECCF3C8703",
              "captured header: echo-keys rply")
        h2.responder(2)?.flush()
        let dir2 = base.appendingPathComponent("b").appendingPathComponent(PhoneFileStore.directoryName(Date(timeIntervalSince1970: 0)), isDirectory: true)
        check((try? Data(contentsOf: dir2.appendingPathComponent("additions.bin")))?.count == 898, "captured header: additions stored")
    }
}
