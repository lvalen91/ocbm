// ThemeCatalog.swift — manual, test-only fetch of a CarPlay theme package from Apple's asset
// catalog (owner decision D7: baseline for testing only; the target source is the iPhone).
//
// Never automatic: runs only from the "Fetch theme…" window or the control server
// (`theme fetch <id>:<version>`), and only while the app setting "Theme catalog fetch (test only)"
// (`ThemeCatalog.enabledDefaultsKey`, default off) is on. Nothing here is pushed to the adapter;
// "Use this theme" only fills the existing Ultra probe settings fields.
//
// [3P] LIVI (GPL-3.0+, native/crates/livi-core/src/projection/theme_catalog.rs): behaviour only,
// no code taken — catalog endpoint and request field names, Apple Root CA SHA-256 pin, JWT
// payload `Assets` array, match on `ContentIdentifier` + `_ContentVersion`, package URL
// `__BaseURL` + `__RelativePath`, ZIP read by HTTP Range (tail 65 557 bytes, central directory,
// local header, entry data), entry paths, package.json / theme.json shapes (displays, layouts,
// zones with `DCA_Map`, layout styles, default palette ids, palettes with accent colours).
//
// Foundation + CryptoKit + Compression + Security only; the pure parts are compiled by
// tests/run_tests.sh (no network in tests).
//
// Contents:
//   ThemeCatalog          constants, the app setting
//   ThemeID               `asset:version[:sdk]`
//   ThemeRequestDevice    device fields of the catalog request (model / OS version / build only)
//   ThemeCatalogRequest   request body builder
//   ThemeCatalogResponse  JWT payload → Assets → package URL
//   ThemeZip              EOCD / central directory / local header / inflate
//   ThemeCertPin          Apple Root CA SHA-256 pin check
//   ThemeSummary          parsed package.json + theme.json
//   ThemeStore            ~/Library/Application Support/Carlink/themes/<id>-<version>/
//   ThemeCatalogFetcher   URLSession fetch (pinned catalog session, Range reads)

import Compression
import CryptoKit
import Foundation
import Security

// MARK: - Constants

enum ThemeCatalog {
    static let catalogURL = URL(string: "https://gdmf.apple.com/v2/assets")!
    static let catalogHost = "gdmf.apple.com"
    /// SHA-256 of the DER of "Apple Root CA" (C=US, O=Apple Inc., OU=Apple Certification
    /// Authority), as published at https://www.apple.com/appleca/AppleIncRootCertificate.cer and as
    /// in the macOS SystemRootCertificates keychain. gdmf.apple.com chains to it through
    /// "Apple Server Authentication CA".
    static let appleRootSHA256 = "b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024"
    static let packageEntry = "AssetData/CarPlayPhone.assets/package.json"
    static let stylesEntry = "AssetData/CarPlayPhone.assets/theme.json"
    static let mapComponent = "DCA_Map"
    /// EOCD (22 bytes) + the largest ZIP comment (65 535 bytes).
    static let tailLength = 65_557
    /// Largest entry this reads (package.json / theme.json).
    static let maxEntryBytes = 16 << 20

    /// App setting "Theme catalog fetch (test only)"; default off.
    static let enabledDefaultsKey = "themeCatalogFetchEnabled"
    static var userEnabled: Bool { UserDefaults.standard.bool(forKey: enabledDefaultsKey) }
}

// MARK: - Theme id

/// `asset:version[:sdk]`. `asset` = catalog `ContentIdentifier`, `version` = `_ContentVersion`.
/// A third part (LIVI's SDK version suffix) is accepted and ignored.
struct ThemeID: Equatable, Hashable, Sendable, Codable {
    let asset: String
    let version: Int

    /// 1-64 characters of `[A-Za-z0-9._-]`, not starting with "." (it names a directory).
    static func isAsset(_ s: String) -> Bool {
        let u = Array(s.utf8)
        return (1...64).contains(u.count) && u.first != 0x2E && u.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2E || $0 == 0x5F || $0 == 0x2D
        }
    }

    static func parse(_ text: String) -> ThemeID? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard (2...3).contains(parts.count), isAsset(parts[0]),
              parts[1].utf8.allSatisfy({ (0x30...0x39).contains($0) }), let v = Int(parts[1]),
              (0...Int(Int32.max)).contains(v) else { return nil }
        return ThemeID(asset: parts[0], version: v)
    }

    var text: String { "\(asset):\(version)" }
    var directoryName: String { "\(asset)-\(version)" }
}

// MARK: - Request

/// The device fields of the catalog request. Only a model identifier, an OS version and an OS build
/// (plus the hardware model string that belongs to the fixed model). No serial, UDID, ECID, device
/// name or any other identifier of a phone or a user is accepted by this type.
struct ThemeRequestDevice: Equatable, Sendable {
    let productType: String
    let productVersion: String
    let buildVersion: String
    /// Sent only with the fixed product type (the app knows no board id for another model).
    let hwModel: String?
    /// Where each value came from, for the log: "connected iPhone" / "fixed".
    let productTypeSource: String
    let versionSource: String

    /// [3P] LIVI's request values.
    static let fixedProductType = "iPhone17,1"
    static let fixedProductVersion = "27.0"
    static let fixedBuildVersion = "24A446"
    static let fixedHWModel = "D93AP"

    static let fixed = ThemeRequestDevice(productType: fixedProductType, productVersion: fixedProductVersion,
                                          buildVersion: fixedBuildVersion, hwModel: fixedHWModel,
                                          productTypeSource: "fixed", versionSource: "fixed")

    /// `iPhone<n>,<n>`.
    static func isModel(_ s: String) -> Bool {
        guard s.hasPrefix("iPhone") else { return false }
        let rest = s.dropFirst(6).split(separator: ",", omittingEmptySubsequences: false)
        return rest.count == 2 && rest.allSatisfy { (1...3).contains($0.count) && $0.utf8.allSatisfy { (0x30...0x39).contains($0) } }
    }

    /// `<digits>[A-Z]<digits>[a-z]?` (e.g. 24A446, 22F76, 23A5297h).
    static func isBuild(_ s: String) -> Bool {
        let u = Array(s.utf8)
        guard (4...12).contains(u.count) else { return false }
        var i = 0
        while i < u.count, (0x30...0x39).contains(u[i]) { i += 1 }
        guard (1...3).contains(i), i < u.count, (0x41...0x5A).contains(u[i]) else { return false }
        i += 1
        let digitsStart = i
        while i < u.count, (0x30...0x39).contains(u[i]) { i += 1 }
        guard i > digitsStart else { return false }
        if i < u.count, (0x61...0x7A).contains(u[i]) { i += 1 }
        return i == u.count
    }

    /// `<n>.<n>[.<n>]`.
    static func isVersion(_ s: String) -> Bool {
        let p = s.split(separator: ".", omittingEmptySubsequences: false)
        return (2...3).contains(p.count) && p.allSatisfy { (1...3).contains($0.count) && $0.utf8.allSatisfy { (0x30...0x39).contains($0) } }
    }

    /// The connected phone's model identifier, and its OS version + build when BOTH are known (a
    /// version without its build is not used: the pair stays consistent). Anything unknown or not
    /// of the expected form → the fixed value. The phone's name and device id are never read.
    static func from(model: String?, osVersion: String?, osBuild: String?) -> ThemeRequestDevice {
        let m = model.flatMap { isModel($0) ? $0 : nil }
        let v = osVersion.flatMap { isVersion($0) ? $0 : nil }
        let b = osBuild.flatMap { isBuild($0) ? $0 : nil }
        let pair = (v != nil && b != nil) ? (v!, b!) : nil
        let type = m ?? fixedProductType
        return ThemeRequestDevice(productType: type,
                                  productVersion: pair?.0 ?? fixedProductVersion,
                                  buildVersion: pair?.1 ?? fixedBuildVersion,
                                  hwModel: type == fixedProductType ? fixedHWModel : nil,
                                  productTypeSource: m != nil ? "connected iPhone" : "fixed",
                                  versionSource: pair != nil ? "connected iPhone" : "fixed")
    }

    /// From `CT_PHONE_IDENT` (AirPlay SETUP `model` / `osVersion`). The box does not forward an OS
    /// build, so the version / build pair stays fixed.
    static func from(phone: PhoneIdent?) -> ThemeRequestDevice {
        from(model: phone?.model, osVersion: phone?.osVersion, osBuild: nil)
    }
}

enum ThemeCatalogRequest {
    /// [3P] LIVI's constant fields: the catalog audience (a public release-audience id, the same for
    /// every client) and the asset type.
    static let assetAudience = "0c88076f-c292-4dad-95e7-304db9d29d34"
    static let assetType = "com.apple.MobileAsset.CarDDPAssets"

    /// Every key the body may carry.
    static let allowedKeys: Set<String> = ["AssetAudience", "AssetType", "ClientVersion", "ProductType", "BuildVersion",
                                           "ProductVersion", "HWModelStr", "DeviceName", "ClientData"]

    static func body(_ d: ThemeRequestDevice) -> [String: Any] {
        var b: [String: Any] = [
            "AssetAudience": assetAudience,
            "AssetType": assetType,
            "ClientVersion": 2,
            "ProductType": d.productType,
            "BuildVersion": d.buildVersion,
            "ProductVersion": d.productVersion,
            // The device class, not the phone's user-set name.
            "DeviceName": "iPhone",
            "ClientData": ["AllowXmlFallback": false, "DeviceAccessClient": "softwareupdated"],
        ]
        if let hw = d.hwModel { b["HWModelStr"] = hw }
        return b
    }

    static func bodyData(_ d: ThemeRequestDevice) -> Data {
        (try? JSONSerialization.data(withJSONObject: body(d), options: [.sortedKeys])) ?? Data()
    }

    /// One log line naming every field sent and where the device values came from.
    static func logLine(_ d: ThemeRequestDevice) -> String {
        "POST \(ThemeCatalog.catalogURL.absoluteString) " + (String(data: bodyData(d), encoding: .utf8) ?? "")
            + " (ProductType: \(d.productTypeSource); ProductVersion/BuildVersion: \(d.versionSource)"
            + (d.hwModel == nil ? "; HWModelStr omitted: no board id known for this model)" : ")")
    }
}

// MARK: - Response

enum ThemeCatalogResponse {
    /// The JWT payload's `Assets` array.
    static func assets(jwt: String) -> [[String: Any]]? {
        let parts = jwt.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let data = base64URL(String(parts[1])),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["Assets"] as? [[String: Any]]
    }

    static func base64URL(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        t = t.trimmingCharacters(in: CharacterSet(charactersIn: "="))
        t += String(repeating: "=", count: (4 - t.count % 4) % 4)
        return Data(base64Encoded: t)
    }

    static func intValue(_ v: Any?) -> Int? {
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    /// The entry with `ContentIdentifier == id.asset` and `_ContentVersion == id.version`.
    static func entry(_ assets: [[String: Any]], _ id: ThemeID) -> [String: Any]? {
        assets.first { ($0["ContentIdentifier"] as? String) == id.asset && intValue($0["_ContentVersion"]) == id.version }
    }

    /// `__BaseURL` + `__RelativePath` of that entry (https only).
    static func packageURL(_ assets: [[String: Any]], _ id: ThemeID) -> URL? {
        guard let e = entry(assets, id), let base = e["__BaseURL"] as? String, let path = e["__RelativePath"] as? String,
              let url = URL(string: base + path), url.scheme?.lowercased() == "https" else { return nil }
        return url
    }

    /// `ContentIdentifier:_ContentVersion` of every entry (for "not in the catalog" errors).
    static func listed(_ assets: [[String: Any]]) -> [String] {
        assets.compactMap { e in
            guard let c = e["ContentIdentifier"] as? String, let v = intValue(e["_ContentVersion"]) else { return nil }
            return "\(c):\(v)"
        }
    }
}

// MARK: - ZIP

enum ThemeZip {
    struct Entry: Equatable, Sendable {
        let name: String
        let method: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case noDirectory, zip64, directoryCut, badLocalHeader, method(UInt16), inflate, tooLarge, missing(String)
        var description: String {
            switch self {
            case .noDirectory: return "no ZIP end-of-central-directory record"
            case .zip64: return "ZIP64 archives are not supported"
            case .directoryCut: return "the ZIP central directory is cut"
            case .badLocalHeader: return "bad ZIP local header"
            case .method(let m): return "ZIP compression method \(m) is not supported (stored / deflate only)"
            case .inflate: return "deflate data does not inflate to the recorded size"
            case .tooLarge: return "entry larger than \(ThemeCatalog.maxEntryBytes) bytes"
            case .missing(let n): return "no \(n) in the package"
            }
        }
    }

    static func u16(_ b: [UInt8], _ at: Int) -> UInt16? {
        guard at >= 0, at + 2 <= b.count else { return nil }
        return UInt16(b[at]) | UInt16(b[at + 1]) << 8
    }

    static func u32(_ b: [UInt8], _ at: Int) -> UInt32? {
        guard at >= 0, at + 4 <= b.count else { return nil }
        return UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }

    /// The last end-of-central-directory record in `tail` → (directory offset, directory size).
    static func directoryLocation(tail: [UInt8]) throws -> (offset: UInt64, size: UInt64) {
        guard tail.count >= 22 else { throw Failure.noDirectory }
        var at = tail.count - 22
        while at >= 0 {
            if tail[at] == 0x50, tail[at + 1] == 0x4B, tail[at + 2] == 0x05, tail[at + 3] == 0x06 { break }
            at -= 1
        }
        guard at >= 0, let size = u32(tail, at + 12), let offset = u32(tail, at + 16) else { throw Failure.noDirectory }
        if size == 0xFFFF_FFFF || offset == 0xFFFF_FFFF { throw Failure.zip64 }
        return (UInt64(offset), UInt64(size))
    }

    /// The central directory entries, in order; stops at the first malformed record.
    static func entries(directory d: [UInt8]) -> [Entry] {
        var out: [Entry] = []
        var at = 0
        while u32(d, at) == 0x0201_4B50 {
            guard let method = u16(d, at + 10), let csize = u32(d, at + 20), let usize = u32(d, at + 24),
                  let nameLen = u16(d, at + 28), let extra = u16(d, at + 30), let comment = u16(d, at + 32),
                  let offset = u32(d, at + 42), at + 46 + Int(nameLen) <= d.count else { break }
            let name = String(decoding: d[(at + 46)..<(at + 46 + Int(nameLen))], as: UTF8.self)
            out.append(Entry(name: name, method: method, compressedSize: UInt64(csize), uncompressedSize: UInt64(usize),
                             localHeaderOffset: UInt64(offset)))
            at += 46 + Int(nameLen) + Int(extra) + Int(comment)
        }
        return out
    }

    /// Offset of the entry data from its local header start (header 30 bytes read).
    static func localDataStart(head: [UInt8]) throws -> UInt64 {
        guard u32(head, 0) == 0x0403_4B50, let n = u16(head, 26), let e = u16(head, 28) else { throw Failure.badLocalHeader }
        return 30 + UInt64(n) + UInt64(e)
    }

    /// Stored (0) or raw deflate (8) data → the entry bytes.
    static func decode(_ data: [UInt8], _ entry: Entry) throws -> [UInt8] {
        guard entry.uncompressedSize <= UInt64(ThemeCatalog.maxEntryBytes),
              entry.compressedSize <= UInt64(ThemeCatalog.maxEntryBytes) else { throw Failure.tooLarge }
        switch entry.method {
        case 0:
            guard UInt64(data.count) == entry.uncompressedSize else { throw Failure.inflate }
            return data
        case 8:
            return try inflate(data, size: Int(entry.uncompressedSize))
        default:
            throw Failure.method(entry.method)
        }
    }

    /// Raw DEFLATE (RFC 1951; Compression's COMPRESSION_ZLIB) of exactly `size` bytes.
    static func inflate(_ data: [UInt8], size: Int) throws -> [UInt8] {
        if size == 0 { return [] }
        guard !data.isEmpty else { throw Failure.inflate }
        // One spare byte: a stream that inflates to more than `size` fills it and is refused.
        var out = [UInt8](repeating: 0, count: size + 1)
        let n = out.withUnsafeMutableBufferPointer { dst in
            data.withUnsafeBufferPointer { src in
                compression_decode_buffer(dst.baseAddress!, size + 1, src.baseAddress!, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n == size else { throw Failure.inflate }
        out.removeLast()
        return out
    }

    /// Read one named entry out of a whole archive in memory (import of a local .zip, tests).
    static func extract(_ archive: [UInt8], name: String) throws -> [UInt8] {
        let loc = try directoryLocation(tail: archive)
        let end = loc.offset + loc.size
        guard end <= UInt64(archive.count) else { throw Failure.directoryCut }
        let list = entries(directory: Array(archive[Int(loc.offset)..<Int(end)]))
        guard let e = list.first(where: { $0.name == name }) else { throw Failure.missing(name) }
        guard e.localHeaderOffset + 30 <= UInt64(archive.count) else { throw Failure.badLocalHeader }
        let skip = try localDataStart(head: Array(archive[Int(e.localHeaderOffset)..<Int(e.localHeaderOffset + 30)]))
        let from = e.localHeaderOffset + skip
        guard from + e.compressedSize <= UInt64(archive.count) else { throw Failure.directoryCut }
        return try decode(Array(archive[Int(from)..<Int(from + e.compressedSize)]), e)
    }
}

// MARK: - Certificate pin

enum ThemeCertPin {
    static func sha256Hex(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    /// True when the chain (leaf first, as `SecTrustCopyCertificateChain` returns it) ends in the
    /// certificate whose DER SHA-256 is `pin`. A matching certificate anywhere else does not count.
    static func matches(chain: [Data], pin: String = ThemeCatalog.appleRootSHA256) -> Bool {
        guard let root = chain.last else { return false }
        return sha256Hex(root) == pin.lowercased()
    }

    /// System trust evaluation, then the pin. Returns nil when trusted, else the reason.
    static func evaluate(_ trust: SecTrust) -> String? {
        var err: CFError?
        guard SecTrustEvaluateWithError(trust, &err) else {
            return "TLS trust evaluation failed: \(err.map { CFErrorCopyDescription($0) as String } ?? "unknown")"
        }
        let certs = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        let ders = certs.map { SecCertificateCopyData($0) as Data }
        guard matches(chain: ders) else {
            return "the catalog chain does not end in the pinned Apple Root CA (root sha256 "
                + (ders.last.map(sha256Hex) ?? "none") + ")"
        }
        return nil
    }
}

// MARK: - Parsed theme

struct ThemeSummary: Codable, Equatable, Sendable {
    struct Zone: Codable, Equatable, Sendable {
        let id: String
        let component: String
    }

    struct Layout: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let styleID: String?
        /// The style's default palette first, then the other palettes the style offers.
        let palettes: [String]
        /// Zones that carry a `DCA_Map` component, with that component's id.
        let mapZones: [Zone]
    }

    struct Display: Codable, Equatable, Sendable {
        let id: String
        /// package.json `type` as written.
        let type: String
        /// "center" (centerConsole), "cluster", or "other".
        let kind: String
        /// Pixel size. package.json of the theme 44C9FA31EC:985 (catalog fetch) carries it as
        /// `size: [width, height]`; also read: a `size`/`resolution`/`pixelSize` object with
        /// `width`/`height`, the same two-element array under those keys, and `width`/`height`
        /// (or `widthPixels`/`heightPixels`) on the display. nil when none is present.
        let width: Int?
        let height: Int?
        /// package.json `density` as written (44C9FA31EC:985: 157 on both displays). Read as
        /// pixels per inch for the physical size (`ThemeGeometry`); nil when absent.
        var density: Int? = nil
        let layouts: [Layout]

        var sizeText: String { (width != nil && height != nil) ? "\(width!)×\(height!)" : "—" }
    }

    struct Palette: Codable, Equatable, Sendable {
        let id: String
        let accentDark: String
        let accentLight: String
    }

    /// `asset:version`, "" for an import without an id.
    var id: String
    /// "catalog" or "import".
    var source: String
    var displays: [Display]
    var palettes: [Palette]
    var hasStyles: Bool

    var center: Display? { displays.first { $0.kind == "center" } }
    var cluster: Display? { displays.first { $0.kind == "cluster" } }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case notJSON(String), noDisplays
        var description: String {
            switch self {
            case .notJSON(let n): return "\(n) is not a JSON object"
            case .noDisplays: return "package.json has no displays array"
            }
        }
    }

    static func object(_ data: Data?, _ name: String) throws -> [String: Any]? {
        guard let data else { return nil }
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.notJSON(name) }
        return o
    }

    /// package.json (required) + theme.json (optional) → summary. Displays without `id` or `type`
    /// and layouts without `id`, `displayName` or `layoutStyleID` are left out.
    static func parse(id: String, source: String, package: Data, styles: Data?) throws -> ThemeSummary {
        guard let pkg = try object(package, "package.json") else { throw Failure.notJSON("package.json") }
        let sty = try object(styles, "theme.json") ?? [:]
        guard let list = pkg["displays"] as? [[String: Any]] else { throw Failure.noDisplays }
        let displays: [Display] = list.compactMap { d in
            guard let did = d["id"] as? String, let type = d["type"] as? String else { return nil }
            let kind = type == "cluster" ? "cluster" : (type == "centerConsole" ? "center" : "other")
            let (w, h) = size(d)
            let density = ThemeCatalogResponse.intValue(d["density"]).flatMap { $0 > 0 ? $0 : nil }
            let layouts = (d["layouts"] as? [[String: Any]] ?? []).compactMap { layout($0, sty) }
            return Display(id: did, type: type, kind: kind, width: w, height: h, density: density, layouts: layouts)
        }
        let palettes: [Palette] = ((sty["palettes"] as? [String: Any]) ?? [:]).keys.sorted().compactMap { pid in
            guard let p = (sty["palettes"] as? [String: Any])?[pid] as? [String: Any],
                  let accent = p["accentColor"] as? [String: Any],
                  let dark = accent["darkMode"] as? String, let light = accent["lightMode"] as? String else { return nil }
            return Palette(id: pid, accentDark: dark, accentLight: light)
        }
        return ThemeSummary(id: id, source: source, displays: displays, palettes: palettes, hasStyles: styles != nil)
    }

    /// Pixel size of a package.json display (see `Display.width`). A value that is not a
    /// positive integer counts as absent; a pair is returned only with both sides.
    static func size(_ d: [String: Any]) -> (Int?, Int?) {
        func px(_ v: Any?) -> Int? { ThemeCatalogResponse.intValue(v).flatMap { $0 > 0 ? $0 : nil } }
        for key in ["size", "resolution", "pixelSize"] {
            if let o = d[key] as? [String: Any], let w = px(o["width"]), let h = px(o["height"]) { return (w, h) }
            if let a = d[key] as? [Any], a.count == 2, let w = px(a[0]), let h = px(a[1]) { return (w, h) }
        }
        if let w = px(d["width"]), let h = px(d["height"]) { return (w, h) }
        if let w = px(d["widthPixels"]), let h = px(d["heightPixels"]) { return (w, h) }
        return (nil, nil)
    }

    static func layout(_ l: [String: Any], _ styles: [String: Any]) -> Layout? {
        guard let lid = l["id"] as? String, let name = l["displayName"] as? String else { return nil }
        let style = l["layoutStyleID"] as? String
        var palettes: [String] = []
        if let style {
            let def = (styles["defaultPaletteIDs"] as? [String: Any])?[style] as? String
            if let def { palettes.append(def) }
            let offered = ((styles["layoutStyles"] as? [String: Any])?[style] as? [String: Any])?.keys.sorted() ?? []
            palettes += offered.filter { $0 != def }
        }
        let zones: [Zone] = (l["zones"] as? [[String: Any]] ?? []).compactMap { z in
            guard let zid = z["id"] as? String,
                  let map = (z["components"] as? [[String: Any]])?.first(where: { ($0["name"] as? String) == ThemeCatalog.mapComponent }),
                  let cid = map["id"] as? String else { return nil }
            return Zone(id: zid, component: cid)
        }
        return Layout(id: lid, name: name, styleID: style, palettes: palettes, mapZones: zones)
    }

    /// Lines for the log / control server.
    var lines: [String] {
        var out = ["theme \(id.isEmpty ? "(no id)" : id) source=\(source) displays=\(displays.count) palettes=\(palettes.count)"]
        for d in displays {
            out.append("display kind=\(d.kind) type=\(d.type) id=\(d.id) size=\(d.sizeText) density=\(d.density.map(String.init) ?? "—") layouts=\(d.layouts.count)")
            for l in d.layouts {
                out.append("  layout \(l.id) \"\(l.name)\" style=\(l.styleID ?? "-") palettes=\(l.palettes.joined(separator: ","))"
                           + " mapZones=\(l.mapZones.map { "\($0.id)/\($0.component)" }.joined(separator: ","))")
            }
        }
        for p in palettes { out.append("palette \(p.id) dark=\(p.accentDark) light=\(p.accentLight)") }
        return out
    }
}

// MARK: - Store

/// `<base>/<asset>-<version>/` for a catalog fetch, `<base>/import-<yyyyMMdd-HHmmss>/` for an
/// import. Files: package.json and theme.json (raw bytes as read), summary.json, fetch.json
/// (catalog fetch only: request fields, package URL, matched catalog entry).
enum ThemeStore {
    static var defaultBase: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Carlink/themes", isDirectory: true)
    }

    static func directory(_ id: ThemeID, base: URL = defaultBase) -> URL {
        base.appendingPathComponent(id.directoryName, isDirectory: true)
    }

    static func importDirectory(base: URL = defaultBase, now: Date = Date()) -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return base.appendingPathComponent("import-" + f.string(from: now), isDirectory: true)
    }

    static func write(dir: URL, package: Data, styles: Data?, summary: ThemeSummary, fetch: [String: Any]?) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try package.write(to: dir.appendingPathComponent("package.json"), options: .atomic)
        if let styles { try styles.write(to: dir.appendingPathComponent("theme.json"), options: .atomic) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(summary).write(to: dir.appendingPathComponent("summary.json"), options: .atomic)
        if let fetch, JSONSerialization.isValidJSONObject(fetch) {
            try JSONSerialization.data(withJSONObject: fetch, options: [.prettyPrinted, .sortedKeys])
                .write(to: dir.appendingPathComponent("fetch.json"), options: .atomic)
        }
    }

    /// The summary for display geometry: package.json (and theme.json) in the theme's directory
    /// parsed again — a summary.json written before a parser change lacks fields read since — else
    /// the stored summary. nil when neither is there.
    static func current(_ id: ThemeID, base: URL = defaultBase) -> ThemeSummary? {
        let dir = directory(id, base: base)
        if let pkg = try? Data(contentsOf: dir.appendingPathComponent("package.json")) {
            let styles = try? Data(contentsOf: dir.appendingPathComponent("theme.json"))
            let source = cached(id, base: base)?.source ?? "catalog"
            if let s = try? ThemeSummary.parse(id: id.text, source: source, package: pkg, styles: styles) { return s }
        }
        return cached(id, base: base)
    }

    /// The stored summary for `id`, when its `id` field matches.
    static func cached(_ id: ThemeID, base: URL = defaultBase) -> ThemeSummary? {
        guard let d = try? Data(contentsOf: directory(id, base: base).appendingPathComponent("summary.json")),
              let s = try? JSONDecoder().decode(ThemeSummary.self, from: d), s.id == id.text else { return nil }
        return s
    }
}

// MARK: - Fetch

struct ThemeFetchResult: Sendable {
    let summary: ThemeSummary
    let directory: URL
    let cached: Bool
}

struct ThemeFetchError: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

/// Catalog session delegate: every server-trust challenge for the catalog host goes through
/// `ThemeCertPin.evaluate`; anything else is refused.
final class ThemeCatalogPinDelegate: NSObject, URLSessionDelegate, Sendable {
    let log: @Sendable (String) -> Void
    init(log: @escaping @Sendable (String) -> Void) { self.log = log }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == ThemeCatalog.catalogHost,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.cancelAuthenticationChallenge, nil)
        }
        if let why = ThemeCertPin.evaluate(trust) {
            log("pin: REFUSED — \(why)")
            return (.cancelAuthenticationChallenge, nil)
        }
        log("pin: chain ends in Apple Root CA (sha256 \(ThemeCatalog.appleRootSHA256))")
        return (.useCredential, URLCredential(trust: trust))
    }
}

enum ThemeCatalogFetcher {
    /// Catalog → package URL → ZIP directory → package.json + theme.json → summary → store.
    /// A stored summary for `id` is returned without network unless `force`.
    static func fetch(_ id: ThemeID, device: ThemeRequestDevice, force: Bool = false, base: URL = ThemeStore.defaultBase,
                      log: @escaping @Sendable (String) -> Void) async throws -> ThemeFetchResult {
        let dir = ThemeStore.directory(id, base: base)
        if !force, let s = ThemeStore.cached(id, base: base) {
            log("cached: \(dir.path) (no network)")
            return ThemeFetchResult(summary: s, directory: dir, cached: true)
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        let pinned = URLSession(configuration: cfg, delegate: ThemeCatalogPinDelegate(log: log), delegateQueue: nil)
        defer { pinned.finishTasksAndInvalidate() }

        var req = URLRequest(url: ThemeCatalog.catalogURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = ThemeCatalogRequest.bodyData(device)
        log("request: " + ThemeCatalogRequest.logLine(device))
        let (body, resp) = try await pinned.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        log("catalog: HTTP \(status), \(body.count) bytes")
        guard status == 200 else { throw ThemeFetchError("catalog answered HTTP \(status)") }
        guard let assets = ThemeCatalogResponse.assets(jwt: String(decoding: body, as: UTF8.self)) else {
            throw ThemeFetchError("the catalog answer is not a JWT with an Assets array")
        }
        log("catalog: \(assets.count) assets")
        guard let entry = ThemeCatalogResponse.entry(assets, id), let url = ThemeCatalogResponse.packageURL(assets, id) else {
            let listed = ThemeCatalogResponse.listed(assets)
            throw ThemeFetchError("\(id.text) is not in the catalog (listed: \(listed.prefix(40).joined(separator: " "))"
                                  + (listed.count > 40 ? " …" : "") + ")")
        }
        log("package: \(url.absoluteString)")

        let plain = URLSession(configuration: cfg)
        defer { plain.finishTasksAndInvalidate() }
        let (tail, total) = try await tailRange(plain, url)
        log("zip: \(total) bytes total, tail \(tail.count) bytes")
        let loc = try ThemeZip.directoryLocation(tail: tail)
        let tailStart = total - UInt64(tail.count)
        let directory: [UInt8]
        if loc.offset >= tailStart {
            let from = Int(loc.offset - tailStart)
            guard from + Int(loc.size) <= tail.count else { throw ThemeZip.Failure.directoryCut }
            directory = Array(tail[from..<(from + Int(loc.size))])
        } else {
            directory = try await range(plain, url, loc.offset, loc.size)
        }
        let entries = ThemeZip.entries(directory: directory)
        log("zip: central directory \(loc.size) bytes at \(loc.offset), \(entries.count) entries")
        let package = try await entryData(plain, url, entries, ThemeCatalog.packageEntry, log)
        let styles = try? await entryData(plain, url, entries, ThemeCatalog.stylesEntry, log)
        if styles == nil { log("zip: no \(ThemeCatalog.stylesEntry); palettes empty") }
        let summary = try ThemeSummary.parse(id: id.text, source: "catalog", package: package, styles: styles)
        var fetch: [String: Any] = ["request": ThemeCatalogRequest.body(device), "packageURL": url.absoluteString,
                                    "fetched": ISO8601DateFormatter().string(from: Date())]
        if JSONSerialization.isValidJSONObject(entry) { fetch["catalogEntry"] = entry }
        try ThemeStore.write(dir: dir, package: package, styles: styles, summary: summary, fetch: fetch)
        log("stored: \(dir.path)")
        return ThemeFetchResult(summary: summary, directory: dir, cached: false)
    }

    /// `Range: bytes=-<tail>` → (bytes, total size from Content-Range).
    static func tailRange(_ s: URLSession, _ url: URL) async throws -> ([UInt8], UInt64) {
        var r = URLRequest(url: url)
        r.setValue("bytes=-\(ThemeCatalog.tailLength)", forHTTPHeaderField: "Range")
        let (d, resp) = try await s.data(for: r)
        guard let h = resp as? HTTPURLResponse, h.statusCode == 206,
              let cr = h.value(forHTTPHeaderField: "Content-Range"), let total = cr.split(separator: "/").last.flatMap({ UInt64($0) }),
              total >= UInt64(d.count) else {
            throw ThemeFetchError("the package server did not answer the byte range (HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0))")
        }
        return (Array(d), total)
    }

    static func range(_ s: URLSession, _ url: URL, _ from: UInt64, _ len: UInt64) async throws -> [UInt8] {
        guard len > 0 else { return [] }
        guard len <= UInt64(ThemeCatalog.maxEntryBytes) else { throw ThemeZip.Failure.tooLarge }
        var r = URLRequest(url: url)
        r.setValue("bytes=\(from)-\(from + len - 1)", forHTTPHeaderField: "Range")
        let (d, resp) = try await s.data(for: r)
        guard (resp as? HTTPURLResponse)?.statusCode == 206, UInt64(d.count) == len else {
            throw ThemeFetchError("range \(from)+\(len): HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0), \(d.count) bytes")
        }
        return Array(d)
    }

    static func entryData(_ s: URLSession, _ url: URL, _ entries: [ThemeZip.Entry], _ name: String,
                          _ log: @Sendable (String) -> Void) async throws -> Data {
        guard let e = entries.first(where: { $0.name == name }) else { throw ThemeZip.Failure.missing(name) }
        guard e.compressedSize <= UInt64(ThemeCatalog.maxEntryBytes) else { throw ThemeZip.Failure.tooLarge }
        let skip = try ThemeZip.localDataStart(head: try await range(s, url, e.localHeaderOffset, 30))
        let raw = try await range(s, url, e.localHeaderOffset + skip, e.compressedSize)
        let bytes = try ThemeZip.decode(raw, e)
        log("zip: \(name) method=\(e.method) \(e.compressedSize) → \(bytes.count) bytes")
        return Data(bytes)
    }
}
