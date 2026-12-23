// Phase 4 accessory feeds: L11 VehicleStatusUpdate (0xA101), L08 SetNowPlayingInformation (0x5003),
// L09 PowerSourceUpdate (0xAE03), `iapIdentified` parsing and the `metadata.add` / param-30 emitter
// helpers. Parameter ids and types asserted here come from
// `tools/i2mspec_dump.py --message 0xA101|0x5003|0xAE03|0x1D01 --text`.
// Entry point: `runPhase4FeedTests()`, called from tests/main.swift.

import Foundation
import Synchronization

func runPhase4FeedTests() {
    section("IAP2Encode — 0xA101 VehicleStatusUpdate (spec ids/types)")
    do {
        typealias P = VehicleStatusValues.Param
        check(IAP2Encode.msgStartVehicleStatusUpdates == 0xA100 && IAP2Encode.msgVehicleStatusUpdate == 0xA101
                && IAP2Encode.msgStopVehicleStatusUpdates == 0xA102, "message ids")
        check(P.range == 3 && P.outsideTemperature == 4 && P.rangeWarning == 6 && P.rangeElectric == 11
                && P.minBatteryCharge == 21 && P.currentBatteryCharge == 22 && P.maxBatteryCharge == 23
                && P.displayedBatteryPercentage == 24 && P.isCharging == 25 && P.chargingParameter == 26
                && P.consumptionParameter == 27 && P.activeConnector == 28
                && P.maxRangeElectric == 30, "param ids")
        var s = VehicleState()
        s.rangeKm = 412.4; s.outsideTemperatureC = -7.6; s.rangeWarning = true
        s.batteryCurrentKWh = 51.237; s.batteryMaxKWh = 82; s.batteryMinKWh = 0
        s.displayedBatteryPercent = 51.237; s.charging = false; s.activeConnector = "nacs_dc"
        s.rangeElectricKm = 300; s.maxRangeElectricKm = 520
        let v = VehicleStatusValues(s)
        // Range u16 km = 412; OutsideTemperature i16 °C = -8 (0xFFF8); RangeWarning bool.
        check(IAP2Encode.vehicleStatusUpdate(v, params: [3, 4, 6])
                == [0, 6, 0, 3, 0x01, 0x9C, 0, 6, 0, 4, 0xFF, 0xF8, 0, 5, 0, 6, 1], "range / temperature / warning bytes")
        // Wh u32 and percent ×1000 u32: 51237 = 0x0000C825; isCharging bool; ActiveConnector enum NACS(DC) = 7.
        check(IAP2Encode.vehicleStatusUpdate(v, params: [22, 24, 25, 28])
                == [0, 8, 0, 22, 0, 0, 0xC8, 0x25, 0, 8, 0, 24, 0, 0, 0xC8, 0x25, 0, 5, 0, 25, 0, 0, 5, 0, 28, 7],
              "charge Wh / percent x1000 / isCharging / connector bytes")
        // Ascending param order regardless of the set; only params with values.
        let all = IAP2Encode.vehicleStatusUpdate(v, params: Set((0...30).map(UInt16.init))) ?? []
        var ids: [UInt16] = []
        var i = 0
        while i + 4 <= all.count {
            let n = Int(all[i]) << 8 | Int(all[i + 1])
            ids.append(UInt16(all[i + 2]) << 8 | UInt16(all[i + 3]))
            i += n
        }
        check(i == all.count && ids == [3, 4, 6, 11, 21, 22, 23, 24, 25, 27, 28, 30], "ascending ids, value-bearing only: \(ids)")
        check(IAP2Encode.vehicleStatusUpdate(VehicleStatusValues(), params: [3, 4]) == nil, "no values → nil")
        // Range checks: negative range, out-of-range percent, current > max, unknown connector → not sent.
        var bad = VehicleState()
        bad.rangeKm = -1; bad.displayedBatteryPercent = 101; bad.batteryCurrentKWh = 90; bad.batteryMaxKWh = 80
        bad.activeConnector = "type2"; bad.outsideTemperatureC = .nan
        let b = VehicleStatusValues(bad)
        check(b.rangeKm == nil && b.displayedBatteryPercentX1000 == nil && b.currentBatteryChargeWh == nil
                && b.maxBatteryChargeWh == 80_000 && b.activeConnector == nil && b.outsideTemperatureC == nil, "range checks")
        check(VehicleStatusValues.params(forCapabilities: ["range", "outsideTemperature", "electricChargeInfo", "maxRangeInfo"])
                == [3, 4, 21, 22, 23, 24, 25, 26, 27, 28, 30], "capability names → 0xA101 params")
    }

    section("EVRoutingJSON — 0xA101 params 26/27 flat estimate ([3P OAL] shape) and override check")
    do {
        func obj(_ s: String?) -> [String: Any]? {
            s.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        func nums(_ a: Any?) -> [Double] { (a as? [NSNumber])?.map(\.doubleValue) ?? [] }
        func increasing(_ a: [Double]) -> Bool { zip(a, a.dropFirst()).allSatisfy { $0 < $1 } }

        // Param 26: 80 kWh, 100 kW.
        let c = EVRoutingJSON.charging(capacityWh: 80_000, chargePowerW: 100_000)
        check(c == "{\"model_id\":12582922,\"vehicle_parameters\":{\"vehicle_energy_axis_wh\":"
                + "[0,8000,16000,24000,32000,40000,48000,56000,64000,72000,80000],\"vehicle_charge_axis_w\":"
                + "[100000,100000,100000,100000,100000,100000,100000,100000,100000,100000,100000],\"energy_w_per_h\":"
                + "[0,4000,8000,12000,16000,20000,24000,28000,32000,36000,40000,44000,48000,52000,56000,60000,64000,"
                + "68000,72000,76000,80000],\"efficiency_factor\":0.95}}", "26 exact text")
        let co = obj(c)
        let cp = co?["vehicle_parameters"] as? [String: Any]
        let eAxis = nums(cp?["vehicle_energy_axis_wh"]), wAxis = nums(cp?["vehicle_charge_axis_w"])
        let steps = nums(cp?["energy_w_per_h"])
        check((co?["model_id"] as? NSNumber)?.intValue == 12_582_922 && Set(co?.keys.map { $0 } ?? []) == ["model_id", "vehicle_parameters"],
              "26 parses: model_id + vehicle_parameters only")
        check(eAxis.count == 11 && increasing(eAxis) && eAxis.first == 0 && eAxis.last == 80_000, "26 energy axis 11, 0 ... capacity")
        check(wAxis.count == 11 && wAxis.allSatisfy { $0 == 100_000 }, "26 charge axis 11 × constant power")
        check(steps.count == 21 && increasing(steps) && steps.first == 0, "26 energy_w_per_h 21 increasing from 0")
        check((cp?["efficiency_factor"] as? NSNumber)?.doubleValue == 0.95 && c!.utf8.count <= 4096, "26 efficiency 0.95 ([3P egmp]), ≤4096 B")
        check(EVRoutingJSON.charging(capacityWh: 9_999, chargePowerW: 100_000) == nil
                && EVRoutingJSON.charging(capacityWh: 250_001, chargePowerW: 100_000) == nil
                && EVRoutingJSON.charging(capacityWh: 80_000, chargePowerW: 0) == nil
                && EVRoutingJSON.charging(capacityWh: 80_000, chargePowerW: 1_000_001) == nil
                && EVRoutingJSON.charging(capacityWh: 250_000, chargePowerW: 1_000_000) != nil, "26 bounds")

        // Param 27: 60 kWh over 400 km = 0.15 Wh/m.
        check(EVRoutingJSON.flatConsumptionWhPerM(currentWh: 60_000, rangeKm: 400) == 0.15, "flat consumption = Wh / m")
        check(EVRoutingJSON.flatConsumptionWhPerM(currentWh: 1, rangeKm: 1000) == nil
                && EVRoutingJSON.flatConsumptionWhPerM(currentWh: 60_000, rangeKm: 0) == nil
                && EVRoutingJSON.flatConsumptionWhPerM(currentWh: 3_000, rangeKm: 1) == nil, "flat consumption bounds 0.001 ... 2")
        let k = EVRoutingJSON.consumption(whPerM: 0.15)
        check(k == "{\"model_id\":12582921,\"vehicle_parameters\":{\"vehicle_auxiliary_power_w\":400,"
                + "\"vehicle_consumption_values_wh_per_m\":[0.15,0.15,0.15,0.15,0.15,0.15,0.15,0.15,0.15,0.15],"
                + "\"vehicle_altitude_gain_consumption_wh_per_m\":0,\"vehicle_altitude_loss_consumption_wh_per_m\":0}}", "27 exact text")
        let ko = obj(k)
        let kp = ko?["vehicle_parameters"] as? [String: Any]
        let kv = nums(kp?["vehicle_consumption_values_wh_per_m"])
        check((ko?["model_id"] as? NSNumber)?.intValue == 12_582_921 && kv.count == 10 && kv.allSatisfy { $0 == 0.15 }
                && (kp?["vehicle_auxiliary_power_w"] as? NSNumber)?.doubleValue == 400
                && (kp?["vehicle_altitude_gain_consumption_wh_per_m"] as? NSNumber)?.doubleValue == 0
                && (kp?["vehicle_altitude_loss_consumption_wh_per_m"] as? NSNumber)?.doubleValue == 0, "27 parses, shape")
        check(EVRoutingJSON.consumption(whPerM: 0.0009) == nil && EVRoutingJSON.consumption(whPerM: 2.01) == nil
                && EVRoutingJSON.consumption(whPerM: .nan) == nil, "27 bounds")
        check(EVRoutingJSON.charging(capacityWh: 80_000, chargePowerW: 1, efficiency: 0.09) == nil
                && EVRoutingJSON.charging(capacityWh: 80_000, chargePowerW: 1, efficiency: 1.01) == nil
                && EVRoutingJSON.consumption(whPerM: 0.15, auxiliaryPowerW: 20_001) == nil
                && EVRoutingJSON.consumption(whPerM: 0.15, auxiliaryPowerW: 0) != nil, "efficiency 0.1 ... 1, auxiliary 0 ... 20000 W ([3P OAL] bounds)")

        // Override check.
        check(EVRoutingJSON.validateOverride(c!) == nil && EVRoutingJSON.validateOverride(k!) == nil
                && EVRoutingJSON.validateOverride("  {\"model_id\":1,\"vehicle_parameters\":{}}\n") == nil, "valid overrides")
        let bad = [
            "", "[]", "not json", "{\"vehicle_parameters\":{}}", "{\"model_id\":\"1\",\"vehicle_parameters\":{}}",
            "{\"model_id\":true,\"vehicle_parameters\":{}}", "{\"model_id\":1.5,\"vehicle_parameters\":{}}",
            "{\"model_id\":-1,\"vehicle_parameters\":{}}", "{\"model_id\":1}", "{\"model_id\":1,\"vehicle_parameters\":[]}",
            "{\"model_id\":1,\"vehicle_parameters\":{\"a\":\"\u{0}\"}}",
            "{\"model_id\":1,\"vehicle_parameters\":{\"pad\":\"" + String(repeating: "x", count: 4096) + "\"}}",
        ]
        check(bad.allSatisfy { EVRoutingJSON.validateOverride($0) != nil },
              "invalid overrides refused: \(bad.filter { EVRoutingJSON.validateOverride($0) == nil }.map { String($0.prefix(40)) })")

        // VehicleStatusValues: estimate, fallback power, override, invalid override → estimate.
        var s = VehicleState()
        s.batteryCurrentKWh = 60; s.batteryMaxKWh = 80; s.rangeElectricKm = 400
        check(VehicleStatusValues(s).chargingParameter == nil, "26 needs a charge power")
        check(VehicleStatusValues(s, fallbackChargePowerW: 150_000).chargingParameter
                == EVRoutingJSON.charging(capacityWh: 80_000, chargePowerW: 150_000), "26 falls back to the declared connector power")
        s.chargePowerKW = 100
        let v = VehicleStatusValues(s, fallbackChargePowerW: 150_000)
        check(v.chargingParameter == c && v.consumptionParameter == k, "26/27 estimates from the simulated values")
        s.rangeElectricKm = nil; s.rangeKm = 400
        check(VehicleStatusValues(s).consumptionParameter == k, "27 uses total range without an electric range")
        s.batteryCurrentKWh = nil
        let none = VehicleStatusValues(s)
        check(none.chargingParameter == nil && none.consumptionParameter == nil, "no current charge → no 26/27 estimate")
        s.batteryCurrentKWh = 60
        let ov = "{\"model_id\":7,\"vehicle_parameters\":{\"x\":1}}"
        s.chargingParameterJSON = "  " + ov + " "; s.consumptionParameterJSON = "{\"model_id\":7}"
        let o = VehicleStatusValues(s)
        check(o.chargingParameter == ov && o.consumptionParameter == k, "valid override sent trimmed; invalid one → estimate")

        // 0xA101 with 25/26/27: utf8, NUL-terminated, ascending.
        var w = VehicleStatusValues()
        w.isCharging = true; w.chargingParameter = "{\"a\":1}"; w.consumptionParameter = "{}"
        check(IAP2Encode.vehicleStatusUpdate(w, params: [27, 26, 25])
                == [0, 5, 0, 25, 1] + [0, 12, 0, 26] + Array("{\"a\":1}".utf8) + [0] + [0, 7, 0, 27, 0x7B, 0x7D, 0],
              "0xA101 25 bool + 26/27 utf8 NUL-terminated")
        check(IAP2Encode.vehicleStatusUpdate(w, params: [25]) == [0, 5, 0, 25, 1], "26/27 only when wanted")
        let full = IAP2Encode.vehicleStatusUpdate(v, params: VehicleStatusValues.params(forCapabilities: ["electricChargeInfo"])) ?? []
        var ids: [UInt16] = [], lens: [Int] = []
        var i = 0
        while i + 4 <= full.count {
            let n = Int(full[i]) << 8 | Int(full[i + 1])
            ids.append(UInt16(full[i + 2]) << 8 | UInt16(full[i + 3])); lens.append(n)
            i += n
        }
        check(i == full.count && ids == [22, 23, 26, 27], "electricChargeInfo body: \(ids)")
        check(lens.count == 4 && lens[2] == c!.utf8.count + 5 && lens[3] == k!.utf8.count + 5, "26/27 TLV lengths = text + NUL + 4")

        // Service: veh set overrides, fallback power from settings, json.
        let svc = AccessoryFeedsService(runsTimer: false)
        let sent = Mutex<[(UInt16, [UInt8])]>([])
        svc.attach { id, body, done in sent.withLock { $0.append((id, body)) }; done(true) }
        svc.setSettings(vehicleStatus: true, statusCapabilities: ["electricChargeInfo"], seek: false,
                        power: false, availableCurrentMa: 0, shouldCharge: false, connectorPowerW: [11_000, 0, 250_000])
        check(svc.set(field: "batteryCurrentKWh", value: "60") == nil && svc.set(field: "batteryMaxKWh", value: "80") == nil
                && svc.set(field: "rangeKm", value: "400") == nil, "veh set battery + range")
        check(svc.vehicleValues().chargingParameter == EVRoutingJSON.charging(capacityWh: 80_000, chargePowerW: 250_000),
              "fallback = highest declared connector power")
        check(svc.set(field: "chargePowerKW", value: "100") == nil && svc.vehicleValues().chargingParameter == c, "veh set chargePowerKW")
        check(svc.set(field: "chargingParameterJSON", value: "[1]") != nil, "veh set refuses an invalid override")
        check(svc.set(field: "chargingParameterJSON", value: ov) == nil && svc.vehicleValues().chargingParameter == ov, "veh set override")
        svc.apply(.start(id: 0xA100, feed: "vehicle_status", selectors: [], intervalMinMs: [:]))
        let body = svc.tick(nowMs: 10) ?? []
        check(sent.withLock { $0.last?.0 } == 0xA101 && body.count > 0
                && body.firstRange(of: Array(ov.utf8) + [0]) != nil && body.firstRange(of: Array(k!.utf8) + [0]) != nil, "tick → 0xA101 carries 26/27")
        check(svc.set(field: "chargingParameterJSON", value: "none") == nil && svc.vehicleValues().chargingParameter == c, "none → estimate")
        let ev = ((svc.json()["vehicleStatus"] as? [String: Any])?["values"] as? [String: Any])?["evRouting"] as? [String: Any]
        check(ev?["chargingParameter"] as? String == c && ev?["consumptionSource"] as? String == "estimate", "get veh → evRouting")
    }

    section("VehicleStatusFeed — Start/Stop, selection, change + rate limit")
    do {
        var vs = VehicleState(); vs.rangeKm = 100; vs.outsideTemperatureC = 20; vs.batteryCurrentKWh = 40; vs.batteryMaxKWh = 80
        var f = VehicleStatusFeed()
        f.settingEnabled = true
        f.declared = VehicleStatusValues.params(forCapabilities: ["range", "outsideTemperature", "electricChargeInfo"])
        check(f.poll(nowMs: 0, values: VehicleStatusValues(vs)) == nil, "idle: nothing sent")
        f.apply(.start(id: 0xFFFA, feed: "location", selectors: [1], intervalMinMs: [:]))
        check(!f.isSubscribed, "another feed's Start ignored")
        f.apply(.start(id: 0xA100, feed: "vehicle_status", selectors: [3], intervalMinMs: [:]))
        check(f.isSubscribed && f.wanted == [3, 21, 22, 23, 24, 25, 26, 27, 28], "selector 3 + unselectable charge params: \(f.wanted.sorted())")
        let first = f.poll(nowMs: 1000, values: VehicleStatusValues(vs))
        check(first == IAP2Encode.vehicleStatusUpdate(VehicleStatusValues(vs), params: f.wanted), "Start → immediate send")
        check(f.poll(nowMs: 3000, values: VehicleStatusValues(vs)) == nil, "unchanged → not resent")
        vs.rangeKm = 99
        check(f.poll(nowMs: 3500, values: VehicleStatusValues(vs)) != nil, "change → sent")
        vs.rangeKm = 98
        check(f.poll(nowMs: 3900, values: VehicleStatusValues(vs)) == nil, "change inside 1 s → held")
        check(f.poll(nowMs: 4500, values: VehicleStatusValues(vs)) != nil, "held change sent after 1 s")
        f.apply(.start(id: 0xA100, feed: "vehicle_status", selectors: [], intervalMinMs: [:]))
        check(f.wanted == [3, 4, 21, 22, 23, 24, 25, 26, 27, 28], "empty Start → every declared param")
        check(f.poll(nowMs: 4600, values: VehicleStatusValues(vs)) != nil, "new Start → sent at once")
        f.apply(.txResult(id: 0xA101, ok: true, why: ""))
        f.apply(.txResult(id: 0xA101, ok: false, why: "not_started"))
        check(f.ok == 1 && f.fail == 1 && !f.isSubscribed, "terminal refusal → idle")
        f.apply(.start(id: 0xA100, feed: "vehicle_status", selectors: [4], intervalMinMs: [:]))
        f.apply(.stop(id: 0xA102, feed: "vehicle_status"))
        check(!f.isSubscribed && f.stops == 1, "Stop → idle")
        f.apply(.start(id: 0xA100, feed: "vehicle_status", selectors: [4], intervalMinMs: [:]))
        f.settingEnabled = false
        check(f.wanted.isEmpty && f.poll(nowMs: 9000, values: VehicleStatusValues(vs)) == nil, "setting off → nothing")
    }

    section("iapIdentified record")
    do {
        func p(_ s: String) -> IapFeedRecord? { IapFeedRecord.parse(json: Data(s.utf8)) }
        // Box literal: `iap_tx::identified_json("usb", &[0x5000, 0xAE03])`.
        check(p(#"{"kind":"iapIdentified","arm":"usb","sent":[20480,44547]}"#) == .identified(arm: "usb", sent: [0x5000, 0xAE03]), "parse")
        check(p(#"{"kind":"iapIdentified","arm":"tunnel","sent":[]}"#) == .identified(arm: "tunnel", sent: []), "empty list")
        check(p(#"{"kind":"iapIdentified","sent":[1]}"#) == nil && p(#"{"kind":"iapIdentified","arm":"usb","sent":[70000]}"#) == nil,
              "missing arm / out-of-range id → nil")
        var loc = LocationFeed()
        loc.apply(.identified(arm: "usb", sent: [0xFFFB]))
        check(loc.state == .idle, "location feed ignores it")
    }

    section("L09 PowerSourceUpdate (0xAE03)")
    do {
        check(IAP2Encode.msgPowerSourceUpdate == 0xAE03 && IAP2Encode.paramAvailableCurrentForDevice == 0
                && IAP2Encode.paramDeviceBatteryShouldChargeIfPowerIsPresent == 1, "ids")
        check(IAP2Encode.powerSourceUpdate(availableCurrentMa: 1500, shouldCharge: true)
                == [0, 6, 0, 0, 0x05, 0xDC, 0, 5, 0, 1, 1], "1500 mA u16 + bool true")
        check(IAP2Encode.powerSourceUpdate(availableCurrentMa: 0, shouldCharge: false) == [0, 6, 0, 0, 0, 0, 0, 5, 0, 1, 0], "0 mA / false")
        check(IAP2Encode.powerSourceUpdate(availableCurrentMa: 900, shouldCharge: true) == nil, "value outside Apple's list refused")
        var p = PowerSourceFeed()
        p.settingEnabled = true; p.availableCurrentMa = 1000; p.shouldCharge = true
        check(p.poll() == nil, "no link → nothing")
        p.apply(.identified(arm: "tunnel", sent: [0xAE03]))
        check(p.poll() == nil && !p.linkReady, "tunnel arm → nothing")
        p.apply(.identified(arm: "usb", sent: [0x5000]))
        check(p.poll() == nil && !p.linkReady, "usb without 0xAE03 declared → nothing")
        p.apply(.identified(arm: "usb", sent: [0x5000, 0xAE03]))
        check(p.poll() == IAP2Encode.powerSourceUpdate(availableCurrentMa: 1000, shouldCharge: true), "usb + declared → sent once")
        check(p.poll() == nil, "not repeated")
        p.availableCurrentMa = 2400; p.settingChanged()
        check(p.poll() == IAP2Encode.powerSourceUpdate(availableCurrentMa: 2400, shouldCharge: true), "setting change → resent")
        p.reset()
        p.settingChanged()
        check(p.poll() == nil, "after reset → nothing until the next iapIdentified")
        p.settingEnabled = false
        p.apply(.identified(arm: "usb", sent: [0xAE03]))
        check(p.poll() == nil, "setting off → nothing")
    }

    section("L08 SetNowPlayingInformation (0x5003)")
    do {
        check(IAP2Encode.msgSetNowPlayingInformation == 0x5003 && IAP2Encode.paramElapsedTime == 0
                && IAP2Encode.paramPlaybackQueueIndex == 1, "ids")
        check(IAP2Encode.setNowPlayingInformation(elapsedMs: 90_500) == [0, 8, 0, 0, 0, 1, 0x61, 0x84], "ElapsedTime u32")
        check(IAP2Encode.setNowPlayingInformation(elapsedMs: 1, queueIndex: 2) == [0, 8, 0, 0, 0, 0, 0, 1, 0, 8, 0, 1, 0, 0, 0, 2], "both params")
        check(IAP2Encode.setNowPlayingInformation(elapsedMs: nil) == nil, "nothing → nil")
        var n = NowPlayingSetter()
        n.settingEnabled = true
        check(n.seek(elapsedMs: 1000) == nil, "not declared → no seek")
        n.apply(.identified(arm: "tunnel", sent: [0x5003]))
        check(n.seek(elapsedMs: 1000) == nil, "declared, availability unknown → no seek")
        n.setElapsedAvailable = false
        check(n.seek(elapsedMs: 1000) == nil, "phone says unavailable → no seek")
        n.setElapsedAvailable = true
        check(n.canSeek && n.seek(elapsedMs: 1000) == IAP2Encode.setNowPlayingInformation(elapsedMs: 1000), "available → body")
        check(n.seek(elapsedMs: -1) == nil, "negative refused")
        n.apply(.identified(arm: "usb", sent: [0x5000]))
        check(!n.canSeek, "a link without 0x5003 → disabled")
    }

    section("AccessoryFeedsService — records drive sends through the sender")
    do {
        let svc = AccessoryFeedsService(runsTimer: false)
        let sent = Mutex<[(UInt16, [UInt8])]>([])
        svc.attach { id, body, done in sent.withLock { $0.append((id, body)) }; done(true) }
        svc.setSettings(vehicleStatus: true, statusCapabilities: ["range"], seek: true,
                        power: true, availableCurrentMa: 500, shouldCharge: false)
        svc.apply(.identified(arm: "usb", sent: [0x5000, 0x5003, 0xA101, 0xAE03]))
        check(sent.withLock { $0.map(\.0) } == [0xAE03], "iapIdentified usb → 0xAE03 sent")
        check(svc.set(field: "rangeKm", value: "250") == nil && svc.set(field: "bogus", value: "1") != nil
                && svc.set(field: "activeConnector", value: "type2") != nil, "veh set")
        svc.apply(.start(id: 0xA100, feed: "vehicle_status", selectors: [3], intervalMinMs: [:]))
        let body = svc.tick(nowMs: 10)
        check(body == [0, 6, 0, 3, 0, 250], "tick → 0xA101 Range 250")
        check(sent.withLock { $0.last?.0 } == 0xA101, "sent through the sender")
        svc.noteSetElapsedAvailable(true)
        check(svc.seek(elapsedMs: 5000) && sent.withLock { $0.last?.0 } == 0x5003, "seek → 0x5003")
        svc.reset()
        check(!svc.seek(elapsedMs: 5000), "reset → seek disabled until the next iapIdentified")
        let j = svc.json()
        check((j["vehicleStatus"] as? [String: Any])?["subscribed"] as? Bool == false, "json snapshot")
    }

    section("Emitter helpers — metadata.add rows and param 30 limits")
    do {
        check(YamlEmit.metadataAddRows(location: false, vehicleStatus: false, seek: false, power: false).isEmpty, "all off → no rows")
        check(YamlEmit.metadataAddLine(YamlEmit.metadataAddRows(location: false, vehicleStatus: false, seek: false, power: false)) == "",
              "all off → no add line (byte-identical document)")
        check(YamlEmit.metadataAddRows(location: true, vehicleStatus: true, seek: true, power: true)
                == ["location", "vehicle_status", "now_playing_set", "power_source"], "box row names, table order")
        check(YamlEmit.routeGuidanceDisplayBlock(enabled: false, limits: [2: 40]) == "", "off → no block")
        check(YamlEmit.routeGuidanceDisplayBlock(enabled: true, limits: [:]) == "", "no values → no block")
        check(YamlEmit.routeGuidanceDisplayBlock(enabled: true, limits: [8: 0, 2: 40, 9: 1, 3: 70_000])
                == "  routeGuidanceDisplay:\n    maxCurrentRoadNameLength: 40\n    maxLaneGuidanceStorageCapacity: 0\n",
              "known subs, u16 range, ascending")
        check(YamlEmit.routeGuidanceLimitKeys.map(\.sub) == [2, 3, 4, 5, 6, 7, 8], "subs 2-8 (param 30)")
    }

    section("Profile document — Phase 4 settings default off and round-trip")
    do {
        let cp = CarPlayExtensions()
        check(!cp.seekFromApp && !cp.powerSourceEnabled && cp.powerCurrentMa == 0 && !cp.powerShouldCharge
                && !cp.routeGuidanceLimitsEnabled && cp.routeGuidanceLimits.isEmpty && !cp.vehicleStatusEnabled, "defaults off")
        let k = Feature.powertrain.exclusiveKeys(on: .carPlay) + Feature.metadataFeeds.exclusiveKeys(on: .carPlay)
        check(["powerSourceEnabled", "powerCurrentMa", "powerShouldCharge", "seekFromApp",
               "routeGuidanceLimitsEnabled", "routeGuidanceLimits"].allSatisfy { k.contains($0) }, "keys registered")
        var doc = VehicleProfileDocument()
        doc.vehicle.carPlay.powerSourceEnabled = true
        doc.vehicle.carPlay.powerCurrentMa = 1500
        doc.vehicle.carPlay.routeGuidanceLimits = ["maxCurrentRoadNameLength": 40]
        if let data = try? VehicleProfileDocument.encode(doc), let back = try? VehicleProfileDocument.decode(data) {
            check(back.vehicle.carPlay.powerSourceEnabled && back.vehicle.carPlay.powerCurrentMa == 1500
                    && back.vehicle.carPlay.routeGuidanceLimits == ["maxCurrentRoadNameLength": 40], "round trip")
        } else {
            check(false, "round trip")
        }
        let old = #"{"schemaVersion":1,"vehicle":{"carPlay":{"metadataTier":"proven"}}}"#
        if let back = try? VehicleProfileDocument.decode(Data(old.utf8)) {
            check(!back.vehicle.carPlay.seekFromApp && !back.vehicle.carPlay.powerSourceEnabled
                    && !back.vehicle.carPlay.routeGuidanceLimitsEnabled, "pre-Phase-4 document imports with everything off")
        } else {
            check(false, "pre-Phase-4 document imports")
        }
    }
}
