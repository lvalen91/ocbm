// HostDiagnostics.swift — host-side diagnostics with no phone-facing effect.
//
// Foundation-only (compiled by tests/run_tests.sh).
//   RouteGuidanceWatchdog  0x5200 StartRouteGuidanceUpdates sent, no `routeGuidance` record within 10 s
//   BoxSnapshotFields      `get box` daemon keys (iap2d = wired iAP2 daemon only)
//   TouchOrigin            origin of a touch contact (mouse, bench tap, bench gesture, focus click)
//   TouchContactLog        one log line per contact start/end, end keeps the start's origin
//   ControlVerbLog         one log line per ControlServer verb, secret-looking values redacted
//   FocusClickPolicy       "Pass window-activating click to the phone" (UserDefaults, default on)

import Foundation

// MARK: - Route guidance watchdog

/// 0x5200 is not reported by the box as its own record. The box sends it once per Identify accept
/// when the accepted Identify declared it (`iap2-core` `metadata.rs` `start_route_guidance`, sent in
/// the subscribe sequence after IdentifyAccept), and the box reports that accept as
/// `{"kind":"iapIdentified","sent":[…]}` with the param-6 ids. `sent` containing 0x5200 is the
/// request time used here.
///
/// Stall = no `routeGuidance` record (0x5201) `window` seconds after the request while either
/// - the phone reports an active route (VDP RouteSharing.SharingState = 3 Active, or a non-empty
///   RouteStatus.UserVisibleApplicationName) — measured from the later of request and signal, or
/// - the previous session received route guidance — measured from the request.
/// Logged once per request; `stalled` clears when a record arrives.
struct RouteGuidanceWatchdog: Equatable, Sendable {
    static let startRouteGuidanceUpdates = 0x5200
    static let window: TimeInterval = 10
    static let stallLine = "route guidance requested, none received (iOS navigation ownership not claimed)"
    /// VDP iids (VehicleDataProtocol.swift `VDP.navigation`).
    static let sharingStateIID = 261
    static let applicationNameIID = 271

    private(set) var requestedAt: Date?
    private(set) var firstRecordAt: Date?
    private(set) var stalled = false
    /// A stall was logged for the current request (one line per request).
    private(set) var stallLogged = false
    /// The previous session (or Identify) received at least one `routeGuidance` record.
    private(set) var previousSessionHadGuidance = false
    /// Phone writes dated before this belong to an earlier session.
    private(set) var epoch: Date = .distantPast

    /// Waiting for the first record of the current request.
    var armed: Bool { requestedAt != nil && firstRecordAt == nil }

    private mutating func closeRequest() {
        if requestedAt != nil { previousSessionHadGuidance = firstRecordAt != nil }
        requestedAt = nil; firstRecordAt = nil; stalled = false; stallLogged = false
    }

    /// `iapIdentified`. Returns true when `sent` declares 0x5200 (a request is now pending).
    @discardableResult
    mutating func identified(sent: [Int], now: Date = Date()) -> Bool {
        guard sent.contains(Self.startRouteGuidanceUpdates) else { return false }
        closeRequest()
        requestedAt = now
        return true
    }

    /// A `routeGuidance` record. Returns a line when it ends a logged stall.
    mutating func routeGuidanceRecord(now: Date = Date()) -> String? {
        guard let req = requestedAt, firstRecordAt == nil else { return nil }
        firstRecordAt = now
        let wasStalled = stalled
        stalled = false
        guard wasStalled else { return nil }
        return String(format: "route guidance received %.1f s after request (after stall)", now.timeIntervalSince(req))
    }

    /// Per-phone reset or transport loss. The guidance history of the closed session is kept.
    mutating func reset(now: Date = Date()) {
        closeRequest()
        epoch = now
    }

    /// Returns the stall line (once per request) when the stall condition holds at `now`.
    mutating func evaluate(now: Date = Date(), routeSignalSince: Date?) -> String? {
        guard let req = requestedAt, firstRecordAt == nil, !stallLogged else { return nil }
        var basis: String?
        if let s = routeSignalSince, now.timeIntervalSince(max(req, s)) >= Self.window {
            basis = "phone route signal"
        } else if previousSessionHadGuidance, now.timeIntervalSince(req) >= Self.window {
            basis = "previous session had guidance"
        }
        guard let basis else { return nil }
        stalled = true
        stallLogged = true
        return Self.stallLine + String(format: " [basis=%@, %.1f s since request]", basis, now.timeIntervalSince(req))
    }

    /// Time of the phone's active-route signal in `writes` (VDP phone writes), nil when none at or
    /// after `notBefore`. SharingState text is `"<n> (<name>)"` (`VDP.describe`); 3 = Active.
    static func routeSignalSince(_ writes: [Int: VDPState.PhoneWrite], notBefore: Date) -> Date? {
        var dates: [Date] = []
        if let w = writes[sharingStateIID], w.date >= notBefore,
           w.text.split(separator: " ").first == "3" { dates.append(w.date) }
        if let w = writes[applicationNameIID], w.date >= notBefore,
           !w.text.trimmingCharacters(in: .whitespaces).isEmpty { dates.append(w.date) }
        return dates.min()
    }

    /// `get session` → `routeGuidance`.
    var snapshot: [String: Any] {
        let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return [
            "requestedAt": requestedAt.map { $0.formatted(iso) as Any } ?? NSNull(),
            "firstRecordAt": firstRecordAt.map { $0.formatted(iso) as Any } ?? NSNull(),
            "stalled": stalled,
            "previousSessionHadGuidance": previousSessionHadGuidance,
        ]
    }
}

// MARK: - get box

enum BoxSnapshotFields {
    /// `daemons` of `get box`. `iap2d` is the wired iAP2 daemon (box `ocbmd` `running_procs`); a
    /// wireless CarPlay session runs its iAP2 tunnel inside carplayd, so it is false while streaming
    /// wirelessly. `iap2d` is kept for existing callers; `iap2dWired` carries the same value.
    static func daemons(ocbmd: Bool, iap2d: Bool, airplayd: Bool, carplayWireless: Bool) -> [String: Any] {
        ["ocbmd": ocbmd, "iap2d": iap2d, "iap2dWired": iap2d, "iap2dWiredOnly": true,
         "airplayd": airplayd, "carplayWireless": carplayWireless]
    }
}

// MARK: - Touch origin

enum TouchOrigin: String, Sendable {
    case mouse = "mouse"
    case benchTap = "bench tap"
    case benchGesture = "bench gesture"
    case focusClick = "focus click"
}

/// The origin of the touch being handed to the CarPlayView delegate right now. Main actor only:
/// set around the synchronous delegate call by the caller (CarPlayView, ControlServer).
@MainActor
enum TouchOriginContext {
    static private(set) var current: TouchOrigin = .mouse

    static func run(_ origin: TouchOrigin, _ body: () -> Void) {
        let saved = current
        current = origin
        body()
        current = saved
    }
}

/// One line per contact start (down) and end (up); moves are not logged. A contact is keyed by
/// `lane` ("single" for the one-finger path, "two" for the two-finger path) and finger id. The end
/// line carries the origin recorded at the start.
struct TouchContactLog: Sendable {
    enum Phase: Sendable { case down, move, up }

    private var open: [String: (origin: TouchOrigin, n: Int)] = [:]
    private(set) var count = 0

    mutating func note(lane: String, id: UInt32, phase: Phase, x: Float, y: Float, origin: TouchOrigin) -> String? {
        let key = "\(lane)/\(id)"
        let xy = String(format: "x=%.4f y=%.4f", x, y)
        switch phase {
        case .move:
            return nil
        case .down:
            count += 1
            open[key] = (origin, count)
            return "touch start #\(count) origin=\(origin.rawValue) \(lane) id=\(id) \(xy)"
        case .up:
            let o = open.removeValue(forKey: key)
            let n = o.map { "#\($0.n)" } ?? "#?"
            return "touch end \(n) origin=\((o?.origin ?? origin).rawValue) \(lane) id=\(id) \(xy)"
        }
    }

    mutating func reset() { open.removeAll() }
}

// MARK: - Control server verb log

enum ControlVerbLog {
    static let maxLength = 240
    /// A token naming one of these is followed by a value that is redacted. Not "key": `key` is a verb
    /// (`key home`).
    static let secretWords = ["password", "passphrase", "psk", "secret", "token", "pin", "privatekey", "apikey"]

    /// `ctrl <- <verb> <args>`, values after a secret-looking word replaced by `<redacted>`.
    static func line(_ raw: String) -> String {
        let tokens = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
        var out: [String] = []
        var redactNext = false
        for t in tokens {
            if redactNext { out.append("<redacted>"); redactNext = false; continue }
            out.append(t)
            let l = t.lowercased()
            if secretWords.contains(where: { l == $0 || l.hasSuffix($0) }) { redactNext = true }
        }
        var s = "ctrl <- " + out.joined(separator: " ")
        if s.count > maxLength { s = String(s.prefix(maxLength)) + "…(\(s.count) chars)" }
        return s
    }
}

// MARK: - Focus click

/// "Pass window-activating click to the phone". On (default, also when never set) = the click that
/// activates the CarLink window is also a touch (`acceptsFirstMouse` true, the behaviour before this
/// setting existed). Off = that click only activates the window.
enum FocusClickPolicy {
    static let defaultsKey = "passActivatingClickToPhone"

    static func passes(_ d: UserDefaults) -> Bool { d.object(forKey: defaultsKey) as? Bool ?? true }
    static func set(_ on: Bool, _ d: UserDefaults) { d.set(on, forKey: defaultsKey) }

    /// `on` / `off` (also true/false, 1/0, yes/no); nil otherwise.
    static func parse(_ s: String) -> Bool? {
        switch s.lowercased() {
        case "on", "true", "1", "yes": return true
        case "off", "false", "0", "no": return false
        default: return nil
        }
    }
}

/// The adapter's `carPlayAvailability` / `carPlayStartSession` records (`iap2-core` `session.rs`):
/// a received iAP2 0x4300 and the 0x4301 answer, or why none was sent. `arm` = `usb` | `bt`.
struct StartSessionRecord: Equatable, Sendable {
    static let availabilityKind = "carPlayAvailability"
    static let startKind = "carPlayStartSession"
    static let kinds: Set<String> = [availabilityKind, startKind]

    let kind: String
    let arm: String
    /// `carPlayStartSession`: whether 0x4301 went on the link. `carPlayAvailability`: true.
    let sent: Bool
    /// One line in the adapter log's wording.
    let line: String

    var title: String {
        kind == Self.availabilityKind ? "RX 0x4300 CarPlayAvailability" : (sent ? "TX 0x4301 CarPlayStartSession" : "0x4301 not sent")
    }

    init?(object obj: [String: Any]) {
        guard let kind = obj["kind"] as? String, Self.kinds.contains(kind) else { return nil }
        self.kind = kind
        arm = obj["arm"] as? String ?? "?"
        let bytes = (obj["bytes"] as? NSNumber).map { " (\($0.intValue) B)" } ?? ""
        func str(_ k: String) -> String { obj[k] as? String ?? "-" }
        if kind == Self.availabilityKind {
            sent = true
            if let err = obj["error"] as? String {
                line = "RX 0x4300 CarPlayAvailability [\(arm)] \(err)\(bytes)"
                return
            }
            func group(_ name: String) -> String {
                guard let g = obj[name] as? [String: Any] else { return "\(name){-}" }
                let avail = (g["available"] as? Bool).map { $0 ? "1" : "0" } ?? "-"
                return "\(name){available=\(avail)" + ((g["id"] as? String).map { " id=\"\($0)\"" } ?? "") + "}"
            }
            var l = "RX 0x4300 CarPlayAvailability [\(arm)] \(group("wired")) \(group("wireless"))"
            if obj["themeAssets"] is [String: Any] { l += " " + group("themeAssets") }
            if let u = obj["unknown"] as? [String: Any], !u.isEmpty {
                l += " unknown{" + u.keys.sorted().map { "\($0)=\(u[$0] as? String ?? "?")" }.joined(separator: " ") + "}"
            }
            line = l + bytes
            return
        }
        sent = obj["sent"] as? Bool ?? false
        guard sent else {
            line = "0x4301 CarPlayStartSession [\(arm)] not sent: \(str("reason"))"
            return
        }
        let asset = (obj["asset"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "-"
        var l = "TX 0x4301 CarPlayStartSession [\(arm)] ip=\(str("ip")) port=\((obj["port"] as? NSNumber)?.intValue ?? 0)"
            + " device_id=\(str("deviceId")) pk=\(str("publicKey")) src=\(str("sourceVersion")) asset=\(asset)"
        if let ssid = obj["ssid"] as? String {
            l += " ssid=\"\(ssid)\" ch=\((obj["channel"] as? NSNumber)?.intValue ?? 0)"
                + " sec=\((obj["securityType"] as? NSNumber).map { "\($0.intValue)" } ?? "-")"
        }
        if let sdk = obj["sdkVersion"] as? String { l += " sdk=\(sdk)" }
        if obj["mutualAuth"] as? Bool == true { l += " mutual_auth=1" }
        line = l + bytes
    }
}
