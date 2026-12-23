// Android Auto LOCATION / SPEED sensor tests (profile option `androidAuto.provideLocation`):
// SensorBatch / LocationData / SpeedData encoder bytes, SensorRequest period, start/stop state
// machine, fix freshness, and ServiceDiscoveryResponse byte identity with the option off.
// Entry point: `runAALocationTests()`, called from tests/main.swift.
//
// Field numbers, types, scale factors and units: see the header of AA/AALocationSensor.swift.
// Expected byte strings were produced by an independent protobuf encoder, not by AAWire.

import Foundation

private func hx(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

/// ServiceDiscoveryResponse bytes produced by the builder BEFORE `extraSensorTypes` existed
/// (captured from that source, 2026-12-07).
enum SDGolden {
    /// `serviceDiscoveryResponseFull(resolution: 1, fps: 2, density: 160, tsW: 800, tsH: 480)`
    static let defaults =
        "0a1308031a0f0803220b080110021800200028a0010a320808222e080108020803080408050806081308140815081608" +
        "170854085508570858087e087f08808004120608a00610e0030a0c080112080a02080d0a02080a0a1208041a0e080110" +
        "031a080880f702101018020a1208051a0e080110011a080880f702101018010a1208061a0e080110021a080880f70210" +
        "1018010a0f08092a0b0801120708807d101018013002720c4361726c696e6b204f43424d78008a01270a074361726c69" +
        "6e6b12044f43424d2a074361726c696e6b320d6361726c696e6b2d6d61636f73"
    /// resolution 4, fps 1, density 240, margins 0x416, ts 2560x1024, name "Bench HU", telephony sink
    /// table at 16 kHz voice, driver right, metadata .all, hevc, no touchscreen.
    static let everyBranch =
        "0a1608031a120807220e08041001180020a00328f00150070a2a08082226080108020803080408050806081308140815" +
        "081608170854085508570858087e087f088080040a0c080112080a02080d0a02080a0a1208041a0e080110031a080880" +
        "f702101018020a1108051a0d080110011a0708807d101018010a1108061a0d080110021a0708807d101018010a110802" +
        "1a0d080110041a0708807d101018010a0f08092a0b0801120708807d101018010a04080a4a000a13080b420f08e80710" +
        "011a0808800110800118200a04080c52003001720d42656e6368204855204f43424d78008a01290a0842656e63682048" +
        "5512044f43424d2a0842656e6368204855320d6361726c696e6b2d6d61636f73"
    /// `AACapability(profile: .default, adapter: .default)` rendered with the session's arguments.
    static let defaultProfile =
        "0a1308031a0f0803220b080310011800200028a0010a320808222e080108020803080408050806081308140815081608" +
        "170854085508570858087e087f08808004120608800f10b8080a0c080112080a02080d0a02080a0a1208041a0e080110" +
        "031a080880f702101018020a1208051a0e080110011a080880f702101018010a1208061a0e080110021a080880f70210" +
        "1018010a0f08092a0b0801120708807d101018010a04080a4a000a13080b420f08e80710011a0808800110800118200a" +
        "04080c5200300272174361724c696e6b205769646573637265656e204f43424d78008a013d0a124361724c696e6b2057" +
        "69646573637265656e12044f43424d2a124361724c696e6b205769646573637265656e320d6361726c696e6b2d6d6163" +
        "6f73"
    /// The sensor channel descriptor in all three: id 1, sensors [13, 10].
    static let sensorOff = "0a0c080112080a02080d0a02080a"
    /// The same descriptor with types 1 and 3 appended.
    static let sensorOn = "0a14080112100a02080d0a02080a0a0208010a020803"
}

func runAALocationTests() {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    section("AA location — ServiceDiscoveryResponse byte identity (option off)")
    do {
        check(hx(AAWire.serviceDiscoveryResponseFull(resolution: 1, fps: 2, density: 160, tsW: 800, tsH: 480))
                == SDGolden.defaults, "builder defaults == pre-change bytes")
        check(hx(AAWire.serviceDiscoveryResponseFull(resolution: 4, fps: 1, density: 240, widthMargin: 0, heightMargin: 416,
                tsW: 2560, tsH: 1024, name: "Bench HU",
                sinks: AACapability.audioSinkTable(telephony: true, voiceRate: 16000),
                driverPosition: AACapability.driverPositionRight, metadata: .all, hevc: true, touchscreen: false))
                == SDGolden.everyBranch, "every optional branch == pre-change bytes")
        check(hx(AAWire.serviceDiscoveryResponseFull(resolution: 1, fps: 2, density: 160, tsW: 800, tsH: 480,
                                                     extraSensorTypes: [])) == SDGolden.defaults,
              "explicit empty extraSensorTypes == pre-change bytes")
        // The remaining checks render a profile; AA_* bench levers change that rendering.
        let env = ProcessInfo.processInfo.environment
        if env.keys.contains(where: { $0.hasPrefix("AA_") }) {
            check(true, "profile-rendered identity skipped: AA_* environment lever set")
        } else {
            check(AndroidAutoExtensions().provideLocation == false, "profile default provideLocation = false")
            check(VehicleProfile.default.androidAuto.provideLocation == false, "default profile: provideLocation off")
            let cap = AACapability(profile: .default, adapter: .default, warn: { _ in })
            check(cap.provideLocation == false && cap.locationSensorTypes.isEmpty, "default capability declares no location-fed sensor")
            check(hx(AAWire.serviceDiscoveryResponse(for: cap)) == SDGolden.defaultProfile,
                  "default profile through serviceDiscoveryResponse(for:) == pre-change bytes")
            check(!cap.negotiationNotes.contains(where: { $0.contains("provideLocation") }), "option off adds no negotiation note")

            var p = VehicleProfile.default
            p.androidAuto.provideLocation = true
            let on = AACapability(profile: p, adapter: .default, warn: { _ in })
            check(on.provideLocation && on.locationSensorTypes == [1, 3], "option on: types 1 (LOCATION) and 3 (SPEED)")
            check(on.negotiationNotes.contains(where: { $0.contains("provideLocation") }), "option on is recorded as a negotiation note")
            let parts = SDGolden.defaultProfile.components(separatedBy: SDGolden.sensorOff)
            check(parts.count == 2, "pre-change bytes hold the sensor descriptor once")
            check(hx(AAWire.serviceDiscoveryResponse(for: on)) == parts.joined(separator: SDGolden.sensorOn),
                  "option on changes only the sensor descriptor: [13, 10] -> [13, 10, 1, 3]")

            // The option survives the profile document and is absent-tolerant.
            var doc = VehicleProfileDocument()
            doc.vehicle.androidAuto.provideLocation = true
            if let data = try? VehicleProfileDocument.encode(doc), let back = try? VehicleProfileDocument.decode(data) {
                check(back.vehicle.androidAuto.provideLocation, "provideLocation round-trips through the profile document")
            } else {
                check(false, "profile document with provideLocation encodes and decodes")
            }
            let legacy = Data("{\"schemaVersion\":1,\"vehicle\":{\"androidAuto\":{\"preferHEVC\":true}}}".utf8)
            if let old = try? VehicleProfileDocument.decode(legacy) {
                check(old.vehicle.androidAuto.preferHEVC && !old.vehicle.androidAuto.provideLocation,
                      "a document without the key decodes with provideLocation off")
            } else {
                check(false, "a document without provideLocation decodes")
            }
        }
        check(Feature.powertrain.exclusiveKeys(on: .androidAuto) == ["aaProvideLocation", "aaShareEVData"], "key registered under powertrain ▸ Android Auto")
    }

    section("AA location — LocationData / SpeedData / SensorBatch encoder bytes")
    do {
        check(AAWire.sensorTypeLocation == 1 && AAWire.sensorTypeSpeed == 3, "SENSOR_LOCATION = 1, SENSOR_SPEED = 3")
        // lat 37.5, lon -122.25, nothing optional, timestamp 0: 08 00 | 10 <375000000> | 18 <-1222500000 as 10-byte varint>
        let minimal = GPSFix(latitude: 37.5, longitude: -122.25, time: t0)
        let dMin = AAWire.LocationData(fix: minimal)
        check(dMin == AAWire.LocationData(latitudeE7: 375_000_000, longitudeE7: -1_222_500_000), "degrees x 1e7, optional fields absent")
        check(dMin.map { hx(AAWire.sensorBatchLocation($0)) } == "0a13080010c097e8b20118e0c288b9fbffffffff01",
              "SensorBatch{1: LocationData{1 ts=0, 2 lat_e7, 3 lon_e7}}; negative int32 sign-extended")
        // Every field: accuracy 5.5 m, altitude 12.25 m, speed 13.5 m/s, bearing 90.5 deg, timestamp 1700000000000.
        let full = GPSFix(latitude: 37.5, longitude: -122.25, altitudeM: 12.25, speedMps: 13.5, headingDeg: 90.5,
                          horizontalAccuracyM: 5.5, time: t0)
        let dFull = AAWire.LocationData(fix: full, timestamp: 1_700_000_000_000)
        check(dFull == AAWire.LocationData(timestamp: 1_700_000_000_000, latitudeE7: 375_000_000, longitudeE7: -1_222_500_000,
                                           accuracyE3: 5500, altitudeE2: 1225, speedE3: 13500, bearingE6: 90_500_000),
              "accuracy m x 1e3, altitude m x 1e2, speed m/s x 1e3, bearing deg x 1e6")
        check(dFull.map { hx(AAWire.sensorBatchLocation($0)) }
                == "0a260880d095ffbc3110c097e8b20118e0c288b9fbffffffff0120fc2a28c90930bc6938a0d7932b",
              "all seven LocationData fields, tags 08 10 18 20 28 30 38")
        // Southern / eastern hemisphere and a negative altitude.
        let south = GPSFix(latitude: -33.5, longitude: 151.25, altitudeM: -3.5, time: t0)
        check(AAWire.LocationData(fix: south).map { hx(AAWire.sensorBatchLocation($0)) }
                == "0a1e080010c09ca1e0feffffffff0118a0d69bd10528a2fdffffffffffffff01",
              "negative latitude and altitude are 10-byte varints")
        // Truncation toward zero, not rounding.
        check(AAWire.scaledInt32(1.99999999, 1e7) == 19_999_999 && AAWire.scaledInt32(-1.99999999, 1e7) == -19_999_999,
              "scaling truncates toward zero")
        check(AAWire.scaledInt32(.nan, 1e7) == nil && AAWire.scaledInt32(.infinity, 1) == nil && AAWire.scaledInt32(3e9, 1) == nil,
              "non-finite or out-of-range value -> nil")
        // Invalid fixes and unusable optionals.
        check(AAWire.LocationData(fix: GPSFix(latitude: 91, longitude: 0, time: t0)) == nil, "latitude 91 -> no LocationData")
        check(AAWire.LocationData(fix: GPSFix(latitude: .nan, longitude: 0, time: t0)) == nil, "NaN latitude -> no LocationData")
        let odd = AAWire.LocationData(fix: GPSFix(latitude: 1, longitude: 2, altitudeM: .infinity, speedMps: -1,
                                                  headingDeg: .nan, horizontalAccuracyM: -1, time: t0))
        check(odd == AAWire.LocationData(latitudeE7: 10_000_000, longitudeE7: 20_000_000), "unusable optional values are left out")
        check(AAWire.LocationData(fix: GPSFix(latitude: 90, longitude: -180, time: t0))
                == AAWire.LocationData(latitudeE7: 900_000_000, longitudeE7: -1_800_000_000), "range limits fit int32")

        check(hx(AAWire.sensorBatchSpeed(speedE3: 13500)) == "1a0308bc69", "SensorBatch{3: SpeedData{1: 13500}} = 13.5 m/s")
        check(hx(AAWire.sensorBatchSpeed(speedE3: 0)) == "1a020800", "SpeedData speed 0")

        // SensorRequest { 1 type, 2 period }.
        check(AAWire.getFieldVarint(Data([0x08, 0x01, 0x10, 0xe8, 0x07]), 1) == 1
                && AAWire.sensorRequestPeriod(Data([0x08, 0x01, 0x10, 0xe8, 0x07])) == 1000, "SensorRequest{1, 1000}")
        check(AAWire.sensorRequestPeriod(Data([0x08, 0x03, 0x10, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01])) == -1,
              "SensorRequest period -1 (10-byte varint)")
        check(AAWire.sensorRequestPeriod(Data([0x08, 0x01])) == nil, "SensorRequest without field 2 -> nil")
        check(AAWire.sensorRequestPeriod(Data([0x10])) == nil, "truncated SensorRequest -> nil")
    }

    section("AA location — requested period")
    do {
        check(AASensorFeed.periodMs(requested: nil) == 1000, "absent -> 1000 ms")
        check(AASensorFeed.periodMs(requested: 0) == 1000 && AASensorFeed.periodMs(requested: -1) == 1000, "0 / -1 -> 1000 ms")
        check(AASensorFeed.periodMs(requested: 250) == 250 && AASensorFeed.periodMs(requested: 5000) == 5000, "250 and 5000 applied")
        check(AASensorFeed.periodMs(requested: 3) == 1000 && AASensorFeed.periodMs(requested: 99) == 1000
                && AASensorFeed.periodMs(requested: 100) == 100, "below 100 (device-observed 3) -> 1000 ms; 100 applied")
        check(AASensorFeed.periodMs(requested: 10_000) == 10_000 && AASensorFeed.periodMs(requested: 10_001) == 1000,
              "above 10000 -> 1000 ms")
        check(AASensorFeed.periodMs(requested: 1_000_000_000) == 1000 && AASensorFeed.periodMs(requested: .max) == 1000,
              "a nanosecond-scale value -> 1000 ms")
    }

    section("AA location — start / stop state machine")
    do {
        var off = AASensorFeed(declared: [])
        check(off.start(type: 1, requestedPeriod: 1000) == nil && !off.isStarted, "option off: a LOCATION request starts nothing")
        check(off.poll(nowMs: 0, fix: GPSFix(latitude: 1, longitude: 2, time: t0), now: t0).isEmpty, "option off: poll returns nothing")

        var f = AASensorFeed(declared: [1, 3, 10, 13, 99])
        check(f.declared == [1, 3], "only LOCATION and SPEED are served by this feed")
        check(f.start(type: 13, requestedPeriod: nil) == nil && f.start(type: 10, requestedPeriod: nil) == nil,
              "driving status / night mode are not this feed's types")
        let fix = { (t: Date) in GPSFix(latitude: 37.5, longitude: -122.25, speedMps: 13.5, time: t) }
        check(f.poll(nowMs: 0, fix: fix(t0), now: t0).isEmpty && f.noFix == 0, "nothing is sent before a SensorRequest")
        check(f.start(type: 1, requestedPeriod: nil) == 1000 && f.startedTypes == [1], "LOCATION started at the 1 Hz default")
        let first = f.poll(nowMs: 5000, fix: fix(t0), now: t0)
        check(first == [.location(AAWire.LocationData(latitudeE7: 375_000_000, longitudeE7: -1_222_500_000, speedE3: 13500), ageMs: 0)],
              "first slot is due at once")
        check(f.poll(nowMs: 5999, fix: fix(t0), now: t0).isEmpty, "not due 999 ms later")
        check(f.poll(nowMs: 6000, fix: fix(t0), now: t0).count == 1, "due 1000 ms later")
        check(f.start(type: 3, requestedPeriod: 3) == 1000 && f.started[3] == 1000, "device-observed request value 3 -> 1000 ms")
        check(f.start(type: 3, requestedPeriod: 500) == 500 && f.startedTypes == [1, 3], "SPEED started at 500 ms")
        check(f.poll(nowMs: 6100, fix: fix(t0), now: t0) == [.speed(13500)], "SPEED due at once, LOCATION not yet")
        check(f.poll(nowMs: 6600, fix: fix(t0), now: t0) == [.speed(13500)], "SPEED every 500 ms")
        let both = f.poll(nowMs: 7100, fix: fix(t0), now: t0)
        check(both.map(\.type) == [1, 3], "both due: LOCATION then SPEED")
        check(f.poll(nowMs: 7600, fix: GPSFix(latitude: 1, longitude: 2, time: t0), now: t0).isEmpty,
              "SPEED slot with a fix that has no speed sends nothing")
        check(f.noFix == 0 && f.staleRefused == 0, "a missing speed is not counted as no-fix or stale")
        // A repeated request replaces the period and is due at once.
        check(f.start(type: 1, requestedPeriod: 2000) == 2000 && f.started[1] == 2000, "repeated request replaces the period")
        check(f.poll(nowMs: 7601, fix: fix(t0), now: t0).map(\.type) == [1], "re-requested LOCATION is due at once")
        check(f.poll(nowMs: 9600, fix: fix(t0), now: t0).map(\.type) == [3], "LOCATION now waits 2000 ms")
        check(f.starts == 4, "four accepted starts counted")
        // Monotonic clock going backwards makes a slot due instead of stalling it.
        check(f.poll(nowMs: 10, fix: fix(t0), now: t0).map(\.type) == [1, 3], "clock regression -> due")

        // Write accounting and log throttle.
        var w = AASensorFeed(declared: [1, 3])
        w.start(type: 1, requestedPeriod: nil)
        let b = AASensorFeed.Batch.location(AAWire.LocationData(latitudeE7: 1, longitudeE7: 2), ageMs: 120)
        check(w.noteWrite(b, written: false) == nil && w.locationSent == 0 && w.writeFailed == 1, "failed write counted, not sent")
        check(w.noteWrite(b, written: true) == 1 && w.locationSent == 1 && w.lastSentFixAgeMs == 120, "written LOCATION counted with its fix age")
        check(w.noteWrite(.speed(1), written: true) == 1 && w.speedSent == 1 && w.locationSent == 1, "SPEED counted separately")
        check([1, 2, 9, 10, 11, 20].map(AASensorFeed.shouldLog(count:)) == [true, false, false, true, false, true],
              "LOCATION logged for #1 and every 10th")

        // Stop.
        check(f.stop() == [1, 3] && !f.isStarted, "stop returns the started types")
        check(f.stop().isEmpty, "second stop returns nothing")
        check(f.poll(nowMs: 99_999, fix: fix(t0), now: t0).isEmpty, "nothing is sent after stop")
        check(w.stop() == [1] && w.locationSent == 1, "counters survive stop")
    }

    section("AA location — fix freshness (never older than 3 s)")
    do {
        check(AASensorFeed.maxFixAge == 3 && AASensorFeed.maxFixAge == LocationFeed.maxFixAge, "bound = 3 s, same as the iAP2 feed")
        var f = AASensorFeed(declared: [1, 3])
        f.start(type: 1, requestedPeriod: 100)
        f.start(type: 3, requestedPeriod: 100)
        let fix = GPSFix(latitude: 37.5, longitude: -122.25, speedMps: 1, time: t0)
        let at3 = f.poll(nowMs: 0, fix: fix, now: t0.addingTimeInterval(3))
        check(at3.count == 2, "a fix exactly 3.000 s old is sent")
        if case let .location(_, ageMs)? = at3.first { check(ageMs == 3000, "age reported as 3000 ms") } else { check(false, "LOCATION batch first") }
        check(f.poll(nowMs: 100, fix: fix, now: t0.addingTimeInterval(3.001)).isEmpty && f.staleRefused == 1,
              "a fix 3.001 s old is refused for LOCATION and SPEED, counted once per slot")
        check(f.poll(nowMs: 150, fix: fix, now: t0.addingTimeInterval(3.001)).isEmpty && f.staleRefused == 1, "no recount before the next slot")
        check(f.poll(nowMs: 200, fix: fix, now: t0.addingTimeInterval(60)).isEmpty && f.staleRefused == 2, "still refused at 60 s")
        check(f.poll(nowMs: 300, fix: nil, now: t0).isEmpty && f.noFix == 1, "no fix: nothing sent, counted")
        check(f.poll(nowMs: 400, fix: GPSFix(latitude: 95, longitude: 0, time: t0), now: t0).isEmpty && f.noFix == 2, "invalid fix: nothing sent")
        check(f.poll(nowMs: 500, fix: fix, feedEnabled: false, now: t0).isEmpty && f.noFix == 3, "gps off: nothing sent")
        check(f.poll(nowMs: 600, fix: fix, now: t0).count == 2, "a fresh fix resumes sending")
        let future = f.poll(nowMs: 700, fix: fix, now: t0.addingTimeInterval(-1))
        if case let .location(_, ageMs)? = future.first { check(ageMs == 0, "a fix time ahead of the clock reports age 0") } else { check(false, "future fix sent") }

        // Sources: a fixed point is always current; a finished non-looping replay goes stale.
        if let fixed = FixedLocationSource(latitude: 37.5, longitude: -122.25, speedMps: 2, headingDeg: 45) {
            var g = AASensorFeed(declared: [1])
            g.start(type: 1, requestedPeriod: nil)
            let later = t0.addingTimeInterval(3600)
            let out = g.poll(nowMs: 0, fix: fixed.currentFix(now: later), now: later)
            check(out == [.location(AAWire.LocationData(latitudeE7: 375_000_000, longitudeE7: -1_222_500_000,
                                                        speedE3: 2000, bearingE6: 45_000_000), ageMs: 0)],
                  "fixed source: current fix with speed and bearing, no accuracy field")
        } else {
            check(false, "fixed source builds")
        }
        let track = LocationTrack(format: .gpx, points: [
            .init(t: 0, latitude: 10, longitude: 20), .init(t: 2, latitude: 10.001, longitude: 20)]).withDerivedMotion()
        let replay = FileReplayLocationSource(path: "mem", track: track, loops: false)
        replay.start(at: t0)
        var r = AASensorFeed(declared: [1])
        r.start(type: 1, requestedPeriod: 100)
        check(r.poll(nowMs: 0, fix: replay.currentFix(now: t0.addingTimeInterval(1)), now: t0.addingTimeInterval(1)).count == 1,
              "file replay in progress is sent")
        check(r.poll(nowMs: 100, fix: replay.currentFix(now: t0.addingTimeInterval(4.9)), now: t0.addingTimeInterval(4.9)).count == 1,
              "finished replay: last point still within 3 s of its end")
        check(r.poll(nowMs: 200, fix: replay.currentFix(now: t0.addingTimeInterval(5.1)), now: t0.addingTimeInterval(5.1)).isEmpty
                && r.staleRefused == 1, "finished replay: refused once its last point is older than 3 s")
    }

    section("AA location — log lines and get aa fields")
    do {
        check(AASensorFeed.startLine(type: 1, periodMs: 1000, requested: nil) == "AA sensor start type=1 period=1000 (requested=none)",
              "start line, no requested period")
        check(AASensorFeed.startLine(type: 3, periodMs: 500, requested: 500) == "AA sensor start type=3 period=500 (requested=500)", "start line")
        check(AASensorFeed.stopLine(type: 1) == "AA sensor stop type=1", "stop line")
        let fx = GPSFix(latitude: 37.5, longitude: -122.25, time: t0)
        check(AASensorFeed.locationLine(count: 10, fix: fx, ageMs: 12, kind: .fixed)
                == "AA sensor LOCATION sent #10 lat=37.500000 lon=-122.250000 acc=none age=12 SIMULATED(fixed)", "LOCATION line, fixed source flagged")
        check(AASensorFeed.locationLine(count: 1, fix: fx, ageMs: 0, kind: .file).hasSuffix(" SIMULATED(file)"), "file replay flagged SIMULATED")
        var acc = fx; acc.horizontalAccuracyM = 35
        check(AASensorFeed.locationLine(count: 1, fix: acc, ageMs: 7, kind: .coreLocation)
                == "AA sensor LOCATION sent #1 lat=37.500000 lon=-122.250000 acc=35.0 age=7 source=corelocation", "CoreLocation line carries accuracy, no flag")
        check(AASensorFeed.isSimulated(.fixed) && AASensorFeed.isSimulated(.file)
                && !AASensorFeed.isSimulated(.coreLocation) && !AASensorFeed.isSimulated(nil), "simulated = fixed or file")

        let status = AASensorStatus()
        let idle = status.json(provideLocation: false, wouldDeclare: [13, 10],
                               reading: .init(fix: nil, kind: nil, feedEnabled: true), now: t0)
        check(idle["provideLocation"] as? Bool == false && (idle["declared"] as? [Int]) == [] && (idle["startedTypes"] as? [Int]) == []
                && idle["locationSent"] as? Int == 0 && idle["lastFixAgeMs"] is NSNull && idle["sessionActive"] as? Bool == false
                && idle["source"] as? String == "none" && idle["simulated"] as? Bool == false, "no session, option off")
        var f = AASensorFeed(declared: [1, 3])
        f.start(type: 1, requestedPeriod: 250)
        for b in f.poll(nowMs: 0, fix: fx, now: t0.addingTimeInterval(0.4)) { f.noteWrite(b, written: true) }
        status.publish(f, active: true)
        let live = status.json(provideLocation: true, wouldDeclare: [13, 10, 1, 3],
                               reading: .init(fix: fx, kind: .fixed, feedEnabled: true), now: t0.addingTimeInterval(1.5))
        check((live["wouldDeclare"] as? [Int]) == [13, 10, 1, 3] && (live["declared"] as? [Int]) == [1, 3]
                && (live["startedTypes"] as? [Int]) == [1] && (live["started"] as? [String: Int]) == ["1": 250], "declared / started types and period")
        check(live["locationSent"] as? Int == 1 && live["lastSentFixAgeMs"] as? Int == 400 && live["lastFixAgeMs"] as? Int == 1500
                && live["sessionActive"] as? Bool == true, "sent count and fix ages")
        check(live["simulated"] as? Bool == true && live["source"] as? String == "fixed" && live["maxFixAgeMs"] as? Int == 3000, "source flagged simulated")
        check(JSONSerialization.isValidJSONObject(live) && JSONSerialization.isValidJSONObject(idle), "status is JSON-serialisable")
        f.stop()
        status.publish(f, active: false)
        let ended = status.json(provideLocation: true, wouldDeclare: [13, 10, 1, 3],
                                reading: .init(fix: nil, kind: .fixed, feedEnabled: true), now: t0)
        check((ended["startedTypes"] as? [Int]) == [] && ended["locationSent"] as? Int == 1 && ended["sessionActive"] as? Bool == false,
              "after the session: nothing started, counters kept")
    }

    section("AA start path — identity file resolution order")
    do {
        let support = "/Users/u/Library/Application Support/Carlink/headunit.p12"
        let checkout = "/Users/u/Documents/ocbm/host/aa-headunit/certs/headunit.p12"
        func resolve(_ env: [String: String], supportExists: Bool) -> String {
            AAIdentityFile.resolvePath(env: env, home: "/Users/u", checkoutRoot: "/Users/u/Documents/ocbm",
                                       exists: { $0 == support && supportExists })
        }
        check(AAIdentityFile.applicationSupportPath(home: "/Users/u") == support, "Application Support path")
        check(resolve(["AA_P12": "/tmp/x.p12"], supportExists: true) == "/tmp/x.p12", "1. AA_P12 wins over both")
        check(resolve(["AA_P12": "/tmp/x.p12"], supportExists: false) == "/tmp/x.p12", "1. AA_P12 is used as given, existing or not")
        check(resolve([:], supportExists: true) == support, "2. the Application Support copy when it exists")
        check(resolve(["AA_P12": ""], supportExists: true) == support, "an empty AA_P12 is ignored")
        check(resolve([:], supportExists: false) == checkout, "3. the checkout path last")
        var probed: [String] = []
        _ = AAIdentityFile.resolvePath(env: [:], home: "/Users/u", checkoutRoot: "/Users/u/Documents/ocbm",
                                       exists: { probed.append($0); return false })
        check(probed == [support], "only the Application Support path is probed; the checkout path is never touched while resolving")
        check(AAIdentityFile.isUnderProtectedFolder(checkout, home: "/Users/u")
                && AAIdentityFile.isUnderProtectedFolder("/Users/u/Desktop/a.p12", home: "/Users/u")
                && !AAIdentityFile.isUnderProtectedFolder(support, home: "/Users/u")
                && !AAIdentityFile.isUnderProtectedFolder("/Users/u/DocumentsX/a", home: "/Users/u"), "protected-folder detection")
    }

    section("AA start path — identity file read is bounded (TCC-blocked read)")
    do {
        // A reader that blocks until released: the shape of a read held by a privacy prompt.
        let gate = DispatchSemaphore(value: 0)
        let calls = NSLock(); nonisolated(unsafe) var readCount = 0
        let blocked = AAIdentityFile(reader: { _ in
            calls.lock(); readCount += 1; calls.unlock()
            gate.wait()
            return Data([1, 2, 3])
        })
        let t0 = Date()
        let first = blocked.load("/x/headunit.p12", timeout: 0.2)
        let waited = Date().timeIntervalSince(t0)
        check(first == .failure(.timedOut(path: "/x/headunit.p12", waited: 0.2)), "a blocked read returns timedOut, not a hang")
        check(AAIdentityFile.defaultTimeout == 2, "session start waits 2 s for the identity read")
        check(waited >= 0.19 && waited < 2, "the start path waited the timeout only (\(String(format: "%.2f", waited)) s)")
        check(blocked.isReading("/x/headunit.p12"), "the read is still outstanding")
        _ = blocked.load("/x/headunit.p12", timeout: 0.05)
        calls.lock(); let n1 = readCount; calls.unlock()
        check(n1 == 1, "a second start does not start a second blocked read")
        if case let .failure(why) = first {
            check(why.description.contains("Files and Folders") && why.description.contains("AA_P12"), "the failure names the consent setting and AA_P12")
            check(why.description.contains("TCC") && why.description.contains("Documents")
                    && why.description.contains("Library/Application Support/Carlink/headunit.p12"), "the failure names TCC, Documents and the preferred location")
        }
        gate.signal()   // the prompt is answered
        let after = blocked.load("/x/headunit.p12", timeout: 2)
        check(after == .success(Data([1, 2, 3])), "once the read returns, the next start has the bytes")
        check(!blocked.isReading("/x/headunit.p12"), "no read outstanding afterwards")
        check(blocked.load("/x/headunit.p12", timeout: 0) == .success(Data([1, 2, 3])), "cached: later starts do not read again")
        calls.lock(); let n2 = readCount; calls.unlock()
        check(n2 == 1, "one read in total")

        // Preload at launch, then a start.
        let pre = AAIdentityFile(reader: { _ in Data([9]) })
        pre.preload("/p")
        check(pre.load("/p", timeout: 2) == .success(Data([9])), "preload + load returns the bytes")

        // A missing file fails at once and is retried by the next start.
        nonisolated(unsafe) var present = false
        let flaky = AAIdentityFile(reader: { path in
            calls.lock(); let ok = present; calls.unlock()
            if ok { return Data([7]) }
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)
        })
        let t1 = Date()
        if case .failure(.unreadable(let path, _)) = flaky.load("/missing", timeout: 5) {
            check(path == "/missing" && Date().timeIntervalSince(t1) < 2, "an unreadable file fails at once, not after the timeout")
        } else {
            check(false, "an unreadable file is reported as unreadable")
        }
        calls.lock(); present = true; calls.unlock()
        check(flaky.load("/missing", timeout: 2) == .success(Data([7])), "a failed read is retried by the next start")

        // The real reader on a real file.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("aaid-\(UUID().uuidString).bin")
        try? Data([0xAA, 0xBB]).write(to: tmp)
        check(AAIdentityFile().load(tmp.path, timeout: 2) == .success(Data([0xAA, 0xBB])), "default reader reads a file")
        try? FileManager.default.removeItem(at: tmp)
    }
}
