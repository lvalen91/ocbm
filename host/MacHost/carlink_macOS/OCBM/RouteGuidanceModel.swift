// RouteGuidanceModel.swift — CarPlay route guidance (iAP2 0x5201 / 0x5202) as a pure state model.
//
// Foundation-only (compiled by tests/run_tests.sh). Input: the box's `routeGuidance` and `maneuver`
// JSON records on CH_METADATA (crates/vendor/iap2-core/src/metadata.rs). Output: the maneuver
// window, the current selection and a turn card.
//
// Record keys used:
//   routeGuidance  routeGuidanceState, currentManeuverList (array; present-and-empty = no current
//                  maneuver; key absent = unchanged), currentManeuverIndex (boxes without the list
//                  key), maneuverTotalCount, destinationName, currentRoadName, timeRemainingSec,
//                  distanceRemainingM/Text/Units, distanceToManeuverText/Units
//   maneuver       index, description, maneuverType, afterManeuverRoadName, distanceText,
//                  distanceUnits, exitInfo
//
// Message order observed in box logs of 2026-12-08 (wireless CarPlay, Apple Maps):
//   state 0 -> [0x5202 burst] -> state 1 with current list   (route start; bursts precede state 1)
//   state 0 -> state 3 -> [0x5202 burst 0..n-1] -> state 1   (route replaced on the phone)
//   maneuver bursts are split and can start above index 0; totals of 22..82 maneuvers were seen;
//   the current index is not monotonic (18 -> 54 -> 20 with total 55).

import Foundation

struct RouteGuidanceModel: Equatable, Sendable {
    /// iAP2 `RouteGuidanceState` (0x5201 param 1).
    enum Phase: Int, Sendable {
        case noRoute = 0, routeSet = 1, arrived = 2, loading = 3, locating = 4, rerouting = 5, proceedToRoute = 6

        var label: String {
            switch self {
            case .noRoute: return "No route"
            case .routeSet: return "Route set"
            case .arrived: return "Arrived"
            case .loading: return "Loading route"
            case .locating: return "Locating"
            case .rerouting: return "Rerouting"
            case .proceedToRoute: return "Proceed to the route"
            }
        }
    }

    /// One 0x5202 record.
    struct Maneuver: Equatable, Sendable {
        var description: String?
        var afterRoadName: String?
        var distanceText: String?
        var distanceUnits: Int?
        var exitInfo: String?
        var maneuverType: Int?

        var distanceDisplay: String? {
            guard let d = distanceText, !d.isEmpty else { return nil }
            return d + RouteGuidanceModel.unitSuffix(distanceUnits)
        }
    }

    /// One parsed `routeGuidance` record. nil = key absent.
    struct Update: Equatable, Sendable {
        var state: Int?
        /// nil = param 13 absent (selection unchanged); `[]` = present and empty (no current maneuver).
        var currentList: [Int]?
        var totalCount: Int?
        var destinationName: String?, currentRoadName: String?
        var timeRemainingSec: Int?, distanceRemainingM: Int?
        var distanceRemainingText: String?, distanceRemainingUnits: Int?
        var distanceToManeuverText: String?, distanceToManeuverUnits: Int?

        init() {}

        init(object o: [String: Any]) {
            func str(_ k: String) -> String? { o[k] as? String }
            func int(_ k: String) -> Int? { RouteGuidanceModel.integer(o[k]) }
            state = int("routeGuidanceState")
            if let list = o["currentManeuverList"] as? [Any] {
                currentList = list.compactMap { RouteGuidanceModel.integer($0) }
            } else if let i = int("currentManeuverIndex") {
                currentList = [i]
            }
            totalCount = int("maneuverTotalCount")
            destinationName = str("destinationName")
            currentRoadName = str("currentRoadName")
            timeRemainingSec = int("timeRemainingSec")
            distanceRemainingM = int("distanceRemainingM")
            distanceRemainingText = str("distanceRemainingText")
            distanceRemainingUnits = int("distanceRemainingUnits")
            distanceToManeuverText = str("distanceToManeuverText")
            distanceToManeuverUnits = int("distanceToManeuverUnits")
        }
    }

    /// The compact presentation of the current guidance state.
    struct TurnCard: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            /// A current maneuver is selected and its record is held.
            case turn
            /// Guidance is active and no maneuver can be shown; `headline` says why.
            case status
            case arrived
        }
        var kind: Kind
        var headline: String
        var distance: String?
        var afterRoad: String?
        var exitInfo: String?
        /// Maneuver index shown (`.turn` only).
        var index: Int?
        /// iAP2 `ManeuverType` of the shown maneuver (`.turn` only).
        var maneuverType: Int?
    }

    /// Upper bound of held maneuver records. The wire index is a uint16.
    static let maxManeuvers = 1024
    static let maxIndex = 0xFFFF
    /// A 0x5201 is expected about once a second while a route is active (box comment at
    /// `route_guidance`); the interval after which `isStale` reports true.
    static let staleAfter: TimeInterval = 15
    /// How long a `NoRouteSet(0)` received while a route is held waits before it clears. Box logs
    /// of 2026-12-08: state 0 is followed by Loading(3)/RouteSet(1) within about 0.25 s when the
    /// phone re-sends a route (reconnect, route replaced). A state 0 after Arrived(2), or with
    /// nothing held, applies at once.
    static let endHold: TimeInterval = 1.0

    /// Last `routeGuidanceState` received; nil before the first one. Values outside `Phase` are kept.
    private(set) var rawState: Int?
    private(set) var maneuvers: [Int: Maneuver] = [:]
    /// Last param-13 list; empty when none was received or it was empty.
    private(set) var currentList: [Int] = []
    /// False until a param-13 list (or the single-index key) has been received for this route.
    private(set) var currentListSeen = false
    private(set) var totalCount: Int?
    private(set) var destinationName: String?
    private(set) var currentRoadName: String?
    private(set) var timeRemainingSec: Int?
    private(set) var distanceRemainingM: Int?
    private(set) var distanceRemainingText: String?
    private(set) var distanceRemainingUnits: Int?
    private(set) var distanceToManeuverText: String?
    private(set) var distanceToManeuverUnits: Int?
    /// Time of the last `routeGuidance` record applied.
    private(set) var lastUpdate: Date?
    /// Time a held `NoRouteSet(0)` was received; nil when none is pending (`endHold`).
    private(set) var pendingEndSince: Date?
    /// Maneuver records dropped: index out of range, or at/above `maneuverTotalCount`.
    private(set) var rejectedManeuvers = 0
    /// Maneuver records removed to hold `maxManeuvers`.
    private(set) var evictedManeuvers = 0

    var phase: Phase? { rawState.flatMap(Phase.init(rawValue:)) }
    var currentIndex: Int? { currentList.first }
    /// The record of the current index. nil when no index is selected or its record is not held;
    /// no other maneuver is substituted.
    var currentManeuver: Maneuver? { currentIndex.flatMap { maneuvers[$0] } }

    /// Nothing received, or the route ended.
    var isEmpty: Bool {
        (rawState == nil || rawState == Phase.noRoute.rawValue) && maneuvers.isEmpty && destinationName == nil
            && currentRoadName == nil
    }

    var distanceToTurn: String? {
        if let t = distanceToManeuverText, !t.isEmpty { return t + Self.unitSuffix(distanceToManeuverUnits) }
        return currentManeuver?.distanceDisplay
    }

    /// True when a route is in progress and no `routeGuidance` record arrived for `staleAfter`.
    func isStale(now: Date) -> Bool {
        guard let last = lastUpdate, let p = phase, p != .noRoute, p != .arrived else { return false }
        return now.timeIntervalSince(last) > Self.staleAfter
    }

    // MARK: Input

    /// Apply one `routeGuidance` record. Returns one line per state/selection change (for the log).
    @discardableResult
    mutating func apply(_ u: Update, now: Date = Date()) -> [String] {
        var log = expire(now: now)
        let before = (state: rawState, index: currentIndex, seen: currentListSeen)
        if let s = u.state, s == Phase.noRoute.rawValue {
            // Route ended or none set. Maneuver records of a following route arrive after this
            // record and are stored while the state is still 0.
            if pendingEndSince != nil { return log }
            if !isEmpty, rawState != s, rawState != Phase.arrived.rawValue {
                pendingEndSince = now
                log.append("state \(Self.stateName(rawState)) -> NoRouteSet(0): held \(Self.endHold) s")
                return log
            }
            let from = rawState
            let had = !isEmpty
            self = RouteGuidanceModel()
            rawState = s
            lastUpdate = now
            if from != s || had { log.append("state \(Self.stateName(from)) -> NoRouteSet(0): cleared") }
            return log
        }
        if let since = pendingEndSince, u.state != nil {
            pendingEndSince = nil
            log.append(String(format: "held NoRouteSet(0) dropped after %.2f s: ", now.timeIntervalSince(since))
                       + "state \(Self.stateName(u.state)) followed")
        }

        lastUpdate = now
        if let s = u.state { rawState = s }
        if let v = u.destinationName { destinationName = v }
        if let v = u.currentRoadName { currentRoadName = v }
        if let v = u.timeRemainingSec { timeRemainingSec = v }
        if let v = u.distanceRemainingM { distanceRemainingM = v }
        if let v = u.distanceRemainingText { distanceRemainingText = v }
        if let v = u.distanceRemainingUnits { distanceRemainingUnits = v }
        if let v = u.distanceToManeuverText { distanceToManeuverText = v }
        if let v = u.distanceToManeuverUnits { distanceToManeuverUnits = v }
        if let n = u.totalCount, n >= 0 {
            totalCount = n
            // A replaced route with fewer maneuvers: records at/above the new count are void.
            let dropped = maneuvers.keys.filter { $0 >= n }
            for k in dropped { maneuvers.removeValue(forKey: k) }
            if !dropped.isEmpty { log.append("maneuverTotalCount \(n): dropped \(dropped.count) record(s) at/above it") }
        }
        if let list = u.currentList {
            currentList = list.filter { (0...Self.maxIndex).contains($0) }
            currentListSeen = true
        }

        if rawState == Phase.arrived.rawValue {
            // Arrival ends the turn sequence: no current maneuver, no remaining distance/time.
            currentList = []
            distanceToManeuverText = nil; distanceToManeuverUnits = nil
            timeRemainingSec = nil; distanceRemainingM = nil
            distanceRemainingText = nil; distanceRemainingUnits = nil
            if before.state != rawState {
                maneuvers.removeAll()
                totalCount = nil
            }
        }

        if before.state != rawState {
            log.append("state \(Self.stateName(before.state)) -> \(Self.stateName(rawState))")
        }
        if before.index != currentIndex || before.seen != currentListSeen {
            let held = currentIndex.map { maneuvers[$0] != nil ? "held" : "record not held" } ?? ""
            log.append("current maneuver \(before.index.map(String.init) ?? "none") -> "
                       + "\(currentIndex.map(String.init) ?? "none")\(held.isEmpty ? "" : " (\(held))")"
                       + (u.currentList?.isEmpty == true ? " (empty list)" : ""))
        }
        return log
    }

    /// Apply a held `NoRouteSet(0)` whose `endHold` has passed. Called by `apply` and by the
    /// owner's timer. Returns the transition line when it cleared.
    @discardableResult
    mutating func expire(now: Date = Date()) -> [String] {
        guard let since = pendingEndSince, now.timeIntervalSince(since) >= Self.endHold else { return [] }
        let from = rawState
        self = RouteGuidanceModel()
        rawState = Phase.noRoute.rawValue
        lastUpdate = since
        return ["state \(Self.stateName(from)) -> NoRouteSet(0): cleared (held \(Self.endHold) s)"]
    }

    /// One line for the app log: what the record carried (numbers and text lengths) and the
    /// resulting model state. Destination and road text are not included.
    func logLine(for u: Update) -> String {
        func opt(_ v: Int?) -> String { v.map(String.init) ?? "-" }
        let list = u.currentList.map { "[" + $0.map(String.init).joined(separator: ",") + "]" } ?? "-"
        let dtm = u.distanceToManeuverText.map { "\($0)\(Self.unitSuffix(u.distanceToManeuverUnits))" } ?? "-"
        let cardText: String
        switch card {
        case nil: cardText = "none"
        case let c?:
            switch c.kind {
            case .turn: cardText = "turn #\(opt(c.index))"
            case .status: cardText = "status '\(c.headline)'"
            case .arrived: cardText = "arrived"
            }
        }
        return "rx state=\(opt(u.state)) list=\(list) total=\(opt(u.totalCount)) toManeuver=\(dtm) "
            + "timeLeft=\(opt(u.timeRemainingSec)) destB=\(opt(u.destinationName?.utf8.count)) | "
            + "model state=\(Self.stateName(rawState)) current=\(opt(currentIndex)) held=\(maneuvers.count)"
            + "\(pendingEndSince == nil ? "" : " endPending") card=\(cardText)"
    }

    /// Apply one `maneuver` record: the record at `index` is replaced.
    /// Returns false when the record was not stored.
    @discardableResult
    mutating func apply(maneuver m: Maneuver, index: Int, now: Date = Date()) -> Bool {
        expire(now: now)
        guard (0...Self.maxIndex).contains(index) else { rejectedManeuvers += 1; return false }
        maneuvers[index] = m
        guard maneuvers.count > Self.maxManeuvers else { return true }
        // Over the bound: remove the lowest index behind the current one, else the highest index.
        // An index in the current list is never removed.
        let keep = Set(currentList)
        let candidates = maneuvers.keys.filter { !keep.contains($0) }
        let victim = currentIndex.flatMap { cur in candidates.filter { $0 < cur }.min() } ?? candidates.max()
        guard let victim else { return true }
        maneuvers.removeValue(forKey: victim)
        evictedManeuvers += 1
        return victim != index
    }

    /// Parse one `maneuver` record. nil without an integer `index`.
    static func parseManeuver(object o: [String: Any]) -> (index: Int, maneuver: Maneuver)? {
        guard let idx = integer(o["index"]) else { return nil }
        return (idx, Maneuver(description: o["description"] as? String,
                              afterRoadName: o["afterManeuverRoadName"] as? String,
                              distanceText: o["distanceText"] as? String,
                              distanceUnits: integer(o["distanceUnits"]),
                              exitInfo: o["exitInfo"] as? String,
                              maneuverType: integer(o["maneuverType"])))
    }

    // MARK: Output

    /// nil when there is nothing to present (no route, or nothing received).
    var card: TurnCard? {
        guard let s = rawState else {
            // No state record yet: maneuvers alone do not say a route is active.
            return nil
        }
        switch Phase(rawValue: s) {
        case .noRoute?:
            return nil
        case .arrived?:
            return TurnCard(kind: .arrived, headline: Phase.arrived.label, afterRoad: destinationName)
        case .loading?, .locating?, .rerouting?:
            return TurnCard(kind: .status, headline: Phase(rawValue: s)!.label)
        case .routeSet?, .proceedToRoute?, nil:
            if let i = currentIndex, let m = maneuvers[i] {
                return TurnCard(kind: .turn, headline: m.description.flatMap { $0.isEmpty ? nil : $0 } ?? "Maneuver #\(i)",
                                distance: distanceToTurn, afterRoad: m.afterRoadName, exitInfo: m.exitInfo,
                                index: i, maneuverType: m.maneuverType)
            }
            if s == Phase.proceedToRoute.rawValue {
                return TurnCard(kind: .status, headline: Phase.proceedToRoute.label)
            }
            if let i = currentIndex {
                return TurnCard(kind: .status, headline: "Maneuver #\(i) not received")
            }
            return TurnCard(kind: .status, headline: currentListSeen ? "No current maneuver" : "Route set")
        }
    }

    // MARK: Helpers

    /// Apple's DistanceUnit enum (0x5201 params 9/12, 0x5202 param 7). The display strings are shown
    /// verbatim in these units.
    static func unitSuffix(_ v: Int?) -> String {
        switch v {
        case 0: return " km"
        case 1: return " mi"
        case 2: return " m"
        case 3: return " yd"
        case 4: return " ft"
        default: return ""
        }
    }

    static func stateName(_ s: Int?) -> String {
        guard let s else { return "none" }
        switch Phase(rawValue: s) {
        case .noRoute?: return "NoRouteSet(0)"
        case .routeSet?: return "RouteSet(1)"
        case .arrived?: return "Arrived(2)"
        case .loading?: return "Loading(3)"
        case .locating?: return "Locating(4)"
        case .rerouting?: return "Rerouting(5)"
        case .proceedToRoute?: return "ProceedToRoute(6)"
        case nil: return "Unknown(\(s))"
        }
    }

    /// SF Symbol for an iAP2 `ManeuverType` (enum in crates/vendor/metadata/src/types.rs). Types
    /// without an entry return nil.
    static func symbol(forManeuverType t: Int?) -> String? {
        switch t {
        case 1, 20, 47, 49: return "arrow.turn.up.left"
        case 2, 21, 48, 50: return "arrow.turn.up.right"
        case 0, 3, 5: return "arrow.up"
        case 4, 18, 26: return "arrow.uturn.left"
        case 13, 22, 52: return "arrow.up.left"
        case 14, 23, 53: return "arrow.up.right"
        case 10, 12, 24, 25, 27: return "mappin.and.ellipse"
        case 11: return "location.north.line"
        case 6, 7, 19: return "arrow.triangle.2.circlepath"
        case .some(28...46): return "arrow.triangle.2.circlepath"
        case 8, 9, 51: return "arrow.triangle.branch"
        case 15, 16, 17: return "ferry"
        default: return nil
        }
    }

    /// A JSON number as Int; JSON booleans and non-integral numbers are not integers.
    static func integer(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue == Double(n.intValue) else { return nil }
        return n.intValue
    }
}
