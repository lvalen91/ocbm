// LocationFeed.swift — iAP2 LocationInformation (0xFFFA / 0xFFFB / 0xFFFC) on the host side.
//
// Foundation-only (compiled by tests/run_tests.sh). Plan item L10. Contract:
// docs/carplay/05_METADATA_AND_CONTROLS.md §5.9.
//   box -> host  CH_METADATA META_JSON `iapStart` / `iapStop` / `iapTxResult`
//   host -> box  CH_IAP_TX `[0xFFFB u16 BE][TLV body]`, one NMEA sentence per message
//
// Contents:
//   IapFeedRecord        one parsed iapStart / iapStop / iapTxResult record
//   LocationFeed         state machine: idle <-> subscribed, per-sentence rate limit, fix freshness, counters
//   LocationFeedService  lock-guarded shared instance: source, timer, sender, `get gps` snapshot
//
// Sending needs all of: the "Provide GPS to the phone" setting saved on (default off), the feed
// enable on (`gps on|off`), a device Start received, a sentence both declared by the setting and
// requested by the device, and a fix no older than `LocationFeed.maxFixAge`.

import Foundation

// MARK: - Records

enum IapFeedRecord: Equatable, Sendable {
    /// `{"kind":"iapStart","id":n,"feed":"…","selectors":[…],"intervalMinMs":{"<param id>":ms}}`
    case start(id: Int, feed: String, selectors: [Int], intervalMinMs: [Int: Int])
    /// `{"kind":"iapStop","id":n,"feed":"…"}`
    case stop(id: Int, feed: String)
    /// `{"kind":"iapTxResult","id":n,"ok":bool,"why":"<token>"}`
    case txResult(id: Int, ok: Bool, why: String)
    /// `{"kind":"iapIdentified","arm":"usb"|"tunnel","sent":[ids]}` — the device accepted this
    /// link's Identify; `sent` = its param-6 ids (what CH_IAP_TX may carry). `id` is 0x1D02.
    case identified(arm: String, sent: [Int])

    static let kinds: Set<String> = ["iapStart", "iapStop", "iapTxResult", "iapIdentified"]

    private static func integer(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue == Double(n.intValue) else { return nil }
        return n.intValue
    }

    /// nil unless `kind` is one of `kinds` and the record carries a message id 0…0xFFFF.
    static func parse(object: [String: Any]) -> IapFeedRecord? {
        if object["kind"] as? String == "iapIdentified" {
            guard let arm = object["arm"] as? String, let raw = object["sent"] as? [Any] else { return nil }
            let sent = raw.compactMap { integer($0) }.filter { (0...0xFFFF).contains($0) }
            guard sent.count == raw.count else { return nil }
            return .identified(arm: arm, sent: sent)
        }
        guard let kind = object["kind"] as? String, kinds.contains(kind),
              let id = integer(object["id"]), (0...0xFFFF).contains(id) else { return nil }
        let feed = object["feed"] as? String ?? ""
        switch kind {
        case "iapStart":
            let selectors = (object["selectors"] as? [Any] ?? []).compactMap { integer($0) }
            var intervals: [Int: Int] = [:]
            for (k, v) in object["intervalMinMs"] as? [String: Any] ?? [:] {
                if let param = Int(k), let ms = integer(v), ms >= 0 { intervals[param] = ms }
            }
            return .start(id: id, feed: feed, selectors: selectors.sorted(), intervalMinMs: intervals)
        case "iapStop":
            return .stop(id: id, feed: feed)
        default:
            guard let ok = object["ok"] as? Bool else { return nil }
            return .txResult(id: id, ok: ok, why: object["why"] as? String ?? "")
        }
    }

    static func parse(json: Data) -> IapFeedRecord? {
        guard let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
        return parse(object: obj)
    }
}

// MARK: - State machine

struct LocationFeed: Sendable {
    /// Applied to a sentence the device gave no minimum interval for.
    static let defaultIntervalMs = 1000
    /// Lower bound of any per-sentence interval.
    static let floorIntervalMs = 250
    /// A fix older than this by its own `time` is not sent.
    static let maxFixAge: TimeInterval = 3
    /// `iapTxResult.why` tokens after which the box holds no Start for this link.
    static let terminalRefusals: Set<String> = ["not_started", "not_declared", "no_link", "no_carplay_session"]

    enum Sentence: String, Sendable, CaseIterable {
        case gga, rmc

        /// 0xFFFA presence selector (`tools/i2mspec_dump.py --message 0xFFFA --text`).
        var selector: Int { self == .gga ? 1 : 2 }
        /// 0xFFFA minimum-interval parameter (ms, u32).
        var intervalParam: Int { self == .gga ? 32769 : 32770 }

        func text(_ fix: GPSFix) -> String { self == .gga ? NMEA.gga(fix) : NMEA.rmc(fix) }

        /// Known names in canonical order, unknown and duplicate names dropped.
        static func resolve(_ names: [String]) -> [Sentence] {
            let wanted = Set(names.map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
            return allCases.filter { wanted.contains($0.rawValue) }
        }
    }

    struct Subscription: Equatable, Sendable {
        /// Presence selectors the device sent (0xFFFA params 1-7), ascending.
        var selectors: [Int]
        /// Minimum intervals the device sent, keyed by parameter id (32768-32775).
        var intervalMinMs: [Int: Int]

        var requested: [Sentence] { Sentence.allCases.filter { selectors.contains($0.selector) } }

        /// The interval this host applies: the device's minimum, 1000 ms when absent, never under 250 ms.
        func intervalMs(_ s: Sentence) -> Int {
            max(LocationFeed.floorIntervalMs, intervalMinMs[s.intervalParam] ?? LocationFeed.defaultIntervalMs)
        }
    }

    enum State: Equatable, Sendable {
        case idle
        case subscribed(Subscription)
    }

    enum IdleCause: String, Sendable {
        case stop, sessionTeardown, sessionChanged, phoneAbsent, linkDown, projectionChanged, boxRefused
    }

    private(set) var state: State = .idle
    /// The saved "Provide GPS to the phone" setting.
    var settingEnabled = false
    /// Sentences the saved setting declares.
    var declared: [Sentence] = []
    /// `gps on|off`.
    var feedEnabled = true

    /// Sentences handed to the sender (written to the pipe).
    private(set) var sent = 0
    /// `iapTxResult` ok / not ok for 0xFFFB.
    private(set) var ok = 0
    private(set) var fail = 0
    /// Bulk writes that failed or were dropped before the pipe.
    private(set) var writeFailed = 0
    /// Due slots skipped because the fix was older than `maxFixAge`.
    private(set) var staleRefused = 0
    /// Due slots skipped because the source had no fix.
    private(set) var noFix = 0
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var lastSentence: String?
    private(set) var lastFailWhy: String?
    private(set) var lastIdleCause: IdleCause?
    private var lastSlotMs: [Sentence: UInt64] = [:]

    var subscription: Subscription? {
        if case let .subscribed(s) = state { return s }
        return nil
    }

    var isSubscribed: Bool { subscription != nil }

    /// Sentences both requested by the device and declared by the setting.
    var served: [Sentence] {
        guard let sub = subscription else { return [] }
        return sub.requested.filter { declared.contains($0) }
    }

    /// Whether `poll` can return anything.
    var isActive: Bool { settingEnabled && feedEnabled && !served.isEmpty }

    /// Apply a box record. Records for other message ids are ignored.
    mutating func apply(_ r: IapFeedRecord) {
        switch r {
        case let .start(id, _, selectors, intervals):
            guard id == Int(IAP2Encode.msgStartLocationInformation) else { return }
            starts += 1
            lastSlotMs.removeAll()
            lastIdleCause = nil
            state = .subscribed(Subscription(selectors: selectors.sorted(), intervalMinMs: intervals))
        case let .stop(id, _):
            guard id == Int(IAP2Encode.msgStopLocationInformation) else { return }
            stops += 1
            goIdle(.stop)
        case .identified:
            return
        case let .txResult(id, good, why):
            guard id == Int(IAP2Encode.msgLocationInformation) else { return }
            if good {
                ok += 1
            } else {
                fail += 1
                lastFailWhy = why
                if Self.terminalRefusals.contains(why) { goIdle(.boxRefused) }
            }
        }
    }

    /// Session end, phone absent, link loss, projection change: back to idle. No-op when idle.
    mutating func reset(_ cause: IdleCause) { goIdle(cause) }

    private mutating func goIdle(_ cause: IdleCause) {
        guard isSubscribed else { return }
        state = .idle
        lastSlotMs.removeAll()
        lastIdleCause = cause
    }

    /// The sentences to send now. `nowMs` is a monotonic clock, `now` the wall clock compared with
    /// `fix.time`. A sentence is due when its interval has elapsed since its previous slot; a due
    /// slot is consumed whether or not a usable fix exists (no fix / stale fix are counted once per
    /// slot and nothing is returned).
    mutating func poll(nowMs: UInt64, fix: GPSFix?, now: Date) -> [Sentence] {
        guard settingEnabled, feedEnabled, let sub = subscription else { return [] }
        let due = served.filter { s in
            guard let last = lastSlotMs[s] else { return true }
            return nowMs < last || nowMs - last >= UInt64(sub.intervalMs(s))
        }
        guard !due.isEmpty else { return [] }
        for s in due { lastSlotMs[s] = nowMs }
        guard let fix, fix.isValid else {
            noFix += 1
            return []
        }
        guard now.timeIntervalSince(fix.time) <= Self.maxFixAge else {
            staleRefused += 1
            return []
        }
        return due
    }

    /// The sender's outcome for one sentence.
    mutating func noteWrite(_ text: String, written: Bool) {
        if written {
            sent += 1
            lastSentence = text
        } else {
            writeFailed += 1
        }
    }

    mutating func clearCounters() {
        sent = 0; ok = 0; fail = 0; writeFailed = 0; staleRefused = 0; noFix = 0; starts = 0; stops = 0
        lastSentence = nil; lastFailWhy = nil
    }
}

// MARK: - Service

final class LocationFeedService: @unchecked Sendable {
    static let shared = LocationFeedService()

    /// `(msg id, TLV body, completion(written))`. Set by the app to `OCBMClient.sendIap`.
    typealias Sender = @Sendable (UInt16, [UInt8], @escaping @Sendable (Bool) -> Void) -> Void

    static let didChange = Notification.Name("LocationFeedService.didChange")
    /// Timer period while subscribed; well under `LocationFeed.floorIntervalMs`.
    static let tickMs = 50

    private let lock = NSLock()
    private var feed = LocationFeed()
    private var source: LocationSource?
    private var sourceError: String?
    private var vehicle = VehicleState()
    private var sender: Sender?
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "carlink.locationfeed")
    /// false in tests that drive `tick` by hand.
    private let runsTimer: Bool

    init(runsTimer: Bool = true) { self.runsTimer = runsTimer }

    // MARK: Inputs

    func attach(sender: @escaping Sender) {
        lock.lock(); self.sender = sender; lock.unlock()
    }

    /// The OCBM link ended.
    func detach() {
        lock.lock()
        sender = nil
        feed.reset(.linkDown)
        lock.unlock()
        changed()
    }

    /// The saved setting (`sentences` = names; unknown names dropped).
    func setSetting(enabled: Bool, sentences: [String]) {
        lock.lock()
        feed.settingEnabled = enabled
        feed.declared = enabled ? LocationFeed.Sentence.resolve(sentences) : []
        lock.unlock()
        changed()
    }

    func setFeedEnabled(_ on: Bool) {
        lock.lock(); feed.feedEnabled = on; lock.unlock()
        changed()
    }

    /// Replace the location source (nil = none). The previous source is stopped, the new one started.
    func setSource(_ s: LocationSource?, error: String? = nil) {
        lock.lock()
        let old = source
        source = s
        sourceError = error
        vehicle.fix = nil
        lock.unlock()
        old?.stop()
        s?.start()
        changed()
    }

    func apply(_ r: IapFeedRecord) {
        lock.lock(); feed.apply(r); lock.unlock()
        changed()
    }

    func reset(_ cause: LocationFeed.IdleCause) {
        lock.lock()
        let was = feed.isSubscribed
        feed.reset(cause)
        lock.unlock()
        if was { changed() }
    }

    func clearCounters() {
        lock.lock(); feed.clearCounters(); lock.unlock()
        changed()
    }

    // MARK: Tick

    /// One scheduling step: read the source, ask the state machine what is due, send it.
    /// Returns the sentences handed to the sender.
    @discardableResult
    func tick(nowMs: UInt64, now: Date) -> [String] {
        lock.lock()
        let src = source
        let active = feed.isSubscribed
        lock.unlock()
        guard active else { return [] }
        let fix = src?.currentFix(now: now)

        lock.lock()
        if let fix { vehicle.fix = fix }
        let due = feed.poll(nowMs: nowMs, fix: fix, now: now)
        let send = sender
        lock.unlock()
        guard let fix, !due.isEmpty else { return [] }

        var out: [String] = []
        for s in due {
            let text = s.text(fix)
            guard let body = IAP2Encode.locationInformation(sentences: [text]) else { continue }
            out.append(text)
            guard let send else {
                lock.lock(); feed.noteWrite(text, written: false); lock.unlock()
                continue
            }
            send(IAP2Encode.msgLocationInformation, body) { [weak self] written in
                guard let self else { return }
                self.lock.lock(); self.feed.noteWrite(text, written: written); self.lock.unlock()
            }
        }
        return out
    }

    private func changed() {
        syncTimer()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func syncTimer() {
        guard runsTimer else { return }
        lock.lock()
        let want = feed.isSubscribed
        if want, timer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(Self.tickMs), leeway: .milliseconds(5))
            t.setEventHandler { [weak self] in
                self?.tick(nowMs: DispatchTime.now().uptimeNanoseconds / 1_000_000, now: Date())
            }
            timer = t
            t.resume()
        } else if !want, let t = timer {
            t.cancel()
            timer = nil
        }
        lock.unlock()
    }

    // MARK: Outputs

    /// The active source's fix at `now`, read without touching the iAP2 feed state. `feedEnabled` is
    /// `gps on|off`. Used by the Android Auto location sensor (AASession).
    struct Reading: Sendable {
        var fix: GPSFix?
        var kind: LocationSourceKind?
        var feedEnabled: Bool
    }

    func reading(now: Date = Date()) -> Reading {
        lock.lock()
        let src = source
        let on = feed.feedEnabled
        lock.unlock()
        let fix = src?.currentFix(now: now)
        if let fix { lock.lock(); vehicle.fix = fix; lock.unlock() }
        return Reading(fix: fix, kind: src?.kind, feedEnabled: on)
    }

    struct Snapshot: Sendable {
        var feed: LocationFeed
        var sourceKind: LocationSourceKind?
        var sourceSummary: String
        var sourceStatus: String
        var sourceError: String?
        var fix: GPSFix?
        var vehicle: VehicleState
    }

    /// `pollSource`: also read the source's current fix (the Vehicle Data window's live fix).
    func snapshot(pollSource: Bool = false, now: Date = Date()) -> Snapshot {
        lock.lock()
        let src = source
        lock.unlock()
        let live = pollSource ? src?.currentFix(now: now) : nil
        let status = src?.status ?? ""
        lock.lock()
        if let live { vehicle.fix = live }
        let snap = Snapshot(feed: feed, sourceKind: src?.kind, sourceSummary: src?.summary ?? "none",
                            sourceStatus: status, sourceError: sourceError, fix: vehicle.fix, vehicle: vehicle)
        lock.unlock()
        return snap
    }

    /// `get gps`.
    func json(now: Date = Date()) -> [String: Any] {
        let s = snapshot(pollSource: true, now: now)
        let f = s.feed
        var intervals: [String: Any] = [:]
        var requested: [String: Any] = [:]
        if let sub = f.subscription {
            for x in sub.requested { intervals[x.rawValue] = sub.intervalMs(x) }
            for (k, v) in sub.intervalMinMs { requested[String(k)] = v }
        }
        var out: [String: Any] = [
            "setting": f.settingEnabled,
            "sentences": f.declared.map(\.rawValue),
            "feedEnabled": f.feedEnabled,
            "source": s.sourceSummary,
            "sourceStatus": s.sourceStatus,
            "sourceError": s.sourceError.map { $0 as Any } ?? NSNull(),
            "simulated": true,
            "subscribed": f.isSubscribed,
            "selectors": f.subscription?.selectors ?? [],
            "serving": f.served.map(\.rawValue),
            "intervals": intervals,
            "intervalMinMs": requested,
            "sent": f.sent,
            "ok": f.ok,
            "fail": f.fail,
            "writeFailed": f.writeFailed,
            "staleRefused": f.staleRefused,
            "noFix": f.noFix,
            "starts": f.starts,
            "stops": f.stops,
            "lastSentence": f.lastSentence.map { $0.trimmingCharacters(in: .newlines) as Any } ?? NSNull(),
            "lastFailWhy": f.lastFailWhy.map { $0 as Any } ?? NSNull(),
            "lastIdleCause": f.lastIdleCause.map { $0.rawValue as Any } ?? NSNull(),
        ]
        if let fix = s.fix {
            var d: [String: Any] = [
                "lat": fix.latitude, "lon": fix.longitude,
                "ageMs": Int((now.timeIntervalSince(fix.time) * 1000).rounded()),
            ]
            if let v = fix.speedMps { d["speedMps"] = v }
            if let v = fix.headingDeg { d["headingDeg"] = v }
            if let v = fix.altitudeM { d["altitudeM"] = v }
            out["fix"] = d
        } else {
            out["fix"] = NSNull()
        }
        return out
    }
}
