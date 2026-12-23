// Phase 0 host-integrity tests: SUBSCRIBE config tail and its CRC, held-back config handling,
// config size budget, the loopback line server, and the box-log session file flush.
// Entry point: `runPhase0Tests()`, called from tests/main.swift.

import Foundation
import Synchronization

private func tcpConnect(_ port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
    let rc = withUnsafePointer(to: &addr) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if rc != 0 { close(fd); return -1 }
    var tv = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    return fd
}

/// Send one line and read the one-line reply (nil on timeout/close).
private func tcpAsk(_ fd: Int32, _ line: String) -> String? {
    let out = Array((line + "\n").utf8)
    guard write(fd, out, out.count) == out.count else { return nil }
    var acc = [UInt8]()
    var buf = [UInt8](repeating: 0, count: 256)
    while !acc.contains(10) {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { return nil }
        acc.append(contentsOf: buf[0..<n])
    }
    return String(decoding: acc.prefix { $0 != 10 }, as: UTF8.self)
}

func runPhase0Tests() {
    let yamlA = Data("name: \"A\"\naccessoryConfig:\n  enablesHEVC: false".utf8)   // no trailing newline
    let yamlB = Data("name: \"B\"\naccessoryConfig:\n  enablesHEVC: true\n".utf8)
    let cfgA = VehicleConfig()
    var cfgB = VehicleConfig()
    cfgB.enablesHEVC = true

    section("SUBSCRIBE config tail — bytes and size budget")
    do {
        check(OCBM.subscribeConfig(yamlA, hostEld: false)
                == [UInt8](yamlA) + [10] + Array("mic_host_eld: false\n".utf8),
              "newline inserted before the appended line when the YAML lacks one")
        check(OCBM.subscribeConfig(yamlB, hostEld: true)
                == [UInt8](yamlB) + Array("mic_host_eld: true\n".utf8),
              "no second newline when the YAML ends in one")
        check(OCBM.subscribeConfig(Data(), hostEld: false) == Array("mic_host_eld: false\n".utf8),
              "empty YAML: the tail is the appended line alone")
        let biggest = Data(repeating: UInt8(ascii: "#"), count: OCBM.maxSubscribeYAML)
        check(1 + OCBM.subscribeConfig(biggest, hostEld: false).count == OCBM.maxPayload,
              "maxSubscribeYAML fills one frame exactly in the worst case")
        check(1 + OCBM.subscribeConfig(biggest, hostEld: true).count <= OCBM.maxPayload,
              "maxSubscribeYAML fits with host AAC-ELD on")
        check(OCBM.subscribeYAMLRefusal(size: OCBM.maxSubscribeYAML) == nil
                && OCBM.subscribeYAMLRefusal(size: 67017) == "config too large: 67017 > \(OCBM.maxSubscribeYAML)"
                && OCBM.maxSubscribeYAML == 65514, "save refusal text: at the limit none, above it the sizes")
        // The control-socket `save` (ControlServer.swift, not compiled here) must not reach the modal
        // alert: it calls the non-interactive save and answers `{"ok":false,"reason":…}`; the alert
        // in VehicleConfigModel.save is behind `interactive`.
        let server = (try? String(contentsOfFile: "carlink_macOS/App/ControlServer.swift", encoding: .utf8)) ?? ""
        let settings = (try? String(contentsOfFile: "carlink_macOS/App/SettingsWindow.swift", encoding: .utf8)) ?? ""
        let saveCase = server.components(separatedBy: "case \"save\":").dropFirst().first?.components(separatedBy: "case \"viewarea\":").first ?? ""
        check(saveCase.contains("m.save(interactive: false)") && !saveCase.contains("m.save()")
                && saveCase.contains("\"ok\": false, \"reason\": reason") && !server.contains("NSAlert"),
              "socket save: non-interactive, refusal returned as reason")
        let gate = settings.components(separatedBy: "OCBM.subscribeYAMLRefusal(size: candidateSize)").dropFirst().first ?? ""
        let beforeAlert = gate.components(separatedBy: "NSAlert()").first ?? ""
        check(beforeAlert.contains("lastSaveRefusal = refusal") && beforeAlert.contains("guard interactive else { return false }"),
              "Settings save: the alert is shown only when interactive")
    }

    section("ConfigIntegrity.crcVerdict")
    do {
        check(ConfigIntegrity.crcVerdict(boxCRC: 0x1234, pushedCRC: 0x1234) == .inSync, "equal → in sync")
        check(ConfigIntegrity.crcVerdict(boxCRC: 0, pushedCRC: 0x1234) == .boxOnDefaults, "0 → box on defaults")
        check(ConfigIntegrity.crcVerdict(boxCRC: 0, pushedCRC: nil) == .boxOnDefaults, "0, nothing pushed → defaults")
        check(ConfigIntegrity.crcVerdict(boxCRC: 0x712741B1, pushedCRC: 0x79418844)
                == .drift(box: 0x712741B1, pushed: 0x79418844), "different → drift")
        check(ConfigIntegrity.crcVerdict(boxCRC: 5, pushedCRC: nil) == .nothingPushed(box: 5),
              "nonzero with nothing pushed → nothingPushed")
        check(ConfigIntegrity.CRCVerdict.inSync.detail == "config in sync", "in-sync detail text")
    }

    section("F-01 — RS_OPEN cfg_crc equals the CRC of the SUBSCRIBE bytes (synthetic box)")
    do {
        let box = SyntheticOCBMBox()
        let c = OCBMClient(transport: box)
        c.sessionConfig = yamlA
        c.sessionConfigStructured = cfgA
        let relay = OCBMControlRelay(send: { _, _ in })
        let openCRCs = Mutex<[UInt32]>([])
        relay.onOpen = { _, _, crc, _ in openCRCs.withLock { $0.append(crc) } }
        c.onControlRelay = { relay.feed($0) }
        check(c.pushedConfig == nil, "no pushed snapshot before connect")
        c.connect()
        check(waitUntil(3.0) { box.subscribeCount == 1 }, "synthetic box answered HELLO and took the SUBSCRIBE")
        check(waitUntil(1.0) { c.pushedConfig != nil }, "pushed snapshot recorded")
        let file = box.configFile ?? []
        check(file == OCBM.subscribeConfig(yamlA, hostEld: false), "box config file = YAML + mic_host_eld line")
        check(c.pushedConfig?.bytes == file, "pushed snapshot bytes = the box's config file")
        check(c.pushedConfig?.crc == box.cfgCRC, "pushed CRC = the CRC the box computes")
        check(CRC32.compute(yamlA) != box.cfgCRC, "CRC of the YAML alone differs from the box's")
        box.playRelayOpen(conn: 1)
        check(waitUntil(2.0) { openCRCs.withLock { $0.count } == 1 }, "RS_OPEN reached the relay")
        let boxCRC = openCRCs.withLock { $0.first ?? 0 }
        check(ConfigIntegrity.crcVerdict(boxCRC: boxCRC, pushedCRC: c.pushedConfig?.crc) == .inSync,
              "RS_OPEN verdict: config in sync")
        check(ConfigIntegrity.crcVerdict(boxCRC: boxCRC, pushedCRC: CRC32.compute(yamlA)) != .inSync,
              "hashing the YAML alone would report drift")
        c.disconnect()
        check(c.pushedConfig == nil, "disconnect clears the pushed snapshot")
    }

    section("F-36 — Save held back during CarPlay; SETUP authors from the pushed snapshot; sent when CarPlay ends")
    do {
        let box = SyntheticOCBMBox()
        let c = OCBMClient(transport: box)
        c.sessionConfig = yamlA
        c.sessionConfigStructured = cfgA
        let modes = Mutex<[UInt8]>([])
        c.onProjectionMode = { m, _ in modes.withLock { $0.append(m) } }
        // Same provider shape the app wires: pushed snapshot first, saved config as the fallback.
        let saved = Mutex<VehicleConfig>(cfgA)
        let session = AirPlaySetupSession(
            configProvider: { [weak c] in c?.pushedConfig?.structured ?? saved.withLock { $0 } }, mode: .author)
        func authoredFeatures() -> Bool {
            // True when the authored phase-1 response matches the box local that advertises hevc.
            let local = bp(fxP1Hevc)
            session.reset()
            return AirPlaySetupSession.oracleDiff(authored: session.onSetup(local: local, req: []), local: local).isEmpty
        }
        c.connect()
        check(waitUntil(3.0) { box.subscribeCount == 1 }, "initial SUBSCRIBE (config A)")

        box.setProjMode(OCBM.pmWiredCp)
        check(waitUntil(2.0) { modes.withLock { $0.last } == OCBM.pmWiredCp }, "client saw wired CarPlay mode")

        saved.withLock { $0 = cfgB }
        c.repushConfig(yamlB, structured: cfgB)
        pump(0.4)
        check(box.subscribeCount == 1, "no SUBSCRIBE while CarPlay owns the box")
        check(box.configFile == OCBM.subscribeConfig(yamlA, hostEld: false), "box still holds config A")
        check(c.pushedConfig?.structured == cfgA, "pushed snapshot is still A after the Save")
        check(c.pushedConfig?.crc == box.cfgCRC, "CRC still matches the box during the hold")
        check(!authoredFeatures(), "SETUP authored from A (hevc off) while B is only saved")

        box.setProjMode(OCBM.pmWirelessCp)
        pump(0.4)
        check(box.subscribeCount == 1, "CarPlay → CarPlay mode change does not flush the held config")

        box.setProjMode(OCBM.pmNone)
        check(waitUntil(3.0) { box.subscribeCount == 2 }, "held-back config sent when CarPlay mode ends")
        check(box.configFile == OCBM.subscribeConfig(yamlB, hostEld: false), "box now holds config B")
        check(waitUntil(1.0) { c.pushedConfig?.structured == cfgB }, "pushed snapshot is B after the flush")
        check(c.pushedConfig?.crc == box.cfgCRC, "CRC matches the box after the flush")
        check(authoredFeatures(), "SETUP authored from B (hevc on) once B is pushed")

        // The box re-announces its mode after each SUBSCRIBE; that must not trigger another one.
        box.setProjMode(OCBM.pmNone)
        pump(0.5)
        check(box.subscribeCount == 2, "no further SUBSCRIBE once nothing is held back")

        // Not in a CarPlay mode: a Save is applied at once.
        c.repushConfig(yamlA, structured: cfgA)
        check(waitUntil(3.0) { box.subscribeCount == 3 }, "Save outside CarPlay re-SUBSCRIBEs immediately")
        c.disconnect()
    }

    section("F-37 — config size budget matches the single-frame SUBSCRIBE")
    do {
        let box = SyntheticOCBMBox()
        let c = OCBMClient(transport: box)
        c.sessionConfig = Data(repeating: UInt8(ascii: "#"), count: OCBM.maxSubscribeYAML)
        c.connect()
        check(waitUntil(3.0) { box.subscribeCount == 1 }, "a YAML of maxSubscribeYAML bytes is sent")
        check(box.snapshot.received.allSatisfy { $0.payload.count <= OCBM.maxPayload }, "no frame exceeds maxPayload")
        c.disconnect()

        let box2 = SyntheticOCBMBox()
        let c2 = OCBMClient(transport: box2)
        // The previous Save limit (maxPayload - 1) overflows once the mic_host_eld line is appended.
        c2.sessionConfig = Data(repeating: UInt8(ascii: "#"), count: OCBM.maxPayload - 1)
        c2.connect()
        check(waitUntil(3.0) { box2.snapshot.helloCount >= 1 }, "HELLO exchanged (oversize case)")
        pump(1.5)
        check(box2.subscribeCount == 0 && c2.pushedConfig == nil,
              "a YAML over maxSubscribeYAML never reaches the box")
        c2.disconnect()
    }

    section("G7 — synthetic box plays scripted CH_CTRL / CH_METADATA frames")
    do {
        let box = SyntheticOCBMBox()
        let c = OCBMClient(transport: box)
        let meta = Mutex<[[UInt8]]>([])
        let health = Mutex<[UInt8]>([])
        c.onMetadata = { p in meta.withLock { $0.append(p) } }
        c.onBoxHealth = { b in health.withLock { $0.append(b) } }
        box.answersHello = false
        c.connect()
        check(waitUntil(3.0) { box.snapshot.helloCount >= 2 }, "silent box: HELLO retransmitted")
        check(box.subscribeCount == 0, "silent box: no SUBSCRIBE without HELLO_ACK")
        box.answersHello = true
        check(waitUntil(3.0) { box.subscribeCount == 1 }, "SUBSCRIBE after the box starts answering")
        box.playMetadata([1, 2, 3])
        box.playMetadata([4])
        box.playCtrl([OCBM.ctBoxHealth, 0x05])
        box.drain()
        check(meta.withLock { $0 } == [[1, 2, 3], [4]], "CH_METADATA frames delivered in order")
        check(health.withLock { $0 } == [0x05], "CH_CTRL CT_BOX_HEALTH delivered")
        c.disconnect()
        check(waitUntil(2.0) { box.snapshot.stopFrames == 1 }, "CT_STOP reached the box")
        check(box.configFile == nil, "CT_STOP clears the box's config file")
    }

    section("F-38 — LineSocketServer: accept-failure policy; an idle client does not block others")
    do {
        typealias S = LineSocketServer
        check(S.classifyAcceptFailure(EBADF) == .stop, "EBADF (listener closed) ends the loop")
        check(S.classifyAcceptFailure(ECONNABORTED) == .retry, "ECONNABORTED retries")
        check(S.classifyAcceptFailure(EINTR) == .retry, "EINTR retries")
        check(S.classifyAcceptFailure(EMFILE) == .retryAfterPause, "EMFILE retries after a pause")

        let server = LineSocketServer(port: 0) { "echo " + $0 }
        let port = server.start() ?? 0
        check(port != 0, "server bound an ephemeral loopback port")
        let idle = tcpConnect(port)        // connects and never sends
        check(idle >= 0, "idle client connected")
        let partial = tcpConnect(port)     // sends an unterminated line and stalls
        _ = write(partial, "half", 4)
        let active = tcpConnect(port)
        check(active >= 0 && tcpAsk(active, "one") == "echo one", "second client served while others idle")
        check(tcpAsk(active, "  two  ") == "echo two", "same client: next line served, trimmed")
        // An aborted connection must not end the accept loop.
        let dropped = tcpConnect(port)
        var lg = linger(l_onoff: 1, l_linger: 0)
        setsockopt(dropped, SOL_SOCKET, SO_LINGER, &lg, socklen_t(MemoryLayout<linger>.size))
        close(dropped)
        let later = tcpConnect(port)
        check(later >= 0 && tcpAsk(later, "three") == "echo three", "client after a reset connection is served")
        check(tcpAsk(partial, "") == "echo half", "stalled client completes its line later")
        check(tcpAsk(idle, "four") == "echo four", "idle client is still served when it speaks")
        for fd in [idle, partial, active, later] { close(fd) }
        server.stop()
    }

    section("F-39 — BoxLogStore.endSession writes every queued line before closing")
    do {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ocbm-boxlog-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BoxLogStore(directory: dir)
        store.startSession()
        check(waitUntil(3.0) { store.currentSessionURL != nil }, "session file opened")
        let batches = 400
        for i in 0..<batches {
            store.ingest([LogEntry(source: 0, flags: 0, seq: UInt16(i), unixMs: 1_700_000_000_000 + UInt64(i),
                                   text: "line \(i)", droppedCount: nil, rawLen: 0)])
        }
        store.endSession()
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        check(files.count == 1, "one session file created")
        let text = files.first.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let lines = text.split(separator: "\n")
        check(lines.count == batches, "all \(batches) lines on disk at endSession return, got \(lines.count)")
        check(lines.last?.hasSuffix("line \(batches - 1)") == true, "last ingested line is the last line on disk")
        check(store.currentSessionURL == nil, "session URL cleared")
        store.ingest([LogEntry(source: 0, flags: 0, seq: 0, unixMs: 0, text: "late", droppedCount: nil, rawLen: 0)])
        store.endSession()
        let after = files.first.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        check(after == text, "ingest after endSession does not touch the closed file")
    }
}
