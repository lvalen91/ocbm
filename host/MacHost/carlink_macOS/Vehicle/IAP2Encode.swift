// IAP2Encode.swift — iAP2 control-session message body (TLV) encoder for host-authored messages.
//
// Foundation-only (compiled by tests/run_tests.sh). Plan items G1 / G6 / L10. The host authors the
// body; the box frames and gates it (CH_IAP_TX, docs/carplay/05_METADATA_AND_CONTROLS.md §5.9).
//
// Parameter layout (same as the box's `iap2_core::message::Tlv`): [len u16 BE][id u16 BE][value],
// `len` counting the 4-byte header. utf8 values are NUL-terminated, matching `Tlv::str`.
// Parameter ids: `tools/i2mspec_dump.py --message 0xFFFB --text` (param 0 NMEASentence utf8, 1+).

import Foundation

struct IAP2TLV {
    private(set) var bytes: [UInt8] = []

    /// Largest value a parameter can carry (`len` is a u16 that includes the 4-byte header).
    static let maxValue = 0xFFFF - 4

    private mutating func header(_ id: UInt16, valueCount: Int) {
        let n = valueCount + 4
        bytes.append(UInt8((n >> 8) & 0xFF)); bytes.append(UInt8(n & 0xFF))
        bytes.append(UInt8(id >> 8)); bytes.append(UInt8(id & 0xFF))
    }

    /// Raw-bytes parameter. Returns false (nothing appended) when the value does not fit.
    @discardableResult
    mutating func bytes(_ id: UInt16, _ value: [UInt8]) -> Bool {
        guard value.count <= Self.maxValue else { return false }
        header(id, valueCount: value.count)
        bytes.append(contentsOf: value)
        return true
    }

    /// utf8 parameter, NUL-terminated. An embedded NUL ends the string at that point.
    @discardableResult
    mutating func utf8(_ id: UInt16, _ s: String) -> Bool {
        var v = Array(s.utf8)
        if let nul = v.firstIndex(of: 0) { v.removeSubrange(nul...) }
        v.append(0)
        return bytes(id, v)
    }

    /// Presence-only parameter (`none`).
    mutating func flag(_ id: UInt16) { header(id, valueCount: 0) }

    @discardableResult
    mutating func u8(_ id: UInt16, _ v: UInt8) -> Bool { bytes(id, [v]) }

    @discardableResult
    mutating func u16(_ id: UInt16, _ v: UInt16) -> Bool { bytes(id, [UInt8(v >> 8), UInt8(v & 0xFF)]) }

    @discardableResult
    mutating func u32(_ id: UInt16, _ v: UInt32) -> Bool {
        bytes(id, [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)])
    }

    /// Two's complement, big-endian.
    @discardableResult
    mutating func i16(_ id: UInt16, _ v: Int16) -> Bool { u16(id, UInt16(bitPattern: v)) }

    /// iAP2 `bool`: one byte, 0 or 1.
    @discardableResult
    mutating func bool(_ id: UInt16, _ v: Bool) -> Bool { u8(id, v ? 1 : 0) }
}

enum IAP2Encode {
    /// Device -> accessory.
    static let msgStartLocationInformation: UInt16 = 0xFFFA
    /// Accessory -> device.
    static let msgLocationInformation: UInt16 = 0xFFFB
    /// Device -> accessory.
    static let msgStopLocationInformation: UInt16 = 0xFFFC

    /// 0xFFFB param 0 `NMEASentence`.
    static let paramNMEASentence: UInt16 = 0

    /// 0xFFFB LocationInformation body: one param 0 per sentence, in order. nil when `sentences` is
    /// empty or one of them does not fit a parameter.
    static func locationInformation(sentences: [String]) -> [UInt8]? {
        guard !sentences.isEmpty else { return nil }
        var t = IAP2TLV()
        for s in sentences {
            guard !s.isEmpty, t.utf8(paramNMEASentence, s) else { return nil }
        }
        return t.bytes
    }

    // MARK: L08 SetNowPlayingInformation — `tools/i2mspec_dump.py --message 0x5003 --text`

    /// Accessory -> device.
    static let msgSetNowPlayingInformation: UInt16 = 0x5003
    /// 0x5003 param 0 `ElapsedTime` u32. Apple: "Only effective if NowPlayingUpdate message
    /// PlaybackSetElapsedTimeAvailable parameter is True." Milliseconds: the dump prints no unit;
    /// the box-forwarded 0x5001 `PlaybackElapsedTimeInMilliseconds` (msecs32) is the same quantity.
    static let paramElapsedTime: UInt16 = 0
    /// 0x5003 param 1 `PlaybackQueueIndex` u32.
    static let paramPlaybackQueueIndex: UInt16 = 1

    /// 0x5003 body. nil when neither field is given.
    static func setNowPlayingInformation(elapsedMs: UInt32?, queueIndex: UInt32? = nil) -> [UInt8]? {
        guard elapsedMs != nil || queueIndex != nil else { return nil }
        var t = IAP2TLV()
        if let e = elapsedMs { t.u32(paramElapsedTime, e) }
        if let q = queueIndex { t.u32(paramPlaybackQueueIndex, q) }
        return t.bytes
    }

    // MARK: L09 PowerSourceUpdate — `tools/i2mspec_dump.py --message 0xAE03 --text`

    /// Accessory -> device.
    static let msgPowerSourceUpdate: UInt16 = 0xAE03
    /// 0xAE03 param 0 `AvailableCurrentForDevice` u16, mA.
    static let paramAvailableCurrentForDevice: UInt16 = 0
    /// 0xAE03 param 1 `DeviceBatteryShouldChargeIfPowerIsPresent` bool.
    static let paramDeviceBatteryShouldChargeIfPowerIsPresent: UInt16 = 1
    /// Apple's note on param 0: "Should use: 0, 500, 1000, 1500, 2100, 2400, or 3000."
    static let availableCurrentValuesMa: [UInt16] = [0, 500, 1000, 1500, 2100, 2400, 3000]

    /// 0xAE03 body: params 0 and 1. nil when `availableCurrentMa` is not one of Apple's values.
    static func powerSourceUpdate(availableCurrentMa: UInt16, shouldCharge: Bool) -> [UInt8]? {
        guard availableCurrentValuesMa.contains(availableCurrentMa) else { return nil }
        var t = IAP2TLV()
        t.u16(paramAvailableCurrentForDevice, availableCurrentMa)
        t.bool(paramDeviceBatteryShouldChargeIfPowerIsPresent, shouldCharge)
        return t.bytes
    }

    // MARK: L11 VehicleStatus — `tools/i2mspec_dump.py --message 0xA100|0xA101|0xA102 --text`

    /// Device -> accessory.
    static let msgStartVehicleStatusUpdates: UInt16 = 0xA100
    /// Accessory -> device.
    static let msgVehicleStatusUpdate: UInt16 = 0xA101
    /// Device -> accessory.
    static let msgStopVehicleStatusUpdates: UInt16 = 0xA102

    /// 0xA101 body. Parameters in ascending id order; only the ids in `params` that carry a value
    /// are written. nil when nothing is written.
    static func vehicleStatusUpdate(_ v: VehicleStatusValues, params: Set<UInt16>) -> [UInt8]? {
        var t = IAP2TLV()
        var n = 0
        func want(_ id: UInt16) -> Bool { params.contains(id) }
        typealias P = VehicleStatusValues.Param
        if want(P.range), let x = v.rangeKm { t.u16(P.range, x); n += 1 }
        if want(P.outsideTemperature), let x = v.outsideTemperatureC { t.i16(P.outsideTemperature, x); n += 1 }
        if want(P.rangeWarning), let x = v.rangeWarning { t.bool(P.rangeWarning, x); n += 1 }
        if want(P.rangeElectric), let x = v.rangeElectricKm { t.u16(P.rangeElectric, x); n += 1 }
        if want(P.minBatteryCharge), let x = v.minBatteryChargeWh { t.u32(P.minBatteryCharge, x); n += 1 }
        if want(P.currentBatteryCharge), let x = v.currentBatteryChargeWh { t.u32(P.currentBatteryCharge, x); n += 1 }
        if want(P.maxBatteryCharge), let x = v.maxBatteryChargeWh { t.u32(P.maxBatteryCharge, x); n += 1 }
        if want(P.displayedBatteryPercentage), let x = v.displayedBatteryPercentX1000 {
            t.u32(P.displayedBatteryPercentage, x); n += 1
        }
        if want(P.isCharging), let x = v.isCharging { t.bool(P.isCharging, x); n += 1 }
        // Params 26/27 are `utf8` (JSON text), NUL-terminated like every utf8 value here.
        if want(P.chargingParameter), let x = v.chargingParameter, t.utf8(P.chargingParameter, x) { n += 1 }
        if want(P.consumptionParameter), let x = v.consumptionParameter, t.utf8(P.consumptionParameter, x) { n += 1 }
        if want(P.activeConnector), let x = v.activeConnector { t.u8(P.activeConnector, x); n += 1 }
        if want(P.maxRangeElectric), let x = v.maxRangeElectricKm { t.u16(P.maxRangeElectric, x); n += 1 }
        return n == 0 ? nil : t.bytes
    }

    /// CH_IAP_TX payload: `[msg id u16 BE][TLV body]` (`ocbm-proto` `iap_tx_encode`).
    static func iapTxPayload(id: UInt16, body: [UInt8]) -> [UInt8] {
        [UInt8(id >> 8), UInt8(id & 0xFF)] + body
    }
}
