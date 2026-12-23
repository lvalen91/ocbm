// ThemeCatalog tests (no network): ZIP central-directory reader on a synthetic archive, the
// package.json / theme.json parser on synthetic fixtures shaped like [3P] LIVI's test fixtures
// (no Apple content), the catalog request body (no identifiers beyond model / version / build),
// the JWT / Assets lookup, the theme id, the Apple Root CA pin check, and the store.

import Compression
import CryptoKit
import Foundation

private func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
private func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16(v >> 16 & 0xFFFF) }

private func deflate(_ data: [UInt8]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: data.count + 1024)
    let n = out.withUnsafeMutableBufferPointer { dst in
        data.withUnsafeBufferPointer { src in
            compression_encode_buffer(dst.baseAddress!, dst.count, src.baseAddress!, data.count, nil, COMPRESSION_ZLIB)
        }
    }
    return Array(out[0..<n])
}

/// Local headers carry a 3-byte extra field so the data offset differs from 30 + name.
private func zip(_ files: [(String, [UInt8], Bool)], comment: [UInt8] = []) -> [UInt8] {
    var out: [UInt8] = [], dir: [UInt8] = []
    for (name, data, def) in files {
        let body = def ? deflate(data) : data
        let method = def ? 8 : 0
        let offset = out.count
        out += le32(0x0403_4B50) + [0, 0, 0, 0] + le16(method) + [UInt8](repeating: 0, count: 8)
            + le32(body.count) + le32(data.count) + le16(name.utf8.count) + le16(3) + Array(name.utf8) + [1, 2, 3] + body
        dir += le32(0x0201_4B50) + [0, 0, 0, 0, 0, 0] + le16(method) + [UInt8](repeating: 0, count: 8)
            + le32(body.count) + le32(data.count) + le16(name.utf8.count) + le16(0) + le16(0)
            + [UInt8](repeating: 0, count: 8) + le32(offset) + Array(name.utf8)
    }
    let at = out.count
    out += dir
    out += le32(0x0605_4B50) + [0, 0, 0, 0] + le16(files.count) + le16(files.count) + le32(dir.count) + le32(at)
        + le16(comment.count) + comment
    return out
}

private let packageFixture = """
{ "displays": [
  { "id": "Cluster_Display", "type": "cluster", "size": { "width": 1920, "height": 720 }, "layouts": [
    { "id": "L1", "displayName": "Rings", "layoutStyleID": "RingStyle", "zones": [
      { "id": "Z1", "components": [ { "id": "C-adas", "name": "DCA_ADAS" }, { "id": "C-map", "name": "DCA_Map" } ] },
      { "id": "Z2", "components": [ { "id": "C-speed", "name": "Speedometer" } ] } ] },
    { "id": "L2", "displayName": "Full map", "layoutStyleID": "MapStyle", "zones": [] },
    { "displayName": "no id" } ] },
  { "id": "Center_Display", "type": "centerConsole", "width": 1280, "height": 720, "layouts": [ { "id": "C1" } ] },
  { "id": "Head_Up", "type": "headUp" },
  { "type": "cluster" } ] }
"""

private let stylesFixture = """
{ "defaultPaletteIDs": { "RingStyle": "green", "MapStyle": "vibrant" },
  "layoutStyles": { "RingStyle": { "blue": {}, "green": {}, "red": {} }, "MapStyle": { "vibrant": {} } },
  "palettes": { "green": { "accentColor": { "darkMode": "#00ff00ff", "lightMode": "#008800ff" } }, "broken": {} } }
"""

func runThemeCatalogTests() {
    section("ThemeCatalog — ZIP central directory")
    do {
        let pkg = Array(packageFixture.utf8), sty = Array(stylesFixture.utf8)
        let archive = zip([("a.json", Array("{\"a\":1}".utf8), false),
                           (ThemeCatalog.packageEntry, pkg, true),
                           (ThemeCatalog.stylesEntry, sty, false)], comment: Array("comment".utf8))
        let loc = try ThemeZip.directoryLocation(tail: archive)
        let list = ThemeZip.entries(directory: Array(archive[Int(loc.offset)..<Int(loc.offset + loc.size)]))
        check(list.map(\.name) == ["a.json", ThemeCatalog.packageEntry, ThemeCatalog.stylesEntry], "zip: three entries in order")
        check(list[0].method == 0 && list[1].method == 8 && list[2].method == 0, "zip: methods stored / deflate / stored")
        check(list[1].uncompressedSize == UInt64(pkg.count) && list[1].compressedSize < UInt64(pkg.count), "zip: deflate sizes")
        // Range-style read: local header (30 bytes) then the data, as the fetcher does.
        let e = list[1]
        let skip = try ThemeZip.localDataStart(head: Array(archive[Int(e.localHeaderOffset)..<Int(e.localHeaderOffset) + 30]))
        check(skip == 30 + UInt64(ThemeCatalog.packageEntry.utf8.count) + 3, "zip: data start skips name + extra")
        let raw = Array(archive[Int(e.localHeaderOffset + skip)..<Int(e.localHeaderOffset + skip + e.compressedSize)])
        check(try ThemeZip.decode(raw, e) == pkg, "zip: deflate entry inflates to the original")
        check(try ThemeZip.extract(archive, name: ThemeCatalog.stylesEntry) == sty, "zip: stored entry extracts")
        // The directory read from only the tail of the archive (offset relative to the tail start).
        let tail = Array(archive.suffix(loc.size > 0 ? Int(UInt64(archive.count) - loc.offset) : 0))
        let tloc = try ThemeZip.directoryLocation(tail: tail)
        check(tloc.offset == loc.offset && tloc.size == loc.size, "zip: EOCD found in a tail slice")
    } catch {
        check(false, "zip: unexpected error \(error)")
    }
    check((try? ThemeZip.directoryLocation(tail: Array("nothing here at all, no record".utf8))) == nil, "zip: no EOCD → error")
    check((try? ThemeZip.localDataStart(head: [0x50, 0x4B, 0x01, 0x02] + [UInt8](repeating: 0, count: 26))) == nil, "zip: bad local header")
    check(ThemeZip.entries(directory: [0x50, 0x4B, 0x01, 0x02, 1, 2, 3]).isEmpty, "zip: truncated directory record → none")
    check((try? ThemeZip.inflate([0xFF, 0xFF], size: 10)) == nil, "zip: garbage does not inflate")
    check((try? ThemeZip.inflate(deflate(Array("abcdef".utf8)), size: 3)) == nil, "zip: inflating past the recorded size is refused")
    let z64 = le32(0x0605_4B50) + [0, 0, 0, 0, 0, 0, 0, 0] + le32(0xFFFF_FFFF) + le32(0xFFFF_FFFF) + le16(0)
    check((try? ThemeZip.directoryLocation(tail: z64)) == nil, "zip: ZIP64 sentinel refused")
    let m12 = ThemeZip.Entry(name: "x", method: 12, compressedSize: 1, uncompressedSize: 1, localHeaderOffset: 0)
    check((try? ThemeZip.decode([0], m12)) == nil, "zip: unknown method refused")
    check((try? ThemeZip.extract(zip([("a", [1], false)]), name: "b")) == nil, "zip: missing entry → error")

    section("ThemeCatalog — package.json / theme.json")
    do {
        let s = try ThemeSummary.parse(id: "ABC:7", source: "catalog", package: Data(packageFixture.utf8), styles: Data(stylesFixture.utf8))
        check(s.displays.map { "\($0.kind)/\($0.id)" } == ["cluster/Cluster_Display", "center/Center_Display", "other/Head_Up"],
              "theme: displays with id + type kept, kinds mapped")
        check(s.cluster?.width == 1920 && s.cluster?.height == 720 && s.center?.sizeText == "1280×720", "theme: sizes from size object / direct keys")
        check(s.displays[2].sizeText == "—", "theme: no size → —")
        let l = s.cluster?.layouts ?? []
        check(l.map(\.id) == ["L1", "L2"], "theme: layout without id left out")
        check(l.first?.name == "Rings" && l.first?.styleID == "RingStyle", "theme: layout name + style")
        check(l.first?.palettes == ["green", "blue", "red"], "theme: default palette first, then offered")
        check(l.first?.mapZones == [ThemeSummary.Zone(id: "Z1", component: "C-map")], "theme: only DCA_Map zones, with the map component")
        check(l.count == 2 && l[1].palettes == ["vibrant"], "theme: second layout palettes")
        check(s.center?.layouts.isEmpty == true, "theme: centre layout without displayName left out")
        check(s.palettes == [ThemeSummary.Palette(id: "green", accentDark: "#00ff00ff", accentLight: "#008800ff")], "theme: palettes with accents only")
        check(s.hasStyles && s.lines.first?.hasPrefix("theme ABC:7 source=catalog displays=3") == true, "theme: summary lines")
        let noStyles = try ThemeSummary.parse(id: "", source: "import", package: Data(packageFixture.utf8), styles: nil)
        check(noStyles.palettes.isEmpty && noStyles.cluster?.layouts.first?.palettes == [] && !noStyles.hasStyles, "theme: no theme.json → no palettes")
        let enc = try JSONEncoder().encode(s)
        check((try? JSONDecoder().decode(ThemeSummary.self, from: enc)) == s, "theme: summary round-trips")
    } catch {
        check(false, "theme: unexpected error \(error)")
    }
    check((try? ThemeSummary.parse(id: "", source: "import", package: Data("{}".utf8), styles: nil)) == nil, "theme: no displays → error")
    check((try? ThemeSummary.parse(id: "", source: "import", package: Data("[1]".utf8), styles: nil)) == nil, "theme: not an object → error")
    check((try? ThemeSummary.parse(id: "", source: "import", package: Data(packageFixture.utf8), styles: Data("x".utf8))) == nil,
          "theme: bad theme.json → error")

    section("ThemeCatalog — theme id")
    check(ThemeID.parse("44C9FA31EC:985") == ThemeID(asset: "44C9FA31EC", version: 985), "id: asset:version")
    check(ThemeID.parse("44C9FA31EC:985:19.0") == ThemeID(asset: "44C9FA31EC", version: 985), "id: SDK suffix ignored")
    check(ThemeID.parse("livi") == nil && ThemeID.parse(":1") == nil && ThemeID.parse("A:x") == nil && ThemeID.parse("A:-1") == nil,
          "id: malformed refused")
    check(ThemeID.parse("../x:1") == nil && ThemeID.parse("a/b:1") == nil && ThemeID.parse(".a:1") == nil, "id: path characters refused")
    check(ThemeID.parse("A:2147483648") == nil, "id: version above int32 refused")
    check(ThemeID(asset: "A", version: 2).directoryName == "A-2", "id: directory name")

    section("ThemeCatalog — request body")
    let phone = PhoneIdent(name: "Owner's iPhone", deviceID: "AA:BB:CC:DD:EE:FF", model: "iPhone19,2", osName: "iPhone OS", osVersion: "27.3")
    let d = ThemeRequestDevice.from(phone: phone)
    let body = ThemeCatalogRequest.body(d)
    let json = String(decoding: ThemeCatalogRequest.bodyData(d), as: UTF8.self)
    check(Set(body.keys).isSubset(of: ThemeCatalogRequest.allowedKeys), "request: only allowed keys")
    check(body["ProductType"] as? String == "iPhone19,2" && d.productTypeSource == "connected iPhone", "request: connected phone model used")
    check(body["ProductVersion"] as? String == "27.0" && body["BuildVersion"] as? String == "24A446" && d.versionSource == "fixed",
          "request: version without build stays the fixed pair")
    check(body["HWModelStr"] == nil, "request: no board id for another model")
    check(!json.contains("AA:BB") && !json.contains("Owner") && !json.contains("iPhone OS"), "request: phone name / device id not sent")
    for banned in ["serial", "udid", "ecid", "uuid", "deviceid", "imei", "chipid", "nonce", "user", "account"] {
        check(!body.keys.contains { $0.lowercased().contains(banned) }, "request: no key containing \(banned)")
    }
    // Every leaf value is a constant, the model, the version or the build.
    let device = Set([d.productType, d.productVersion, d.buildVersion])
    let constants: Set<String> = [ThemeCatalogRequest.assetAudience, ThemeCatalogRequest.assetType, "iPhone", ThemeRequestDevice.fixedHWModel]
    let strings = body.compactMap { k, v -> String? in k == "ClientData" ? nil : (v as? String) }
    check(strings.allSatisfy { device.contains($0) || constants.contains($0) }, "request: string values are model / version / build / constants")
    check((body["ClientData"] as? [String: Any]).map { Set($0.keys) } == ["AllowXmlFallback", "DeviceAccessClient"], "request: ClientData keys")
    let full = ThemeRequestDevice.from(model: "iPhone19,2", osVersion: "27.3", osBuild: "25D50")
    check(full.productVersion == "27.3" && full.buildVersion == "25D50" && full.versionSource == "connected iPhone", "request: known version + build used")
    let none = ThemeRequestDevice.from(phone: nil)
    check(none == ThemeRequestDevice.fixed && ThemeCatalogRequest.body(none)["HWModelStr"] as? String == "D93AP", "request: no phone → fixed values")
    check(ThemeRequestDevice.from(model: "iPhone19,2\" x", osVersion: nil, osBuild: nil).productType == "iPhone17,1", "request: malformed model → fixed")
    check(ThemeRequestDevice.isBuild("24A446") && ThemeRequestDevice.isBuild("23A5297h") && !ThemeRequestDevice.isBuild("27.3"), "request: build form")
    check(ThemeCatalogRequest.logLine(d).contains("\"ProductType\":\"iPhone19,2\"") && ThemeCatalogRequest.logLine(d).contains("HWModelStr omitted"),
          "request: log line names the fields")

    section("ThemeCatalog — catalog answer")
    let assets: [String: Any] = ["Assets": [
        ["ContentIdentifier": "A", "_ContentVersion": 1, "__BaseURL": "https://x/", "__RelativePath": "old.zip"],
        ["ContentIdentifier": "A", "_ContentVersion": 2, "__BaseURL": "https://x/", "__RelativePath": "a.zip"],
        ["ContentIdentifier": "H", "_ContentVersion": 3, "__BaseURL": "http://x/", "__RelativePath": "h.zip"]]]
    let payload = try! JSONSerialization.data(withJSONObject: assets).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    let found = ThemeCatalogResponse.assets(jwt: "head.\(payload).sig") ?? []
    check(found.count == 3, "catalog: JWT payload Assets")
    check(ThemeCatalogResponse.packageURL(found, ThemeID(asset: "A", version: 2))?.absoluteString == "https://x/a.zip", "catalog: id + version → URL")
    check(ThemeCatalogResponse.packageURL(found, ThemeID(asset: "B", version: 2)) == nil, "catalog: unknown id → nil")
    check(ThemeCatalogResponse.packageURL(found, ThemeID(asset: "H", version: 3)) == nil, "catalog: non-https URL refused")
    check(ThemeCatalogResponse.listed(found) == ["A:1", "A:2", "H:3"], "catalog: listed ids")
    check(ThemeCatalogResponse.assets(jwt: "no token") == nil, "catalog: not a JWT → nil")

    section("ThemeCatalog — Apple Root CA pin")
    check(ThemeCatalog.appleRootSHA256 == "b0b1730ecbc7ff4505142c49f1295e6eda6bcaed7e2c68c5be91b5a11001f024", "pin: constant")
    let root = Data("synthetic root".utf8), leaf = Data("synthetic leaf".utf8)
    let pin = ThemeCertPin.sha256Hex(root)
    check(pin == SHA256.hash(data: root).map { String(format: "%02x", $0) }.joined() && pin.count == 64, "pin: sha256 hex")
    check(ThemeCertPin.matches(chain: [leaf, root], pin: pin), "pin: chain ending in the pinned root")
    check(ThemeCertPin.matches(chain: [leaf, root], pin: pin.uppercased()), "pin: hex case ignored")
    check(!ThemeCertPin.matches(chain: [root, leaf], pin: pin), "pin: pinned cert not last → refused")
    check(!ThemeCertPin.matches(chain: [], pin: pin), "pin: empty chain refused")
    check(!ThemeCertPin.matches(chain: [leaf, root]), "pin: synthetic chain does not match the Apple pin")

    section("ThemeCatalog — store")
    let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("carlink-themes-\(getpid())")
    defer { try? FileManager.default.removeItem(at: base) }
    if let s = try? ThemeSummary.parse(id: "ABC:7", source: "catalog", package: Data(packageFixture.utf8), styles: Data(stylesFixture.utf8)) {
        let id = ThemeID(asset: "ABC", version: 7)
        let dir = ThemeStore.directory(id, base: base)
        check((try? ThemeStore.write(dir: dir, package: Data(packageFixture.utf8), styles: Data(stylesFixture.utf8), summary: s,
                                     fetch: ["request": ThemeCatalogRequest.body(.fixed)])) != nil, "store: write")
        check(FileManager.default.fileExists(atPath: dir.appendingPathComponent("package.json").path)
              && FileManager.default.fileExists(atPath: dir.appendingPathComponent("theme.json").path)
              && FileManager.default.fileExists(atPath: dir.appendingPathComponent("fetch.json").path), "store: raw files + fetch.json")
        check(ThemeStore.cached(id, base: base) == s, "store: cached per id-version")
        check(ThemeStore.cached(ThemeID(asset: "ABC", version: 8), base: base) == nil, "store: another version not cached")
        check(dir.lastPathComponent == "ABC-7", "store: directory <id>-<version>")
    }
}
