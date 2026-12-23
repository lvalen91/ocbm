// Android Auto EV sensor tests (profile option `androidAuto.shareEVData`): FuelData /
// VehicleEnergyModel / SensorBatch encoder bytes, SensorSourceService fuel and connector fields,
// ServiceDiscoveryResponse byte identity with the option off, the shared EVProfile, and the
// request / change / rate-limit send rules. Entry point: `runAAEVTests()`, called from tests/main.swift.
//
// Field numbers and enum values: header of AA/AAEVSensor.swift. Expected byte strings were computed
// by hand from those field numbers (tag = field << 3 | wire type; varint; fixed32 LE float).

import Foundation

private func hx(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

private func evState(currentKWh: Double? = 50, maxKWh: Double? = 80, rangeKm: Double? = 250,
                     percent: Double? = nil, low: Bool? = nil, chargeKW: Double? = nil) -> VehicleState {
    var s = VehicleState()
    s.batteryCurrentKWh = currentKWh
    s.batteryMaxKWh = maxKWh
    s.rangeElectricKm = rangeKm
    s.displayedBatteryPercent = percent
    s.rangeWarning = low
    s.chargePowerKW = chargeKW
    return s
}

func runAAEVTests() {
    section("AA EV — FuelData / VehicleEnergyModel / SensorBatch encoder bytes")
    do {
        check(AAWire.sensorTypeFuel == 6 && AAWire.sensorTypeVehicleEnergyModel == 23, "SENSOR_FUEL = 6, VEHICLE_ENERGY_MODEL = 23")
        // 32 = field 6 len; 08 3e = level 62; 10 9b 02 = range 283; 18 00 = low false.
        check(hx(AAWire.sensorBatchFuel(.init(levelPercent: 62, rangeKm: 283, lowFuel: false))) == "3207083e109b021800",
              "SensorBatch{6: FuelData{1 62, 2 283, 3 false}}")
        check(hx(AAWire.sensorBatchFuel(.init(levelPercent: 100))) == "32020864", "FuelData level only")
        check(hx(AAWire.sensorBatchFuel(.init(lowFuel: true))) == "32021801", "FuelData low_fuel only")
        check(hx(AAWire.sensorBatchFuel(.init(rangeKm: -1))) == "320b10ffffffffffffffffff01", "negative int32 range is a 10-byte varint")
        // ba 01 = field 23 len. VEM: 0a 10 {1a 04 {08 d0 86 03 = 50000}, 22 04 {08 80 f1 04 = 80000},
        // 50 f0 93 09 = field 10 150000}, 12 07 {0a 05 {0d 00 00 48 43 = 200.0f}}.
        let full = AAWire.EnergyModel(currentWh: 50_000, capacityWh: 80_000, chargePowerW: 150_000, drivingWhPerKm: 200)
        check(hx(AAWire.energyModel(full)) == "0a101a0408d0860322040880f10450f0930912070a050d00004843",
              "VehicleEnergyModel{1{3{1 50000}, 4{1 80000}, 10 150000}, 2{1{1 200.0f}}}")
        check(hx(AAWire.sensorBatchEnergyModel(full)) == "ba011b0a101a0408d0860322040880f10450f0930912070a050d00004843",
              "SensorBatch{23: VehicleEnergyModel}, tag ba 01")
        check(hx(AAWire.sensorBatchEnergyModel(.init(currentWh: 1000, capacityWh: 2000)))
                == "ba010c0a0a1a0308e807220308d00f", "VEM without charge power and Wh/km")
        var f = Data(); AAWire.putFloatField(&f, 1, 137.5)
        check(hx(f) == "0d00800943", "fixed32 float 137.5 = 0x43098000 little-endian")
    }

    section("AA EV — declaration (fuel / connector enums) and SensorSourceService bytes")
    do {
        check(EngineType.allCases.map(AAEV.fuelType) == [1, 4, 10, 8], "gasoline 1, diesel 4, electric 10, cng 8")
        check(ChargingConnector.allCases.map(AAEV.connectorType) == [4, 5, 1, 3, 2, nil, 9, 8, 8],
              "ccs1 4, ccs2 5, j1772 1, chademo 3, mennekes 2, gbt_dc none, gbt_ac 9, nacs 8")
        let ev = Powertrain(engines: [.electric, .gasoline],
                            connectors: [ConnectorSpec(type: .ccs1, powerWatts: 150_000), ConnectorSpec(type: .j1772),
                                         ConnectorSpec(type: .nacsDC), ConnectorSpec(type: .nacsAC), ConnectorSpec(type: .gbtDC)])
        check(AAEV.declaration(share: false, powertrain: ev) == .none, "option off -> nothing")
        check(AAEV.declaration(share: true, powertrain: Powertrain(engines: [.gasoline])) == .none, "no electric engine -> nothing")
        check(AAEV.declaration(share: true, powertrain: ev)
                == AAEV.Declaration(sensorTypes: [6, 23], fuelTypes: [1, 10], connectorTypes: [4, 1, 8]),
              "PHEV: sensors 6,23; fuel 1,10 (canonical order); connectors 4,1,8 (dupes and gbt_dc dropped)")

        // Builder: empty fuel / connector lists write nothing.
        check(hx(AAWire.serviceDiscoveryResponseFull(resolution: 1, fps: 2, density: 160, tsW: 800, tsH: 480,
                                                     fuelTypes: [], evConnectorTypes: [])) == SDGolden.defaults,
              "builder with empty fuel/connector lists == pre-change bytes")
        let env = ProcessInfo.processInfo.environment
        if env.keys.contains(where: { $0.hasPrefix("AA_") }) {
            check(true, "profile-rendered identity skipped: AA_* environment lever set")
        } else {
            check(AndroidAutoExtensions().shareEVData == false && VehicleProfile.default.androidAuto.shareEVData == false,
                  "shareEVData default off")
            let cap = AACapability(profile: .default, adapter: .default, warn: { _ in })
            check(!cap.shareEVData && cap.evDeclaration == .none, "default capability declares no EV sensor")
            check(hx(AAWire.serviceDiscoveryResponse(for: cap)) == SDGolden.defaultProfile,
                  "default profile == pre-change ServiceDiscoveryResponse bytes")

            var p = VehicleProfile.default
            p.androidAuto.shareEVData = true
            let ice = AACapability(profile: p, adapter: .default, warn: { _ in })
            check(ice.evDeclaration == .none && hx(AAWire.serviceDiscoveryResponse(for: ice)) == SDGolden.defaultProfile,
                  "option on without an electric engine == pre-change bytes")
            check(ice.negotiationNotes.contains(where: { $0.contains("no electric engine") }), "that case is a negotiation note")

            p.powertrain = ev
            let on = AACapability(profile: p, adapter: .default, warn: { _ in })
            let parts = SDGolden.defaultProfile.components(separatedBy: SDGolden.sensorOff)
            check(parts.count == 2, "pre-change bytes hold the sensor descriptor once")
            // 0a 1e {08 01, 12 1a {[13] [10] [6] [23], 18 01, 18 0a, 20 04, 20 01, 20 08}}
            check(hx(AAWire.serviceDiscoveryResponse(for: on)) == parts.joined(
                    separator: "0a1e0801121a0a02080d0a02080a0a0208060a0208171801180a200420012008"),
                  "option on changes only the sensor descriptor: + types 6, 23, field 3 [1, 10], field 4 [4, 1, 8]")
            check(on.negotiationNotes.contains(where: { $0.contains("shareEVData on") }), "option on is a negotiation note")
            // Power-train-only change (option off) leaves the bytes as they were.
            p.androidAuto.shareEVData = false
            check(hx(AAWire.serviceDiscoveryResponse(for: AACapability(profile: p, adapter: .default, warn: { _ in })))
                    == SDGolden.defaultProfile, "electric powertrain with the option off == pre-change bytes")
            // Location + EV: types follow in that order.
            p.androidAuto.shareEVData = true
            p.androidAuto.provideLocation = true
            p.powertrain = Powertrain(engines: [.electric])
            check(hx(AAWire.serviceDiscoveryResponse(for: AACapability(profile: p, adapter: .default, warn: { _ in })))
                    == parts.joined(separator: "0a1e0801121a0a02080d0a02080a0a0208010a0208030a0208060a020817180a"),
                  "location and EV: [13,10,1,3,6,23], fuel [10], no connectors")

            var doc = VehicleProfileDocument()
            doc.vehicle.androidAuto.shareEVData = true
            if let data = try? VehicleProfileDocument.encode(doc), let back = try? VehicleProfileDocument.decode(data) {
                check(back.vehicle.androidAuto.shareEVData, "shareEVData round-trips through the profile document")
            } else {
                check(false, "profile document with shareEVData encodes and decodes")
            }
            let legacy = Data("{\"schemaVersion\":1,\"vehicle\":{\"androidAuto\":{\"provideLocation\":true}}}".utf8)
            if let old = try? VehicleProfileDocument.decode(legacy) {
                check(old.vehicle.androidAuto.provideLocation && !old.vehicle.androidAuto.shareEVData,
                      "a document without the key decodes with shareEVData off")
            } else {
                check(false, "a document without shareEVData decodes")
            }
        }
    }

    section("AA EV — shared EVProfile (same values as CarPlay 0xA101)")
    do {
        let s = evState()
        let p = EVProfile(s)
        check(p.currentWh == 50_000 && p.capacityWh == 80_000 && p.rangeKm == 250, "kWh -> Wh, electric range")
        check(p.batteryPercent == 62.5, "percent derived from current / capacity")
        check(EVProfile(evState(percent: 70)).batteryPercent == 70, "displayed percent wins")
        check(EVProfile(evState(currentKWh: 90)).currentWh == nil, "current above capacity -> nil (as 0xA101)")
        var r = evState(rangeKm: nil); r.rangeKm = 300
        check(EVProfile(r).rangeKm == 300, "total range when no electric range")
        check(EVProfile(s, fallbackChargePowerW: 11_000).chargePowerW == 11_000, "fallback = declared connector power")
        check(EVProfile(evState(chargeKW: 7.4), fallbackChargePowerW: 11_000).chargePowerW == 7_400, "chargePowerKW wins")
        check(EVProfile(evState(chargeKW: -1), fallbackChargePowerW: 11_000).chargePowerW == nil, "invalid chargePowerKW -> nil")
        check(p.auxiliaryPowerW == 400, "auxiliary power 400 W default")

        let v = VehicleStatusValues(s, fallbackChargePowerW: 11_000)
        let m = AAEV.energyModel(EVProfile(s, fallbackChargePowerW: 11_000))
        check(m.map { UInt32($0.currentWh) } == v.currentBatteryChargeWh && m.map { UInt32($0.capacityWh) } == v.maxBatteryChargeWh,
              "AA energy model Wh == 0xA101 params 22 / 23")
        check(m?.chargePowerW == 11_000 && m?.drivingWhPerKm == 200, "charge W; Wh/km = 50000 / 250")
        // Param 27 Wh/m and AA Wh/km come from the same current and range.
        check(v.consumptionParameter == EVRoutingJSON.consumption(whPerM: 0.2), "0xA101 param 27 = 0.2 Wh/m, 400 W")
        check(AAEV.energyModel(EVProfile(evState(maxKWh: nil))) == nil, "no capacity -> no energy model")
        check(AAEV.energyModel(EVProfile(evState(currentKWh: 0))) == nil, "zero charge -> no energy model")
        check(AAEV.energyModel(EVProfile(evState(rangeKm: 0)))?.drivingWhPerKm == nil, "zero range -> model without Wh/km")
        check(AAEV.energyModel(EVProfile(evState(rangeKm: 10)))?.drivingWhPerKm == nil, "5000 Wh/km (outside 1-2000) -> left out")

        check(AAEV.fuelData(p) == .init(levelPercent: 63, rangeKm: 250, lowFuel: nil), "FUEL level 62.5 -> 63 %, range 250 km")
        check(AAEV.fuelData(EVProfile(evState(percent: 101, low: true))) == .init(levelPercent: 63, rangeKm: 250, lowFuel: true),
              "displayed 101 % ignored (out of range), low flag sent")
        check(AAEV.fuelData(EVProfile(evState(currentKWh: nil, maxKWh: nil, rangeKm: nil))) == nil, "nothing known -> no FUEL")
    }

    section("AA EV — send rules (request, change, rate limit)")
    do {
        var off = AAEVFeed(declared: [])
        check(!off.start(type: 6) && !off.isStarted, "nothing declared -> request refused")
        var f = AAEVFeed(declared: [1, 6, 23, 99])
        check(f.declared == [6, 23], "only 6 and 23 are EV types")
        check(!f.start(type: 3), "SPEED is not an EV type")
        let a = EVProfile(evState())
        check(f.poll(nowMs: 0, profile: a).isEmpty, "nothing started -> nothing due")

        check(f.start(type: 6), "FUEL request accepted")
        let b1 = f.poll(nowMs: 1_000, profile: a)
        check(b1 == [.fuel(.init(levelPercent: 63, rangeKm: 250))], "request -> FUEL at once")
        check(f.noteWrite(b1[0], written: true) == 1, "FUEL #1")
        check(f.poll(nowMs: 1_050, profile: a).isEmpty, "unchanged -> nothing")
        let changed = EVProfile(evState(currentKWh: 40))
        check(f.poll(nowMs: 2_000, profile: changed).isEmpty, "changed within 2 s of the last attempt -> held")
        let b2 = f.poll(nowMs: 3_000, profile: changed)
        check(b2 == [.fuel(.init(levelPercent: 50, rangeKm: 250))], "changed, 2 s elapsed -> sent")
        check(f.noteWrite(b2[0], written: false) == nil && f.writeFailed == 1, "failed write counted")
        check(f.poll(nowMs: 4_000, profile: changed).isEmpty, "retry waits for the gap")
        let b3 = f.poll(nowMs: 5_000, profile: changed)
        check(b3.count == 1, "failed batch retried after the gap")
        f.noteWrite(b3[0], written: true)
        check(f.fuelSent == 2 && f.lastFuel == .init(levelPercent: 50, rangeKm: 250), "FUEL #2, last value kept")
        f.start(type: 6)
        check(f.poll(nowMs: 5_100, profile: changed).count == 1, "a repeated request sends the unchanged value at once")

        // VEHICLE_ENERGY_MODEL: no value at request time, then a value appears.
        check(f.start(type: 23), "VEM request accepted")
        let none = EVProfile(evState(currentKWh: nil, maxKWh: nil, rangeKm: nil))
        check(f.poll(nowMs: 6_000, profile: none).isEmpty && f.noData == 1, "request without data -> nothing, noData 1")
        check(f.poll(nowMs: 6_100, profile: none).isEmpty && f.noData == 1, "counted once per request")
        let v1 = f.poll(nowMs: 6_200, profile: a)
        check(v1 == [.energyModel(.init(currentWh: 50_000, capacityWh: 80_000, drivingWhPerKm: 200))], "data appears -> VEM sent")
        f.noteWrite(v1[0], written: true)
        check(f.poll(nowMs: 10_000, profile: changed).filter { $0.type == 23 }.isEmpty, "VEM change within 10 s -> held")
        let v2 = f.poll(nowMs: 16_200, profile: changed).filter { $0.type == 23 }
        check(v2.count == 1, "VEM change after 10 s -> sent")
        check(f.poll(nowMs: 100, profile: EVProfile(evState(currentKWh: 30))).count == 2,
              "clock going backwards does not block a change")
        check(f.stop() == [6, 23] && !f.isStarted, "session end stops both types")
        check(AAEVFeed.sentLine(.fuel(.init(levelPercent: 63, rangeKm: 250, lowFuel: false)), count: 1)
                == "AA EV FUEL sent #1 level=63% range=250km low=false", "FUEL log line")
    }
}
