// InputSequencing.swift — host->box input ordering rules, independent of the transport.
//
//   TouchSequencer      per-finger DOWN/MOVE/UP state for CH_INPUT touch (two contacts, the number
//                       the box's multi-touch HID descriptor holds); MOVE coalescing; release of
//                       every active contact.
//   KeyframeRequestGate rate limit for INPUT_KEYFRAME / INPUT_KEYFRAME_ALT that defers a request
//                       inside the window instead of discarding it, and retries a failed write.
//
// Foundation-only: compiled into the app and into tests/run_tests.sh.

import Foundation

/// Tracks which touch contacts the box has been told are down and emits only well-formed sequences:
/// DOWN, then MOVEs, then exactly one UP per contact.
///
/// Time is passed in (monotonic nanoseconds), so the type holds no clock.
struct TouchSequencer {

    struct Event: Equatable {
        var phase: UInt8      // OCBM.touchDown / touchMove / touchUp
        var x: UInt16         // 0...65535 across the video width
        var y: UInt16
        var finger: UInt8

        /// CH_INPUT payload: [inputTouch][phase][x u16 LE][y u16 LE][finger].
        var payload: [UInt8] {
            [OCBM.inputTouch, phase, UInt8(x & 0xFF), UInt8(x >> 8), UInt8(y & 0xFF), UInt8(y >> 8), finger]
        }
    }

    /// Contacts the box tracks (`CONTACTS` in box/carplayd: two slots).
    static let maxFingers = 2
    /// Minimum spacing of MOVE events per finger. Moves inside the window replace each other; the
    /// newest is emitted when the window closes.
    static let moveIntervalNs: UInt64 = 8_000_000

    private struct Finger {
        var down = false
        var x: UInt16 = 0
        var y: UInt16 = 0
        /// Time of the last MOVE emitted since DOWN; nil when none was.
        var lastMoveNs: UInt64?
        /// A MOVE held back by the interval (position is `x`/`y`).
        var movePending = false
    }

    private var fingers = [Finger](repeating: Finger(), count: TouchSequencer.maxFingers)

    /// Fingers currently down, ascending.
    var activeFingers: [UInt8] {
        fingers.indices.filter { fingers[$0].down }.map { UInt8($0) }
    }

    /// Offer one input event. Returns the events to write now, in order.
    ///   - DOWN on a finger already down is emitted as MOVE (the contact exists).
    ///   - MOVE or UP on a finger that is not down is discarded.
    ///   - A finger id at or above `maxFingers` is discarded.
    mutating func submit(phase: UInt8, x: UInt16, y: UInt16, finger: UInt8, nowNs: UInt64) -> [Event] {
        guard Int(finger) < Self.maxFingers else { return [] }
        let i = Int(finger)
        switch phase {
        case OCBM.touchDown where !fingers[i].down:
            fingers[i] = Finger(down: true, x: x, y: y)
            return [Event(phase: OCBM.touchDown, x: x, y: y, finger: finger)]
        case OCBM.touchDown, OCBM.touchMove:
            guard fingers[i].down else { return [] }
            fingers[i].x = x
            fingers[i].y = y
            if let last = fingers[i].lastMoveNs, nowNs &- last < Self.moveIntervalNs {
                fingers[i].movePending = true
                return []
            }
            fingers[i].lastMoveNs = nowNs
            fingers[i].movePending = false
            return [Event(phase: OCBM.touchMove, x: x, y: y, finger: finger)]
        case OCBM.touchUp:
            guard fingers[i].down else { return [] }
            // The UP carries the final position, so a held-back MOVE is superseded.
            fingers[i] = Finger()
            return [Event(phase: OCBM.touchUp, x: x, y: y, finger: finger)]
        default:
            return []
        }
    }

    /// Earliest time a held-back MOVE becomes due; nil when none is held.
    var nextDeadlineNs: UInt64? {
        fingers.compactMap { f -> UInt64? in
            guard f.down, f.movePending, let last = f.lastMoveNs else { return nil }
            return last &+ Self.moveIntervalNs
        }.min()
    }

    /// Emit every held-back MOVE whose interval has elapsed.
    mutating func flushDue(nowNs: UInt64) -> [Event] {
        var out: [Event] = []
        for i in fingers.indices where fingers[i].down && fingers[i].movePending {
            guard let last = fingers[i].lastMoveNs, nowNs &- last >= Self.moveIntervalNs else { continue }
            fingers[i].lastMoveNs = nowNs
            fingers[i].movePending = false
            out.append(Event(phase: OCBM.touchMove, x: fingers[i].x, y: fingers[i].y, finger: UInt8(i)))
        }
        return out
    }

    /// UP for every finger that is down, at its last position. Leaves no finger down.
    mutating func releaseAll() -> [Event] {
        var out: [Event] = []
        for i in fingers.indices where fingers[i].down {
            out.append(Event(phase: OCBM.touchUp, x: fingers[i].x, y: fingers[i].y, finger: UInt8(i)))
            fingers[i] = Finger()
        }
        return out
    }
}

/// Rate limit for keyframe requests on one video lane.
///
/// At most one request is written per `minIntervalNs`. A request inside the window is deferred to
/// the end of the window (one deferred request stands for any number of callers). The window is
/// stamped only by a write that succeeded; a failed write is retried after `retryIntervalNs`, at
/// most `maxRetries` times.
struct KeyframeRequestGate {
    static let minIntervalNs: UInt64 = 500_000_000
    static let retryIntervalNs: UInt64 = 100_000_000
    static let maxRetries = 4

    enum Decision: Equatable {
        /// Write the request now, then report the result with `sent(ok:nowNs:)`.
        case sendNow
        /// Arm a timer for `atNs`; when it fires call `due(nowNs:)`.
        case deferred(atNs: UInt64)
        /// A deferred request or a retry is already armed.
        case alreadyPending
    }

    private var lastSentNs: UInt64?
    private var notBeforeNs: UInt64 = 0
    private var failures = 0
    private(set) var pending = false

    mutating func request(nowNs: UInt64) -> Decision {
        if pending { return .alreadyPending }
        if let last = lastSentNs, nowNs &- last < Self.minIntervalNs {
            pending = true
            notBeforeNs = last &+ Self.minIntervalNs
            return .deferred(atNs: notBeforeNs)
        }
        return .sendNow
    }

    /// Timer fired: true when the pending request must be written now.
    func due(nowNs: UInt64) -> Bool { pending && nowNs >= notBeforeNs }

    /// Result of a write. Returns the time to retry at, or nil when no retry is owed.
    mutating func sent(ok: Bool, nowNs: UInt64) -> UInt64? {
        if ok {
            lastSentNs = nowNs
            pending = false
            failures = 0
            return nil
        }
        failures += 1
        guard failures <= Self.maxRetries else {
            pending = false
            failures = 0
            return nil
        }
        pending = true
        notBeforeNs = nowNs &+ Self.retryIntervalNs
        return notBeforeNs
    }

    /// Drop any pending request (link lost or unsubscribed). The window stamp is kept.
    mutating func cancelPending() {
        pending = false
        failures = 0
    }
}

extension OCBM {
    /// True when the pushed config tail (`subscribeConfig` bytes) arms the two-contact touch HID
    /// descriptor: a line `touchScreenSupportsMultiTouch: true`. Without it the box sends
    /// single-contact reports that carry no finger id, so two-finger input must not be sent.
    static func configArmsMultiTouch(_ config: [UInt8]) -> Bool {
        let key = Array("touchScreenSupportsMultiTouch:".utf8)
        for line in config.split(separator: 10) {
            let trimmed = line.drop { $0 == 0x20 || $0 == 0x09 }
            guard trimmed.starts(with: key) else { continue }
            let value = trimmed.dropFirst(key.count).filter { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }
            return value.elementsEqual("true".utf8)
        }
        return false
    }
}

// MARK: - Scripted gestures (ControlServer bench verbs)

/// Timed touch points of a scripted gesture. Pure; `ControlServer` schedules the steps and feeds
/// them to the same delegate entry points a trackpad gesture uses. Coordinates are normalised 0…1.
enum GestureScript {
    struct Point: Equatable, Sendable {
        var action: MultiTouchAction
        var x: Float32
        var y: Float32
        var id: UInt32
    }

    struct Step: Equatable, Sendable {
        /// Offset from the start of the gesture, ms.
        var atMs: Int
        var points: [Point]
    }

    enum GestureError: Error, Equatable {
        case usage(String)
    }

    /// Interval between MOVE steps, ms.
    static let stepMs = 16
    static let minDurationMs = 32
    static let maxDurationMs = 10_000
    /// Half the finger separation of `pinch` at scale 1.0, and of `scroll`, as a fraction of the width.
    static let pinchHalfSpan: Float32 = 0.10
    static let scrollHalfSpan: Float32 = 0.04
    static let scrollDurationMs = 300

    static let dragUsage = "ERR drag <x1> <y1> <x2> <y2> <ms> (positions 0-10000)"
    static let pinchUsage = "ERR pinch <cx> <cy> <scaleFrom> <scaleTo> <ms> (centre 0-10000; scales 0.1-4; needs multitouch)"
    static let scrollUsage = "ERR scroll <dx> <dy> [ms] (two-finger; deltas -10000..10000; needs multitouch)"

    private static func clamp(_ v: Float32) -> Float32 { min(1, max(0, v)) }

    /// DOWN at t=0, MOVE every `stepMs`, UP at the end. `track(f)` gives each finger's position
    /// for progress `f` in 0…1.
    private static func steps(ms: Int, track: (Float32) -> [(Float32, Float32)]) -> [Step] {
        let dur = min(maxDurationMs, max(minDurationMs, ms))
        let n = max(1, dur / stepMs)
        func points(_ action: MultiTouchAction, _ f: Float32) -> [Point] {
            track(f).enumerated().map { i, p in
                Point(action: action, x: clamp(p.0), y: clamp(p.1), id: UInt32(i))
            }
        }
        var out = [Step(atMs: 0, points: points(.down, 0))]
        for i in 1...n { out.append(Step(atMs: i * dur / n, points: points(.move, Float32(i) / Float32(n)))) }
        out.append(Step(atMs: dur, points: points(.up, 1)))
        return out
    }

    /// One finger from (x1,y1) to (x2,y2).
    static func drag(x1: Float32, y1: Float32, x2: Float32, y2: Float32, ms: Int) -> [Step] {
        steps(ms: ms) { f in [(x1 + (x2 - x1) * f, y1 + (y2 - y1) * f)] }
    }

    /// Two fingers on a horizontal line through (cx,cy); half separation = `pinchHalfSpan` × scale,
    /// moving from `scaleFrom` to `scaleTo`. nil when a scale is not in 0.1…4.
    static func pinch(cx: Float32, cy: Float32, scaleFrom: Float32, scaleTo: Float32, ms: Int) -> [Step]? {
        guard (0.1...4).contains(scaleFrom), (0.1...4).contains(scaleTo) else { return nil }
        return steps(ms: ms) { f in
            let half = pinchHalfSpan * (scaleFrom + (scaleTo - scaleFrom) * f)
            return [(cx - half, cy), (cx + half, cy)]
        }
    }

    /// Two fingers `scrollHalfSpan` either side of (cx,cy), both moved by (dx,dy).
    static func scroll(cx: Float32 = 0.5, cy: Float32 = 0.5, dx: Float32, dy: Float32,
                       ms: Int = scrollDurationMs) -> [Step] {
        steps(ms: ms) { f in
            [(cx - scrollHalfSpan + dx * f, cy + dy * f), (cx + scrollHalfSpan + dx * f, cy + dy * f)]
        }
    }

    /// Parse `drag` / `pinch` / `scroll` argument tokens (the verb removed). Positions and deltas
    /// are in the control server's 0…10000 space; scales are decimal.
    static func parse(verb: String, args: [String]) -> Result<[Step], GestureError> {
        func number(_ s: String, _ range: ClosedRange<Double>) -> Double? {
            guard let v = Double(s), v.isFinite, range.contains(v) else { return nil }
            return v
        }
        func unit(_ s: String) -> Float32? { number(s, 0...10000).map { Float32($0 / 10000) } }
        func delta(_ s: String) -> Float32? { number(s, -10000...10000).map { Float32($0 / 10000) } }
        func scale(_ s: String) -> Float32? { number(s, 0.1...4).map { Float32($0) } }
        func duration(_ s: String) -> Int? { Int(s).flatMap { $0 > 0 ? $0 : nil } }
        switch verb {
        case "drag":
            guard args.count == 5, let x1 = unit(args[0]), let y1 = unit(args[1]), let x2 = unit(args[2]),
                  let y2 = unit(args[3]), let ms = duration(args[4]) else { return .failure(.usage(dragUsage)) }
            return .success(drag(x1: x1, y1: y1, x2: x2, y2: y2, ms: ms))
        case "pinch":
            guard args.count == 5, let cx = unit(args[0]), let cy = unit(args[1]), let a = scale(args[2]),
                  let b = scale(args[3]), let ms = duration(args[4]),
                  let s = pinch(cx: cx, cy: cy, scaleFrom: a, scaleTo: b, ms: ms)
            else { return .failure(.usage(pinchUsage)) }
            return .success(s)
        case "scroll":
            guard args.count == 2 || args.count == 3, let dx = delta(args[0]), let dy = delta(args[1]),
                  let ms = args.count == 3 ? duration(args[2]) : scrollDurationMs
            else { return .failure(.usage(scrollUsage)) }
            return .success(scroll(dx: dx, dy: dy, ms: ms))
        default:
            return .failure(.usage("ERR unknown gesture '\(verb)'"))
        }
    }
}
