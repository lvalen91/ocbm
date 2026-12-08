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

    /// CH_IAP_TX payload: `[msg id u16 BE][TLV body]` (`ocbm-proto` `iap_tx_encode`).
    static func iapTxPayload(id: UInt16, body: [UInt8]) -> [UInt8] {
        [UInt8(id >> 8), UInt8(id & 0xFF)] + body
    }
}
