// AALocationSensor.swift — Android Auto LOCATION / SPEED sensors fed from the host location source.
//
// Foundation-only (compiled by tests/run_tests.sh). Profile option `androidAuto.provideLocation`
// (default off). Off: nothing here reaches the wire and the ServiceDiscoveryResponse is byte-identical
// to the builder without this file.
//
// Wire facts and their source. "DHU" = Google Desktop Head Unit 2.0, arm64 Mach-O at
// `$ANDROID_HOME/extras/google/auto/desktop-head-unit` (the Android Auto authority named by
// docs/ops/03_REFERENCE_INDEX.md §F), read statically: symbol table + disassembly, not executed.
// "OAL" = OpenAutoLink (third party, [3P]); behaviour only.
//
//   SENSOR_LOCATION = 1, SENSOR_SPEED = 3     DHU `gal::SensorType_entries` (also 10 = NIGHT_MODE and
//                                             13 = DRIVING_STATUS_DATA, the two ids already in AAWire)
//   SensorBatch.location_data = field 1       DHU `SensorSource::reportLocationData` adds to the
//   SensorBatch.speed_data    = field 3       repeated field at batch+0x10 / `reportSpeedData` at
//                                             batch+0x40; `gal::SensorBatch::_InternalSerialize`
//                                             writes those as fields 1 and 3
//   LocationData fields 1-7, all varint       DHU `gal::LocationData::_InternalSerialize` (tags 0x08 …
//     1 u64  timestamp                        0x38): field 1 64-bit, 2/3/5/6/7 sign-extended int32,
//     2 i32  latitude  × 1e7  (degrees)       4 zero-extended uint32. Scale factors from
//     3 i32  longitude × 1e7  (degrees)       `LocationSensor::ReportLocation` (double constants 1e7,
//     4 u32  accuracy  × 1e3  (metres)        1e7, 1e3, 1e2, 1e3, 1e6; `fcvtzs` = truncate toward
//     5 i32  altitude  × 1e2  (metres)        zero). Units from the DHU console usage string
//     6 i32  speed     × 1e3  (m/s)           "lat long [accuracy(m)] [altitude(m)] [speed(m/s)]
//     7 i32  bearing   × 1e6  (degrees)       [bearing(degree)]". Fields 4-7 optional (has-bits).
//   LocationData.timestamp value              DHU passes 0 and still sets the field (`08 00`). A
//                                             non-zero value and its unit: [3P]/unverified (OAL sends
//                                             a millisecond value). `AA_LOCATION_TS=epoch_ms` selects
//                                             that for a bench run.
//   SpeedData field 1 = i32 speed × 1e3 (m/s) DHU `gal::SpeedData::_InternalSerialize` (tag 0x08),
//                                             `SpeedSensor::ReportSpeed` (× 1000), usage string
//                                             "Set the vehicle speed to the specified value (m/s)".
//                                             Fields 2 (bool) and 4 (int32) exist; not sent.
//   SensorRequest field 1 = type (int32),     DHU `gal::SensorRequest::_InternalSerialize` (tags 0x08,
//     field 2 = int64                         0x10). Field 2 name `min_update_period`: [3P] OAL proto.
//                                             Its UNIT: unverified — the DHU stores it and only tests
//                                             it against -1. A phone sent 3 for SPEED (2026-12-07).
//                                             Applied as milliseconds only within 100 ... 10000;
//                                             any other value -> 1000 ms.
//   No sensor stop message                    DHU `gal::SensorMessageId` has four names: REQUEST,
//                                             RESPONSE, BATCH, ERROR. A started sensor ends with the
//                                             session.
//   SensorSourceService.location_characterization   [3P] OAL only; not sent.

import Foundation

// MARK: - Wire

extension AAWire {
    static let sensorTypeLocation: UInt64 = 1
    static let sensorTypeSpeed: UInt64 = 3

    /// The scaled integers of one `LocationData`.
    struct LocationData: Equatable, Sendable {
        var timestamp: UInt64 = 0
        var latitudeE7: Int32
        var longitudeE7: Int32
        var accuracyE3: UInt32?
        var altitudeE2: Int32?
        var speedE3: Int32?
        var bearingE6: Int32?

        /// nil when the fix is not a valid position. Values scale by truncation toward zero (DHU);
        /// an optional value that is absent, not finite or outside its integer range is left out.
        init?(fix: GPSFix, timestamp: UInt64 = 0) {
            guard fix.isValid, let lat = AAWire.scaledInt32(fix.latitude, 1e7),
                  let lon = AAWire.scaledInt32(fix.longitude, 1e7) else { return nil }
            self.timestamp = timestamp
            latitudeE7 = lat
            longitudeE7 = lon
            if let a = fix.horizontalAccuracyM, a.isFinite, a >= 0, a * 1e3 <= Double(UInt32.max) {
                accuracyE3 = UInt32((a * 1e3).rounded(.towardZero))
            }
            altitudeE2 = fix.altitudeM.flatMap { AAWire.scaledInt32($0, 1e2) }
            speedE3 = fix.speedMps.flatMap { $0 >= 0 ? AAWire.scaledInt32($0, 1e3) : nil }
            bearingE6 = fix.headingDeg.flatMap { AAWire.scaledInt32($0, 1e6) }
        }

        init(timestamp: UInt64 = 0, latitudeE7: Int32, longitudeE7: Int32, accuracyE3: UInt32? = nil,
             altitudeE2: Int32? = nil, speedE3: Int32? = nil, bearingE6: Int32? = nil) {
            self.timestamp = timestamp
            self.latitudeE7 = latitudeE7
            self.longitudeE7 = longitudeE7
            self.accuracyE3 = accuracyE3
            self.altitudeE2 = altitudeE2
            self.speedE3 = speedE3
            self.bearingE6 = bearingE6
        }
    }

    /// `value × scale`, truncated toward zero; nil when not finite or outside Int32.
    static func scaledInt32(_ value: Double, _ scale: Double) -> Int32? {
        let v = (value * scale).rounded(.towardZero)
        guard v.isFinite, v >= Double(Int32.min), v <= Double(Int32.max) else { return nil }
        return Int32(v)
    }

    /// protobuf `int32`: a negative value is sign-extended to 64 bits (10-byte varint).
    static func putInt32Field(_ out: inout Data, _ field: UInt32, _ v: Int32) {
        putVarintField(&out, field, UInt64(bitPattern: Int64(v)))
    }

    /// SensorBatch { location_data(1): [LocationData] }.
    static func sensorBatchLocation(_ d: LocationData) -> Data {
        var ld = Data()
        putVarintField(&ld, 1, d.timestamp)
        putInt32Field(&ld, 2, d.latitudeE7)
        putInt32Field(&ld, 3, d.longitudeE7)
        if let v = d.accuracyE3 { putVarintField(&ld, 4, UInt64(v)) }
        if let v = d.altitudeE2 { putInt32Field(&ld, 5, v) }
        if let v = d.speedE3 { putInt32Field(&ld, 6, v) }
        if let v = d.bearingE6 { putInt32Field(&ld, 7, v) }
        var o = Data(); putLenField(&o, 1, ld); return o
    }

    /// SensorBatch { speed_data(3): [SpeedData { speed(1) = m/s × 1000 }] }.
    static func sensorBatchSpeed(speedE3: Int32) -> Data {
        var sd = Data(); putInt32Field(&sd, 1, speedE3)
        var o = Data(); putLenField(&o, 3, sd); return o
    }

    /// SensorRequest field 2 as a signed 64-bit value; nil when the field is absent.
    static func sensorRequestPeriod(_ body: Data) -> Int64? {
        getFieldVarint(body, 2).map { Int64(bitPattern: $0) }
    }

    /// The ServiceDiscoveryResponse for one capability: the call AASession makes.
    static func serviceDiscoveryResponse(for cap: AACapability) -> Data {
        serviceDiscoveryResponseFull(resolution: cap.resolution.rawValue, fps: cap.frameRate.rawValue,
                                     density: cap.density,
                                     widthMargin: cap.margins.w, heightMargin: cap.margins.h,
                                     tsW: cap.touchSize.w, tsH: cap.touchSize.h,
                                     name: cap.name,
                                     sinks: cap.audioSinks,
                                     driverPosition: cap.driverPosition,
                                     metadata: cap.metadata,
                                     hevc: cap.videoCodecHEVC,
                                     touchscreen: cap.declaresTouchscreen,
                                     extraSensorTypes: cap.locationSensorTypes + cap.evDeclaration.sensorTypes,
                                     fuelTypes: cap.evDeclaration.fuelTypes,
                                     evConnectorTypes: cap.evDeclaration.connectorTypes,
                                     uiConfig: cap.insetsPlan.uiConfig,
                                     cluster: cap.cluster)
    }
}

// MARK: - State machine

/// Which of the declared location-fed sensors the phone has started, and what is due.
struct AASensorFeed: Sendable {
    /// Period applied when the request carries none, or a value outside `minPeriodMs ... maxPeriodMs`.
    static let defaultPeriodMs = 1000
    /// A requested value below this is not applied. Device log 2026-12-07 (Pixel 10, gearhead
    /// 18.3): the SPEED request carried field 2 = 3, which is not a millisecond period; what the
    /// value encodes is unverified.
    static let minPeriodMs = 100
    /// A requested value above this is not applied (the unit of SensorRequest field 2 is unverified).
    static let maxPeriodMs = 10_000
    /// A fix older than this by its own `time` is not sent. Same bound as `LocationFeed.maxFixAge`.
    static let maxFixAge: TimeInterval = 3
    /// `LOCATION sent` is logged for #1 and every `logEvery`-th batch.
    static let logEvery = 10

    /// Sensor types this feed serves when declared, in declaration order.
    static let types: [UInt64] = [AAWire.sensorTypeLocation, AAWire.sensorTypeSpeed]

    enum Batch: Equatable, Sendable {
        case location(AAWire.LocationData, ageMs: Int)
        case speed(Int32)

        var type: UInt64 {
            switch self {
            case .location: return AAWire.sensorTypeLocation
            case .speed: return AAWire.sensorTypeSpeed
            }
        }

        var body: Data {
            switch self {
            case let .location(d, _): return AAWire.sensorBatchLocation(d)
            case let .speed(v): return AAWire.sensorBatchSpeed(speedE3: v)
            }
        }
    }

    /// Types declared in service discovery (empty = option off; `start` then refuses everything).
    let declared: [UInt64]
    /// Started type → applied period, ms.
    private(set) var started: [UInt64: Int] = [:]
    private var lastSlotMs: [UInt64: UInt64] = [:]

    private(set) var locationSent = 0
    private(set) var speedSent = 0
    /// Due slots skipped: fix older than `maxFixAge`.
    private(set) var staleRefused = 0
    /// Due slots skipped: no source, no fix, an invalid fix, or `gps off`.
    private(set) var noFix = 0
    private(set) var writeFailed = 0
    private(set) var starts = 0
    /// Age of the fix in the last LOCATION batch written, ms.
    private(set) var lastSentFixAgeMs: Int?

    init(declared: [UInt64]) { self.declared = declared.filter { Self.types.contains($0) } }

    var isStarted: Bool { !started.isEmpty }
    var startedTypes: [UInt64] { started.keys.sorted() }

    /// The period applied for a requested SensorRequest field-2 value read as milliseconds.
    static func periodMs(requested: Int64?) -> Int {
        guard let r = requested, r >= Int64(minPeriodMs), r <= Int64(maxPeriodMs) else { return defaultPeriodMs }
        return Int(r)
    }

    /// A SensorRequest for `type`. Returns the applied period, or nil when this feed does not
    /// declare the type. A repeated request replaces the period and makes the type due at once.
    @discardableResult
    mutating func start(type: UInt64, requestedPeriod: Int64?) -> Int? {
        guard declared.contains(type) else { return nil }
        let p = Self.periodMs(requested: requestedPeriod)
        started[type] = p
        lastSlotMs[type] = nil
        starts += 1
        return p
    }

    /// Session end. Returns the types that were started, ascending.
    @discardableResult
    mutating func stop() -> [UInt64] {
        let was = startedTypes
        started.removeAll()
        lastSlotMs.removeAll()
        return was
    }

    /// The batches to send now. `nowMs` is a monotonic clock, `now` the wall clock compared with
    /// `fix.time`. A due slot is consumed whether or not a usable fix exists. A SPEED slot with a
    /// usable fix that carries no speed sends nothing and counts nothing.
    mutating func poll(nowMs: UInt64, fix: GPSFix?, feedEnabled: Bool = true, now: Date,
                       timestamp: (GPSFix) -> UInt64 = { _ in 0 }) -> [Batch] {
        let due = startedTypes.filter { t in
            guard let last = lastSlotMs[t], let period = started[t] else { return true }
            return nowMs < last || nowMs - last >= UInt64(period)
        }
        guard !due.isEmpty else { return [] }
        for t in due { lastSlotMs[t] = nowMs }
        guard feedEnabled, let fix, fix.isValid else {
            noFix += 1
            return []
        }
        let age = now.timeIntervalSince(fix.time)
        guard age <= Self.maxFixAge else {
            staleRefused += 1
            return []
        }
        var out: [Batch] = []
        for t in due {
            if t == AAWire.sensorTypeLocation, let d = AAWire.LocationData(fix: fix, timestamp: timestamp(fix)) {
                out.append(.location(d, ageMs: max(0, Int((age * 1000).rounded()))))
            } else if t == AAWire.sensorTypeSpeed, let s = fix.speedMps, s >= 0, let v = AAWire.scaledInt32(s, 1e3) {
                out.append(.speed(v))
            }
        }
        return out
    }

    /// The sender's outcome for one batch. Returns the 1-based count of that batch kind when written.
    @discardableResult
    mutating func noteWrite(_ b: Batch, written: Bool) -> Int? {
        guard written else { writeFailed += 1; return nil }
        switch b {
        case let .location(_, ageMs):
            locationSent += 1
            lastSentFixAgeMs = ageMs
            return locationSent
        case .speed:
            speedSent += 1
            return speedSent
        }
    }

    static func shouldLog(count: Int) -> Bool { count == 1 || count % logEvery == 0 }

    // MARK: Log lines (the device-test strings)

    static func startLine(type: UInt64, periodMs: Int, requested: Int64?) -> String {
        "AA sensor start type=\(type) period=\(periodMs) (requested=\(requested.map(String.init) ?? "none"))"
    }

    static func stopLine(type: UInt64) -> String { "AA sensor stop type=\(type)" }

    static func locationLine(count: Int, fix: GPSFix, ageMs: Int, kind: LocationSourceKind?) -> String {
        func f(_ v: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", v) }
        let acc = fix.horizontalAccuracyM.map { f($0, 1) } ?? "none"
        var s = "AA sensor LOCATION sent #\(count) lat=\(f(fix.latitude, 6)) lon=\(f(fix.longitude, 6)) acc=\(acc) age=\(ageMs)"
        if let kind { s += Self.isSimulated(kind) ? " SIMULATED(\(kind.rawValue))" : " source=\(kind.rawValue)" }
        return s
    }

    /// A fixed point and a file replay are app-authored positions (decision D16).
    static func isSimulated(_ kind: LocationSourceKind?) -> Bool { kind == .fixed || kind == .file }
}

// MARK: - Status (`get aa`)

/// The live session's sensor feed state, published for `get aa`. Written by AASession.
final class AASensorStatus: @unchecked Sendable {
    static let shared = AASensorStatus()

    private let lock = NSLock()
    private var feed: AASensorFeed?
    private var sessionActive = false

    /// `feed` = the session's current state; `active` = false once the session ended (the counters
    /// of the ended session stay readable until the next one starts).
    func publish(_ feed: AASensorFeed, active: Bool) {
        lock.lock(); self.feed = feed; sessionActive = active; lock.unlock()
    }

    func clear() { lock.lock(); feed = nil; sessionActive = false; lock.unlock() }

    /// `provideLocation` / `wouldDeclare` describe the CURRENT profile; the remaining keys describe
    /// the live (or last) session. `reading` = the host location source right now.
    func json(provideLocation: Bool, wouldDeclare: [UInt64], reading: LocationFeedService.Reading,
              now: Date = Date()) -> [String: Any] {
        lock.lock(); let f = feed; let active = sessionActive; lock.unlock()
        var startedMap: [String: Any] = [:]
        if let f { for t in f.startedTypes { startedMap[String(t)] = f.started[t] ?? 0 } }
        let fixAge: Any = reading.fix.map { Int((now.timeIntervalSince($0.time) * 1000).rounded()) as Any } ?? NSNull()
        return [
            "provideLocation": provideLocation,
            "wouldDeclare": wouldDeclare.map { Int($0) },
            "sessionActive": active,
            "declared": (f?.declared ?? []).map { Int($0) },
            "started": startedMap,
            "startedTypes": (f?.startedTypes ?? []).map { Int($0) },
            "locationSent": f?.locationSent ?? 0,
            "speedSent": f?.speedSent ?? 0,
            "staleRefused": f?.staleRefused ?? 0,
            "noFix": f?.noFix ?? 0,
            "writeFailed": f?.writeFailed ?? 0,
            "lastSentFixAgeMs": f?.lastSentFixAgeMs.map { $0 as Any } ?? NSNull(),
            "lastFixAgeMs": fixAge,
            "maxFixAgeMs": Int(AASensorFeed.maxFixAge * 1000),
            "source": reading.kind?.rawValue ?? "none",
            "simulated": AASensorFeed.isSimulated(reading.kind),
            "feedEnabled": reading.feedEnabled,
        ]
    }
}
