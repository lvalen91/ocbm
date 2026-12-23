// VehicleDataProtocol.swift — CarPlay VehicleDataProtocol ("VDP"), implemented in the host app.
//
// Foundation-only (compiled by tests/run_tests.sh).
//
// The adapter relays the two VDP DataStreams unparsed (CH_DATASTREAM, `DataStreamRelay`). This
// file holds everything else: the advertised accessory tree (pushed to the adapter as an `/info`
// extension, `VDPInfo`), the responder that answers the phone's requests (`VDPResponder`), the
// values this app provides and what the phone wrote (`VDPState`, `VDPService`).
//
// Nothing is advertised, relayed or answered unless the saved "Ultra probe: vehicle data" setting
// is on: only then does the pushed configuration carry `data_streams`, `setup_features` and
// `info_extensions` (`VDPInfo.pushedYAML`).
//
// Further Ultra probe settings (`UltraProbeOptions`, all off by default) add to that document
// through `UltraProbe.pushedYAML`: catalog accessories beside Navigation (`VDPCatalog`, every id /
// format / unit [3P]), `/info` `displayPanels`, the `uiSync` probe, theme display ids and a theme
// asset. With all of them off the document, the tree and every reply are the Navigation-only ones.
//
// # Message layout and where each fact comes from
//
// [APPLE] = static disassembly of `CarPlaySDK.framework` 509.11 (CarPlay Simulator, authority 1;
// md5 a00261a6d5ea505486919995dea3db17), or `VDCSchema-External.json` / `Navigation.vdc.json` in
// the same framework. [DEVICE] = captures from iPhone19,2 / iOS 27.3
// (`crates/vendor/receiver/tests/fixtures_vdp/*.bin`). [3P] = LIVI source, behaviour only, used
// where no Apple source speaks; each such point is listed by `VDPResponder.thirdPartyPoints` or
// `VDPInfo.thirdPartyFields`.
//
// * Outer message: OPACK dict `{pluginID: int, pluginData: data}`; `pluginData` holds a second
//   OPACK document. [APPLE] key constants at 0x3be898/0x3be8a0; [DEVICE] `pluginID` = 0 and
//   `pluginData` as OPACK-in-data in all captured frames.
// * Plug-in message: `{command, transactionID?, values?, errors?}` or `{command, transactionID?,
//   error}`. [APPLE] `_VehicleDataProtocolServerCreateCommand` @0x2d36ec: `command` always;
//   `transactionID` when given; when the status argument is non-zero ONLY `error` (int64) is
//   added; otherwise `values` and `errors`, each only when non-NULL.
// * `configRequest` → `configResponse`, `values` = `{accessories: […]}`. [APPLE]
//   `__HandleIncomingData` @0xaee54..0xaf238 + `__CreateConfiguration` @0xaff10 (key constant
//   `accessories` at 0x3be4e0). The tree is the one advertised in `/info`.
// * `registerRequest` (`values` = array of iids, or the string `"*"` for every characteristic)
//   → `registerResponse`; `readRequest` (array of iids) → `readResponse`. Both carry `values`
//   `{iid: value}` for iids that have a value and `errors` `{iid: status}` for those that do not;
//   an empty dictionary is omitted. [APPLE] `__HandleIncomingData` @0xaf2ec..0xaf670,
//   `__CopyCharacteristicValues` @0xb014c; [DEVICE] the request shape.
// * No value → status −6727. [APPLE] `_VehicleDataManagerCopyVehicleProperty` @0xab6d0.
// * `writeRequest` (`values` = `{iid: value}`) → `writeResponse` with `errors` holding one status
//   per written iid (0 = written) and, for a refused iid that has a value, that current value in
//   `values`. A restricted iid is refused with −6735. [APPLE] `__WriteCharacteristicValues`
//   @0xb0454, `__HandleWriteRequest` @0xb0b68; [DEVICE] the request shape.
// * An accepted write is followed at once by `updateNotify` carrying the written value, on the
//   stream the iid is registered on (the writer's stream when it is not registered). [DEVICE]
//   iOS 27.3 `caraccessoryd` keeps a written value pending until an update carrying it arrives
//   and reverts after 0.5 s without one ("echo timeout after 0.500s: no confirming update
//   received"). [APPLE] in the SDK the update is produced by the vehicle-data delegate after
//   `VehicleDataManagerWriteVehicleProperty` @0xab50c, not by the protocol server; sending it
//   after the `writeResponse` is [3P]. The value in the update is the phone's own encoded bytes
//   (`OPACKFragment`), not a re-encoding.
// * Phone-owned characteristics have no value until the phone writes them, so a register or
//   read of them reports −6727. [APPLE, runtime] the Simulator's own server answers the phone's
//   16-iid read with "Values: 5 Errors: 11".
// * `unregisterRequest` → `unregisterResponse`. [APPLE] names at 0x3be8f8/0x3be900, branch
//   @0xaf3ac.
// * A request that cannot be served → the response command (or `generalError` when the command
//   is not known) with `error`. [APPLE] `__HandleIncomingData` @0xaf770..0xaf804.
// * Unsolicited change → `updateNotify` `{command, values: {iid: value}}`, no `transactionID`.
//   [APPLE] `_VehicleDataProtocolServerHandleUpdate` @0xae544 (transaction argument 0).
// * A reply returns on the stream its request arrived on. [APPLE] `__HandleIncomingData` passes
//   the arrival priority through to `__SendOutgoingCommand`.
// * RCS envelope out: `'asyn'` + `'cmnd'` (`DSData.outbound`, the only type the phone's RCS
//   dispatch accepts). An inbound `'sync'` is logged and gets no `'rply'` (the `'rply'` payload
//   shape for these streams is unresolved).

import Foundation

// MARK: - Navigation accessory model (Apple schema)

enum VDP {
    enum Format: String, Sendable {
        case bool, uint8, uint32, string, dictionary, array
        /// Used by the catalog accessories (`VDPCatalog`) only.
        case uint64, int8, float, data
        /// Seat heating / cooling level (iOS 27 `CAFSeatHeatingCooling` declares it
        /// `CAFInt32Characteristic`).
        case int32

        /// Wire `format` code. [APPLE, by position] the SDK's format-name table at 0x3585a3 lists
        /// Bool, UInt8, UInt16, UInt32, UInt64, Int8, Int16, Int32, Int64, Float, String, Data,
        /// Dictionary, Array in this order; that the wire code is the index is [3P].
        var code: Int64 {
            switch self {
            case .bool: return 0
            case .uint8: return 1
            case .uint32: return 3
            case .string: return 10
            case .dictionary: return 12
            case .array: return 13
            case .uint64: return 4
            case .int8: return 5
            case .float: return 9
            case .data: return 11
            case .int32: return 7
            }
        }
    }

    struct ValueRange: Equatable, Sendable {
        var min: Int64, max: Int64, step: Int64
    }

    /// `minimumValue` / `maximumValue` / `stepValue` of a float characteristic.
    struct FloatRange: Equatable, Sendable {
        var min: Double, max: Double, step: Double
    }

    /// One characteristic of the advertised tree.
    struct Characteristic: Equatable, Sendable {
        let iid: Int
        /// Apple `shortUUID`.
        let type: UInt32
        let service: String
        let name: String
        let format: Format
        /// `oemWritability: always` — the car (this app) provides the value. false = the phone writes it.
        let carOwned: Bool
        /// Apple `enumName` values, for uint8 enumerations.
        let enumValues: [Int: String]
        /// [APPLE] schema `supportsInvalidState`.
        var supportsInvalid = false
        /// [APPLE] for CurrentLegIndex (schema `options`); [3P] for the uint8 enumerations
        /// (0…highest schema enum value, step 1).
        var range: ValueRange?
        /// Advertised `initialValue` (car-owned characteristics only).
        var initial: OPACKValue?
        /// Catalog accessory id (`VDPCatalog`); nil = the Navigation accessory.
        var accessory: String?
        /// Both sides write it: advertised `writable` and `oemWritable` both true. [3P]
        var shared = false
        /// Advertised `mutable`. [APPLE] key; false for a constant ([3P] which ones).
        var mutable = true
        /// Advertised `units` code. [APPLE] key; every code is [3P] (`VDPCatalog.Unit`).
        var units: Int64?
        var floatRange: FloatRange?
        /// Emit `disabled: false`. [3P] key and use (not in the SDK key list).
        var statesEnabled = false

        var path: String { "\(service).\(name)" }
        var typeHex: String { String(format: "%08X", type) }
    }

    /// [APPLE] `VDCSchema-External.json` / `Navigation.vdc.json` id `0E000002`.
    static let accessoryType: UInt32 = 0x0E00_0002
    static let accessoryName = "Navigation"
    /// [APPLE] `Navigation.vdc.json` accessory `version`.
    static let accessoryVersion = "1.0"
    /// The one plug-in this accessory declares. [APPLE] `CFDictionarySetInt64(pluginMapping, name, 0)`.
    static let pluginID: Int64 = 0
    /// (name, Apple service type, iid) in `Navigation.vdc.json` order. iid 256 = the accessory.
    static let services: [(name: String, type: UInt32, iid: Int)] = [
        ("RouteSharing", 0x1E00_0104, 257), ("RouteStatus", 0x1E00_0102, 265), ("SystemInformation", 0x1E00_0103, 272),
    ]
    static let accessoryIID = 256

    /// SETUP feature token. [APPLE] CarPlaySDK string; proposed by the phone to the Simulator.
    static let featureToken = "vehicleStateProtocol"
    /// `/info` key. [APPLE] CarPlaySDK `AirPlayCopyServerInfo` (+0x13c8 sets it).
    static let infoKey = "vehicleStateProtocolInfo"
    /// VehicleDataProtocol (low priority) client type. [APPLE] CarPlaySDK strings.
    static let clientType = "3E2F3C61-AAD0-42CB-A8AA-BF22186DA62E"
    /// VehicleDataProtocolHigh client type. [APPLE] CarPlaySDK strings.
    static let clientTypeHigh = "FF4A6720-F2BE-4F56-A3E1-DB3B4E37D634"

    /// `vdp-high` / `vdp` for the two VDP client types; nil for any other.
    static func lane(clientType ct: String) -> String? {
        switch ct.uppercased() {
        case clientTypeHigh: return "vdp-high"
        case clientType: return "vdp"
        default: return nil
        }
    }

    /// [APPLE] `VehicleDataManagerCopyVehicleProperty`: the characteristic has no value.
    static let statusNoValue: Int64 = -6727
    /// [APPLE] `__HandleWriteRequest`: the iid may not be written; also used for an unknown
    /// command or control.
    static let statusUnsupported: Int64 = -6735
    /// [APPLE] `__HandleIncomingData`: a request whose `values` has the wrong type.
    static let statusBadType: Int64 = -6756
    /// A write that was stored.
    static let statusOK: Int64 = 0

    static let sharingState = [0: "NotActive", 1: "Unavailable", 2: "Loading", 3: "Active", 4: "RegionUnavailable"]
    static let geodeticSystem = [0: "Unknown", 1: "WGS84", 2: "GCJ02"]
    static let rerouteReason = [0: "NoReroute", 1: "Unknown", 2: "MissedTurn", 3: "OfflineOnlineTransition",
                                4: "AlternateRoute", 5: "WaypointsModified", 6: "Forced"]
    static let routeState = [0: "NotActive", 1: "Active", 2: "Arrived", 3: "Loading", 4: "Locating",
                             5: "Rerouting", 6: "ProceedToRoute", 255: "ApplicationError"]
    static let routeSource = [0: "Inactive", 1: "DeviceUnchanged", 2: "DeviceRouteModified",
                              3: "DeviceRouteDestinationsModified", 4: "DeviceDestinationsOnly", 5: "Vehicle"]

    /// The strings the advertised tree shows for the three car-owned text characteristics.
    static let ownName = "OCBM"

    private static func c(_ iid: Int, _ type: UInt32, _ service: String, _ name: String, _ format: Format,
                          car: Bool = false, _ enumValues: [Int: String] = [:], invalid: Bool = false,
                          range: (Int64, Int64, Int64)? = nil, initial: OPACKValue? = nil) -> Characteristic {
        Characteristic(iid: iid, type: type, service: service, name: name, format: format,
                       carOwned: car, enumValues: enumValues, supportsInvalid: invalid,
                       range: range.map { ValueRange(min: $0.0, max: $0.1, step: $0.2) }, initial: initial)
    }

    /// The 16 characteristics. Type, format, car ownership (`oemWritability: always`),
    /// `supportsInvalidState` and the uint32 range are [APPLE] `VDCSchema-External.json`; the
    /// order and therefore the iids are [APPLE] `Navigation.vdc.json` + Simulator runtime (iids
    /// 256–275; 256 = accessory, 257 / 265 / 272 = the three services).
    ///
    /// VehicleEnabled: the Simulator template ships `true`; the advertised `initialValue` is
    /// `false` and RouteSource `0` (Inactive). The values actually served are `defaultCarValues`
    /// or what the user set, returned by the first register / read.
    static let navigation: [Characteristic] = [
        c(258, 0x4500_0103, "RouteSharing", "ApplicationEnabled", .bool, invalid: true),
        c(259, 0x4500_0112, "RouteSharing", "CurrentLegIndex", .uint32, invalid: true, range: (0, 4_294_967_295, 1)),
        c(260, 0x4500_0109, "RouteSharing", "Legs", .array, invalid: true),
        c(261, 0x4500_010D, "RouteSharing", "SharingState", .uint8, sharingState, range: (0, 4, 1)),
        c(262, 0x4500_0104, "RouteSharing", "UserEnabled", .bool, invalid: true),
        c(263, 0x4500_010E, "RouteSharing", "UserVisibleReason", .string, car: true, initial: .string(ownName)),
        c(264, 0x4500_0105, "RouteSharing", "VehicleEnabled", .bool, car: true, initial: .bool(false)),
        c(266, 0x4500_0108, "RouteStatus", "Destination", .dictionary, invalid: true),
        c(267, 0x4500_0106, "RouteStatus", "GeodeticSystem", .uint8, geodeticSystem, range: (0, 2, 1)),
        c(268, 0x4500_0107, "RouteStatus", "Origin", .dictionary, invalid: true),
        c(269, 0x4500_0110, "RouteStatus", "RerouteReason", .uint8, rerouteReason, range: (0, 6, 1)),
        c(270, 0x4500_0101, "RouteStatus", "RouteState", .uint8, routeState, range: (0, 255, 1)),
        c(271, 0x4500_0102, "RouteStatus", "UserVisibleApplicationName", .string, invalid: true),
        c(273, 0x4500_010C, "SystemInformation", "RouteSource", .uint8, car: true, routeSource, range: (0, 5, 1), initial: .int(0)),
        c(274, 0x4500_010A, "SystemInformation", "UserVisibleNavigationSystemName", .string, car: true, initial: .string(ownName)),
        c(275, 0x4500_0111, "SystemInformation", "UserVisibleVehicleBrand", .string, car: true, initial: .string(ownName)),
    ]

    static func characteristic(iid: Int) -> Characteristic? {
        navigation.first { $0.iid == iid } ?? VDPCatalog.characteristics[iid]
    }

    /// `0x0106`, `262` → 262.
    static func parseIID(_ s: String) -> Int? {
        let t = s.lowercased()
        if t.hasPrefix("0x") { return Int(t.dropFirst(2), radix: 16) }
        return Int(t)
    }

    /// A value typed by the user (`set vdp <iid> <value>`) for a characteristic. Booleans:
    /// true/false/on/off/1/0. Enumerations: the number or the Apple name. Strings: the text as given.
    static func parseValue(_ text: String, for c: Characteristic) -> OPACKValue? {
        switch c.format {
        case .bool:
            switch text.lowercased() {
            case "true", "on", "1", "yes": return .bool(true)
            case "false", "off", "0", "no": return .bool(false)
            default: return nil
            }
        case .uint8, .uint32:
            let max: Int64 = c.format == .uint8 ? 255 : 4_294_967_295
            // A catalog characteristic also keeps to its advertised range.
            if let n = Int64(text), c.accessory != nil, let r = c.range, !(r.min...r.max).contains(n) { return nil }
            if let n = Int64(text) { return (0...max).contains(n) ? .int(n) : nil }
            if let hit = c.enumValues.first(where: { $0.value.lowercased() == text.lowercased() }) {
                return .int(Int64(hit.key))
            }
            return nil
        case .uint64, .int8, .int32:
            guard let n = Int64(text) ?? c.enumValues.first(where: { $0.value.lowercased() == text.lowercased() }).map({ Int64($0.key) }) else { return nil }
            let lo: Int64 = c.format == .int8 ? -128 : (c.format == .int32 ? Int64(Int32.min) : 0)
            let hi: Int64 = c.format == .int8 ? 127 : (c.format == .int32 ? Int64(Int32.max) : Int64.max)
            guard (lo...hi).contains(n) else { return nil }
            if let r = c.range, !(r.min...r.max).contains(n) { return nil }
            return .int(n)
        case .float:
            guard let f = Double(text), f.isFinite else { return nil }
            if let r = c.floatRange, !(r.min...r.max).contains(f) { return nil }
            return .real(f)
        case .string:
            return .string(text)
        case .dictionary, .array, .data:
            return nil
        }
    }

    /// Longest container text `describe` returns.
    static let describeCap = 400

    /// A value with the Apple enumeration name: `false`, `3 (Active)`, `"Maps"`, or compact JSON
    /// for containers (capped at `describeCap` characters). A fragment (a value the phone wrote)
    /// is decoded first; one that does not decode is shown by its size.
    static func describe(iid: Int, value: OPACKValue) -> String {
        switch value {
        case .fragment(let f):
            guard let v = try? f.decoded() else { return "opack[\(f.bytes.count) B, undecodable]" }
            let text = describe(iid: iid, value: v)
            return f.bytes.count > 4096 ? "\(text) (\(f.bytes.count) B)" : text
        case .int(let n):
            if let name = characteristic(iid: iid)?.enumValues[Int(n)] { return "\(n) (\(name))" }
            return String(n)
        case .array, .dict:
            return value.json(cap: describeCap)
        default:
            return value.text
        }
    }

    /// `RouteSharing.UserEnabled` or `iid 300` for an iid outside the tree.
    static func name(iid: Int) -> String {
        characteristic(iid: iid)?.path ?? VDPCatalog.controls[iid].map { "\($0.service).\($0.name)" } ?? "iid \(iid)"
    }

    /// The values this app provides until told otherwise. 264 VehicleEnabled = true: the car permits
    /// route sharing (the phone reports SharingState Unavailable while it is false). 273 RouteSource =
    /// 1 `DeviceUnchanged` (Apple `RouteSource` enumeration: the device's route, used unchanged).
    static let defaultCarValues: [Int: OPACKValue] = [
        263: .string("OCBM"), 264: .bool(true), 273: .int(1), 274: .string("OCBM"), 275: .string("OCBM"),
    ]
}

extension OPACKValue {
    /// Compact JSON for display: scalars as JSON scalars, data / uuid / date / 128-bit integers
    /// as one-key objects (`$data` byte count, `$uuid` hex, `$date` seconds, `$int`), dictionary
    /// keys as strings. Rendering stops at `cap` characters and the result then ends in `…`.
    func json(cap: Int) -> String {
        var out = ""
        _ = writeJSON(into: &out, cap: cap)
        return out.count > cap ? String(out.prefix(cap)) + "…" : out
    }

    /// Returns false once `out` passed `cap` (the caller stops).
    private func writeJSON(into out: inout String, cap: Int) -> Bool {
        func quoted(_ s: String) -> String {
            var q = "\""
            for u in s.unicodeScalars {
                switch u {
                case "\"": q += "\\\""
                case "\\": q += "\\\\"
                case _ where u.value < 0x20 || u.value == 0x7F: q += String(format: "\\u%04x", u.value)
                default: q.unicodeScalars.append(u)
                }
            }
            return q + "\""
        }
        switch self {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .int(let n): out += String(n)
        case .bigInt(let raw): out += "{\"$int\":\"0x" + raw.reversed().map { String(format: "%02x", $0) }.joined() + "\"}"
        case .real(let f): out += f.isFinite ? String(f) : "null"
        case .float(let f): out += f.isFinite ? String(f) : "null"
        case .date(let f): out += "{\"$date\":" + (f.isFinite ? String(f) : "null") + "}"
        case .string(let s): out += quoted(s)
        case .data(let d): out += "{\"$data\":\(d.count)}"
        case .uuid(let u): out += "{\"$uuid\":\"" + u.map { String(format: "%02x", $0) }.joined() + "\"}"
        case .fragment(let f): out += "{\"$opack\":\(f.bytes.count)}"
        case .array(let items):
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += "," }
                if !item.writeJSON(into: &out, cap: cap) || out.utf8.count > cap { return false }
            }
            out += "]"
        case .dict(let pairs):
            out += "{"
            for (i, p) in pairs.enumerated() {
                if i > 0 { out += "," }
                if case .string(let k) = p.key { out += quoted(k) } else { out += quoted(p.key.text) }
                out += ":"
                if !p.value.writeJSON(into: &out, cap: cap) || out.utf8.count > cap { return false }
            }
            out += "}"
        }
        return out.utf8.count <= cap
    }
}

// MARK: - Advertised tree (`/info` extension) and pushed configuration

/// A property-list-shaped value this app pushes to the adapter as YAML and sends to the phone as
/// OPACK. `map` keeps the order given.
indirect enum VDPTree: Equatable, Sendable {
    case bool(Bool)
    case int(Int64)
    case string(String)
    case list([VDPTree])
    case map([VDPTreeEntry])
    /// A real number (float characteristics of the catalog accessories). YAML: Swift's shortest
    /// round-trip text, which always carries a `.` or an exponent, so the adapter reads a real.
    case real(Double)

    subscript(key: String) -> VDPTree? {
        guard case .map(let entries) = self else { return nil }
        return entries.first { $0.key == key }?.value
    }

    var opack: OPACKValue {
        switch self {
        case .bool(let b): return .bool(b)
        case .int(let n): return .int(n)
        case .string(let s): return .string(s)
        case .list(let items): return .array(items.map(\.opack))
        case .map(let entries): return .dict(entries.map { OPACKPair(key: .string($0.key), value: $0.value.opack) })
        case .real(let f): return .real(f)
        }
    }

    private static func scalar(_ v: VDPTree) -> String {
        switch v {
        case .bool(let b): return b ? "true" : "false"
        case .int(let n): return String(n)
        case .string(let s):
            return "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        case .real(let f): return String(f)
        case .list, .map: return ""
        }
    }

    private static func key(_ k: String) -> String {
        func letter(_ b: UInt8) -> Bool { (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) || b == 0x5F }
        let u = Array(k.utf8)
        let bare = !u.isEmpty && letter(u[0]) && u.allSatisfy { letter($0) || (0x30...0x39).contains($0) }
            && !["true", "false", "null", "yes", "no", "on", "off"].contains(k.lowercased())
        return bare ? k : scalar(.string(k))
    }

    /// Flow-style YAML text of `self` (`{k: v,k: v}` / `[a,b]`). Same scalars and keys as the block
    /// form, so the adapter's YAML parser yields the same value: only the layout differs.
    /// No space after `,`: in a flow collection `,` ends a plain scalar; `: ` is kept because a
    /// plain key needs it.
    var flowText: String {
        switch self {
        case .map(let entries): return "{" + entries.map { Self.key($0.key) + ": " + $0.value.flowText }.joined(separator: ",") + "}"
        case .list(let items): return "[" + items.map(\.flowText).joined(separator: ",") + "]"
        default: return Self.scalar(self)
        }
    }

    /// `flowWidth` used for the pushed `vehicleStateProtocolInfo` tree: each characteristic and
    /// control entry (and any other container that fits) is one flow-style line. All catalog
    /// accessories: block form 47725 B, this form 25787 B; the parsed value is the same.
    static let compactFlowWidth = 256

    /// YAML lines for `key: self` at `indent` spaces. Strings are always double-quoted.
    /// A list holds scalars or maps (a map item starts on the `- ` line). A map or list whose
    /// `flowText` is at most `flowWidth` characters is written in flow style on its line
    /// (0 = block style throughout).
    func yamlLines(key k: String, indent: Int, firstPrefix: String? = nil, flowWidth: Int = 0) -> [String] {
        let pre = firstPrefix ?? String(repeating: " ", count: indent)
        let name = Self.key(k)
        switch self {
        case .map(let entries):
            if entries.isEmpty { return ["\(pre)\(name): {}"] }
            if flowWidth > 0 { let f = flowText; if f.utf8.count <= flowWidth { return ["\(pre)\(name): \(f)"] } }
            return ["\(pre)\(name):"] + entries.flatMap { $0.value.yamlLines(key: $0.key, indent: indent + 2, flowWidth: flowWidth) }
        case .list(let items):
            if items.isEmpty { return ["\(pre)\(name): []"] }
            if flowWidth > 0 { let f = flowText; if f.utf8.count <= flowWidth { return ["\(pre)\(name): \(f)"] } }
            var out = ["\(pre)\(name):"]
            let dash = String(repeating: " ", count: indent + 2) + "- "
            for item in items {
                if case .map(let entries) = item {
                    if flowWidth > 0 { let f = item.flowText; if f.utf8.count <= flowWidth { out.append(dash + f); continue } }
                    for (n, e) in entries.enumerated() {
                        out += e.value.yamlLines(key: e.key, indent: indent + 4, firstPrefix: n == 0 ? dash : nil, flowWidth: flowWidth)
                    }
                } else {
                    out.append(dash + Self.scalar(item))
                }
            }
            return out
        default:
            return ["\(pre)\(name): \(Self.scalar(self))"]
        }
    }
}

struct VDPTreeEntry: Equatable, Sendable {
    var key: String
    var value: VDPTree
    init(_ key: String, _ value: VDPTree) { self.key = key; self.value = value }
}

/// What this app pushes so that the adapter advertises and relays VehicleDataProtocol.
enum VDPInfo {
    /// Plug-in name. [APPLE] `AirPlayCopyServerInfo` passes this constant to
    /// `VehicleDataProtocolServerCreatePluginConfig` and uses it as the `pluginMapping` key.
    static let pluginName = "Communication Plug-in"
    /// [APPLE] constant CFString written under `protocolVersion`.
    static let protocolVersion = "1.0"
    /// [3P] value of every characteristic's `priority` (key name is [APPLE]).
    static let priority: Int64 = 1
    /// [3P] `maximumLength` for string / dictionary / array characteristics (key name is [APPLE]).
    static let maximumLength: Int64 = 65_535

    /// The `vehicleStateProtocolInfo` fields whose value or layout has no Apple source and comes
    /// from LIVI [3P].
    static let thirdPartyFields: [String] = [
        "characteristic.type/service.type/accessory.type encoded as integer (ids are Apple)",
        "characteristic.format numeric code = index in the SDK format-name table (0 bool, 1 uint8, 3 uint32, 10 string, 12 dictionary, 13 array)",
        "characteristic.priority=1",
        "characteristic.writable (= not oemWritable)",
        "characteristic.oemWritable as bool (from schema oemWritability always/none)",
        "characteristic.maximumLength=65535 on string/dictionary/array",
        "characteristic.minimumValue/maximumValue/stepValue on the uint8 enumerations",
        "set of keys present per characteristic",
    ]

    private static func tree(_ c: VDP.Characteristic) -> VDPTree {
        var e: [VDPTreeEntry] = [
            .init("iid", .int(Int64(c.iid))),                 // [APPLE] key (`__TransformConfigForCharacteristic`)
            .init("type", .int(Int64(c.type))),               // [APPLE] key + id; integer encoding [3P]
            .init("format", .int(c.format.code)),             // [APPLE] key; code see `VDP.Format.code`
            .init("mutable", .bool(c.mutable)),               // [APPLE] schema `mutable: true` (all 16 of Navigation)
            .init("writable", .bool(!c.carOwned || c.shared)), // [APPLE] key; value rule [3P]
            .init("oemWritable", .bool(c.carOwned)),          // [APPLE] key + schema oemWritability; bool mapping [3P]
            .init("priority", .int(priority)),                // [APPLE] key; value [3P]
        ]
        if let r = c.range {
            e += [.init("minimumValue", .int(r.min)), .init("maximumValue", .int(r.max)), .init("stepValue", .int(r.step))]
        }
        if let r = c.floatRange {                                  // [APPLE] keys; values [3P]
            e += [.init("minimumValue", .real(r.min)), .init("maximumValue", .real(r.max)), .init("stepValue", .real(r.step))]
        }
        if [.string, .dictionary, .array, .data].contains(c.format) {
            e.append(.init("maximumLength", .int(maximumLength)))  // [APPLE] key; presence + value [3P]
        }
        if c.statesEnabled { e.append(.init("disabled", .bool(false))) }          // [3P] key + value
        if let u = c.units { e.append(.init("units", .int(u))) }                  // [APPLE] key; code [3P]
        if c.supportsInvalid { e.append(.init("supportsInvalid", .bool(true))) }  // [APPLE] key + schema flag
        switch c.initial {
        case .bool(let b)?: e.append(.init("initialValue", .bool(b)))             // [APPLE] key
        case .int(let n)?: e.append(.init("initialValue", .int(n)))
        case .string(let s)?: e.append(.init("initialValue", .string(s)))
        case .real(let f)?: e.append(.init("initialValue", .real(f)))
        default: break
        }
        return .map(e)
    }

    /// A control of a catalog service. Keys `iid`, `type`, `hasResponse`, `priority`,
    /// `requestParameters` are [APPLE] (SDK key list); `sender` (0 = sent by the phone), the
    /// `{name, format}` parameter entries and every value are [3P].
    private static func tree(_ c: VDPControl) -> VDPTree {
        var e: [VDPTreeEntry] = [
            .init("iid", .int(Int64(c.iid))),
            .init("type", .int(Int64(c.type))),
            .init("sender", .int(0)),
            .init("hasResponse", .bool(true)),
            .init("priority", .int(priority)),
        ]
        if !c.parameters.isEmpty {
            e.append(.init("requestParameters", .list(c.parameters.map {
                .map([.init("name", .string($0.name)), .init("format", .int($0.format.code))])
            })))
        }
        return .map(e)
    }

    /// One catalog accessory, in the layout of the Navigation accessory. A service with controls
    /// carries them under `controls` ([3P] key).
    static func tree(_ a: VDPAccessory) -> VDPTree {
        .map([
            .init("iid", .int(Int64(a.iid))),
            .init("type", .int(Int64(a.type))),
            .init("version", .string(VDP.accessoryVersion)),
            .init("services", .list(a.services.map { s in
                var e: [VDPTreeEntry] = [
                    .init("iid", .int(Int64(s.iid))),
                    .init("type", .int(Int64(s.type))),
                    .init("characteristics", .list(s.characteristics.map(tree))),
                ]
                if !s.controls.isEmpty { e.append(.init("controls", .list(s.controls.map(tree)))) }
                return .map(e)
            })),
        ])
    }

    /// `accessories` with the enabled catalog accessories after Navigation, in catalog order.
    /// No id enabled = `accessories` (the Navigation-only tree).
    static func accessories(enabled ids: [String], cluster: VDPCatalog.ClusterConfig = .standard) -> VDPTree {
        guard case .list(let nav) = accessories else { return accessories }
        return .list(nav + VDPCatalog.advertised(ids, cluster: cluster).map(tree))
    }

    /// `info` for the enabled catalog accessories.
    static func info(enabled ids: [String], cluster: VDPCatalog.ClusterConfig = .standard) -> VDPTree {
        .map([
            .init("protocolVersion", .string(protocolVersion)),
            .init("pluginCount", .int(1)),
            .init("pluginMapping", .map([.init(pluginName, .int(VDP.pluginID))])),
            .init("pluginConfigs", .list([
                .map([
                    .init("name", .string(pluginName)),
                    .init("pluginID", .int(VDP.pluginID)),
                    .init("accessories", accessories(enabled: ids, cluster: cluster)),
                ]),
            ])),
        ])
    }

    /// The `accessories` array: one accessory (Navigation / Route Sharing, `0E000002`), 3 services,
    /// 16 characteristics, iids 256–275. Accessory / service keys `iid`, `type`, `version`,
    /// `services`, `characteristics` are [APPLE] (`__TransformConfigForAccessory` / `…ForService`).
    static let accessories: VDPTree = .list([
        .map([
            .init("iid", .int(Int64(VDP.accessoryIID))),
            .init("type", .int(Int64(VDP.accessoryType))),
            .init("version", .string(VDP.accessoryVersion)),
            .init("services", .list(VDP.services.map { s in
                .map([
                    .init("iid", .int(Int64(s.iid))),
                    .init("type", .int(Int64(s.type))),
                    .init("characteristics", .list(VDP.navigation.filter { $0.service == s.name }.map(tree))),
                ])
            })),
        ]),
    ])

    /// The `/info` `vehicleStateProtocolInfo` value. Top-level layout is [APPLE]
    /// (`AirPlayCopyServerInfo` +0x1244..+0x13e4): `protocolVersion` string "1.0", `pluginCount`
    /// int 1, `pluginMapping` {name: int id}, `pluginConfigs` [plug-in config]. Plug-in config =
    /// `{accessories: […]}` plus `pluginID` and `name` ([APPLE]
    /// `VehicleDataProtocolServerCreatePluginConfig`, `__CreateConfiguration`).
    static let info: VDPTree = .map([
        .init("protocolVersion", .string(protocolVersion)),
        .init("pluginCount", .int(1)),
        .init("pluginMapping", .map([.init(pluginName, .int(VDP.pluginID))])),
        .init("pluginConfigs", .list([
            .map([
                .init("name", .string(pluginName)),
                .init("pluginID", .int(VDP.pluginID)),
                .init("accessories", accessories),
            ]),
        ])),
    ])

    /// The pushed `info_extensions:` block (the adapter merges each key into `/info` after
    /// checking key name, types and size; it authors none of it).
    static let infoExtensionsYAML: String =
        (["info_extensions:"] + info.yamlLines(key: VDP.infoKey, indent: 2, flowWidth: VDPTree.compactFlowWidth)).joined(separator: "\n") + "\n"

    /// The pushed `data_streams:` block: the client types the adapter relays unparsed.
    static let dataStreamsYAML = "data_streams:\n  relay:\n    - \(VDP.clientTypeHigh)\n    - \(VDP.clientType)\n"

    /// The pushed `setup_features:` block: the token the adapter's own (box-driven) SETUP answer
    /// adds when the phone proposed it. With app-driven SETUP this app authors that answer
    /// (`VehicleConfig.enabledFeatures(proposed:)`).
    static let setupFeaturesYAML = "setup_features:\n  if_proposed:\n    - \(VDP.featureToken)\n"

    /// Everything VehicleDataProtocol adds to the pushed configuration; "" when the setting is
    /// off, so the default document is unchanged.
    static func pushedYAML(enabled: Bool) -> String {
        enabled ? dataStreamsYAML + setupFeaturesYAML + infoExtensionsYAML : ""
    }
}

// MARK: - Responder

/// The VehicleDataProtocol server: answers the phone's requests from the values this app provides
/// and the values the phone wrote. Pure state machine; nothing here touches a socket.
struct VDPResponder {
    /// One message to send (the RCS payload) on a relayed stream.
    struct Reply: Equatable, Sendable {
        var stream: UInt32
        var message: [UInt8]
    }

    /// What handling one message produced.
    struct Outcome: Sendable {
        /// Messages to send, in order.
        var replies: [Reply] = []
        /// What happened, for the state and the log (`VDPRecord`). Values are carried as stored
        /// and described only after the replies are on their way.
        var records: [VDPRecord] = []
        var log: [String] = []
    }

    /// The response fields that rest on LIVI only.
    static let thirdPartyPoints: [String] = [
        "controlRequest answered with controlResponse errors {iid: -6735} (no control is declared)",
        "status -6735 for an unknown command in generalError (Apple code for this case not extracted)",
        "updateNotify is sent on the stream the iid was registered on",
        "the updateNotify confirming a phone write is sent after the writeResponse",
    ]

    /// Further [3P]-only points that apply once a catalog accessory with controls is advertised.
    static let thirdPartyControlPoints: [String] = [
        "a declared control is answered with controlResponse values {iid: null}",
        "controlRequest values = {control iid: parameter dictionary}",
    ]

    /// `accessories` of the advertised tree, as sent in `configResponse`.
    private let accessories: OPACKValue
    /// iid → the phone may write it ([APPLE] key `writable` of the advertised tree).
    private let phoneWritable: [Int64: Bool]
    /// iid → this app provides a value for it as well (`oemWritable`); with `phoneWritable` = shared.
    private let carWritable: [Int64: Bool]
    /// Declared control iids (`controls` of a service; catalog accessories only).
    private let controls: Set<Int64>
    /// The last value this app set per iid (`setHost`): what a shared iid falls back to when the
    /// phone's session ends.
    private var hostSet: [Int64: OPACKValue] = [:]
    /// Current value per iid: this app's (`OPACKValue` scalars) or the phone's (`.fragment`).
    private(set) var cache: [Int64: OPACKValue] = [:]
    /// iid → the stream its `registerRequest` arrived on.
    private(set) var registered: [Int64: UInt32] = [:]
    /// Open VDP streams → lane name (`vdp-high` / `vdp`).
    private(set) var lanes: [UInt32: String] = [:]

    init(accessories: VDPTree = VDPInfo.accessories) {
        self.accessories = accessories.opack
        var writable: [Int64: Bool] = [:], car: [Int64: Bool] = [:]
        var declared: Set<Int64> = []
        if case .list(let accs) = accessories {
            for a in accs {
                guard case .list(let services)? = a["services"] else { continue }
                for s in services {
                    if case .list(let list)? = s["controls"] {
                        for c in list { if case .int(let iid)? = c["iid"] { declared.insert(iid) } }
                    }
                    guard case .list(let chars)? = s["characteristics"] else { continue }
                    for c in chars {
                        if case .int(let iid)? = c["iid"] {
                            writable[iid] = c["writable"] == .bool(true)
                            car[iid] = c["oemWritable"] == .bool(true)
                        }
                    }
                }
            }
        }
        phoneWritable = writable
        carWritable = car
        controls = declared
    }

    /// Characteristic iids of the advertised tree, ascending.
    var characteristicIIDs: [Int64] { phoneWritable.keys.sorted() }

    // MARK: Streams

    mutating func streamUp(_ stream: UInt32, lane: String) { lanes[stream] = lane }

    /// A stream ended: its registrations end with it. With no stream left the values the phone
    /// wrote are dropped (they belong to that phone session); this app's values are kept.
    mutating func streamDown(_ stream: UInt32) {
        lanes[stream] = nil
        registered = registered.filter { $0.value != stream }
        if lanes.isEmpty {
            cache = cache.filter { phoneWritable[$0.key] == false }
            // A shared iid goes back to the value this app last set.
            for (iid, v) in hostSet where phoneWritable[iid] == true { cache[iid] = v }
        }
    }

    private func lane(_ stream: UInt32) -> String { lanes[stream] ?? "stream-\(stream)" }

    // MARK: Message construction

    /// The outer message for one plug-in message.
    static func wrap(_ inner: OPACKValue) -> [UInt8] {
        OPACKValue.dict([
            OPACKPair(key: .string("pluginID"), value: .int(VDP.pluginID)),
            OPACKPair(key: .string("pluginData"), value: .data(inner.encoded())),
        ]).encoded()
    }

    /// [APPLE] `VehicleDataProtocolServerCreateCommand`: `command`; `transactionID` when given;
    /// then either `error` alone (non-zero status) or `values` / `errors`, each only when present.
    static func command(_ name: String, transaction: OPACKValue?, values: OPACKValue? = nil,
                        errors: OPACKValue? = nil, error: Int64 = 0) -> OPACKValue {
        var pairs = [OPACKPair(key: .string("command"), value: .string(name))]
        if let transaction { pairs.append(OPACKPair(key: .string("transactionID"), value: transaction)) }
        if error != 0 {
            pairs.append(OPACKPair(key: .string("error"), value: .int(error)))
        } else {
            if let values { pairs.append(OPACKPair(key: .string("values"), value: values)) }
            if let errors { pairs.append(OPACKPair(key: .string("errors"), value: errors)) }
        }
        return .dict(pairs)
    }

    private static func nonEmpty(_ pairs: [OPACKPair]) -> OPACKValue? { pairs.isEmpty ? nil : .dict(pairs) }

    /// [APPLE] `__CopyCharacteristicValues`: per iid the value, or a status in `errors`.
    private func copyValues(_ iids: [Int64]) -> (held: [OPACKPair], missing: [OPACKPair]) {
        var held: [OPACKPair] = [], missing: [OPACKPair] = []
        for iid in iids {
            if let v = cache[iid], phoneWritable[iid] != nil {
                held.append(OPACKPair(key: .int(iid), value: v))
            } else {
                missing.append(OPACKPair(key: .int(iid), value: .int(VDP.statusNoValue)))
            }
        }
        return (held, missing)
    }

    // MARK: Phone → car

    /// One VDP message from the phone (the RCS payload) that arrived on `stream`.
    mutating func onPhone(stream: UInt32, payload: [UInt8]) -> Outcome {
        var out = Outcome()
        let lane = lane(stream)
        guard let outer = try? OPACKScan(payload), outer.items[0].kind == .dict else {
            out.log.append("\(lane) message is not an OPACK dictionary (\(payload.count) B) — not answered")
            return out
        }
        let plugin = outer.member(0, "pluginID").flatMap { outer.int($0) }
        var innerBytes: [UInt8]?
        if let item = outer.member(0, "pluginData") {
            // [DEVICE] OPACK carried as data; a plain dictionary is accepted too.
            innerBytes = outer.data(item) ?? (outer.items[outer.resolved(item)].kind == .dict ? outer.fragment(item).standalone() : nil)
        }
        guard plugin == VDP.pluginID, let bytes = innerBytes, let inner = try? OPACKScan(bytes), inner.items[0].kind == .dict else {
            out.log.append("\(lane) message for pluginID \(plugin.map(String.init) ?? "-") without a readable pluginData — not answered")
            return out
        }
        // The transaction id goes back exactly as the phone encoded it.
        let transaction = inner.member(0, "transactionID").map { OPACKValue.fragment(inner.fragment($0)) }
        let tid = inner.member(0, "transactionID").flatMap { inner.int($0) }.map(String.init) ?? "-"
        let values = inner.member(0, "values")
        let name = inner.member(0, "command").flatMap { inner.string($0) } ?? ""

        func reply(_ response: String, _ message: OPACKValue) {
            out.log.append("TX \(lane) \(response) tid=\(tid)")
            out.replies.append(Reply(stream: stream, message: Self.wrap(message)))
        }
        // [APPLE] every request branch refuses a missing transactionID before doing anything.
        let isRequest = name.hasSuffix("Request")
        if isRequest && transaction == nil {
            out.log.append("\(lane) \(name) without transactionID — not answered")
            return out
        }
        switch name {
        case "configRequest":
            let config = OPACKValue.dict([OPACKPair(key: .string("accessories"), value: accessories)])
            reply("configResponse", Self.command("configResponse", transaction: transaction, values: config))
            out.records.append(.config(lane: lane))

        case "registerRequest", "readRequest", "unregisterRequest":
            let response = name.replacingOccurrences(of: "Request", with: "Response")
            var iids: [Int64]
            switch values.map({ inner.items[inner.resolved($0)].kind }) {
            case .array?:
                iids = inner.children(inner.resolved(values!)).compactMap { inner.int($0) }
            case .string?, .cString?:
                // [APPLE] a string `values` must be "*": every characteristic.
                guard inner.string(values!) == "*", name != "readRequest" else {
                    reply(response, Self.command(response, transaction: transaction, error: VDP.statusUnsupported))
                    return out
                }
                iids = characteristicIIDs
            default:
                reply(response, Self.command(response, transaction: transaction, error: VDP.statusBadType))
                return out
            }
            if name == "unregisterRequest" {
                for iid in iids { registered[iid] = nil }
                reply(response, Self.command(response, transaction: transaction))
                out.records.append(.unregister(lane: lane, iids: iids.map(Int.init)))
                return out
            }
            if name == "registerRequest" {
                for iid in iids where phoneWritable[iid] != nil { registered[iid] = stream }
            }
            let (held, missing) = copyValues(iids)
            reply(response, Self.command(response, transaction: transaction, values: Self.nonEmpty(held), errors: Self.nonEmpty(missing)))
            out.records.append(name == "registerRequest"
                ? .register(lane: lane, iids: iids.map(Int.init), held: held.count, missing: missing.count)
                : .read(lane: lane, iids: iids.map(Int.init), held: held.count, missing: missing.count))

        case "writeRequest":
            guard let values, inner.items[inner.resolved(values)].kind == .dict else {
                reply("writeResponse", Self.command("writeResponse", transaction: transaction, error: VDP.statusBadType))
                return out
            }
            var current: [OPACKPair] = [], statuses: [OPACKPair] = []
            var writes: [VDPRecord.Write] = []
            // Accepted writes to echo, grouped by the stream that gets the `updateNotify`.
            var echo: [(stream: UInt32, pairs: [OPACKPair])] = []
            for p in inner.pairs(inner.resolved(values)) {
                guard let iid = inner.int(p.key) else { continue }
                // The phone's own bytes for the value: stored and echoed as they are.
                let written = OPACKValue.fragment(inner.fragment(p.value))
                let allowed = phoneWritable[iid] == true
                let status = allowed ? VDP.statusOK : VDP.statusUnsupported
                if allowed {
                    cache[iid] = written
                    // The stream the iid is registered on; the writer's stream otherwise.
                    let to = registered[iid] ?? stream
                    if let i = echo.firstIndex(where: { $0.stream == to }) {
                        echo[i].pairs.append(OPACKPair(key: .int(iid), value: written))
                    } else {
                        echo.append((to, [OPACKPair(key: .int(iid), value: written)]))
                    }
                } else if let now = cache[iid] {
                    // [APPLE] a refused write is answered with the value the car holds.
                    current.append(OPACKPair(key: .int(iid), value: now))
                }
                statuses.append(OPACKPair(key: .int(iid), value: .int(status)))
                writes.append(.init(iid: Int(iid), status: Int(status), value: written))
            }
            reply("writeResponse", Self.command("writeResponse", transaction: transaction,
                                                values: Self.nonEmpty(current), errors: Self.nonEmpty(statuses)))
            // The confirming update, every accepted write, directly after the `writeResponse`
            // (see the file header for the sources).
            for e in echo {
                let message = Self.wrap(Self.command("updateNotify", transaction: nil, values: .dict(e.pairs)))
                out.log.append("TX \(self.lane(e.stream)) updateNotify \(e.pairs.count) values, \(message.count) B (echo of the phone's write)")
                out.replies.append(Reply(stream: e.stream, message: message))
            }
            out.records.append(.write(lane: lane, writes: writes))

        case "controlRequest":
            // [3P] a control that is not declared is refused by iid; a declared one (catalog
            // accessories) is answered `{iid: null}` and recorded with its parameters.
            var refused: [OPACKPair] = [], answered: [OPACKPair] = []
            var calls: [VDPRecord.Call] = []
            if let values, inner.items[inner.resolved(values)].kind == .dict {
                for p in inner.pairs(inner.resolved(values)) {
                    guard let iid = inner.int(p.key) else { continue }
                    if controls.contains(iid) {
                        answered.append(OPACKPair(key: .int(iid), value: .null))
                        calls.append(.init(iid: Int(iid), parameters: .fragment(inner.fragment(p.value))))
                    } else {
                        refused.append(OPACKPair(key: .int(iid), value: .int(VDP.statusUnsupported)))
                    }
                }
            }
            reply("controlResponse", Self.command("controlResponse", transaction: transaction,
                                                  values: Self.nonEmpty(answered), errors: Self.nonEmpty(refused)))
            out.records.append(calls.isEmpty ? .other(lane: lane, command: "controlRequest") : .control(lane: lane, calls: calls))

        case _ where isRequest:
            // [APPLE] an unknown command is answered with `generalError`.
            out.log.append("\(lane) unknown request \"\(name)\"")
            reply("generalError", Self.command("generalError", transaction: transaction, error: VDP.statusUnsupported))
            out.records.append(.other(lane: lane, command: String(name.prefix(64))))

        default:
            // Responses, notifies and `generalError` from the phone owe no answer.
            out.log.append("\(lane) \"\(name)\" from the phone — not answered")
            out.records.append(.other(lane: lane, command: String(name.prefix(64))))
        }
        return out
    }

    // MARK: Car → phone

    /// Values this app provides. A changed value of a registered iid goes out as `updateNotify`
    /// on the stream that registered it. iids outside the tree are refused.
    mutating func setHost(_ values: [Int: OPACKValue]) -> Outcome {
        var out = Outcome()
        var refused: [Int] = []
        var changed: [Int64: OPACKValue] = [:]
        var set = 0
        for iid in values.keys.sorted() {
            let key = Int64(iid), v = values[iid]!
            guard phoneWritable[key] != nil else { refused.append(iid); continue }
            set += 1
            hostSet[key] = v
            if cache[key] != v {
                cache[key] = v
                changed[key] = v
            }
        }
        let notified: Int
        (out, notified) = notify(changed)
        out.records.append(.hostValues(set: set, changed: changed.count, cleared: 0, notified: notified, refused: refused))
        return out
    }

    /// Forget values (the iids then read as "no value").
    mutating func clearHost(_ iids: [Int]) -> Outcome {
        var out = Outcome()
        var cleared = 0
        for iid in iids {
            hostSet[Int64(iid)] = nil
            if cache.removeValue(forKey: Int64(iid)) != nil { cleared += 1 }
        }
        out.records.append(.hostValues(set: 0, changed: 0, cleared: cleared, notified: 0, refused: []))
        return out
    }

    private func notify(_ changed: [Int64: OPACKValue]) -> (Outcome, Int) {
        var out = Outcome()
        var notified = 0
        // High-priority stream first, then by stream id.
        let order = lanes.keys.sorted { (lanes[$0] == "vdp-high" ? 0 : 1, $0) < (lanes[$1] == "vdp-high" ? 0 : 1, $1) }
        for stream in order {
            let pairs = changed.keys.sorted().filter { registered[$0] == stream }.map { OPACKPair(key: .int($0), value: changed[$0]!) }
            if pairs.isEmpty { continue }
            notified += pairs.count
            out.log.append("TX \(lane(stream)) updateNotify \(pairs.count) values")
            out.replies.append(Reply(stream: stream, message: Self.wrap(Self.command("updateNotify", transaction: nil, values: .dict(pairs)))))
        }
        return (out, notified)
    }

    /// The plug-in message inside an outer message, decoded (tests, summaries).
    static func inner(of message: [UInt8]) -> OPACKValue? {
        guard let outer = try? OPACK.decodePrefix(message).value, outer["pluginID"] == .int(VDP.pluginID) else { return nil }
        switch outer["pluginData"] {
        case .data(let d)?: return try? OPACK.decodePrefix(d).value
        case .dict(let d)?: return .dict(d)
        default: return nil
        }
    }

    static let summaryLimit = 32 * 1024

    /// Top-level keys of a VDP message as far as each decodes — `pluginID`, `pluginData`,
    /// `pluginID=<n>`, `command=<name>`, `pluginData.<key>` — without decoding the values.
    /// The plug-in message of a payload above `summaryLimit` is not scanned (`pluginData=<n> B`).
    static func summaryKeys(_ payload: [UInt8]) -> [String] {
        guard let outer = try? OPACKScan(payload), outer.items[0].kind == .dict else { return [] }
        func keyText(_ scan: OPACKScan, _ i: Int) -> String {
            String((scan.string(i) ?? scan.int(i).map(String.init) ?? "?").prefix(64))
        }
        var keys = outer.pairs(0).map { keyText(outer, $0.key) }
        if let id = outer.member(0, "pluginID").flatMap({ outer.int($0) }) { keys.append("pluginID=\(id)") }
        if payload.count > summaryLimit {
            keys.append("pluginData=\(payload.count) B")
        } else if let item = outer.member(0, "pluginData"), let d = outer.data(item), let inner = try? OPACKScan(d), inner.items[0].kind == .dict {
            if let cmd = inner.member(0, "command").flatMap({ inner.string($0) }) { keys.append("command=\(cmd.prefix(64))") }
            keys += inner.pairs(0).map { "pluginData." + keyText(inner, $0.key) }
        }
        return Array(keys.prefix(24))
    }
}

// MARK: - Records

/// One thing that happened on the VDP streams: a request of the phone or a change of the values
/// this app provides.
enum VDPRecord: Equatable, Sendable {
    struct Write: Equatable, Sendable {
        let iid: Int
        let status: Int
        /// The written value as stored (the phone's bytes).
        let value: OPACKValue
        /// `text`, once computed (`described()`): describing a large value decodes it.
        var cachedText: String?
        /// The written value, described (`VDP.describe`).
        var text: String { cachedText ?? VDP.describe(iid: iid, value: value) }

        init(iid: Int, status: Int, value: OPACKValue) {
            self.iid = iid; self.status = status; self.value = value
        }
    }

    /// The record with every written value described once, so later uses of `text` / `logLine`
    /// do not decode again.
    func described() -> VDPRecord {
        guard case .write(let lane, let writes) = self else { return self }
        return .write(lane: lane, writes: writes.map { w in
            var d = w
            d.cachedText = w.text
            return d
        })
    }

    case config(lane: String)
    case register(lane: String, iids: [Int], held: Int, missing: Int)
    case unregister(lane: String, iids: [Int])
    case read(lane: String, iids: [Int], held: Int, missing: Int)
    case write(lane: String, writes: [Write])
    /// `refused` lists iids that are not characteristics of the advertised tree.
    case hostValues(set: Int, changed: Int, cleared: Int, notified: Int, refused: [Int])
    case other(lane: String, command: String)
    /// Declared controls the phone invoked (`controlRequest`), each with its parameters as sent.
    case control(lane: String, calls: [Call])

    struct Call: Equatable, Sendable {
        let iid: Int
        /// The parameter value as the phone encoded it.
        let parameters: OPACKValue
        var text: String { VDP.describe(iid: iid, value: parameters) }
    }

    var logLine: String {
        switch self {
        case .config(let lane): return "vdp config lane=\(lane)"
        case .register(let lane, let iids, let held, let missing):
            return "vdp register lane=\(lane) iids=\(iids.count) held=\(held) missing=\(missing)"
        case .unregister(let lane, let iids): return "vdp unregister lane=\(lane) iids=\(iids)"
        case .read(let lane, let iids, let held, let missing):
            return "vdp read lane=\(lane) iids=\(iids) held=\(held) missing=\(missing)"
        case .write(let lane, let writes):
            return "vdp write lane=\(lane) " + writes.map { "\(VDP.name(iid: $0.iid))=\($0.text) status=\($0.status)" }.joined(separator: ", ")
        case .hostValues(let set, let changed, let cleared, let notified, let refused):
            return "vdp hostValues set=\(set) changed=\(changed) cleared=\(cleared) notified=\(notified) refused=\(refused)"
        case .other(let lane, let command): return "vdp other lane=\(lane) command=\(command)"
        case .control(let lane, let calls):
            return "vdp control lane=\(lane) " + calls.map { "\(VDP.name(iid: $0.iid))(\($0.text))" }.joined(separator: ", ")
        }
    }
}

// MARK: - State

/// What this app provides and what the phone has done, since the OCBM link came up. Pure value.
struct VDPState: Equatable, Sendable {
    struct PhoneWrite: Equatable, Sendable {
        var text: String
        var status: Int
        var count: Int
        var date: Date
        /// Encoded size of the written value.
        var bytes = 0
    }

    /// Values this app provides, by iid (car-owned characteristics).
    var carValues: [Int: OPACKValue] = VDP.defaultCarValues
    /// VDP streams the adapter relays (`vdp-high`, `vdp`).
    private(set) var streams: Set<String> = []
    /// iids the phone registered for updates.
    private(set) var registered: Set<Int> = []
    private(set) var phoneWrites: [Int: PhoneWrite] = [:]
    private(set) var configRequests = 0
    private(set) var readRequests = 0
    private(set) var otherCommands: [String: Int] = [:]
    /// Declared controls the phone invoked, by control iid.
    private(set) var controlCalls: [Int: PhoneWrite] = [:]
    /// Enabled catalog accessory ids (`VDPCatalog`), in catalog order. Set by `VDPService`.
    var accessories: [String] = []
    /// Messages received from the phone / sent to it on the VDP streams.
    var received = 0
    var sent = 0
    var sentBytes = 0
    /// Messages the adapter reported as not sent (DS_ERR), with the last reason.
    var boxErrors = 0
    var lastBoxError: String?
    /// Values sent to the phone in `updateNotify` for a change made here.
    private(set) var notified = 0
    private(set) var refused: [Int] = []
    /// Largest `updateNotify` sent to confirm a phone write, with the size of that write message.
    var largestEcho = 0
    var largestEchoRequest = 0
    /// Time from a message's arrival in this app to its replies being queued on the OCBM link:
    /// the last write request and the longest of any message.
    var lastWriteHandlingMs = 0.0
    var maxHandlingMs = 0.0

    var streamUp: Bool { !streams.isEmpty }

    mutating func streamEvent(lane: String, up: Bool) {
        if up { streams.insert(lane) } else {
            streams.remove(lane)
            // A stream's registrations end with it; with no stream none remain.
            if streams.isEmpty { registered = [] }
        }
    }

    mutating func apply(_ r: VDPRecord, now: Date = Date()) {
        switch r {
        case .config: configRequests += 1
        case .register(_, let iids, _, _): registered.formUnion(iids.filter { VDP.characteristic(iid: $0) != nil })
        case .unregister(_, let iids): registered.subtract(iids)
        case .read: readRequests += 1
        case .write(_, let writes):
            for w in writes {
                let n = (phoneWrites[w.iid]?.count ?? 0) + 1
                var bytes = 0
                if case .fragment(let f) = w.value { bytes = f.bytes.count }
                phoneWrites[w.iid] = PhoneWrite(text: w.text, status: w.status, count: n, date: now, bytes: bytes)
                // A shared characteristic: the phone's accepted value is the value now provided.
                if w.status == 0, VDP.characteristic(iid: w.iid)?.shared == true,
                   case .fragment(let f) = w.value, let v = try? f.decoded() {
                    switch v {
                    case .bool, .int, .real, .string: carValues[w.iid] = v
                    case .float(let x): carValues[w.iid] = .real(Double(x))
                    default: break
                    }
                }
            }
        case .control(_, let calls):
            for c in calls {
                let n = (controlCalls[c.iid]?.count ?? 0) + 1
                controlCalls[c.iid] = PhoneWrite(text: c.text, status: 0, count: n, date: now)
            }
        case .hostValues(_, _, _, let notified, let refused):
            self.notified += notified
            if !refused.isEmpty { self.refused = refused }
        case .other(_, let command): otherCommands[command, default: 0] += 1
        }
    }

    /// The link ended: forget what the phone did; keep the values this app provides.
    mutating func linkReset() {
        let keep = carValues, ids = accessories
        self = VDPState()
        carValues = keep
        accessories = ids
    }

    /// `get vdp`.
    func snapshot(now: Date = Date()) -> [String: Any] {
        func row(_ iid: Int) -> [String: Any] {
            var d: [String: Any] = ["iid": iid, "name": VDP.name(iid: iid)]
            if let c = VDP.characteristic(iid: iid) { d["type"] = c.typeHex; d["format"] = c.format.rawValue }
            return d
        }
        return [
            "accessory": ["name": VDP.accessoryName, "type": String(format: "%08X", VDP.accessoryType)],
            "streams": streams.sorted(),
            "registered": registered.sorted().map(row),
            "car": carValues.keys.sorted().map { iid -> [String: Any] in
                var d = row(iid)
                d["value"] = carValues[iid]!.jsonObject
                d["text"] = VDP.describe(iid: iid, value: carValues[iid]!)
                return d
            },
            "phoneWrites": phoneWrites.keys.sorted().map { iid -> [String: Any] in
                var d = row(iid)
                let w = phoneWrites[iid]!
                d["text"] = w.text; d["status"] = w.status; d["count"] = w.count; d["bytes"] = w.bytes
                d["ageSeconds"] = (now.timeIntervalSince(w.date) * 10).rounded() / 10
                return d
            },
            "requests": ["config": configRequests, "read": readRequests, "other": otherCommands],
            "accessories": VDPCatalog.all.map { a -> [String: Any] in
                ["id": a.id, "name": a.name, "type": String(format: "%08X", a.type), "iid": a.iid,
                 "enabled": accessories.contains(a.id), "step": a.step, "source": "3P",
                 "extends": a.extends.map { $0 as Any } ?? NSNull(), "title": a.title]
            },
            "controls": controlCalls.keys.sorted().map { iid -> [String: Any] in
                let c = controlCalls[iid]!
                return ["iid": iid, "name": VDP.name(iid: iid), "parameters": c.text, "count": c.count,
                        "ageSeconds": (now.timeIntervalSince(c.date) * 10).rounded() / 10]
            },
            "received": received,
            "sent": sent,
            "sentBytes": sentBytes,
            "box": ["errors": boxErrors, "lastError": lastBoxError.map { $0 as Any } ?? NSNull()],
            "hostValues": ["notified": notified, "refused": refused],
            "echo": ["largestBytes": largestEcho, "largestRequestBytes": largestEchoRequest],
            "handlingMs": ["lastWrite": (lastWriteHandlingMs * 1000).rounded() / 1000, "max": (maxHandlingMs * 1000).rounded() / 1000],
            "gaugeStubs": ["enabled": VDPGaugeStubs.enabled, "advertised": false, "count": VDPGaugeStubs.all.count],
        ]
    }
}

// MARK: - Saved values

/// Car-owned values set by the user (`set vdp`, Vehicle Data window), saved per iid in
/// UserDefaults as `vdp.carValue.<iid>`: Bool for bool, Int64 number for uint8/uint32, String for
/// string. A saved object whose type does not match the characteristic's format is ignored.
struct VDPValueStore: @unchecked Sendable {
    static let keyPrefix = "vdp.carValue."
    let defaults: UserDefaults

    static func key(_ iid: Int) -> String { keyPrefix + String(iid) }

    func save(iid: Int, _ v: OPACKValue) {
        switch v {
        case .bool(let b): defaults.set(b, forKey: Self.key(iid))
        case .int(let n): defaults.set(NSNumber(value: n), forKey: Self.key(iid))
        case .string(let s): defaults.set(s, forKey: Self.key(iid))
        default: break
        }
    }

    func load(iid: Int) -> OPACKValue? {
        guard let c = VDP.characteristic(iid: iid), c.carOwned, let o = defaults.object(forKey: Self.key(iid)) else { return nil }
        switch c.format {
        case .bool:
            guard let n = o as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
            return .bool(n.boolValue)
        case .uint8, .uint32:
            guard let n = o as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            return VDP.parseValue(n.stringValue, for: c)
        case .string:
            return (o as? String).map { .string($0) }
        case .dictionary, .array, .uint64, .int8, .float, .data, .int32:
            return nil
        }
    }

    /// Every saved car-owned value, by iid.
    func loadAll() -> [Int: OPACKValue] {
        var out: [Int: OPACKValue] = [:]
        for c in VDP.navigation where c.carOwned {
            if let v = load(iid: c.iid) { out[c.iid] = v }
        }
        return out
    }

    func removeAll() {
        for c in VDP.navigation where c.carOwned { defaults.removeObject(forKey: Self.key(c.iid)) }
    }
}

// MARK: - Service

/// Lock-guarded owner of the responder and `VDPState`. Messages from the phone arrive on the OCBM
/// read queue (`handle`) and are answered there; values are set from the main actor (window,
/// control server); the state is read from any thread.
final class VDPService: @unchecked Sendable {
    static let shared = VDPService(store: VDPValueStore(defaults: .standard))
    static let didChange = Notification.Name("VDPService.didChange")

    /// Send `messages` (RCS payloads) on `stream`, in order. Set by the app to the DataStream
    /// relay (`DataStreamRelay.send`), which frames them `asyn` / `cmnd`.
    typealias Sender = @Sendable (_ stream: UInt32, _ messages: [[UInt8]]) -> Void

    private let lock = NSLock()
    private var value = VDPState()
    private var responder = VDPResponder()
    private var sender: Sender?
    /// nil = values are not saved (tests).
    private let store: VDPValueStore?
    /// The defaults plus `setDefault` overrides: what "Reset vehicle data values" restores.
    private var base = VDP.defaultCarValues
    /// Enabled catalog accessory ids, catalog order (`configure`); [] = Navigation only.
    private var enabled: [String] = []
    /// A change of `enabled` asked for while a VDP stream was up; applied when the last one closes.
    private var pendingEnabled: [String]?
    /// The values the `clusterContent` tree is built from (`configure`), and a pending change.
    private var cluster = VDPCatalog.ClusterConfig.standard
    private var pendingCluster: VDPCatalog.ClusterConfig?
    /// The simulator state last given (`vehicleChanged`) and the values derived from it.
    private var vehicle = VehicleState()
    private var derived: [Int: OPACKValue] = [:]
    /// Derived values waiting for the rate limit, and when the last batch went out.
    private var pendingDerived: [Int: OPACKValue] = [:]
    private var lastDerivedSendMs: UInt64?
    private var flushScheduled = false
    /// Shortest time between two `updateNotify` batches of simulator values. The rate the phone
    /// needs has no source; the SDK sends on change and coalesces per iid.
    static let vehicleMinIntervalMs: UInt64 = 200
    /// false = the caller drives `flushVehicle` by hand (tests).
    var schedulesFlush = true

    /// Each record with its log line, after its replies were handed to the sender (any thread).
    /// The app lists them in the Metadata window.
    var onRecord: (@Sendable (VDPRecord, String) -> Void)?
    /// A message above this size is recorded (decoded for display, logged) on `recordQueue`, so
    /// the OCBM read queue goes straight on to the next message.
    static let deferRecordAbove = 32 * 1024
    private let recordQueue = DispatchQueue(label: "vdp.records", qos: .utility)
    var log: (@Sendable (String) -> Void)?

    init(store: VDPValueStore? = nil) {
        self.store = store
        if let saved = store?.loadAll() { value.carValues.merge(saved) { _, s in s } }
        _ = responder.setHost(value.carValues)
    }

    var state: VDPState {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func attach(sender: @escaping Sender) {
        lock.lock(); self.sender = sender; lock.unlock()
    }

    /// The OCBM link ended.
    func detach() {
        lock.lock()
        sender = nil
        value.linkReset()
        if let ids = pendingEnabled {
            pendingEnabled = nil
            applyEnabled(ids, cluster: pendingCluster)
            pendingCluster = nil
        } else { rebuild() }
        lock.unlock()
        changed()
    }

    // MARK: Catalog accessories (steps D4 / D5)

    /// The tree to answer with: Navigation plus the enabled catalog accessories. Lock held.
    private func rebuild() {
        responder = VDPResponder(accessories: VDPInfo.accessories(enabled: enabled, cluster: cluster))
        _ = responder.setHost(value.carValues)
    }

    /// Lock held. Values of accessories no longer enabled are dropped; a newly enabled accessory
    /// starts from its advertised initial values, then the simulator's.
    private func applyEnabled(_ ids: [String], cluster newCluster: VDPCatalog.ClusterConfig? = nil) {
        let clusterChanged = newCluster.map { $0 != cluster } ?? false
        if let newCluster { cluster = newCluster }
        enabled = ids
        value.accessories = ids
        let defaults = VDPCatalog.initialValues(enabled: ids, cluster: cluster)
        value.carValues = value.carValues.filter { VDP.characteristic(iid: $0.key)?.accessory == nil || defaults[$0.key] != nil }
        // A changed cluster tree starts again from its advertised values.
        if clusterChanged { for (iid, v) in defaults where VDP.characteristic(iid: iid)?.accessory == "clusterContent" { value.carValues[iid] = v } }
        value.carValues.merge(defaults) { mine, _ in mine }
        derived = VDPCatalog.values(from: vehicle, enabled: ids, engines: cluster.engines)
        value.carValues.merge(derived) { _, d in d }
        pendingDerived = [:]
        rebuild()
    }

    /// The enabled catalog accessories (the saved toggles), any order; unknown ids are ignored.
    /// Must equal what the pushed `/info` extension advertises (`UltraProbe.pushedYAML`). With a
    /// VDP stream up the change waits for the last stream to close: the phone holds the tree it
    /// read at session start.
    func configure(accessories ids: [String], cluster newCluster: VDPCatalog.ClusterConfig = .standard) {
        let want = VDPCatalog.enabled(ids).map(\.id)
        lock.lock()
        if want == enabled && newCluster == cluster { pendingEnabled = nil; pendingCluster = nil; lock.unlock(); return }
        if responder.lanes.isEmpty {
            pendingEnabled = nil; pendingCluster = nil
            applyEnabled(want, cluster: newCluster)
        } else {
            pendingEnabled = want; pendingCluster = newCluster
        }
        lock.unlock()
        changed()
    }

    var enabledAccessories: [String] {
        lock.lock(); defer { lock.unlock() }
        return enabled
    }

    /// The simulator state changed (`VehicleState`: Window ▸ Vehicle Data, `veh set`, the location
    /// source). Derived values that differ from the last derivation are provided; those of
    /// registered iids go out as `updateNotify`, at most one batch per `vehicleMinIntervalMs`.
    func vehicleChanged(_ s: VehicleState, nowMs: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000_000) {
        lock.lock()
        // `climate` / `radio` live here (phone writes, controls, `vehicleSet`); the caller's copy
        // does not replace them.
        let climate = vehicle.climate, radio = vehicle.radio
        vehicle = s
        vehicle.climate = climate
        vehicle.radio = radio
        if let start = demoStartMs { DriveSimulator.applyDemo(&vehicle, second: Int((nowMs &- start) / 1000)) }
        let now = VDPCatalog.values(from: vehicle, enabled: enabled, engines: cluster.engines)
        for (iid, v) in now where derived[iid] != v { pendingDerived[iid] = v }
        derived = now
        guard !pendingDerived.isEmpty else { lock.unlock(); return }
        let waitMs: UInt64 = lastDerivedSendMs.map { nowMs &- $0 < Self.vehicleMinIntervalMs ? Self.vehicleMinIntervalMs - (nowMs &- $0) : 0 } ?? 0
        if waitMs > 0 {
            let schedule = schedulesFlush && !flushScheduled
            if schedule { flushScheduled = true }
            lock.unlock()
            if schedule {
                recordQueue.asyncAfter(deadline: .now() + .milliseconds(Int(waitMs))) { [weak self] in
                    self?.flushVehicle(nowMs: DispatchTime.now().uptimeNanoseconds / 1_000_000)
                }
            }
            return
        }
        lock.unlock()
        flushVehicle(nowMs: nowMs)
    }

    /// Demo drive (`veh demo on|off`): while on, the gauge fields of every `vehicleChanged` state
    /// are replaced by `DriveSimulator.demo` of the whole seconds since it started, so the gauge
    /// values change at most once a second (batches still ≥ `vehicleMinIntervalMs` apart).
    private var demoStartMs: UInt64?

    var demoDrive: Bool {
        lock.lock(); defer { lock.unlock() }
        return demoStartMs != nil
    }

    func setDemoDrive(_ on: Bool, nowMs: UInt64 = DispatchTime.now().uptimeNanoseconds / 1_000_000) {
        lock.lock()
        if on { if demoStartMs == nil { demoStartMs = nowMs } } else { demoStartMs = nil }
        lock.unlock()
        changed()
    }

    /// `get veh` / `get vdp` view of the gauge values: the simulator fields, what the enabled
    /// accessories derive from them, the engine accessories in force.
    func gaugesJSON() -> [String: Any] {
        lock.lock()
        let v = vehicle, on = enabled, e = cluster.engines, demo = demoStartMs != nil, d = derived
        lock.unlock()
        func opt(_ x: Double?) -> Any { x.map { $0 as Any } ?? NSNull() }
        func iid(_ i: Int) -> Any {
            switch d[i] {
            case .int(let n)?: return Int(n)
            case .real(let x)?: return x
            case .bool(let b)?: return b
            default: return NSNull()
            }
        }
        return [
            "demo": demo, "engine": on.contains("engine"), "engineKind": e.kind, "maxRpm": Int(e.maxRpm), "redlineRpm": Int(e.redlineRpm),
            "set": ["speedKmh": opt(v.speedKmh), "engineRpm": opt(v.engineRpm), "gear": v.gear?.rawValue as Any? ?? NSNull(),
                    "gearPosition": v.gearPosition.map { $0 as Any } ?? NSNull(), "fuelPercent": opt(v.fuelPercent),
                    "enginePowerKW": opt(v.enginePowerKW), "fixSpeedKmh": opt(v.fix?.speedMps.map { $0 * 3.6 })] as [String: Any],
            "sent": ["speedKmh": iid(770), "speedMph": iid(771), "speed": iid(VDPCatalog.speedIID), "transmissionMode": iid(1026),
                     "gearPosition": iid(1027), "rpm": iid(VDPCatalog.rpmIID), "rpmState": iid(VDPCatalog.rpmStateIID),
                     "coolantC": iid(VDPCatalog.coolantIID), "fuelLevel": iid(VDPCatalog.fuelLevelIID),
                     "fuelLevelState": iid(VDPCatalog.fuelStateIID), "powerKW": iid(VDPCatalog.powerIID)] as [String: Any],
        ]
    }

    /// Provide the waiting simulator values now.
    func flushVehicle(nowMs: UInt64) {
        lock.lock()
        flushScheduled = false
        guard !pendingDerived.isEmpty else { lock.unlock(); return }
        let batch = pendingDerived
        pendingDerived = [:]
        lastDerivedSendMs = nowMs
        value.carValues.merge(batch) { _, d in d }
        let out = responder.setHost(batch)
        transmit(out)
        lock.unlock()
        finish(out)
        changed()
    }

    /// What the phone's requests change beyond the reply. Lock held. [3P] behaviour, each:
    /// * `play` / `pause` of NowPlayingInformation set the playbackState this app provides (with
    ///   `radio` on: the tuner's `playing`).
    /// * With `radio` on, `nextItem` / `previousItem` / `tuneToFrequency` / `tuneToIdentifier` /
    ///   `changeMediaSource` change the simulated tuner (`VehicleState.radio`).
    /// * An accepted write of a climate characteristic is stored in `VehicleState.climate`; a
    ///   seat level / on write moves the paired value (`VDPCatalog.seatPairs`).
    /// Values that change as a result go out as `updateNotify`; a written value is not sent again
    /// unless a rule changed it (the echo of the phone's bytes confirms it).
    private func effects(of records: [VDPRecord]) -> VDPResponder.Outcome {
        var set: [Int: OPACKValue] = [:]
        let radioOn = enabled.contains("radio")
        var climate = vehicle.climate
        var radio = vehicle.radio
        var touched = false
        // iid → the written value as the derivation expresses it.
        var written: [Int: OPACKValue] = [:]
        for r in records {
            switch r {
            case .write(_, let writes):
                for w in writes where w.status == 0 {
                    guard enabled.contains("climate"), let f = VDPCatalog.climateField(iid: w.iid),
                          case .fragment(let fr) = w.value, let v = try? fr.decoded() else { continue }
                    var c = climate ?? VDPCatalog.climateState(from: value.carValues)
                    if f.set(v, in: &c) {
                        climate = c
                        written[w.iid] = f.get(c)
                        touched = true
                    }
                }
            case .control(_, let calls):
                for call in calls {
                    let name = VDPCatalog.controls[call.iid]?.name
                    if radioOn {
                        var tuner = radio ?? RadioState()
                        var params: OPACKValue?
                        if case .fragment(let fr) = call.parameters { params = try? fr.decoded() } else { params = call.parameters }
                        if VDPCatalog.applyRadioControl(name ?? "", params, to: &tuner) {
                            radio = tuner
                            touched = true
                        }
                    } else {
                        switch name {
                        case "play"?: set[VDPCatalog.playbackStateIID] = .int(1)
                        case "pause"?: set[VDPCatalog.playbackStateIID] = .int(0)
                        default: break
                        }
                    }
                }
            default: break
            }
        }
        if var c = climate, !written.isEmpty {
            for p in VDPCatalog.seatPairs {
                guard let lf = VDPCatalog.climateField(iid: p.level), let of = VDPCatalog.climateField(iid: p.on) else { continue }
                let level = lf.get(c).intValue ?? 0
                if written[p.level] != nil {
                    _ = of.set(.bool(level > 0), in: &c)
                } else if case .bool(let on)? = written[p.on] {
                    if !on, level != 0 {
                        seatResume[p.level] = level
                        _ = lf.set(.int(0), in: &c)
                    } else if on, level == 0 {
                        _ = lf.set(.int(seatResume[p.level] ?? 1), in: &c)
                    }
                }
            }
            climate = c
        }
        if touched {
            vehicle.climate = climate
            vehicle.radio = radio
            let now = VDPCatalog.values(from: vehicle, enabled: enabled, engines: cluster.engines)
            for (iid, v) in now where derived[iid] != v && (written[iid] == nil || written[iid] != v) { set[iid] = v }
            for iid in written.keys { pendingDerived[iid] = nil }
            derived = now
        }
        guard !set.isEmpty else { return VDPResponder.Outcome() }
        value.carValues.merge(set) { _, n in n }
        return responder.setHost(set)
    }

    /// Last non-zero seat level per level iid, restored when the seat is turned on at level 0.
    private var seatResume: [Int: Int64] = [:]

    // MARK: Climate / radio values (`VehicleState.climate` / `.radio`)

    /// The simulator state as this service holds it (climate and radio live here).
    var vehicleState: VehicleState {
        lock.lock(); defer { lock.unlock() }
        return vehicle
    }

    static let vehicleSetUsage = "climate.<" + VDPCatalog.climateFields.map(\.name).joined(separator: "|") + "> <value> | "
        + "radio.<source FM|DAB | frequency <kHz> | station <id> | playing true|false | seek up|down | "
        + "fmStations <kHz>:<name>,…|default | dabStations <name>,…|default> | " + clusterSetUsage

    /// `veh set climate.<field> <value>` / `veh set radio.<field> <value>`: change the value here
    /// and send what changed at once (`updateNotify` for registered iids). nil = done; else why
    /// not. A climate field needs `climate` (its `climate.full` fields need `climate.full`) and a
    /// radio field `radio` enabled.
    func vehicleSet(field: String, value text: String) -> String? {
        let parts = field.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return "veh set \(Self.vehicleSetUsage)" }
        let group = parts[0].lowercased(), name = parts[1]
        lock.lock()
        let on = enabled
        var c = vehicle.climate ?? VDPCatalog.climateState(from: value.carValues)
        var r = vehicle.radio ?? RadioState()
        lock.unlock()
        switch group {
        case "cluster":
            guard let zone = VDPCatalog.clusterZone(named: name) else { return "veh set " + Self.clusterSetUsage }
            return clusterSet(zone: zone, url: text)
        case "climate":
            guard let f = VDPCatalog.climateField(named: name), let ch = VDP.characteristic(iid: f.iid) else {
                return "unknown climate field \(name) — " + VDPCatalog.climateFields.map(\.name).joined(separator: " ")
            }
            guard on.contains("climate"), !f.full || on.contains("climate.full") else {
                return "climate.\(f.name) needs ultraprobe.accessory.\(f.full ? "climate.full" : "climate") on"
            }
            guard let v = VDP.parseValue(text, for: ch), f.set(v, in: &c) else {
                if let r = ch.floatRange { return "climate.\(f.name) takes \(r.min)…\(r.max)" }
                if let r = ch.range { return "climate.\(f.name) takes \(r.min)…\(r.max)" }
                return "climate.\(f.name) takes true|false"
            }
            return applyVehicle { s, carValues in
                var now = s.climate ?? VDPCatalog.climateState(from: carValues)
                _ = f.set(v, in: &now)
                s.climate = now
            }
        case "radio":
            guard on.contains("radio") else { return "radio.\(name) needs ultraprobe.accessory.radio on" }
            let t = text.trimmingCharacters(in: .whitespaces)
            switch name.lowercased() {
            case "source":
                guard let s = RadioState.Source(rawValue: t.uppercased()) else { return "radio.source takes FM|DAB" }
                r.source = s
            case "frequency":
                guard let f = Int(t), r.tune(frequencyKHz: f) else {
                    return "radio.frequency takes \(RadioState.fmLowKHz)…\(RadioState.fmHighKHz) (kHz)"
                }
            case "station":
                guard r.tune(identifier: t) || r.tune(identifier: t, source: r.source == .fm ? .dab : .fm) else {
                    return "radio.station takes a listed id: " + (r.fmStations + r.dabStations).map(\.id).joined(separator: " ")
                }
            case "playing":
                switch t.lowercased() {
                case "true", "on", "1", "yes": r.playing = true
                case "false", "off", "0", "no": r.playing = false
                default: return "radio.playing takes true|false"
                }
            case "seek":
                switch t.lowercased() {
                case "up", "next": r.step(1)
                case "down", "previous": r.step(-1)
                default: return "radio.seek takes up|down"
                }
            case "fmstations", "dabstations":
                let fm = name.lowercased() == "fmstations"
                guard let list = RadioState.parseStations(t, fm: fm) else {
                    return fm ? "radio.fmStations takes <kHz>:<name>,… (\(RadioState.fmLowKHz)…\(RadioState.fmHighKHz)) | default"
                              : "radio.dabStations takes <name>,… | default"
                }
                if fm {
                    r.fmStations = list
                    r.fmCurrent = list.first { $0.frequencyKHz == r.fmFrequencyKHz }?.id ?? ""
                } else {
                    r.dabStations = list
                    if !list.contains(where: { $0.id == r.dabCurrent }) { r.dabCurrent = list.first?.id ?? "" }
                }
            default:
                return "unknown radio field \(name) — source frequency station playing seek fmStations dabStations"
            }
            return applyVehicle { s, _ in s.radio = r }
        default:
            return "veh set \(Self.vehicleSetUsage)"
        }
    }

    /// Apply an edit of `vehicle` and send every derived value that changed. Always nil.
    private func applyVehicle(_ edit: (inout VehicleState, [Int: OPACKValue]) -> Void) -> String? {
        lock.lock()
        edit(&vehicle, value.carValues)
        let now = VDPCatalog.values(from: vehicle, enabled: enabled, engines: cluster.engines)
        var set: [Int: OPACKValue] = [:]
        for (iid, v) in now where derived[iid] != v { set[iid] = v; pendingDerived[iid] = nil }
        derived = now
        value.carValues.merge(set) { _, n in n }
        let out = set.isEmpty ? VDPResponder.Outcome() : responder.setHost(set)
        transmit(out)
        lock.unlock()
        finish(out)
        changed()
        return nil
    }

    /// `get veh` / `get vdp` view of the climate and radio values.
    func vehicleJSON() -> [String: Any] {
        let (v, on) = { () -> (VehicleState, [String]) in lock.lock(); defer { lock.unlock() }; return (vehicle, enabled) }()
        var climate: [String: Any] = ["enabled": on.contains("climate"), "full": on.contains("climate.full"),
                                      "source": v.climate == nil ? "initial" : "set"]
        let c = v.climate ?? VDPCatalog.climateState(from: state.carValues)
        for f in VDPCatalog.climateFields {
            switch f.get(c) {
            case .bool(let b): climate[f.name] = b
            case .real(let x): climate[f.name] = x
            case .int(let n): climate[f.name] = Int(n)
            default: break
            }
        }
        let r = v.radio ?? RadioState()
        func list(_ s: [RadioStation]) -> [[String: Any]] {
            s.map { st in
                var d: [String: Any] = ["id": st.id, "name": st.name, "shortName": st.shortName]
                if let f = st.frequencyKHz { d["frequencyKHz"] = f }
                if !st.ensemble.isEmpty { d["ensemble"] = st.ensemble }
                return d
            }
        }
        let radio: [String: Any] = [
            "enabled": on.contains("radio"), "source": r.source.rawValue, "fmFrequencyKHz": r.fmFrequencyKHz,
            "fmCurrent": r.fmCurrent, "dabCurrent": r.dabCurrent, "playing": r.playing,
            "station": r.station.map { $0.name as Any } ?? NSNull(), "fmStations": list(r.fmStations), "dabStations": list(r.dabStations),
        ]
        return ["climate": climate, "radio": radio, "cluster": clusterJSON(), "gauges": gaugesJSON()]
    }

    // MARK: Cluster content (`clusterContent`)

    /// The value provided now for a string characteristic ("" when none; a phone write decoded).
    private static func text(_ v: OPACKValue?) -> String {
        switch v {
        case .string(let s)?: return s
        case .fragment(let f)?: if case .string(let s)? = try? f.decoded() { return s }; return ""
        default: return ""
        }
    }

    private static func flag(_ v: OPACKValue?) -> Bool {
        switch v {
        case .bool(let b)?: return b
        case .fragment(let f)?: if case .bool(let b)? = try? f.decoded() { return b }; return false
        default: return false
        }
    }

    /// The RequestContent contentURL of `zone` (0 / 1) provided now.
    func clusterZoneURL(_ zone: Int) -> String {
        Self.text(state.carValues[VDPCatalog.requestContent(zone).url])
    }

    private func clusterRefusal() -> String? {
        lock.lock(); defer { lock.unlock() }
        return enabled.contains("clusterContent") ? nil : "needs ultraprobe.accessory.clusterContent on"
    }

    static let clusterSetUsage = "cluster.zone1|cluster.zone2 <url> | none | map | instructioncard | charging | notification"

    /// `veh set cluster.zone<n> <url>`: RequestContent contentURL of the zone = `url`, `on` = url
    /// not empty ([3P] LIVI `show_in_zone`); changes go out at once as `updateNotify` for
    /// registered iids. nil = done; else why not.
    func clusterSet(zone: Int, url text: String) -> String? {
        guard VDPCatalog.clusterZones.indices.contains(zone) else { return Self.clusterSetUsage }
        if let why = clusterRefusal() { return "cluster.zone\(zone + 1) \(why)" }
        guard let url = VDPCatalog.clusterURL(text) else { return "veh set " + Self.clusterSetUsage }
        let z = VDPCatalog.requestContent(zone)
        sendHost([[z.url: .string(url), z.on: .bool(!url.isEmpty)]])
        return nil
    }

    /// `veh cluster next [zone1|zone2]`: the zone (default `VDPCatalog.clusterCycleZone`) gets the
    /// next of `VDPCatalog.clusterPresets`.
    func clusterNext(zone: Int = VDPCatalog.clusterCycleZone) -> String? {
        clusterSet(zone: zone, url: VDPCatalog.nextClusterPreset(after: clusterZoneURL(zone)))
    }

    /// Longest notice title / text / symbol taken (characters).
    static let noticeTextCap = 256

    /// `veh notify <title>|<text>|<symbol>`: the MinimalRemoteNotification values, then zone 1
    /// temporary content = `minimalRemoteNotification://`, `on` true (two `updateNotify` batches;
    /// [3P] LIVI `show_notice`). `symbol` is an SF Symbol name; "" = `info.circle` (this app's
    /// default). nil = posted; else why not.
    func notify(title: String, text: String, symbol: String) -> String? {
        if let why = clusterRefusal() { return "veh notify \(why)" }
        let t = String(title.prefix(Self.noticeTextCap)), d = String(text.prefix(Self.noticeTextCap))
        guard !t.isEmpty || !d.isEmpty else { return "veh notify <title>|<text>|<symbol> (title or text required)" }
        let sym = symbol.isEmpty ? "info.circle" : String(symbol.prefix(Self.noticeTextCap))
        let ms = UInt64(Date().timeIntervalSince1970 * 1000)
        let v = VDPCatalog.noticeValues(title: t, text: d, symbol: sym, identifier: "ocbm-\(ms)")
        sendHost([v.fields, v.zone])
        return nil
    }

    /// `veh notify close`: zone 1 temporary content `on` false ([3P] LIVI `hide_notice`).
    func closeNotice() -> String? {
        if let why = clusterRefusal() { return "veh notify close \(why)" }
        let t = VDPCatalog.temporaryContent(0)
        sendHost([[t.url: .string(VDPCatalog.noticeURL), t.on: .bool(false)]])
        return nil
    }

    /// Provide `batches` in order, each its own `updateNotify` per stream.
    private func sendHost(_ batches: [[Int: OPACKValue]]) {
        lock.lock()
        var all = VDPResponder.Outcome()
        for b in batches {
            value.carValues.merge(b) { _, n in n }
            let out = responder.setHost(b)
            all.replies += out.replies; all.log += out.log; all.records += out.records
        }
        transmit(all)
        lock.unlock()
        finish(all)
        changed()
    }

    /// `get vdp` / `get veh` view of the cluster content values.
    func clusterJSON() -> [String: Any] {
        let (on, cfg) = { () -> (Bool, VDPCatalog.ClusterConfig) in
            lock.lock(); defer { lock.unlock() }; return (enabled.contains("clusterContent"), cluster)
        }()
        let v = state.carValues
        func zone(_ z: VDPCatalog.ZoneIIDs, _ n: Int) -> [String: Any] {
            ["zone": VDPCatalog.clusterZones[n], "url": Self.text(v[z.url]), "on": Self.flag(v[z.on])]
        }
        let zones = VDPCatalog.clusterZones.indices
        return [
            "enabled": on, "panel": cfg.panel, "advertisedZones": cfg.zones,
            "zones": zones.map { zone(VDPCatalog.requestContent($0), $0) },
            "temporary": zones.map { zone(VDPCatalog.temporaryContent($0), $0) },
            "notice": ["title": Self.text(v[VDPCatalog.noticeLabel]), "text": Self.text(v[VDPCatalog.noticeDescription]),
                       "identifier": Self.text(v[VDPCatalog.noticeIdentifier]),
                       "open": Self.flag(v[VDPCatalog.temporaryContent(0).on])],
            "presets": VDPCatalog.clusterPresets,
        ]
    }

    /// Hand `out.replies` to the sender as runs of consecutive same-stream messages. Call with
    /// the lock held: replies and updates leave in the order decided.
    private func transmit(_ out: VDPResponder.Outcome) {
        guard let sender, !out.replies.isEmpty else { return }
        var run: [[UInt8]] = []
        var stream = out.replies[0].stream
        for r in out.replies {
            if r.stream != stream {
                sender(stream, run)
                run = []
                stream = r.stream
            }
            run.append(r.message)
        }
        sender(stream, run)
        value.sent += out.replies.count
        value.sentBytes += out.replies.reduce(0) { $0 + $1.message.count }
    }

    /// Log, apply and publish what an outcome recorded. Call without the lock.
    private func finish(_ out: VDPResponder.Outcome) {
        for line in out.log { log?(line) }
        guard !out.records.isEmpty else { return }
        let records = out.records.map { $0.described() }
        lock.lock()
        for r in records { value.apply(r) }
        lock.unlock()
        for r in records { onRecord?(r, r.logLine) }
        changed()
    }

    /// Block until every deferred record has been applied (tests).
    func drainRecords() { recordQueue.sync {} }

    // MARK: Streams (DataStream relay callbacks)

    /// A relayed stream came up. Returns false when its client type is not a VDP one.
    @discardableResult
    func streamOpened(stream: UInt32, clientType: String) -> Bool {
        guard let lane = VDP.lane(clientType: clientType) else { return false }
        lock.lock()
        responder.streamUp(stream, lane: lane)
        value.streamEvent(lane: lane, up: true)
        lock.unlock()
        changed()
        return true
    }

    func streamClosed(stream: UInt32) {
        lock.lock()
        if let lane = responder.lanes[stream] {
            responder.streamDown(stream)
            if !responder.lanes.values.contains(lane) { value.streamEvent(lane: lane, up: false) }
            if responder.lanes.isEmpty, let ids = pendingEnabled {
                pendingEnabled = nil
                applyEnabled(ids, cluster: pendingCluster)
                pendingCluster = nil
            }
        }
        lock.unlock()
        changed()
    }

    /// One RCS message from the phone on a VDP stream. Answered before anything else is done
    /// with it: the replies are handed to the sender, then the message is logged and described.
    func handle(_ d: DSData) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard responder.lanes[d.stream] != nil else { lock.unlock(); return }
        value.received += 1
        if d.kind == DSData.kindRply {
            lock.unlock()
            log?("stream \(d.stream): 'rply' envelope (id \(d.messageID), status \(d.status)) — no request in it")
            return
        }
        var out = responder.onPhone(stream: d.stream, payload: d.payload)
        let effect = effects(of: out.records)
        out.replies += effect.replies
        out.log += effect.log
        out.records += effect.records
        transmit(out)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
        value.maxHandlingMs = max(value.maxHandlingMs, ms)
        var isWrite = false
        if case .write? = out.records.first {
            isWrite = true
            value.lastWriteHandlingMs = ms
            let echo = out.replies.dropFirst().map(\.message.count).max() ?? 0
            if echo > value.largestEcho { value.largestEcho = echo; value.largestEchoRequest = d.payload.count }
        }
        lock.unlock()
        if d.kind == DSData.kindSync {
            log?("stream \(d.stream): inbound 'sync' (id \(d.messageID)) expects a 'rply' — none is sent ('rply' shape unresolved)")
        }
        if isWrite {
            log?(String(format: "write request %d B answered in %.3f ms: %@", d.payload.count, ms,
                        out.replies.map { "\($0.message.count) B" }.joined(separator: " + ")))
        }
        if d.payload.count > Self.deferRecordAbove {
            recordQueue.async { [self] in finish(out) }
        } else {
            finish(out)
        }
    }

    /// The adapter did not send one of our messages.
    func boxError(stream: UInt32, code: UInt8) {
        lock.lock()
        let ours = responder.lanes[stream] != nil
        if ours {
            value.boxErrors += 1
            value.lastBoxError = DSMessage.errorName(code)
        }
        lock.unlock()
        if ours { changed() }
    }

    // MARK: Values this app provides

    /// Replace a default text value (brand / navigation system name). A value the user saved for
    /// the iid stays in force.
    func setDefault(iid: Int, _ v: OPACKValue) {
        lock.lock()
        base[iid] = v
        var out = VDPResponder.Outcome()
        if store?.load(iid: iid) == nil {
            value.carValues[iid] = v
            out = responder.setHost([iid: v])
            transmit(out)
        }
        lock.unlock()
        finish(out)
    }

    /// "Reset vehicle data values": forget every saved value and provide the defaults again
    /// (changed values of registered iids are sent at once). Returns whether a stream is up.
    @discardableResult
    func resetValues() -> Bool {
        lock.lock()
        store?.removeAll()
        // Climate and radio back to the advertised / simulated defaults.
        vehicle.climate = nil
        vehicle.radio = nil
        seatResume = [:]
        derived = VDPCatalog.values(from: vehicle, enabled: enabled, engines: cluster.engines)
        pendingDerived = [:]
        var all = base
        all.merge(VDPCatalog.initialValues(enabled: enabled, cluster: cluster)) { b, _ in b }
        all.merge(derived) { _, d in d }
        value.carValues = all
        let out = responder.setHost(all)
        transmit(out)
        let up = value.streamUp
        lock.unlock()
        finish(out)
        changed()
        return up
    }

    enum SetResult: Equatable { case sent, stored, refused(String) }

    /// `set vdp <iid> <value>`: store the value; when the phone registered the iid, send the
    /// change (`updateNotify`). `.sent` = a VDP stream is up.
    @discardableResult
    func set(iid: Int, text: String) -> SetResult {
        lock.lock()
        let on = enabled
        lock.unlock()
        guard let c = VDP.characteristic(iid: iid), c.accessory.map(on.contains) ?? true else {
            if let a = VDP.characteristic(iid: iid)?.accessory {
                return .refused("iid \(iid) belongs to the \(a) accessory, which is not enabled (set ultraprobe.accessory.\(a) on)")
            }
            return .refused("iid \(iid) is not a characteristic of the \(VDP.accessoryName) accessory (258–264, 266–271, 273–275)"
                            + (on.isEmpty ? "" : " or of an enabled accessory (\(on.joined(separator: ", ")))"))
        }
        guard c.carOwned else { return .refused("\(c.path) is written by the phone (oemWritability none)") }
        guard let v = VDP.parseValue(text, for: c) else {
            let hint = c.enumValues.isEmpty ? c.format.rawValue
                : c.enumValues.keys.sorted().map { "\($0)=\(c.enumValues[$0]!)" }.joined(separator: " ")
            return .refused("\(c.path) takes \(hint)")
        }
        lock.lock()
        value.carValues[iid] = v
        // Saved across restarts for the Navigation accessory only; catalog values are simulator state.
        if c.accessory == nil { store?.save(iid: iid, v) }
        // A climate value is simulator state as well (`VehicleState.climate`).
        if let f = VDPCatalog.climateField(iid: iid) {
            var cs = vehicle.climate ?? VDPCatalog.climateState(from: value.carValues)
            if f.set(v, in: &cs) {
                vehicle.climate = cs
                derived[iid] = f.get(cs)
                pendingDerived[iid] = nil
            }
        }
        let out = responder.setHost([iid: v])
        transmit(out)
        let up = value.streamUp
        lock.unlock()
        finish(out)
        changed()
        return up ? .sent : .stored
    }

    func json() -> [String: Any] { state.snapshot() }

    static let setUsage = "ERR set vdp <iid> <value> | set vdp reset — iid 263 UserVisibleReason | 264 VehicleEnabled | 273 RouteSource | "
        + "274 UserVisibleNavigationSystemName | 275 UserVisibleVehicleBrand"

    /// Control-server `set vdp <iid> <value>` → one JSON line. The value is the remainder of the
    /// line after the iid, so a string may contain spaces; `""` is the empty string. Values are
    /// saved and provided again after an app restart. `set vdp reset` = "Reset vehicle data values".
    func setCommand(line: String, tokens t: [String]) -> String {
        if t.count == 3, t[2].lowercased() == "reset" {
            let sent = resetValues()
            let car = state.carValues
            let out: [String: Any] = ["ok": true, "reset": true, "sent": sent,
                                      "car": car.keys.sorted().map { ["iid": $0, "text": VDP.describe(iid: $0, value: car[$0]!)] }]
            guard let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return "ERR json" }
            return String(decoding: d, as: UTF8.self)
        }
        guard t.count >= 4, let iid = VDP.parseIID(t[2]), let r = line.range(of: t[2]) else { return Self.setUsage }
        var text = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
        if text == "\"\"" { text = "" }
        var out: [String: Any] = ["iid": iid, "name": VDP.name(iid: iid)]
        switch set(iid: iid, text: text) {
        case .sent:
            out["ok"] = true; out["sent"] = true
        case .stored:
            out["ok"] = true; out["sent"] = false
            out["note"] = "stored; served when the iPhone opens a VDP stream (Ultra probe on, phone connected)"
        case .refused(let why):
            out["ok"] = false; out["reason"] = why
        }
        if let v = state.carValues[iid] { out["text"] = VDP.describe(iid: iid, value: v) }
        guard let d = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return "ERR json" }
        return String(decoding: d, as: UTF8.self)
    }

    private func changed() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }
}

// MARK: - Gauge plug-in stubs (not advertised)

/// Design stubs for the gauge characteristics (speed, gear, fuel / battery, range, temperatures).
/// NOT advertised in /info and never sent: every wire type id below is [3P] (LIVI source) with no
/// Apple schema in the Simulator (`CommonStates.lua` names the model paths only). `enabled` is a
/// separate off-by-default flag (`defaults write … vdp.gaugeStubs -bool true`) that today only
/// shows in `get vdp`; advertising additionally needs the items listed in `requirements`.
enum VDPGaugeStubs {
    static let flagKey = "vdp.gaugeStubs"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: flagKey) }

    struct Stub: Equatable, Sendable {
        /// Apple model path (`CommonStates.lua`). [APPLE] name only.
        let applePath: String
        /// [3P] characteristic type id; nil = not extracted from any source read.
        let type: UInt32?
        /// [3P] format name and unit code (0 = none stated).
        let format: String
        let unit: Int
        /// The `VehicleState` field (G6 simulator) that would feed it.
        let source: String
    }

    static let all: [Stub] = [
        Stub(applePath: "VehicleMotion.DisplayedSpeed.SpeedData.SpeedKMH", type: 0x3000_0046, format: "uint32", unit: 0, source: "fix.speedMps × 3.6"),
        Stub(applePath: "VehicleMotion.DisplayedSpeed.SpeedData.SpeedMPH", type: 0x3000_0047, format: "uint32", unit: 0, source: "fix.speedMps × 2.23694"),
        Stub(applePath: "DriveState.TransmissionStatus.TransmissionModeData.TransmissionMode", type: 0x4100_0011, format: "uint8", unit: 0, source: "gear"),
        Stub(applePath: "DriveState.TransmissionStatus.TransmissionModeData.GearPosition", type: 0x4100_0012, format: "uint8", unit: 0, source: "gear"),
        Stub(applePath: "Fuel.FuelLevel.FuelLevel", type: 0x4100_0002, format: "float", unit: 1205, source: "(no field)"),
        Stub(applePath: "HighVoltageBattery.BatteryLevel.BatteryLevel", type: 0x3000_0031, format: "float", unit: 1205, source: "batteryCurrentKWh / batteryMaxKWh"),
        Stub(applePath: "TripComputer.RemainingRange.DistanceData.DistanceKM", type: nil, format: "float", unit: 151, source: "rangeKm"),
        Stub(applePath: "EnvironmentalConditions.ExteriorConditions.Temperature", type: 0x3000_001D, format: "float", unit: 1082, source: "outsideTemperatureC"),
        Stub(applePath: "InternalCombustionEngine.EngineTemperature.Temperature", type: 0x3000_001D, format: "float", unit: 1082, source: "(no field)"),
    ]

    /// What advertising these needs before it is attempted.
    static let requirements: [String] = [
        "accessory and service type ids for VehicleMotion, DriveState, Fuel, HighVoltageBattery, TripComputer, EnvironmentalConditions, InternalCombustionEngine from an Apple source (LIVI has them; the Simulator schema does not)",
        "numeric format and unit codes confirmed by an Apple source (SDK format-name table gives the order; unit table not extracted)",
        "the gauge accessories added to the tree this app pushes (`VDPInfo.accessories`), with iids assigned here",
        "transmission / state enumeration values (P, D, NORMAL, CRITICAL_LOW …) as integers",
        "a device probe per accessory: whether a classic (non-Ultra) session registers these iids at all",
    ]

    /// The value a stub would carry from the simulator state; nil = the state has none.
    static func value(_ stub: Stub, from s: VehicleState) -> OPACKValue? {
        switch stub.applePath {
        case let p where p.hasSuffix("SpeedKMH"): return s.fix?.speedMps.map { .int(Int64(($0 * 3.6).rounded())) }
        case let p where p.hasSuffix("SpeedMPH"): return s.fix?.speedMps.map { .int(Int64(($0 * 2.236_94).rounded())) }
        case let p where p.hasSuffix("DistanceKM"): return s.rangeKm.map { .real($0) }
        case let p where p.hasSuffix("ExteriorConditions.Temperature"): return s.outsideTemperatureC.map { .real($0) }
        case let p where p.hasSuffix("BatteryLevel.BatteryLevel"):
            guard let cur = s.batteryCurrentKWh, let max = s.batteryMaxKWh, max > 0 else { return nil }
            return .real((cur / max * 100).rounded())
        default: return nil
        }
    }
}

// MARK: - Catalog accessories (CarPlay Ultra steps D4 / D5)

/// One control of a catalog service (the phone invokes it with `controlRequest`).
struct VDPControl: Equatable, Sendable {
    struct Parameter: Equatable, Sendable {
        let name: String
        let format: VDP.Format
    }
    let iid: Int
    let type: UInt32
    let service: String
    let name: String
    var parameters: [Parameter] = []
}

struct VDPServiceDef: Equatable, Sendable {
    let name: String
    let iid: Int
    let type: UInt32
    let characteristics: [VDP.Characteristic]
    var controls: [VDPControl] = []
}

struct VDPAccessory: Equatable, Sendable {
    /// Toggle id (`UltraProbeOptions.accessories`, `set ultraprobe.accessory.<id>`).
    let id: String
    /// Accessory name in the iOS 27 `CarAccessoryFramework` name list.
    let name: String
    let iid: Int
    let type: UInt32
    /// Plan step: "D4" = values this app provides, "D5" = the phone writes / controls as well.
    let step: String
    var services: [VDPServiceDef]
    /// An add-on toggle (`climate.full`, `radio`): no accessory of its own. Turning it on
    /// advertises the accessory `extends` names as well; its `services` are appended to that
    /// accessory, each of its `addControls` joins that accessory's service named by the control's
    /// `service` path, and its `companions` follow that accessory in the tree. nil = an accessory.
    var extends: String?
    var addControls: [VDPControl] = []
    var companions: [VDPAccessory] = []
    /// What the add-on adds, for the toggle label.
    var detail: String?

    /// Toggle label: the accessory name, with the add-on's content.
    var title: String { detail.map { "\(name) + \($0)" } ?? name }
}

/// The accessories this app can advertise beside Navigation, each behind its own toggle (all off
/// by default: the tree, `/info` and the responder are then the Navigation-only ones).
///
/// Evidence, for EVERY entry of this catalog:
/// * [3P] LIVI source (`livi-cp/src/vehicle_state/{driving,engines,body,climate,volume,media}.rs`,
///   behaviour only): the accessory / service / characteristic / control type ids and which name
///   each id belongs to, the format, the unit code, the range, the initial value, the enumeration
///   values, which side writes, and which services an accessory holds.
/// * iOS 27 `CarAccessoryFramework` strings (authority 6): every type id used here is in its id
///   table and every accessory name in its name list. The table does not pair ids with names.
/// * [APPLE] `CommonStates.lua` (CarPlay Simulator) names the model paths VehicleMotion.DisplayedSpeed,
///   DriverAssistance.TargetSpeed, DriveState.TransmissionStatus, HighVoltageBattery.BatteryLevel,
///   TripComputer.RemainingRange, EnvironmentalConditions.ExteriorConditions; it carries no wire ids.
/// * Not verified on a device: whether an iPhone accepts, registers or shows any of them, and
///   which are consumed outside a CarPlay Ultra session.
/// The iids are assigned here (one block of 256 per accessory, from 768). 3072 and 3328 are the
/// cluster content accessories (LIVI iids, [3P]); 3584 is left free (LIVI notification history).
enum VDPCatalog {
    /// [3P] unit codes (`units`). No Apple table was extracted.
    enum Unit {
        static let kilometers: Int64 = 151
        static let miles: Int64 = 164
        static let kilometersPerHour: Int64 = 1032
        static let milesPerHour: Int64 = 1033
        static let celsius: Int64 = 1082
        static let percent: Int64 = 1205
        static let revolutionsPerMinute: Int64 = 981
        static let kilowatts: Int64 = 884
    }

    /// DisplayedSpeed `speed` (type 0x30000021, `-[CAFSpeedDisplay speedCharacteristic]`, iOS 27.3
    /// CarAccessoryFramework). The theme renderer (`VehicleDataUpdater.lua`
    /// `_makeDisplayedSpeedUpdater`) requires `vehicleMotion.displayedSpeed.speed`, `.speedKMH`
    /// and `.speedMPH` and keys their values by `units`; a missing path leaves the speedometer
    /// without an updater. Not in LIVI. Carries the km/h value.
    static let speedIID = 775

    static let maxKmh: Int64 = 300
    static let maxMph: Int64 = 186
    static let kmPerMile = 1.609_344
    /// [3P] battery level state thresholds (percent) and values.
    static let lowPercent = 10.0, criticalPercent = 5.0
    static let levelState = [0: "normal", 1: "low", 2: "criticalLow"]
    /// [3P] transmissionMode = the ASCII code of the selector letter.
    static let transmissionMode = [80: "P", 82: "R", 78: "N", 68: "D"]
    /// [3P] targetSpeedState values.
    static let targetSpeedState = [0: "unavailable", 1: "off", 2: "ready", 3: "active", 4: "unset"]
    /// [3P] playbackState values.
    static let playbackState = [0: "paused", 1: "playing"]
    static let playbackStateIID = 2822

    private static func ch(_ acc: String, _ service: String, _ iid: Int, _ type: UInt32, _ name: String, _ format: VDP.Format,
                           _ initial: OPACKValue?, max: Int64? = nil, float: (Double, Double, Double)? = nil,
                           units: Int64? = nil, shared: Bool = false, fixed: Bool = false,
                           _ enumValues: [Int: String] = [:], statesEnabled: Bool = false,
                           min: Int64 = 0, step: Int64 = 1, invalid: Bool = false, owner: String? = nil) -> VDP.Characteristic {
        // [3P] uint32 / uint64 without a stated range advertise 0 … 4294967295 step 1.
        let top = max ?? ([.uint32, .uint64].contains(format) ? 4_294_967_295 : nil)
        var c = VDP.Characteristic(iid: iid, type: type, service: "\(acc).\(service)", name: name, format: format,
                                   carOwned: true, enumValues: enumValues)
        c.range = top.map { VDP.ValueRange(min: min, max: $0, step: step) }
        c.floatRange = float.map { VDP.FloatRange(min: $0.0, max: $0.1, step: $0.2) }
        c.initial = initial
        c.supportsInvalid = invalid
        c.accessory = owner ?? (acc.prefix(1).lowercased() + acc.dropFirst())
        c.shared = shared
        c.mutable = !fixed
        c.units = units
        c.statesEnabled = statesEnabled
        return c
    }

    private static func distance(_ acc: String, _ service: String, _ type: UInt32, _ iid: Int) -> VDPServiceDef {
        VDPServiceDef(name: service, iid: iid, type: type, characteristics: [
            ch(acc, service, iid + 1, 0x3000_004A, "distanceKM", .uint64, .int(0), units: Unit.kilometers),
            ch(acc, service, iid + 2, 0x3000_004B, "distanceMiles", .uint64, .int(0), units: Unit.miles),
            ch(acc, service, iid + 3, 0x3600_0023, "hidden", .bool, .bool(true)),
        ])
    }

    private static func zone(_ service: String, _ iid: Int, _ seat: String) -> VDPServiceDef {
        let a = "Climate"
        return VDPServiceDef(name: service, iid: iid, type: 0x1100_0002, characteristics: [
            ch(a, service, iid + 1, 0x3000_0002, "on", .bool, .bool(true), shared: true),
            ch(a, service, iid + 2, 0x3100_0017, "targetTemperature", .float, .real(21), float: (16, 28, 0.5), units: Unit.celsius, shared: true),
            ch(a, service, iid + 3, 0x3100_0019, "currentTemperature", .float, .real(21), float: (-40, 85, 0.5), units: Unit.celsius),
            ch(a, service, iid + 4, 0x3600_0065, "vehicleLayoutKey", .string, .string(seat), fixed: true),
        ])
    }

    static let all: [VDPAccessory] = [
        // ---- D4: values this app provides (from `VehicleState`) -------------------------------
        VDPAccessory(id: "vehicleMotion", name: "VehicleMotion", iid: 768, type: 0x0900_0001, step: "D4", services: [
            VDPServiceDef(name: "DisplayedSpeed", iid: 769, type: 0x1A00_0009, characteristics: [
                // Units on the speeds: the theme renderer keys every DisplayedSpeed value by its
                // `units` (see `speedIID`); LIVI advertises none.
                ch("VehicleMotion", "DisplayedSpeed", 770, 0x3000_0046, "speedKmh", .uint32, .int(0), max: maxKmh, units: Unit.kilometersPerHour),
                ch("VehicleMotion", "DisplayedSpeed", 771, 0x3000_0047, "speedMph", .uint32, .int(0), max: maxMph, units: Unit.milesPerHour),
                ch("VehicleMotion", "DisplayedSpeed", 772, 0x3000_0048, "speedMaxKmh", .uint32, .int(maxKmh), max: maxKmh, units: Unit.kilometersPerHour, fixed: true),
                ch("VehicleMotion", "DisplayedSpeed", 773, 0x3000_0049, "speedMaxMph", .uint32, .int(maxMph), max: maxMph, units: Unit.milesPerHour, fixed: true),
                ch("VehicleMotion", "DisplayedSpeed", 774, 0x4600_0002, "showSecondarySpeed", .bool, .bool(false)),
                ch("VehicleMotion", "DisplayedSpeed", speedIID, 0x3000_0021, "speed", .uint32, .int(0), max: maxKmh, units: Unit.kilometersPerHour),
            ]),
        ]),
        VDPAccessory(id: "driveState", name: "DriveState", iid: 1024, type: 0x0900_0003, step: "D4", services: [
            VDPServiceDef(name: "TransmissionStatus", iid: 1025, type: 0x1A00_0003, characteristics: [
                ch("DriveState", "TransmissionStatus", 1026, 0x4100_0011, "transmissionMode", .uint8, .int(0), max: 255, transmissionMode),
                ch("DriveState", "TransmissionStatus", 1027, 0x4100_0012, "gearPosition", .uint8, .int(0), max: 10),
            ]),
        ]),
        VDPAccessory(id: "driverAssistance", name: "DriverAssistance", iid: 1280, type: 0x0E00_0001, step: "D4", services: [
            VDPServiceDef(name: "TargetSpeed", iid: 1281, type: 0x1E00_0004, characteristics: [
                ch("DriverAssistance", "TargetSpeed", 1282, 0x3000_0046, "speedKMH", .uint32, .int(0), max: maxKmh, units: Unit.kilometersPerHour),
                ch("DriverAssistance", "TargetSpeed", 1283, 0x3000_0047, "speedMPH", .uint32, .int(0), max: maxMph, units: Unit.milesPerHour),
                ch("DriverAssistance", "TargetSpeed", 1284, 0x4500_0005, "targetSpeedState", .uint8, .int(0), max: 4, targetSpeedState),
                ch("DriverAssistance", "TargetSpeed", 1285, 0x4500_001C, "speedLimited", .bool, .bool(false)),
            ]),
        ]),
        VDPAccessory(id: "highVoltageBattery", name: "HighVoltageBattery", iid: 1536, type: 0x0900_0007, step: "D4", services: [
            VDPServiceDef(name: "BatteryLevel", iid: 1537, type: 0x1A00_0006, characteristics: [
                ch("HighVoltageBattery", "BatteryLevel", 1538, 0x3000_0031, "batteryLevel", .uint8, .int(0), max: 100, units: Unit.percent),
                ch("HighVoltageBattery", "BatteryLevel", 1539, 0x3000_004C, "batteryLevelMarkerLow", .uint8, .int(10), max: 100, units: Unit.percent, fixed: true),
                ch("HighVoltageBattery", "BatteryLevel", 1540, 0x3000_0035, "batteryLevelState", .uint8, .int(0), max: 2, levelState),
            ]),
            distance("HighVoltageBattery", "RemainingRange", 0x1A00_0016, 1541),
        ]),
        VDPAccessory(id: "tripComputer", name: "TripComputer", iid: 1792, type: 0x0400_0001, step: "D4", services: [
            distance("TripComputer", "RemainingRange", 0x1A00_000B, 1793),
        ]),
        VDPAccessory(id: "environmentalConditions", name: "EnvironmentalConditions", iid: 2048, type: 0x0160_0001, step: "D4", services: [
            VDPServiceDef(name: "ExteriorConditions", iid: 2049, type: 0x1100_0009, characteristics: [
                ch("EnvironmentalConditions", "ExteriorConditions", 2050, 0x3000_001D, "temperature", .float, .real(15), float: (-50, 70, 0.5), units: Unit.celsius),
                ch("EnvironmentalConditions", "ExteriorConditions", 2051, 0x5100_0005, "icyConditions", .uint8, .int(0), max: 1),
            ]),
        ]),
        // ---- D5: the phone writes / controls as well ------------------------------------------
        // Climate: the LIVI tree also has window-heating (0x11000005) and vent (0x11000006)
        // services; they are not declared here.
        VDPAccessory(id: "climate", name: "Climate", iid: 2304, type: 0x0100_0001, step: "D5", services: [
            VDPServiceDef(name: "Hvac", iid: 2305, type: 0x1100_0001, characteristics: [
                ch("Climate", "Hvac", 2306, 0x3100_0002, "hvacOn", .bool, .bool(true), shared: true),
                ch("Climate", "Hvac", 2307, 0x3100_0003, "compressorOn", .bool, .bool(true), shared: true),
                ch("Climate", "Hvac", 2308, 0x3100_0022, "maxACOn", .bool, .bool(false), shared: true),
                ch("Climate", "Hvac", 2309, 0x3100_0029, "maxDefrostOn", .bool, .bool(false), shared: true),
            ]),
            zone("DriverZone", 2310, "seat_front_left"),
            zone("PassengerZone", 2315, "seat_front_right"),
            VDPServiceDef(name: "Fan", iid: 2320, type: 0x1100_0007, characteristics: [
                ch("Climate", "Fan", 2321, 0x3000_0002, "fanOn", .bool, .bool(true), shared: true),
                ch("Climate", "Fan", 2322, 0x3100_0012, "fanLevel", .uint8, .int(3), max: 7, shared: true),
                ch("Climate", "Fan", 2323, 0x3000_005F, "fanAutoMode", .bool, .bool(true), shared: true),
                ch("Climate", "Fan", 2324, 0x3600_0065, "vehicleLayoutKey", .string, .string("seat_front"), fixed: true),
            ]),
            VDPServiceDef(name: "Recirculation", iid: 2325, type: 0x1100_0011, characteristics: [
                ch("Climate", "Recirculation", 2326, 0x3000_0002, "recirculationOn", .bool, .bool(false), shared: true),
            ]),
            VDPServiceDef(name: "AutoClimate", iid: 2327, type: 0x1100_0008, characteristics: [
                ch("Climate", "AutoClimate", 2328, 0x3000_0002, "autoClimateOn", .bool, .bool(true), shared: true),
            ]),
            VDPServiceDef(name: "ZonesSynced", iid: 2329, type: 0x1100_0012, characteristics: [
                ch("Climate", "ZonesSynced", 2330, 0x3000_0002, "zonesSynced", .bool, .bool(false), shared: true),
                ch("Climate", "ZonesSynced", 2331, 0x3600_0065, "vehicleLayoutKey", .string, .string("seat_front"), fixed: true),
            ]),
        ]),
        VDPAccessory(id: "audioSettings", name: "AudioSettings", iid: 2560, type: 0x0200_0001, step: "D5", services: [
            VDPServiceDef(name: "Volume", iid: 2561, type: 0x1300_0002, characteristics: [
                ch("AudioSettings", "Volume", 2562, 0x3300_0006, "volume", .uint8, .int(50), max: 100, shared: true, statesEnabled: true),
                ch("AudioSettings", "Volume", 2563, 0x3300_0005, "volumeType", .uint8, .int(0), max: 7, fixed: true),
                ch("AudioSettings", "Volume", 2564, 0x3000_0001, "volumeLabel", .string, .string(VDP.ownName), fixed: true),
                ch("AudioSettings", "Volume", 2565, 0x3300_0009, "mute", .bool, .bool(false), shared: true),
            ]),
        ]),
        // Media controls. The LIVI tree pairs this accessory with a Media accessory (0x03000001:
        // sources, items) and an artwork characteristic; neither is declared here.
        VDPAccessory(id: "nowPlayingInformation", name: "NowPlayingInformation", iid: 2816, type: 0x0F00_0001, step: "D5", services: [
            VDPServiceDef(name: "NowPlaying", iid: 2817, type: 0x1400_0001, characteristics: [
                ch("NowPlayingInformation", "NowPlaying", 2818, 0x3200_0023, "currentMediaSource", .string, .string("")),
                ch("NowPlayingInformation", "NowPlaying", 2819, 0x3200_0003, "title", .string, .string("")),
                ch("NowPlayingInformation", "NowPlaying", 2820, 0x3200_0004, "artist", .string, .string("")),
                ch("NowPlayingInformation", "NowPlaying", 2821, 0x3200_0005, "album", .string, .string("")),
                ch("NowPlayingInformation", "NowPlaying", playbackStateIID, 0x3200_0034, "playbackState", .uint8, .int(0), max: 2, playbackState),
            ], controls: [
                VDPControl(iid: 2824, type: 0x0F00_0032, service: "NowPlayingInformation.NowPlaying", name: "play"),
                VDPControl(iid: 2825, type: 0x0F00_0033, service: "NowPlayingInformation.NowPlaying", name: "pause"),
                VDPControl(iid: 2826, type: 0x0F00_0035, service: "NowPlayingInformation.NowPlaying", name: "nextItem"),
                VDPControl(iid: 2827, type: 0x0F00_0036, service: "NowPlayingInformation.NowPlaying", name: "previousItem"),
            ]),
        ]),
        climateFull,
        radio,
        clusterContent(.standard),
        engine,
    ]

    // ---- Engine gauges (`engine`: accessories chosen by the vehicle profile engine types) -------
    //
    // Evidence:
    // * iOS 27.3 CarAccessoryFramework (Xcode device symbols, iPhone19,2 24C5049f): the type id of
    //   every accessory, service and characteristic below, read from `+[CAF… accessoryIdentifier]`,
    //   `+[CAF… serviceIdentifier]` and `-[CAF… …Characteristic]`; format classes from the headers
    //   (`CAFUISceneStateCharacteristic : CAFUInt8Characteristic`, …).
    // * Theme package Lua (Apple, phone-transferred theme 44C9FA31EC v985, `VehicleDataUpdater.lua`,
    //   `Enums.lua`): the gauges read `internalCombustionEngine.engineRPM.*`,
    //   `internalCombustionEngine.engineTemperature.*`, `fuel.fuelLevel.*`, `fuel.fuelRemainingRange`,
    //   `electricEngine.enginePower.*`, `uiControl.engineGaugeUI.*`, `uiControl.uiState.uiSceneState`;
    //   the speedometer moves only while uiSceneState = 2 (DRIVE); `UIEmphasizedEngineGauge`
    //   0 = combustion rpm, 1 = electric power.
    // * [3P] LIVI `vehicle_state/{engines,body}.rs` (behaviour / ids only): ranges, initial values,
    //   units (rpm 981, kW 884), markers, which accessories a combustion / electric / hybrid car
    //   gets, uiEmphasizedEngineGauge / uiSecondaryEngineGaugeHidden values. LIVI declares no
    //   UIState service; it is added here for the uiSceneState the renderer requires.
    // * iids assigned here: 4352 InternalCombustionEngine, 4608 ElectricEngine, 4864 Fuel,
    //   5120 UIControl. Electric: HighVoltageBattery (1536) is advertised with `engine` as well.

    /// Which engine accessories `engine` advertises, and the rpm scale.
    struct Engines: Equatable, Sendable {
        var combustion = true
        var electric = false
        /// [3P] LIVI default config: max 5000 rpm, redline 4500 rpm.
        var maxRpm: Int64 = 5000
        var redlineRpm: Int64 = 4500
        /// Gasoline (the adapter's Identify baseline when the profile names no engine type).
        static let standard = Engines()

        init(combustion: Bool = true, electric: Bool = false) {
            self.combustion = combustion || !electric
            self.electric = electric
        }

        /// From the vehicle profile `engineTypes` (Apple EngineType names gasoline, diesel,
        /// electric, cng): combustion = any of gasoline / diesel / cng, or none named; electric =
        /// electric. Hybrid = both.
        init(engineTypes: [String]) {
            let t = Set(engineTypes.map { $0.lowercased() })
            self.init(combustion: !t.isDisjoint(with: ["gasoline", "diesel", "cng"]), electric: t.contains("electric"))
        }

        var kind: String { combustion && electric ? "hybrid" : (electric ? "electric" : "combustion") }
    }

    static let rpmState = [0: "normal", 1: "redline"]
    static let temperatureState = [0: "normal", 1: "cold", 2: "hot"]
    /// [APPLE] `Enums.UISceneState`.
    static let uiSceneState = [0: "none", 1: "startup", 2: "drive", 3: "exit", 4: "accessoryMode"]
    /// [APPLE] `Enums.UIEmphasizedEngineGauge`.
    static let emphasizedEngineGauge = [0: "combustionEngineRPM", 1: "electricEnginePower"]
    /// [3P] powerState values.
    static let powerState = [0: "normal", 1: "inactive", 2: "eco", 3: "boostUnavailable", 4: "boostAvailable", 5: "boost"]
    /// [3P] coolant markers (°C) and the scale.
    static let coolantCold = 60.0, coolantHot = 115.0
    /// Simulated defaults (no vehicle source): coolant °C, fuel percent.
    static let defaultCoolantC = 90.0, defaultFuelPercent = 62.0

    static let combustionIID = 4352, electricIID = 4608, fuelIID = 4864, uiControlIID = 5120
    static let rpmIID = 4354, rpmMaxIID = 4355, rpmRedlineIID = 4356, rpmStateIID = 4357
    static let coolantIID = 4359, coolantStateIID = 4364
    static let powerIID = 4610, powerStateIID = 4615
    static let fuelLevelIID = 4866, fuelStateIID = 4868, fuelRangeService = 4870
    static let uiSceneStateIID = 5122, emphasizedIID = 5124, secondaryHiddenIID = 5125

    private static func combustionEngine(_ e: Engines) -> VDPAccessory {
        let a = "InternalCombustionEngine", o = "engine"
        let rpm = { (iid: Int, type: UInt32, name: String, v: Int64, fixed: Bool) in
            ch(a, "EngineRPM", iid, type, name, .uint32, .int(min(v, e.maxRpm)), max: e.maxRpm, units: Unit.revolutionsPerMinute, fixed: fixed, owner: o)
        }
        let temp = { (iid: Int, type: UInt32, name: String, v: Double, fixed: Bool) in
            ch(a, "EngineTemperature", iid, type, name, .float, .real(v), float: (-40, 200, 1), units: Unit.celsius, fixed: fixed, owner: o)
        }
        return VDPAccessory(id: o, name: a, iid: combustionIID, type: 0x0900_0005, step: "D4", services: [
            VDPServiceDef(name: "EngineRPM", iid: 4353, type: 0x1A00_000F, characteristics: [
                rpm(rpmIID, 0x3000_0024, "rotationalSpeed", 0, false),
                rpm(rpmMaxIID, 0x3000_004E, "rotationalSpeedMax", e.maxRpm, true),
                rpm(rpmRedlineIID, 0x3000_004F, "rotationalSpeedMarkerRedline", e.redlineRpm, true),
                ch(a, "EngineRPM", rpmStateIID, 0x3000_0060, "rotationalSpeedState", .uint8, .int(0), max: 2, rpmState, owner: o),
            ]),
            VDPServiceDef(name: "EngineTemperature", iid: 4358, type: 0x1A00_0010, characteristics: [
                temp(coolantIID, 0x3000_001D, "temperature", defaultCoolantC, false),
                temp(4360, 0x3000_0054, "temperatureMin", 40, true),
                temp(4361, 0x3000_0055, "temperatureMax", 130, true),
                temp(4362, 0x3000_0056, "temperatureMarkerCold", coolantCold, true),
                temp(4363, 0x3000_0057, "temperatureMarkerHot", coolantHot, true),
                ch(a, "EngineTemperature", coolantStateIID, 0x3000_001E, "temperatureState", .uint8, .int(0), max: 2, temperatureState, owner: o),
            ]),
        ])
    }

    private static let electricEngine: VDPAccessory = {
        let a = "ElectricEngine", o = "engine"
        let kw = { (iid: Int, type: UInt32, name: String, v: Double) in
            ch(a, "EnginePower", iid, type, name, .float, .real(v), float: (-1000, 1000, 0.1), units: Unit.kilowatts, owner: o)
        }
        return VDPAccessory(id: o, name: a, iid: electricIID, type: 0x0900_0004, step: "D4", services: [
            VDPServiceDef(name: "EnginePower", iid: 4609, type: 0x1A00_000D, characteristics: [
                kw(powerIID, 0x3000_0028, "power", 0), kw(4611, 0x3000_0050, "powerMin", -100), kw(4612, 0x3000_0051, "powerMax", 300),
                kw(4613, 0x3000_0052, "powerMarkerAvailableMin", -100), kw(4614, 0x3000_0053, "powerMarkerAvailableMax", 300),
                ch(a, "EnginePower", powerStateIID, 0x3600_0067, "powerState", .uint8, .int(0), max: 5, powerState, owner: o),
            ]),
        ])
    }()

    private static let fuel: VDPAccessory = {
        let a = "Fuel", o = "engine", svc = "FuelRemainingRange", r = fuelRangeService
        return VDPAccessory(id: o, name: a, iid: fuelIID, type: 0x0900_0006, step: "D4", services: [
            VDPServiceDef(name: "FuelLevel", iid: 4865, type: 0x1A00_0005, characteristics: [
                ch(a, "FuelLevel", fuelLevelIID, 0x4100_0002, "fuelLevel", .uint8, .int(Int64(defaultFuelPercent)), max: 100, units: Unit.percent, owner: o),
                ch(a, "FuelLevel", 4867, 0x4100_001A, "fuelLevelMarkerLow", .uint8, .int(Int64(lowPercent)), max: 100, units: Unit.percent, fixed: true, owner: o),
                ch(a, "FuelLevel", fuelStateIID, 0x4100_0017, "fuelLevelState", .uint8, .int(0), max: 2, levelState, owner: o),
                ch(a, "FuelLevel", 4869, 0x4600_0007, "fillLevelLabel", .uint8, .int(0), max: 1, fixed: true, owner: o),
            ]),
            VDPServiceDef(name: svc, iid: r, type: 0x1A00_0015, characteristics: [
                ch(a, svc, r + 1, 0x3000_004A, "distanceKM", .uint64, .int(0), units: Unit.kilometers, owner: o),
                ch(a, svc, r + 2, 0x3000_004B, "distanceMiles", .uint64, .int(0), units: Unit.miles, owner: o),
                ch(a, svc, r + 3, 0x3600_0023, "hidden", .bool, .bool(true), owner: o),
            ]),
        ])
    }()

    private static func uiControl(_ e: Engines) -> VDPAccessory {
        let a = "UIControl", o = "engine"
        return VDPAccessory(id: o, name: a, iid: uiControlIID, type: 0x0110_0001, step: "D4", services: [
            VDPServiceDef(name: "UIState", iid: 5121, type: 0x1110_0001, characteristics: [
                ch(a, "UIState", uiSceneStateIID, 0x4700_0001, "uiSceneState", .uint8, .int(2), max: 4, uiSceneState, owner: o),
            ]),
            VDPServiceDef(name: "EngineGaugeUI", iid: 5123, type: 0x1110_0004, characteristics: [
                ch(a, "EngineGaugeUI", emphasizedIID, 0x4100_0007, "uiEmphasizedEngineGauge", .uint8, .int(e.combustion ? 0 : 1), max: 1,
                   fixed: true, emphasizedEngineGauge, owner: o),
                ch(a, "EngineGaugeUI", secondaryHiddenIID, 0x4100_0008, "uiSecondaryEngineGaugeHidden", .bool, .bool(!(e.combustion && e.electric)),
                   fixed: true, owner: o),
            ]),
        ])
    }

    /// The accessories `engine` advertises for `e`, in tree order (HighVoltageBattery for an
    /// electric engine comes through `effectiveIDs`).
    static func engineAccessories(_ e: Engines) -> [VDPAccessory] {
        (e.combustion ? [combustionEngine(e)] : []) + (e.electric ? [electricEngine] : []) + (e.combustion ? [fuel] : []) + [uiControl(e)]
    }

    /// The `engine` catalog entry: every engine accessory (hybrid), for lookups by iid.
    static let engine: VDPAccessory = {
        let all = engineAccessories(Engines(combustion: true, electric: true))
        var a = all[0]
        a.companions = Array(all.dropFirst())
        a.detail = "per engine type: InternalCombustionEngine, Fuel / ElectricEngine, HighVoltageBattery; UIControl"
        return a
    }()

    /// `ids` with the accessories `engine` brings for `e` (HighVoltageBattery when electric).
    static func effectiveIDs(_ ids: [String], engines e: Engines) -> [String] {
        ids.contains("engine") && e.electric && !ids.contains("highVoltageBattery") ? ids + ["highVoltageBattery"] : ids
    }

    // ---- Add-ons (each its own toggle; see `VDPAccessory.extends`) -----------------------------
    //
    // Evidence beyond the catalog-wide [3P] / id-table statement above:
    // * iOS 27 `CarAccessoryFramework` headers (authority 6) give the Apple service and
    //   characteristic names and their value classes: `CAFClimate` holds `defrostServices`
    //   (`CAFDefrost`: `level` UInt8, `types` `CAFDefrostTypesCharacteristic` : UInt64 with
    //   `hasBlownAir` / `hasFilament`, `vehicleLayoutKey`); `CAFSeat` holds `heatingCoolingServices`
    //   (`CAFSeatHeatingCooling`: `on` Bool, `heatingCoolingLevel` Int32, `autoMode` Bool,
    //   `vehicleLayoutKey`); `CAFMedia` holds `mediaSourceServices` (`CAFMediaSource`:
    //   `identifier`, `userVisibleLabel`, `mediaSourceSemanticType` UInt8, `disabled` Bool,
    //   `currentMediaItemIdentifier`, `currentFrequency` UInt32, `mediaItems`, `mediaItemImages`);
    //   `CAFNowPlaying` holds `tuneToIdentifierControl`, `tuneToFrequencyControl`
    //   (`tuneToFrequency:sourceIdentifier:`), `changeMediaSourceControl`. The `MediaItem` keys
    //   (`identifier`, `mediaItemName`, `mediaItemShortName`, `mediaItemType`, `mediaItemCategory`,
    //   `frequency`, `ensemble`) and the control parameter names (`identifier`, `frequency`,
    //   `sourceIdentifier`) are in the `CarAccessoryFramework` strings.
    // * [3P] LIVI (`vehicle_state/{climate,body,media}.rs`): every type id, the pairing of each id
    //   with a name, ranges, initial values, `vehicleLayoutKey` strings, the semantic type values
    //   (FM 2, DAB 6), the FM band in kHz, the defrost type value 2, which side writes, the seat
    //   level / on coupling (`VDPService`).
    // * One deviation from LIVI: `defrostTypes` is advertised uint64 (the header's primary class);
    //   LIVI advertises uint8.
    // * Not declared, no type id in any source read: `ClimateControlsLocked` (`lockState`),
    //   `Temperature.temperatureMinMaxLabel` / `targetTemperatureFahrenheit`,
    //   `SeatHeatingCooling.autoMode`, seek / jump controls.
    // * The Temperature services (`CAFTemperature`: `on`, `targetTemperature`,
    //   `currentTemperature`, `vehicleLayoutKey`) are the DriverZone / PassengerZone services of
    //   the Climate accessory (type 0x11000002 [3P]).

    /// `climate.full`: front / rear Defrost services in Climate, and a Seat accessory with one
    /// SeatHeatingCooling service per front seat.
    static let climateFull = VDPAccessory(
        id: "climate.full", name: "Climate", iid: 2304, type: 0x0100_0001, step: "D5",
        services: [defrost("FrontDefrost", 2336, "windshield_front"), defrost("RearDefrost", 2340, "windshield_rear")],
        extends: "climate",
        companions: [
            VDPAccessory(id: "seat", name: "Seat", iid: 3840, type: 0x0150_0001, step: "D5", services: [
                seatHeating("DriverSeatHeatingCooling", 3841, "seat_front_left"),
                seatHeating("PassengerSeatHeatingCooling", 3845, "seat_front_right"),
            ]),
        ],
        detail: "Defrost, Seat heating")

    private static func defrost(_ service: String, _ iid: Int, _ key: String) -> VDPServiceDef {
        let a = "Climate", o = "climate.full"
        return VDPServiceDef(name: service, iid: iid, type: 0x1100_0005, characteristics: [
            ch(a, service, iid + 1, 0x3000_0004, "level", .uint8, .int(0), max: 1, shared: true, owner: o),
            ch(a, service, iid + 2, 0x3100_0014, "defrostTypes", .uint64, .int(defrostFilament), max: 7, fixed: true, owner: o),
            ch(a, service, iid + 3, 0x3600_0065, "vehicleLayoutKey", .string, .string(key), fixed: true, owner: o),
        ])
    }

    private static func seatHeating(_ service: String, _ iid: Int, _ key: String) -> VDPServiceDef {
        let a = "Seat", o = "climate.full"
        return VDPServiceDef(name: service, iid: iid, type: 0x2200_0001, characteristics: [
            ch(a, service, iid + 1, 0x3100_0021, "heatingCoolingLevel", .int32, .int(0), max: seatLevelMax, shared: true, owner: o),
            ch(a, service, iid + 2, 0x3000_0002, "on", .bool, .bool(false), shared: true, owner: o),
            ch(a, service, iid + 3, 0x3600_0065, "vehicleLayoutKey", .string, .string(key), fixed: true, owner: o),
        ])
    }

    /// [3P] `defrostTypes` value 2 (filament).
    static let defrostFilament: Int64 = 2
    /// [3P] seat heating levels 0…2.
    static let seatLevelMax: Int64 = 2

    /// `radio`: a Media accessory with an FM and a DAB MediaSource service, and the tune / change
    /// source controls on the NowPlaying service of NowPlayingInformation (advertised with it).
    static let radio = VDPAccessory(
        id: "radio", name: "NowPlayingInformation", iid: 2816, type: 0x0F00_0001, step: "D5",
        services: [], extends: "nowPlayingInformation",
        addControls: [
            VDPControl(iid: 2828, type: 0x0F00_004B, service: "NowPlayingInformation.NowPlaying", name: "tuneToIdentifier",
                       parameters: [.init(name: "identifier", format: .string), .init(name: "sourceIdentifier", format: .string)]),
            VDPControl(iid: 2829, type: 0x0F00_004C, service: "NowPlayingInformation.NowPlaying", name: "tuneToFrequency",
                       parameters: [.init(name: "frequency", format: .uint32), .init(name: "sourceIdentifier", format: .string)]),
            VDPControl(iid: 2830, type: 0x0F00_004D, service: "NowPlayingInformation.NowPlaying", name: "changeMediaSource",
                       parameters: [.init(name: "identifier", format: .string)]),
        ],
        companions: [
            VDPAccessory(id: "media", name: "Media", iid: 4096, type: 0x0300_0001, step: "D5", services: [
                mediaSource(.fm, 4097), mediaSource(.dab, 4112),
            ]),
        ],
        detail: "Media (FM, DAB), tune controls")

    /// [3P] `mediaSourceSemanticType` per source.
    static let semanticType: [RadioState.Source: Int64] = [.fm: 2, .dab: 6]
    /// [3P] `userVisibleLabel` per source.
    static let sourceLabel: [RadioState.Source: String] = [.fm: "FM", .dab: "DAB+"]

    /// iids of one MediaSource service.
    struct MediaSourceIIDs: Equatable, Sendable {
        let service: Int
        var identifier: Int { service + 1 }
        var semanticType: Int { service + 2 }
        var disabled: Int { service + 3 }
        var label: Int { service + 4 }
        var currentItem: Int { service + 5 }
        /// FM only.
        var frequency: Int { service + 6 }
        var items: Int { service + 7 }
    }
    static let fmSource = MediaSourceIIDs(service: 4097)
    static let dabSource = MediaSourceIIDs(service: 4112)
    static func sourceIIDs(_ s: RadioState.Source) -> MediaSourceIIDs { s == .fm ? fmSource : dabSource }

    private static func mediaSource(_ src: RadioState.Source, _ iid: Int) -> VDPServiceDef {
        let a = "Media", o = "radio", n = "\(src.rawValue)Source", i = MediaSourceIIDs(service: iid)
        var chars = [
            ch(a, n, i.identifier, 0x3000_0019, "identifier", .string, .string(src.rawValue), fixed: true, owner: o),
            ch(a, n, i.semanticType, 0x3200_0025, "mediaSourceSemanticType", .uint8, .int(semanticType[src]!), max: 8, fixed: true, owner: o),
            ch(a, n, i.disabled, 0x3200_0011, "disabled", .bool, .bool(false), owner: o),
            ch(a, n, i.label, 0x3000_0001, "userVisibleLabel", .string, .string(sourceLabel[src]!), owner: o),
            ch(a, n, i.currentItem, 0x3200_0026, "currentMediaItemIdentifier", .string, .string(""), invalid: true, owner: o),
        ]
        if src == .fm {
            chars.append(ch(a, n, i.frequency, 0x3200_0007, "currentFrequency", .uint32, .int(Int64(RadioState.fmLowKHz)),
                            max: Int64(RadioState.fmHighKHz), min: Int64(RadioState.fmLowKHz), step: Int64(RadioState.fmStepKHz),
                            invalid: true, owner: o))
        }
        chars.append(ch(a, n, i.items, 0x3200_0012, "mediaItems", .array, .array([]), owner: o))
        return VDPServiceDef(name: n, iid: iid, type: 0x1400_0006, characteristics: chars)
    }

    // ---- Cluster content (`clusterContent`: two accessories behind one toggle) -----------------
    //
    // Evidence:
    // * iOS 27 `CarAccessoryFramework` headers (authority 6): accessory `CAFAutomakerRequestContent`
    //   holds `requestContentServices` / `requestTemporaryContentServices`; `CAFRequestContent` =
    //   `on`, `contentURL`, `userDismissible`, `displayPanelIdentifier`, `displayZoneIdentifier`;
    //   `CAFRequestTemporaryContent` = `on`, `temporaryContentURL`, `displayPanelIdentifier`,
    //   `displayZoneIdentifier`, `temporaryContentChangedControl`; accessory
    //   `CAFAutomakerNotifications` holds `dynamicContentElementServices` (`CAFDynamicContentElement`
    //   = `dynamicContentURL`, `userDismissible`, `displayPanelIdentifier`, `displayZoneIdentifier`)
    //   and `minimalRemoteNotificationServices` (`CAFMinimalRemoteNotification` =
    //   `userVisibleLabel`, `userVisibleDescription`, `identifier`, `symbolNameAndColor`,
    //   `displayPanelIdentifier`, `displayZoneIdentifier`, `trailingButton`
    //   {`contentURLAction`, `type`}, `trailingButtonState` UInt8). Every type id below is in the
    //   `CarAccessoryFramework` id table (not paired with names there).
    // * iOS 27 strings: `maps:/car/instrumentcluster/map`, `…/instructioncard` (CarPlayServices,
    //   CarPlaySupport), `widget://`, `?identifier=com.apple.charging`, `minimalRemoteNotification://`
    //   (CarPlayAssetUI).
    // * [3P] LIVI `vehicle_state/cluster.rs` (behaviour / ids only): every type id and its pairing
    //   with a name, the iids (3072 / 3328 blocks, 6 per zone service, notice at 3360), formats,
    //   which side writes, `userDismissible` true, zone ids `zone1` / `zone2`, `on` = url not
    //   empty, the notice values and the temporary-content `on` / url sequence that shows it.
    // * Not declared (no type id in any source read): `temporaryContentChangedControl`, the
    //   notification history accessory (LIVI 0x01400001 at 3584; not referenced by these two).

    /// The values the cluster tree is built from: the panel (theme cluster display id) and the
    /// advertised contentURL per zone (`UltraProbeOptions.clusterZone1` / `clusterZone2`).
    struct ClusterConfig: Equatable, Sendable {
        var panel: String
        var zones: [String]
        /// The engine accessories `engine` advertises (vehicle profile engine types).
        var engines = Engines.standard
        /// No theme display ids, zones empty.
        static let standard = ClusterConfig(panel: clusterDefaultPanel, zones: ["", ""])
    }

    /// Panel id when no theme cluster display id is set ([3P] LIVI theme cluster display name).
    static let clusterDefaultPanel = "Cluster_Display"
    /// [3P] zone identifiers.
    static let clusterZones = ["zone1", "zone2"]
    /// Zone contentURL choices: none, then the iOS 27 strings listed above.
    static let clusterPresets = ["", "maps:/car/instrumentcluster/map", "maps:/car/instrumentcluster/instructioncard",
                                 "widget://?identifier=com.apple.charging", noticeURL]
    /// The temporary-content url that shows a posted notice ([3P] use; string in CarPlayAssetUI).
    static let noticeURL = "minimalRemoteNotification://"
    /// The zone `veh cluster next` cycles when none is named ([3P] LIVI popover zone index 1).
    static let clusterCycleZone = 1
    /// [3P] type ids.
    static let requestContentType: UInt32 = 0x1700_0004
    static let requestTemporaryContentType: UInt32 = 0x1700_000C
    static let dynamicContentElementType: UInt32 = 0x1700_000B
    static let minimalRemoteNotificationType: UInt32 = 0x1700_0005

    /// iids of one zone service: `contentURL` +1, `on` +2 (request services), then
    /// `userDismissible` (not on temporary content), `displayPanelIdentifier`, `displayZoneIdentifier`.
    struct ZoneIIDs: Equatable, Sendable {
        let service: Int
        var url: Int { service + 1 }
        var on: Int { service + 2 }
    }
    /// [3P] RequestContent zone n at 3073 + 6n, RequestTemporaryContent at 3085 + 6n,
    /// DynamicContentElement at 3329 + 6n.
    static func requestContent(_ zone: Int) -> ZoneIIDs { ZoneIIDs(service: 3073 + 6 * zone) }
    static func temporaryContent(_ zone: Int) -> ZoneIIDs { ZoneIIDs(service: 3085 + 6 * zone) }
    static func dynamicElement(_ zone: Int) -> ZoneIIDs { ZoneIIDs(service: 3329 + 6 * zone) }
    /// [3P] MinimalRemoteNotification service iid; characteristics +1 … +8.
    static let noticeIID = 3360
    static let noticeLabel = noticeIID + 1, noticeDescription = noticeIID + 2, noticeIdentifier = noticeIID + 3
    static let noticeSymbol = noticeIID + 4, noticeButton = noticeIID + 7, noticeButtonState = noticeIID + 8

    private static func zoneService(_ acc: String, _ kind: UInt32, _ iid: Int, urlType: UInt32, url: String,
                                    on: Bool?, panel: String, zone: Int) -> VDPServiceDef {
        let o = "clusterContent"
        let name: String
        switch kind {
        case requestContentType: name = "RequestContent"
        case requestTemporaryContentType: name = "RequestTemporaryContent"
        default: name = "DynamicContentElement"
        }
        let svc = "\(name)\(zone + 1)"
        let temporary = kind == requestTemporaryContentType
        var chars = [ch(acc, svc, iid + 1, urlType, "contentURL", .string, .string(url), shared: temporary, owner: o)]
        var next = iid + 2
        if let on {
            chars.append(ch(acc, svc, next, 0x3000_0002, "on", .bool, .bool(on), shared: true, owner: o))
            next += 1
        }
        if !temporary {
            chars.append(ch(acc, svc, next, 0x3600_0063, "userDismissible", .bool, .bool(true), fixed: true, owner: o))
            next += 1
        }
        chars.append(ch(acc, svc, next, 0x3700_0007, "displayPanelIdentifier", .string, .string(panel), fixed: true, owner: o))
        chars.append(ch(acc, svc, next + 1, 0x3700_000B, "displayZoneIdentifier", .string, .string(clusterZones[zone]), fixed: true, owner: o))
        return VDPServiceDef(name: svc, iid: iid, type: kind, characteristics: chars)
    }

    /// `clusterContent`: accessory ClusterContent (`AutomakerRequestContent`, 0x01200001, iid
    /// 3072: RequestContent + RequestTemporaryContent per zone) followed by ClusterNotifications
    /// (`AutomakerNotifications`, 0x06000001, iid 3328: DynamicContentElement per zone +
    /// MinimalRemoteNotification).
    static func clusterContent(_ cfg: ClusterConfig) -> VDPAccessory {
        let a = "ClusterContent", n = "ClusterNotifications", o = "clusterContent"
        let zones = clusterZones.indices
        let requests = zones.map { z -> VDPServiceDef in
            let url = z < cfg.zones.count ? cfg.zones[z] : ""
            return zoneService(a, requestContentType, requestContent(z).service, urlType: 0x3000_0007, url: url,
                               on: !url.isEmpty, panel: cfg.panel, zone: z)
        } + zones.map {
            zoneService(a, requestTemporaryContentType, temporaryContent($0).service, urlType: 0x3600_0069, url: "",
                        on: false, panel: cfg.panel, zone: $0)
        }
        let notice = VDPServiceDef(name: "MinimalRemoteNotification", iid: noticeIID, type: minimalRemoteNotificationType, characteristics: [
            ch(n, "MinimalRemoteNotification", noticeLabel, 0x3000_0001, "userVisibleLabel", .string, nil, owner: o),
            ch(n, "MinimalRemoteNotification", noticeDescription, 0x3000_0005, "userVisibleDescription", .string, nil, owner: o),
            ch(n, "MinimalRemoteNotification", noticeIdentifier, 0x3000_0019, "identifier", .string, nil, owner: o),
            ch(n, "MinimalRemoteNotification", noticeSymbol, 0x3700_0008, "symbolNameAndColor", .dictionary, nil, owner: o),
            ch(n, "MinimalRemoteNotification", noticeIID + 5, 0x3700_0007, "displayPanelIdentifier", .string, .string(cfg.panel), fixed: true, owner: o),
            ch(n, "MinimalRemoteNotification", noticeIID + 6, 0x3700_000B, "displayZoneIdentifier", .string, .string(clusterZones[0]), fixed: true, owner: o),
            ch(n, "MinimalRemoteNotification", noticeButton, 0x3700_000C, "trailingButton", .dictionary, nil, owner: o),
            ch(n, "MinimalRemoteNotification", noticeButtonState, 0x3700_000D, "trailingButtonState", .uint8, nil, shared: true, owner: o),
        ])
        let elements = zones.map {
            zoneService(n, dynamicContentElementType, dynamicElement($0).service, urlType: 0x3700_0013, url: "",
                        on: nil, panel: cfg.panel, zone: $0)
        } + [notice]
        return VDPAccessory(
            id: o, name: "AutomakerRequestContent", iid: 3072, type: 0x0120_0001, step: "D5", services: requests,
            companions: [VDPAccessory(id: "clusterNotifications", name: "AutomakerNotifications", iid: 3328, type: 0x0600_0001,
                                      step: "D5", services: elements)],
            detail: "AutomakerNotifications (cluster zones, notice)")
    }

    /// The zone index for `zone1` / `zone2` / `1` / `2`; nil otherwise.
    static func clusterZone(named s: String) -> Int? {
        switch s.lowercased() {
        case "zone1", "1": return 0
        case "zone2", "2": return 1
        default: return nil
        }
    }

    /// A zone url as typed: `none` / `off` / `""` = empty; `map` / `instructioncard` / `charging` /
    /// `notification` = that preset; otherwise the text (1…1024 bytes, no whitespace or control
    /// character). nil = refused.
    static func clusterURL(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespaces)
        switch t.lowercased() {
        case "", "none", "off", "\"\"": return ""
        case "map": return clusterPresets[1]
        case "instructioncard": return clusterPresets[2]
        case "charging": return clusterPresets[3]
        case "notification": return clusterPresets[4]
        default:
            guard t.utf8.count <= 1024, t.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }) else { return nil }
            return t
        }
    }

    /// The preset after `url` (the first one when `url` is not a preset).
    static func nextClusterPreset(after url: String) -> String {
        guard let i = clusterPresets.firstIndex(of: url) else { return clusterPresets[0] }
        return clusterPresets[(i + 1) % clusterPresets.count]
    }

    /// The values that show a notice in the cluster ([3P] LIVI `show_notice`): the notice fields,
    /// then (second batch) zone 1 temporary content = `noticeURL`, `on` true.
    static func noticeValues(title: String, text: String, symbol: String, identifier: String) -> (fields: [Int: OPACKValue], zone: [Int: OPACKValue]) {
        let t = temporaryContent(0)
        return ([
            noticeLabel: .string(title),
            noticeDescription: .string(text),
            noticeIdentifier: .string(identifier),
            noticeSymbol: .dict([OPACKPair(key: .string("name"), value: .string(symbol)), OPACKPair(key: .string("color"), value: .int(0))]),
            noticeButton: .dict([OPACKPair(key: .string("contentURLAction"), value: .string("")), OPACKPair(key: .string("type"), value: .int(1))]),
            noticeButtonState: .int(0),
        ], [t.url: .string(noticeURL), t.on: .bool(true)])
    }

    /// Toggle ids, catalog order (accessories and add-ons).
    static let ids: [String] = all.map(\.id)

    /// Every catalog characteristic by iid (enabled or not), add-ons and companions included.
    static let characteristics: [Int: VDP.Characteristic] = Dictionary(
        uniqueKeysWithValues: all.flatMap { $0.services.flatMap(\.characteristics) + $0.companions.flatMap { $0.services.flatMap(\.characteristics) } }
            .map { ($0.iid, $0) })
    static let controls: [Int: VDPControl] = Dictionary(
        uniqueKeysWithValues: all.flatMap { $0.services.flatMap(\.controls) + $0.addControls }.map { ($0.iid, $0) })

    /// The entries named by `ids`, in catalog order, with the accessory each named add-on extends;
    /// unknown ids are ignored. This is the normalised toggle list.
    static func enabled(_ ids: [String]) -> [VDPAccessory] {
        var want = Set(ids)
        for a in all where want.contains(a.id) { if let b = a.extends { want.insert(b) } }
        return all.filter { want.contains($0.id) }
    }

    /// `ids` with `id` switched on or off, normalised. Off also switches off the add-ons of `id`.
    static func toggled(_ ids: [String], _ id: String, on: Bool) -> [String] {
        var next = ids.filter { $0 != id }
        if on { next.append(id) } else { next.removeAll { x in all.first { $0.id == x }?.extends == id } }
        return enabled(next).map(\.id)
    }

    /// The accessories advertised for `ids`: each enabled accessory with its enabled add-ons merged
    /// in, followed by its own companions and theirs. `cluster` = the values the `clusterContent`
    /// accessories are built from.
    static func advertised(_ ids: [String], cluster: ClusterConfig = .standard) -> [VDPAccessory] {
        let on = enabled(effectiveIDs(ids, engines: cluster.engines))
        var out: [VDPAccessory] = []
        for a in on where a.extends == nil {
            if a.id == "engine" { out += engineAccessories(cluster.engines); continue }
            var merged = a.id == "clusterContent" ? clusterContent(cluster) : a
            var after: [VDPAccessory] = merged.companions
            for add in on where add.extends == a.id {
                merged.services += add.services
                for c in add.addControls {
                    if let i = merged.services.firstIndex(where: { "\(a.name).\($0.name)" == c.service }) {
                        merged.services[i].controls.append(c)
                    }
                }
                after += add.companions
            }
            out.append(merged)
            out += after
        }
        return out
    }

    /// The advertised initial value of every characteristic of the enabled accessories.
    static func initialValues(enabled ids: [String], cluster: ClusterConfig = .standard) -> [Int: OPACKValue] {
        var out: [Int: OPACKValue] = [:]
        for c in advertised(ids, cluster: cluster).flatMap({ $0.services.flatMap(\.characteristics) }) {
            if let v = c.initial { out[c.iid] = v }
        }
        return out
    }

    /// The values the simulator state gives the enabled D4 accessories. A field the state does not
    /// hold yields no value (the characteristic keeps what it had).
    static func values(from s: VehicleState, enabled given: [String], engines: Engines = .standard) -> [Int: OPACKValue] {
        let ids = effectiveIDs(given, engines: engines)
        var out: [Int: OPACKValue] = [:]
        func whole(_ v: Double, _ lo: Int64, _ hi: Int64) -> OPACKValue { .int(min(max(Int64(v.rounded()), lo), hi)) }
        func range(_ km: Double?, _ serviceIID: Int) {
            let usable = km.map { $0.isFinite && $0 >= 0 && $0 <= 4_000_000 } ?? false
            out[serviceIID + 3] = .bool(!usable)
            guard let km, usable else { return }
            out[serviceIID + 1] = whole(km, 0, 4_294_967_295)
            out[serviceIID + 2] = whole(km / kmPerMile, 0, 4_294_967_295)
        }
        let kmh = displayedKmh(s)
        if ids.contains("vehicleMotion"), let kmh {
            out[770] = whole(kmh, 0, maxKmh)
            out[771] = whole(kmh / kmPerMile, 0, maxMph)
            out[speedIID] = out[770]
        }
        if ids.contains("driveState"), let t = transmission(s, kmh: kmh) {
            out[1026] = .int(t.mode)
            out[1027] = .int(t.position)
        }
        if ids.contains("engine") {
            if engines.combustion {
                let rpm = s.engineRpm.flatMap { $0.isFinite ? $0 : nil }
                    ?? kmh.map { DriveSimulator.rpm(forKmh: $0, gear: max(transmission(s, kmh: $0).map { Int($0.position) } ?? 1, 1)) }
                if let rpm {
                    let r = min(max(Int64(rpm.rounded()), 0), engines.maxRpm)
                    out[rpmIID] = .int(r)
                    out[rpmStateIID] = .int(r >= engines.redlineRpm ? 1 : 0)
                }
                let c = min(max(defaultCoolantC, -40), 200)
                out[coolantIID] = .real(c)
                out[coolantStateIID] = .int(c <= coolantCold ? 1 : (c >= coolantHot ? 2 : 0))
                let f = min(max(s.fuelPercent.flatMap { $0.isFinite ? $0 : nil } ?? defaultFuelPercent, 0), 100)
                out[fuelLevelIID] = whole(f, 0, 100)
                out[fuelStateIID] = .int(f <= criticalPercent ? 2 : (f <= lowPercent ? 1 : 0))
                range(s.rangeKm, fuelRangeService)
            }
            if engines.electric, let kw = s.enginePowerKW, kw.isFinite {
                out[powerIID] = .real((min(max(kw, -1000), 1000) * 10).rounded() / 10)
            }
        }
        if ids.contains("driverAssistance") {
            let kmh = s.targetSpeedKmh.flatMap { $0.isFinite && abs($0) < 10_000 ? $0 : nil }
            if let kmh {
                out[1282] = whole(kmh, 0, maxKmh)
                out[1283] = whole(kmh / kmPerMile, 0, maxMph)
            }
            out[1284] = .int(Int64(s.targetSpeedState ?? (kmh == nil ? 0 : 3)))
        }
        if ids.contains("highVoltageBattery") {
            var percent = s.displayedBatteryPercent
            if percent == nil, let cur = s.batteryCurrentKWh, let top = s.batteryMaxKWh, top > 0 { percent = cur / top * 100 }
            if let p = percent, p.isFinite {
                let level = min(max(p, 0), 100)
                out[1538] = whole(level, 0, 100)
                out[1540] = .int(level <= criticalPercent ? 2 : (level <= lowPercent ? 1 : 0))
            }
            range(s.rangeElectricKm, 1541)
        }
        if ids.contains("tripComputer") { range(s.rangeKm, 1793) }
        if ids.contains("environmentalConditions"), let t = s.outsideTemperatureC, t.isFinite {
            out[2050] = .real(min(max((t * 2).rounded() / 2, -50), 70))
        }
        if ids.contains("climate"), let c = s.climate {
            let full = ids.contains("climate.full")
            for f in climateFields where !f.full || full { out[f.iid] = f.get(c) }
        }
        if ids.contains("radio") { out.merge(radioValues(s.radio ?? RadioState())) { _, r in r } }
        return out
    }

    /// Displayed speed, km/h: `speedKmh`, else the location fix speed; nil = neither.
    static func displayedKmh(_ s: VehicleState) -> Double? {
        if let v = s.speedKmh, v.isFinite, abs(v) < 10_000 { return max(v, 0) }
        if let mps = s.fix?.speedMps, mps.isFinite, abs(mps) < 1000 { return max(mps * 3.6, 0) }
        return nil
    }

    /// DriveState transmissionMode (ASCII letter, [APPLE] `Enums.TransmissionMode`) and
    /// gearPosition: the gear set (`veh set gear`), else D while moving / P at a standstill when a
    /// speed is known. Position = `gearPosition`, else in D the simulated gear for the speed
    /// (`GearPositionGauge.lua` shows letter + position), else 0. nil = nothing known.
    static func transmission(_ s: VehicleState, kmh: Double?) -> (mode: Int64, position: Int64)? {
        let g: VehicleState.Gear
        if let set = s.gear { g = set } else if let kmh { g = kmh >= 1 ? .drive : .park } else { return nil }
        let mode: Int64
        switch g {
        case .park: mode = 80
        case .reverse: mode = 82
        case .neutral: mode = 78
        case .drive: mode = 68
        }
        var position = s.gearPosition ?? 0
        if s.gearPosition == nil, g == .drive, let kmh, kmh >= 1 { position = DriveSimulator.gear(forKmh: kmh) }
        return (mode, Int64(min(max(position, 0), 10)))
    }

    // MARK: Climate values (`VehicleState.climate`)

    /// One `ClimateState` field: its `veh set climate.<name>` name, its iid, and whether it
    /// belongs to `climate.full`.
    struct ClimateField {
        enum Kind {
            case flag(WritableKeyPath<ClimateState, Bool>)
            case celsius(WritableKeyPath<ClimateState, Double>)
            case level(WritableKeyPath<ClimateState, Int>)
        }
        let name: String
        let iid: Int
        let full: Bool
        let kind: Kind

        func get(_ c: ClimateState) -> OPACKValue {
            switch kind {
            case .flag(let k): return .bool(c[keyPath: k])
            case .celsius(let k): return .real(c[keyPath: k])
            case .level(let k): return .int(Int64(c[keyPath: k]))
            }
        }

        /// Store a decoded value (the phone's or this app's). false = the value's type does not fit.
        func set(_ v: OPACKValue, in c: inout ClimateState) -> Bool {
            switch (kind, v) {
            case (.flag(let k), .bool(let b)): c[keyPath: k] = b
            case (.celsius(let k), .real(let x)) where x.isFinite: c[keyPath: k] = x
            case (.celsius(let k), .float(let x)) where x.isFinite: c[keyPath: k] = Double(x)
            case (.celsius(let k), .int(let n)): c[keyPath: k] = Double(n)
            case (.level(let k), .int(let n)) where n >= Int64(Int32.min) && n <= Int64(Int32.max): c[keyPath: k] = Int(n)
            default: return false
            }
            return true
        }
    }

    /// Every climate field, Climate accessory first, then the `climate.full` ones.
    static var climateFields: [ClimateField] {
        [
            ClimateField(name: "hvacOn", iid: 2306, full: false, kind: .flag(\.hvacOn)),
            ClimateField(name: "acOn", iid: 2307, full: false, kind: .flag(\.acOn)),
            ClimateField(name: "maxAC", iid: 2308, full: false, kind: .flag(\.maxAC)),
            ClimateField(name: "maxDefrost", iid: 2309, full: false, kind: .flag(\.maxDefrost)),
            ClimateField(name: "driverOn", iid: 2311, full: false, kind: .flag(\.driverOn)),
            ClimateField(name: "driverTargetC", iid: 2312, full: false, kind: .celsius(\.driverTargetC)),
            ClimateField(name: "driverCurrentC", iid: 2313, full: false, kind: .celsius(\.driverCurrentC)),
            ClimateField(name: "passengerOn", iid: 2316, full: false, kind: .flag(\.passengerOn)),
            ClimateField(name: "passengerTargetC", iid: 2317, full: false, kind: .celsius(\.passengerTargetC)),
            ClimateField(name: "passengerCurrentC", iid: 2318, full: false, kind: .celsius(\.passengerCurrentC)),
            ClimateField(name: "fanOn", iid: 2321, full: false, kind: .flag(\.fanOn)),
            ClimateField(name: "fanLevel", iid: 2322, full: false, kind: .level(\.fanLevel)),
            ClimateField(name: "fanAuto", iid: 2323, full: false, kind: .flag(\.fanAuto)),
            ClimateField(name: "recirculation", iid: 2326, full: false, kind: .flag(\.recirculation)),
            ClimateField(name: "autoClimate", iid: 2328, full: false, kind: .flag(\.autoClimate)),
            ClimateField(name: "zonesSynced", iid: 2330, full: false, kind: .flag(\.zonesSynced)),
            ClimateField(name: "frontDefrost", iid: 2337, full: true, kind: .level(\.frontDefrost)),
            ClimateField(name: "rearDefrost", iid: 2341, full: true, kind: .level(\.rearDefrost)),
            ClimateField(name: "driverSeatLevel", iid: 3842, full: true, kind: .level(\.driverSeatLevel)),
            ClimateField(name: "driverSeatOn", iid: 3843, full: true, kind: .flag(\.driverSeatOn)),
            ClimateField(name: "passengerSeatLevel", iid: 3846, full: true, kind: .level(\.passengerSeatLevel)),
            ClimateField(name: "passengerSeatOn", iid: 3847, full: true, kind: .flag(\.passengerSeatOn)),
        ]
    }

    static func climateField(iid: Int) -> ClimateField? { climateFields.first { $0.iid == iid } }
    static func climateField(named n: String) -> ClimateField? { climateFields.first { $0.name.lowercased() == n.lowercased() } }

    /// [3P] seat level / on pairs (level iid, on iid): a level above 0 turns the seat on, off sets
    /// the level to 0, on at level 0 restores the last level (1 when none).
    static let seatPairs: [(level: Int, on: Int)] = [(3842, 3843), (3846, 3847)]

    /// A `ClimateState` from the values provided now (`VDPState.carValues`): defaults, then every
    /// climate iid that holds a value of the field's type.
    static func climateState(from values: [Int: OPACKValue]) -> ClimateState {
        var c = ClimateState()
        for f in climateFields {
            guard let v = values[f.iid] else { continue }
            if case .fragment(let fr) = v, let d = try? fr.decoded() { _ = f.set(d, in: &c) } else { _ = f.set(v, in: &c) }
        }
        return c
    }

    // MARK: Radio values (`VehicleState.radio`)

    /// The `MediaItem` dictionary of one station. Keys are in the iOS 27 `CarAccessoryFramework`
    /// strings; `mediaItemType` "fm" / "dab" and `mediaItemCategory` 0 are [3P].
    static func mediaItem(_ st: RadioStation, _ src: RadioState.Source) -> OPACKValue {
        var pairs: [OPACKPair] = [
            OPACKPair(key: .string("identifier"), value: .string(st.id)),
            OPACKPair(key: .string("mediaItemName"), value: .string(st.name)),
            OPACKPair(key: .string("mediaItemShortName"), value: .string(st.shortName)),
            OPACKPair(key: .string("mediaItemType"), value: .string(src.rawValue.lowercased())),
            OPACKPair(key: .string("mediaItemCategory"), value: .int(0)),
        ]
        if !st.ensemble.isEmpty { pairs.append(OPACKPair(key: .string("ensemble"), value: .string(st.ensemble))) }
        if let f = st.frequencyKHz { pairs.append(OPACKPair(key: .string("frequency"), value: .int(Int64(f)))) }
        return .dict(pairs)
    }

    /// The Media accessory's values and the NowPlaying values the tuner sets (source, title =
    /// station name, artist = ensemble, album "", playbackState).
    static func radioValues(_ r: RadioState) -> [Int: OPACKValue] {
        var out: [Int: OPACKValue] = [:]
        for src in RadioState.Source.allCases {
            let i = sourceIIDs(src)
            out[i.disabled] = .bool(false)
            out[i.currentItem] = .string(r.current(src))
            out[i.items] = .array(r.stations(src).map { mediaItem($0, src) })
            if src == .fm { out[i.frequency] = .int(Int64(r.fmFrequencyKHz)) }
        }
        let st = r.station
        out[2818] = .string(r.source.rawValue)
        out[2819] = .string(st?.name ?? (r.source == .fm ? String(format: "FM %.1f", Double(r.fmFrequencyKHz) / 1000) : ""))
        out[2820] = .string(st?.ensemble ?? "")
        out[2821] = .string("")
        out[playbackStateIID] = .int(r.playing ? 1 : 0)
        return out
    }

    /// [3P] (LIVI `RadioCommand`) one NowPlaying control applied to the tuner. `parameters` = the
    /// decoded parameter dictionary. false = not a tuner command or nothing to apply (unknown
    /// source, station not listed, frequency outside the band).
    static func applyRadioControl(_ name: String, _ parameters: OPACKValue?, to r: inout RadioState) -> Bool {
        func text(_ k: String) -> String? { parameters?[k]?.stringValue }
        let source = text("sourceIdentifier").map { RadioState.Source(rawValue: $0.uppercased()) }
        if case .some(nil) = source { return false }
        switch name {
        case "play": r.playing = true
        case "pause": r.playing = false
        case "nextItem": r.step(1)
        case "previousItem": r.step(-1)
        case "tuneToFrequency":
            guard source == nil || source == .fm, let f = parameters?["frequency"]?.intValue,
                  f >= 0, f <= Int64(Int32.max), r.tune(frequencyKHz: Int(f)) else { return false }
        case "tuneToIdentifier":
            guard let id = text("identifier"), r.tune(identifier: id, source: source ?? nil) else { return false }
        case "changeMediaSource":
            guard let s = text("identifier").flatMap({ RadioState.Source(rawValue: $0.uppercased()) }) else { return false }
            r.source = s
        default: return false
        }
        return true
    }
}

extension UltraProbeOptions {
    /// The `clusterContent` tree values: panel = the theme cluster display id
    /// (`ultraprobe.themedisplays`), else `VDPCatalog.clusterDefaultPanel`; the saved zone urls.
    /// `engineTypes`: the vehicle profile's (`VDPCatalog.Engines(engineTypes:)`; [] = gasoline).
    func clusterConfig(engineTypes: [String] = []) -> VDPCatalog.ClusterConfig {
        VDPCatalog.ClusterConfig(panel: themeDisplays?.cluster ?? VDPCatalog.clusterDefaultPanel,
                                 zones: [clusterZone1, clusterZone2], engines: VDPCatalog.Engines(engineTypes: engineTypes))
    }
}

// MARK: - Ultra probe: pushed blocks (steps D6 / D7 / D8 groundwork)

/// One display as the adapter declares it in `/info` `displays[]`.
struct UltraDisplay: Equatable, Sendable {
    var uuid: String
    var widthPixels: Int
    var heightPixels: Int
    /// 0 = not stated (the adapter then writes 0 in `displays[]` as well).
    var widthMm = 0
    var heightMm = 0
}

/// What the Ultra probe settings add to the pushed document, beyond `VDPInfo.pushedYAML`.
enum UltraProbe {
    /// The adapter's compiled `/info` `displays[].uuid` values (`receiver::info::DISPLAY_UUID` /
    /// `ALT_DISPLAY_UUID`), in force unless `display_uuids` is pushed.
    static let mainDisplayUUID = "E0CB6FB0-0000-0000-0000-0000C0FFEE01"
    static let altDisplayUUID = "E0CB6FB0-0000-0000-0000-0000C0FFEE02"
    /// Base of the uids of the panel / plug-in that has no video stream (this app's own value).
    static let virtualClusterUID = "E0CB6FB0-0000-0000-0000-0000C0FFEE03"

    /// `/info` key. [APPLE] CarPlaySDK `AirPlayCopyServerInfo` string (0x317193).
    static let displayPanelsKey = "displayPanels"
    /// `/info` key and SETUP token. iOS 27 `AirPlaySender` strings (authority 6); absent from
    /// CarPlaySDK. The value (an empty dictionary) is [3P].
    static let uiSyncInfoKey = "uiSyncInfo"
    static let uiSyncToken = "uiSync"
    /// [3P] the uiSync / "CarPlayClusterControl" client type per LIVI (`ui_sync.rs`). In no Apple
    /// source read; step D7 exists to capture the value an iPhone really sends.
    static let uiSyncClientType3P = "07D9F906-8D64-4B54-A808-A20BCA2C51C2"
    /// `/info` key and SETUP token. iOS 27 `AirPlaySender` strings (the sender checks the key for
    /// the negotiated feature and opens the RemoteControlSession client type named
    /// `CarPlayUpdateData`); absent from CarPlaySDK. The value (an empty dictionary) and the
    /// client type's UUID are not given by any source read.
    static let fileTransferInfoKey = "fileTransferInfo"
    static let fileTransferToken = "fileTransfer"

    /// [APPLE] the type-130 client types of `_DataStreamSessionSetup` (CarPlaySDK), by name.
    static let knownClientTypes: [(name: String, uuid: String)] = [
        ("iAP", "E9459FD0-BCAD-4C45-820F-1E72447EF2F2"),
        ("LogTransfer", "75AD9926-4777-42B2-A7D8-823EBEECF7AA"),
        ("VehicleDataProtocol", VDP.clientType),
        ("VehicleDataProtocolHigh", VDP.clientTypeHigh),
        ("UrlFling", "A6B27562-B43A-4F2D-B75F-82391E250194"),
        ("OverlayUI", "E3DC3EA6-E6C3-4B30-847C-B7ACFEBEA654"),
        ("SenderSettingsData", "BB493F61-A6B8-4769-8D74-80C23A9F71C4"),
    ]

    /// `LogTransfer`, `uiSync [3P]`, or `unknown`.
    static func clientTypeName(_ uuid: String) -> String {
        let u = uuid.uppercased()
        if let k = knownClientTypes.first(where: { $0.uuid == u }) { return k.name }
        return u == uiSyncClientType3P ? "uiSync [3P]" : "unknown"
    }

    /// The `/info` `displayPanels` value. The key is [APPLE]; `widthPhysical`, `heightPhysical`,
    /// `initialVideoStreams`, `properties`, `videoStreams` are [APPLE] panel key names (CarPlaySDK);
    /// the layout below — `uid`, `widthPixels`, `heightPixels`, the `{uuid, originXPixels,
    /// originYPixels, zIndex}` stream entries, `displayPlugins[{uid, videoStreams}]` (name in the
    /// iOS 27 `CarKit` strings only) and every rule for which panel exists — is [3P] LIVI
    /// (`livi-cp/src/info.rs` `add_display_panels`):
    /// * one panel per display: uid = the theme display id, else `<display uuid>-panel`; its
    ///   stream; the cluster display's panel has `showsInstruments`;
    /// * `plugins` on: with theme ids and a cluster display, the cluster panel carries a plug-in
    ///   (uid = the cluster id, its stream); otherwise a further panel without a stream carries it.
    /// `clusterIdentifier` == `"panel"` adds `showsInstrumentsIdentifier: <the cluster panel's own
    /// uid>` to the instrument-cluster panel — the probe for CarKit's per-screen "cluster display
    /// identifier" (`showsInstrumentsIdentifier`, `CarKit.strings:1142`). Any other value leaves
    /// the panels byte-identical.
    static func displayPanels(main: UltraDisplay, alt: UltraDisplay?, theme: UltraProbeOptions.ThemeDisplays?,
                              plugins: Bool, clusterIdentifier: String = "off") -> VDPTree {
        func panel(_ d: UltraDisplay, uid: String, streams: [String], instruments: Bool, plugin: String?) -> VDPTree {
            var e: [VDPTreeEntry] = [
                .init("uid", .string(uid)),
                .init("widthPixels", .int(Int64(d.widthPixels))),
                .init("heightPixels", .int(Int64(d.heightPixels))),
                .init("widthPhysical", .int(Int64(d.widthMm))),
                .init("heightPhysical", .int(Int64(d.heightMm))),
                .init("properties", .list(instruments ? [.string("showsInstruments")] : [])),
                .init("initialVideoStreams", .list(streams.map {
                    .map([.init("uuid", .string($0)), .init("originXPixels", .int(0)),
                          .init("originYPixels", .int(0)), .init("zIndex", .int(0))])
                })),
            ]
            if instruments && clusterIdentifier == "panel" {
                e.append(.init("showsInstrumentsIdentifier", .string(uid)))
            }
            if let plugin {
                e.append(.init("displayPlugins", .list([
                    .map([.init("uid", .string(plugin)), .init("videoStreams", .list(streams.map { .string($0) }))]),
                ])))
            }
            return .map(e)
        }
        var panels = [panel(main, uid: theme?.main ?? "\(main.uuid)-panel", streams: [main.uuid], instruments: false, plugin: nil)]
        let themedCluster = theme != nil && alt != nil
        if let alt {
            panels.append(panel(alt, uid: theme?.cluster ?? "\(alt.uuid)-panel", streams: [alt.uuid], instruments: true,
                                plugin: plugins && themedCluster ? theme?.cluster : nil))
        }
        if plugins && !themedCluster {
            panels.append(panel(alt ?? main, uid: "\(virtualClusterUID)-panel", streams: [], instruments: true,
                                plugin: "\(virtualClusterUID)-plugin"))
        }
        return .list(panels)
    }

    /// The displays of the pushed configuration, named as the adapter will name them.
    static func displays(options o: UltraProbeOptions, mainWidth: Int, mainHeight: Int, mainMm: (Int, Int),
                         altEnabled: Bool, altWidth: Int, altHeight: Int, altMm: (Int, Int)) -> (main: UltraDisplay, alt: UltraDisplay?) {
        // The adapter takes `physicalDimensions` only when both sides are 1…2000 mm.
        func mm(_ p: (Int, Int)) -> (Int, Int) { (1...2000).contains(p.0) && (1...2000).contains(p.1) ? p : (0, 0) }
        let t = o.themeDisplays
        let m = mm(mainMm), a = mm(altMm)
        return (UltraDisplay(uuid: t?.main ?? mainDisplayUUID, widthPixels: mainWidth, heightPixels: mainHeight, widthMm: m.0, heightMm: m.1),
                altEnabled ? UltraDisplay(uuid: t?.cluster ?? altDisplayUUID, widthPixels: altWidth, heightPixels: altHeight,
                                          widthMm: a.0, heightMm: a.1) : nil)
    }

    private static func quoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Everything the Ultra probe settings add to the pushed document. `vdp` = the "Ultra probe:
    /// vehicle data" setting. With `vdp` on and default options the result is
    /// `VDPInfo.pushedYAML(enabled: true)`; with everything off it is "".
    ///
    /// * `data_streams.relay` — the two VDP client types (`vdp`).
    /// * `data_streams.relay_unlisted_except` — step D7: the adapter also relays every type-130
    ///   client type that is not listed here (the SDK's known types this app does not serve), so
    ///   the client type the phone opens for `uiSync` reaches this app with its UUID.
    /// * `setup_features.if_proposed` — `vehicleStateProtocol` (`vdp`), `uiSync` (D7),
    ///   `fileTransfer` (the `fileTransfer` option).
    /// * `info_extensions` — `vehicleStateProtocolInfo` with the enabled accessories (`vdp`),
    ///   `uiSyncInfo: {}` (D7), `fileTransferInfo: {}` (the `fileTransfer` option; it also arms
    ///   `relay_unlisted_except`), `displayPanels` (D6).
    /// * `display_uuids` — theme display ids as the `/info` display uuids (D8 groundwork).
    /// * `theme_asset` — the theme asset id / version (0x4301 params 7 / 6; sent only with
    ///   `carplay_start_session`).
    /// * `carplay_start_session` — the 0x4300 / 0x4301 lever (`UltraProbeOptions.startSessionYAML`).
    /// `flowWidth`: layout of the `vehicleStateProtocolInfo` tree (`VDPTree.yamlLines`); the
    /// default is the compact form the app pushes, 0 = block style (tests compare the two).
    static func pushedYAML(vdp: Bool, options o: UltraProbeOptions, main: UltraDisplay, alt: UltraDisplay?,
                           flowWidth: Int = VDPTree.compactFlowWidth, engineTypes: [String] = []) -> String {
        var y = ""
        let sync = o.uiSyncActive
        let ft = o.fileTransfer
        if vdp || sync || ft {
            y += "data_streams:\n"
            if vdp { y += "  relay:\n    - \(VDP.clientTypeHigh)\n    - \(VDP.clientType)\n" }
            if sync || ft {
                y += "  relay_unlisted_except:\n"
                for k in knownClientTypes where !(vdp && VDP.lane(clientType: k.uuid) != nil) { y += "    - \(k.uuid)\n" }
            }
            y += "setup_features:\n  if_proposed:\n"
            if vdp { y += "    - \(VDP.featureToken)\n" }
            if sync { y += "    - \(uiSyncToken)\n" }
            if ft { y += "    - \(fileTransferToken)\n" }
        }
        // `ultraprobe.clusteridentifier info`: a top-level `/info` `showsInstrumentsIdentifier`
        // string = the cluster display's identifier (its uuid; the theme cluster id when a theme is
        // set), when there is a cluster. The box merges it through the `info_extensions` allowlist.
        let clusterInfoID = (o.clusterIdentifier == "info" ? alt?.uuid : nil)
        if vdp || sync || ft || o.displayPanels || clusterInfoID != nil {
            var lines = ["info_extensions:"]
            if vdp {
                lines += VDPInfo.info(enabled: o.accessories, cluster: o.clusterConfig(engineTypes: engineTypes))
                    .yamlLines(key: VDP.infoKey, indent: 2, flowWidth: flowWidth)
            }
            if sync { lines += VDPTree.map([]).yamlLines(key: uiSyncInfoKey, indent: 2) }
            if ft { lines += VDPTree.map([]).yamlLines(key: fileTransferInfoKey, indent: 2) }
            if o.displayPanels {
                lines += displayPanels(main: main, alt: alt, theme: o.themeDisplays, plugins: o.displayPlugins,
                                       clusterIdentifier: o.clusterIdentifier)
                    .yamlLines(key: displayPanelsKey, indent: 2)
            }
            if let id = clusterInfoID { lines.append("  showsInstrumentsIdentifier: \(quoted(id))") }
            y += lines.joined(separator: "\n") + "\n"
        }
        if let t = o.themeDisplays {
            y += "display_uuids:\n  main: \(quoted(t.main))\n  alt: \(quoted(t.cluster))\n"
        }
        if let a = o.themeAsset {
            y += "theme_asset:\n  identifier: \(quoted(a.identifier))\n  version: \(a.version)\n"
            if let sdk = a.sdkVersion { y += "  sdk_version: \(quoted(sdk))\n" }
        }
        // `ultraprobe.clusterknob`: the box advertises a cluster-knob HID bound to the cluster
        // display uuid (emitted only when the alt/cluster display is present).
        if o.clusterKnob { y += "cluster_knob: true\n" }
        y += o.startSessionYAML
        return y
    }
}

/// Log-only handling of a relayed stream no protocol of this app owns (step D7): the client type
/// is named when the stream opens, and every message is logged with its size and a hex prefix.
/// Nothing is answered.
struct UltraProbeStreamLog: Sendable {
    /// Message lines per stream per second; further messages in that second are counted, and the
    /// count is carried by the next line logged and by the close line.
    static let linesPerSecond = 20
    static let hexPrefix = 64

    private struct Seen: Sendable {
        var clientType: String
        var count = 0
        var windowStart = -Double.infinity
        var inWindow = 0
        var pendingSkipped = 0
        var skipped = 0
    }
    private var seen: [UInt32: Seen] = [:]

    mutating func opened(stream: UInt32, clientType: String) -> String {
        seen[stream] = Seen(clientType: clientType.uppercased())
        return "ultra probe: stream \(stream) clientTypeUUID=\(clientType.uppercased()) (\(UltraProbe.clientTypeName(clientType))) — "
            + "relayed by the adapter, no protocol of this app owns it: logged, not answered"
    }

    /// The message line; nil when the stream's `linesPerSecond` are used up for the second
    /// containing `now` (seconds, any monotonic origin), and for a stream not opened here.
    mutating func data(_ d: DSData, now: Double = ProcessInfo.processInfo.systemUptime) -> String? {
        guard var s = seen[d.stream] else { return nil }
        s.count += 1
        if now - s.windowStart >= 1 { s.windowStart = now; s.inWindow = 0 }
        guard s.inWindow < Self.linesPerSecond else {
            s.pendingSkipped += 1
            s.skipped += 1
            seen[d.stream] = s
            return nil
        }
        s.inWindow += 1
        let skippedBefore = s.pendingSkipped
        s.pendingSkipped = 0
        seen[d.stream] = s
        let hex = d.payload.prefix(Self.hexPrefix).map { String(format: "%02x", $0) }.joined()
        return "ultra probe: stream \(d.stream) (\(UltraProbe.clientTypeName(s.clientType))) message \(s.count): "
            + "kind=\(String(decoding: d.kind, as: UTF8.self)) type=\(String(decoding: d.type, as: UTF8.self)) "
            + "id=\(d.messageID) status=\(d.status) \(d.payload.count) B \(hex)" + (d.payload.count > Self.hexPrefix ? "…" : "")
            + (skippedBefore > 0 ? " (\(skippedBefore) earlier not logged)" : "")
    }

    /// The closing line with the message count; nil for a stream not opened here.
    mutating func closed(stream: UInt32) -> String? {
        guard let s = seen.removeValue(forKey: stream) else { return nil }
        return "ultra probe: stream \(stream) (\(UltraProbe.clientTypeName(s.clientType))) closed after \(s.count) messages"
            + (s.skipped > 0 ? " (\(s.skipped) not logged)" : "")
    }
}

/// Store-only receiver for the `fileTransfer` option: every message of a relayed stream no
/// protocol of this app owns is written to disk as received. Nothing is parsed for meaning and
/// nothing is answered.
///
/// `<base>/phone-<yyyyMMdd-HHmmss>/` (one per store, created with the first stream):
/// * `index.tsv` — one line per event: `open` / `close` / message (sequence, stream, client
///   type, kind, type, message id, status, payload bytes, file name);
/// * `stream<id>-<clientTypeUUID>/<seq>-<kind>-<type>.bin` — the payload bytes;
/// * `…/<seq>-<kind>-<type>.plist.xml` — the same payload as an XML property list, only when
///   the payload is a binary property list (`bplist00`). The payload encoding of the phone's
///   file transfer messages is not given by any source read.
///
/// Callable from any thread. Bookkeeping and the returned log lines are synchronous; every file
/// system call runs on one serial background queue, in call order (`flush` waits for it). A
/// file system failure is reported through `log` from that queue.
final class PhoneFileStore: @unchecked Sendable {
    /// Payload bytes stored per store; further messages are counted in `index.tsv` only.
    static let maxBytes = 512 * 1024 * 1024
    /// Message lines returned for the log per stream.
    static let linesPerStream = 16
    /// File system failures reported through `log`; further ones are not reported.
    static let failuresReported = 8

    static var defaultBase: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Carlink/themes", isDirectory: true)
    }

    private let base: URL
    private let now: @Sendable () -> Date
    private let log: (@Sendable (String) -> Void)?
    private let io = DispatchQueue(label: "carlink.phonefilestore", qos: .utility)
    private let lock = NSLock()
    private var dir: URL?
    private var streams: [UInt32: (clientType: String, count: Int, bytes: Int)] = [:]
    private var seq = 0
    private var stored = 0
    // `io` queue only.
    private var ioFailed = false
    private var ioFailures = 0

    init(base: URL = PhoneFileStore.defaultBase, now: @escaping @Sendable () -> Date = { Date() },
         log: (@Sendable (String) -> Void)? = nil) {
        self.base = base
        self.now = now
        self.log = log
    }

    /// The link's directory once a stream opened (created on the `io` queue); nil before.
    var directory: URL? {
        lock.lock(); defer { lock.unlock() }
        return dir
    }

    /// Wait until every file system call queued so far ran.
    func flush() { io.sync {} }

    static func directoryName(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "phone-" + f.string(from: date)
    }

    /// A 4CC as a file name part: ASCII letters and digits kept, anything else `_`.
    static func tag(_ fourCC: [UInt8]) -> String {
        String(decoding: fourCC.prefix(4).map { b -> UInt8 in
            (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) ? b : 0x5F
        }, as: UTF8.self)
    }

    private static func streamDir(_ stream: UInt32, _ clientType: String) -> String { "stream\(stream)-\(clientType)" }

    /// `io` queue.
    private func fail(_ what: String, _ error: Error) {
        ioFailures += 1
        guard ioFailures <= Self.failuresReported else { return }
        log?("file transfer store: \(what) failed: \(error.localizedDescription)")
    }

    /// `io` queue.
    private func index(_ dir: URL, _ line: String) {
        guard !ioFailed else { return }
        let url = dir.appendingPathComponent("index.tsv")
        let bytes = Data((line + "\n").utf8)
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let h = try FileHandle(forWritingTo: url)
                defer { try? h.close() }
                try h.seekToEnd()
                try h.write(contentsOf: bytes)
            } else {
                try bytes.write(to: url)
            }
        } catch {
            fail("index.tsv write", error)
        }
    }

    /// A stream came up. The log line.
    func opened(stream: UInt32, clientType: String) -> String {
        let ct = clientType.uppercased()
        lock.lock()
        streams[stream] = (ct, 0, 0)
        let created = dir == nil
        if created { dir = base.appendingPathComponent(Self.directoryName(now()), isDirectory: true) }
        let d = dir!
        lock.unlock()
        io.async { [self] in
            if created {
                do { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) } catch {
                    ioFailed = true
                    fail("directory \(d.path)", error)
                    return
                }
            }
            guard !ioFailed else { return }
            do {
                try FileManager.default.createDirectory(at: d.appendingPathComponent(Self.streamDir(stream, ct), isDirectory: true),
                                                        withIntermediateDirectories: true)
            } catch { fail("stream directory \(Self.streamDir(stream, ct))", error) }
            index(d, "open\t\(stream)\t\(ct)")
        }
        return "file transfer store: stream \(stream) clientTypeUUID=\(ct) → \(d.path)"
    }

    /// One message. The log line for the first `linesPerStream` messages of a stream; nil after
    /// that, and for a stream not opened here.
    func data(_ d: DSData) -> String? {
        lock.lock()
        guard var s = streams[d.stream], let dir else { lock.unlock(); return nil }
        s.count += 1
        s.bytes += d.payload.count
        streams[d.stream] = s
        seq += 1
        let n = seq
        let fits = stored + d.payload.count <= Self.maxBytes
        if fits { stored += d.payload.count }
        lock.unlock()
        let kind = Self.tag(d.kind), type = Self.tag(d.type)
        let name = String(format: "%06d", n) + "-\(kind)-\(type)"
        let sub = Self.streamDir(d.stream, s.clientType)
        let file = fits ? sub + "/" + name + ".bin" : "-"
        let plist = fits && d.payload.starts(with: Array("bplist00".utf8))
        let payload = Data(d.payload)
        let head = "\(n)\t\(d.stream)\t\(s.clientType)\t\(kind)\t\(type)\t\(d.messageID)\t\(d.status)\t\(d.payload.count)\t"
        io.async { [self] in
            guard !ioFailed else { return }
            var written = "-"
            if fits {
                let subURL = dir.appendingPathComponent(sub, isDirectory: true)
                do {
                    try payload.write(to: subURL.appendingPathComponent(name + ".bin"))
                    written = file
                } catch { fail(file + " write", error) }
                if plist, written != "-" {
                    do {
                        let obj = try PropertyListSerialization.propertyList(from: payload, format: nil)
                        let xml = try PropertyListSerialization.data(fromPropertyList: obj, format: .xml, options: 0)
                        try xml.write(to: subURL.appendingPathComponent(name + ".plist.xml"))
                    } catch { fail(sub + "/" + name + ".plist.xml", error) }
                }
            }
            index(dir, head + written)
        }
        guard s.count <= Self.linesPerStream else { return nil }
        return "file transfer store: stream \(d.stream) message \(s.count): kind=\(kind) type=\(type) id=\(d.messageID) "
            + "\(d.payload.count) B → \(file)" + (plist ? " (+ .plist.xml)" : "")
    }

    /// The closing line; nil for a stream not opened here.
    func closed(stream: UInt32) -> String? {
        lock.lock()
        let s = streams.removeValue(forKey: stream)
        let d = dir
        lock.unlock()
        guard let s, let d else { return nil }
        io.async { [self] in index(d, "close\t\(stream)\t\(s.clientType)\t\(s.count)\t\(s.bytes)") }
        return "file transfer store: stream \(stream) clientTypeUUID=\(s.clientType) closed: \(s.count) messages, \(s.bytes) B in \(d.path)"
    }
}

/// The app's handling of a relayed stream no protocol of this app owns: the D7 log
/// (`UltraProbeStreamLog`) and, with the `fileTransfer` option on at stream open, the store
/// (`PhoneFileStore`) and, on the `CarPlayUpdateData` stream, the `FileTransferResponder`
/// (replies, reassembly, accept). Called on the OCBM read queue: nothing here is actor-isolated,
/// and file system calls run on serial background queues.
final class UnownedStreamHandler: @unchecked Sendable {
    let store: PhoneFileStore
    private let lock = NSLock()
    private var probe = UltraProbeStreamLog()
    private var responders: [UInt32: FileTransferResponder] = [:]
    private var uiSyncStreams: [UInt32: UISyncService] = [:]
    private let log: @Sendable (String) -> Void
    private let clock: @Sendable () -> Double
    private let send: @Sendable ([DSData]) -> Void

    init(base: URL = PhoneFileStore.defaultBase, now: @escaping @Sendable () -> Date = { Date() },
         clock: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime },
         send: @escaping @Sendable ([DSData]) -> Void = { _ in },
         log: @escaping @Sendable (String) -> Void) {
        self.store = PhoneFileStore(base: base, now: now, log: log)
        self.log = log
        self.clock = clock
        self.send = send
    }

    /// The responder of a stream (tests).
    func responder(_ stream: UInt32) -> FileTransferResponder? {
        lock.lock(); defer { lock.unlock() }
        return responders[stream]
    }

    /// `replyMode` applies to a `CarPlayUpdateData` stream with the store on.
    func opened(stream: UInt32, clientType: String, store storeOn: Bool, replyMode: FileTransfer.ReplyMode = .empty,
                uiSync: UISyncService? = nil) {
        lock.lock()
        let line = probe.opened(stream: stream, clientType: clientType)
        lock.unlock()
        log(line)
        if let uiSync, clientType.uppercased() == UISync.clientType {
            uiSync.opened(stream: stream, send: send, log: log)
            lock.lock(); uiSyncStreams[stream] = uiSync; lock.unlock()
        }
        guard storeOn else { return }
        log(store.opened(stream: stream, clientType: clientType))
        if clientType.uppercased() == FileTransfer.clientType {
            let r = FileTransferResponder(stream: stream, mode: replyMode, directory: { [store] in store.directory },
                                          send: send, log: log)
            lock.lock(); responders[stream] = r; lock.unlock()
            log("file transfer: stream \(stream) CarPlayUpdateData responder on, reply=\(replyMode.rawValue)")
        }
    }

    func data(_ d: DSData) {
        lock.lock()
        let r = responders[d.stream]
        let u = uiSyncStreams[d.stream]
        lock.unlock()
        // The reply first.
        r?.handle(d)
        u?.responder(d.stream)?.handle(d)
        let t = clock()
        lock.lock()
        let line = probe.data(d, now: t)
        lock.unlock()
        if let line { log(line) }
        if let stored = store.data(d) { log(stored) }
    }

    func closed(stream: UInt32) {
        lock.lock()
        let line = probe.closed(stream: stream)
        let r = responders.removeValue(forKey: stream)
        let u = uiSyncStreams.removeValue(forKey: stream)
        lock.unlock()
        u?.closed(stream: stream)
        if let line { log(line) }
        r?.closed()
        if let stored = store.closed(stream: stream) { log(stored) }
    }
}
