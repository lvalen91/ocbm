// SessionState.swift — box -> host `sessionState` records and the host reactions derived from them.
//
// Foundation-only (compiled by tests/run_tests.sh). Contract: docs/carplay/05_METADATA_AND_CONTROLS.md
// §4.2. carplayd emits one JSON record per transition on CH_METADATA (marker META_JSON 0x02):
//   {"kind":"sessionState","session":n,"event":"<event>"}
// `n` is a per-carplayd-process phone-session counter. Records of a previous session can arrive
// after the next session's number is in use; delivery is best-effort.
//
// Contents:
//   MetaSeamDeframer     CH_METADATA seam framing ([u32 BE "META"][u32 BE len][marker][payload])
//   SessionStateRecord   one parsed record
//   SessionStateMachine  record -> actions (per-phone reset, state replay, status notice)
//   SessionStateTracker  lock-guarded shared instance (ControlServer `get session` reads it)
//   SessionReplay        the commands a replay sends, from the user's stored choices
//   LimitedUIGate        whether a pushed config declares any limitedUI element

import Foundation

// MARK: - CH_METADATA seam framing

/// Reassembles CH_METADATA seam frames from arbitrary chunks. Resynchronises on the magic after a
/// truncated frame. Not thread-safe: the owner serialises `push`.
struct MetaSeamDeframer {
    static let maxFrame = 16 << 20
    private var seam: [UInt8] = []

    /// Bytes buffered and not yet returned as a message.
    var buffered: Int { seam.count }

    mutating func removeAll() { seam.removeAll() }

    /// Append `chunk`; return every complete `(marker, payload)` now available, in order.
    mutating func push(_ chunk: [UInt8]) -> [(marker: UInt8, payload: [UInt8])] {
        var msgs: [(marker: UInt8, payload: [UInt8])] = []
        seam.append(contentsOf: chunk)
        while seam.count >= 8 {
            if seam[0] != 0x4D || seam[1] != 0x45 || seam[2] != 0x54 || seam[3] != 0x41 {
                seam.removeFirst(1); continue   // not at a frame boundary: scan forward for the magic
            }
            let mlen = (Int(seam[4]) << 24) | (Int(seam[5]) << 16) | (Int(seam[6]) << 8) | Int(seam[7])
            if mlen == 0 || mlen > Self.maxFrame { seam.removeFirst(1); continue }   // coincidental magic
            if seam.count < 8 + mlen { break }   // full frame not here yet
            let msg = Array(seam[8..<8 + mlen])
            seam.removeFirst(8 + mlen)
            if let m = msg.first, msg.count > 1 { msgs.append((m, Array(msg[1...]))) }
        }
        return msgs
    }

    /// One seam frame carrying `payload` under `marker` (the box's encoding; used by tests).
    static func frame(marker: UInt8, payload: [UInt8]) -> [UInt8] {
        let len = payload.count + 1
        return [0x4D, 0x45, 0x54, 0x41,
                UInt8((len >> 24) & 0xFF), UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF),
                marker] + payload
    }
}

// MARK: - Record

enum SessionStateEvent: String, Sendable, CaseIterable {
    case eventChannelUp, eventChannelDown, eventChannelMissing
    case recordDone
    case dataStreamUp, dataStreamDown
    case teardown

    /// Events that only a session in progress emits. A record of this class carrying a session
    /// number other than the current one starts a new phone session; the closing events
    /// (`eventChannelDown`, `dataStreamDown`, `teardown`) with another number are late records of an
    /// earlier session.
    var opensSession: Bool {
        switch self {
        case .eventChannelUp, .eventChannelMissing, .recordDone, .dataStreamUp: return true
        case .eventChannelDown, .dataStreamDown, .teardown: return false
        }
    }
}

struct SessionStateRecord: Equatable, Sendable {
    static let kind = "sessionState"
    static let metaJSONMarker: UInt8 = 0x02

    let session: Int
    /// The `event` string as received.
    let rawEvent: String
    /// nil when `rawEvent` is not one this build knows.
    var event: SessionStateEvent? { SessionStateEvent(rawValue: rawEvent) }

    /// Parse a decoded JSON object. nil unless `kind` is `sessionState` with an integer `session`
    /// and a string `event`.
    static func parse(object: [String: Any]) -> SessionStateRecord? {
        guard object["kind"] as? String == kind,
              let n = object["session"] as? NSNumber,
              // JSON `true`/`false` bridge to NSNumber; a session number is never a Bool.
              CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue == Double(n.intValue), n.intValue >= 0,
              let ev = object["event"] as? String, !ev.isEmpty
        else { return nil }
        return SessionStateRecord(session: n.intValue, rawEvent: ev)
    }

    static func parse(json: Data) -> SessionStateRecord? {
        guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
        return parse(object: obj)
    }

    /// The record's JSON line as carplayd writes it (used by tests).
    var jsonLine: String { "{\"kind\":\"sessionState\",\"session\":\(session),\"event\":\"\(rawEvent)\"}" }
}

// MARK: - State machine

struct SessionStateMachine: Sendable {
    enum ResetCause: String, Equatable, Sendable {
        /// `teardown` of the current session.
        case teardown
        /// A record of a new session arrived and no `teardown` of the previous one had been seen.
        case sessionChanged
    }

    enum Action: Equatable, Sendable {
        /// Clear per-phone state (metadata panes except call history, controls flags, touch flags).
        case resetPerPhone(ResetCause)
        /// The event channel of the current session is up: re-send the user's stored choices.
        case replay
        /// Status-line notice changed (nil = no fault to show).
        case notice(String?)
    }

    static let eventChannelDownText =
        "CarPlay event channel down — touch, keyframe requests and commands cannot reach the iPhone"
    static let eventChannelMissingText =
        "CarPlay event channel not established — touch, keyframe requests and commands cannot reach the iPhone"
    static let dataStreamDownText = "iAP2 DataStream down — metadata from the iPhone has stopped"

    /// Session number in use; nil before the first record and after `linkReset`.
    private(set) var sessionNumber: Int?
    /// Last record accepted for the current session (late records of earlier sessions excluded).
    private(set) var lastEvent: String?
    /// nil = no record about it in the current session.
    private(set) var eventChannelUp: Bool?
    private(set) var eventChannelMissing = false
    private(set) var dataStreamUp: Bool?
    private(set) var recordDone = false
    /// `teardown` of the current session was seen.
    private(set) var tornDown = false
    /// Records ignored because they belonged to an earlier session.
    private(set) var staleRecords = 0
    /// Records whose `event` this build does not know.
    private(set) var unknownEvents = 0
    private(set) var notice: String?

    /// The OCBM link ended (USB loss / app-side session end): forget everything.
    mutating func linkReset() { self = SessionStateMachine() }

    mutating func apply(_ r: SessionStateRecord) -> [Action] {
        guard let event = r.event else {
            unknownEvents += 1
            return []
        }
        var actions: [Action] = []
        let before = notice

        if let current = sessionNumber, r.session != current {
            guard event.opensSession else {
                staleRecords += 1
                return []
            }
            // New phone session. Reset here only when the previous session's teardown was not seen
            // (it already reset, and metadata of the new phone may have arrived since).
            if !tornDown { actions.append(.resetPerPhone(.sessionChanged)) }
            beginSession(r.session)
        } else if sessionNumber == nil {
            beginSession(r.session)
        }

        lastEvent = r.rawEvent
        switch event {
        case .eventChannelUp:
            eventChannelUp = true
            eventChannelMissing = false
            if !tornDown { actions.append(.replay) }
        case .eventChannelDown:
            eventChannelUp = false
        case .eventChannelMissing:
            eventChannelUp = false
            eventChannelMissing = true
        case .recordDone:
            recordDone = true
        case .dataStreamUp:
            dataStreamUp = true
        case .dataStreamDown:
            dataStreamUp = false
        case .teardown:
            if !tornDown {
                tornDown = true
                actions.append(.resetPerPhone(.teardown))
            }
        }

        notice = composeNotice()
        if notice != before { actions.append(.notice(notice)) }
        return actions
    }

    private mutating func beginSession(_ n: Int) {
        sessionNumber = n
        eventChannelUp = nil
        eventChannelMissing = false
        dataStreamUp = nil
        recordDone = false
        tornDown = false
    }

    /// A channel that is down while its session is still up. After `teardown` the channels being
    /// down is the normal end of the session, not a fault.
    private func composeNotice() -> String? {
        guard !tornDown else { return nil }
        var parts: [String] = []
        if eventChannelUp == false {
            parts.append(eventChannelMissing ? Self.eventChannelMissingText : Self.eventChannelDownText)
        }
        if dataStreamUp == false { parts.append(Self.dataStreamDownText) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// `get session` fields.
    var snapshot: [String: Any] {
        [
            "sessionNumber": sessionNumber.map { $0 as Any } ?? NSNull(),
            "lastSessionState": lastEvent.map { $0 as Any } ?? NSNull(),
            "eventChannelUp": eventChannelUp.map { $0 as Any } ?? NSNull(),
            "dataStreamUp": dataStreamUp.map { $0 as Any } ?? NSNull(),
            "recordDone": recordDone,
            "sessionTornDown": tornDown,
            "sessionNotice": notice.map { $0 as Any } ?? NSNull(),
            "staleSessionRecords": staleRecords,
        ]
    }
}

/// Shared, lock-guarded machine. Fed on the main actor by MetadataStore; read from any thread.
final class SessionStateTracker: @unchecked Sendable {
    static let shared = SessionStateTracker()

    private let lock = NSLock()
    private var machine = SessionStateMachine()

    func apply(_ r: SessionStateRecord) -> [SessionStateMachine.Action] {
        lock.lock(); defer { lock.unlock() }
        return machine.apply(r)
    }

    func linkReset() {
        lock.lock(); defer { lock.unlock() }
        machine.linkReset()
    }

    var state: SessionStateMachine {
        lock.lock(); defer { lock.unlock() }
        return machine
    }
}

// MARK: - Replay

/// What a replay sends when the event channel comes up: only values the user set or that are
/// persisted. Pure; `ControlsBridge` supplies the state and executes the commands.
enum SessionReplay {
    struct State: Equatable, Sendable {
        /// The user changed any appearance control at some point (persisted flag).
        var appearanceTouched = false
        var mainUIDark = false, mainMapDark = false, altUIDark = false, altMapDark = false
        var nightMode = false
        /// The user's Limited UI choice in this app run; nil = never set.
        var limitedUIWanted: Bool?
        /// The pushed config declares at least one limitedUI element (`LimitedUIGate`).
        var limitedUIDeclared = false
        /// OCBM `cmdNav*` of the user's cluster content choice in this app run; nil = never chosen
        /// or None.
        var clusterCommand: UInt8?
        /// Persisted nav-appearance flags; nil = never stored (box default in force).
        var navAppearanceFlags: UInt8?
    }

    enum Command: Equatable, Sendable {
        case appearance(stream: UInt8, dark: Bool, isMap: Bool)
        case nightMode(Bool)
        case limitedUI(Bool)
        case navAppearance(UInt8)
        case cluster(UInt8)
    }

    static func commands(for s: State) -> [Command] {
        var out: [Command] = []
        if s.appearanceTouched {
            out.append(.appearance(stream: OCBM.appearanceStreamMain, dark: s.mainUIDark, isMap: false))
            out.append(.appearance(stream: OCBM.appearanceStreamMain, dark: s.mainMapDark, isMap: true))
            out.append(.appearance(stream: OCBM.appearanceStreamAlt, dark: s.altUIDark, isMap: false))
            out.append(.appearance(stream: OCBM.appearanceStreamAlt, dark: s.altMapDark, isMap: true))
            out.append(.nightMode(s.nightMode))
        }
        // A new phone session starts unrestricted; only an active restriction needs re-sending.
        if s.limitedUIWanted == true, s.limitedUIDeclared { out.append(.limitedUI(true)) }
        // Flags before the surface request: the box stores them for the next cluster surface.
        if let f = s.navAppearanceFlags { out.append(.navAppearance(f)) }
        if let c = s.clusterCommand { out.append(.cluster(c)) }
        return out
    }

    /// Send `commands` through `client`, in order. Completions are not observed here.
    static func send(_ commands: [Command], via client: OCBMClient) {
        for c in commands {
            switch c {
            case let .appearance(stream, dark, isMap): client.sendAppearance(stream: stream, dark: dark, isMap: isMap)
            case let .nightMode(on): client.sendNightMode(on)
            case let .limitedUI(on): client.sendCommand(on ? OCBM.cmdLimitedUIOn : OCBM.cmdLimitedUIOff)
            case let .navAppearance(flags): client.sendNavAppearance(flags)
            case let .cluster(cmd): client.sendCommand(cmd)
            }
        }
    }
}

// MARK: - Status-line composition

enum SessionStatusNotice {
    /// The session notice (channel loss) and the last phone `requestUI`, joined; nil when neither.
    static func combined(notice: String?, requestUI: String?) -> String? {
        let parts = [notice, requestUI].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Second status line: the failure detail (if any) followed by the combined notice.
    static func detail(failureDetail: String?, notice: String?, requestUI: String?) -> String? {
        let parts = [failureDetail, combined(notice: notice, requestUI: requestUI)]
            .compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " — ")
    }
}

// MARK: - Limited UI gate

/// Whether a pushed VehicleConfig YAML declares any `limitedUIConfig` element that reaches `/info`
/// `limitedUIElements`. With none declared the box emits no element list and `setLimitedUI`
/// restricts nothing.
enum LimitedUIGate {
    /// The six `limitedUIConfig` keys the box maps into `/info` (vehicle_config.rs
    /// `LimitedUiConfig::elements`); the other four are round-trip only.
    static let wireKeys: Set<String> = ["softKeyboard", "softPhoneKeypad", "musicLists", "nonMusicLists",
                                        "japanMaps", "longAlerts"]

    static let unavailableHelp =
        "Limited UI unavailable — the pushed configuration declares no restricted elements, so the "
        + "command would restrict nothing. Enable Settings ▸ Vehicle ▸ Driving restrictions ▸ "
        + "Declare restrictions, select at least one element, Save, and reconnect the phone."

    /// Scans the emitter's own shape: a top-level `limitedUIConfig:` line followed by 2-space
    /// `key: bool` lines, ended by the next top-level key.
    static func elementsDeclared(inYAML yaml: String) -> Bool {
        var inBlock = false
        for line in yaml.split(separator: "\n", omittingEmptySubsequences: false) {
            if !line.hasPrefix(" ") {
                inBlock = line.hasPrefix("limitedUIConfig:")
                continue
            }
            guard inBlock else { continue }
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if wireKeys.contains(key), value == "true" { return true }
        }
        return false
    }

    static func elementsDeclared(inConfigBytes bytes: [UInt8]) -> Bool {
        elementsDeclared(inYAML: String(decoding: bytes, as: UTF8.self))
    }
}

// MARK: - Phone requestUI

/// The phone's `requestUI` command (car-maker tile: return to the car's own UI), as forwarded by the
/// box on CH_METADATA marker 0x01.
enum PhoneRequestUI {
    static let commandType = "requestUI"

    /// Status text for a forwarded command plist; nil when it is not a `requestUI`.
    static func statusText(forCommand dict: [String: Any]) -> String? {
        guard dict["type"] as? String == commandType else { return nil }
        let url = ((dict["params"] as? [String: Any])?["url"] as? String) ?? (dict["url"] as? String)
        if let url, !url.isEmpty { return "iPhone requested the car UI (requestUI \(url))" }
        return "iPhone requested the car UI (requestUI)"
    }
}

// MARK: - CarPlay Ultra probe (steps D1 + D2)

/// The phone's proposed SETUP `features` list and the line the app logs for it (the box logs the
/// list alone, `session::proposed_log_line`).
enum SetupProposal {
    static let vehicleStateProtocol = "vehicleStateProtocol"
    static let uiSync = "uiSync"
    static let videoPlayback = "videoPlayback"

    /// The request's `features` array as strings; nil when the request has no `features` array.
    static func features(inRequest request: [String: Any]) -> [String]? {
        guard let raw = request["features"] as? [Any] else { return nil }
        return raw.map { ($0 as? String) ?? "<non-string \($0)>" }
    }

    /// `SETUP proposed features: ["a", "b"] (vsp=yes|no uiSync=yes|no videoPlayback=yes|no)`.
    static func logLine(_ proposed: [String]?) -> String {
        func yn(_ token: String) -> String { (proposed ?? []).contains(token) ? "yes" : "no" }
        let list = "[" + (proposed ?? []).map { "\"\($0)\"" }.joined(separator: ", ") + "]"
        return "SETUP proposed features: \(list) (vsp=\(yn(vehicleStateProtocol)) uiSync=\(yn(uiSync)) "
            + "videoPlayback=\(yn(videoPlayback)))" + (proposed == nil ? " [request has no features array]" : "")
    }
}

/// One event on a relayed VDP DataStream, built by this app from the DataStream relay
/// (`DataStreamRelay`): `streamUp` / `streamDown` (DS_OPEN / DS_CLOSE) and `frame` (one message
/// from the phone, with the keys `VDPResponder.summaryKeys` read from it).
struct VDPProbeRecord: Equatable, Sendable {
    static let vdpClientType = "3E2F3C61-AAD0-42CB-A8AA-BF22186DA62E"
    static let vdpHighClientType = "FF4A6720-F2BE-4F56-A3E1-DB3B4E37D634"

    enum Event: String, Sendable { case streamUp, frame, streamDown }

    let rawEvent: String
    let clientType: String
    let bytes: Int
    let keys: [String]
    var event: Event? { Event(rawValue: rawEvent) }

    /// `vdp-high`, `vdp`, or the UUID as received for a client type this build does not know.
    var lane: String {
        switch clientType.uppercased() {
        case Self.vdpHighClientType: return "vdp-high"
        case Self.vdpClientType: return "vdp"
        default: return clientType
        }
    }

    /// The `command=<name>` entry of `keys`, if one was decoded.
    var command: String? {
        keys.first { $0.hasPrefix("command=") }.map { String($0.dropFirst("command=".count)) }
    }

    var logLine: String {
        "vdpProbe \(rawEvent) lane=\(lane) bytes=\(bytes) keys=\(keys)"
    }
}

/// What the probe has observed since the OCBM link came up. Pure value; `UltraProbeTracker` guards it.
struct UltraProbeState: Equatable, Sendable {
    /// The last phase-1 SETUP request's proposed list; nil = none relayed yet (box-driven SETUP
    /// relays nothing — read the box log line instead), or the request had no `features` array.
    private(set) var proposedFeatures: [String]?
    /// Phase-1 SETUP requests seen by the app-driven SETUP path.
    private(set) var setupRequests = 0
    private(set) var streamUps = 0
    private(set) var streamDowns = 0
    private(set) var frames = 0
    private(set) var frameBytes = 0
    /// Frame count per lane (`vdp-high` / `vdp`).
    private(set) var framesByLane: [String: Int] = [:]
    /// Frame count per decoded command name.
    private(set) var commands: [String: Int] = [:]
    private(set) var lastKeys: [String] = []
    private(set) var unknownEvents = 0

    mutating func noteProposed(_ features: [String]?) {
        setupRequests += 1
        proposedFeatures = features
    }

    mutating func apply(_ r: VDPProbeRecord) {
        switch r.event {
        case .streamUp: streamUps += 1
        case .streamDown: streamDowns += 1
        case .frame:
            frames += 1
            frameBytes += r.bytes
            framesByLane[r.lane, default: 0] += 1
            if let c = r.command { commands[c, default: 0] += 1 }
            lastKeys = r.keys
        case nil: unknownEvents += 1
        }
    }

    /// `get session` fields: `setupProposedFeatures` (null = not seen) and `vdpProbe`.
    var snapshot: [String: Any] {
        let p = proposedFeatures
        func has(_ t: String) -> Bool { (p ?? []).contains(t) }
        return [
            "setupProposedFeatures": p.map { $0 as Any } ?? NSNull(),
            "setupProposed": ["requests": setupRequests,
                              "vehicleStateProtocol": has(SetupProposal.vehicleStateProtocol),
                              "uiSync": has(SetupProposal.uiSync),
                              "videoPlayback": has(SetupProposal.videoPlayback)],
            "vdpProbe": ["streamUp": streamUps, "streamDown": streamDowns, "frames": frames,
                         "frameBytes": frameBytes, "framesByLane": framesByLane, "commands": commands,
                         "lastKeys": lastKeys, "unknownEvents": unknownEvents],
        ]
    }
}

/// Shared, lock-guarded probe state. Written from the OCBM read queue (SETUP relay, DataStream
/// relay); read from any thread (ControlServer `get session`).
final class UltraProbeTracker: @unchecked Sendable {
    static let shared = UltraProbeTracker()

    private let lock = NSLock()
    private var value = UltraProbeState()

    func noteProposed(_ features: [String]?) {
        lock.lock(); defer { lock.unlock() }
        value.noteProposed(features)
    }

    func apply(_ r: VDPProbeRecord) {
        lock.lock(); defer { lock.unlock() }
        value.apply(r)
    }

    /// The OCBM link ended: forget everything.
    func linkReset() {
        lock.lock(); defer { lock.unlock() }
        value = UltraProbeState()
    }

    var state: UltraProbeState {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
