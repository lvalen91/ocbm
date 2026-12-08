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

    var isLocalIntent: Bool {
        switch self {
        case .appQuit, .boxModeChange, .boxReboot, .androidAutoDisabled, .userAction, .superseded: return true
        case .remoteByebye, .decryptFailure, .transportClosed, .handshakeFailure: return false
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

    static func touchTimestamp(sessionStart: Date, now: Date) -> UInt64 {
        UInt64(max(0, now.timeIntervalSince(sessionStart)) * 1_000_000_000)
    }
    static func keyTimestamp(now: Date) -> UInt64 { UInt64(max(0, now.timeIntervalSince1970) * 1_000_000) }

    var timestamp: UInt64 {
        switch self {
        case .touch(_, _, _, let t), .key(_, _, let t), .scroll(_, let t): return t
        }
    }

    var isTouchDown: Bool {
        if case .touch(_, _, let action, _) = self { return action == AAWire.inputActionDown }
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
