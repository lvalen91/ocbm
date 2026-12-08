// AudioBacklog.swift — playback bookkeeping and phone audio commands, independent of AVAudioEngine.
//
//   AudioBacklogLedger  queued-audio accounting per player node, with a restart generation per
//                       node so restarting one node does not invalidate the completions of others.
//   AudioPreroll        jitter cushion per stream class.
//   PhoneAudioCommand   duckAudio / unduckAudio / flushAudio / setVolume parsed from a forwarded
//                       `POST /command` plist.
//   MediaGainModel      media gain from the phone's duck/volume commands, with the local
//                       voice-activity duck as fallback.
//
// Foundation-only: compiled into the app and into tests/run_tests.sh.

import Foundation

/// Seconds of scheduled-but-unconsumed audio per node.
///
/// Every scheduled buffer carries the `Token` current for its node at schedule time. A completion
/// whose token is no longer current belongs to a buffer that was flushed by a restart, not played,
/// and is ignored. Tokens are per node: `restart(_:)` invalidates one node, `resetAll()` every node.
struct AudioBacklogLedger<ID: Hashable> {

    struct Token: Equatable {
        fileprivate var epoch: UInt64
        fileprivate var node: UInt64
    }

    struct Admission: Equatable {
        /// False when the node already holds `cap` seconds or more: the packet must be dropped.
        var admitted: Bool
        /// Token to hand to `consumed`.
        var token: Token
        /// Set when the packet arrived to a node that had been empty for `underrunMinNs`...
        /// `underrunMaxNs`: the output rendered silence mid-stream.
        var underrunDryNs: UInt64?
    }

    /// Below this an empty node is back-to-back scheduling, above `underrunMaxNs` an idle stream.
    static var underrunMinNs: UInt64 { 2_000_000 }
    static var underrunMaxNs: UInt64 { 300_000_000 }
    /// A remainder below this counts as drained (floating-point residue of add/subtract).
    static var drainedEpsilon: Double { 0.001 }

    private var queued: [ID: Double] = [:]
    private var emptySinceNs: [ID: UInt64] = [:]
    private var nodeGeneration: [ID: UInt64] = [:]
    private var epoch: UInt64 = 0
    /// Nodes past their pre-roll threshold (buffers schedule directly). Cleared when a node drains.
    private var primed: Set<ID> = []

    func queuedSeconds(_ id: ID) -> Double { queued[id] ?? 0 }
    func isPrimed(_ id: ID) -> Bool { primed.contains(id) }
    mutating func markPrimed(_ id: ID) { primed.insert(id) }

    func token(for id: ID) -> Token { Token(epoch: epoch, node: nodeGeneration[id] ?? 0) }

    mutating func admit(_ id: ID, seconds: Double, cap: Double, nowNs: UInt64) -> Admission {
        let tok = token(for: id)
        if (queued[id] ?? 0) >= cap { return Admission(admitted: false, token: tok, underrunDryNs: nil) }
        var dry: UInt64?
        if let emptyAt = emptySinceNs.removeValue(forKey: id) {
            let d = nowNs &- emptyAt
            if d >= Self.underrunMinNs && d <= Self.underrunMaxNs { dry = d }
        }
        queued[id, default: 0] += seconds
        return Admission(admitted: true, token: tok, underrunDryNs: dry)
    }

    /// A buffer's completion fired. Returns false when the token is stale (nothing changes).
    @discardableResult
    mutating func consumed(_ id: ID, seconds: Double, token: Token, nowNs: UInt64) -> Bool {
        guard token == self.token(for: id) else { return false }
        let remaining = max(0, (queued[id] ?? 0) - seconds)
        queued[id] = remaining
        if remaining < Self.drainedEpsilon {
            emptySinceNs[id] = nowNs
            primed.remove(id)
        }
        return true
    }

    /// One node was stopped and restarted: its scheduled buffers were flushed. Other nodes keep
    /// their tokens and their accounting.
    mutating func restart(_ id: ID) {
        nodeGeneration[id, default: 0] &+= 1
        queued[id] = 0
        emptySinceNs.removeValue(forKey: id)
        primed.remove(id)
    }

    /// The engine stopped or restarted: every node's scheduled buffers were flushed.
    mutating func resetAll() {
        epoch &+= 1
        queued.removeAll()
        emptySinceNs.removeAll()
        primed.removeAll()
    }
}

enum AudioPreroll {
    /// Media: deep buffer primed before playout.
    static let mediaSeconds = 0.4
    /// PCM telephony over the plain seam (20 ms SCO frames).
    static let telephonySeconds = 0.06
    /// Voice-class audio delivered as compressed access units, i.e. over Wi-Fi. Arrival-paced
    /// scheduling runs the node dry on every packet that is later than its predecessor's duration;
    /// the measured inter-arrival jitter on that path is 30–50 ms against a 30 ms AAC-ELD packet.
    /// Three packets of cushion, and never less than `compressedVoiceFloorSeconds`.
    static let compressedVoicePackets = 3.0
    static let compressedVoiceFloorSeconds = 0.08

    /// Cushion for a voice-class stream whose packets hold `packetSeconds` of audio.
    static func voiceSeconds(compressed: Bool, packetSeconds: Double) -> Double {
        guard compressed else { return 0 }
        return max(compressedVoiceFloorSeconds, compressedVoicePackets * max(0, packetSeconds))
    }
}

/// A phone audio command from `POST /command` (`{type, params}`).
enum PhoneAudioCommand: Equatable {
    /// Lower media to `level` (linear 0...1).
    case duck(level: Float, durationMs: Double)
    case unduck(durationMs: Double)
    /// Discard queued media.
    case flush
    /// Media volume, linear 0...1.
    case setVolume(level: Float)

    /// Level used when `duckAudio` carries no `volume`.
    static let defaultDuckLevel: Float = 0.2
    static let defaultDurationMs = 500.0

    /// dB to linear gain, clamped to 0...1. -144 dB and below is silence.
    static func linear(fromDB db: Double) -> Float {
        if db <= -144 { return 0 }
        return Float(min(1, max(0, pow(10, db / 20))))
    }

    /// Parse a command dictionary. `volume` is in dB and `durationMs` in ms; both are read from
    /// `params` first, then from the top level. Returns nil for any other command type.
    static func parse(_ dict: [String: Any]) -> PhoneAudioCommand? {
        guard let type = dict["type"] as? String else { return nil }
        let params = dict["params"] as? [String: Any]
        func number(_ key: String) -> Double? {
            for d in [params, dict] {
                if let n = d?[key] as? NSNumber { return n.doubleValue }
            }
            return nil
        }
        let duration = number("durationMs") ?? defaultDurationMs
        switch type {
        case "duckAudio":
            return .duck(level: number("volume").map(linear(fromDB:)) ?? defaultDuckLevel, durationMs: duration)
        case "unduckAudio":
            return .unduck(durationMs: duration)
        case "flushAudio":
            return .flush
        case "setVolume":
            guard let db = number("volume") else { return nil }
            return .setVolume(level: linear(fromDB: db))
        default:
            return nil
        }
    }
}

/// Media mixer gain. The phone's duck commands drive it once one has been seen in the session;
/// until then the local voice-activity duck applies.
struct MediaGainModel: Equatable {
    /// Media volume from `setVolume` (1 until one arrives).
    private(set) var volume: Float = 1
    /// Level commanded by the phone's `duckAudio`; nil when not ducked by the phone.
    private(set) var phoneDuckLevel: Float?
    /// A `duckAudio` or `unduckAudio` arrived in this session.
    private(set) var phoneDuckSeen = false
    /// Local voice-activity duck engaged.
    private(set) var heuristicDucked = false

    static let heuristicDuckLevel: Float = PhoneAudioCommand.defaultDuckLevel

    /// The local heuristic may duck only while the phone has sent no duck command.
    var heuristicAllowed: Bool { !phoneDuckSeen }

    var gain: Float {
        let duck: Float
        if let level = phoneDuckLevel { duck = level }
        else if heuristicDucked && heuristicAllowed { duck = Self.heuristicDuckLevel }
        else { duck = 1 }
        return volume * duck
    }

    mutating func apply(_ command: PhoneAudioCommand) {
        switch command {
        case .duck(let level, _):
            phoneDuckSeen = true
            phoneDuckLevel = level
            heuristicDucked = false
        case .unduck:
            phoneDuckSeen = true
            phoneDuckLevel = nil
            heuristicDucked = false
        case .setVolume(let level):
            volume = level
        case .flush:
            break
        }
    }

    mutating func setHeuristicDucked(_ on: Bool) { heuristicDucked = on && heuristicAllowed }

    /// Session end: back to unity gain with the heuristic as fallback.
    mutating func reset() { self = MediaGainModel() }
}
