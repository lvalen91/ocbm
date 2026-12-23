// AAPolicy.swift — Android Auto session decisions as pure values.
//
// Foundation-only (compiled by tests/run_tests.sh). AASession / AppDelegate / CarPlayView call these;
// nothing here touches a transport, a decoder or AppKit.
//
// Contents:
//   AAVersionCheck      VERSION_RESPONSE admission (F-06)
//   AAAudioFocus        AudioFocusRequest type -> AudioFocusNotification state (F-05)
//   AAVideoFocus        VideoFocusRequest mode -> reply + surface action (F-04, decision D11)
//   AAEndCause / AAByePolicy   when a ByeByeRequest is sent (F-30)
//   AAReentryPolicy     no automatic re-entry after a phone-initiated exit (F-31)
//   AAMicGate           mic start ownership (F-33)
//   AAInputEvent        input report with its own timestamp (F-03)
//   AAPingSchedule      head-unit PingRequest cadence (F-03)
//   AASeedKeyframeGate  first-IDR display hold (P-02)
//   AAMarginAnchor / AAMarginProbe / AACropMath   margin placement (P-04)

import Foundation

// MARK: - F-06 version admission

enum AAVersionCheck {
    enum Outcome: Equatable {
        case proceed(major: Int, minor: Int, mediaAcks: Bool)
        case abort(String)
    }

    static let statusMismatch = 0xFFFF

    /// `body` = VERSION_RESPONSE after the message id: [major u16 BE][minor u16 BE][status u16 BE].
    /// Media acks follow the device-evidenced rule (decision D12): none when the response major >= 6.
    static func evaluate(body: Data, requestedMajor: UInt16) -> Outcome {
        guard body.count >= 6 else {
            return .abort("VERSION_RESPONSE body \(body.count) B < 6 B — protocol version unknown, aborting before TLS")
        }
        let b = [UInt8](body.prefix(6))
        let major = Int(b[0]) << 8 | Int(b[1])
        let minor = Int(b[2]) << 8 | Int(b[3])
        let status = Int(b[4]) << 8 | Int(b[5])
        if status == statusMismatch {
            return .abort("VERSION_RESPONSE \(major).\(minor) status=0xFFFF (version mismatch) — aborting")
        }
        if major < Int(requestedMajor) {
            return .abort("VERSION_RESPONSE \(major).\(minor) is below the requested major \(requestedMajor) — aborting before TLS")
        }
        return .proceed(major: major, minor: minor, mediaAcks: major < 6)
    }
}

// MARK: - F-05 audio focus

/// AudioFocusRequestType (phone -> HU) and AudioFocusStateType (HU -> phone).
/// In repo sources before this file: RELEASE = 4, state GAIN = 1, state LOSS = 3
/// (host/aa-headunit/src/main.rs:64-67). The other values are from the aasdk protos
/// (reference index tier 3: AudioFocusRequestType / AudioFocusStateType); NOT in repo sources and
/// NOT verified against gearhead on a device (plan P-12 is the test).
enum AAAudioFocus {
    // Request types.
    static let requestGain: UInt64 = 1                 // aasdk; unverified on device
    static let requestGainTransient: UInt64 = 2        // aasdk; unverified on device
    static let requestGainTransientMayDuck: UInt64 = 3 // aasdk; unverified on device
    static let requestRelease: UInt64 = 4              // repo source
    // Notification states.
    static let stateGain: UInt64 = 1                   // repo source
    static let stateGainTransient: UInt64 = 2          // aasdk; unverified on device
    static let stateLoss: UInt64 = 3                   // repo source
    static let stateGainTransientGuidanceOnly: UInt64 = 7 // aasdk; unverified on device

    static func requestName(_ t: UInt64?) -> String {
        switch t {
        case nil: return "MISSING"
        case requestGain?: return "GAIN"
        case requestGainTransient?: return "GAIN_TRANSIENT"
        case requestGainTransientMayDuck?: return "GAIN_TRANSIENT_MAY_DUCK"
        case requestRelease?: return "RELEASE"
        case let v?: return "UNKNOWN(\(v))"
        }
    }

    static func stateName(_ s: UInt64) -> String {
        switch s {
        case stateGain: return "GAIN"
        case stateGainTransient: return "GAIN_TRANSIENT"
        case stateLoss: return "LOSS"
        case stateGainTransientGuidanceOnly: return "GAIN_TRANSIENT_GUIDANCE_ONLY"
        default: return "STATE(\(s))"
        }
    }

    /// `legacy` = the pre-F-05 mapping (RELEASE -> LOSS, everything else -> GAIN), kept for A/B
    /// (`AA_FOCUS_LEGACY=1`). A missing or unknown request type keeps the legacy answer (GAIN).
    static func state(forRequest t: UInt64?, legacy: Bool = false) -> UInt64 {
        if t == requestRelease { return stateLoss }
        if legacy { return stateGain }
        switch t {
        case requestGainTransient?: return stateGainTransient
        case requestGainTransientMayDuck?: return stateGainTransientGuidanceOnly
        default: return stateGain
        }
    }
}

// MARK: - F-04 video focus (decision D11)

/// VideoFocusMode: PROJECTED = 1, NATIVE = 2, NATIVE_TRANSIENT = 3, PROJECTED_NO_INPUT_FOCUS = 4
/// (AAWire.videoFocus doc comment). VideoFocusRequest layout {1 disp_channel, 2 mode, 3 reason} is
/// from the aasdk proto; not verified on a device — the session logs the raw body next to the parse.
enum AAVideoFocus {
    static let modeProjected: UInt64 = 1
    static let modeNative: UInt64 = 2
    static let modeNativeTransient: UInt64 = 3
    static let modeProjectedNoInputFocus: UInt64 = 4
    static let requestModeField: UInt32 = 2

    enum Surface: Equatable { case show, hide }

    struct Decision: Equatable {
        /// nil = the request carried no mode field.
        let requested: UInt64?
        let reply: UInt64
        let surface: Surface
    }

    static func modeName(_ m: UInt64?) -> String {
        switch m {
        case nil: return "MISSING"
        case modeProjected?: return "PROJECTED"
        case modeNative?: return "NATIVE"
        case modeNativeTransient?: return "NATIVE_TRANSIENT"
        case modeProjectedNoInputFocus?: return "PROJECTED_NO_INPUT_FOCUS"
        case let v?: return "UNKNOWN(\(v))"
        }
    }

    /// D11: NATIVE -> reply NATIVE and hide the surface. PROJECTED -> reply PROJECTED and show.
    /// Every other value (missing, NATIVE_TRANSIENT, PROJECTED_NO_INPUT_FOCUS, unknown) keeps the
    /// pre-F-04 answer: PROJECTED.
    static func decide(requestedMode: UInt64?) -> Decision {
        if requestedMode == modeNative {
            return Decision(requested: requestedMode, reply: modeNative, surface: .hide)
        }
        return Decision(requested: requestedMode, reply: modeProjected, surface: .show)
    }
}

// MARK: - F-30 ByeBye discipline

/// Why an AA session is ending.
enum AAEndCause: String, Equatable, Sendable {
    // Intentional local ends.
    case appQuit, boxModeChange, boxReboot, androidAutoDisabled, userAction, superseded
    // Ends that are not a local decision.
    case remoteByebye, decryptFailure, transportClosed, handshakeFailure
    /// P-03: the link watchdog declared the inbound stream dead (`AALinkWatchdog`).
    case linkLost

    var isLocalIntent: Bool {
        switch self {
        case .appQuit, .boxModeChange, .boxReboot, .androidAutoDisabled, .userAction, .superseded: return true
        case .remoteByebye, .decryptFailure, .transportClosed, .handshakeFailure, .linkLost: return false
        }
    }
}

enum AAByePolicy {
    /// Bounded wait for the phone's ByeByeResponse after an intentional ByeByeRequest.
    static let responseWait: TimeInterval = 0.5

    /// A ByeByeRequest is sent only for an intentional local end, on a session whose TLS is up,
    /// that has not already sent one, received the phone's, or left its event loop.
    static func shouldSend(cause: AAEndCause, tlsReady: Bool, alreadySent: Bool, loopEnded: Bool) -> Bool {
        cause.isLocalIntent && tlsReady && !alreadySent && !loopEnded
    }

    /// Waiting for ByeByeResponse makes sense only if a request went out and a reader is running.
    static func shouldWaitForResponse(sent: Bool, loopRunning: Bool) -> Bool { sent && loopRunning }
}

// MARK: - F-31 re-entry after a phone-initiated exit

/// After the phone ends the session with its own ByeByeRequest the app stays out of Android Auto.
/// box/aa-bridge re-runs the accessory switch and re-announces the same phone within seconds
/// (box/aa-bridge/src/main.rs:285-297); an unanswered announce is withdrawn after its 30 s
/// ANNOUNCE_WINDOW and the bridge then waits unclaimed, still accepting a host connection.
/// The hold ends on: a user action; a CarPlay projection mode; a new OCBM link; or an AA announce
/// that follows `quietSeconds` without any AA announce (a later, separate attach).
struct AAReentryPolicy: Equatable {
    /// Above the bridge's 30 s announce window plus its accessory switch.
    static let defaultQuietSeconds: TimeInterval = 45

    let quietSeconds: TimeInterval
    private(set) var held = false
    /// Time of the phone exit or of the last suppressed AA announce.
    private var lastAAActivity: TimeInterval = 0

    init(quietSeconds: TimeInterval = AAReentryPolicy.defaultQuietSeconds) { self.quietSeconds = quietSeconds }

    enum SessionEndAction: Equatable { case restartWithBackoff, stayIdle }

    /// A session's `run()` returned on its own.
    mutating func sessionEnded(cause: AAEndCause, now: TimeInterval) -> SessionEndAction {
        if cause == .remoteByebye {
            held = true
            lastAAActivity = now
            return .stayIdle
        }
        return cause.isLocalIntent ? .stayIdle : .restartWithBackoff
    }

    /// The box announced an AA projection mode. True = open the stream.
    mutating func aaAnnounced(now: TimeInterval) -> Bool {
        guard held else { return true }
        if now - lastAAActivity >= quietSeconds {
            held = false
            return true
        }
        lastAAActivity = now
        return false
    }

    /// Whether an automatic restart may run now.
    var allowsAutoRestart: Bool { !held }

    mutating func userRequestedReturn() { held = false }
    mutating func carPlayModeSeen() { held = false }
    mutating func linkReset() { held = false }
}

// MARK: - F-33 mic ownership

/// One per AA session start. `revoke()` is called by the owner at stop; after it returns no
/// `startIfLive` body runs, and one that ran before is covered by the owner's own stop that follows.
final class AAMicGate: @unchecked Sendable {
    private let lock = NSLock()
    private var live = true

    func revoke() { lock.lock(); live = false; lock.unlock() }

    var isLive: Bool { lock.lock(); defer { lock.unlock() }; return live }

    /// Runs `body` under the gate lock if the owner is still live. Returns whether it ran.
    @discardableResult func startIfLive(_ body: () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard live else { return false }
        body()
        return true
    }
}

// MARK: - F-03 input events and ping cadence

/// One input report, stamped when it was enqueued.
enum AAInputEvent: Equatable {
    /// `timestamp`: nanoseconds since session start.
    case touch(x: UInt32, y: UInt32, action: UInt64, timestamp: UInt64)
    /// `timestamp`: microseconds since the epoch.
    case key(code: UInt32, down: Bool, timestamp: UInt64)
    /// `timestamp`: microseconds since the epoch.
    case scroll(delta: Int32, timestamp: UInt64)
    /// Multi-pointer touch frame (`AAMultiTouch`). `timestamp`: nanoseconds since session start.
    case touchFrame(AATouchFrame, timestamp: UInt64)

    static func touchTimestamp(sessionStart: Date, now: Date) -> UInt64 {
        UInt64(max(0, now.timeIntervalSince(sessionStart)) * 1_000_000_000)
    }
    static func keyTimestamp(now: Date) -> UInt64 { UInt64(max(0, now.timeIntervalSince1970) * 1_000_000) }

    var timestamp: UInt64 {
        switch self {
        case .touch(_, _, _, let t), .key(_, _, let t), .scroll(_, let t), .touchFrame(_, let t): return t
        }
    }

    var isTouchDown: Bool {
        if case .touch(_, _, let action, _) = self { return action == AAWire.inputActionDown }
        if case .touchFrame(let f, _) = self { return f.action == AAWire.inputActionDown }
        return false
    }

    /// InputReport body.
    func body() -> Data {
        switch self {
        case .touch(let x, let y, let action, let ts):
            return AAWire.inputReportTouch(timestamp: ts, x: x, y: y, action: action)
        case .key(let code, let down, let ts):
            return AAWire.inputReportKey(timestamp: ts, keycode: code, down: down)
        case .scroll(let delta, let ts):
            return AAWire.inputReportScroll(timestamp: ts, delta: delta)
        case .touchFrame(let f, let ts):
            return AAWire.inputReportTouch(timestamp: ts, pointers: f.pointers, actionIndex: f.actionIndex, action: f.action)
        }
    }
}

/// Fixed-interval PingRequest schedule. Due times are multiples of the interval from `start`, so a
/// late poll does not shift later pings; a poll that is several intervals late sends one ping.
struct AAPingSchedule: Equatable {
    /// 2 s: the transport read stall is 15 s (AAOCBMTransport.readStallTimeout), so each stall window
    /// holds 7 ping round trips; an enqueued input is written by its own sender and does not depend
    /// on this cadence. `AA_PING_S` overrides; 0 disables.
    static let defaultInterval: TimeInterval = 2

    let interval: TimeInterval
    private var nextDue: TimeInterval
    private(set) var sent = 0
    private(set) var answered = 0
    private var outstanding: [UInt64: TimeInterval] = [:]

    init(interval: TimeInterval = AAPingSchedule.defaultInterval, start: TimeInterval) {
        self.interval = interval
        self.nextDue = start + interval
    }

    var enabled: Bool { interval > 0 }

    /// True when a ping is due at `now`; advances the schedule.
    mutating func poll(now: TimeInterval) -> Bool {
        guard enabled, now >= nextDue else { return false }
        let missed = ((now - nextDue) / interval).rounded(.down)
        nextDue += (missed + 1) * interval
        return true
    }

    /// Record a sent ping; returns nothing. Keeps at most 16 outstanding timestamps.
    mutating func noteSent(timestamp: UInt64, now: TimeInterval) {
        sent += 1
        if outstanding.count >= 16, let oldest = outstanding.min(by: { $0.value < $1.value })?.key {
            outstanding.removeValue(forKey: oldest)
        }
        outstanding[timestamp] = now
    }

    /// Round-trip seconds for a PingResponse echoing `timestamp`, nil if it matches no sent ping.
    mutating func noteResponse(timestamp: UInt64, now: TimeInterval) -> TimeInterval? {
        guard let t0 = outstanding.removeValue(forKey: timestamp) else { return nil }
        answered += 1
        return now - t0
    }

    var unanswered: Int { outstanding.count }

    /// Outstanding pings sent at or after `t` (P-03: pings sent since the last inbound byte).
    func unanswered(sentSince t: TimeInterval) -> Int { outstanding.values.filter { $0 >= t }.count }
}

// MARK: - P-02 seed keyframe

/// Holds the display while the first IDR of a video session is at or under the seed size, until the
/// next IDR or a timeout. Frames are decoded throughout; only presentation is withheld.
struct AASeedKeyframeGate: Equatable {
    /// Plan P-02 / OA-35: seed IDR ~1 KB (H.265) or ~8 KB (H.264).
    static let hevcSeedMaxBytes = 2 * 1024
    static let h264SeedMaxBytes = 8 * 1024
    static let defaultHoldSeconds: TimeInterval = 3

    enum Action: Equatable {
        case none
        case hold(bytes: Int, limit: Int)
        case release(String)
    }

    let enabled: Bool
    let holdSeconds: TimeInterval
    private var keyframes = 0
    private var holdDeadline: TimeInterval?

    init(enabled: Bool = true, holdSeconds: TimeInterval = AASeedKeyframeGate.defaultHoldSeconds) {
        self.enabled = enabled
        self.holdSeconds = holdSeconds
    }

    var holding: Bool { holdDeadline != nil }

    static func limit(hevc: Bool) -> Int { hevc ? hevcSeedMaxBytes : h264SeedMaxBytes }

    /// A new encoder session (MEDIA START / STOP). Returns `.release` if a hold was open.
    mutating func reset() -> Action {
        keyframes = 0
        if holdDeadline != nil { holdDeadline = nil; return .release("video session reset") }
        return .none
    }

    /// Offer one keyframe.
    mutating func keyframe(bytes: Int, hevc: Bool, now: TimeInterval) -> Action {
        keyframes += 1
        if keyframes == 1 {
            let lim = Self.limit(hevc: hevc)
            guard enabled, bytes <= lim else { return .none }
            holdDeadline = now + holdSeconds
            return .hold(bytes: bytes, limit: lim)
        }
        if holdDeadline != nil { holdDeadline = nil; return .release("next IDR (\(bytes) B)") }
        return .none
    }

    /// Timeout check; call periodically.
    mutating func poll(now: TimeInterval) -> Action {
        guard let d = holdDeadline, now >= d else { return .none }
        holdDeadline = nil
        return .release("no second IDR within \(Int(holdSeconds)) s")
    }
}

// MARK: - P-04 margin placement

// `AAMarginAnchor` (profile option `androidAuto.marginAnchor`) is declared in
// App/Settings/VehicleProfile.swift, next to `AndroidAutoExtensions`.

/// Where the visible rect sits inside the codec frame, per axis.
struct AACropPlacement: Equatable, Sendable {
    var topAnchored = false
    var leftAnchored = false
    static let centered = AACropPlacement()
    var isCentered: Bool { !topAnchored && !leftAnchored }
    var label: String {
        isCentered ? "center" : [topAnchored ? "top" : nil, leftAnchored ? "left" : nil].compactMap { $0 }.joined(separator: "+")
    }
}

enum AAMarginProbe {
    enum AxisVerdict: String, Equatable { case none, center, top, unknown }

    struct AxisResult: Equatable {
        /// Mean luma (0-255) of the leading half-margin band, the trailing half-margin band, and the
        /// band between `visible` and the trailing half-margin (margin only if origin-anchored).
        var leading: Double = 0
        var trailing: Double = 0
        var inner: Double = 0
        var verdict: AxisVerdict = .none
    }

    struct Result: Equatable {
        var vertical = AxisResult()     // leading = top, trailing = bottom
        var horizontal = AxisResult()   // leading = left, trailing = right
        var conclusive: Bool {
            (vertical.verdict == .center || vertical.verdict == .top || vertical.verdict == .none)
                && (horizontal.verdict == .center || horizontal.verdict == .top || horizontal.verdict == .none)
                && !(vertical.verdict == .none && horizontal.verdict == .none)
        }
        var placement: AACropPlacement {
            AACropPlacement(topAnchored: vertical.verdict == .top, leftAnchored: horizontal.verdict == .top)
        }
    }

    /// A band at or under this mean luma is treated as margin (black).
    static let darkThreshold = 20.0

    /// `line` = mean luma per row (or column), index 0 = top (left). `visible` = declared visible
    /// extent on this axis.
    static func classifyAxis(line: [Double], visible: Int) -> AxisResult {
        let n = line.count
        let margin = n - visible
        guard n > 0, visible > 0, margin >= 4 else { return AxisResult() }
        let half = margin / 2
        func mean(_ r: Range<Int>) -> Double {
            guard !r.isEmpty else { return 0 }
            return line[r].reduce(0, +) / Double(r.count)
        }
        var a = AxisResult()
        a.leading = mean(0..<half)
        a.trailing = mean((n - half)..<n)
        a.inner = mean(visible..<(n - half))
        let dark = { (v: Double) in v <= darkThreshold }
        if dark(a.leading) && dark(a.trailing) && !dark(a.inner) {
            a.verdict = .center
        } else if !dark(a.leading) && dark(a.trailing) && dark(a.inner) {
            a.verdict = .top
        } else {
            a.verdict = .unknown
        }
        return a
    }

    static func classify(rows: [Double], cols: [Double], visibleW: Int, visibleH: Int) -> Result {
        Result(vertical: classifyAxis(line: rows, visible: visibleH),
               horizontal: classifyAxis(line: cols, visible: visibleW))
    }

    /// The placement to apply for a profile option and a probe result (nil = no probe yet).
    static func placement(option: AAMarginAnchor, probe: Result?) -> AACropPlacement {
        switch option {
        case .center: return .centered
        case .top: return AACropPlacement(topAnchored: true, leftAnchored: true)
        case .auto: return probe?.placement ?? .centered
        }
    }

    static func logLine(codecW: Int, codecH: Int, visibleW: Int, visibleH: Int, r: Result,
                        option: AAMarginAnchor, applied: AACropPlacement) -> String {
        func f(_ v: Double) -> String { String(format: "%.1f", v) }
        return "AA margin probe codec=\(codecW)x\(codecH) margins=\(codecW - visibleW)x\(codecH - visibleH) "
            + "luma top=\(f(r.vertical.leading)) bottom=\(f(r.vertical.trailing)) innerV=\(f(r.vertical.inner)) "
            + "left=\(f(r.horizontal.leading)) right=\(f(r.horizontal.trailing)) innerH=\(f(r.horizontal.inner)) "
            + "-> vertical=\(r.vertical.verdict.rawValue) horizontal=\(r.horizontal.verdict.rawValue) "
            + "option=\(option.rawValue) crop=\(applied.label)"
    }
}

enum AACropMath {
    /// Frame of the video layer (stretched to it, gravity `.resize`) so that the visible rect of the
    /// codec frame fills `bounds`. Coordinates are y-up (AppKit layer default): the top edge is maxY.
    static func layerFrame(boundsW: Double, boundsH: Double, codecW: Double, codecH: Double,
                           visibleW: Double, visibleH: Double,
                           placement: AACropPlacement) -> (x: Double, y: Double, w: Double, h: Double) {
        guard boundsW > 0, boundsH > 0, codecW > 0, codecH > 0, visibleW > 0, visibleH > 0 else {
            return (0, 0, boundsW, boundsH)
        }
        let w = boundsW * codecW / visibleW
        let h = boundsH * codecH / visibleH
        let x = placement.leftAnchored ? 0 : (boundsW - w) / 2
        let y = placement.topAnchored ? boundsH - h : (boundsH - h) / 2
        return (x, y, w, h)
    }
}

// MARK: - Content insets / UiConfig (plan A01, A02, A03)

// Wire facts and their sources:
//   VideoConfiguration.ui_config = 11, UiConfig.margins = 1, UiConfig.content_insets = 2,
//   Insets top 1 / bottom 2 / left 3 / right 4, every edge written (zero included):
//     host/CarlinkAndroid/app/src/main/kotlin/com/carlink/aa/AaWire.kt:304-325,
//     byte vector host/CarlinkAndroid/app/src/test/kotlin/com/carlink/aa/AaWireTest.kt:35-63,
//     docs/androidauto/01_SESSION_AND_AV.md "Safe area and view-area switching".
//   UiConfig.stable_content_insets = 3: NOT in host/CarlinkAndroid. Field number from the gearhead
//     17.5 decompile: UiConfig `xop` message info (xop.java:33) lists fields 1, 2, 3 as `xjx` Insets
//     messages (d, e, f); `ivf` turns xop.f into DisplayParams.stableInsets and xop.e into
//     DisplayParams.contentInsets (ivf.java:263-279, 351-352; iuw.java toString labels n/o), and
//     the dump prints "stablecontentinsets = " from that member (ima.java:139516). Phone-side effect
//     not observed on a device. Off by default.
//   Panel -> visible scaling, rounded up per edge: AaCapability.kt:126-142.
//   UiConfig present only for non-zero content insets; margins written whenever the tier has
//     margins, split evenly: AaWire.kt:305, 317-323. Never omitted on a margin tier (device result
//     2026-12-08: UiConfig with field 2 only -> phone used the full codec frame).
// `AAEdgeInsets` / `AAContentInsetsSource` are declared in App/Settings/VehicleProfile.swift.

/// What the profile asks for, before the visible size is known.
enum AAInsetsRequest: Equatable, Sendable {
    case off
    /// Main-display safe-area insets in panel pixels, with the panel they are relative to.
    case panel(left: Int, top: Int, right: Int, bottom: Int, panelW: Int, panelH: Int)
    /// Visible video pixels, as authored.
    case custom(AAEdgeInsets)

    var label: String {
        switch self {
        case .off: return "off"
        case .panel: return "panel"
        case .custom: return "custom"
        }
    }
}

/// `VideoConfiguration.ui_config` as sent. A nil member is not written.
struct AAUiConfig: Equatable, Sendable {
    var margins: AAEdgeInsets?
    var contentInsets: AAEdgeInsets?
    var stableContentInsets: AAEdgeInsets?
}

enum AAInsetsRule {
    /// One edge from panel pixels to visible pixels, rounded up (AaCapability.kt:131-135).
    static func scaledEdge(_ edge: Int, visible: Int, panel: Int) -> Int {
        guard edge > 0, visible > 0, panel > 0 else { return 0 }
        let (p, o) = edge.multipliedReportingOverflow(by: visible)
        if o { return visible }
        return (p + panel - 1) / panel
    }

    /// Panel-relative safe-area insets as visible-pixel content insets (AaCapability.kt:136-141).
    static func fromPanel(left: Int, top: Int, right: Int, bottom: Int, panelW: Int, panelH: Int,
                          visibleW: Int, visibleH: Int) -> AAEdgeInsets {
        AAEdgeInsets(top: scaledEdge(top, visible: visibleH, panel: panelH),
                     left: scaledEdge(left, visible: visibleW, panel: panelW),
                     bottom: scaledEdge(bottom, visible: visibleH, panel: panelH),
                     right: scaledEdge(right, visible: visibleW, panel: panelW))
    }

    /// `nil` = legal in a `visibleW` x `visibleH` space. Otherwise the first rule violated:
    ///   1. no negative edge;
    ///   2. `PanelInsetRule`: opposite edges leave at least 16 px (the CarPlay safe-area rule).
    /// The smallest content rectangle a phone accepts is not recorded in the repo.
    static func verdict(_ e: AAEdgeInsets, visibleW: Int, visibleH: Int) -> String? {
        let negative = [("top", e.top), ("left", e.left), ("bottom", e.bottom), ("right", e.right)].filter { $0.1 < 0 }
        if !negative.isEmpty {
            return "Negative inset: " + negative.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
                + " — each edge must be 0 or more."
        }
        if !PanelInsetRule.isValid(left: e.left, top: e.top, right: e.right, bottom: e.bottom,
                                   width: visibleW, height: visibleH) {
            return "Insets leave too little room in the \(visibleW) × \(visibleH) visible area — "
                + "each axis must keep ≥\(PanelInsetRule.minSafeSide) px."
        }
        return nil
    }

    /// The content rectangle (x, y, w, h) the insets leave inside the visible area.
    static func contentRect(_ e: AAEdgeInsets, visibleW: Int, visibleH: Int) -> (x: Int, y: Int, w: Int, h: Int) {
        (e.left, e.top, visibleW - e.left - e.right, visibleH - e.top - e.bottom)
    }

    /// `UiConfig.margins` for a tier with `marginW` x `marginH` total margin. `center` / `auto`:
    /// the even split of AaWire.kt:320-322. `top`: the whole margin on the bottom / right edge, the
    /// placement the app's `top` crop anchor assumes — no CarlinkAndroid precedent, unverified.
    static func uiMargins(marginW: Int, marginH: Int, anchor: AAMarginAnchor) -> AAEdgeInsets {
        switch anchor {
        case .top:
            return AAEdgeInsets(top: 0, left: 0, bottom: marginH, right: marginW)
        case .center, .auto:
            return AAEdgeInsets(top: marginH / 2, left: marginW / 2,
                                bottom: marginH - marginH / 2, right: marginW - marginW / 2)
        }
    }

    /// One resolved edge set: what was asked for, and what goes on the wire.
    struct Resolved: Equatable, Sendable {
        /// Visible-pixel values after scaling; nil when the option is off.
        var requested: AAEdgeInsets?
        /// Non-nil exactly when the field is written.
        var sent: AAEdgeInsets?
        /// Why `requested` is not sent, when it is not (illegal). Zero insets are "not sent" with no verdict.
        var verdict: String?
    }

    struct Plan: Equatable, Sendable {
        var source: String = "off"
        var content = Resolved()
        var stable = Resolved()
        var uiConfig: AAUiConfig?
        var codecW = 0, codecH = 0, visibleW = 0, visibleH = 0
        var notes: [String] = []

        /// "AA insets: content=t,l,b,r stable=… uiMargins=… (codec WxH, visible WxH)".
        var logLine: String {
            func f(_ r: Resolved) -> String {
                if let s = r.sent { return s.description }
                if let q = r.requested, r.verdict != nil { return "off(rejected \(q.description))" }
                return "off"
            }
            return "AA insets: content=\(f(content)) stable=\(f(stable)) "
                + "uiMargins=\(uiConfig?.margins?.description ?? "off") "
                + "(codec \(codecW)x\(codecH), visible \(visibleW)x\(visibleH))"
        }
    }

    /// Resolve the profile's request against the negotiated geometry. `visibleW/H` is the touch
    /// space (codec size when the tier is declared whole).
    static func plan(content: AAInsetsRequest, stable: AAEdgeInsets?,
                     codecW: Int, codecH: Int, visibleW: Int, visibleH: Int,
                     anchor: AAMarginAnchor) -> Plan {
        var p = Plan(source: content.label, codecW: codecW, codecH: codecH, visibleW: visibleW, visibleH: visibleH)
        func resolve(_ e: AAEdgeInsets, _ what: String) -> Resolved {
            if let v = verdict(e, visibleW: visibleW, visibleH: visibleH) {
                p.notes.append("\(what) \(e.description) (top,left,bottom,right) not sent: \(v)")
                return Resolved(requested: e, sent: nil, verdict: v)
            }
            return Resolved(requested: e, sent: e.isZero ? nil : e, verdict: nil)
        }
        switch content {
        case .off: break
        case let .panel(l, t, r, b, pw, ph):
            p.content = resolve(fromPanel(left: l, top: t, right: r, bottom: b, panelW: pw, panelH: ph,
                                          visibleW: visibleW, visibleH: visibleH), "content insets")
        case let .custom(e):
            p.content = resolve(e, "content insets")
        }
        if let s = stable { p.stable = resolve(s, "stable content insets") }
        guard p.content.sent != nil || p.stable.sent != nil else { return p }
        var ui = AAUiConfig(margins: nil, contentInsets: p.content.sent, stableContentInsets: p.stable.sent)
        let mw = codecW - visibleW, mh = codecH - visibleH
        // Mandatory on a margin tier: with a UiConfig present the phone takes the crop from it
        // (AaWire.kt:317-323). Without field 1 a Pixel 10 / gearhead 18.3 ignored the legacy
        // width_margin / height_margin and used the whole codec frame (device log 2026-12-08).
        if mw > 0 || mh > 0 {
            ui.margins = uiMargins(marginW: max(0, mw), marginH: max(0, mh), anchor: anchor)
            if anchor == .top {
                p.notes.append("UiConfig.margins follow the top/left crop anchor (\(ui.margins!.description)); "
                               + "not verified on a phone")
            }
        }
        p.uiConfig = ui
        if let c = p.content.sent {
            p.notes.append("declaring content insets \(c.description) (top,left,bottom,right; visible px, source \(content.label))")
        }
        if let s = p.stable.sent {
            p.notes.append("declaring stable content insets \(s.description) in UiConfig field 3 (number from the "
                           + "gearhead 17.5 decompile; phone effect unverified; not sent by the Android host)")
        }
        return p
    }
}

// MARK: - Multi-touch (plan LV-156)

/// One TouchEvent as sent: every active pointer, the index of the pointer the action applies to,
/// and the action (0 DOWN, 1 UP, 2 MOVED, 5 POINTER_DOWN, 6 POINTER_UP).
struct AATouchFrame: Equatable, Sendable {
    var pointers: [AATouchPointer]
    var actionIndex: UInt32
    var action: UInt64
}

/// Turns per-finger phases (the CarPlayView two-finger path: every point of a batch carries the
/// same phase) into Android MotionEvent order. First finger down -> DOWN with that pointer only;
/// each further finger -> POINTER_DOWN with all active pointers and `actionIndex` at the new one;
/// a move batch -> one MOVED with all active pointers; a finger lifting while others remain ->
/// POINTER_UP with all active pointers, then it is removed; the last finger -> UP with that pointer
/// only. Pointers are ordered by id. Input that does not fit the state (a move or up for a pointer
/// that is not down, a down for one already down) is dropped.
struct AAMultiTouch: Equatable {
    enum Phase: Equatable, Sendable { case down, move, up }
    struct Point: Equatable, Sendable {
        var phase: Phase
        var x: UInt32
        var y: UInt32
        var id: UInt32
    }

    private(set) var active: [AATouchPointer] = []

    private mutating func upsert(_ p: AATouchPointer) {
        if let i = active.firstIndex(where: { $0.id == p.id }) { active[i] = p } else {
            active.append(p)
            active.sort { $0.id < $1.id }
        }
    }

    mutating func apply(_ points: [Point]) -> [AATouchFrame] {
        var out: [AATouchFrame] = []
        var moved = false
        for pt in points {
            let p = AATouchPointer(x: pt.x, y: pt.y, id: pt.id)
            let isActive = active.contains { $0.id == pt.id }
            switch pt.phase {
            case .down:
                guard !isActive else { continue }
                if active.isEmpty {
                    active = [p]
                    out.append(AATouchFrame(pointers: [p], actionIndex: 0, action: AAWire.inputActionDown))
                } else {
                    upsert(p)
                    let idx = active.firstIndex { $0.id == p.id } ?? 0
                    out.append(AATouchFrame(pointers: active, actionIndex: UInt32(idx), action: AAWire.inputActionPointerDown))
                }
            case .move:
                guard isActive else { continue }
                upsert(p)
                moved = true
            case .up:
                guard isActive else { continue }
                upsert(p)
                let idx = active.firstIndex { $0.id == p.id } ?? 0
                if active.count == 1 {
                    out.append(AATouchFrame(pointers: active, actionIndex: 0, action: AAWire.inputActionUp))
                    active = []
                } else {
                    out.append(AATouchFrame(pointers: active, actionIndex: UInt32(idx), action: AAWire.inputActionPointerUp))
                    active.remove(at: idx)
                }
            }
        }
        if moved, !active.isEmpty {
            // One MOVED per batch carrying every active pointer.
            out.append(AATouchFrame(pointers: active, actionIndex: 0, action: AAWire.inputActionMoved))
        }
        return out
    }

    /// Lift every active pointer (session end, gesture cancel): POINTER_UPs, then the final UP.
    mutating func releaseAll() -> [AATouchFrame] {
        apply(active.reversed().map { Point(phase: .up, x: $0.x, y: $0.y, id: $0.id) })
    }
}

// MARK: - P-01 codec config

/// What a video CODEC_CONFIG body (Annex-B) carries. A body that also holds slice NALs (an IDR in
/// the same message) is decoded as a frame as well.
struct AACodecConfigContent: Equatable {
    /// H.264 [SPS, PPS] or HEVC [VPS, SPS, PPS]; nil when the body does not carry a complete set.
    var parameterSets: [Data]?
    /// Any VCL (slice) NAL present.
    var hasSlices: Bool
    /// An IDR (H.264 type 5) / IRAP (HEVC 16...21) slice present.
    var hasKeyframe: Bool

    static func classify(_ annexB: Data, hevc: Bool) -> AACodecConfigContent {
        var sets: [Data]?
        if hevc, let (v, sp, pp) = AVCCFastPath.hevcParameterSetsFromAnnexB(annexB) {
            sets = [v, sp, pp]
        } else if !hevc, let (sp, pp) = AVCCFastPath.h264ParameterSetsFromAnnexB(annexB) {
            sets = [sp, pp]
        }
        var slices = false, key = false
        annexB.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for r in AVCCFastPath.annexBNALRanges(raw) where r.lowerBound < raw.count && !r.isEmpty {
                let b = raw[r.lowerBound]
                if hevc {
                    let t = (b >> 1) & 0x3F
                    if t <= 31 { slices = true; if t >= 16 && t <= 21 { key = true } }
                } else {
                    let t = b & 0x1F
                    if t >= 1 && t <= 5 { slices = true; if t == 5 { key = true } }
                }
            }
        }
        return AACodecConfigContent(parameterSets: sets, hasSlices: slices, hasKeyframe: key)
    }
}

/// Parameter-set history of one video channel: the first CODEC_CONFIG of an encoder lifetime, a
/// byte-identical resend, or a mid-stream change (new SPS/PPS). Reset at MEDIA_START / MEDIA_STOP.
struct AACodecConfigTracker: Equatable {
    enum Change: Equatable { case first, unchanged, changed }
    private(set) var current: [Data]?
    private(set) var changes = 0

    mutating func note(_ sets: [Data]) -> Change {
        defer { current = sets }
        guard let cur = current else { return .first }
        if cur == sets { return .unchanged }
        changes += 1
        return .changed
    }

    mutating func reset() { current = nil }
}

// MARK: - P-03 link watchdog

/// Staged liveness of the inbound AA byte stream, measured from the LAST inbound byte (any channel),
/// not per read call. Polled from the session's sender tick (≤ 0.5 s).
///   - `staleAfter` without a byte: stale (reported once; the host withholds the frozen frame).
///   - `pingLostAfter` without a byte while ≥ `minUnansweredPings` head-unit pings sent in that
///     silence are unanswered, after the phone has answered at least one ping: lost.
///   - `hardLimit` without a byte: lost regardless of pings.
/// Basis: head-unit pings every 2 s answered with rtt 5.7–173.7 ms (Pixel 10, gearhead 18.3,
/// docs/androidauto/01_SESSION_AND_AV.md); the phone pings at ~1 Hz on a static screen
/// (host/CarlinkAndroid AaLinkWatchdog.kt:56-62).
struct AALinkWatchdog: Equatable {
    static let defaultStaleAfter: TimeInterval = 3
    static let defaultPingLostAfter: TimeInterval = 8
    static let minUnansweredPings = 3
    /// `AA_READ_STALL_S` overrides; also the transport's own read bound.
    static let defaultHardLimit: TimeInterval =
        ProcessInfo.processInfo.environment["AA_READ_STALL_S"].flatMap(Double.init) ?? 15

    enum Event: Equatable {
        case none
        case stale(quietFor: TimeInterval)
        case resumed(quietFor: TimeInterval)
        case lost(reason: String)
    }

    var staleAfter: TimeInterval = AALinkWatchdog.defaultStaleAfter
    var pingLostAfter: TimeInterval = AALinkWatchdog.defaultPingLostAfter
    var hardLimit: TimeInterval = AALinkWatchdog.defaultHardLimit
    private(set) var stale = false
    private(set) var lost = false
    private var maxQuiet: TimeInterval = 0

    /// `rxAge`: seconds since the last inbound byte. `pingsAnswered`: answered this session.
    /// `unansweredSinceRx`: head-unit pings sent after the last inbound byte, still unanswered.
    mutating func poll(rxAge: TimeInterval, pingsAnswered: Int, unansweredSinceRx: Int) -> Event {
        guard !lost else { return .none }
        if rxAge >= hardLimit {
            lost = true
            return .lost(reason: "no inbound bytes for \(String(format: "%.1f", rxAge)) s (limit \(String(format: "%.0f", hardLimit)) s)")
        }
        if pingsAnswered > 0, rxAge >= pingLostAfter, unansweredSinceRx >= Self.minUnansweredPings {
            lost = true
            return .lost(reason: "\(unansweredSinceRx) head-unit pings unanswered and no inbound bytes for "
                         + "\(String(format: "%.1f", rxAge)) s")
        }
        if rxAge >= staleAfter {
            maxQuiet = max(maxQuiet, rxAge)
            if !stale { stale = true; return .stale(quietFor: rxAge) }
            return .none
        }
        if stale {
            stale = false
            let q = maxQuiet
            maxQuiet = 0
            return .resumed(quietFor: q)
        }
        return .none
    }
}
