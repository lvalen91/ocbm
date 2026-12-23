// UISync.swift — accessory end of the CarPlay `uiSync` (cluster control) DataStream.
//
// Foundation-only (compiled by tests/run_tests.sh).
//
// Sources:
// * Client type `07D9F906-8D64-4B54-A808-A20BCA2C51C2`: device capture (relayed DS_OPEN, stream 2;
//   iPhone syslog `CarPlay(DashBoard) Set up UISync session … on display: Cluster_Display`).
// * Phone message 1 (device capture, `asyn`/`comm`, 173 B): OPACK `{data: <bplist>, displayUUID:
//   "Cluster_Display"}`, bplist `{type: 0, id: <uuid string>, version: 4, ssn: 1, psn: 1, asn: 0}`.
// * [3P] LIVI (GPL-3.0+, native/crates/livi-cp/src/ui_sync.rs; behaviour and constants only, no
//   code taken): message types RESET 0 / RESET_COMPLETE 1 / COMMAND 2 / COMMAND_ACK 3, version 2,
//   header keys type/ssn/psn/asn/id/version/data/noAck, command types START_LAYOUT_TRANSITION 3,
//   REQUEST_LAYOUT 5, GIVE_FOCUS 7, REQUEST_FOCUS 8, PALETTE_CHANGE 0x10, ALLOW_LAYOUT_CHANGE 0x11,
//   APPEARANCE_PREFERENCE_CHANGE 0x13, focus token 4711, appearanceMode LIGHT 0 / DARK 1; the
//   exchange: phone RESET → accessory RESET {version, id}; phone RESET_COMPLETE → accessory
//   RESET_COMPLETE, ALLOW_LAYOUT_CHANGE, REQUEST_LAYOUT, GIVE_FOCUS; phone COMMAND → COMMAND_ACK
//   (unless noAck), REQUEST_FOCUS → GIVE_FOCUS; accessory messages `asyn`/`cmnd`, the phone's frame
//   keys other than `data` echoed.

import Foundation

enum UISync {
    static let clientType = "07D9F906-8D64-4B54-A808-A20BCA2C51C2"
    static let version: Int64 = 2
    static let focusToken: Int64 = 4711

    enum MessageType: Int64 {
        case reset = 0, resetComplete = 1, command = 2, commandAck = 3
        var name: String { ["RESET", "RESET_COMPLETE", "COMMAND", "COMMAND_ACK"][Int(rawValue)] }
    }

    enum Command: Int64 {
        case startLayoutTransition = 0x03, requestLayout = 0x05, giveFocus = 0x07, requestFocus = 0x08
        case paletteChange = 0x10, allowLayoutChange = 0x11, appearancePreferenceChange = 0x13
        var name: String {
            switch self {
            case .startLayoutTransition: return "START_LAYOUT_TRANSITION"
            case .requestLayout: return "REQUEST_LAYOUT"
            case .giveFocus: return "GIVE_FOCUS"
            case .requestFocus: return "REQUEST_FOCUS"
            case .paletteChange: return "PALETTE_CHANGE"
            case .allowLayoutChange: return "ALLOW_LAYOUT_CHANGE"
            case .appearancePreferenceChange: return "APPEARANCE_PREFERENCE_CHANGE"
            }
        }
    }

    /// Setting `ultraprobe.uisync.appearance`.
    static let appearances = ["auto", "light", "dark"]

    /// The layout asked for in REQUEST_LAYOUT.
    struct Layout: Equatable, Sendable {
        var id: String
        var palette: String
        /// zone id → component id (the theme's `DCA_Map` zones).
        var active: [Zone]
        struct Zone: Equatable, Sendable { var zone: String; var component: String }
    }

    /// A phone-side choice reported by a COMMAND.
    enum PhoneChoice: Equatable, Sendable {
        case layout(String)
        case palette(layout: String, palette: String)
        case appearance(String)
        var text: String {
            switch self {
            case .layout(let l): return "layout \(l)"
            case .palette(let l, let p): return "palette \(p) (layout \(l))"
            case .appearance(let a): return "appearance \(a)"
            }
        }
    }

    // MARK: bplist

    static func plist(_ bytes: [UInt8]) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: Data(bytes), options: [], format: nil)) as? [String: Any]
    }

    static func bplist(_ dict: [String: Any]) -> [UInt8] {
        (try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)).map(Array.init) ?? []
    }

    static func int(_ v: Any?) -> Int64? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.int64Value
    }

    static func bool(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    /// Plist value as text (keys sorted).
    static func text(_ v: Any?) -> String {
        switch v {
        case nil: return "-"
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            return n.stringValue
        case let s as String: return "\"\(s)\""
        case let d as Data:
            if let p = plist(Array(d)) { return text(p) }
            return "data[\(d.count)] " + d.prefix(32).map { String(format: "%02x", $0) }.joined()
        case let a as [Any]: return "[" + a.map { text($0) }.joined(separator: ", ") + "]"
        case let o as [String: Any]:
            return "{" + o.keys.sorted().map { "\($0): \(text(o[$0]))" }.joined(separator: ", ") + "}"
        default: return "\(v!)"
        }
    }

    // MARK: frame

    struct Frame {
        /// Frame keys other than `data` (`displayUUID`), as received.
        var panel: [OPACKPair]
        var header: [String: Any]
        /// The header's `data`, decoded (COMMAND).
        var command: [String: Any]?
        var type: MessageType? { int(header["type"]).flatMap(MessageType.init(rawValue:)) }
        var commandType: Command? { int(command?["type"]).flatMap(Command.init(rawValue:)) }
    }

    static func decode(_ payload: [UInt8]) -> Frame? {
        guard let v = try? OPACK.decode(payload), let pairs = v.dictValue,
              let data = v["data"]?.dataValue, let header = plist(data) else { return nil }
        let panel = pairs.filter { $0.key.stringValue != "data" }
        let command = (header["data"] as? Data).flatMap { plist(Array($0)) }
        return Frame(panel: panel, header: header, command: command)
    }

    static func encode(panel: [OPACKPair], header: [String: Any]) -> [UInt8] {
        OPACKValue.dict(panel + [OPACKPair(key: .string("data"), value: .data(bplist(header)))]).encoded()
    }

    /// Log text: decoded frame, then the payload hex.
    static func describe(_ payload: [UInt8]) -> String {
        let hex = payload.map { String(format: "%02x", $0) }.joined()
        guard let f = decode(payload) else { return "\(payload.count) B undecodable hex \(hex)" }
        let panel = f.panel.map { "\($0.key.stringValue ?? "?")=\($0.value.stringValue ?? $0.value.text)" }.joined(separator: " ")
        var h = f.header
        h["data"] = nil
        var s = "\(payload.count) B \(f.type?.name ?? "type \(text(f.header["type"]))") \(panel) header \(text(h))"
        if let c = f.command {
            s += " command \(f.commandType?.name ?? "type \(text(c["type"]))") \(text(c["data"]))"
        }
        return s + " hex \(hex)"
    }

    // MARK: commands

    static func giveFocus() -> [String: Any] {
        ["type": Command.giveFocus.rawValue, "data": ["tokenID": focusToken]]
    }

    static func allowLayoutChange() -> [String: Any] {
        ["type": Command.allowLayoutChange.rawValue, "data": ["allow": true]]
    }

    /// appearanceMode: LIGHT 0, DARK 1.
    static func requestLayout(_ l: Layout, dark: Bool) -> [String: Any] {
        var active: [String: Any] = [:]
        for z in l.active { active[z.zone] = z.component }
        return ["type": Command.requestLayout.rawValue,
                "data": ["layoutID": l.id, "paletteID": l.palette, "appearanceMode": Int64(dark ? 1 : 0),
                         "fadeInNewLayout": true, "fadeOutOldLayout": true, "activeComponents": active] as [String: Any]]
    }

    // MARK: theme

    /// The layout for `layout` (id or display name, case-insensitive; "" = the cluster display's
    /// first layout) and `palette` ("" or not offered by the layout = the layout's default) on the
    /// theme's cluster display (`clusterDisplayID`, else the display of kind cluster). Without a
    /// theme: `layout` as given, no active components; nil when `layout` is "".
    static func resolve(summary: ThemeSummary?, clusterDisplayID: String, layout: String, palette: String) -> Layout? {
        let display = summary?.displays.first { $0.id == clusterDisplayID } ?? summary?.cluster
        guard let display, !display.layouts.isEmpty else {
            return layout.isEmpty ? nil : Layout(id: layout, palette: palette.isEmpty ? "default" : palette, active: [])
        }
        let l = layout.isEmpty ? display.layouts.first
            : display.layouts.first { $0.id.lowercased() == layout.lowercased() || $0.name.lowercased() == layout.lowercased() }
        guard let l else { return nil }
        let p = (!palette.isEmpty && l.palettes.contains(palette)) ? palette : (l.palettes.first ?? "default")
        return Layout(id: l.id, palette: p, active: l.mapZones.map { Layout.Zone(zone: $0.id, component: $0.component) })
    }
}

/// The uiSync state machine of one stream (payloads in, payloads out). Not thread-safe.
final class UISyncSession {
    private(set) var session: Int64 = 0
    private(set) var nextTx: Int64 = 1
    private(set) var lastRx: Int64 = 0
    private(set) var ready = false
    private(set) var awaitingResetComplete = false
    private(set) var phoneVersion: Int64?
    private(set) var version: Int64 = UISync.version
    private var phoneID: Any?
    private var panel: [OPACKPair] = []
    var wanted: UISync.Layout?
    var dark = true
    private(set) var choices: [UISync.PhoneChoice] = []
    private(set) var lastPhoneChoice: UISync.PhoneChoice?

    func takeChoices() -> [UISync.PhoneChoice] { defer { choices = [] }; return choices }

    private func message(_ type: UISync.MessageType, command: [String: Any]? = nil, extra: [String: Any] = [:]) -> [UInt8] {
        var h: [String: Any] = ["type": type.rawValue, "ssn": session, "psn": nextTx, "asn": lastRx]
        for (k, v) in extra { h[k] = v }
        if let command { h["data"] = Data(UISync.bplist(command)) }
        nextTx += 1
        return UISync.encode(panel: panel, header: h)
    }

    private func withID(_ e: [String: Any]) -> [String: Any] {
        var e = e
        if let phoneID { e["id"] = phoneID }
        return e
    }

    /// REQUEST_LAYOUT for `layout` now (nothing before RESET_COMPLETE; it is sent then).
    func select(_ layout: UISync.Layout?) -> [[UInt8]] {
        if let layout { wanted = layout }
        guard ready, let w = wanted else { return [] }
        return [message(.command, command: UISync.requestLayout(w, dark: dark))]
    }

    func handle(_ payload: [UInt8]) -> [[UInt8]] {
        guard let f = UISync.decode(payload) else { return [] }
        panel = f.panel
        let h = f.header
        var out: [[UInt8]] = []
        let ssn = UISync.int(h["ssn"])
        switch f.type {
        case .reset:
            if awaitingResetComplete && nextTx == 2 { return [] }
            session = ssn ?? (session + 1)
            nextTx = 1
            lastRx = 0
            ready = false
            awaitingResetComplete = true
            phoneID = h["id"]
            phoneVersion = UISync.int(h["version"])
            out.append(message(.reset, extra: withID(["version": UISync.version])))
        case _ where ssn != session:
            return []
        case .resetComplete where awaitingResetComplete:
            awaitingResetComplete = false
            ready = true
            version = min(UISync.int(h["version"]) ?? 1, UISync.version)
            lastRx = UISync.int(h["psn"]) ?? 0
            let e: [String: Any] = ["version": version]
            out.append(message(.resetComplete, extra: version >= 2 ? withID(e) : e))
            out.append(message(.command, command: UISync.allowLayoutChange()))
            if let w = wanted { out.append(message(.command, command: UISync.requestLayout(w, dark: dark))) }
            out.append(message(.command, command: UISync.giveFocus()))
        case .command where ready:
            lastRx = UISync.int(h["psn"]) ?? lastRx
            let wantsFocus = follow(f)
            if UISync.bool(h["noAck"]) != true { out.append(message(.commandAck)) }
            if wantsFocus { out.append(message(.command, command: UISync.giveFocus())) }
        case .commandAck:
            lastRx = UISync.int(h["psn"]) ?? lastRx
        default:
            break
        }
        return out
    }

    private func follow(_ f: UISync.Frame) -> Bool {
        let d = f.command?["data"] as? [String: Any]
        func s(_ k: String) -> String? { d?[k] as? String }
        var new: [UISync.PhoneChoice] = []
        switch f.commandType {
        case .startLayoutTransition:
            if let id = s("layoutID") {
                new.append(.layout(id))
                if let p = s("paletteID") { new.append(.palette(layout: id, palette: p)) }
            }
        case .paletteChange:
            if let l = s("layoutIdentifier"), let p = s("paletteIdentifier") { new.append(.palette(layout: l, palette: p)) }
        case .appearancePreferenceChange:
            switch UISync.int(d?["preference"]) {
            case 0: new.append(.appearance("auto"))
            case 1: new.append(.appearance("light"))
            case 2: new.append(.appearance("dark"))
            default: break
            }
        case .requestFocus:
            return true
        default:
            break
        }
        choices += new
        if let last = new.last { lastPhoneChoice = last }
        return false
    }
}

/// The uiSync responder of one relayed stream: `rply` for a `sync` message first, then the state
/// machine; every message in and out logged decoded with its hex.
final class UISyncResponder: @unchecked Sendable {
    let stream: UInt32
    private let lock = NSLock()
    private let state = UISyncSession()
    private let send: @Sendable ([DSData]) -> Void
    private let log: @Sendable (String) -> Void
    private(set) var received = 0
    private(set) var sent = 0
    private var exchange: [String] = []

    init(stream: UInt32, layout: UISync.Layout?, dark: Bool,
         send: @escaping @Sendable ([DSData]) -> Void, log: @escaping @Sendable (String) -> Void) {
        self.stream = stream
        self.send = send
        self.log = log
        state.wanted = layout
        state.dark = dark
    }

    private func note(_ dir: String, _ payload: [UInt8]) -> String {
        let f = UISync.decode(payload)
        let t = f?.type?.name ?? "?"
        let c = f?.commandType.map { " " + $0.name } ?? ""
        let line = "\(dir) \(t)\(c) psn=\(UISync.text(f?.header["psn"])) asn=\(UISync.text(f?.header["asn"]))"
        exchange.append(line)
        if exchange.count > 64 { exchange.removeFirst() }
        return line
    }

    func handle(_ d: DSData) {
        if let r = FileTransfer.reply(to: d, mode: .empty, request: nil) { send([r]) }
        log("uiSync: stream \(stream) rx kind=\(String(decoding: d.kind, as: UTF8.self)) type=\(String(decoding: d.type, as: UTF8.self)) "
            + "id=\(d.messageID) \(UISync.describe(d.payload))")
        lock.lock()
        received += 1
        _ = note("rx", d.payload)
        let out = state.handle(d.payload)
        let choices = state.takeChoices()
        for p in out { _ = note("tx", p) }
        sent += out.count
        lock.unlock()
        emit(out)
        for c in choices { log("uiSync: stream \(stream) phone choice: \(c.text)") }
    }

    private func emit(_ out: [[UInt8]]) {
        guard !out.isEmpty else { return }
        send(out.map { DSData.outbound(stream: stream, payload: $0) })
        for p in out { log("uiSync: stream \(stream) tx \(UISync.describe(p))") }
    }

    /// REQUEST_LAYOUT now (or at RESET_COMPLETE); `dark` nil = unchanged.
    func select(_ layout: UISync.Layout?, dark: Bool?) -> Int {
        lock.lock()
        if let dark { state.dark = dark }
        let out = state.select(layout)
        for p in out { _ = note("tx", p) }
        sent += out.count
        lock.unlock()
        emit(out)
        return out.count
    }

    var snapshot: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return ["stream": Int(stream), "ready": state.ready, "ssn": state.session, "phoneVersion": state.phoneVersion.map { $0 as Any } ?? NSNull(),
                "version": state.version, "received": received, "sent": sent,
                "layout": state.wanted.map { ["id": $0.id, "palette": $0.palette, "activeComponents": $0.active.map { "\($0.zone)/\($0.component)" }] as Any } ?? NSNull(),
                "appearanceMode": state.dark ? "dark" : "light",
                "lastPhoneChoice": state.lastPhoneChoice?.text ?? NSNull(), "exchange": exchange]
    }
}

/// The app's uiSync responders (one per relayed uiSync stream) and the layout choice.
final class UISyncService: @unchecked Sendable {
    static let shared = UISyncService()
    private let lock = NSLock()
    private var responders: [UInt32: UISyncResponder] = [:]
    /// Setting values: layout id/name ("" = first theme cluster layout), palette ("" = layout
    /// default), appearance auto|light|dark.
    private(set) var layout = ""
    private(set) var palette = ""
    private(set) var appearance = "auto"
    /// The theme and its cluster display id (set by the app).
    var theme: @Sendable () -> (ThemeSummary?, String) = { (nil, "") }
    /// Night mode, for appearance `auto`.
    var night: @Sendable () -> Bool = { true }
    private var closedSnapshots: [[String: Any]] = []

    func configure(layout: String, palette: String, appearance: String) {
        lock.lock()
        self.layout = layout; self.palette = palette
        self.appearance = UISync.appearances.contains(appearance) ? appearance : "auto"
        lock.unlock()
    }

    var dark: Bool {
        lock.lock(); let a = appearance; lock.unlock()
        switch a { case "light": return false; case "dark": return true; default: return night() }
    }

    func resolved() -> UISync.Layout? {
        let (s, cid) = theme()
        lock.lock(); let l = layout, p = palette; lock.unlock()
        return UISync.resolve(summary: s, clusterDisplayID: cid, layout: l, palette: p)
    }

    func opened(stream: UInt32, send: @escaping @Sendable ([DSData]) -> Void, log: @escaping @Sendable (String) -> Void) {
        let l = resolved()
        let r = UISyncResponder(stream: stream, layout: l, dark: dark, send: send, log: log)
        lock.lock(); responders[stream] = r; lock.unlock()
        log("uiSync: stream \(stream) responder on; layout \(l.map { "\($0.id) palette \($0.palette) zones \($0.active.count)" } ?? "none") appearance \(dark ? "dark" : "light")")
    }

    func responder(_ stream: UInt32) -> UISyncResponder? {
        lock.lock(); defer { lock.unlock() }
        return responders[stream]
    }

    func closed(stream: UInt32) {
        lock.lock()
        if let r = responders.removeValue(forKey: stream) {
            closedSnapshots.append(r.snapshot)
            if closedSnapshots.count > 2 { closedSnapshots.removeFirst() }
        }
        lock.unlock()
    }

    /// Live choice (`uisync layout|palette|appearance <v>`): updates the held values and sends
    /// REQUEST_LAYOUT on every ready stream. Returns nil, or the reason it was refused.
    func live(layout l: String? = nil, palette p: String? = nil, appearance a: String? = nil) -> String? {
        if let a, !UISync.appearances.contains(a) { return "appearance auto|light|dark" }
        lock.lock()
        let old = (layout, palette, appearance)
        if let l { layout = l; if p == nil { palette = "" } }
        if let p { palette = p }
        if let a { appearance = a }
        lock.unlock()
        let (s, _) = theme()
        guard let r = resolved() else {
            lock.lock(); (layout, palette, appearance) = old; lock.unlock()
            return "unknown layout '\(l ?? layout)'" + (s?.cluster.map { " — " + $0.layouts.map(\.name).joined(separator: " ") } ?? "")
        }
        lock.lock(); let rs = Array(responders.values); lock.unlock()
        for x in rs { _ = x.select(r, dark: dark) }
        return nil
    }

    var snapshot: [String: Any] {
        lock.lock()
        let rs = responders.values.sorted { $0.stream < $1.stream }
        let closed = closedSnapshots
        let setting: [String: Any] = ["layout": layout, "palette": palette, "appearance": appearance]
        lock.unlock()
        let l = resolved()
        return ["setting": setting,
                "resolved": l.map { ["id": $0.id, "palette": $0.palette] as Any } ?? NSNull(),
                "streams": rs.map(\.snapshot), "closed": closed]
    }
}
