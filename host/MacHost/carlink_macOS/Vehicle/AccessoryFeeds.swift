// AccessoryFeeds.swift — host-authored iAP2 accessory messages beside LocationInformation:
//   L11 VehicleStatusUpdate      0xA100 Start / 0xA101 data / 0xA102 Stop (device-governed feed)
//   L08 SetNowPlayingInformation 0x5003 (playback position, user action)
//   L09 PowerSourceUpdate        0xAE03 (wired link, sent after Identify accept and on change)
//
// Foundation-only (compiled by tests/run_tests.sh). The app authors every body; the box frames and
// gates it (CH_IAP_TX, docs/carplay/05_METADATA_AND_CONTROLS.md §5.9). Parameter ids and types:
// `tools/i2mspec_dump.py --message 0xA100|0xA101|0x5003|0xAE03 --text`.
//
// Contents:
//   EVRoutingJSON         0xA101 params 26/27 (EV routing JSON): flat-estimate builder, override check
//   VehicleStatusValues   wire-typed 0xA101 values, built from VehicleState with range checks
//   VehicleStatusFeed     state machine: idle <-> subscribed, parameter selection, change + rate limit
//   PowerSourceFeed       0xAE03 trigger on `iapIdentified` (usb arm, 0xAE03 declared) and on change
//   NowPlayingSetter      0x5003 enable rule (setting + declared on this link + phone says available)
//   AccessoryFeedsService lock-guarded shared instance: records, sender, timer, `get veh` snapshot

import Foundation

// MARK: - 0xA101 params 26 / 27 (EV routing)

/// 0xA101 param 26 `ChargingParameter` and param 27 `ConsumptionParameter` (both `utf8`).
///
/// Apple spec (`tools/i2mspec_dump.py --message 0xA101 --text`): "JSON encoded as string. Parameters
/// for the charging [consumption] model of the car. The model_id associated with the EV must be
/// present in the payload sent to Maps. * Required when the accessory supports EV Routing." The
/// spec names no JSON keys, no model_id values and no size limit.
///
/// [3P OAL] (OpenAutoLink, GPL-3.0; facts only, no code taken): the model ids, the key names, the
/// array lengths and value ranges below, the 4096-byte limit per document, and the flat estimate
/// (consumption = current Wh / range m in every slot; constant charge power on every energy-axis
/// point; energy axes evenly spaced 0 ... capacity; zero altitude terms; OAL also uses efficiency 1
/// and zero auxiliary power, replaced here by the [3P egmp] defaults below).
/// OAL's own notes state the interpolation semantics of these vectors are unverified. Acceptance by
/// Apple Maps is not established by this repo.
///
/// [3P egmp] (isaacwisdom/egmp-carplay-ev-routing docs/CONTRACTS.md, docs/PROFILE.md; facts only):
/// same model ids and keys; compact UTF-8 JSON with a trailing NUL in every 0xA101 (this encoder's
/// utf8 parameters are NUL-terminated); `efficiency_factor` 0.95 and `vehicle_auxiliary_power_w`
/// default 400 W in its profiles (OAL uses 1 and 0). These two defaults are taken from egmp; their
/// semantics are unresolved there. Apple (INGetCarPowerLevelStatusIntentResponse
/// charging/consumptionFormulaArguments): "`model_id` is a mandatory key"; no other key documented.
enum EVRoutingJSON {
    /// [3P egmp] default `efficiency_factor`.
    static let defaultEfficiency = 0.95
    /// [3P egmp] default `vehicle_auxiliary_power_w`.
    static let defaultAuxiliaryPowerW: UInt32 = 400
    /// [3P OAL] `efficiency_factor` bounds.
    static let efficiencyRange: ClosedRange<Double> = 0.1 ... 1.0
    /// [3P OAL] `vehicle_auxiliary_power_w` bounds.
    static let auxiliaryPowerRangeW: ClosedRange<UInt32> = 0 ... 20_000
    /// [3P OAL] `model_id` of the param 26 document.
    static let chargingModelId = 12_582_922
    /// [3P OAL] `model_id` of the param 27 document.
    static let consumptionModelId = 12_582_921
    /// [3P OAL] upper bound of one document, bytes (UTF-8).
    static let maxBytes = 4096
    /// [3P OAL] `vehicle_energy_axis_wh` / `vehicle_charge_axis_w` length.
    static let chargeAxisPoints = 11
    /// [3P OAL] `energy_w_per_h` length.
    static let energyStepPoints = 21
    /// [3P OAL] `vehicle_consumption_values_wh_per_m` length.
    static let consumptionPoints = 10
    /// [3P OAL] capacity bounds of its calibration, Wh.
    static let capacityRangeWh: ClosedRange<UInt32> = 10_000 ... 250_000
    /// [3P OAL] charge axis value bounds, W.
    static let chargePowerRangeW: ClosedRange<UInt32> = 1 ... 1_000_000
    /// [3P OAL] consumption value bounds, Wh per metre.
    static let consumptionRangeWhPerM: ClosedRange<Double> = 0.001 ... 2.0

    /// Param 26 flat estimate: energy axis 0 ... `capacityWh` in 10 equal steps, `chargePowerW` on
    /// every point, `energy_w_per_h` 0 ... `capacityWh` in 20 equal steps, `efficiency`.
    /// nil when an input is outside the bounds above.
    static func charging(capacityWh: UInt32, chargePowerW: UInt32, efficiency: Double = defaultEfficiency) -> String? {
        guard capacityRangeWh.contains(capacityWh), chargePowerRangeW.contains(chargePowerW),
              efficiency.isFinite, efficiencyRange.contains(efficiency) else { return nil }
        let c = UInt64(capacityWh)
        func axis(_ steps: Int) -> String {
            (0 ... steps).map { String(c * UInt64($0) / UInt64(steps)) }.joined(separator: ",")
        }
        let power = Array(repeating: String(chargePowerW), count: chargeAxisPoints).joined(separator: ",")
        let json = "{\"model_id\":\(chargingModelId),\"vehicle_parameters\":{"
            + "\"vehicle_energy_axis_wh\":[\(axis(chargeAxisPoints - 1))],"
            + "\"vehicle_charge_axis_w\":[\(power)],"
            + "\"energy_w_per_h\":[\(axis(energyStepPoints - 1))],"
            + "\"efficiency_factor\":\(efficiency)}}"
        return json.utf8.count <= maxBytes ? json : nil
    }

    /// Wh per metre from the current charge and the remaining range: `currentWh / (rangeKm × 1000)`.
    /// nil when not finite, not positive, or outside `consumptionRangeWhPerM`.
    static func flatConsumptionWhPerM(currentWh: Double, rangeKm: Double) -> Double? {
        guard currentWh.isFinite, rangeKm.isFinite, currentWh > 0, rangeKm > 0 else { return nil }
        let v = currentWh / (rangeKm * 1000)
        return consumptionRangeWhPerM.contains(v) ? v : nil
    }

    /// Param 27 flat estimate: `whPerM` in all ten slots, `auxiliaryPowerW`, altitude terms 0.
    /// nil when `whPerM` or `auxiliaryPowerW` is outside its bounds.
    static func consumption(whPerM: Double, auxiliaryPowerW: UInt32 = defaultAuxiliaryPowerW) -> String? {
        guard whPerM.isFinite, consumptionRangeWhPerM.contains(whPerM),
              auxiliaryPowerRangeW.contains(auxiliaryPowerW) else { return nil }
        let values = Array(repeating: "\(whPerM)", count: consumptionPoints).joined(separator: ",")
        let json = "{\"model_id\":\(consumptionModelId),\"vehicle_parameters\":{"
            + "\"vehicle_auxiliary_power_w\":\(auxiliaryPowerW),"
            + "\"vehicle_consumption_values_wh_per_m\":[\(values)],"
            + "\"vehicle_altitude_gain_consumption_wh_per_m\":0,"
            + "\"vehicle_altitude_loss_consumption_wh_per_m\":0}}"
        return json.utf8.count <= maxBytes ? json : nil
    }

    /// Checks an "Advanced" raw document for param 26 or 27. Returns nil when it is a JSON object
    /// with an integer `model_id` and an object `vehicle_parameters`, at most `maxBytes` UTF-8
    /// bytes, with no NUL (a utf8 parameter is NUL-terminated on the wire); else the reason.
    /// The contents of `vehicle_parameters` are not checked: the override exists to send documents
    /// the flat estimate cannot produce.
    static func validateOverride(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Array(t.utf8)
        guard !bytes.isEmpty else { return "empty" }
        guard bytes.count <= maxBytes else { return "\(bytes.count) bytes, limit \(maxBytes)" }
        guard !bytes.contains(0) else { return "contains NUL" }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(bytes)),
              let root = obj as? [String: Any] else { return "not a JSON object" }
        guard let id = root["model_id"] as? NSNumber, CFGetTypeID(id) != CFBooleanGetTypeID(),
              id.doubleValue.isFinite, id.doubleValue == id.doubleValue.rounded(), id.doubleValue >= 0 else {
            return "model_id missing or not a non-negative integer"
        }
        guard root["vehicle_parameters"] is [String: Any] else { return "vehicle_parameters missing or not an object" }
        return nil
    }
}

// MARK: - 0xA101 values

/// The 0xA101 parameter values in wire types. Units per Apple's notes in the dump: Range* in
/// kilometres, OutsideTemperature in °C, *BatteryCharge in Wh, DisplayedBatteryPercentage ×1000.
struct VehicleStatusValues: Equatable, Sendable {
    /// 0xA101 parameter ids (`--message 0xA101`).
    enum Param {
        static let range: UInt16 = 3
        static let outsideTemperature: UInt16 = 4
        static let insideTemperature: UInt16 = 5
        static let rangeWarning: UInt16 = 6
        static let rangeGasoline: UInt16 = 9
        static let rangeDiesel: UInt16 = 10
        static let rangeElectric: UInt16 = 11
        static let rangeCNG: UInt16 = 12
        static let rangeWarningGasoline: UInt16 = 13
        static let rangeWarningDiesel: UInt16 = 14
        static let rangeWarningElectric: UInt16 = 15
        static let rangeWarningCNG: UInt16 = 16
        static let wiperStatus: UInt16 = 17
        static let barometricPressure: UInt16 = 18
        static let alerts: UInt16 = 19
        static let passengerSeatStatus: UInt16 = 20
        static let minBatteryCharge: UInt16 = 21
        static let currentBatteryCharge: UInt16 = 22
        static let maxBatteryCharge: UInt16 = 23
        static let displayedBatteryPercentage: UInt16 = 24
        static let isCharging: UInt16 = 25
        static let chargingParameter: UInt16 = 26
        static let consumptionParameter: UInt16 = 27
        static let activeConnector: UInt16 = 28
        static let maxRangeElectric: UInt16 = 30
        /// The params 0xA100 can select (presence params 3-6, 9-20). 21-30 have no selector.
        static let selectable: Set<UInt16> = [3, 4, 5, 6, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20]
    }

    /// 0xA101 param 28 / Identify param 20 sub 11 enum, Apple's order.
    static let connectorNames = ["ccs1", "ccs2", "j1772", "chademo", "mennekes", "gbt_dc", "gbt_ac", "nacs_dc", "nacs_ac"]

    var rangeKm: UInt16?
    var outsideTemperatureC: Int16?
    var rangeWarning: Bool?
    var rangeElectricKm: UInt16?
    var minBatteryChargeWh: UInt32?
    var currentBatteryChargeWh: UInt32?
    var maxBatteryChargeWh: UInt32?
    var displayedBatteryPercentX1000: UInt32?
    var isCharging: Bool?
    /// Param 26 document (override when valid, else flat estimate).
    var chargingParameter: String?
    /// Param 27 document (override when valid, else flat estimate).
    var consumptionParameter: String?
    var activeConnector: UInt8?
    var maxRangeElectricKm: UInt16?

    /// Values out of the wire type's range, non-finite, or inconsistent (current charge above max)
    /// are left nil and so not sent. `fallbackChargePowerW` = charge power for the param 26 estimate
    /// when `s.chargePowerKW` is nil (the highest declared connector power).
    init(_ s: VehicleState, fallbackChargePowerW: UInt32? = nil) {
        func km(_ v: Double?) -> UInt16? {
            guard let v, v.isFinite, v >= 0, v <= Double(UInt16.max) else { return nil }
            return UInt16(v.rounded())
        }
        func wh(_ kWh: Double?) -> UInt32? {
            guard let kWh, kWh.isFinite, kWh >= 0, kWh * 1000 <= Double(UInt32.max) else { return nil }
            return UInt32((kWh * 1000).rounded())
        }
        rangeKm = km(s.rangeKm)
        if let t = s.outsideTemperatureC, t.isFinite, t >= Double(Int16.min), t <= Double(Int16.max) {
            outsideTemperatureC = Int16(t.rounded())
        }
        rangeWarning = s.rangeWarning
        rangeElectricKm = km(s.rangeElectricKm)
        minBatteryChargeWh = wh(s.batteryMinKWh)
        // Current / max charge, range and charge power come from the EVProfile the Android Auto
        // EV sensors also read (one derivation for both projections).
        let ev = EVProfile(s, fallbackChargePowerW: fallbackChargePowerW)
        currentBatteryChargeWh = ev.currentWh
        maxBatteryChargeWh = ev.capacityWh
        if let p = s.displayedBatteryPercent, p.isFinite, p >= 0, p <= 100 {
            displayedBatteryPercentX1000 = UInt32((p * 1000).rounded())
        }
        isCharging = s.charging
        if let c = s.activeConnector, let i = Self.connectorNames.firstIndex(of: c) { activeConnector = UInt8(i) }
        maxRangeElectricKm = km(s.maxRangeElectricKm)

        // Params 26/27. A valid override is sent as written (trimmed). The estimate is built only
        // beside a current charge ([3P OAL] sends the model only with a current charge); 26 needs
        // the capacity (max charge) and a charge power, 27 a range (electric, else total).
        if let o = s.chargingParameterJSON, EVRoutingJSON.validateOverride(o) == nil {
            chargingParameter = o.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if currentBatteryChargeWh != nil, let cap = maxBatteryChargeWh, let power = ev.chargePowerW {
            chargingParameter = EVRoutingJSON.charging(capacityWh: cap, chargePowerW: power)
        }
        if let o = s.consumptionParameterJSON, EVRoutingJSON.validateOverride(o) == nil {
            consumptionParameter = o.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let cur = currentBatteryChargeWh, let range = ev.rangeKm,
                  let whPerM = EVRoutingJSON.flatConsumptionWhPerM(currentWh: Double(cur), rangeKm: range) {
            consumptionParameter = EVRoutingJSON.consumption(whPerM: whPerM, auxiliaryPowerW: ev.auxiliaryPowerW)
        }
    }

    init() {}

    /// 0xA101 params a declared Identify param-21 capability name covers. Capability names are the
    /// app's `vehicleStatusCaps` (Apple's param-21 sub names, lowerCamelCased). Subs 3-20 map to
    /// the 0xA101 param of the same id and name. Sub 21 `ElectricChargeInfo` and sub 30
    /// `MaxRangeInfo` have no same-id 0xA101 param of that name; this app maps them by name to
    /// params 21-25 and 28 (the charge values and connector) and to 30 `MaxRangeElectric`. That
    /// mapping is an app rule, not stated in Apple's catalog text. Params 26/27 (EV routing JSON)
    /// are mapped under `electricChargeInfo` too: Apple's param-21 list has no sub for them;
    /// [3P OAL] sends 26/27 under its param-21 sub 21 and declares nothing else for them.
    /// [3P LIVI] declares subs 21 and 30 for an electric vehicle and sends 21-25, 28, 30.
    static func params(forCapabilities caps: [String]) -> Set<UInt16> {
        let table: [String: [UInt16]] = [
            "range": [3], "outsideTemperature": [4], "insideTemperature": [5], "rangeWarning": [6],
            "rangeGasoline": [9], "rangeDiesel": [10], "rangeElectric": [11], "rangeCNG": [12],
            "rangeWarningGasoline": [13], "rangeWarningDiesel": [14], "rangeWarningElectric": [15],
            "rangeWarningCNG": [16], "wiperStatus": [17], "barometricPressure": [18], "alerts": [19],
            "passengerSeatStatus": [20], "electricChargeInfo": [21, 22, 23, 24, 25, 26, 27, 28], "maxRangeInfo": [30],
        ]
        return Set(caps.flatMap { table[$0] ?? [] })
    }
}

// MARK: - 0xA100 / 0xA101 / 0xA102

struct VehicleStatusFeed: Sendable {
    /// Minimum spacing of two 0xA101 messages.
    static let minIntervalMs: UInt64 = 1000
    static let terminalRefusals = LocationFeed.terminalRefusals

    enum State: Equatable, Sendable {
        case idle
        /// Presence selectors of the device's 0xA100 (params 3-6, 9-20), ascending.
        case subscribed(selectors: [Int])
    }

    private(set) var state: State = .idle
    /// The saved "Declare vehicle status" setting.
    var settingEnabled = false
    /// 0xA101 params the saved capability list covers (`VehicleStatusValues.params`).
    var declared: Set<UInt16> = []

    private(set) var sent = 0
    private(set) var ok = 0
    private(set) var fail = 0
    private(set) var writeFailed = 0
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var lastFailWhy: String?
    private(set) var lastBody: [UInt8]?
    private var lastSentMs: UInt64?
    /// A Start arrived: send even when the body equals the previous one.
    private var force = false

    var isSubscribed: Bool { if case .subscribed = state { return true } else { return false } }

    /// Params this host sends now. Selectable params (3-6, 9-20): declared and selected by the
    /// Start; a Start with no selector selects every declared one (box/phone behaviour for an empty
    /// Start is not established; this app treats it as "all declared"). Params 21-30 have no
    /// selector in 0xA100 and are sent when declared.
    var wanted: Set<UInt16> {
        guard settingEnabled, case let .subscribed(sel) = state else { return [] }
        let s = Set(sel.compactMap { UInt16(exactly: $0) })
        return declared.filter { p in
            !VehicleStatusValues.Param.selectable.contains(p) || s.isEmpty || s.contains(p)
        }
    }

    mutating func apply(_ r: IapFeedRecord) {
        switch r {
        case let .start(id, _, selectors, _):
            guard id == Int(IAP2Encode.msgStartVehicleStatusUpdates) else { return }
            starts += 1
            state = .subscribed(selectors: selectors.sorted())
            force = true
            lastSentMs = nil
        case let .stop(id, _):
            guard id == Int(IAP2Encode.msgStopVehicleStatusUpdates) else { return }
            stops += 1
            reset()
        case let .txResult(id, good, why):
            guard id == Int(IAP2Encode.msgVehicleStatusUpdate) else { return }
            if good { ok += 1 } else {
                fail += 1
                lastFailWhy = why
                if Self.terminalRefusals.contains(why) { reset() }
            }
        case .identified:
            return
        }
    }

    mutating func reset() {
        state = .idle
        force = false
        lastSentMs = nil
        lastBody = nil
    }

    /// The body to send now, or nil. Sent when subscribed, something is wanted and has a value,
    /// and (the body changed or a Start arrived) and `minIntervalMs` passed since the last send.
    mutating func poll(nowMs: UInt64, values: VehicleStatusValues) -> [UInt8]? {
        let want = wanted
        guard !want.isEmpty, let body = IAP2Encode.vehicleStatusUpdate(values, params: want) else { return nil }
        guard force || body != lastBody else { return nil }
        if let last = lastSentMs, nowMs >= last, nowMs - last < Self.minIntervalMs { return nil }
        force = false
        lastSentMs = nowMs
        lastBody = body
        return body
    }

    mutating func noteWrite(_ written: Bool) { if written { sent += 1 } else { writeFailed += 1 } }

    mutating func clearCounters() {
        sent = 0; ok = 0; fail = 0; writeFailed = 0; starts = 0; stops = 0; lastFailWhy = nil
    }
}

// MARK: - 0xAE03

struct PowerSourceFeed: Sendable {
    /// The saved "Offer USB power to the iPhone" setting (`metadata.add: [power_source]`).
    var settingEnabled = false
    /// One of `IAP2Encode.availableCurrentValuesMa`.
    var availableCurrentMa: UInt16 = 0
    var shouldCharge = false

    /// A wired (`usb`) link whose accepted Identify declares 0xAE03.
    private(set) var linkReady = false
    private var due = false
    private(set) var sent = 0
    private(set) var ok = 0
    private(set) var fail = 0
    private(set) var lastFailWhy: String?
    private(set) var lastBody: [UInt8]?

    mutating func apply(_ r: IapFeedRecord) {
        switch r {
        case let .identified(arm, ids):
            linkReady = arm == "usb" && ids.contains(Int(IAP2Encode.msgPowerSourceUpdate))
            due = linkReady
        case let .txResult(id, good, why):
            guard id == Int(IAP2Encode.msgPowerSourceUpdate) else { return }
            if good { ok += 1 } else { fail += 1; lastFailWhy = why }
        default:
            return
        }
    }

    /// Setting changed: resend on a ready link.
    mutating func settingChanged() { due = linkReady }

    mutating func reset() { linkReady = false; due = false }

    /// The body to send now, or nil.
    mutating func poll() -> [UInt8]? {
        guard due, linkReady, settingEnabled,
              let body = IAP2Encode.powerSourceUpdate(availableCurrentMa: availableCurrentMa, shouldCharge: shouldCharge)
        else { return nil }
        due = false
        lastBody = body
        return body
    }

    mutating func noteWrite(_ written: Bool) { if written { sent += 1 } }
}

// MARK: - 0x5003

struct NowPlayingSetter: Sendable {
    /// The saved "Seek from this app" setting (`metadata.add: [now_playing_set]`).
    var settingEnabled = false
    /// This link's accepted Identify declares 0x5003.
    private(set) var declaredOnLink = false
    /// 0x5001 `PlaybackSetElapsedTimeAvailable` as last forwarded (`setElapsedAvailable`); nil = not received.
    var setElapsedAvailable: Bool?
    private(set) var sent = 0
    private(set) var ok = 0
    private(set) var fail = 0
    private(set) var lastFailWhy: String?
    private(set) var lastElapsedMs: UInt32?

    /// Apple: ElapsedTime is "only effective if NowPlayingUpdate message
    /// PlaybackSetElapsedTimeAvailable parameter is True".
    var canSeek: Bool { settingEnabled && declaredOnLink && setElapsedAvailable == true }

    mutating func apply(_ r: IapFeedRecord) {
        switch r {
        case let .identified(_, ids):
            declaredOnLink = ids.contains(Int(IAP2Encode.msgSetNowPlayingInformation))
        case let .txResult(id, good, why):
            guard id == Int(IAP2Encode.msgSetNowPlayingInformation) else { return }
            if good { ok += 1 } else { fail += 1; lastFailWhy = why }
        default:
            return
        }
    }

    mutating func reset() { declaredOnLink = false; setElapsedAvailable = nil }

    /// The 0x5003 body for a seek to `elapsedMs`, or nil when seeking is not enabled.
    mutating func seek(elapsedMs: Int) -> [UInt8]? {
        guard canSeek, elapsedMs >= 0, let e = UInt32(exactly: elapsedMs),
              let body = IAP2Encode.setNowPlayingInformation(elapsedMs: e) else { return nil }
        lastElapsedMs = e
        return body
    }

    mutating func noteWrite(_ written: Bool) { if written { sent += 1 } }
}

// MARK: - Service

final class AccessoryFeedsService: @unchecked Sendable {
    static let shared = AccessoryFeedsService()

    typealias Sender = LocationFeedService.Sender
    static let didChange = Notification.Name("AccessoryFeedsService.didChange")
    static let tickMs = 250

    private let lock = NSLock()
    private var vehicleFeed = VehicleStatusFeed()
    private var power = PowerSourceFeed()
    private var nowPlaying = NowPlayingSetter()
    /// Simulated status values (Window ▸ Vehicle Data, `veh set`).
    private var vehicle = VehicleState()
    /// Highest `powerWatts` among the connectors the saved settings declare (Identify param 20 subs
    /// 12-20); the param 26 estimate's charge power when `VehicleState.chargePowerKW` is nil.
    private var declaredChargePowerW: UInt32?
    private var sender: Sender?
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "carlink.accessoryfeeds")
    private let runsTimer: Bool

    init(runsTimer: Bool = true) { self.runsTimer = runsTimer }

    // MARK: Inputs

    func attach(sender: @escaping Sender) { lock.lock(); self.sender = sender; lock.unlock() }

    func detach() {
        lock.lock()
        sender = nil
        vehicleFeed.reset(); power.reset(); nowPlaying.reset()
        lock.unlock()
        changed()
    }

    /// Session end, phone absent, projection change.
    func reset() {
        lock.lock(); vehicleFeed.reset(); power.reset(); nowPlaying.reset(); lock.unlock()
        changed()
    }

    /// The saved settings. `statusCapabilities` = the emitted `iapConfig.vehicleStatus.capabilities`.
    /// `connectorPowerW` = the `powerWatts` values of the emitted `iapConfig.vehicleInfo.chargingConnectors`.
    func setSettings(vehicleStatus: Bool, statusCapabilities: [String], seek: Bool,
                     power powerOn: Bool, availableCurrentMa: Int, shouldCharge: Bool,
                     connectorPowerW: [UInt32] = []) {
        lock.lock()
        declaredChargePowerW = connectorPowerW.filter { $0 > 0 }.max()
        vehicleFeed.settingEnabled = vehicleStatus
        vehicleFeed.declared = vehicleStatus ? VehicleStatusValues.params(forCapabilities: statusCapabilities) : []
        nowPlaying.settingEnabled = seek
        let ma = UInt16(exactly: availableCurrentMa).flatMap { IAP2Encode.availableCurrentValuesMa.contains($0) ? $0 : nil } ?? 0
        if power.settingEnabled != powerOn || power.availableCurrentMa != ma || power.shouldCharge != shouldCharge {
            power.settingEnabled = powerOn
            power.availableCurrentMa = ma
            power.shouldCharge = shouldCharge
            power.settingChanged()
        }
        lock.unlock()
        flushPower()
        changed()
    }

    func apply(_ r: IapFeedRecord) {
        lock.lock()
        vehicleFeed.apply(r); power.apply(r); nowPlaying.apply(r)
        lock.unlock()
        flushPower()
        changed()
    }

    /// `setElapsedAvailable` from a forwarded nowPlaying record.
    func noteSetElapsedAvailable(_ v: Bool) {
        lock.lock(); nowPlaying.setElapsedAvailable = v; lock.unlock()
        changed()
    }

    /// Replace the simulated vehicle status values.
    func setVehicle(_ v: VehicleState) {
        lock.lock(); vehicle = v; vehicle.statusTime = Date(); lock.unlock()
        changed()
    }

    func vehicleState() -> VehicleState { lock.lock(); defer { lock.unlock() }; return vehicle }

    /// The 0xA101 values the next tick encodes (params 26/27 resolved).
    func vehicleValues() -> VehicleStatusValues {
        lock.lock(); defer { lock.unlock() }
        return VehicleStatusValues(vehicle, fallbackChargePowerW: declaredChargePowerW)
    }

    /// The EV values the 0xA101 feed encodes, for the Android Auto EV sensors (AAEVSensor.swift).
    func evProfile() -> EVProfile {
        lock.lock(); defer { lock.unlock() }
        return EVProfile(vehicle, fallbackChargePowerW: declaredChargePowerW)
    }

    /// One 0x5003 SetNowPlayingInformation (ElapsedTime). Returns false when seeking is not enabled
    /// or there is no sender.
    @discardableResult
    func seek(elapsedMs: Int) -> Bool {
        lock.lock()
        let body = nowPlaying.seek(elapsedMs: elapsedMs)
        let send = sender
        lock.unlock()
        guard let body, let send else { return false }
        send(IAP2Encode.msgSetNowPlayingInformation, body) { [weak self] w in
            guard let self else { return }
            self.lock.lock(); self.nowPlaying.noteWrite(w); self.lock.unlock()
        }
        changed()
        return true
    }

    func clearCounters() {
        lock.lock(); vehicleFeed.clearCounters(); lock.unlock()
        changed()
    }

    // MARK: Sending

    private func flushPower() {
        lock.lock()
        let body = power.poll()
        let send = sender
        lock.unlock()
        guard let body, let send else { return }
        send(IAP2Encode.msgPowerSourceUpdate, body) { [weak self] w in
            guard let self else { return }
            self.lock.lock(); self.power.noteWrite(w); self.lock.unlock()
        }
    }

    /// One vehicle-status scheduling step. Returns the body handed to the sender.
    @discardableResult
    func tick(nowMs: UInt64) -> [UInt8]? {
        lock.lock()
        let body = vehicleFeed.poll(nowMs: nowMs,
                                    values: VehicleStatusValues(vehicle, fallbackChargePowerW: declaredChargePowerW))
        let send = sender
        lock.unlock()
        guard let body else { return nil }
        guard let send else {
            lock.lock(); vehicleFeed.noteWrite(false); lock.unlock()
            return body
        }
        send(IAP2Encode.msgVehicleStatusUpdate, body) { [weak self] w in
            guard let self else { return }
            self.lock.lock(); self.vehicleFeed.noteWrite(w); self.lock.unlock()
        }
        return body
    }

    private func changed() {
        syncTimer()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func syncTimer() {
        guard runsTimer else { return }
        lock.lock()
        let want = vehicleFeed.isSubscribed
        if want, timer == nil {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(Self.tickMs), leeway: .milliseconds(20))
            t.setEventHandler { [weak self] in self?.tick(nowMs: DispatchTime.now().uptimeNanoseconds / 1_000_000) }
            timer = t
            t.resume()
        } else if !want, let t = timer {
            t.cancel()
            timer = nil
        }
        lock.unlock()
    }

    // MARK: Outputs

    struct Snapshot: Sendable {
        var vehicleFeed: VehicleStatusFeed
        var power: PowerSourceFeed
        var nowPlaying: NowPlayingSetter
        var vehicle: VehicleState
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        return Snapshot(vehicleFeed: vehicleFeed, power: power, nowPlaying: nowPlaying, vehicle: vehicle)
    }

    /// `get veh`.
    func json() -> [String: Any] {
        let s = snapshot()
        let f = s.vehicleFeed
        func hex(_ b: [UInt8]?) -> Any { b.map { $0.map { String(format: "%02x", $0) }.joined() as Any } ?? NSNull() }
        var selectors: [Int] = []
        if case let .subscribed(sel) = f.state { selectors = sel }
        let v = s.vehicle
        var values: [String: Any] = [:]
        if let x = v.rangeKm { values["rangeKm"] = x }
        if let x = v.rangeElectricKm { values["rangeElectricKm"] = x }
        if let x = v.maxRangeElectricKm { values["maxRangeElectricKm"] = x }
        if let x = v.outsideTemperatureC { values["outsideTemperatureC"] = x }
        if let x = v.rangeWarning { values["rangeWarning"] = x }
        if let x = v.batteryMinKWh { values["batteryMinKWh"] = x }
        if let x = v.batteryCurrentKWh { values["batteryCurrentKWh"] = x }
        if let x = v.batteryMaxKWh { values["batteryMaxKWh"] = x }
        if let x = v.displayedBatteryPercent { values["displayedBatteryPercent"] = x }
        if let x = v.charging { values["charging"] = x }
        if let x = v.activeConnector { values["activeConnector"] = x }
        if let x = v.chargePowerKW { values["chargePowerKW"] = x }
        if let x = v.chargingParameterJSON { values["chargingParameterJSON"] = x }
        if let x = v.consumptionParameterJSON { values["consumptionParameterJSON"] = x }
        let wire = vehicleValues()
        values["evRouting"] = [
            "chargingParameter": wire.chargingParameter.map { $0 as Any } ?? NSNull(),
            "consumptionParameter": wire.consumptionParameter.map { $0 as Any } ?? NSNull(),
            "chargingSource": v.chargingParameterJSON != nil ? "override" : "estimate",
            "consumptionSource": v.consumptionParameterJSON != nil ? "override" : "estimate",
        ] as [String: Any]
        return [
            "simulated": true,
            "vehicleStatus": [
                "setting": f.settingEnabled,
                "declared": f.declared.sorted(),
                "subscribed": f.isSubscribed,
                "selectors": selectors,
                "wanted": f.wanted.sorted(),
                "values": values,
                "sent": f.sent, "ok": f.ok, "fail": f.fail, "writeFailed": f.writeFailed,
                "starts": f.starts, "stops": f.stops,
                "lastFailWhy": f.lastFailWhy.map { $0 as Any } ?? NSNull(),
                "lastBody": hex(f.lastBody),
            ] as [String: Any],
            "powerSource": [
                "setting": s.power.settingEnabled,
                "availableCurrentMa": Int(s.power.availableCurrentMa),
                "shouldCharge": s.power.shouldCharge,
                "linkReady": s.power.linkReady,
                "sent": s.power.sent, "ok": s.power.ok, "fail": s.power.fail,
                "lastFailWhy": s.power.lastFailWhy.map { $0 as Any } ?? NSNull(),
                "lastBody": hex(s.power.lastBody),
            ] as [String: Any],
            "nowPlayingSet": [
                "setting": s.nowPlaying.settingEnabled,
                "declaredOnLink": s.nowPlaying.declaredOnLink,
                "setElapsedAvailable": s.nowPlaying.setElapsedAvailable.map { $0 as Any } ?? NSNull(),
                "canSeek": s.nowPlaying.canSeek,
                "sent": s.nowPlaying.sent, "ok": s.nowPlaying.ok, "fail": s.nowPlaying.fail,
                "lastElapsedMs": s.nowPlaying.lastElapsedMs.map { Int($0) as Any } ?? NSNull(),
                "lastFailWhy": s.nowPlaying.lastFailWhy.map { $0 as Any } ?? NSNull(),
            ] as [String: Any],
        ]
    }

    /// Also: gear (park|reverse|neutral|drive), targetSpeedKmh (number), targetSpeedState (0…4) —
    /// read by the VehicleDataProtocol catalog accessories only (`VDPCatalog.values`).
    /// `veh set <field> <value>`: rangeKm, rangeElectricKm, maxRangeElectricKm, outsideTemperatureC,
    /// batteryMinKWh, batteryCurrentKWh, batteryMaxKWh, displayedBatteryPercent (numbers);
    /// chargePowerKW (number); rangeWarning, charging (true|false); activeConnector (connector name);
    /// chargingParameterJSON, consumptionParameterJSON (raw 0xA101 param 26/27 JSON, checked by
    /// `EVRoutingJSON.validateOverride`). `none` clears a field. Returns nil on success, else the reason.
    /// `veh set gear`: park|reverse|neutral|drive, P|R|N|D, D<n> (drive, position n), <n>
    /// (drive, position n), n 1…10. Position nil = derived from the speed.
    static func parseGear(_ text: String) -> (gear: VehicleState.Gear, position: Int?)? {
        let t = text.trimmingCharacters(in: .whitespaces).lowercased()
        if let g = VehicleState.Gear(rawValue: t) { return (g, nil) }
        if let n = Int(t), (1...10).contains(n) { return (.drive, n) }
        guard let c = t.first else { return nil }
        let letters: [Character: VehicleState.Gear] = ["p": .park, "r": .reverse, "n": .neutral, "d": .drive]
        guard let g = letters[c] else { return nil }
        let rest = t.dropFirst()
        if rest.isEmpty { return (g, nil) }
        guard g == .drive, let n = Int(rest), (1...10).contains(n) else { return nil }
        return (g, n)
    }

    func set(field: String, value: String) -> String? {
        var v = vehicleState()
        if field == "chargingParameterJSON" || field == "consumptionParameterJSON" {
            let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
            var text: String?
            if !(t.isEmpty || t.lowercased() == "none") {
                if let why = EVRoutingJSON.validateOverride(t) { return "\(field): \(why)" }
                text = t
            }
            if field == "chargingParameterJSON" { v.chargingParameterJSON = text } else { v.consumptionParameterJSON = text }
            setVehicle(v)
            return nil
        }
        let clear = value.lowercased() == "none"
        let num = Double(value)
        let flag: Bool? = ["true", "1", "on"].contains(value.lowercased()) ? true
            : (["false", "0", "off"].contains(value.lowercased()) ? false : nil)
        func number(_ apply: (Double?) -> Void) -> String? {
            if clear { apply(nil); return nil }
            guard let num, num.isFinite else { return "\(field) takes a number or none" }
            apply(num); return nil
        }
        let why: String?
        switch field {
        case "rangeKm": why = number { v.rangeKm = $0 }
        case "rangeElectricKm": why = number { v.rangeElectricKm = $0 }
        case "maxRangeElectricKm": why = number { v.maxRangeElectricKm = $0 }
        case "outsideTemperatureC": why = number { v.outsideTemperatureC = $0 }
        case "batteryMinKWh": why = number { v.batteryMinKWh = $0 }
        case "batteryCurrentKWh": why = number { v.batteryCurrentKWh = $0 }
        case "batteryMaxKWh": why = number { v.batteryMaxKWh = $0 }
        case "displayedBatteryPercent": why = number { v.displayedBatteryPercent = $0 }
        case "chargePowerKW": why = number { v.chargePowerKW = $0 }
        case "targetSpeedKmh": why = number { v.targetSpeedKmh = $0 }
        case "targetSpeedState":
            if clear { v.targetSpeedState = nil; why = nil }
            else if let n = Int(value), (0...4).contains(n) { v.targetSpeedState = n; why = nil }
            else { why = "targetSpeedState takes 0…4 or none" }
        case "gear":
            if clear { v.gear = nil; v.gearPosition = nil; why = nil }
            else if let g = Self.parseGear(value) { v.gear = g.gear; v.gearPosition = g.position; why = nil }
            else { why = "gear takes \(VehicleState.Gear.allCases.map(\.rawValue).joined(separator: "|"))|P|R|N|D|D<1-10>|<1-10>|none" }
        case "speed", "speedKmh":
            if clear { v.speedKmh = nil; why = nil }
            else if let num, num.isFinite, (0...Double(VDPCatalog.maxKmh)).contains(num) { v.speedKmh = num; why = nil }
            else { why = "speed takes 0…\(VDPCatalog.maxKmh) (km/h) or none" }
        case "rpm", "engineRpm":
            if clear { v.engineRpm = nil; why = nil }
            else if let num, num.isFinite, (0...20_000).contains(num) { v.engineRpm = num; why = nil }
            else { why = "rpm takes 0…20000 or none" }
        case "fuel", "fuelPercent":
            if clear { v.fuelPercent = nil; why = nil }
            else if let num, num.isFinite, (0...100).contains(num) { v.fuelPercent = num; why = nil }
            else { why = "fuel takes 0…100 (percent) or none" }
        case "power", "enginePowerKW":
            if clear { v.enginePowerKW = nil; why = nil }
            else if let num, num.isFinite, (-1000...1000).contains(num) { v.enginePowerKW = num; why = nil }
            else { why = "power takes -1000…1000 (kW) or none" }
        case "rangeWarning", "charging":
            if clear { if field == "charging" { v.charging = nil } else { v.rangeWarning = nil }; why = nil }
            else if let flag { if field == "charging" { v.charging = flag } else { v.rangeWarning = flag }; why = nil }
            else { why = "\(field) takes true|false|none" }
        case "activeConnector":
            if clear { v.activeConnector = nil; why = nil }
            else if VehicleStatusValues.connectorNames.contains(value.lowercased()) { v.activeConnector = value.lowercased(); why = nil }
            else { why = "activeConnector takes \(VehicleStatusValues.connectorNames.joined(separator: "|"))|none" }
        default:
            why = "unknown field \(field)"
        }
        if why == nil { setVehicle(v) }
        return why
    }
}
