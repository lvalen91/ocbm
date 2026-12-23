// AAEVSensor.swift — Android Auto FUEL (6) and VEHICLE_ENERGY_MODEL (23) sensors fed from the shared
// EV profile (`EVProfile`, Vehicle/VehicleState.swift; the values the CarPlay 0xA101 feed sends).
//
// Foundation-only (compiled by tests/run_tests.sh). Profile option `androidAuto.shareEVData`
// (default off). Off, or on with a powertrain that has no electric engine: nothing here reaches the
// wire and the ServiceDiscoveryResponse is byte-identical to the builder without this file.
//
// Wire facts and their source. "DHU" = Desktop Head Unit 2.0 binary (`$ANDROID_HOME/extras/google/
// auto/desktop-head-unit`), static read. "GH" = gearhead 17.5.663204 jadx decompile (owner's phone
// APK; `jadx_out*/sources/defpackage/`). "[3P OAL]" = OpenAutoLink (GPL-3.0; facts only, no code
// taken): `app/src/main/cpp/jni_session.cpp` sendFuelSensor / sendEnergyModelSensor,
// `docs/research/ev-external-model-contract.md` (OAL's audit of Maps decompiles).
//
//   SensorType FUEL = 6                         DHU `gal::SensorType_entries`; GH `xny` SENSOR_FUEL(6)
//   SensorType VEHICLE_ENERGY_MODEL_DATA = 23   GH `xny` SENSOR_VEHICLE_ENERGY_MODEL_DATA(23) (DHU
//                                               table ends at 22). 24 TRAILER, 25 RAW_VEHICLE_ENERGY_
//                                               MODEL, 26 RAW_EV_TRIP_SETTINGS: GH `xny`; not declared.
//   SensorSourceService field 3 = repeated      DHU `SensorSource::addDiscoveryInfo` copies the
//     FuelType, field 4 = repeated              constructor's set<FuelType> to +0x30 and its
//     EvConnectorType, both unpacked varint     vector<EvConnectorType> to +0x40;
//                                               `gal::SensorSourceService::_InternalSerialize` writes
//                                               them per element with tags 0x18 / 0x20. GH `xnx`
//                                               descriptor: 3 and 4 repeated enum.
//   FuelType values                             DHU `gal::FuelType_entries`: UNKNOWN 0, UNLEADED 1,
//                                               LEADED 2, DIESEL_1 3, DIESEL_2 4, BIODIESEL 5, E85 6,
//                                               LPG 7, CNG 8, LNG 9, ELECTRIC 10, HYDROGEN 11, OTHER 12
//   EvConnectorType values                      DHU `gal::EvConnectorType_entries`: UNKNOWN 0, J1772 1,
//                                               MENNEKES 2, CHADEMO 3, COMBO_1 4, COMBO_2 5,
//                                               TESLA_ROADSTER 6, TESLA_HPWC 7, TESLA_SUPERCHARGER 8,
//                                               GBT 9, OTHER 101
//   SensorBatch.fuel_data = field 6             DHU `SensorSource::reportFuelData` adds to batch+0x88
//                                               (field 6 slot); GH `xnr` descriptor 6th entry = `xjj`.
//   FuelData 1 int32 level, 2 int32 range,      DHU `gal::FuelData::_InternalSerialize` (tags 0x08,
//     3 bool low_fuel; all optional            0x10 sign-extended, 0x18); GH `xjj` (has-bits 1/2/4).
//   FuelData level unit = percent               DHU console "Set the fuel level to the specified percent".
//   FuelData range unit = km                    DHU console "[range in km]"; `RangeCommand` →
//                                               `FuelSensor::ReportRange` stores the int unscaled.
//                                               [3P OAL] sends metres in field 2: conflicts; DHU used.
//   GH forwards FuelData                        GH `roc.z`: CarSensorEvent type 5, floats [level, range]
//                                               (NaN when absent), byte [low_fuel] (-1 when absent).
//   SensorBatch field 23 = VehicleEnergyModel   GH `xnr` descriptor 23rd entry = `xgu`; GH `fyh.g`
//                                               case 23 serialises `xgu` (unknown fields kept) into
//                                               CarSensorEvent 23 bytes.
//   VEM 1 = vehicle info                        GH `xgu` field 1 message `xgv`.
//   VEM 1.3 {1 int32} = battery level Wh        GH `xgv` field 3 → `xgt` field 1 int32; GH `jbw.r` dump
//   VEM 1.4 {1 int32} = battery capacity Wh       label "battery_level_wh" / "battery_capacity_wh".
//   VEM 1.10 uint32 = max charging rate W       [3P OAL] audit table (`1.10` uint32); unverified here.
//                                               GH `xgv` does not name fields 9/10 (kept as unknown).
//   VEM 2 {1 {1 float}} = driving consumption   [3P OAL] sender: `consumption.driving.rate` = current
//     Wh/km (fixed32)                           Wh / range m × 1000. OAL audit: field 2.1 is a road-load
//                                               coefficient whose unit is unresolved. Unverified here.
//   Not sent: 1.1, 1.8 (GH: float battery temperature; OAL legacy nested reserve), 1.9, 1.11, 2.2,
//   2.3, 6, 7, 12 — no evidence for a value the EV profile holds. The 400 W auxiliary power of the
//   EV profile has no AA field with a W unit in any source; not sent.
//   Send timing                                 [3P OAL]: first model at once, then at most every
//                                               30 s. Here: on SensorRequest at once, then on change,
//                                               at most every `minGapMs`.

import Foundation

// MARK: - Wire

extension AAWire {
    static let sensorTypeFuel: UInt64 = 6
    static let sensorTypeVehicleEnergyModel: UInt64 = 23

    /// FuelData { 1 level %, 2 range km, 3 low_fuel }; every field optional.
    struct FuelData: Equatable, Sendable {
        var levelPercent: Int32?
        var rangeKm: Int32?
        var lowFuel: Bool?
        var isEmpty: Bool { levelPercent == nil && rangeKm == nil && lowFuel == nil }
    }

    /// VehicleEnergyModel { 1 { 3 {1 current Wh}, 4 {1 capacity Wh}, 10 charge W }, 2 { 1 {1 Wh/km} } }.
    struct EnergyModel: Equatable, Sendable {
        var currentWh: Int32
        var capacityWh: Int32
        var chargePowerW: UInt32?
        var drivingWhPerKm: Float?
    }

    /// protobuf fixed32 float (wire type 5), little-endian IEEE-754.
    static func putFloatField(_ out: inout Data, _ field: UInt32, _ v: Float) {
        putVarint(&out, UInt64(field << 3 | 5))
        let b = v.bitPattern
        out.append(contentsOf: [UInt8(b & 0xff), UInt8(b >> 8 & 0xff), UInt8(b >> 16 & 0xff), UInt8(b >> 24 & 0xff)])
    }

    /// SensorBatch { fuel_data(6): [FuelData] }.
    static func sensorBatchFuel(_ d: FuelData) -> Data {
        var fd = Data()
        if let v = d.levelPercent { putInt32Field(&fd, 1, v) }
        if let v = d.rangeKm { putInt32Field(&fd, 2, v) }
        if let v = d.lowFuel { putVarintField(&fd, 3, v ? 1 : 0) }
        var o = Data(); putLenField(&o, 6, fd); return o
    }

    /// The VehicleEnergyModel message (the bytes gearhead forwards as CarSensorEvent 23).
    static func energyModel(_ m: EnergyModel) -> Data {
        var cur = Data(); putInt32Field(&cur, 1, m.currentWh)
        var cap = Data(); putInt32Field(&cap, 1, m.capacityWh)
        var info = Data()
        putLenField(&info, 3, cur)
        putLenField(&info, 4, cap)
        if let w = m.chargePowerW { putVarintField(&info, 10, UInt64(w)) }
        var o = Data(); putLenField(&o, 1, info)
        if let r = m.drivingWhPerKm {
            var rate = Data(); putFloatField(&rate, 1, r)
            var load = Data(); putLenField(&load, 1, rate)
            putLenField(&o, 2, load)
        }
        return o
    }

    /// SensorBatch { vehicle_energy_model_data(23): [VehicleEnergyModel] }.
    static func sensorBatchEnergyModel(_ m: EnergyModel) -> Data {
        var o = Data(); putLenField(&o, 23, energyModel(m)); return o
    }
}

// MARK: - Declaration and values

enum AAEV {
    /// Sensor types declared when the option is effective, in declaration order.
    static let types: [UInt64] = [AAWire.sensorTypeFuel, AAWire.sensorTypeVehicleEnergyModel]

    /// DHU `gal::FuelType`. Diesel → DIESEL_2 (4) is this app's choice among DIESEL_1/DIESEL_2/BIODIESEL.
    static func fuelType(_ e: EngineType) -> UInt64 {
        switch e {
        case .gasoline: return 1
        case .diesel: return 4
        case .cng: return 8
        case .electric: return 10
        }
    }

    /// DHU `gal::EvConnectorType`; nil = no AA value (GB/T DC: the enum has one GBT, [3P OAL] maps
    /// it to AC). NACS DC and AC both → TESLA_SUPERCHARGER (8), this app's choice.
    static func connectorType(_ c: ChargingConnector) -> UInt64? {
        switch c {
        case .j1772: return 1
        case .mennekes: return 2
        case .chademo: return 3
        case .ccs1: return 4
        case .ccs2: return 5
        case .gbtAC: return 9
        case .gbtDC: return nil
        case .nacsDC, .nacsAC: return 8
        }
    }

    struct Declaration: Equatable, Sendable {
        var sensorTypes: [UInt64] = []
        var fuelTypes: [UInt64] = []
        var connectorTypes: [UInt64] = []
        static let none = Declaration()
    }

    /// What service discovery declares. Empty unless `share` and the powertrain is electrified.
    /// Fuel types in canonical engine order; connector types in profile order, duplicates dropped.
    static func declaration(share: Bool, powertrain: Powertrain) -> Declaration {
        guard share, powertrain.isElectrified else { return .none }
        var conns: [UInt64] = []
        for c in powertrain.effectiveConnectors {
            if let v = connectorType(c.type), !conns.contains(v) { conns.append(v) }
        }
        return Declaration(sensorTypes: types, fuelTypes: powertrain.canonicalEngines.map(fuelType),
                           connectorTypes: conns)
    }

    /// FuelData from the profile: level = battery percent rounded, range = km rounded, low = rangeWarning.
    /// nil when none of the three is known.
    static func fuelData(_ p: EVProfile) -> AAWire.FuelData? {
        var d = AAWire.FuelData()
        if let pct = p.batteryPercent, pct.isFinite { d.levelPercent = Int32(min(100, max(0, pct.rounded()))) }
        if let r = p.rangeKm, r.isFinite, r >= 0, r <= Double(Int32.max) { d.rangeKm = Int32(r.rounded()) }
        d.lowFuel = p.lowRange
        return d.isEmpty ? nil : d
    }

    /// The energy model from the profile. nil without a positive current charge and capacity within
    /// int32. Wh/km = current Wh / range km, only within `EVRoutingJSON.consumptionRangeWhPerM`
    /// (the bound the CarPlay param 27 estimate applies).
    static func energyModel(_ p: EVProfile) -> AAWire.EnergyModel? {
        guard let cur = p.currentWh, let cap = p.capacityWh, cur > 0, cap > 0,
              cap <= UInt32(Int32.max) else { return nil }
        var m = AAWire.EnergyModel(currentWh: Int32(cur), capacityWh: Int32(cap))
        m.chargePowerW = p.chargePowerW
        if let r = p.rangeKm, EVRoutingJSON.flatConsumptionWhPerM(currentWh: Double(cur), rangeKm: r) != nil {
            m.drivingWhPerKm = Float(Double(cur) / r)
        }
        return m
    }
}

// MARK: - State machine

/// Which declared EV sensors the phone has started and what is due. Send rules: a SensorRequest
/// makes its type due at once (the current values, changed or not); afterwards a type is sent when
/// its encoded batch differs from the last one written, no sooner than `minGapMs` after the last
/// attempt. A failed write is retried on the same rule. No periodic resend of unchanged values.
struct AAEVFeed: Sendable {
    static func minGapMs(_ type: UInt64) -> UInt64 { type == AAWire.sensorTypeFuel ? 2_000 : 10_000 }

    enum Batch: Equatable, Sendable {
        case fuel(AAWire.FuelData)
        case energyModel(AAWire.EnergyModel)

        var type: UInt64 {
            switch self {
            case .fuel: return AAWire.sensorTypeFuel
            case .energyModel: return AAWire.sensorTypeVehicleEnergyModel
            }
        }

        var body: Data {
            switch self {
            case let .fuel(d): return AAWire.sensorBatchFuel(d)
            case let .energyModel(m): return AAWire.sensorBatchEnergyModel(m)
            }
        }
    }

    let declared: [UInt64]
    private(set) var started: Set<UInt64> = []
    private var immediate: Set<UInt64> = []
    private var lastAttemptMs: [UInt64: UInt64] = [:]
    private var lastWritten: [UInt64: Data] = [:]

    private(set) var starts = 0
    private(set) var fuelSent = 0
    private(set) var energyModelSent = 0
    /// Requests answered with nothing: the profile held no value for that type.
    private(set) var noData = 0
    private(set) var writeFailed = 0
    private(set) var lastFuel: AAWire.FuelData?
    private(set) var lastEnergyModel: AAWire.EnergyModel?

    init(declared: [UInt64]) { self.declared = declared.filter { AAEV.types.contains($0) } }

    var isStarted: Bool { !started.isEmpty }
    var startedTypes: [UInt64] { started.sorted() }

    /// A SensorRequest for `type`. false when this feed does not declare it.
    @discardableResult
    mutating func start(type: UInt64) -> Bool {
        guard declared.contains(type) else { return false }
        started.insert(type)
        immediate.insert(type)
        starts += 1
        return true
    }

    @discardableResult
    mutating func stop() -> [UInt64] {
        let was = startedTypes
        started.removeAll(); immediate.removeAll(); lastAttemptMs.removeAll(); lastWritten.removeAll()
        return was
    }

    /// The batches to send now from `profile`. `nowMs` is a monotonic clock.
    mutating func poll(nowMs: UInt64, profile: EVProfile) -> [Batch] {
        var out: [Batch] = []
        for t in startedTypes {
            let batch: Batch?
            if t == AAWire.sensorTypeFuel {
                batch = AAEV.fuelData(profile).map { .fuel($0) }
            } else {
                batch = AAEV.energyModel(profile).map { .energyModel($0) }
            }
            let now = immediate.contains(t)
            guard let batch else {
                if now { noData += 1; immediate.remove(t) }
                continue
            }
            if !now {
                guard batch.body != lastWritten[t] else { continue }
                if let last = lastAttemptMs[t], nowMs >= last, nowMs - last < Self.minGapMs(t) { continue }
            }
            immediate.remove(t)
            lastAttemptMs[t] = nowMs
            out.append(batch)
        }
        return out
    }

    /// The sender's outcome. Returns the 1-based count of that batch kind when written.
    @discardableResult
    mutating func noteWrite(_ b: Batch, written: Bool) -> Int? {
        guard written else { writeFailed += 1; return nil }
        lastWritten[b.type] = b.body
        switch b {
        case let .fuel(d):
            fuelSent += 1; lastFuel = d
            return fuelSent
        case let .energyModel(m):
            energyModelSent += 1; lastEnergyModel = m
            return energyModelSent
        }
    }

    // MARK: Log lines

    static func startLine(type: UInt64) -> String { "AA EV sensor start type=\(type)" }
    static func stopLine(type: UInt64) -> String { "AA EV sensor stop type=\(type)" }

    static func sentLine(_ b: Batch, count: Int) -> String {
        func o<T>(_ v: T?) -> String { v.map { "\($0)" } ?? "none" }
        switch b {
        case let .fuel(d):
            return "AA EV FUEL sent #\(count) level=\(o(d.levelPercent))% range=\(o(d.rangeKm))km low=\(o(d.lowFuel))"
        case let .energyModel(m):
            let rate = m.drivingWhPerKm.map { String(format: "%.2f", $0) } ?? "none"
            return "AA EV VEHICLE_ENERGY_MODEL sent #\(count) current=\(m.currentWh)Wh capacity=\(m.capacityWh)Wh "
                + "charge=\(o(m.chargePowerW))W whPerKm=\(rate) bytes=\(AAWire.energyModel(m).map { String(format: "%02x", $0) }.joined())"
        }
    }
}

// MARK: - Status (`get aa`, Vehicle Data window)

/// The live session's EV sensor state. Written by AASession.
final class AAEVStatus: @unchecked Sendable {
    static let shared = AAEVStatus()

    private let lock = NSLock()
    private var feed: AAEVFeed?
    private var sessionActive = false

    func publish(_ feed: AAEVFeed, active: Bool) {
        lock.lock(); self.feed = feed; sessionActive = active; lock.unlock()
    }

    func snapshot() -> (feed: AAEVFeed?, active: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (feed, sessionActive)
    }

    /// `shareEVData` / `wouldDeclare` describe the CURRENT profile; `profile` = the EV values now;
    /// the remaining keys the live (or last) session.
    func json(shareEVData: Bool, wouldDeclare: AAEV.Declaration, profile: EVProfile) -> [String: Any] {
        let (f, active) = snapshot()
        func n<T>(_ v: T?) -> Any { v.map { $0 as Any } ?? NSNull() }
        func fuelJSON(_ d: AAWire.FuelData?) -> Any {
            guard let d else { return NSNull() }
            return ["levelPercent": n(d.levelPercent), "rangeKm": n(d.rangeKm), "lowFuel": n(d.lowFuel)]
        }
        func vemJSON(_ m: AAWire.EnergyModel?) -> Any {
            guard let m else { return NSNull() }
            return ["currentWh": m.currentWh, "capacityWh": m.capacityWh, "chargePowerW": n(m.chargePowerW),
                    "drivingWhPerKm": n(m.drivingWhPerKm.map(Double.init)),
                    "hex": AAWire.energyModel(m).map { String(format: "%02x", $0) }.joined()]
        }
        return [
            "shareEVData": shareEVData,
            "wouldDeclare": ["sensorTypes": wouldDeclare.sensorTypes.map { Int($0) },
                             "fuelTypes": wouldDeclare.fuelTypes.map { Int($0) },
                             "connectorTypes": wouldDeclare.connectorTypes.map { Int($0) }],
            "nowFuel": fuelJSON(AAEV.fuelData(profile)),
            "nowEnergyModel": vemJSON(AAEV.energyModel(profile)),
            "sessionActive": active,
            "declared": (f?.declared ?? []).map { Int($0) },
            "startedTypes": (f?.startedTypes ?? []).map { Int($0) },
            "fuelSent": f?.fuelSent ?? 0,
            "energyModelSent": f?.energyModelSent ?? 0,
            "noData": f?.noData ?? 0,
            "writeFailed": f?.writeFailed ?? 0,
            "lastFuel": fuelJSON(f?.lastFuel),
            "lastEnergyModel": vemJSON(f?.lastEnergyModel),
        ]
    }
}
