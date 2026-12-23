// PhonesModel.swift — known/connected phones and the phone-session counter (plan L12 stage 1).
//
// Foundation-only (compiled by tests/run_tests.sh). Inputs:
//   MGMT_INFO `devices`      bonded BR/EDR addresses (CH_MGMT)
//   CT_PHONE_IDENT           identity of the phone in session; `deviceID` is its BR/EDR address
//   `sessionState` records   box phone-session number and events (SessionState.swift)
//
// The box has no verb that selects a phone: a phone that connects takes the session. The model
// therefore reports sessions and replacements; it does not command a switch.

import Foundation

struct PhonesModel: Equatable, Sendable {
    struct Phone: Equatable, Identifiable, Sendable {
        /// Normalised address (upper case); the identity key.
        let id: String
        var name: String?
        var model: String?
        var os: String?
        var bonded = false
        var connected = false
        var lastSeen: Date?
        /// Phone sessions attributed to this phone since the app's model was created.
        var sessions = 0
    }

    struct SessionEntry: Equatable, Identifiable, Sendable {
        enum End: String, Equatable, Sendable {
            case teardown
            /// A record of another session arrived and no teardown of this one had been seen.
            case replaced
            /// The OCBM link ended.
            case linkLost
        }
        /// Position in this app run (1-based); `boxSession` restarts with the box daemon.
        let id: Int
        let boxSession: Int
        let started: Date
        var ended: Date?
        var end: End?
        var phoneId: String?
        var phoneName: String?
    }

    static let maxHistory = 50

    private(set) var known: [String: Phone] = [:]
    private(set) var history: [SessionEntry] = []
    /// Phone sessions observed in this app run.
    private(set) var sessionsSeen = 0
    /// Box session number in use; nil before the first record and after `linkReset`.
    private(set) var boxSession: Int?
    private(set) var sessionActive = false
    /// Records ignored because they belonged to an earlier session.
    private(set) var staleRecords = 0
    /// Last replacement / phone-change notice; nil when none occurred on this link.
    private(set) var notice: String?
    private(set) var connectedId: String?

    /// Names by address from earlier app runs (persisted by the owner of the model).
    init(knownNames: [String: String] = [:]) {
        for (mac, name) in knownNames {
            let id = Self.normalise(mac)
            guard !id.isEmpty else { continue }
            known[id] = Phone(id: id, name: name)
        }
    }

    static func normalise(_ mac: String) -> String {
        mac.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    /// Address -> name, for persistence.
    var knownNames: [String: String] {
        known.reduce(into: [:]) { out, kv in if let n = kv.value.name, !n.isEmpty { out[kv.key] = n } }
    }

    /// Connected first, then bonded, then by name/address.
    var phones: [Phone] {
        known.values.sorted {
            if $0.connected != $1.connected { return $0.connected }
            if $0.bonded != $1.bonded { return $0.bonded }
            return ($0.name ?? $0.id) < ($1.name ?? $1.id)
        }
    }

    var connected: Phone? { connectedId.flatMap { known[$0] } }

    // MARK: Input

    /// MGMT_INFO `devices`: the complete bonded list.
    mutating func setBonded(_ macs: [String]) {
        let ids = Set(macs.map(Self.normalise).filter { !$0.isEmpty })
        for id in ids {
            var p = known[id] ?? Phone(id: id)
            p.bonded = true
            known[id] = p
        }
        for id in known.keys where !ids.contains(id) { known[id]?.bonded = false }
    }

    /// CT_PHONE_IDENT. nil = cleared.
    mutating func setIdent(_ ident: PhoneIdent?, now: Date = Date()) {
        guard let ident else {
            if let id = connectedId { known[id]?.connected = false }
            connectedId = nil
            return
        }
        let id = Self.normalise(ident.deviceID)
        guard !id.isEmpty else { return }
        if let prev = connectedId, prev != id {
            known[prev]?.connected = false
            // The session in progress was bound to the previous identity (its record preceded this
            // identity): rebind it.
            if sessionActive, let last = history.indices.last, history[last].phoneId == prev {
                history[last].phoneId = nil
                history[last].phoneName = nil
                if let n = known[prev]?.sessions, n > 0 { known[prev]?.sessions = n - 1 }
            }
            notice = "Phone changed: \(known[prev]?.name ?? prev) -> \(ident.name.isEmpty ? id : ident.name)"
        }
        var p = known[id] ?? Phone(id: id)
        if !ident.name.isEmpty { p.name = ident.name }
        if !ident.model.isEmpty { p.model = ident.model }
        let os = [ident.osName, ident.osVersion].filter { !$0.isEmpty }.joined(separator: " ")
        if !os.isEmpty { p.os = os }
        p.connected = true
        p.lastSeen = now
        known[id] = p
        connectedId = id
        attributeSession()
    }

    /// One `sessionState` record.
    mutating func apply(_ r: SessionStateRecord, now: Date = Date()) {
        guard let event = r.event else { return }
        let sameNumber = boxSession == r.session
        if !sameNumber || !sessionActive {
            // Another session number, or the same number again after a teardown (the box counter
            // restarts with its daemon): only an opening event starts a session.
            guard event.opensSession else {
                if !sameNumber, boxSession != nil { staleRecords += 1 }
                return
            }
            if sessionActive, let last = history.indices.last {
                history[last].ended = now
                history[last].end = .replaced
                notice = "Session \(r.session) replaced session \(history[last].boxSession) without teardown"
            }
            boxSession = r.session
            sessionActive = true
            sessionsSeen += 1
            history.append(SessionEntry(id: sessionsSeen, boxSession: r.session, started: now))
            if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }
            attributeSession()
            return
        }
        if event == .teardown, let last = history.indices.last {
            history[last].ended = now
            history[last].end = .teardown
            sessionActive = false
        }
    }

    /// The OCBM link ended: no phone is connected; the session in progress is closed.
    mutating func linkReset(now: Date = Date()) {
        if sessionActive, let last = history.indices.last {
            history[last].ended = now
            history[last].end = .linkLost
        }
        sessionActive = false
        boxSession = nil
        if let id = connectedId { known[id]?.connected = false }
        connectedId = nil
        notice = nil
    }

    /// Remove a phone that is neither bonded nor connected from the list (after a forget).
    mutating func drop(_ mac: String) {
        let id = Self.normalise(mac)
        guard let p = known[id], !p.connected else { return }
        known.removeValue(forKey: id)
    }

    /// Bind the session in progress to the connected phone, once.
    private mutating func attributeSession() {
        guard sessionActive, let id = connectedId, let last = history.indices.last,
              history[last].phoneId == nil else { return }
        history[last].phoneId = id
        history[last].phoneName = known[id]?.name
        known[id]?.sessions += 1
    }
}
