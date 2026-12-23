// VehicleState.swift — value model of the vehicle data the Mac host can author for the phone.
//
// Foundation-only (compiled by tests/run_tests.sh). Plan item G6. `fix` feeds the iAP2
// LocationInformation path (LocationFeed.swift); the remaining fields are the simulated values of
// VehicleStatusUpdate (0xA101, AccessoryFeeds.swift).

import Foundation

/// One position fix. `time` is the source's own fix time (LocationFeed refuses a fix older than
/// `LocationFeed.maxFixAge` by this field).
struct GPSFix: Equatable, Sendable {
    /// Degrees, north positive.
    var latitude: Double
    /// Degrees, east positive.
    var longitude: Double
    /// Metres above mean sea level; nil = unknown (GGA altitude fields left empty).
    var altitudeM: Double?
    /// Metres per second; nil = unknown (RMC speed field left empty).
    var speedMps: Double?
    /// Degrees true, 0 ..< 360; nil = unknown (RMC course field left empty).
    var headingDeg: Double?
    /// nil = unknown (GGA HDOP field left empty).
    var hdop: Double?
    /// nil = unknown (GGA satellites field left empty).
    var satellites: Int?
    /// Horizontal accuracy, metres; nil = the source states none (fixed point, file replay). Read by
    /// the Android Auto location sensor only (AALocationSensor.swift); no NMEA field carries it.
    var horizontalAccuracyM: Double?
    var time: Date

    init(latitude: Double, longitude: Double, altitudeM: Double? = nil, speedMps: Double? = nil,
         headingDeg: Double? = nil, hdop: Double? = nil, satellites: Int? = nil,
         horizontalAccuracyM: Double? = nil, time: Date) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeM = altitudeM
        self.speedMps = speedMps
        self.headingDeg = headingDeg
        self.hdop = hdop
        self.satellites = satellites
        self.horizontalAccuracyM = horizontalAccuracyM
        self.time = time
    }

    /// Latitude within ±90, longitude within ±180, both finite.
    var isValid: Bool {
        latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180
    }
}

struct VehicleState: Equatable, Sendable {
    enum Gear: String, Sendable, CaseIterable { case park, reverse, neutral, drive }

    /// Last fix taken from the active location source.
    var fix: GPSFix?
    /// 0xA101 param 3 Range (km).
    var rangeKm: Double?
    /// 0xA101 param 11 RangeElectric (km).
    var rangeElectricKm: Double?
    /// 0xA101 param 30 MaxRangeElectric (km).
    var maxRangeElectricKm: Double?
    /// 0xA101 param 6 RangeWarning.
    var rangeWarning: Bool?
    /// 0xA101 param 4 OutsideTemperature (°C).
    var outsideTemperatureC: Double?
    /// 0xA101 param 24 DisplayedBatteryPercentage (percent; sent ×1000).
    var displayedBatteryPercent: Double?
    /// 0xA101 param 28 ActiveConnector (`VehicleStatusValues.connectorNames`).
    var activeConnector: String?
    var batteryMinKWh: Double?
    var batteryCurrentKWh: Double?
    var batteryMaxKWh: Double?
    var charging: Bool?
    /// Average battery-side charge power (kW) for the 0xA101 param 26 ChargingParameter flat
    /// estimate (`EVRoutingJSON.charging`). nil = the highest connector power the pushed Identify
    /// declares (param 20 subs 12-20).
    var chargePowerKW: Double?
    /// Raw 0xA101 param 26 ChargingParameter JSON sent instead of the flat estimate; nil = estimate.
    /// Accepted only when `EVRoutingJSON.validateOverride` passes.
    var chargingParameterJSON: String?
    /// Raw 0xA101 param 27 ConsumptionParameter JSON sent instead of the flat estimate; nil = estimate.
    var consumptionParameterJSON: String?
    var gear: Gear?
    /// Cruise-control target speed (km/h) for the VehicleDataProtocol DriverAssistance accessory
    /// (`VDPCatalog`); nil = none.
    var targetSpeedKmh: Double?
    /// DriverAssistance targetSpeedState 0…4 (`VDPCatalog.targetSpeedState`); nil = derived
    /// (3 active with a target speed, else 0 unavailable).
    var targetSpeedState: Int?
    /// Climate values of the VehicleDataProtocol Climate / Seat accessories (`VDPCatalog`, toggles
    /// `climate` and `climate.full`). nil = the advertised initial values are in force. The live
    /// instance is `VDPService`'s: phone writes, `veh set climate.<field>` and the Vehicle Data
    /// window change it there.
    var climate: ClimateState?
    /// Simulated tuner of the VehicleDataProtocol Media accessory (toggle `radio`). nil = the
    /// simulated defaults (`RadioState()`). The live instance is `VDPService`'s: phone controls,
    /// `veh set radio.<field>` and the Vehicle Data window change it there.
    var radio: RadioState?
    /// Cluster gauges (VehicleDataProtocol VehicleMotion / DriveState / `engine` accessories,
    /// `VDPCatalog`). Displayed speed, km/h; nil = the location fix speed.
    var speedKmh: Double?
    /// Engine speed, rpm; nil = derived from the displayed speed (`DriveSimulator.rpm`).
    var engineRpm: Double?
    /// DriveState gearPosition 0…10 shown after the transmission letter; nil = derived from the
    /// displayed speed in `drive` (`DriveSimulator.gear`), else 0.
    var gearPosition: Int?
    /// Fuel level, percent 0…100; nil = the advertised initial value.
    var fuelPercent: Double?
    /// Electric engine power, kW (negative = regeneration); nil = derived from the speed change
    /// in the demo drive, else none.
    var enginePowerKW: Double?
    /// When a non-position field was last written.
    var statusTime: Date?
}

/// Simulated drivetrain for the cluster gauges: a six-gear model mapping a speed to a gear and an
/// engine speed, and the demo drive (`veh demo on`). Values only; no vehicle source exists.
enum DriveSimulator {
    static let idleRpm = 800.0
    /// Engine speed right after / right before a shift.
    static let shiftLowRpm = 1300.0, shiftHighRpm = 3500.0
    /// Upper speed (km/h) of gears 1…5; the sixth has no upper bound.
    static let gearTopsKmh: [Double] = [20, 40, 60, 85, 110]

    /// Gear 1…6 for a speed (km/h).
    static func gear(forKmh v: Double) -> Int {
        (gearTopsKmh.firstIndex { v < $0 } ?? gearTopsKmh.count) + 1
    }

    /// Engine speed for a speed (km/h) in `gear`: idle at standstill, then linear within the gear
    /// from `shiftLowRpm` to `shiftHighRpm` (gear 1 from idle); gear 6 continues at gear 5's slope.
    static func rpm(forKmh v: Double, gear g: Int) -> Double {
        guard v.isFinite, v > 0.5 else { return idleRpm }
        let i = min(max(g, 1), gearTopsKmh.count + 1) - 1
        let lo = i == 0 ? 0 : gearTopsKmh[i - 1]
        let hi = i < gearTopsKmh.count ? gearTopsKmh[i] : lo + (gearTopsKmh[i - 1] - gearTopsKmh[i - 2])
        let start = i == 0 ? idleRpm : shiftLowRpm
        return (start + (v - lo) / (hi - lo) * (shiftHighRpm - start)).rounded()
    }

    /// Length of one demo cycle, seconds: stand 3, accelerate 0→120 km/h over 30, cruise 10,
    /// brake 120→0 over 15, stand 2.
    static let demoCycle = 60
    static let demoTopKmh = 120.0

    /// The demo drive at whole second `t` (the cluster gets one change per second):
    /// speed, gear (D with its position; P while standing at the cycle ends), rpm, power.
    static func demo(second t: Int) -> (kmh: Double, gear: VehicleState.Gear, position: Int, rpm: Double, powerKW: Double) {
        let s = ((t % demoCycle) + demoCycle) % demoCycle
        let kmh: Double, power: Double
        switch s {
        case ..<3: kmh = 0; power = 0
        case ..<33: kmh = Double(s - 3) / 30 * demoTopKmh; power = 60
        case ..<43: kmh = demoTopKmh; power = 20
        case ..<58: kmh = demoTopKmh - Double(s - 43) / 15 * demoTopKmh; power = -30
        default: kmh = 0; power = 0
        }
        let moving = kmh > 0.5
        let g = moving ? gear(forKmh: kmh) : 0
        return (kmh, s < 1 || s >= 58 ? .park : .drive, g, rpm(forKmh: kmh, gear: max(g, 1)), power)
    }

    /// `v` with the demo values of second `t` in the gauge fields.
    static func applyDemo(_ v: inout VehicleState, second t: Int) {
        let d = demo(second: t)
        v.speedKmh = d.kmh
        v.gear = d.gear
        v.gearPosition = d.position
        v.engineRpm = d.rpm
        v.enginePowerKW = d.powerKW
        if v.fuelPercent == nil { v.fuelPercent = 62 }
    }
}

/// Climate values (`VDPCatalog.climateFields` maps each to its iid). Defaults = the advertised
/// initial values. Temperatures °C; fan level 0…7; defrost level 0…1; seat level 0…2 (every range
/// [3P], `VDPCatalog`).
struct ClimateState: Equatable, Sendable {
    var hvacOn = true
    var acOn = true
    var maxAC = false
    var maxDefrost = false
    var driverOn = true
    var driverTargetC = 21.0
    var driverCurrentC = 21.0
    var passengerOn = true
    var passengerTargetC = 21.0
    var passengerCurrentC = 21.0
    var fanOn = true
    var fanLevel = 3
    var fanAuto = true
    var recirculation = false
    var autoClimate = true
    var zonesSynced = false
    /// `climate.full` only.
    var frontDefrost = 0
    var rearDefrost = 0
    var driverSeatLevel = 0
    var driverSeatOn = false
    var passengerSeatLevel = 0
    var passengerSeatOn = false
}

/// One simulated station. `id` is the `MediaItem` `identifier`.
struct RadioStation: Equatable, Sendable {
    var id: String
    var name: String
    var shortName: String
    /// kHz; nil for a DAB service.
    var frequencyKHz: Int?
    var ensemble = ""
}

/// Simulated tuner: two media sources (FM with a frequency, DAB with a service list), the station
/// list of each, the tuned station and whether it plays. No audio exists; only the values the
/// phone reads change.
struct RadioState: Equatable, Sendable {
    /// `MediaSource` `identifier` values ([3P] LIVI "FM" / "DAB").
    enum Source: String, CaseIterable, Sendable { case fm = "FM", dab = "DAB" }

    /// FM tuning range and step, kHz ([3P] LIVI 87 500 … 108 000 step 100).
    static let fmLowKHz = 87_500, fmHighKHz = 108_000, fmStepKHz = 100

    static let simulatedFM: [RadioStation] = [
        RadioStation(id: "fm-88500", name: "OCBM Test FM 88.5", shortName: "TEST 1", frequencyKHz: 88_500),
        RadioStation(id: "fm-94300", name: "OCBM Test FM 94.3", shortName: "TEST 2", frequencyKHz: 94_300),
        RadioStation(id: "fm-101700", name: "OCBM Test FM 101.7", shortName: "TEST 3", frequencyKHz: 101_700),
        RadioStation(id: "fm-106100", name: "OCBM Test FM 106.1", shortName: "TEST 4", frequencyKHz: 106_100),
    ]
    static let simulatedDAB: [RadioStation] = [
        RadioStation(id: "dab-1", name: "OCBM Test DAB One", shortName: "DAB 1", ensemble: "OCBM Mux"),
        RadioStation(id: "dab-2", name: "OCBM Test DAB Two", shortName: "DAB 2", ensemble: "OCBM Mux"),
        RadioStation(id: "dab-3", name: "OCBM Test DAB Three", shortName: "DAB 3", ensemble: "OCBM Mux"),
    ]

    var source: Source = .fm
    var fmFrequencyKHz = 88_500
    var fmStations: [RadioStation] = RadioState.simulatedFM
    var dabStations: [RadioStation] = RadioState.simulatedDAB
    /// Tuned station id per source; "" = none (an FM frequency without a listed station).
    var fmCurrent = "fm-88500"
    var dabCurrent = "dab-1"
    var playing = false

    func stations(_ s: Source) -> [RadioStation] { s == .fm ? fmStations : dabStations }
    func current(_ s: Source) -> String { s == .fm ? fmCurrent : dabCurrent }
    /// The tuned station of the selected source.
    var station: RadioStation? { stations(source).first { $0.id == current(source) } }

    /// FM: the frequency to the band and step; the station on it (if listed) becomes current.
    /// Returns false for a frequency outside the band.
    @discardableResult
    mutating func tune(frequencyKHz f: Int) -> Bool {
        guard (Self.fmLowKHz...Self.fmHighKHz).contains(f) else { return false }
        let stepped = Self.fmLowKHz + ((f - Self.fmLowKHz + Self.fmStepKHz / 2) / Self.fmStepKHz) * Self.fmStepKHz
        source = .fm
        fmFrequencyKHz = min(stepped, Self.fmHighKHz)
        fmCurrent = fmStations.first { $0.frequencyKHz == fmFrequencyKHz }?.id ?? ""
        return true
    }

    /// A listed station of `source` (the selected one when nil). Returns false when not listed.
    @discardableResult
    mutating func tune(identifier: String, source s: Source? = nil) -> Bool {
        let src = s ?? source
        guard let hit = stations(src).first(where: { $0.id == identifier }) else { return false }
        source = src
        if src == .fm {
            fmCurrent = hit.id
            if let f = hit.frequencyKHz { fmFrequencyKHz = f }
        } else {
            dabCurrent = hit.id
        }
        return true
    }

    /// `veh set radio.fmStations` / `.dabStations`: `default` = the simulated list; FM
    /// `<kHz>:<name>,…` (frequency inside the band, on the step), DAB `<name>,…`. Names are 1…64
    /// characters. nil = malformed. Ids: `fm-<kHz>` / `dab-<n>`.
    static func parseStations(_ text: String, fm: Bool) -> [RadioStation]? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t.lowercased() == "default" { return fm ? simulatedFM : simulatedDAB }
        var out: [RadioStation] = []
        for (n, raw) in t.split(separator: ",").enumerated() {
            let part = raw.trimmingCharacters(in: .whitespaces)
            if fm {
                let kv = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard kv.count == 2, let f = Int(kv[0]), (fmLowKHz...fmHighKHz).contains(f), (f - fmLowKHz) % fmStepKHz == 0,
                      (1...64).contains(kv[1].count), !out.contains(where: { $0.frequencyKHz == f }) else { return nil }
                out.append(RadioStation(id: "fm-\(f)", name: kv[1], shortName: String(kv[1].prefix(8)), frequencyKHz: f))
            } else {
                guard (1...64).contains(part.count) else { return nil }
                out.append(RadioStation(id: "dab-\(n + 1)", name: part, shortName: String(part.prefix(8)), ensemble: "OCBM Mux"))
            }
        }
        return out.isEmpty || out.count > 32 ? nil : out
    }

    /// Next / previous listed station of the selected source (wraps); FM without a current
    /// station goes to the next / previous listed frequency.
    mutating func step(_ by: Int) {
        let list = stations(source)
        guard !list.isEmpty else { return }
        let i: Int
        if let at = list.firstIndex(where: { $0.id == current(source) }) {
            i = (at + by % list.count + list.count) % list.count
        } else if source == .fm {
            let sorted = list.enumerated().compactMap { e in e.element.frequencyKHz.map { (e.offset, $0) } }
            let pick = by > 0 ? sorted.first { $0.1 > fmFrequencyKHz } ?? sorted.first
                              : sorted.last { $0.1 < fmFrequencyKHz } ?? sorted.last
            i = pick?.0 ?? 0
        } else {
            i = 0
        }
        tune(identifier: list[i].id)
    }
}

/// The EV values both projections send, derived from one `VehicleState`: CarPlay 0xA101 params
/// 22/23/26/27 (`VehicleStatusValues`, AccessoryFeeds.swift) and the Android Auto FUEL (6) and
/// VEHICLE_ENERGY_MODEL (23) sensors (AA/AAEVSensor.swift).
struct EVProfile: Equatable, Sendable {
    /// Battery charge now, Wh. nil when unset, not finite, negative, above `UInt32.max`, or above
    /// `capacityWh`.
    var currentWh: UInt32?
    /// Battery charge at full, Wh (`batteryMaxKWh`).
    var capacityWh: UInt32?
    /// Remaining range, km, as stored: `rangeElectricKm`, else `rangeKm`.
    var rangeKm: Double?
    /// Battery percent 0 ... 100: `displayedBatteryPercent`, else `currentWh / capacityWh × 100`.
    var batteryPercent: Double?
    /// `rangeWarning`.
    var lowRange: Bool?
    /// Charge power, W: `chargePowerKW × 1000` when set (nil when that is not a positive finite
    /// value within UInt32), else `fallbackChargePowerW` (the highest declared connector power).
    var chargePowerW: UInt32?
    /// Auxiliary power, W (`EVRoutingJSON.defaultAuxiliaryPowerW`, [3P egmp] default).
    var auxiliaryPowerW: UInt32 = EVRoutingJSON.defaultAuxiliaryPowerW

    init(_ s: VehicleState, fallbackChargePowerW: UInt32? = nil) {
        func wh(_ kWh: Double?) -> UInt32? {
            guard let kWh, kWh.isFinite, kWh >= 0, kWh * 1000 <= Double(UInt32.max) else { return nil }
            return UInt32((kWh * 1000).rounded())
        }
        capacityWh = wh(s.batteryMaxKWh)
        currentWh = wh(s.batteryCurrentKWh)
        if let c = currentWh, let m = capacityWh, c > m { currentWh = nil }
        rangeKm = s.rangeElectricKm ?? s.rangeKm
        if let p = s.displayedBatteryPercent, p.isFinite, p >= 0, p <= 100 {
            batteryPercent = p
        } else if let c = currentWh, let m = capacityWh, m > 0 {
            batteryPercent = Double(c) / Double(m) * 100
        }
        lowRange = s.rangeWarning
        chargePowerW = fallbackChargePowerW
        if let kw = s.chargePowerKW {
            chargePowerW = kw.isFinite && kw > 0 && kw * 1000 <= Double(UInt32.max) ? UInt32((kw * 1000).rounded()) : nil
        }
    }

    init() {}
}
