// Phase 1 tests: box `sessionState` records (parsing, seam framing, the reset/replay state machine
// driven through SyntheticOCBMBox CH_METADATA), the replay command set, the Limited UI gate, phone
// requestUI classification text, statusBarEdge / physicalDimensions emitter helpers, the
// diagonal -> mm derivation and the profile round-trip of the new fields.
// Entry point: `runPhase1Tests()`, called from tests/main.swift.

import Foundation
import Synchronization

private func metaJSON(_ json: String) -> [UInt8] {
    MetaSeamDeframer.frame(marker: SessionStateRecord.metaJSONMarker, payload: Array(json.utf8))
}

private func sessionState(_ n: Int, _ event: String) -> [UInt8] {
    metaJSON(SessionStateRecord(session: n, rawEvent: event).jsonLine)
}

/// Host-side consumer of CH_METADATA as the app wires it: seam deframer -> sessionState parse ->
/// machine -> actions; a `.replay` action sends `SessionReplay.commands(for: replayState)`.
private final class SessionStateHarness: @unchecked Sendable {
    struct Log {
        var records: [SessionStateRecord] = []
        var actions: [SessionStateMachine.Action] = []
        var otherKinds: [String] = []
        var machine = SessionStateMachine()
        var seam = MetaSeamDeframer()
    }
    let log = Mutex<Log>(Log())
    let client: OCBMClient
    let replayState: SessionReplay.State

    init(box: SyntheticOCBMBox, replayState: SessionReplay.State) {
        self.replayState = replayState
        client = OCBMClient(transport: box)
        client.sessionConfig = Data("name: \"T\"\n".utf8)
        client.onMetadata = { [weak self] chunk in self?.ingest(chunk) }
        client.connect()
        check(waitUntil(3.0) { box.subscribeCount == 1 && self.client.pushedConfig != nil }, "synthetic box subscribed")
    }

    private func ingest(_ chunk: [UInt8]) {
        let replays = log.withLock { l -> Int in
            var n = 0
            for (marker, payload) in l.seam.push(chunk) where marker == SessionStateRecord.metaJSONMarker {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(payload)) as? [String: Any] else { continue }
                guard let r = SessionStateRecord.parse(object: obj) else {
                    l.otherKinds.append(obj["kind"] as? String ?? "?")
                    continue
                }
                l.records.append(r)
                let a = l.machine.apply(r)
                l.actions.append(contentsOf: a)
                n += a.filter { $0 == .replay }.count
            }
            return n
        }
        for _ in 0..<replays { SessionReplay.send(SessionReplay.commands(for: replayState), via: client) }
    }

    var actions: [SessionStateMachine.Action] { log.withLock { $0.actions } }
    var machine: SessionStateMachine { log.withLock { $0.machine } }
}

private func commandFrames(_ box: SyntheticOCBMBox) -> [[UInt8]] {
    box.snapshot.received.filter { $0.channel == OCBM.chInput && $0.payload.first == OCBM.inputCommand }
        .map { $0.payload }
}

func runPhase1Tests() {

    // ── sessionState parsing ───────────────────────────────────────────────────────────────────

    section("sessionState — record parsing")
    do {
        let observed = #"{"kind":"sessionState","session":1,"event":"eventChannelUp"}"#
        let r = SessionStateRecord.parse(json: Data(observed.utf8))
        check(r == SessionStateRecord(session: 1, rawEvent: "eventChannelUp"), "device-observed record parses")
        check(r?.event == .eventChannelUp, "event maps to the enum")
        check(r?.jsonLine == observed, "jsonLine reproduces the box's line")
        for e in SessionStateEvent.allCases {
            let p = SessionStateRecord.parse(json: Data(SessionStateRecord(session: 7, rawEvent: e.rawValue).jsonLine.utf8))
            check(p?.event == e && p?.session == 7, "event \(e.rawValue) parses")
        }
        check(Set(SessionStateEvent.allCases.map(\.rawValue)) == ["eventChannelUp", "eventChannelDown",
              "eventChannelMissing", "recordDone", "dataStreamUp", "dataStreamDown", "teardown"],
              "event vocabulary equals the box contract (7 events)")
        let unknown = SessionStateRecord.parse(json: Data(#"{"kind":"sessionState","session":2,"event":"futureEvent"}"#.utf8))
        check(unknown != nil && unknown?.event == nil && unknown?.rawEvent == "futureEvent", "unknown event keeps its raw string, enum nil")
        check(SessionStateRecord.parse(json: Data(#"{"kind":"nowPlaying","session":1,"event":"teardown"}"#.utf8)) == nil, "other kind is not a sessionState record")
        check(SessionStateRecord.parse(json: Data(#"{"kind":"sessionState","event":"teardown"}"#.utf8)) == nil, "missing session refused")
        check(SessionStateRecord.parse(json: Data(#"{"kind":"sessionState","session":"1","event":"teardown"}"#.utf8)) == nil, "string session refused")
        check(SessionStateRecord.parse(json: Data(#"{"kind":"sessionState","session":true,"event":"teardown"}"#.utf8)) == nil, "boolean session refused")
        check(SessionStateRecord.parse(json: Data(#"{"kind":"sessionState","session":1.5,"event":"teardown"}"#.utf8)) == nil, "fractional session refused")
        check(SessionStateRecord.parse(json: Data(#"{"kind":"sessionState","session":1}"#.utf8)) == nil, "missing event refused")
        check(SessionStateRecord.parse(json: Data("not json".utf8)) == nil, "non-JSON refused")
    }

    section("MetaSeamDeframer — framing, split chunks, resync")
    do {
        var d = MetaSeamDeframer()
        let a = sessionState(1, "eventChannelUp"), b = sessionState(1, "recordDone")
        let whole = d.push(a + b)
        check(whole.count == 2 && whole[0].marker == 0x02 && whole[1].marker == 0x02, "two frames in one chunk")
        check(String(decoding: whole[0].payload, as: UTF8.self) == #"{"kind":"sessionState","session":1,"event":"eventChannelUp"}"#, "payload intact")
        var out: [(marker: UInt8, payload: [UInt8])] = []
        for byte in a + b { out.append(contentsOf: d.push([byte])) }
        check(out.count == 2 && out[1].payload == whole[1].payload, "byte-at-a-time delivery yields the same frames")
        let garbage: [UInt8] = [0x00, 0x4D, 0x45, 0xFF]
        let zeroLen: [UInt8] = [0x4D, 0x45, 0x54, 0x41, 0, 0, 0, 0]   // magic with an invalid length
        let after = d.push(garbage + zeroLen + b)
        check(after.count == 1 && after[0].payload == whole[1].payload, "garbage + invalid-length header: resync to the next valid frame")
        check(d.buffered == 0, "nothing left buffered after a complete frame")
    }

    // ── state machine ──────────────────────────────────────────────────────────────────────────

    section("SessionStateMachine — device-observed sequence")
    do {
        var m = SessionStateMachine()
        check(m.apply(SessionStateRecord(session: 1, rawEvent: "eventChannelUp")) == [.replay], "first eventChannelUp: replay, no reset")
        check(m.sessionNumber == 1 && m.eventChannelUp == true, "session 1 adopted, event channel up")
        check(m.apply(SessionStateRecord(session: 1, rawEvent: "recordDone")) == [], "recordDone: no action")
        check(m.apply(SessionStateRecord(session: 1, rawEvent: "dataStreamUp")) == [], "dataStreamUp: no action")
        check(m.recordDone && m.dataStreamUp == true && m.notice == nil && m.lastEvent == "dataStreamUp", "state after the observed sequence")
        let snap = m.snapshot
        check(snap["sessionNumber"] as? Int == 1 && snap["lastSessionState"] as? String == "dataStreamUp", "snapshot carries sessionNumber + lastSessionState")
        check(JSONSerialization.isValidJSONObject(snap), "snapshot is JSON-serialisable")
        check(JSONSerialization.isValidJSONObject(SessionStateMachine().snapshot), "empty snapshot is JSON-serialisable (nulls)")
    }

    section("SessionStateMachine — channel loss is surfaced, teardown clears it")
    do {
        var m = SessionStateMachine()
        _ = m.apply(SessionStateRecord(session: 3, rawEvent: "eventChannelUp"))
        _ = m.apply(SessionStateRecord(session: 3, rawEvent: "dataStreamUp"))
        check(m.apply(SessionStateRecord(session: 3, rawEvent: "dataStreamDown")) == [.notice(SessionStateMachine.dataStreamDownText)], "dataStreamDown raises the notice")
        let both = SessionStateMachine.eventChannelDownText + " · " + SessionStateMachine.dataStreamDownText
        check(m.apply(SessionStateRecord(session: 3, rawEvent: "eventChannelDown")) == [.notice(both)], "eventChannelDown adds to the notice")
        check(m.apply(SessionStateRecord(session: 3, rawEvent: "dataStreamUp")) == [.notice(SessionStateMachine.eventChannelDownText)], "dataStreamUp removes its part")
        check(m.apply(SessionStateRecord(session: 3, rawEvent: "eventChannelUp")) == [.replay, .notice(nil)], "eventChannelUp again: replay + notice cleared")
        _ = m.apply(SessionStateRecord(session: 3, rawEvent: "eventChannelDown"))
        check(m.apply(SessionStateRecord(session: 3, rawEvent: "teardown")) == [.resetPerPhone(.teardown), .notice(nil)], "teardown: per-phone reset, notice cleared")
        check(m.apply(SessionStateRecord(session: 3, rawEvent: "dataStreamDown")) == [], "a down record after teardown raises nothing")
        check(m.apply(SessionStateRecord(session: 3, rawEvent: "teardown")) == [], "second teardown of the same session: no second reset")

        var miss = SessionStateMachine()
        check(miss.apply(SessionStateRecord(session: 1, rawEvent: "eventChannelMissing")) == [.notice(SessionStateMachine.eventChannelMissingText)], "eventChannelMissing raises its own text")
        check(miss.apply(SessionStateRecord(session: 1, rawEvent: "recordDone")) == [], "recordDone keeps the notice")
        check(miss.notice == SessionStateMachine.eventChannelMissingText, "notice persists")
    }

    section("SessionStateMachine — session number change and stale records")
    do {
        // Phone A torn down, phone B arrives: reset once (at teardown), replay for B.
        var m = SessionStateMachine()
        _ = m.apply(SessionStateRecord(session: 1, rawEvent: "eventChannelUp"))
        check(m.apply(SessionStateRecord(session: 1, rawEvent: "teardown")) == [.resetPerPhone(.teardown)], "teardown of session 1 resets")
        check(m.apply(SessionStateRecord(session: 2, rawEvent: "eventChannelUp")) == [.replay], "session 2 after a seen teardown: replay only (no second reset)")
        check(m.sessionNumber == 2 && !m.tornDown, "session 2 in use")
        // Late records of session 1 after session 2 is in use.
        check(m.apply(SessionStateRecord(session: 1, rawEvent: "eventChannelDown")) == [], "late eventChannelDown of session 1 ignored")
        check(m.apply(SessionStateRecord(session: 1, rawEvent: "dataStreamDown")) == [], "late dataStreamDown of session 1 ignored")
        check(m.apply(SessionStateRecord(session: 1, rawEvent: "teardown")) == [], "late teardown of session 1 ignored")
        check(m.eventChannelUp == true && m.notice == nil && m.staleRecords == 3 && m.lastEvent == "eventChannelUp", "session 2 state untouched; 3 stale records counted")

        // Teardown record lost (seam queue full): the number change itself resets.
        var lost = SessionStateMachine()
        _ = lost.apply(SessionStateRecord(session: 5, rawEvent: "eventChannelUp"))
        _ = lost.apply(SessionStateRecord(session: 5, rawEvent: "eventChannelDown"))
        check(lost.apply(SessionStateRecord(session: 6, rawEvent: "eventChannelUp")) == [.resetPerPhone(.sessionChanged), .replay, .notice(nil)], "number change without teardown: reset(sessionChanged) + replay, old notice cleared")
        // carplayd restart: the counter starts again at 1.
        check(lost.apply(SessionStateRecord(session: 1, rawEvent: "recordDone")) == [.resetPerPhone(.sessionChanged)], "lower number on an opening event = new session (carplayd restart)")
        check(lost.sessionNumber == 1, "restarted counter adopted")

        var unknown = SessionStateMachine()
        check(unknown.apply(SessionStateRecord(session: 9, rawEvent: "futureEvent")) == [] && unknown.sessionNumber == nil && unknown.unknownEvents == 1, "unknown event: no state change")

        var link = SessionStateMachine()
        _ = link.apply(SessionStateRecord(session: 4, rawEvent: "eventChannelDown"))
        link.linkReset()
        check(link.sessionNumber == nil && link.notice == nil && link.lastEvent == nil, "linkReset forgets everything")
        check(link.apply(SessionStateRecord(session: 4, rawEvent: "eventChannelUp")) == [.replay], "first record after linkReset: no reset")
    }

    section("SessionStateTracker — shared instance mirrors the machine")
    do {
        let t = SessionStateTracker()
        check(t.apply(SessionStateRecord(session: 2, rawEvent: "eventChannelUp")) == [.replay], "tracker applies")
        check(t.state.sessionNumber == 2, "tracker state readable")
        t.linkReset()
        check(t.state.sessionNumber == nil, "tracker linkReset")
    }

    // ── replay command set ─────────────────────────────────────────────────────────────────────

    section("SessionReplay — only values the user set / persisted")
    do {
        check(SessionReplay.commands(for: SessionReplay.State()) == [], "nothing set: nothing sent")
        var s = SessionReplay.State()
        s.appearanceTouched = true; s.mainUIDark = true; s.altMapDark = true; s.nightMode = true
        check(SessionReplay.commands(for: s) == [
            .appearance(stream: OCBM.appearanceStreamMain, dark: true, isMap: false),
            .appearance(stream: OCBM.appearanceStreamMain, dark: false, isMap: true),
            .appearance(stream: OCBM.appearanceStreamAlt, dark: false, isMap: false),
            .appearance(stream: OCBM.appearanceStreamAlt, dark: true, isMap: true),
            .nightMode(true)], "appearance touched: 4 appearance + night mode")
        var l = SessionReplay.State()
        l.limitedUIWanted = true
        check(SessionReplay.commands(for: l) == [], "limited UI wanted but no element declared: not sent")
        l.limitedUIDeclared = true
        check(SessionReplay.commands(for: l) == [.limitedUI(true)], "limited UI wanted + declared: sent")
        l.limitedUIWanted = false
        check(SessionReplay.commands(for: l) == [], "limited UI off: not sent (new session starts unrestricted)")
        var c = SessionReplay.State()
        c.clusterCommand = OCBM.cmdNavStart; c.navAppearanceFlags = 0x05
        check(SessionReplay.commands(for: c) == [.navAppearance(0x05), .cluster(OCBM.cmdNavStart)], "nav flags before the cluster surface request")
        var n = SessionReplay.State(); n.navAppearanceFlags = 0x07
        check(SessionReplay.commands(for: n) == [.navAppearance(0x07)], "persisted flags are sent even when equal to the default")
    }

    // ── end to end through the synthetic box ───────────────────────────────────────────────────

    section("sessionState via SyntheticOCBMBox CH_METADATA — replay at eventChannelUp, reset on session change")
    do {
        let box = SyntheticOCBMBox()
        var rs = SessionReplay.State()
        rs.appearanceTouched = true; rs.mainUIDark = true; rs.mainMapDark = true; rs.nightMode = true
        rs.limitedUIWanted = true; rs.limitedUIDeclared = true
        rs.clusterCommand = OCBM.cmdNavStart; rs.navAppearanceFlags = 0x03
        let h = SessionStateHarness(box: box, replayState: rs)
        check(commandFrames(box).isEmpty, "no command before any sessionState record")

        // A non-sessionState metadata record and the device-observed sequence, split across frames.
        box.playMetadata(metaJSON(#"{"kind":"nowPlaying","title":"x"}"#))
        let up = sessionState(1, "eventChannelUp")
        box.playMetadata(Array(up.prefix(10)))
        box.playMetadata(Array(up.dropFirst(10)) + sessionState(1, "recordDone"))
        box.playMetadata(sessionState(1, "dataStreamUp"))
        box.drain()
        let expected: [[UInt8]] = [
            [OCBM.inputCommand, OCBM.cmdUIAppearance, OCBM.appearanceStreamMain, OCBM.appearanceModeDark],
            [OCBM.inputCommand, OCBM.cmdMapAppearance, OCBM.appearanceStreamMain, OCBM.appearanceModeDark],
            [OCBM.inputCommand, OCBM.cmdUIAppearance, OCBM.appearanceStreamAlt, OCBM.appearanceModeLight],
            [OCBM.inputCommand, OCBM.cmdMapAppearance, OCBM.appearanceStreamAlt, OCBM.appearanceModeLight],
            [OCBM.inputCommand, OCBM.cmdNightMode, 1],
            [OCBM.inputCommand, OCBM.cmdLimitedUIOn],
            [OCBM.inputCommand, OCBM.cmdNavAppearance, 0x03],
            [OCBM.inputCommand, OCBM.cmdNavStart],
        ]
        check(waitUntil(3.0) { commandFrames(box).count >= expected.count }, "replay commands reached the box")
        check(commandFrames(box) == expected, "replay frames, in order, exactly once")
        check(h.actions == [.replay], "session 1: one replay, no reset")
        check(h.log.withLock { $0.otherKinds } == ["nowPlaying"], "non-sessionState JSON passes through unclassified")
        check(h.machine.sessionNumber == 1 && h.machine.lastEvent == "dataStreamUp", "machine at session 1 / dataStreamUp")

        // Channel loss mid-session.
        box.playMetadata(sessionState(1, "eventChannelDown"))
        box.drain()
        check(waitUntil(2.0) { h.machine.notice == SessionStateMachine.eventChannelDownText }, "eventChannelDown surfaced as the notice")
        check(commandFrames(box).count == expected.count, "no command sent on eventChannelDown")

        // Phone leaves, another arrives on the same OCBM link; late records of session 1 follow.
        box.playMetadata(sessionState(1, "teardown"))
        box.playMetadata(sessionState(2, "eventChannelUp") + sessionState(1, "dataStreamDown"))
        box.playMetadata(sessionState(2, "recordDone"))
        box.drain()
        check(waitUntil(3.0) { commandFrames(box).count >= expected.count * 2 }, "second replay reached the box")
        check(commandFrames(box) == expected + expected, "session 2: the same stored state replayed once more")
        check(h.actions == [.replay, .notice(SessionStateMachine.eventChannelDownText),
                            .resetPerPhone(.teardown), .notice(nil), .replay],
              "actions: replay, notice, reset at teardown, notice cleared, replay")
        check(h.machine.sessionNumber == 2 && h.machine.staleRecords == 1 && h.machine.notice == nil, "session 2 in use; the late session-1 record was ignored")
        h.client.disconnect()
    }

    section("sessionState via SyntheticOCBMBox — nothing stored ⇒ nothing sent")
    do {
        let box = SyntheticOCBMBox()
        let h = SessionStateHarness(box: box, replayState: SessionReplay.State())
        box.playMetadata(sessionState(1, "eventChannelUp") + sessionState(1, "recordDone"))
        box.drain()
        check(waitUntil(2.0) { h.actions == [.replay] }, "replay action raised")
        box.drain()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(commandFrames(box).isEmpty, "default state: no command frame on eventChannelUp")
        h.client.disconnect()
    }

    // ── F-18 / F-21 / status text ──────────────────────────────────────────────────────────────

    section("LimitedUIGate — element list declared in the pushed YAML")
    do {
        check(!LimitedUIGate.elementsDeclared(inYAML: "name: \"x\"\naccessoryConfig:\n  enablesHEVC: true\nwifi_ap: true\n"), "no limitedUIConfig block: not declared")
        check(!LimitedUIGate.elementsDeclared(inYAML: "limitedUIConfig:\n  softKeyboard: false\n  musicLists: false\nwifi_ap: true\n"), "block with all false: not declared")
        check(LimitedUIGate.elementsDeclared(inYAML: "accessoryConfig:\n  enablesHEVC: true\nlimitedUIConfig:\n  softKeyboard: false\n  longAlerts: true\nwifi_ap: true\n"), "one wire element true: declared")
        check(!LimitedUIGate.elementsDeclared(inYAML: "limitedUIConfig:\n  softKeyboard: false\n  pairedDevices: true\n  automakerSettings: true\nwifi_ap: true\n"), "only round-trip-only keys true: not declared")
        check(!LimitedUIGate.elementsDeclared(inYAML: "limitedUIConfig:\n  softKeyboard: false\nmetadata:\n  softKeyboard: true\n"), "a true under another top-level key does not count")
        check(LimitedUIGate.elementsDeclared(inConfigBytes: Array("limitedUIConfig:\n  japanMaps: true\nmic_host_eld: true\n".utf8)), "bytes form (SUBSCRIBE tail)")
        check(LimitedUIGate.wireKeys.count == 6, "six wire elements")
    }

    section("Phone requestUI — status text; status-line composition")
    do {
        check(PhoneRequestUI.statusText(forCommand: ["type": "requestUI"]) == "iPhone requested the car UI (requestUI)", "bare requestUI")
        check(PhoneRequestUI.statusText(forCommand: ["type": "requestUI", "params": ["url": "oem:"]]) == "iPhone requested the car UI (requestUI oem:)", "requestUI with params.url")
        check(PhoneRequestUI.statusText(forCommand: ["type": "modesChanged"]) == nil, "other command: nil")
        check(PhoneRequestUI.statusText(forCommand: [:]) == nil, "no type: nil")
        check(SessionStatusNotice.combined(notice: nil, requestUI: nil) == nil, "no notice, no requestUI: nil")
        check(SessionStatusNotice.combined(notice: "A", requestUI: "B") == "A · B", "both joined")
        check(SessionStatusNotice.detail(failureDetail: nil, notice: nil, requestUI: nil) == nil, "detail nil when nothing to show (unchanged status line)")
        check(SessionStatusNotice.detail(failureDetail: "Last: x", notice: nil, requestUI: nil) == "Last: x", "failure detail alone unchanged")
        check(SessionStatusNotice.detail(failureDetail: "Last: x", notice: "A", requestUI: nil) == "Last: x — A", "failure detail + notice")
        check(SessionStatusNotice.detail(failureDetail: nil, notice: nil, requestUI: "B") == "B", "requestUI alone")
    }

    // ── L16 / L17 emitter helpers ──────────────────────────────────────────────────────────────

    section("L16 statusBarEdge — emitted only when != auto")
    do {
        check(YamlEmit.statusBarEdgeLine("auto") == "", "auto emits nothing")
        check(YamlEmit.statusBarEdgeLine("") == "" && YamlEmit.statusBarEdgeLine("top") == "", "unknown value emits nothing")
        check(YamlEmit.statusBarEdgeLine("bottom") == "\n      statusBarEdge: bottom", "bottom line at the entry's 6-space level")
        check(YamlEmit.statusBarEdgeLine("driver") == "\n      statusBarEdge: driver", "driver line")
        check(YamlEmit.statusBarEdgeLine("Driver") == "\n      statusBarEdge: driver", "case-folded to the box's lowercase vocabulary")
        check(StatusBarEdge.allCases.map(\.rawValue) == ["auto", "bottom", "driver"], "enum vocabulary = box parser vocabulary")
        check(StatusBarEdge.allCases.map(\.wireOrdinal) == [0, 1, 2], "ordinals 0 / 1 / 2")
        check(MainDisplay().statusBarEdge == .auto, "profile default auto")
        for e in StatusBarEdge.allCases where e != .auto {
            check(YamlEmit.statusBarEdgeLine(e.rawValue).hasSuffix("statusBarEdge: \(e.rawValue)"), "\(e.rawValue) emits its own raw value")
        }
    }

    section("L17 physicalDimensions — emitted only when both sides are 1…2000")
    do {
        check(YamlEmit.physicalDimensions(widthMm: 0, heightMm: 0, indent: 4) == "", "unset emits nothing")
        check(YamlEmit.physicalDimensions(widthMm: 300, heightMm: 0, indent: 4) == "", "one-sided emits nothing")
        check(YamlEmit.physicalDimensions(widthMm: 0, heightMm: 120, indent: 4) == "", "one-sided (height only) emits nothing")
        check(YamlEmit.physicalDimensions(widthMm: 2001, heightMm: 100, indent: 4) == "", "above 2000 emits nothing")
        check(YamlEmit.physicalDimensions(widthMm: -5, heightMm: 100, indent: 4) == "", "negative emits nothing")
        check(YamlEmit.physicalDimensions(widthMm: 304, heightMm: 76, indent: 4)
              == "\n    physicalDimensions:\n      width: 304\n      height: 76", "block shape at indent 4")
        check(YamlEmit.physicalDimensions(widthMm: 1, heightMm: 2000, indent: 4) != "", "bounds 1 and 2000 inclusive")
        check(YamlEmit.physicalMmRange == PhysicalSize.mmRange, "emitter and profile share one range")
        check(PhysicalSize.emittable(widthMm: nil, heightMm: 100) == nil && PhysicalSize.emittable(widthMm: 100, heightMm: nil) == nil, "emittable: nil side refused")
        check(PhysicalSize.emittable(widthMm: 2000, heightMm: 1)! == (2000, 1), "emittable: bounds accepted")
        check(PhysicalSize.emittable(widthMm: 2001, heightMm: 1) == nil && PhysicalSize.emittable(widthMm: 0, heightMm: 1) == nil, "emittable: out of range refused")
    }

    section("L17 — mm derived from diagonal + pixel aspect")
    do {
        // 12.3" 1920x720 (8:3): diagonal 312.42 mm, pixel diagonal 2050.56 → 292.53 × 109.70 mm.
        let wide = PhysicalSize.derive(diagonalInches: 12.3, width: 1920, height: 720)
        check(wide != nil && wide! == (293, 110), "12.3\" 1920x720 → 293 × 110 mm (got \(String(describing: wide)))")
        // 10" 16:9: 254 mm diagonal → 221.38 × 124.53 mm.
        let hd = PhysicalSize.derive(diagonalInches: 10, width: 1920, height: 1080)
        check(hd != nil && hd! == (221, 125), "10\" 1920x1080 → 221 × 125 mm (got \(String(describing: hd)))")
        let portrait = PhysicalSize.derive(diagonalInches: 10, width: 1080, height: 1920)
        check(portrait != nil && portrait! == (125, 221), "portrait swaps the sides")
        let square = PhysicalSize.derive(diagonalInches: 10, width: 1000, height: 1000)
        check(square != nil && square! == (180, 180), "square panel: 254/√2 = 179.6 → 180")
        check(PhysicalSize.derive(diagonalInches: 0, width: 1920, height: 1080) == nil, "zero diagonal: nil")
        check(PhysicalSize.derive(diagonalInches: -3, width: 1920, height: 1080) == nil, "negative diagonal: nil")
        check(PhysicalSize.derive(diagonalInches: .infinity, width: 1920, height: 1080) == nil, "infinite diagonal: nil")
        check(PhysicalSize.derive(diagonalInches: .nan, width: 1920, height: 1080) == nil, "NaN diagonal: nil")
        check(PhysicalSize.derive(diagonalInches: 1e-300, width: 1920, height: 1080) == nil, "denormal-small diagonal: nil (side < 1 mm)")
        check(PhysicalSize.derive(diagonalInches: 1e300, width: 1920, height: 1080) == nil, "huge diagonal: nil (no Int trap)")
        check(PhysicalSize.derive(diagonalInches: 100, width: 1920, height: 1080) == nil, "100\" 16:9: width 2214 mm > 2000: nil")
        check(PhysicalSize.derive(diagonalInches: 10, width: 0, height: 1080) == nil, "zero pixel width: nil")
        check(PhysicalSize.derive(diagonalInches: 10, width: Int.max, height: Int.max) != nil, "Int.max grid does not trap")
    }

    // ── profile round-trip ─────────────────────────────────────────────────────────────────────

    section("Profile — statusBarEdge / physical mm round-trip and defaults")
    do {
        let def = VehicleProfile.default
        check(def.display.statusBarEdge == .auto, "default statusBarEdge auto")
        check(def.display.panel.physicalWidthMm == nil && def.display.panel.physicalHeightMm == nil, "default main physical size nil")
        check(def.altDisplay.panel.physicalWidthMm == nil && def.altDisplay.panel.physicalHeightMm == nil, "default alt physical size nil")
        if let data = try? VehicleProfileDocument.encode(VehicleProfileDocument()) {
            let text = String(decoding: data, as: UTF8.self)
            check(!text.contains("physicalWidthMm") && !text.contains("physicalHeightMm"), "default document carries no physical-size key (nil = absent)")
            check(text.contains("\"statusBarEdge\" : \"auto\""), "default document carries statusBarEdge auto")
        } else { check(false, "default document encodes") }

        var v = VehicleProfile.default
        v.display.statusBarEdge = .driver
        v.display.panel.physicalWidthMm = 293; v.display.panel.physicalHeightMm = 110
        v.altDisplay.enabled = true
        v.altDisplay.panel.physicalWidthMm = 304; v.altDisplay.panel.physicalHeightMm = 76
        let doc = VehicleProfileDocument(preset: nil, vehicle: v, adapter: .default)
        if let data = try? VehicleProfileDocument.encode(doc), let back = try? VehicleProfileDocument.decode(data) {
            check(back == doc, "document with the new fields round-trips equal")
            check(back.vehicle.display.statusBarEdge == .driver, "statusBarEdge driver survives")
            check(back.vehicle.display.panel.physicalWidthMm == 293 && back.vehicle.display.panel.physicalHeightMm == 110, "main physical mm survives")
            check(back.vehicle.altDisplay.panel.physicalWidthMm == 304 && back.vehicle.altDisplay.panel.physicalHeightMm == 76, "alt physical mm survives")
            if let again = try? VehicleProfileDocument.encode(back) { check(again == data, "re-encode is byte-identical") }
            else { check(false, "re-encode") }
        } else { check(false, "document with the new fields encodes + decodes") }

        // A document exported before these fields existed.
        let old = #"{"schemaVersion":1,"vehicle":{"display":{"panel":{"width":1280,"height":720,"maxFPS":60,"dpi":160},"insets":{"left":0,"top":0,"right":0,"bottom":0},"drawUIOutsideInsets":false}}}"#
        if let back = try? VehicleProfileDocument.decode(Data(old.utf8)) {
            check(back.vehicle.display.statusBarEdge == .auto, "pre-L16 document imports with statusBarEdge auto")
            check(back.vehicle.display.panel.physicalWidthMm == nil && back.vehicle.display.panel.width == 1280, "pre-L17 document imports with physical size nil")
        } else { check(false, "pre-L16/L17 document decodes") }
        let bad = #"{"schemaVersion":1,"vehicle":{"display":{"statusBarEdge":"top"}}}"#
        check((try? VehicleProfileDocument.decode(Data(bad.utf8))) == nil, "unknown statusBarEdge spelling is refused, not coerced")
        for p in VehicleProfilePreset.builtIn {
            check(p.document.vehicle.display.statusBarEdge == .auto && p.document.vehicle.display.panel.physicalWidthMm == nil,
                  "preset \(p.id): new fields at defaults")
        }
    }

    section("Feature matrix — L16 / L17 rows")
    do {
        check(FeatureMatrix.support(.statusBarEdge, on: .carPlay).level == .supported, "statusBarEdge: CarPlay supported")
        check(FeatureMatrix.support(.statusBarEdge, on: .androidAuto).level == .unsupported, "statusBarEdge: Android Auto unsupported")
        check(FeatureMatrix.support(.physicalSize, on: .carPlay).level == .supported, "physicalSize: CarPlay supported")
        check(FeatureMatrix.support(.physicalSize, on: .androidAuto).level == .unsupported, "physicalSize: Android Auto unsupported")
        check(Feature.statusBarEdge.section == .display && Feature.physicalSize.section == .display, "both in the Display section")
        check(Feature.statusBarEdge.title != Feature.statusBar.title, "edge row and hide-elements row carry different titles")
    }
}
