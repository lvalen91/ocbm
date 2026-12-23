// VehicleDataProtocol tests (host side): the OPACK decoder / encoder / fragment relinker (byte
// vectors assembled by hand from the tag table, and the captured device frames under
// crates/vendor/receiver/tests/fixtures_vdp/), the advertised tree and the pushed configuration,
// the responder state machine, VDPState / VDPService, the CH_DATASTREAM relay codec, and the
// whole path over SyntheticOCBMBox.

import Foundation
import Synchronization

private let fixtureDir = "../../crates/vendor/receiver/tests/fixtures_vdp/"

/// A captured device frame: 32-byte RCS envelope + the OPACK message. Returns the message.
private func fixture(_ name: String) -> [UInt8] {
    guard let d = FileManager.default.contents(atPath: fixtureDir + name + ".bin"), d.count > 32 else {
        check(false, "fixture \(name).bin is readable (run from host/MacHost)")
        return []
    }
    return Array(d.dropFirst(32))
}

private func dec(_ b: [UInt8]) -> Result<OPACKValue, OPACK.Failure> {
    do { return .success(try OPACK.decode(b)) } catch let e as OPACK.Failure { return .failure(e) } catch { return .failure(.tooLarge) }
}

private func s(_ t: String) -> OPACKValue { .string(t) }
private func pair(_ k: OPACKValue, _ v: OPACKValue) -> OPACKPair { OPACKPair(key: k, value: v) }
private func le<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }

/// Test-only encoder that writes object-table references the way the phone's encoder does: an
/// item equal to one already in the table is written as a reference; reals as f32.
private struct ReferencingEncoder {
    var out: [UInt8] = []
    var table: [OPACKValue] = []

    mutating func put(_ v: OPACKValue) {
        var eligible = false
        switch v {
        case .string(let t): eligible = !t.isEmpty
        case .data(let d): eligible = d.count >= 2
        case .int(let n): eligible = !(-1...39).contains(n)
        case .float, .real, .date, .uuid, .bigInt: eligible = true
        default: break
        }
        if eligible, let i = table.firstIndex(of: v) {
            out += OPACKWriter.reference(i)
            return
        }
        switch v {
        case .array(let items):
            out.append(items.count <= 14 ? 0xD0 + UInt8(items.count) : 0xDF)
            for i in items { put(i) }
            if items.count > 14 { out.append(0x03) }
        case .dict(let pairs):
            out.append(pairs.count <= 14 ? 0xE0 + UInt8(pairs.count) : 0xEF)
            for p in pairs { put(p.key); put(p.value) }
            if pairs.count > 14 { out.append(0x03) }
        default:
            out += v.encoded()
            if eligible { table.append(v) }
        }
    }

    static func encode(_ v: OPACKValue) -> [UInt8] {
        var e = ReferencingEncoder()
        e.put(v)
        return e.out
    }
}

/// A phone-style message: outer `{pluginID: 0, pluginData: data(inner)}`, the inner document
/// written with references.
private func phoneMessage(_ inner: OPACKValue) -> [UInt8] {
    OPACKValue.dict([pair(s("pluginID"), .int(0)), pair(s("pluginData"), .data(ReferencingEncoder.encode(inner)))]).encoded()
}

private func request(_ name: String, _ tid: Int64, _ values: OPACKValue? = nil) -> [UInt8] {
    var pairs = [pair(s("command"), s(name)), pair(s("transactionID"), .int(tid))]
    if let values { pairs.append(pair(s("values"), values)) }
    return VDPResponder.wrap(.dict(pairs))
}

private func inner(_ message: [UInt8]) -> OPACKValue { VDPResponder.inner(of: message) ?? .null }

/// The raw `pluginData` document of an outer message.
private func innerBytes(_ message: [UInt8]) -> [UInt8] {
    (try? OPACK.decode(message))?["pluginData"]?.dataValue ?? []
}

private func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
    guard !needle.isEmpty, hay.count >= needle.count else { return nil }
    for i in 0...(hay.count - needle.count) where hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle { return i }
    return nil
}

/// A route of `legs` legs with `points` f32 coordinate pairs each, shaped like the phone's Legs
/// write (repeated keys and strings, which its encoder writes as references).
private func syntheticLegs(legs: Int, points: Int) -> OPACKValue {
    .array((0..<legs).map { leg in
        .dict([
            pair(s("identifier"), .uuid((0..<16).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ leg) })),
            pair(s("userVisibleName"), s("Leg \(leg % 3)")),
            pair(s("distanceMeters"), .int(Int64(40 + leg * 1000))),
            pair(s("coordinates"), .array((0..<points).map { p in
                .dict([pair(s("latitude"), .float(47.5 + Float(leg) + Float(p) * 0.001)),
                       pair(s("longitude"), .float(-111.3 - Float(p % 97) * 0.002)),
                       pair(s("kind"), s(p % 5 == 0 ? "maneuver" : "shape"))])
            })),
        ])
    })
}

func runVDPTests() {
    section("OPACK encoder — tag table")
    do {
        check(OPACKValue.null.encoded() == [0x04], "null")
        check(OPACKValue.bool(true).encoded() == [0x01] && OPACKValue.bool(false).encoded() == [0x02], "true 0x01 / false 0x02")
        check(OPACKValue.int(-1).encoded() == [0x07] && OPACKValue.int(0).encoded() == [0x08]
                && OPACKValue.int(39).encoded() == [0x2F], "integers -1…39 are one byte")
        check(OPACKValue.int(40).encoded() == [0x30, 40] && OPACKValue.int(-2).encoded() == [0x30, 0xFE]
                && OPACKValue.int(127).encoded() == [0x30, 0x7F], "i8")
        check(OPACKValue.int(128).encoded() == [0x31, 0x80, 0x00] && OPACKValue.int(262).encoded() == [0x31, 0x06, 0x01],
              "i16 little-endian (iid 262 = 31 06 01)")
        check(OPACKValue.int(70_000).encoded() == [0x32, 0x70, 0x11, 0x01, 0x00]
                && OPACKValue.int(-32769).encoded() == [0x32, 0xFF, 0x7F, 0xFF, 0xFF], "i32")
        check(OPACKValue.int(4_294_967_295).encoded() == [0x33, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0]
                && OPACKValue.int(Int64.min).encoded() == [0x33, 0, 0, 0, 0, 0, 0, 0, 0x80], "i64")
        check(OPACKValue.real(1.5).encoded() == [0x36, 0, 0, 0, 0, 0, 0, 0xF8, 0x3F], "real = f64 LE (0x36)")
        check(OPACKValue.float(1.5).encoded() == [0x35, 0x00, 0x00, 0xC0, 0x3F], "float = f32 LE (0x35)")
        check(OPACKValue.date(2.0).encoded() == [0x06] + le(Double(2.0).bitPattern), "date = 0x06 + f64")
        check(OPACKValue.uuid([UInt8](repeating: 7, count: 16)).encoded() == [0x05] + [UInt8](repeating: 7, count: 16), "uuid = 0x05 + 16 B")
        var big = [UInt8](repeating: 0, count: 16); big[12] = 0x10   // 1 << 100
        check(OPACKValue.bigInt(big).encoded() == [0x34] + big, "128-bit integer = 0x34 + 16 B")
        check(OPACKValue.string("").encoded() == [0x40] && OPACKValue.string("ab").encoded() == [0x42, 0x61, 0x62], "short strings")
        check(OPACKValue.string(String(repeating: "x", count: 32)).encoded().first == 0x60, "32-byte string is inline")
        check(Array(OPACKValue.string(String(repeating: "x", count: 33)).encoded().prefix(2)) == [0x61, 33], "33 bytes: 1-byte length")
        check(Array(OPACKValue.string(String(repeating: "x", count: 300)).encoded().prefix(3)) == [0x62, 0x2C, 0x01], "300 bytes: 2-byte length")
        check(Array(OPACKValue.string(String(repeating: "x", count: 65_536)).encoded().prefix(5)) == [0x63, 0x00, 0x00, 0x01, 0x00], "65536 bytes: 4-byte length")
        check(OPACKValue.string("é").encoded() == [0x42, 0xC3, 0xA9], "string length is UTF-8 bytes")
        check(OPACKValue.data([]).encoded() == [0x70] && OPACKValue.data([1, 2]).encoded() == [0x72, 1, 2], "data")
        check(OPACKValue.data([UInt8](repeating: 9, count: 32)).encoded().first == 0x90, "32-byte data is inline")
        check(Array(OPACKValue.data([UInt8](repeating: 9, count: 46)).encoded().prefix(2)) == [0x91, 46], "46-byte data: 0x91 + length")
        check(Array(OPACKValue.data([UInt8](repeating: 9, count: 70_000)).encoded().prefix(5)) == [0x93, 0x70, 0x11, 0x01, 0x00], "70000-byte data: 4-byte length")
        check(OPACKValue.array([]).encoded() == [0xD0] && OPACKValue.dict([]).encoded() == [0xE0], "empty containers")
        let a15 = OPACKValue.array([OPACKValue](repeating: .int(1), count: 15)).encoded()
        check(a15.first == 0xDF && a15.last == 0x03 && a15.count == 17, "15 items: 0xDF … 0x03")
        check(OPACKValue.array([OPACKValue](repeating: .int(1), count: 14)).encoded().first == 0xDE, "14 items: counted")
        let d15 = OPACKValue.dict((0..<15).map { OPACKPair(key: .int(Int64($0)), value: .bool(true)) }).encoded()
        check(d15.first == 0xEF && d15.last == 0x03 && d15.count == 32, "15 pairs: 0xEF … 0x03")
        // The phone's own writeRequest `values` (device capture): e1 31 06 01 02.
        check(OPACKValue.dict([OPACKPair(key: .int(262), value: .bool(false))]).encoded() == [0xE1, 0x31, 0x06, 0x01, 0x02],
              "{262: false} equals the captured device bytes")
        // Repeating a table-eligible item: this encoder never writes a reference on its own.
        let rep = OPACKValue.array([OPACKValue](repeating: s("repeat"), count: 50))
        check(rep.encoded().count == 1 + 50 * 7 + 1 && dec(rep.encoded()) == .success(rep), "no reference is written for a repeated item")
    }

    section("OPACK decoder — tag table (vectors of the adapter's former decoder)")
    do {
        check(dec([0x01]) == .success(.bool(true)) && dec([0x02]) == .success(.bool(false)) && dec([0x04]) == .success(.null), "true / false / null")
        check(dec([0x07]) == .success(.int(-1)) && dec([0x08]) == .success(.int(0)) && dec([0x2F]) == .success(.int(39)), "one-byte integers")
        check(dec([0x30, 0x28]) == .success(.int(40)) && dec([0x30, 0x80]) == .success(.int(-128)), "i8")
        check(dec([0x31, 0x00, 0x01]) == .success(.int(256)) && dec([0x31, 0xFE, 0xFF]) == .success(.int(-2)), "i16")
        check(dec([0x32, 0x02, 0x00, 0x00, 0x0E]) == .success(.int(0x0E00_0002)), "i32")
        check(dec([0x33, 0, 0, 0, 0, 1, 0, 0, 0]) == .success(.int(1 << 32)), "i64")
        check(dec([0x35, 0x00, 0x00, 0xC0, 0x3F]) == .success(.float(1.5)), "f32 stays f32")
        check(dec([0x36] + le(Double(-2.25).bitPattern)) == .success(.real(-2.25)), "f64")
        check(dec([0x06] + le(Double(1000.5).bitPattern)) == .success(.date(1000.5)), "date")
        check(dec([0x05] + Array(0..<16)) == .success(.uuid(Array(0..<16))), "uuid")
        // 128-bit integers: one that fits Int64 is an int; one that does not keeps its bytes.
        let minus5 = [0xFB] + [UInt8](repeating: 0xFF, count: 15)
        check(dec([0x34] + minus5) == .success(.int(-5)), "128-bit -5 → int")
        var big = [UInt8](repeating: 0, count: 16); big[8] = 0x40   // 1 << 70
        check(dec([0x34] + big) == .success(.bigInt(big)), "128-bit 1<<70 keeps its value")

        check(dec([0x40]) == .success(s("")) && dec([0x43, 0x61, 0x62, 0x63]) == .success(s("abc")), "inline strings")
        let b33 = String(repeating: "x", count: 33), b300 = String(repeating: "y", count: 300)
        check(dec([0x61, 33] + Array(b33.utf8)) == .success(s(b33)), "string, 1-byte length")
        check(dec([0x62, 0x2C, 0x01] + Array(b300.utf8)) == .success(s(b300)), "string, 2-byte length")
        // 0x63 carries a FOUR-byte length and 0x64 an EIGHT-byte one (Apple decoder).
        check(dec([0x63, 0x02, 0x00, 0x00, 0x00] + Array("hi".utf8)) == .success(s("hi")), "string, 4-byte length")
        check(dec([0x64, 0x02, 0, 0, 0, 0, 0, 0, 0] + Array("ok".utf8)) == .success(s("ok")), "string, 8-byte length")
        check(dec([0x6F, 0x6E, 0x75, 0x6C, 0x00]) == .success(s("nul")), "NUL-terminated string")
        check(dec([0x6F, 0x6E]) == .failure(.truncated(2)), "unterminated string")

        let body = [UInt8](repeating: 7, count: 40)
        check(dec([0x70]) == .success(.data([])) && dec([0x72, 0xAA, 0xBB]) == .success(.data([0xAA, 0xBB])), "inline data")
        check(dec([0x91, 40] + body) == .success(.data(body)) && dec([0x92, 40, 0] + body) == .success(.data(body)), "data, 1- and 2-byte length")
        // 0x93 carries a FOUR-byte length and 0x94 an EIGHT-byte one (jump table at 0x2e28b1).
        check(dec([0x93, 40, 0, 0, 0] + body) == .success(.data(body))
                && dec([0x94, 40, 0, 0, 0, 0, 0, 0, 0] + body) == .success(.data(body)), "data, 4- and 8-byte length")
        check(dec([0x94, 0, 0, 0, 0, 0, 0, 0, 0x80]) == .failure(.badLength(1)), "an 8-byte length with the top bit set is refused")

        check(dec([0x9F, 0x72, 1, 2, 0x70, 0x91, 0x01, 3, 0x03]) == .success(.data([1, 2, 3])), "chunked data is concatenated")
        check(dec([0x9F, 0x03]) == .success(.data([])), "empty chunked data")
        check(dec([0x9F, 0x41, 0x61, 0x03]) == .failure(.unknownTag(tag: 0x41, at: 1)), "a non-data chunk is refused")
        check(dec([0x9F, 0x71, 1]) == .failure(.truncated(3)), "chunked data without a terminator")

        check(dec([0xD0]) == .success(.array([])) && dec([0xE0]) == .success(.dict([])), "empty containers")
        check(dec([0xD2, 0x09, 0x01]) == .success(.array([.int(1), .bool(true)])), "counted array")
        check(dec([0xDF, 0x09, 0x0A, 0x03]) == .success(.array([.int(1), .int(2)])), "terminated array")
        check(dec([0xE1, 0x41, 0x6B, 0x0B]) == .success(.dict([pair(s("k"), .int(3))])), "counted dictionary")
        check(dec([0xEF, 0x41, 0x61, 0x01, 0x30, 0x64, 0x02, 0x03])
                == .success(.dict([pair(s("a"), .bool(true)), pair(.int(100), .bool(false))])), "terminated dictionary, integer key")

        check(dec([0x03]) == .failure(.unexpectedTerminator(0)), "a terminator is not a value")
        check(dec([0xD1, 0x03]) == .failure(.unexpectedTerminator(1)) && dec([0xE1, 0x03, 0x01]) == .failure(.unexpectedTerminator(1))
                && dec([0xEF, 0x41, 0x61, 0x03]) == .failure(.unexpectedTerminator(3)),
              "terminators are refused inside a counted container and as a dictionary value")

        // Table: [0]="ab". The empty string, true, the small integer 5 and the one-byte data item
        // are NOT entries.
        check(dec([0xD6, 0x42, 0x61, 0x62, 0x40, 0x01, 0x0D, 0x71, 0xEE, 0xA0])
                == .success(.array([s("ab"), s(""), .bool(true), .int(5), .data([0xEE]), s("ab")])), "reference to the only table entry")
        check(dec([0xD3, 0x40, 0x71, 0xEE, 0xA0]) == .failure(.badReference(index: 0, at: 4)), "nothing eligible → no entry to reference")
        // Entries: [0]=40 (0x30 integer outside -1..=39), [1]=2-byte data, [2]=1.5. `30 05` is not one.
        check(dec([0xD7, 0x30, 0x28, 0x30, 0x05, 0x72, 9, 8, 0x35, 0x00, 0x00, 0xC0, 0x3F, 0xA2, 0xA1, 0xA0])
                == .success(.array([.int(40), .int(5), .data([9, 8]), .float(1.5), .float(1.5), .data([9, 8]), .int(40)])),
              "table order; integers in the one-byte range are not entries")
        for wide: [UInt8] in [[0xC1, 0x00], [0xC2, 0x00, 0x00], [0xC3, 0x00, 0x00, 0x00], [0xC4, 0x00, 0x00, 0x00, 0x00]] {
            check(dec([0xD2, 0x42, 0x68, 0x69] + wide) == .success(.array([s("hi"), s("hi")])), "reference with a \(wide.count - 1)-byte index")
        }
        check(dec([0xC2, 0x05, 0x00]) == .failure(.badReference(index: 5, at: 0)), "reference beyond the table")
        // {"values": {"iid": 256}, "again": {<ref "iid">: 257}} — table: "values", "iid", 256, "again".
        let repeated: [UInt8] = [0xE2, 0x46] + Array("values".utf8) + [0xE1, 0x43, 0x69, 0x69, 0x64, 0x31, 0x00, 0x01]
            + [0x45] + Array("again".utf8) + [0xE1, 0xA1, 0x31, 0x01, 0x01]
        let rv = try? OPACK.decode(repeated)
        check(rv?["values"]?["iid"] == .int(256) && rv?["again"]?["iid"] == .int(257), "a repeated dictionary key resolves through the table")

        check(dec([]) == .failure(.truncated(0)) && dec([0x31, 0x01]) == .failure(.truncated(1)) && dec([0x44, 0x61]) == .failure(.truncated(1))
                && dec([0x92, 0xFF, 0xFF, 1]) == .failure(.truncated(3)) && dec([0xD2, 0x01]) == .failure(.truncated(2))
                && dec([0xDF, 0x01]) == .failure(.truncated(2)), "truncation, with the offset")
        for tag: UInt8 in [0x00, 0x37, 0x3F, 0x65, 0x6E, 0x95, 0x9E, 0xC5, 0xCF, 0xF0, 0xFF] {
            check(dec([tag]) == .failure(.unknownTag(tag: tag, at: 0)), "tag 0x\(String(tag, radix: 16)) is unknown")
        }
        check(dec([0x01, 0x02]) == .failure(.trailingBytes(1)), "trailing bytes are an error for decode")
        let prefix = try? OPACK.decodePrefix([0x01, 0x02])
        check(prefix?.value == .bool(true) && prefix?.used == 1, "decodePrefix reports the bytes used")

        check((try? OPACK.decode([UInt8](repeating: 0xD1, count: OPACK.maxDepth) + [0x01])) != nil, "32 nested containers decode")
        check(dec([UInt8](repeating: 0xD1, count: OPACK.maxDepth + 1) + [0x01]) == .failure(.tooDeep(OPACK.maxDepth)), "33 do not")
        // One 64 KiB data item, then a terminated array of references to it.
        let amp: [UInt8] = [0xDF, 0x93] + le(UInt32(65_536)) + [UInt8](repeating: 0, count: 65_536) + [UInt8](repeating: 0xA0, count: 1_000) + [0x03]
        check(dec(amp) == .failure(.tooLarge), "reference amplification is bounded")

        let v = try? OPACK.decode([0xE2, 0x41, 0x6E, 0x0A, 0x41, 0x64, 0x72, 1, 2])
        check(v?["n"]?.intValue == 2 && v?["d"]?.dataValue == [1, 2] && v?["missing"] == nil && v?.text == "dict[2]"
                && s("x").text == "\"x\"" && OPACKValue.data([0, 0, 0]).text == "data[3]", "accessors and text")
    }

    section("OPACK — every value kind round-trips")
    do {
        var big = [UInt8](repeating: 0xFF, count: 16); big[11] = 0xFB   // a negative 128-bit value beyond Int64
        let v = OPACKValue.dict([
            pair(s("null"), .null), pair(s("t"), .bool(true)), pair(s("f"), .bool(false)),
            pair(s("ints"), .array([.int(-1), .int(0), .int(39), .int(40), .int(-129), .int(70_000), .int(-5_000_000_000), .int(.max), .int(.min)])),
            pair(s("big"), .bigInt(big)), pair(s("real"), .real(-48.858_37)), pair(s("float"), .float(47.50601)),
            pair(s("date"), .date(786_000_000.25)), pair(s("uuid"), .uuid([UInt8](repeating: 0xAB, count: 16))),
            pair(s("empty"), s("")), pair(s("text"), s("Zürich — 東京")), pair(s("long"), s(String(repeating: "y", count: 5_000))),
            pair(s("data0"), .data([])), pair(s("data1"), .data([1])), pair(s("data"), .data(Array(0...255))),
            pair(.int(0x0106), .bool(false)),
            pair(s("many"), .array((0..<40).map { .int($0) })),
            pair(s("nested"), .dict((0..<20).map { pair(.int(256 + $0), s("v")) })),
            // The same string and number again: the decoder's object table must not matter.
            pair(s("text"), s("Zürich — 東京")), pair(s("again"), .int(70_000)),
        ])
        let bytes = v.encoded()
        check(dec(bytes) == .success(v), "encode → decode gives the value back")
        check((try? OPACK.decode(bytes))?.encoded() == bytes, "encode ∘ decode is stable")
        check(OPACK.depth(v) == 2 && OPACK.depth(.int(1)) == 0, "depth")
        // The same value written with references decodes to the same value and is smaller.
        let withRefs = ReferencingEncoder.encode(v)
        check(dec(withRefs) == .success(v) && withRefs.count < bytes.count, "a referencing encoding decodes to the same value")
    }

    section("OPACK — captured device frames")
    do {
        // iPhone19,2, iOS 27.3, wireless, stream FF4A6720. Decoding and re-encoding the outer
        // message and the `pluginData` document gives the phone's bytes back.
        for name in ["config_request", "register_request", "write_request"] {
            let payload = fixture(name)
            let outer = try? OPACK.decode(payload)
            check(outer?.encoded() == payload, "\(name): outer message re-encodes byte for byte")
            let innerDoc = outer?["pluginData"]?.dataValue ?? []
            check((try? OPACK.decode(innerDoc))?.encoded() == innerDoc && !innerDoc.isEmpty, "\(name): pluginData document re-encodes byte for byte")
        }
        check(inner(fixture("write_request"))["values"] == .dict([pair(.int(262), .bool(false))]), "the captured write is {262: false}")
        let iids = (inner(fixture("register_request"))["values"]?.arrayValue ?? []).compactMap(\.intValue).sorted()
        check(iids == Array(258...264) + Array(266...271) + Array(273...275), "the captured register lists the 16 iids")

        // Route writes (simulated route): RouteStatus.Destination (266) and RouteStatus.Origin
        // (268), each a PointOfInterest dictionary. Tags exercised: 0x33 i64, 0x35 f32, 0xAA
        // object-table reference (index 10).
        let dst = fixture("route_destination_write")
        let at = (find([0x51] + Array("locationThreshold".utf8), in: dst) ?? 0) + 18
        check(Array(dst[at..<(at + 9)]) == [0x33, 0xa0, 0xf2, 0x7a, 0x8b, 0, 0, 0, 0], "locationThreshold is an i64 on the wire")
        let dv = inner(dst)["values"]?.dictValue ?? []
        check(dv.count == 1 && dv.first?.key == .int(266), "destination write names iid 266")
        let poi = dv.first?.value ?? .null
        check(poi["entryPoints"] == .null && poi["locationThreshold"] == .int(2_340_090_528)
                && poi["userVisibleAddress"] == s("Great Falls"), "PointOfInterest fields")
        // userVisibleName is the single byte 0xAA: table entry 10 = the address string above.
        let nameAt = (find([0x4F] + Array("userVisibleName".utf8), in: dst) ?? 0) + 16
        check(dst[nameAt] == 0xAA && poi["userVisibleName"] == s("Great Falls"), "a reference (0xAA) resolves to the address string")
        check(poi["location"]?["latitude"] == .float(Float(bitPattern: 0x423e_0577))
                && poi["location"]?["longitude"] == .float(Float(bitPattern: 0xc2de_9cb2)), "coordinates are f32 and stay f32")
        let ov = inner(fixture("route_origin_write"))["values"]?.dictValue ?? []
        check(ov.first?.key == .int(268) && ov.first?.value["locationThreshold"] == .int(2_340_089_888)
                && ov.first?.value["userVisibleAddress"] == .null
                && ov.first?.value["location"]?["latitude"] == .float(Float(bitPattern: 0x41e7_ceae)), "origin write")
    }

    section("OPACK fragments — a value's bytes move between documents unchanged")
    do {
        // The destination write: the value of iid 266 as a fragment.
        let doc = innerBytes(fixture("route_destination_write"))
        guard let scan = try? OPACKScan(doc), let values = scan.member(0, "values"), let p = scan.pairs(values).first else {
            check(false, "the destination write scans"); return
        }
        let item = scan.items[p.value]
        let original = Array(doc[item.start..<item.end])
        let f = scan.fragment(p.value)
        check(f.bytes.count == original.count, "the fragment is as long as the value on the wire (\(original.count) B)")
        // Six table entries precede the value ("command", "writeRequest", "transactionID", the
        // id, "values", 266), so the phone's reference 10 is entry 4 of the value itself.
        check(f.refs == [.init(at: f.refs.first?.at ?? -1, length: 1, index: 4)] && f.bytes[f.refs[0].at] == 0xA4,
              "its one reference is renumbered relative to the value (0xAA → 0xA4)")
        var expect = original
        expect[f.refs[0].at] = 0xA4
        check(f.bytes == expect, "every other byte is the phone's")
        check((try? f.decoded()) == (try? scan.value(p.value)), "the fragment decodes to the same value")
        // Placed after four table entries (as in an updateNotify) the reference is entry 8.
        var w = OPACKWriter()
        w.append(.dict([pair(s("command"), s("updateNotify")), pair(s("values"), .dict([pair(.int(266), .fragment(f))]))]))
        let placedAt = find(Array(original.prefix(12)), in: w.bytes) ?? -1
        check(placedAt > 0 && w.bytes[placedAt + f.refs[0].at] == 0xA8, "placed in another document, the reference follows its new position (0xA8)")
        check((try? OPACK.decode(w.bytes))?["values"]?.dictValue?.first?.value == (try? scan.value(p.value)), "and resolves to the same string")

        // A reference to an entry defined BEFORE the value: the entry's bytes are copied in at the
        // first use, later uses reference that copy.
        //   ["shared", {"k": <ref shared>, "again": <ref shared>, "own": "x!", "o2": <ref x!>}]
        let outer: [UInt8] = [0xD2, 0x46] + Array("shared".utf8)
            + [0xE4, 0x41, 0x6B, 0xA0, 0x45] + Array("again".utf8) + [0xA0, 0x43] + Array("own".utf8) + [0x42, 0x78, 0x21, 0x42, 0x6F, 0x32, 0xA4]
        guard let os = try? OPACKScan(outer) else { check(false, "outer scans"); return }
        let dictItem = os.children(0)[1]
        let g = os.fragment(dictItem)
        // Table inside the fragment: "k"(0), copied "shared"(1), "again"(2), "own"(3), "x!"(4), "o2"(5).
        let want: [UInt8] = [0xE4, 0x41, 0x6B, 0x46] + Array("shared".utf8) + [0x45] + Array("again".utf8) + [0xA1, 0x43]
            + Array("own".utf8) + [0x42, 0x78, 0x21, 0x42, 0x6F, 0x32, 0xA4]
        check(g.bytes == want && g.tableCount == 6 && g.refs.map(\.index) == [1, 4], "an outside entry is copied in once and referenced after")
        check((try? g.decoded()) == (try? os.value(dictItem)), "and the fragment still decodes to the same value")
        // Past 32 preceding entries the one-byte reference form no longer fits: a wider form is written.
        var w2 = OPACKWriter()
        w2.append(.array((0..<40).map { s("s\($0)") } + [.fragment(g)]))
        let back = try? OPACK.decode(w2.bytes)
        check(back?.arrayValue?.last == (try? os.value(dictItem)), "references are widened when the position needs it")
        check(w2.bytes.count == 1 + 40 * 3 + 30 + (g.bytes.count + 2) + 1, "two 1-byte references became 2-byte ones")
    }

    section("VDP — Navigation accessory model (Apple schema)")
    do {
        let n = VDP.navigation
        check(n.count == 16 && Set(n.map(\.iid)).count == 16 && Set(n.map(\.type)).count == 16, "16 characteristics, unique iids and types")
        check(n.map(\.iid) == Array(258...264) + Array(266...271) + Array(273...275), "iids follow the advertised tree (services at 257/265/272)")
        check(n.filter(\.carOwned).map(\.iid) == [263, 264, 273, 274, 275], "the five oemWritability-always characteristics")
        let table: [Int: UInt32] = [258: 0x45000103, 259: 0x45000112, 260: 0x45000109, 261: 0x4500010D, 262: 0x45000104,
                                    263: 0x4500010E, 264: 0x45000105, 266: 0x45000108, 267: 0x45000106, 268: 0x45000107,
                                    269: 0x45000110, 270: 0x45000101, 271: 0x45000102, 273: 0x4500010C, 274: 0x4500010A,
                                    275: 0x45000111]
        check(Dictionary(uniqueKeysWithValues: n.map { ($0.iid, $0.type) }) == table, "iid → Apple type id table")
        check(VDP.name(iid: 262) == "RouteSharing.UserEnabled" && VDP.characteristic(iid: 262)?.typeHex == "45000104",
              "iid 262 (0x0106) is RouteSharing.UserEnabled 45000104")
        check(VDP.name(iid: 265) == "iid 265" && VDP.characteristic(iid: 256) == nil, "service / accessory iids are not characteristics")
        check(VDP.describe(iid: 262, value: .bool(false)) == "false", "the device's write 0x0106 = false reads as false")
        check(VDP.describe(iid: 261, value: .int(3)) == "3 (Active)" && VDP.describe(iid: 270, value: .int(255)) == "255 (ApplicationError)"
                && VDP.describe(iid: 269, value: .int(2)) == "2 (MissedTurn)" && VDP.describe(iid: 267, value: .int(1)) == "1 (WGS84)",
              "enumerations carry the Apple names")
        check(VDP.describe(iid: 261, value: .int(9)) == "9", "a value outside the enumeration is shown bare")
        check(VDP.describe(iid: 271, value: s("Maps")) == "\"Maps\"" && VDP.describe(iid: 259, value: .null) == "null", "strings and null")
        check(VDP.describe(iid: 266, value: .dict([pair(s("userVisibleName"), s("Home")), pair(s("location"), .dict([pair(s("latitude"), .float(1.5))]))]))
                == #"{"userVisibleName":"Home","location":{"latitude":1.5}}"#, "dictionaries as compact JSON, in wire order")
        let longList = OPACKValue.array((0..<500).map { .int(Int64($0) + 1000) })
        let d = VDP.describe(iid: 260, value: longList)
        check(d.count == VDP.describeCap + 1 && d.hasSuffix("…"), "a long container is cut at \(VDP.describeCap) characters")
        // A value the phone wrote is held as its bytes and decoded for display.
        let frag = try? OPACKScan(OPACKValue.int(3).encoded()).fragment(0)
        check(frag.map { VDP.describe(iid: 261, value: .fragment($0)) } == "3 (Active)", "a fragment is decoded for display")
        check(VDP.describe(iid: 273, value: .int(5)) == "5 (Vehicle)" && VDP.describe(iid: 264, value: .bool(true)) == "true", "held values described")
        check(VDP.parseIID("0x0106") == 262 && VDP.parseIID("262") == 262 && VDP.parseIID("x") == nil, "iid decimal or hex")
        let c264 = VDP.characteristic(iid: 264)!, c273 = VDP.characteristic(iid: 273)!, c274 = VDP.characteristic(iid: 274)!
        check(VDP.parseValue("on", for: c264) == .bool(true) && VDP.parseValue("0", for: c264) == .bool(false)
                && VDP.parseValue("2", for: c264) == nil, "bool values")
        check(VDP.parseValue("5", for: c273) == .int(5) && VDP.parseValue("vehicle", for: c273) == .int(5)
                && VDP.parseValue("256", for: c273) == nil && VDP.parseValue("nope", for: c273) == nil, "uint8: number or Apple enum name, range checked")
        check(VDP.parseValue("My Nav", for: c274) == .string("My Nav"), "string as given")
        check(VDP.parseValue("x", for: VDP.characteristic(iid: 260)!) == nil, "containers cannot be typed")
        check(Set(VDP.defaultCarValues.keys) == Set(n.filter(\.carOwned).map(\.iid)), "a default for each car-owned characteristic")
        check(VDP.defaultCarValues[264] == .bool(true), "default 264 VehicleEnabled = true (the car permits route sharing)")
        check(VDP.defaultCarValues[273] == .int(1) && VDP.routeSource[1] == "DeviceUnchanged", "default 273 RouteSource = 1 DeviceUnchanged")
        check(VDP.lane(clientType: VDP.clientTypeHigh.lowercased()) == "vdp-high" && VDP.lane(clientType: VDP.clientType) == "vdp"
                && VDP.lane(clientType: "E9459FD0-BCAD-4C45-820F-1E72447EF2F2") == nil, "lanes of the two VDP client types")
    }

    section("VDP — advertised tree and pushed configuration (authored by this app)")
    do {
        // The same file the adapter's tests parse (info_ext.rs): what this app emits is what the
        // adapter was tested to accept and merge.
        let file = FileManager.default.contents(atPath: fixtureDir + "info_extensions_navigation.yaml").map { String(decoding: $0, as: UTF8.self) }
        check(file != nil && VDPInfo.infoExtensionsYAML == file, "info_extensions YAML equals crates/…/fixtures_vdp/info_extensions_navigation.yaml")
        check(VDPInfo.pushedYAML(enabled: false) == "", "setting off: nothing is pushed")
        let y = VDPInfo.pushedYAML(enabled: true)
        check(y.hasPrefix("data_streams:\n  relay:\n    - FF4A6720-F2BE-4F56-A3E1-DB3B4E37D634\n    - 3E2F3C61-AAD0-42CB-A8AA-BF22186DA62E\n"
                          + "setup_features:\n  if_proposed:\n    - vehicleStateProtocol\ninfo_extensions:\n  vehicleStateProtocolInfo:\n"),
              "setting on: relay list, conditional SETUP token, /info extension")
        check(y.hasSuffix("\n") && !y.contains("\t") && !y.contains("ultra_probe"), "block-style YAML; the retired key is not emitted")
        check(y.utf8.count < 16 * 1024, "the blocks add \(y.utf8.count) B to the pushed document")

        let info = VDPInfo.info
        check(info["protocolVersion"] == .string("1.0") && info["pluginCount"] == .int(1)
                && info["pluginMapping"] == .map([.init("Communication Plug-in", .int(0))]), "top-level layout")
        guard case .list(let plugins)? = info["pluginConfigs"], plugins.count == 1,
              case .list(let accs)? = plugins[0]["accessories"], accs.count == 1,
              case .list(let services)? = accs[0]["services"] else { check(false, "tree shape"); return }
        check(plugins[0]["name"] == .string("Communication Plug-in") && plugins[0]["pluginID"] == .int(0), "one plug-in, id 0")
        check(accs[0]["type"] == .int(0x0E00_0002) && accs[0]["iid"] == .int(256) && accs[0]["version"] == .string("1.0"), "one accessory: Navigation 0E000002, iid 256")
        check(services.map { $0["iid"] } == [.int(257), .int(265), .int(272)]
                && services.map { $0["type"] } == [.int(0x1E00_0104), .int(0x1E00_0102), .int(0x1E00_0103)], "three services")
        var chars: [VDPTree] = []
        for sv in services { if case .list(let c)? = sv["characteristics"] { chars += c } }
        check(chars.count == 16 && chars.allSatisfy { ($0["writable"] == .bool(true)) != ($0["oemWritable"] == .bool(true)) }, "each characteristic has one writer")
        check(chars.allSatisfy { ($0["initialValue"] != nil) == ($0["oemWritable"] == .bool(true)) },
              "car-owned characteristics carry an initial value, phone-owned do not")
        check(chars[1]["maximumValue"] == .int(4_294_967_295) && chars[2]["maximumLength"] == .int(65_535)
                && chars[0]["supportsInvalid"] == .bool(true) && chars[5]["supportsInvalid"] == nil, "ranges, lengths and the invalid flag")
        check(VDPInfo.thirdPartyFields.count == 8 && VDPResponder.thirdPartyPoints.count == 4, "the [3P]-only fields and response points are listed")
        // The tree as OPACK (configResponse) keeps key order and integer types.
        let o = VDPInfo.accessories.opack
        check(o.arrayValue?.first?["type"] == .int(0x0E00_0002) && o.arrayValue?.first?.dictValue?.map(\.key) == [s("iid"), s("type"), s("version"), s("services")],
              "OPACK form of the tree")
        // YAML emitter corner cases.
        let t = VDPTree.map([.init("a b", .string("q\"\\")), .init("e", .map([])), .init("l", .list([])), .init("n", .list([.int(1), .string("x")])), .init("true", .bool(false))])
        check(t.yamlLines(key: "k", indent: 0) == ["k:", "  \"a b\": \"q\\\"\\\\\"", "  e: {}", "  l: []", "  n:", "    - 1", "    - \"x\"", "  \"true\": false"],
              "keys are quoted when needed; strings are always quoted and escaped")
    }

    section("VDP responder — requests of the phone (captured frames)")
    do {
        let high: UInt32 = 41, low: UInt32 = 42
        func responder() -> VDPResponder {
            var r = VDPResponder()
            r.streamUp(high, lane: "vdp-high")
            r.streamUp(low, lane: "vdp")
            return r
        }
        func tid(_ name: String) -> OPACKValue? { inner(fixture(name))["transactionID"] }

        var r = responder()
        check(r.characteristicIIDs == (Array(258...264) + Array(266...271) + Array(273...275)).map(Int64.init), "16 characteristics from the tree")

        // configRequest → the advertised tree, on the arrival stream.
        var out = r.onPhone(stream: high, payload: fixture("config_request"))
        check(out.replies.count == 1 && out.replies[0].stream == high, "config: one reply on the arrival stream")
        var m = inner(out.replies[0].message)
        check(m["command"] == s("configResponse") && m["transactionID"] == tid("config_request") && m["errors"] == nil && m["error"] == nil,
              "configResponse echoes the transaction id")
        check(m["values"]?["accessories"] == VDPInfo.accessories.opack, "values.accessories is the tree pushed for /info")
        check(out.records == [.config(lane: "vdp-high")], "config recorded")
        // The transaction id goes back in the phone's own encoding (i64, 9 bytes).
        let tidBytes = [UInt8](innerBytes(fixture("config_request")).drop { $0 != 0x33 }.prefix(9))
        check(tidBytes.count == 9 && find(tidBytes, in: innerBytes(out.replies[0].message)) != nil, "the transaction id bytes are the phone's")

        // registerRequest with nothing provided: 16 statuses, no values.
        out = r.onPhone(stream: high, payload: fixture("register_request"))
        m = inner(out.replies[0].message)
        check(m["command"] == s("registerResponse") && m["transactionID"] == tid("register_request") && m["values"] == nil, "register: an empty values dictionary is omitted")
        check(m["errors"]?.dictValue?.count == 16 && m["errors"]?.dictValue?.allSatisfy { $0.value == .int(VDP.statusNoValue) } == true, "16 × −6727")
        check(r.registered.count == 16 && r.registered.values.allSatisfy { $0 == high }, "16 iids registered on the stream")
        if case .register(let lane, let iids, let held, let missing)? = out.records.first {
            check(lane == "vdp-high" && iids.count == 16 && held == 0 && missing == 16, "register recorded")
        } else { check(false, "register recorded") }

        // Values provided before the register are returned by it.
        r = responder()
        let host = r.setHost([264: .bool(true), 273: .int(0), 274: s("Nav"), 275: s("Brand"), 263: s("")])
        check(host.replies.isEmpty && host.records == [.hostValues(set: 5, changed: 5, cleared: 0, notified: 0, refused: [])], "nothing registered yet: no updateNotify")
        m = inner(r.onPhone(stream: high, payload: fixture("register_request")).replies[0].message)
        check(m["values"]?.dictValue?.count == 5 && m["values"]?.dictValue?.contains(pair(.int(264), .bool(true))) == true
                && m["values"]?.dictValue?.contains(pair(.int(274), s("Nav"))) == true && m["errors"]?.dictValue?.count == 11, "5 values, 11 statuses")

        // The captured writeRequest {262: false}: stored, status 0, confirmed.
        r = responder()
        out = r.onPhone(stream: high, payload: fixture("write_request"))
        m = inner(out.replies[0].message)
        check(m["command"] == s("writeResponse") && m["transactionID"] == tid("write_request")
                && m["errors"] == .dict([pair(.int(262), .int(0))]) && m["values"] == nil, "writeResponse {errors: {262: 0}}")
        check(out.replies.count == 2 && out.replies[1].stream == high
                && inner(out.replies[1].message) == .dict([pair(s("command"), s("updateNotify")), pair(s("values"), .dict([pair(.int(262), .bool(false))]))]),
              "then updateNotify {262: false}: same stream, no transaction id")
        check(innerBytes(out.replies[1].message) == [0xE2, 0x47] + Array("command".utf8) + [0x4C] + Array("updateNotify".utf8)
                + [0x46] + Array("values".utf8) + [0xE1, 0x31, 0x06, 0x01, 0x02], "the update's value bytes are the phone's (31 06 01 02)")
        if case .write(let lane, let writes)? = out.records.first {
            check(lane == "vdp-high" && writes.map(\.iid) == [262] && writes[0].status == 0 && writes[0].text == "false", "write recorded and described")
        } else { check(false, "write recorded") }
        // A later read returns what the phone wrote.
        let read = r.onPhone(stream: low, payload: request("readRequest", 7, .array([.int(262), .int(261)])))
        m = inner(read.replies[0].message)
        check(read.replies[0].stream == low && m["command"] == s("readResponse") && m["values"] == .dict([pair(.int(262), .bool(false))])
                && m["errors"] == .dict([pair(.int(261), .int(VDP.statusNoValue))]), "readResponse: the written value, −6727 for the other")
    }

    section("VDP responder — write confirmation keeps the phone's bytes")
    do {
        var r = VDPResponder()
        r.streamUp(41, lane: "vdp-high")
        // The captured destination write (f32 coordinates, an i64, one back-reference).
        let req = fixture("route_destination_write")
        var out = r.onPhone(stream: 41, payload: req)
        check(out.replies.count == 2, "writeResponse + updateNotify")
        let reqInner = innerBytes(req), echoInner = innerBytes(out.replies[1].message)
        guard let scan = try? OPACKScan(reqInner), let values = scan.member(0, "values"), let p = scan.pairs(values).first else { check(false, "scan"); return }
        var want = Array(reqInner[scan.items[p.value].start..<scan.items[p.value].end])
        let refAt = want.firstIndex(of: 0xAA) ?? 0
        want[refAt] = 0xA8   // table entry 10 of the request is entry 8 of the update
        check(echoInner.suffix(want.count) == want[...], "the echoed value is the phone's bytes; only the reference index follows its position")
        check(echoInner.contains(0x35) && !echoInner.contains(0x36), "f32 stays f32 (no 0x36 in the update)")
        check(inner(out.replies[1].message)["values"] == inner(req)["values"], "the update decodes to the value written")
        // The update is smaller than the request by the transaction id (it carries none).
        check(out.replies[1].message.count < req.count && req.count - out.replies[1].message.count < 32,
              "request \(req.count) B → update \(out.replies[1].message.count) B")

        // A large Legs write with many references (the device's largest was 235,703 B and was
        // re-encoded to 721,026 B by the adapter's former responder).
        let legs = syntheticLegs(legs: 3, points: 9_000)
        let big = phoneMessage(.dict([pair(s("command"), s("writeRequest")), pair(s("transactionID"), .int(0x1122_3344_5566_7788)),
                                      pair(s("values"), .dict([pair(.int(260), legs)]))]))
        let plain = OPACKValue.dict([pair(.int(260), legs)]).encoded().count
        check(big.count > 200_000 && plain > big.count * 2, "request \(big.count) B (a re-encoding without references and with f64 would be far larger: \(plain) B even with f32)")
        let t0 = DispatchTime.now().uptimeNanoseconds
        out = r.onPhone(stream: 41, payload: big)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
        check(out.replies.count == 2 && inner(out.replies[0].message)["errors"] == .dict([pair(.int(260), .int(0))]), "the large write is accepted")
        let echo = out.replies[1].message
        check(echo.count <= big.count, "update \(echo.count) B ≤ request \(big.count) B")
        // Fewer table entries precede the value in the update (4) than in the request (6), so a
        // reference never needs a wider form; near a width boundary it needs a narrower one.
        check(big.count - echo.count < big.count / 100, "the update is the request minus the transaction id and narrower references (\(big.count - echo.count) B less)")
        check(inner(echo)["values"] == .dict([pair(.int(260), legs)]), "and decodes to the same route, f32 for f32")
        check(ms < 250, String(format: "answered in %.1f ms", ms))
        // The stored value is returned by a read, again as the phone's bytes.
        let read = r.onPhone(stream: 41, payload: request("readRequest", 9, .array([.int(260)])))
        check(read.replies[0].message.count <= big.count + 16 && inner(read.replies[0].message)["values"] == .dict([pair(.int(260), legs)]),
              "readResponse returns the stored route without growing it")
        if case .write(_, let writes)? = out.records.first {
            check(writes[0].text.hasPrefix("[{\"identifier\":{\"$uuid\"") && writes[0].text.hasSuffix(" B)") && writes[0].text.count < 480, "a large write is described by a capped prefix and its size")
        } else { check(false, "write recorded") }
    }

    section("VDP responder — streams, registrations, refusals")
    do {
        let high: UInt32 = 41, low: UInt32 = 42
        var r = VDPResponder()
        r.streamUp(high, lane: "vdp-high"); r.streamUp(low, lane: "vdp")
        // 262 and 258 registered on the high stream; the write arrives on the low one.
        _ = r.onPhone(stream: high, payload: request("registerRequest", 1, .array([.int(262), .int(258)])))
        var out = r.onPhone(stream: low, payload: request("writeRequest", 2, .dict([
            pair(.int(262), .bool(true)), pair(.int(258), .bool(true)),
            pair(.int(261), .int(3)),      // not registered
            pair(.int(264), .bool(true)),  // car-owned: refused, not echoed
        ])))
        check(out.replies.map(\.stream) == [low, high, low], "writeResponse on the writer's stream; updates on the registered stream, else the writer's")
        check(inner(out.replies[0].message)["command"] == s("writeResponse")
                && inner(out.replies[0].message)["errors"] == .dict([pair(.int(262), .int(0)), pair(.int(258), .int(0)), pair(.int(261), .int(0)), pair(.int(264), .int(VDP.statusUnsupported))]),
              "one status per written iid")
        check(inner(out.replies[1].message)["values"] == .dict([pair(.int(262), .bool(true)), pair(.int(258), .bool(true))])
                && inner(out.replies[2].message)["values"] == .dict([pair(.int(261), .int(3))]), "each update carries the writes of its stream")
        // The same value written again is confirmed again; a write with nothing accepted gets the response only.
        out = r.onPhone(stream: low, payload: request("writeRequest", 3, .dict([pair(.int(262), .bool(true))])))
        check(out.replies.count == 2 && inner(out.replies[1].message)["command"] == s("updateNotify"), "a repeated write is confirmed every time")
        out = r.onPhone(stream: low, payload: request("writeRequest", 4, .dict([pair(.int(264), .bool(true))])))
        check(out.replies.count == 1, "nothing accepted: no update")

        // A write to a car-owned or unknown iid is refused with the current value.
        r = VDPResponder(); r.streamUp(high, lane: "vdp-high")
        _ = r.setHost([264: .bool(true)])
        var m = inner(r.onPhone(stream: high, payload: request("writeRequest", 9, .dict([pair(.int(264), .bool(false)), pair(.int(999), .int(1))]))).replies[0].message)
        check(m["errors"] == .dict([pair(.int(264), .int(VDP.statusUnsupported)), pair(.int(999), .int(VDP.statusUnsupported))])
                && m["values"] == .dict([pair(.int(264), .bool(true))]), "−6735 for both; the value the car holds for the known one")
        check(r.cache[264] == .bool(true) && r.cache[999] == nil, "the provided value is kept")

        // A changed provided value of a registered iid is notified on its stream, once.
        r = VDPResponder(); r.streamUp(high, lane: "vdp-high"); r.streamUp(low, lane: "vdp")
        _ = r.onPhone(stream: high, payload: fixture("register_request"))
        out = r.setHost([264: .bool(true), 273: .int(5), 300: .int(1)])
        check(out.replies.count == 1 && out.replies[0].stream == high, "one updateNotify on the registering stream")
        m = inner(out.replies[0].message)
        check(m["command"] == s("updateNotify") && m["transactionID"] == nil
                && m["values"] == .dict([pair(.int(264), .bool(true)), pair(.int(273), .int(5))]), "changed values, ascending iid, no transaction id")
        check(out.records == [.hostValues(set: 2, changed: 2, cleared: 0, notified: 2, refused: [300])], "an iid outside the tree is refused")
        check(r.setHost([264: .bool(true), 273: .int(5)]).replies.isEmpty, "the same values again: nothing sent")
        // Registrations on two streams are notified separately, high first.
        r = VDPResponder(); r.streamUp(low, lane: "vdp"); r.streamUp(high, lane: "vdp-high")
        _ = r.onPhone(stream: high, payload: request("registerRequest", 1, .array([.int(264)])))
        _ = r.onPhone(stream: low, payload: request("registerRequest", 2, .array([.int(273)])))
        check(r.setHost([264: .bool(false), 273: .int(2)]).replies.map(\.stream) == [high, low], "two streams, two updates")
        // Stream down: its registrations end; with no stream left the phone's values are dropped, the app's kept.
        _ = r.onPhone(stream: low, payload: request("writeRequest", 3, .dict([pair(.int(262), .bool(true))])))
        r.streamDown(high)
        check(r.registered == [273: low] && r.cache[262] != nil, "one stream down: its registrations end")
        check(r.setHost([264: .bool(true)]).replies.isEmpty, "no update for an iid whose stream is gone")
        r.streamDown(low)
        check(r.registered.isEmpty && r.cache[262] == nil && r.cache[264] == .bool(true) && r.cache[273] == .int(2), "last stream down: phone values dropped, provided values kept")

        // register "*", unregister, clear.
        r = VDPResponder(); r.streamUp(high, lane: "vdp-high")
        out = r.onPhone(stream: high, payload: request("registerRequest", 1, s("*")))
        check(r.registered.count == 16 && inner(out.replies[0].message)["errors"]?.dictValue?.count == 16, "register \"*\" = every characteristic")
        out = r.onPhone(stream: high, payload: request("unregisterRequest", 2, .array([.int(264), .int(273)])))
        check(inner(out.replies[0].message) == .dict([pair(s("command"), s("unregisterResponse")), pair(s("transactionID"), .int(2))])
                && r.registered.count == 14 && out.records == [.unregister(lane: "vdp-high", iids: [264, 273])], "unregisterResponse carries nothing else")
        check(r.setHost([264: .bool(true)]).replies.isEmpty, "an unregistered iid is not notified")
        check(r.clearHost([264, 274]).records == [.hostValues(set: 0, changed: 0, cleared: 1, notified: 0, refused: [])] && r.cache[264] == nil, "clear forgets a value")
        m = inner(r.onPhone(stream: high, payload: request("registerRequest", 3, s("all"))).replies[0].message)
        check(m["error"] == .int(VDP.statusUnsupported) && m["values"] == nil, "a string other than \"*\" is refused with error")

        // Malformed and unknown messages.
        check(r.onPhone(stream: high, payload: [0xFF, 0x00]).replies.isEmpty, "not OPACK: not answered")
        let otherPlugin = OPACKValue.dict([pair(s("pluginID"), .int(3)), pair(s("pluginData"), .data(OPACKValue.dict([pair(s("command"), s("configRequest"))]).encoded()))]).encoded()
        check(r.onPhone(stream: high, payload: otherPlugin).replies.isEmpty, "another plug-in: not answered")
        check(r.onPhone(stream: high, payload: VDPResponder.wrap(.dict([pair(s("command"), s("configRequest"))]))).replies.isEmpty, "no transactionID: not answered")
        m = inner(r.onPhone(stream: high, payload: request("readRequest", 4, .int(1))).replies[0].message)
        check(m == .dict([pair(s("command"), s("readResponse")), pair(s("transactionID"), .int(4)), pair(s("error"), .int(VDP.statusBadType))]), "wrong values type → error −6756 alone")
        check(inner(r.onPhone(stream: high, payload: request("writeRequest", 5)).replies[0].message)["error"] == .int(VDP.statusBadType), "write without values → −6756")
        m = inner(r.onPhone(stream: high, payload: request("futureRequest", 6)).replies[0].message)
        check(m["command"] == s("generalError") && m["error"] == .int(VDP.statusUnsupported), "unknown request → generalError")
        m = inner(r.onPhone(stream: high, payload: request("controlRequest", 7, .dict([pair(.int(400), .dict([]))]))).replies[0].message)
        check(m["command"] == s("controlResponse") && m["errors"] == .dict([pair(.int(400), .int(VDP.statusUnsupported))]), "a control is refused by iid")
        out = r.onPhone(stream: high, payload: request("controlResponse", 8))
        check(out.replies.isEmpty && out.records == [.other(lane: "vdp-high", command: "controlResponse")], "a response from the phone owes no answer")
        // pluginData as a plain dictionary is accepted too.
        let plainDict = OPACKValue.dict([pair(s("pluginID"), .int(0)), pair(s("pluginData"), .dict([pair(s("command"), s("configRequest")), pair(s("transactionID"), .int(1))]))]).encoded()
        check(inner(r.onPhone(stream: high, payload: plainDict).replies.first?.message ?? [])["command"] == s("configResponse"), "pluginData as a dictionary")

        check(VDPResponder.summaryKeys(fixture("register_request"))
                == ["pluginID", "pluginData", "pluginID=0", "command=registerRequest", "pluginData.command", "pluginData.transactionID", "pluginData.values"],
              "message keys are summarised without decoding values")
        check(VDPResponder.summaryKeys([0xFF]).isEmpty && VDPResponder.summaryKeys([0x0A]).isEmpty, "not a VDP message: no keys")
        let largeKeys = VDPResponder.summaryKeys(VDPResponder.wrap(.dict([pair(s("command"), s("x")), pair(s("values"), .data([UInt8](repeating: 0, count: 40_000)))])))
        check(largeKeys.first == "pluginID" && largeKeys.last?.hasPrefix("pluginData=") == true && !largeKeys.contains("command=x"), "a large message is summarised without scanning its plug-in document")
    }

    section("VDPState / VDPService — provided values, records, set vdp")
    do {
        struct Sent: Equatable { let stream: UInt32; let messages: [[UInt8]] }
        let sent = Mutex<[Sent]>([])
        let records = Mutex<[VDPRecord]>([])
        let svc = VDPService()
        svc.attach { stream, messages in sent.withLock { $0.append(Sent(stream: stream, messages: messages)) } }
        svc.onRecord = { r, line in if line == r.logLine { records.withLock { $0.append(r) } } }
        // No stream: stored, nothing sent.
        let stored = svc.setCommand(line: "set vdp 264 false", tokens: ["set", "vdp", "264", "false"])
        check(stored.contains(#""ok":true"#) && stored.contains(#""sent":false"#) && stored.contains(#""name":"RouteSharing.VehicleEnabled""#), "set vdp with no stream: stored")
        check(sent.withLock { $0.isEmpty }, "nothing is sent while the phone has registered nothing")
        // A stream of another client type is not a VDP stream.
        check(!svc.streamOpened(stream: 7, clientType: "75AD9926-0000-4000-8000-000000000000") && !svc.state.streamUp, "an unknown client type is not handled")
        check(svc.streamOpened(stream: 41, clientType: VDP.clientTypeHigh) && svc.state.streams == ["vdp-high"], "the high VDP stream comes up")
        // The phone's register is answered at once with every provided value.
        svc.handle(DSData(stream: 41, kind: DSData.kindAsyn, type: DSData.typeComm, payload: fixture("register_request")))
        var last = sent.withLock { $0.last }
        let m = inner(last?.messages.first ?? [])
        check(last?.stream == 41 && last?.messages.count == 1 && m["command"] == s("registerResponse")
                && m["values"]?.dictValue?.count == 5 && m["values"]?.dictValue?.contains(pair(.int(264), .bool(false))) == true,
              "registerResponse carries the five provided values (264 as set before the stream)")
        check(svc.state.registered.count == 16 && svc.state.received == 1 && svc.state.sent == 1, "state follows")
        // set vdp with the iid registered: updateNotify at once; the value is the rest of the line.
        let now = svc.setCommand(line: "set vdp 0x112 My Nav System", tokens: ["set", "vdp", "0x112", "My", "Nav", "System"])
        check(now.contains(#""sent":true"#) && now.contains(#""text":"\"My Nav System\"""#), "set vdp with a stream: sent; text may contain spaces")
        last = sent.withLock { $0.last }
        check(inner(last?.messages.first ?? []) == .dict([pair(s("command"), s("updateNotify")), pair(s("values"), .dict([pair(.int(274), s("My Nav System"))]))]),
              "the changed value goes out as updateNotify")
        let byName = svc.setCommand(line: "set vdp 273 Vehicle", tokens: ["set", "vdp", "273", "Vehicle"])
        check(byName.contains(#""text":"5 (Vehicle)""#) && inner(sent.withLock { $0.last?.messages.first ?? [] })["values"] == .dict([pair(.int(273), .int(5))]), "enum by Apple name")
        let n0 = sent.withLock { $0.count }
        _ = svc.setCommand(line: "set vdp 273 5", tokens: ["set", "vdp", "273", "5"])
        check(sent.withLock { $0.count } == n0, "an unchanged value is not sent again")
        let empty = svc.setCommand(line: "set vdp 263 \"\"", tokens: ["set", "vdp", "263", "\"\""])
        check(empty.contains(#""ok":true"#) && svc.state.carValues[263] == .string(""), "\"\" sets the empty string")
        // Refusals.
        let n = sent.withLock { $0.count }
        check(svc.setCommand(line: "set vdp 262 true", tokens: ["set", "vdp", "262", "true"]).contains("written by the phone"), "a phone-owned iid is refused")
        check(svc.setCommand(line: "set vdp 300 1", tokens: ["set", "vdp", "300", "1"]).contains(#""ok":false"#), "an unknown iid is refused")
        check(svc.setCommand(line: "set vdp 273 9000", tokens: ["set", "vdp", "273", "9000"]).contains("0=Inactive"), "a bad value is refused with the enumeration")
        check(svc.setCommand(line: "set vdp 264", tokens: ["set", "vdp", "264"]) == VDPService.setUsage, "missing value: usage")
        check(sent.withLock { $0.count } == n, "a refused set sends nothing")
        // A write: writeResponse and updateNotify leave together, in that order; the record follows.
        svc.handle(DSData(stream: 41, kind: DSData.kindAsyn, type: DSData.typeComm, payload: fixture("write_request")))
        last = sent.withLock { $0.last }
        check(last?.messages.count == 2 && inner(last?.messages[0] ?? [])["command"] == s("writeResponse")
                && inner(last?.messages[1] ?? [])["command"] == s("updateNotify"), "one run: writeResponse, then updateNotify")
        check(svc.state.phoneWrites[262]?.text == "false" && svc.state.phoneWrites[262]?.status == 0 && svc.state.phoneWrites[262]?.count == 1, "the write is recorded per iid")
        check(svc.state.largestEcho == last?.messages[1].count && svc.state.largestEchoRequest == fixture("write_request").count
                && svc.state.lastWriteHandlingMs > 0 && svc.state.maxHandlingMs >= svc.state.lastWriteHandlingMs, "confirmation size and reply time are kept")
        check(records.withLock { $0.contains { if case .write = $0 { return true } else { return false } } }, "records reach the observer")
        // Envelope kinds: a reply envelope carries no request; a sync is answered like an asyn (no 'rply').
        let before = sent.withLock { $0.count }
        svc.handle(DSData(stream: 41, kind: DSData.kindRply, type: DSData.typeComm, payload: fixture("config_request")))
        check(sent.withLock { $0.count } == before, "an inbound 'rply' is not treated as a request")
        svc.handle(DSData(stream: 41, kind: DSData.kindSync, type: DSData.typeComm, payload: fixture("config_request")))
        check(sent.withLock { $0.count } == before + 1 && svc.state.configRequests == 1, "an inbound 'sync' request is answered")
        svc.handle(DSData(stream: 99, kind: DSData.kindAsyn, type: DSData.typeComm, payload: fixture("config_request")))
        check(sent.withLock { $0.count } == before + 1, "a message on a stream that is not a VDP stream is ignored")
        // Adapter refusals.
        svc.boxError(stream: 41, code: OCBM.dsErrQueueFull)
        svc.boxError(stream: 99, code: OCBM.dsErrNoStream)
        check(svc.state.boxErrors == 1 && svc.state.lastBoxError == "queue_full", "DS_ERR for a VDP stream is counted with its reason")
        let snap = svc.json()
        check(JSONSerialization.isValidJSONObject(snap), "get vdp serialises as JSON")
        check((snap["streams"] as? [String]) == ["vdp-high"] && (snap["registered"] as? [[String: Any]])?.count == 16
                && ((snap["phoneWrites"] as? [[String: Any]])?.first?["name"] as? String) == "RouteSharing.UserEnabled"
                && ((snap["box"] as? [String: Any])?["errors"] as? Int) == 1 && (snap["sent"] as? Int) == svc.state.sent, "get vdp fields")
        let car = snap["car"] as? [[String: Any]]
        check(car?.count == 5 && car?.first { $0["iid"] as? Int == 273 }?["text"] as? String == "5 (Vehicle)", "get vdp: provided values")
        let stubs = snap["gaugeStubs"] as? [String: Any]
        check(stubs?["enabled"] as? Bool == false && stubs?["advertised"] as? Bool == false, "gauge stubs: flag off by default, never advertised")
        // Stream down, then the link.
        svc.streamClosed(stream: 41)
        check(!svc.state.streamUp && svc.state.registered.isEmpty && svc.state.phoneWrites[262] != nil, "stream down: registrations end; the history stays")
        svc.detach()
        check(svc.state.phoneWrites.isEmpty && svc.state.carValues[273] == .int(5) && svc.state.sent == 0, "detach: link state gone, provided values kept")
        let quiet = sent.withLock { $0.count }
        svc.streamOpened(stream: 50, clientType: VDP.clientType)
        svc.handle(DSData(stream: 50, kind: DSData.kindAsyn, type: DSData.typeComm, payload: fixture("config_request")))
        check(sent.withLock { $0.count } == quiet, "detached: no sender, nothing sent")
    }

    section("VDPService — saved values, reset")
    do {
        let suite = "ocbm.tests.vdp.\(ProcessInfo.processInfo.processIdentifier)"
        let ud = UserDefaults(suiteName: suite)!
        ud.removePersistentDomain(forName: suite)
        defer { ud.removePersistentDomain(forName: suite) }
        let store = VDPValueStore(defaults: ud)
        let a = VDPService(store: store)
        check(a.state.carValues == VDP.defaultCarValues, "nothing saved: defaults")
        _ = a.setCommand(line: "set vdp 264 false", tokens: ["set", "vdp", "264", "false"])
        _ = a.setCommand(line: "set vdp 273 Vehicle", tokens: ["set", "vdp", "273", "Vehicle"])
        _ = a.setCommand(line: "set vdp 275 My Car", tokens: ["set", "vdp", "275", "My", "Car"])
        _ = a.setCommand(line: "set vdp 262 true", tokens: ["set", "vdp", "262", "true"])
        check(ud.object(forKey: "vdp.carValue.264") as? Bool == false && ud.object(forKey: "vdp.carValue.273") as? Int == 5
                && ud.string(forKey: "vdp.carValue.275") == "My Car" && ud.object(forKey: "vdp.carValue.262") == nil,
              "accepted values saved typed per iid; a refused set saves nothing")
        // App restart: a new service over the same defaults.
        let b = VDPService(store: store)
        b.setDefault(iid: 274, .string("Head Unit"))
        b.setDefault(iid: 275, .string("Head Unit"))
        check(b.state.carValues[264] == .bool(false) && b.state.carValues[273] == .int(5), "saved values survive a restart")
        check(b.state.carValues[275] == .string("My Car") && b.state.carValues[274] == .string("Head Unit"),
              "a saved name beats the head-unit default; an unsaved one takes it")
        let sent = Mutex<[[UInt8]]>([])
        b.attach { _, messages in sent.withLock { $0 += messages } }
        b.streamOpened(stream: 41, clientType: VDP.clientTypeHigh)
        b.handle(DSData(stream: 41, kind: DSData.kindAsyn, type: DSData.typeComm, payload: fixture("register_request")))
        let values = inner(sent.withLock { $0.last ?? [] })["values"]?.dictValue ?? []
        check(values.contains(pair(.int(264), .bool(false))) && values.contains(pair(.int(273), .int(5))) && values.contains(pair(.int(275), s("My Car")))
                && values.contains(pair(.int(274), s("Head Unit"))), "the register is answered with the saved values")
        // Type mismatches are ignored.
        ud.set("yes", forKey: "vdp.carValue.264")
        ud.set(true, forKey: "vdp.carValue.273")
        ud.set(9000, forKey: "vdp.carValue.263")
        check(store.load(iid: 264) == nil && store.load(iid: 273) == nil && store.load(iid: 263) == nil, "a saved object of the wrong type is ignored")
        ud.set(false, forKey: "vdp.carValue.264"); ud.set(5, forKey: "vdp.carValue.273"); ud.removeObject(forKey: "vdp.carValue.263")
        // Reset: saved values gone, defaults (with the head-unit names) provided; the changed ones notified.
        let r = b.setCommand(line: "set vdp reset", tokens: ["set", "vdp", "reset"])
        check(r.contains(#""reset":true"#) && r.contains(#""sent":true"#), "set vdp reset: one JSON line, sent with a stream up")
        var expect = VDP.defaultCarValues
        expect[274] = .string("Head Unit"); expect[275] = .string("Head Unit")
        check(b.state.carValues == expect, "reset restores the defaults incl. head-unit names")
        check(inner(sent.withLock { $0.last ?? [] })["values"]
                == .dict([pair(.int(264), .bool(true)), pair(.int(273), .int(1)), pair(.int(275), s("Head Unit"))]), "reset notifies exactly the values that changed")
        check(store.loadAll().isEmpty && VDPService(store: store).state.carValues == VDP.defaultCarValues, "reset removes every saved value")
        check(VDPService().resetValues() == false, "no stream: reset stores only")
    }

    section("CH_DATASTREAM — seam codec and relay (host end)")
    do {
        check(OCBM.chDatastream == 0x0033 && OCBM.dsSeamMagic == 0x4453_5452 && OCBM.dsDataHeaderLen == 25, "channel, magic and header length")
        // The same bytes as ocbm-proto's `ch_datastream_value_and_codec` vector.
        let d = DSData(stream: 0x0102_0304, kind: DSData.kindAsyn, type: DSData.typeCmnd, messageID: 0x1122_3344_5566_7788, status: 0xFFFF_E5C9, payload: [0xE1, 0x31])
        check(d.message == [0x03, 1, 2, 3, 4] + Array("asyncmnd".utf8) + [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0xFF, 0xFF, 0xE5, 0xC9, 0xE1, 0x31],
              "DS_DATA layout (big-endian fields)")
        check(DSMessage.parse(d.message) == .data(d), "DS_DATA parses back")
        check(DSData.outbound(stream: 5, payload: [1]).kind == DSData.kindAsyn && DSData.outbound(stream: 5, payload: [1]).type == DSData.typeCmnd, "outbound = 'asyn' / 'cmnd'")
        check(DSMessage.parse([0x01, 0, 0, 0, 41, 0, 0, 0, 7] + Array(VDP.clientTypeHigh.lowercased().utf8)) == .open(stream: 41, session: 7, clientType: VDP.clientTypeHigh),
              "DS_OPEN; the client type is upper-cased")
        check(DSMessage.parse([0x02, 0, 0, 0, 41, 0]) == .close(stream: 41, reason: 0) && DSMessage.parse([0x04, 0, 0, 0, 41, 4]) == .error(stream: 41, code: 4), "DS_CLOSE / DS_ERR")
        check(DSMessage.parse([]) == nil && DSMessage.parse([0x03, 0, 0, 0, 1, 0x61]) == nil && DSMessage.parse([0x09, 0, 0, 0, 1, 0]) == nil
                && DSMessage.parse([0x01, 0, 0, 0, 1]) == nil, "short or unknown messages are refused")
        check(DSMessage.errorName(OCBM.dsErrNoStream) == "no_stream" && DSMessage.errorName(OCBM.dsErrTooLarge) == "too_large" && DSMessage.errorName(77) == "code_77", "error names")
        check(DSFrameBuf.frame([0xAA]) == [0x44, 0x53, 0x54, 0x52, 0, 0, 0, 1, 0xAA], "seam frame = \"DSTR\" + length + message")

        // Reassembly across arbitrary chunks, with resync on the magic.
        var fb = DSFrameBuf()
        let a = DSFrameBuf.frame([0x04, 0, 0, 0, 1, 2]), b = DSFrameBuf.frame([UInt8](repeating: 0x03, count: 40))
        var got: [[UInt8]] = []
        let wire: [UInt8] = [0x00, 0x44, 0x53] + a + b
        for i in stride(from: 0, to: wire.count, by: 7) {
            fb.push(Array(wire[i..<min(i + 7, wire.count)]))
            while let m = fb.next() { got.append(m) }
        }
        check(got == [[0x04, 0, 0, 0, 1, 2], [UInt8](repeating: 0x03, count: 40)], "two messages from 7-byte chunks behind leading garbage")
        let junkLen = UInt32(OCBM.dsSeamMax + 1)
        fb.push([0x44, 0x53, 0x54, 0x52, UInt8(junkLen >> 24), UInt8((junkLen >> 16) & 0xFF), UInt8((junkLen >> 8) & 0xFF), UInt8(junkLen & 0xFF)] + a)
        check(fb.next() == [0x04, 0, 0, 0, 1, 2] && fb.next() == nil, "a magic with an implausible length is skipped")

        // The relay: callbacks in order, counters, sends as one contiguous run.
        let wireOut = Mutex<[[UInt8]]>([])
        let relay = DataStreamRelay(transmit: { framed in wireOut.withLock { $0.append(framed) } })
        let eventLog = Mutex<[String]>([])
        var events: [String] { eventLog.withLock { $0 } }
        relay.onOpen = { s in eventLog.withLock { $0.append("open \(s.id) \(s.clientType)") } }
        relay.onData = { st, d in eventLog.withLock { $0.append("data \(st.id) \(d.payload.count) \(String(decoding: d.kind, as: UTF8.self))/\(String(decoding: d.type, as: UTF8.self))") } }
        relay.onClose = { st, reason in eventLog.withLock { $0.append("close \(st.id) \(reason) rx=\(st.received)") } }
        relay.onError = { stream, code in eventLog.withLock { $0.append("error \(stream) \(code)") } }
        let open: [UInt8] = [0x01, 0, 0, 0, 41, 0, 0, 0, 7] + Array(VDP.clientTypeHigh.utf8)
        relay.feed(DSFrameBuf.frame(open))
        relay.feed(DSFrameBuf.frame(open))   // repeated by the adapter when the seam reconnects
        relay.feed(DSFrameBuf.frame(DSData(stream: 41, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1, 2, 3]).message))
        relay.feed(DSFrameBuf.frame(DSData(stream: 77, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1]).message))   // never opened
        relay.feed(DSFrameBuf.frame([0x04, 0, 0, 0, 41, 1]))
        relay.feed(DSFrameBuf.frame([0x7F, 0, 0, 0, 0, 0]))
        check(relay.openStreams.map(\.id) == [41] && relay.openStreams.first?.received == 1 && relay.openStreams.first?.receivedBytes == 3, "open stream table")
        relay.send([DSData.outbound(stream: 41, payload: [9]), DSData.outbound(stream: 41, payload: [8, 7])])
        let run = wireOut.withLock { $0 }
        check(run.count == 1 && run[0] == DSFrameBuf.frame(DSData.outbound(stream: 41, payload: [9]).message) + DSFrameBuf.frame(DSData.outbound(stream: 41, payload: [8, 7]).message),
              "two messages leave as one run of seam bytes")
        relay.feed(DSFrameBuf.frame([0x02, 0, 0, 0, 41, 0]))
        check(events == ["open 41 \(VDP.clientTypeHigh)", "data 41 3 asyn/comm", "error 41 1", "close 41 0 rx=1"], "callbacks: \(events)")
        let snap = relay.snapshot
        check(JSONSerialization.isValidJSONObject(snap) && snap["opened"] as? Int == 1 && snap["closed"] as? Int == 1 && snap["sent"] as? Int == 2
                && snap["sentBytes"] as? Int == 3 && snap["boxErrors"] as? Int == 1 && snap["lastBoxError"] as? String == "stream 41: no_stream"
                && snap["undecodable"] as? Int == 1, "get session → dataStreams")
        relay.feed(DSFrameBuf.frame(open))
        relay.linkReset()
        check(events.last == "close 41 255 rx=0" && relay.openStreams.isEmpty, "link reset closes what was open")
    }

    section("VDP end to end — phone ⇄ synthetic box (relay) ⇄ OCBMClient ⇄ responder")
    do {
        let box = SyntheticOCBMBox()
        let c = OCBMClient(transport: box)
        c.sessionConfig = Data(("name: \"T\"\n" + VDPInfo.pushedYAML(enabled: true)).utf8)
        let svc = VDPService()
        let relay = DataStreamRelay(transmit: { [weak c] framed in c?.sendDataStream(framed) })
        relay.onOpen = { svc.streamOpened(stream: $0.id, clientType: $0.clientType) }
        relay.onData = { _, d in svc.handle(d) }
        relay.onClose = { st, _ in svc.streamClosed(stream: st.id) }
        relay.onError = { stream, code in svc.boxError(stream: stream, code: code) }
        c.onDataStream = { relay.feed($0) }
        svc.attach { [weak relay] stream, messages in relay?.send(messages.map { DSData.outbound(stream: stream, payload: $0) }) }
        c.connect()
        check(waitUntil(3.0) { box.subscribeCount == 1 && c.pushedConfig != nil }, "synthetic box subscribed")
        check(String(decoding: box.configFile ?? [], as: UTF8.self).contains("data_streams:\n  relay:\n    - \(VDP.clientTypeHigh)"),
              "the config the box holds lists the relayed client types")
        func toPhone() -> [DSData] { box.dataStreamState.toPhone }

        box.openDataStream(41, session: 3, clientType: VDP.clientTypeHigh)
        box.openDataStream(42, session: 3, clientType: VDP.clientType)
        check(waitUntil(2.0) { svc.state.streams == ["vdp", "vdp-high"] }, "both VDP streams reach the service")

        // The recorded device requests, in the order the phone sends them.
        box.phoneSends(41, fixture("config_request"))
        check(waitUntil(2.0) { toPhone().count == 1 }, "configRequest is answered")
        var d = toPhone().last
        check(d?.stream == 41 && d?.kind == DSData.kindAsyn && d?.type == DSData.typeCmnd && d?.messageID == 0 && d?.status == 0,
              "the reply is written to the phone as 'asyn' / 'cmnd' on the arrival stream")
        check(inner(d?.payload ?? [])["command"] == s("configResponse")
                && inner(d?.payload ?? [])["values"]?["accessories"] == VDPInfo.accessories.opack, "configResponse: the tree this app pushed for /info")
        box.phoneSends(41, fixture("register_request"))
        check(waitUntil(2.0) { toPhone().count == 2 }, "registerRequest is answered")
        check(inner(toPhone().last?.payload ?? [])["values"]?.dictValue?.count == 5 && inner(toPhone().last?.payload ?? [])["errors"]?.dictValue?.count == 11,
              "registerResponse: 5 provided values, 11 without value")
        box.phoneSends(41, fixture("write_request"))
        check(waitUntil(2.0) { toPhone().count == 4 }, "writeRequest gets two messages")
        check(inner(toPhone()[2].payload)["command"] == s("writeResponse") && inner(toPhone()[3].payload)["command"] == s("updateNotify")
                && inner(toPhone()[3].payload)["values"] == .dict([pair(.int(262), .bool(false))]), "writeResponse, then the confirming updateNotify")

        // A burst as on the device: small writes, a large Legs write, small writes. Every write
        // is confirmed; each confirmation directly follows its response; the large one is the
        // phone's bytes, split over several OCBM frames in both directions.
        let legs = syntheticLegs(legs: 3, points: 9_000)
        let bigWrite = phoneMessage(.dict([pair(s("command"), s("writeRequest")), pair(s("transactionID"), .int(77)), pair(s("values"), .dict([pair(.int(260), legs)]))]))
        check(bigWrite.count > 3 * OCBM.maxPayload, "the large write (\(bigWrite.count) B) spans several OCBM frames")
        let before = toPhone().count
        for (i, iid) in [270, 261, 269].enumerated() { box.phoneSends(41, request("writeRequest", Int64(100 + i), .dict([pair(.int(Int64(iid)), .int(1))]))) }
        box.phoneSends(41, bigWrite, chunk: 60_000)
        for (i, iid) in [259, 267, 271].enumerated() {
            box.phoneSends(41, request("writeRequest", Int64(200 + i), .dict([pair(.int(Int64(iid)), iid == 271 ? s("Apple Maps") : .int(2))])))
        }
        check(waitUntil(5.0) { toPhone().count == before + 14 }, "7 writes → 14 messages to the phone")
        let burst = Array(toPhone().dropFirst(before))
        let commands = burst.map { inner($0.payload)["command"]?.stringValue ?? "?" }
        check(commands == Array(repeating: ["writeResponse", "updateNotify"], count: 7).flatMap { $0 }, "each updateNotify directly follows its writeResponse")
        check(burst.enumerated().allSatisfy { i, m in i % 2 == 0 ? inner(m.payload)["transactionID"] != nil : inner(m.payload)["transactionID"] == nil },
              "responses carry the transaction id, updates do not")
        let bigEcho = burst[7].payload
        check(bigEcho.count <= bigWrite.count && inner(bigEcho)["values"] == .dict([pair(.int(260), legs)]),
              "the large confirmation (\(bigEcho.count) B for a \(bigWrite.count) B write) is not re-encoded")
        svc.drainRecords()   // the large write is described off the read queue
        check(svc.state.largestEcho == bigEcho.count && svc.state.largestEchoRequest == bigWrite.count && svc.state.phoneWrites.count == 8, "state: largest confirmation, 8 iids written")
        check(svc.state.phoneWrites[260]?.bytes ?? 0 > 200_000 && svc.state.phoneWrites[260]?.text.hasSuffix(" B)") == true, "the large write is described by a capped prefix and its size")
        check(box.snapshot.received.filter { $0.channel == OCBM.chDatastream }.allSatisfy { $0.payload.count <= OCBM.maxPayload }
                && box.snapshot.received.filter { $0.channel == OCBM.chDatastream }.contains { $0.payload.count == OCBM.maxPayload },
              "host → box: a run above 64 KiB is split into full OCBM frames")

        // A provided value changes: updateNotify on the stream the phone registered it on.
        _ = svc.set(iid: 273, text: "Vehicle")
        check(waitUntil(2.0) { toPhone().count == before + 15 }, "set vdp reaches the phone")
        d = toPhone().last
        check(d?.stream == 41 && inner(d?.payload ?? []) == .dict([pair(s("command"), s("updateNotify")), pair(s("values"), .dict([pair(.int(273), .int(5))]))]),
              "updateNotify {273: 5}")

        // The low stream answers on the low stream.
        box.phoneSends(42, request("readRequest", 5, .array([.int(262)])))
        check(waitUntil(2.0) { toPhone().count == before + 16 } && toPhone().last?.stream == 42
                && inner(toPhone().last?.payload ?? [])["values"] == .dict([pair(.int(262), .bool(false))]), "a read on the low stream is answered there with the written value")

        // Stream down; a change is then not sent. A message for a stream the box no longer holds is refused by the box.
        box.closeDataStream(41)
        check(waitUntil(2.0) { svc.state.streams == ["vdp"] }, "DS_CLOSE reaches the service")
        _ = svc.set(iid: 273, text: "0")
        box.drain()
        check(toPhone().count == before + 16, "no registration left on an open stream: nothing sent")
        relay.send([DSData.outbound(stream: 41, payload: [0xE0])])
        check(waitUntil(2.0) { box.dataStreamState.refused.count == 1 } && box.dataStreamState.refused.first?.code == OCBM.dsErrNoStream, "the box refuses a message for a closed stream (DS_ERR)")
        check(waitUntil(2.0) { (relay.snapshot["boxErrors"] as? Int) == 1 }, "and the relay counts it")
        c.disconnect()
    }

    section("VDP gauge stubs — design only")
    do {
        check(!VDPGaugeStubs.enabled, "flag is off by default")
        check(VDPGaugeStubs.all.count == 9 && VDPGaugeStubs.requirements.count == 5, "stub table and requirement list")
        var vs = VehicleState()
        vs.fix = GPSFix(latitude: 0, longitude: 0, speedMps: 10, time: Date())
        vs.rangeKm = 321
        vs.batteryCurrentKWh = 30; vs.batteryMaxKWh = 60
        let by = { (suffix: String) in VDPGaugeStubs.all.first { $0.applePath.hasSuffix(suffix) }! }
        check(VDPGaugeStubs.value(by("SpeedKMH"), from: vs) == .int(36) && VDPGaugeStubs.value(by("SpeedMPH"), from: vs) == .int(22), "speed from the simulator fix")
        check(VDPGaugeStubs.value(by("DistanceKM"), from: vs) == .real(321) && VDPGaugeStubs.value(by("BatteryLevel.BatteryLevel"), from: vs) == .real(50), "range and battery level")
        check(VDPGaugeStubs.value(by("ExteriorConditions.Temperature"), from: vs) == nil && VDPGaugeStubs.value(by("FuelLevel.FuelLevel"), from: vs) == nil, "no state → no value")
        check(!VDP.navigation.contains { c in VDPGaugeStubs.all.contains { $0.type == c.type } }, "no stub is part of the advertised tree")
    }
}

// MARK: - CarPlay Ultra steps D4–D8 groundwork: catalog accessories, displayPanels, uiSync probe, theme ids

/// The catalog accessories that existed when `pushed_ultra_full.yaml` was written (no add-ons).
let ultraBaseAccessoryIDs = ["vehicleMotion", "driveState", "driverAssistance", "highVoltageBattery", "tripComputer",
                             "environmentalConditions", "climate", "audioSettings", "nowPlayingInformation"]

/// Every option on: the base catalog accessories (the add-ons `climate.full` / `radio` have their
/// own tests), displayPanels with plug-ins, the uiSync probe, theme ids.
private func ultraFullOptions() -> UltraProbeOptions {
    var o = UltraProbeOptions()
    o.accessories = ultraBaseAccessoryIDs
    o.displayPanels = true
    o.displayPlugins = true
    o.uiSync = true
    o.themeMainDisplayID = "Center"
    o.themeClusterDisplayID = "Cluster"
    _ = o.setThemeAsset("44C9FA31EC:985:19.0")
    return o
}

/// Every Ultra lever on, add-ons included: all catalog accessories (`climate.full`, `radio`,
/// `clusterContent`), displayPanels with plug-ins, uiSync, fileTransfer, theme ids and asset,
/// cluster identifier in `/info`, cluster knob, carplay_start_session.
private func ultraAllOnOptions() -> UltraProbeOptions {
    var o = ultraFullOptions()
    o.accessories = VDPCatalog.ids
    o.fileTransfer = true
    o.clusterIdentifier = "info"
    o.clusterKnob = true
    o.startSessionWired = true; o.startSessionWireless = true
    o.startSessionMutualAuth = true; o.startSessionThemeAssets = true
    return o
}

private func ultraDisplays(_ o: UltraProbeOptions, alt: Bool = true) -> (main: UltraDisplay, alt: UltraDisplay?) {
    UltraProbe.displays(options: o, mainWidth: 1920, mainHeight: 720, mainMm: (300, 120),
                        altEnabled: alt, altWidth: 800, altHeight: 480, altMm: (0, 0))
}

func runUltraTests() {
    section("Ultra D4/D5 — catalog accessories: model")
    do {
        let hybrid = VDPCatalog.ClusterConfig(panel: VDPCatalog.clusterDefaultPanel, zones: ["", ""],
                                              engines: VDPCatalog.Engines(combustion: true, electric: true))
        let advertised = VDPCatalog.advertised(VDPCatalog.ids, cluster: hybrid)
        let chars = advertised.flatMap { $0.services.flatMap(\.characteristics) }
        let all = VDP.navigation.map(\.iid) + [VDP.accessoryIID] + VDP.services.map(\.iid)
            + advertised.map(\.iid) + advertised.flatMap { $0.services.map(\.iid) } + chars.map(\.iid)
            + advertised.flatMap { $0.services.flatMap(\.controls) }.map(\.iid)
        check(chars.count == VDPCatalog.characteristics.count && advertised.count == 17, "everything on (hybrid engine): 17 accessories carry every catalog characteristic")
        check(Set(all).count == all.count, "every iid of Navigation and the catalog is used once")
        check(VDPCatalog.ids == ["vehicleMotion", "driveState", "driverAssistance", "highVoltageBattery", "tripComputer",
                                 "environmentalConditions", "climate", "audioSettings", "nowPlayingInformation", "climate.full", "radio",
                                 "clusterContent", "engine"], "catalog ids, in order")
        check(VDPCatalog.all.allSatisfy { a in a.services.flatMap(\.characteristics).allSatisfy { $0.accessory == a.id && $0.carOwned } },
              "each characteristic names its accessory and has a value from this app")
        check(VDPCatalog.all.filter { $0.step == "D4" }.allSatisfy { a in !a.services.flatMap(\.characteristics).contains { $0.shared } }
                && VDPCatalog.all.filter { $0.step == "D5" && $0.extends == nil }.count == 4
                && VDPCatalog.all.filter { $0.extends != nil }.map(\.id) == ["climate.full", "radio"],
              "D4 accessories are car-written only; four D5 accessories; two add-ons")
        check(VDP.characteristic(iid: 770)?.path == "VehicleMotion.DisplayedSpeed.speedKmh" && VDP.characteristic(iid: 264)?.accessory == nil
                && VDP.name(iid: 2824) == "NowPlayingInformation.NowPlaying.play" && VDP.name(iid: 9999) == "iid 9999", "lookup by iid covers the catalog and its controls")
        check(VDPCatalog.enabled(["climate", "nope", "vehicleMotion"]).map(\.id) == ["vehicleMotion", "climate"], "enabled(): catalog order, unknown ids ignored")
        check(VDP.Format.uint64.code == 4 && VDP.Format.int8.code == 5 && VDP.Format.float.code == 9 && VDP.Format.data.code == 11, "format codes of the added formats")
        // Values typed by the user.
        let speed = VDP.characteristic(iid: 770)!, temp = VDP.characteristic(iid: 2050)!, mode = VDP.characteristic(iid: 1026)!, km = VDP.characteristic(iid: 1542)!
        check(VDP.parseValue("120", for: speed) == .int(120) && VDP.parseValue("301", for: speed) == nil, "uint32 keeps to the advertised range")
        check(VDP.parseValue("21.5", for: temp) == .real(21.5) && VDP.parseValue("71", for: temp) == nil && VDP.parseValue("x", for: temp) == nil, "float within its range")
        check(VDP.parseValue("D", for: mode) == .int(68) && VDP.describe(iid: 1026, value: .int(80)) == "80 (P)", "enumeration by name")
        check(VDP.parseValue("412", for: km) == .int(412) && VDP.parseValue("-1", for: km) == nil, "uint64")
        check(VDP.parseValue("7", for: VDP.characteristic(iid: 273)!) == .int(7), "Navigation values are parsed as before (no range check)")
    }

    section("Ultra D4/D5 — /info goldens: off = today's bytes, on = the shared fixture")
    do {
        check(VDPInfo.accessories(enabled: []) == VDPInfo.accessories && VDPInfo.info(enabled: []) == VDPInfo.info
                && VDPInfo.accessories(enabled: ["nope"]) == VDPInfo.accessories, "no accessory enabled: the Navigation-only tree")
        let off = UltraProbeOptions()
        let d = ultraDisplays(off)
        check(UltraProbe.pushedYAML(vdp: false, options: off, main: d.main, alt: d.alt) == "", "everything off: nothing is pushed")
        check(UltraProbe.pushedYAML(vdp: true, options: off, main: d.main, alt: d.alt) == VDPInfo.pushedYAML(enabled: true),
              "vehicle data on, options default: byte-identical to the pre-existing blocks")
        var accessoriesOnly = off
        accessoriesOnly.accessories = VDPCatalog.ids
        check(UltraProbe.pushedYAML(vdp: false, options: accessoriesOnly, main: d.main, alt: d.alt) == "",
              "accessories without the vehicle data setting push nothing")
        // The responder with no accessory answers configRequest with the same bytes.
        var a = VDPResponder(), b = VDPResponder(accessories: VDPInfo.accessories(enabled: []))
        a.streamUp(1, lane: "vdp-high"); b.streamUp(1, lane: "vdp-high")
        for name in ["config_request", "register_request", "write_request"] {
            check(a.onPhone(stream: 1, payload: fixture(name)).replies == b.onPhone(stream: 1, payload: fixture(name)).replies,
                  "\(name): replies are byte-identical with no accessory enabled")
        }
        let ctl = request("controlRequest", 5, .dict([pair(.int(2824), .dict([]))]))
        let refused = a.onPhone(stream: 1, payload: ctl)
        check(inner(refused.replies[0].message)["errors"] == .dict([pair(.int(2824), .int(VDP.statusUnsupported))])
                && inner(refused.replies[0].message)["values"] == nil && refused.records == [.other(lane: "vdp-high", command: "controlRequest")],
              "Navigation only: a control is refused as before")

        // Everything on: the document equals the fixture the adapter's tests parse.
        let full = ultraFullOptions()
        let fd = ultraDisplays(full)
        let y = UltraProbe.pushedYAML(vdp: true, options: full, main: fd.main, alt: fd.alt)
        let path = fixtureDir + "pushed_ultra_full.yaml"
        if ProcessInfo.processInfo.environment["OCBM_WRITE_FIXTURES"] == "1" {
            FileManager.default.createFile(atPath: path, contents: Data(y.utf8))
        }
        let file = FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
        check(file != nil && y == file, "everything on equals crates/…/fixtures_vdp/pushed_ultra_full.yaml")
        check(y.hasPrefix("data_streams:\n  relay:\n    - \(VDP.clientTypeHigh)\n    - \(VDP.clientType)\n  relay_unlisted_except:\n"
                          + "    - E9459FD0-BCAD-4C45-820F-1E72447EF2F2\n    - 75AD9926-4777-42B2-A7D8-823EBEECF7AA\n"
                          + "    - A6B27562-B43A-4F2D-B75F-82391E250194\n    - E3DC3EA6-E6C3-4B30-847C-B7ACFEBEA654\n"
                          + "    - BB493F61-A6B8-4769-8D74-80C23A9F71C4\n"
                          + "setup_features:\n  if_proposed:\n    - vehicleStateProtocol\n    - uiSync\ninfo_extensions:\n  vehicleStateProtocolInfo:\n"),
              "relay list, exception list (the SDK's types this app does not serve), tokens in authoring order")
        check(y.contains("\n  uiSyncInfo: {}\n  displayPanels:\n    - uid: \"Center\"\n")
                && y.hasSuffix("display_uuids:\n  main: \"Center\"\n  alt: \"Cluster\"\ntheme_asset:\n  identifier: \"44C9FA31EC\"\n  version: 985\n  sdk_version: \"19.0\"\n"),
              "uiSyncInfo, displayPanels, display_uuids, theme_asset")
        check(y.utf8.count < 48 * 1024, "the blocks add \(y.utf8.count) B to the pushed document")
        // Every lever on: the compact (flow-style) document the app pushes and the block-style
        // form of the same tree. The adapter's tests parse both into identical `/info` bytes
        // (info.rs `compact_and_block_pushed_documents_give_identical_info_bytes`).
        let allOn = ultraAllOnOptions()
        let ad = ultraDisplays(allOn)
        let compact = UltraProbe.pushedYAML(vdp: true, options: allOn, main: ad.main, alt: ad.alt)
        let block = UltraProbe.pushedYAML(vdp: true, options: allOn, main: ad.main, alt: ad.alt, flowWidth: 0)
        for (name, text) in [("pushed_ultra_all_on.yaml", compact), ("pushed_ultra_all_on_block.yaml", block)] {
            if ProcessInfo.processInfo.environment["OCBM_WRITE_FIXTURES"] == "1" {
                FileManager.default.createFile(atPath: fixtureDir + name, contents: Data(text.utf8))
            }
            let f = FileManager.default.contents(atPath: fixtureDir + name).map { String(decoding: $0, as: UTF8.self) }
            check(f != nil && text == f, "every lever on equals crates/…/fixtures_vdp/\(name)")
        }
        check(compact.utf8.count < block.utf8.count
                && compact.contains("\n                  - {iid: 258,type: 1157628163,format: 0,mutable: true,writable: true,oemWritable: false,priority: 1,supportsInvalid: true}\n")
                && compact.split(separator: "\n").allSatisfy { $0.utf8.count <= VDPTree.compactFlowWidth + 64 },
              "compact form: one flow line per characteristic / control, lines bounded")
        // Budget: the Ultra blocks with every lever on (hybrid engine = the largest tree) leave at
        // least 30 KiB of the SUBSCRIBE limit for the rest of the document (base settings ~3 KB,
        // OEM icon set).
        let hybridAllOn = UltraProbe.pushedYAML(vdp: true, options: allOn, main: ad.main, alt: ad.alt, engineTypes: ["gasoline", "electric"])
        check(hybridAllOn.utf8.count > compact.utf8.count && hybridAllOn.utf8.count <= 34 * 1024
                && OCBM.maxSubscribeYAML - hybridAllOn.utf8.count >= 30 * 1024,
              "every lever on, hybrid engine: \(hybridAllOn.utf8.count) B compact, limit \(OCBM.maxSubscribeYAML) B")
        check(compact.utf8.count <= 34 * 1024 && OCBM.maxSubscribeYAML - compact.utf8.count >= 30 * 1024,
              "every lever on: \(compact.utf8.count) B compact (block \(block.utf8.count) B), limit \(OCBM.maxSubscribeYAML) B")
        // Flow text corner cases: quoted keys/strings, empty containers, nested lists, reals.
        let ft = VDPTree.map([.init("a b", .string("q\"\\")), .init("e", .map([])), .init("l", .list([])),
                              .init("n", .list([.int(1), .map([.init("x", .real(-0.5))])])), .init("true", .bool(false))])
        check(ft.flowText == "{\"a b\": \"q\\\"\\\\\",e: {},l: [],n: [1,{x: -0.5}],\"true\": false}", "flowText: \(ft.flowText)")
        check(ft.yamlLines(key: "k", indent: 0, flowWidth: 20) == ["k:", "  \"a b\": \"q\\\"\\\\\"", "  e: {}", "  l: []", "  n: [1,{x: -0.5}]", "  \"true\": false"],
              "flowWidth: containers that fit go inline, the rest stay block")
        check(ft.yamlLines(key: "k", indent: 0) == ["k:", "  \"a b\": \"q\\\"\\\\\"", "  e: {}", "  l: []", "  n:", "    - 1", "    - x: -0.5", "  \"true\": false"],
              "flowWidth 0: block style as before")
        // With the vehicle data setting off the VDP client types join the exception list.
        var syncOnly = UltraProbeOptions()
        syncOnly.uiSync = true; syncOnly.uiSyncWithoutTheme = true
        let s2 = UltraProbe.pushedYAML(vdp: false, options: syncOnly, main: d.main, alt: d.alt)
        check(!s2.contains("  relay:\n") && s2.contains("    - \(VDP.clientType)\n") && s2.contains("    - \(VDP.clientTypeHigh)\n")
                && s2.contains("if_proposed:\n    - uiSync\ninfo_extensions:\n  uiSyncInfo: {}\n") && !s2.contains(VDP.infoKey),
              "uiSync probe alone: no relay list, no vehicleStateProtocolInfo")

        // The tree of an enabled accessory.
        let tree = VDPInfo.accessories(enabled: ["vehicleMotion", "audioSettings", "nowPlayingInformation", "environmentalConditions"])
        guard case .list(let accs) = tree, accs.count == 5, case .list(let services)? = accs[1]["services"],
              case .list(let cs)? = services[0]["characteristics"] else {
            check(false, "tree with four catalog accessories")
            return
        }
        check(accs[1]["iid"] == .int(768) && accs[1]["type"] == .int(0x0900_0001) && accs[1]["version"] == .string("1.0")
                && services[0]["type"] == .int(0x1A00_0009) && cs.count == 6, "VehicleMotion follows Navigation")
        check(cs[0] == .map([.init("iid", .int(770)), .init("type", .int(0x3000_0046)), .init("format", .int(3)), .init("mutable", .bool(true)),
                             .init("writable", .bool(false)), .init("oemWritable", .bool(true)), .init("priority", .int(1)),
                             .init("minimumValue", .int(0)), .init("maximumValue", .int(300)), .init("stepValue", .int(1)),
                             .init("units", .int(1032)), .init("initialValue", .int(0))]), "speedKmh: keys in order")
        check(cs[5]["iid"] == .int(775) && cs[5]["type"] == .int(0x3000_0021) && cs[5]["units"] == .int(1032)
                && cs[1]["units"] == .int(1033) && cs[2]["units"] == .int(1032) && cs[3]["units"] == .int(1033),
              "DisplayedSpeed: speed (0x30000021) added, every speed with its units")
        check(cs[2]["mutable"] == .bool(false) && cs[2]["initialValue"] == .int(300), "a constant is advertised mutable: false")
        let all = VDPInfo.accessories(enabled: VDPCatalog.ids).yamlLines(key: "a", indent: 0).joined(separator: "\n")
        check(all.contains("minimumValue: -50.0\n") && all.contains("stepValue: 0.5\n") && all.contains("initialValue: 15.0\n") && all.contains("units: 1082\n"),
              "float characteristics are emitted as reals with their unit")
        check(all.contains("disabled: false\n") && all.contains("controls:\n") && all.contains("sender: 0\n") && all.contains("hasResponse: true\n"),
              "volume carries disabled: false; the NowPlaying service carries its controls")
        if case .list(let np)? = accs[4]["services"], case .list(let ctrls)? = np[0]["controls"] {
            check(ctrls.count == 4 && ctrls[0] == .map([.init("iid", .int(2824)), .init("type", .int(0x0F00_0032)), .init("sender", .int(0)),
                                                        .init("hasResponse", .bool(true)), .init("priority", .int(1))]), "control entry: keys in order")
        } else {
            check(false, "NowPlaying controls present")
        }
    }

    section("Ultra D4/D5 — responder: config, register, read, write, control, update")
    do {
        let high: UInt32 = 41
        var r = VDPResponder(accessories: VDPInfo.accessories(enabled: VDPCatalog.ids))
        r.streamUp(high, lane: "vdp-high")
        _ = r.setHost(VDPCatalog.initialValues(enabled: VDPCatalog.ids))
        var m = inner(r.onPhone(stream: high, payload: request("configRequest", 1)).replies[0].message)
        check(m["command"] == s("configResponse") && m["values"]?["accessories"] == VDPInfo.accessories(enabled: VDPCatalog.ids).opack
                && m["values"]?["accessories"]?.arrayValue?.count == 17, "configResponse: Navigation + sixteen catalog accessories (gasoline engine)")
        // register "*": every characteristic; the catalog ones all have a value, Navigation's phone-owned ones do not.
        var out = r.onPhone(stream: high, payload: request("registerRequest", 2, s("*")))
        m = inner(out.replies[0].message)
        // The six notice characteristics have no value until a notice is posted.
        let catalogCount = VDPCatalog.advertised(VDPCatalog.ids).flatMap { $0.services.flatMap(\.characteristics) }.count - 6
        check(m["values"]?.dictValue?.count == catalogCount && m["errors"]?.dictValue?.count == 16 + 6
                && m["values"]?.dictValue?.contains(pair(.int(2050), .real(15))) == true
                && m["values"]?.dictValue?.contains(pair(.int(2564), s("OCBM"))) == true, "registerResponse: \(catalogCount) values (initial), 16 + 6 without")
        m = inner(r.onPhone(stream: high, payload: request("readRequest", 3, .array([.int(770), .int(2312), .int(258)]))).replies[0].message)
        check(m["values"] == .dict([pair(.int(770), .int(0)), pair(.int(2312), .real(21))]) && m["errors"] == .dict([pair(.int(258), .int(VDP.statusNoValue))]),
              "readResponse: values and −6727")
        // Car → phone update of a registered iid.
        out = r.setHost([770: .int(88), 2050: .real(-3.5)])
        check(out.replies.count == 1 && inner(out.replies[0].message) == .dict([pair(s("command"), s("updateNotify")),
                                                                               pair(s("values"), .dict([pair(.int(770), .int(88)), pair(.int(2050), .real(-3.5))]))]),
              "updateNotify carries the changed values")
        // Phone write: a shared iid is stored and confirmed with the phone's own bytes (f32 here);
        // a car-written iid is refused with the value the car holds.
        let write = phoneMessage(.dict([pair(s("command"), s("writeRequest")), pair(s("transactionID"), .int(4)),
                                        pair(s("values"), .dict([pair(.int(2312), .float(22.5)), pair(.int(2562), .int(31)), pair(.int(770), .int(5))]))]))
        out = r.onPhone(stream: high, payload: write)
        m = inner(out.replies[0].message)
        check(out.replies.count == 2 && m["command"] == s("writeResponse")
                && m["errors"] == .dict([pair(.int(2312), .int(0)), pair(.int(2562), .int(0)), pair(.int(770), .int(VDP.statusUnsupported))])
                && m["values"] == .dict([pair(.int(770), .int(88))]), "writeResponse: 0 for the shared iids, −6735 + current value for the car-written one")
        let echo = innerBytes(out.replies[1].message)
        check(inner(out.replies[1].message)["command"] == s("updateNotify") && find([0x35] + le(Float(22.5).bitPattern), in: echo) != nil
                && find([0x36] + le(Double(22.5).bitPattern), in: echo) == nil, "the confirming update echoes the phone's bytes (f32 stays f32)")
        var held: OPACKValue = .null
        if case .fragment(let f)? = r.cache[2562] { held = (try? f.decoded()) ?? .null }
        check(held == .int(31), "the written value is held as the phone encoded it")
        // Control: a declared one is answered {iid: null} and recorded with its parameters; another is refused.
        out = r.onPhone(stream: high, payload: request("controlRequest", 6, .dict([pair(.int(2825), .dict([pair(s("a"), .int(1))])), pair(.int(4000), .dict([]))])))
        m = inner(out.replies[0].message)
        check(m["command"] == s("controlResponse") && m["values"] == .dict([pair(.int(2825), .null)])
                && m["errors"] == .dict([pair(.int(4000), .int(VDP.statusUnsupported))]), "controlResponse: null for the declared control, −6735 for the other")
        if case .control(let lane, let calls)? = out.records.first {
            check(lane == "vdp-high" && calls.count == 1 && calls[0].iid == 2825 && calls[0].text == "{\"a\":1}"
                    && out.records[0].logLine == "vdp control lane=vdp-high NowPlayingInformation.NowPlaying.pause({\"a\":1})", "the control is recorded with its parameters")
        } else {
            check(false, "a control record is produced")
        }
        check(VDPResponder.thirdPartyControlPoints.count == 2, "the [3P]-only control points are listed")
        // Session end: a shared iid returns to the value this app set; a car-written one is kept.
        r.streamDown(high)
        check(r.cache[2562] == .int(50) && r.cache[2312] == .real(21) && r.cache[770] == .int(88) && r.cache[258] == nil, "stream down: shared values fall back to this app's")
    }

    section("Ultra gauges — engine accessory: off = byte-identical, tree per engine type")
    do {
        let gas = VDPCatalog.Engines.standard, ev = VDPCatalog.Engines(engineTypes: ["electric"])
        let hyb = VDPCatalog.Engines(engineTypes: ["gasoline", "electric"])
        check(VDPCatalog.Engines(engineTypes: []) == gas && VDPCatalog.Engines(engineTypes: ["diesel"]) == gas
                && VDPCatalog.Engines(engineTypes: ["cng"]).kind == "combustion" && ev.kind == "electric" && hyb.kind == "hybrid"
                && !ev.combustion && hyb.combustion && hyb.electric, "engine kind follows the profile engine types (none = gasoline)")
        func cfg(_ e: VDPCatalog.Engines) -> VDPCatalog.ClusterConfig { .init(panel: VDPCatalog.clusterDefaultPanel, zones: ["", ""], engines: e) }
        // Off: the engine type changes nothing.
        let base = ultraBaseAccessoryIDs + ["climate.full", "radio", "clusterContent"]
        check(VDPInfo.accessories(enabled: base, cluster: cfg(hyb)).opack.encoded() == VDPInfo.accessories(enabled: base).opack.encoded()
                && VDPInfo.accessories(enabled: ["vehicleMotion"], cluster: cfg(ev)) == VDPInfo.accessories(enabled: ["vehicleMotion"]),
              "engine off: tree bytes identical for every engine type")
        var o = ultraFullOptions(); o.accessories = base
        let od = ultraDisplays(o)
        check(UltraProbe.pushedYAML(vdp: true, options: o, main: od.main, alt: od.alt, engineTypes: ["electric"])
                == UltraProbe.pushedYAML(vdp: true, options: o, main: od.main, alt: od.alt), "engine off: pushed document identical")
        check(VDPCatalog.values(from: VehicleState(), enabled: base, engines: hyb) == VDPCatalog.values(from: VehicleState(), enabled: base),
              "engine off: no engine value")
        // On: accessories per type.
        func shape(_ e: VDPCatalog.Engines) -> [String] {
            VDPCatalog.advertised(["engine"], cluster: cfg(e)).map { "\($0.iid):\(String(format: "%08X", $0.type))" }
        }
        check(shape(gas) == ["4352:09000005", "4864:09000006", "5120:01100001"], "gasoline: InternalCombustionEngine, Fuel, UIControl")
        check(shape(ev) == ["1536:09000007", "4608:09000004", "5120:01100001"], "electric: HighVoltageBattery, ElectricEngine, UIControl")
        check(shape(hyb) == ["1536:09000007", "4352:09000005", "4608:09000004", "4864:09000006", "5120:01100001"], "hybrid: all five")
        check(VDPCatalog.advertised(["engine", "highVoltageBattery"], cluster: cfg(ev)).filter { $0.iid == 1536 }.count == 1,
              "HighVoltageBattery once when also toggled")
        // Tree bytes of the gasoline engine accessories.
        guard case .list(let t) = VDPInfo.accessories(enabled: ["engine"]), t.count == 4,
              case .list(let ice)? = t[1]["services"], case .list(let rpm)? = ice[0]["characteristics"],
              case .list(let ui)? = t[3]["services"], case .list(let scene)? = ui[0]["characteristics"], case .list(let gauge)? = ui[1]["characteristics"] else {
            check(false, "engine tree shape"); return
        }
        check(ice[0]["type"] == .int(0x1A00_000F) && ice[1]["type"] == .int(0x1A00_0010) && rpm.count == 4
                && rpm[0] == .map([.init("iid", .int(4354)), .init("type", .int(0x3000_0024)), .init("format", .int(3)), .init("mutable", .bool(true)),
                                   .init("writable", .bool(false)), .init("oemWritable", .bool(true)), .init("priority", .int(1)),
                                   .init("minimumValue", .int(0)), .init("maximumValue", .int(5000)), .init("stepValue", .int(1)),
                                   .init("units", .int(981)), .init("initialValue", .int(0))])
                && rpm[1]["initialValue"] == .int(5000) && rpm[1]["mutable"] == .bool(false) && rpm[2]["initialValue"] == .int(4500)
                && rpm[3]["type"] == .int(0x3000_0060) && rpm[3]["format"] == .int(1), "EngineRPM: rotationalSpeed bytes, max 5000, redline 4500, state")
        check(ui[0]["type"] == .int(0x1110_0001) && scene[0]["type"] == .int(0x4700_0001) && scene[0]["initialValue"] == .int(2)
                && ui[1]["type"] == .int(0x1110_0004) && gauge[0]["initialValue"] == .int(0) && gauge[1]["initialValue"] == .bool(true),
              "UIControl: uiSceneState 2 (DRIVE); emphasized 0 (rpm), secondary hidden")
        let hybUI = VDPCatalog.advertised(["engine"], cluster: cfg(hyb)).last!.services[1].characteristics
        let evUI = VDPCatalog.advertised(["engine"], cluster: cfg(ev)).last!.services[1].characteristics
        check(hybUI[0].initial == .int(0) && hybUI[1].initial == .bool(false) && evUI[0].initial == .int(1) && evUI[1].initial == .bool(true),
              "hybrid shows the secondary gauge; electric emphasizes power")
        // iid uniqueness with every toggle on, every engine type.
        for e in [gas, ev, hyb] {
            let a = VDPCatalog.advertised(VDPCatalog.ids, cluster: cfg(e))
            let iids = VDP.navigation.map(\.iid) + [VDP.accessoryIID] + VDP.services.map(\.iid) + a.map(\.iid)
                + a.flatMap { $0.services.map(\.iid) } + a.flatMap { $0.services.flatMap(\.characteristics).map(\.iid) }
                + a.flatMap { $0.services.flatMap(\.controls).map(\.iid) }
            check(Set(iids).count == iids.count && Set(a.map(\.type)).count == a.count, "every toggle on, \(e.kind): iids unique, one accessory per type")
        }
    }

    section("Ultra gauges — values, demo drive, rate-limited updates")
    do {
        check(DriveSimulator.gear(forKmh: 0) == 1 && DriveSimulator.gear(forKmh: 19.9) == 1 && DriveSimulator.gear(forKmh: 20) == 2
                && DriveSimulator.gear(forKmh: 120) == 6, "gear model")
        check(DriveSimulator.rpm(forKmh: 0, gear: 1) == 800 && DriveSimulator.rpm(forKmh: 10, gear: 1) == 2150
                && DriveSimulator.rpm(forKmh: 20, gear: 2) == 1300 && DriveSimulator.rpm(forKmh: 120, gear: 6) == 2180, "rpm model")
        let d0 = DriveSimulator.demo(second: 0), d18 = DriveSimulator.demo(second: 18), d40 = DriveSimulator.demo(second: 40), d50 = DriveSimulator.demo(second: 50)
        check(d0.kmh == 0 && d0.gear == .park && d0.rpm == 800 && d18.kmh == 60 && d18.gear == .drive && d18.position == 4
                && d40.kmh == 120 && d40.position == 6 && d50.powerKW < 0 && DriveSimulator.demo(second: 78) == d18 ? true : false,
              "demo: P idle, 60 km/h in 4th at 18 s, 120 km/h in 6th, regeneration braking, 60 s cycle")
        var vs = VehicleState()
        vs.speedKmh = 50
        let ids = ["vehicleMotion", "driveState", "engine"]
        var v = VDPCatalog.values(from: vs, enabled: ids)
        check(v[770] == .int(50) && v[771] == .int(31) && v[775] == .int(50) && v[1026] == .int(68) && v[1027] == .int(3)
                && v[VDPCatalog.rpmIID] == .int(2400) && v[VDPCatalog.rpmStateIID] == .int(0) && v[VDPCatalog.coolantIID] == .real(90)
                && v[VDPCatalog.fuelLevelIID] == .int(62) && v[VDPCatalog.fuelStateIID] == .int(0) && v[VDPCatalog.powerIID] == nil,
              "speed override: D3, rpm from the model, coolant and fuel defaults")
        vs.engineRpm = 4700; vs.fuelPercent = 4; vs.gear = .drive; vs.gearPosition = 2; vs.rangeKm = 80
        v = VDPCatalog.values(from: vs, enabled: ids)
        check(v[VDPCatalog.rpmIID] == .int(4700) && v[VDPCatalog.rpmStateIID] == .int(1) && v[VDPCatalog.fuelLevelIID] == .int(4)
                && v[VDPCatalog.fuelStateIID] == .int(2) && v[1027] == .int(2) && v[4871] == .int(80) && v[4873] == .bool(false),
              "rpm past redline → state 1; fuel 4 % critical; set position; fuel range shown")
        vs.enginePowerKW = -12.34
        v = VDPCatalog.values(from: vs, enabled: ids, engines: VDPCatalog.Engines(engineTypes: ["electric"]))
        check(v[VDPCatalog.powerIID] == .real(-12.3) && v[VDPCatalog.rpmIID] == nil && v[1538] == nil, "electric: power (0.1 kW), no rpm")
        // veh set
        let feeds = AccessoryFeedsService(runsTimer: false)
        check(feeds.set(field: "speed", value: "88") == nil && feeds.vehicleState().speedKmh == 88 && feeds.set(field: "speed", value: "400") != nil
                && feeds.set(field: "rpm", value: "3000") == nil && feeds.vehicleState().engineRpm == 3000
                && feeds.set(field: "fuel", value: "55") == nil && feeds.vehicleState().fuelPercent == 55 && feeds.set(field: "fuel", value: "101") != nil
                && feeds.set(field: "gear", value: "D4") == nil && feeds.vehicleState().gear == .drive && feeds.vehicleState().gearPosition == 4
                && feeds.set(field: "gear", value: "R2") != nil && feeds.set(field: "gear", value: "N") == nil && feeds.vehicleState().gear == .neutral
                && feeds.vehicleState().gearPosition == nil && feeds.set(field: "speed", value: "none") == nil && feeds.vehicleState().speedKmh == nil,
              "veh set speed|rpm|fuel|gear")
        // Demo drive through VDPService: one batch per changed second.
        struct Sent: Equatable { let stream: UInt32; let messages: [[UInt8]] }
        let sent = Mutex<[Sent]>([])
        let svc = VDPService()
        svc.schedulesFlush = false
        svc.attach { stream, messages in sent.withLock { $0.append(Sent(stream: stream, messages: messages)) } }
        svc.configure(accessories: ids)
        svc.streamOpened(stream: 41, clientType: VDP.clientTypeHigh)
        svc.handle(DSData(stream: 41, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("registerRequest", 1, s("*"))))
        svc.setDemoDrive(true, nowMs: 100_000)
        var n = sent.withLock { $0.count }
        for ms in stride(from: UInt64(100_000), to: 105_000, by: 250) { svc.vehicleChanged(VehicleState(), nowMs: ms) }
        let batches = sent.withLock { $0.count } - n
        check(svc.demoDrive && batches == 3, "demo: \(batches) updateNotify batches over 5 s at 4 Hz input (seconds 0, 1, 4 change)")
        check(svc.state.carValues[770] == .int(4) && svc.state.carValues[1026] == .int(68) && svc.state.carValues[1027] == .int(1)
                && svc.state.carValues[VDPCatalog.uiSceneStateIID] == .int(2), "demo second 4: 4 km/h, D1; uiSceneState DRIVE")
        let g = svc.gaugesJSON()
        check(JSONSerialization.isValidJSONObject(g) && g["demo"] as? Bool == true && g["engineKind"] as? String == "combustion", "gauges JSON")
        svc.setDemoDrive(false)
        n = sent.withLock { $0.count }
        svc.vehicleChanged(VehicleState(), nowMs: 106_000)
        check(!svc.demoDrive && sent.withLock { $0.count } == n, "demo off: no speed source, nothing new sent")
        svc.streamClosed(stream: 41)
        svc.configure(accessories: [])
    }

    section("Ultra D4 — values from the simulator state")
    do {
        var vs = VehicleState()
        check(VDPCatalog.values(from: vs, enabled: []).isEmpty, "nothing enabled: no value")
        var v = VDPCatalog.values(from: vs, enabled: ultraBaseAccessoryIDs)
        check(v == [1284: .int(0), 1544: .bool(true), 1796: .bool(true)], "empty state: target speed unavailable, both ranges hidden")
        vs.fix = GPSFix(latitude: 0, longitude: 0, speedMps: 27.78, time: Date())
        vs.gear = .drive
        vs.targetSpeedKmh = 110
        vs.batteryCurrentKWh = 6; vs.batteryMaxKWh = 80
        vs.rangeElectricKm = 40.4; vs.rangeKm = 402
        vs.outsideTemperatureC = -3.3
        v = VDPCatalog.values(from: vs, enabled: ultraBaseAccessoryIDs)
        check(v[770] == .int(100) && v[771] == .int(62), "speed: km/h and mph from the fix")
        check(v[1026] == .int(68) && v[1027] == .int(5), "gear drive → transmissionMode 'D', position 5 at 100 km/h")
        check(v[1282] == .int(110) && v[1283] == .int(68) && v[1284] == .int(3), "target speed, state active")
        check(v[1538] == .int(8) && v[1540] == .int(1), "battery 7.5 % → 8, state low")
        check(v[1542] == .int(40) && v[1543] == .int(25) && v[1544] == .bool(false), "electric range km / miles, shown")
        check(v[1794] == .int(402) && v[1795] == .int(250) && v[1796] == .bool(false), "total range km / miles")
        check(v[2050] == .real(-3.5), "outside temperature to the 0.5 step")
        vs.displayedBatteryPercent = 4; vs.targetSpeedState = 2; vs.gear = .park; vs.fix?.speedMps = 500
        v = VDPCatalog.values(from: vs, enabled: ["highVoltageBattery", "driverAssistance", "driveState", "vehicleMotion"])
        check(v[1538] == .int(4) && v[1540] == .int(2) && v[1284] == .int(2) && v[1026] == .int(80) && v[770] == .int(300) && v[2050] == nil,
              "displayed percent wins, critical state; explicit target state; park; speed clamped; disabled accessory gives nothing")
        // The simulator's new fields.
        let feeds = AccessoryFeedsService(runsTimer: false)
        check(feeds.set(field: "gear", value: "reverse") == nil && feeds.vehicleState().gear == .reverse
                && feeds.set(field: "gear", value: "sideways") != nil && feeds.set(field: "gear", value: "none") == nil && feeds.vehicleState().gear == nil, "veh set gear")
        check(feeds.set(field: "targetSpeedKmh", value: "90") == nil && feeds.vehicleState().targetSpeedKmh == 90
                && feeds.set(field: "targetSpeedState", value: "9") != nil && feeds.set(field: "targetSpeedState", value: "1") == nil
                && feeds.vehicleState().targetSpeedState == 1, "veh set targetSpeedKmh / targetSpeedState")
    }

    section("Ultra D4/D5 — VDPService: toggles, set vdp, simulator updates (rate-limited), controls")
    do {
        struct Sent: Equatable { let stream: UInt32; let messages: [[UInt8]] }
        let sent = Mutex<[Sent]>([])
        let svc = VDPService()
        svc.schedulesFlush = false
        svc.attach { stream, messages in sent.withLock { $0.append(Sent(stream: stream, messages: messages)) } }
        func set(_ line: String) -> String { svc.setCommand(line: line, tokens: line.split(separator: " ").map(String.init)) }
        // Disabled by default.
        check(svc.enabledAccessories.isEmpty && svc.state.carValues == VDP.defaultCarValues, "no accessory enabled by default")
        check(set("set vdp 770 50").contains("not enabled") && set("set vdp 770 50").contains(#""ok":false"#), "a catalog iid of a disabled accessory is refused")
        svc.configure(accessories: ["audioSettings", "vehicleMotion", "bogus", "nowPlayingInformation", "environmentalConditions", "driveState"])
        check(svc.enabledAccessories == ["vehicleMotion", "driveState", "environmentalConditions", "audioSettings", "nowPlayingInformation"],
              "configure: catalog order, unknown id dropped")
        check(svc.state.carValues[770] == .int(0) && svc.state.carValues[2562] == .int(50) && svc.state.carValues[264] == .bool(true)
                && svc.state.accessories.count == 5, "initial values are provided; Navigation's stay")
        // set vdp on catalog iids, no stream.
        check(set("set vdp 2562 77").contains(#""sent":false"#) && svc.state.carValues[2562] == .int(77), "set vdp <shared iid>: stored")
        check(set("set vdp 2050 12.5").contains(#""text":"12.5""#) && set("set vdp 2050 99").contains(#""ok":false"#), "set vdp <float iid>: value, range")
        check(set("set vdp 1026 R").contains(#""text":"82 (R)""#), "set vdp <enum iid> by name")
        check(set("set vdp 2306 true").contains("not enabled"), "climate is not enabled")
        // Stream + register everything.
        svc.streamOpened(stream: 41, clientType: VDP.clientTypeHigh)
        svc.handle(DSData(stream: 41, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("registerRequest", 1, s("*"))))
        var m = inner(sent.withLock { $0.last?.messages.first ?? [] })
        check(m["values"]?.dictValue?.contains(pair(.int(2562), .int(77))) == true && m["values"]?.dictValue?.contains(pair(.int(1026), .int(82))) == true,
              "registerResponse serves the values set before the stream")
        check(set("set vdp 770 42").contains(#""sent":true"#)
                && inner(sent.withLock { $0.last?.messages.first ?? [] })["values"] == .dict([pair(.int(770), .int(42))]), "set vdp with a stream: updateNotify at once")
        // Simulator changes: first batch at once, the next within the interval waits, coalesced.
        var vs = VehicleState()
        vs.fix = GPSFix(latitude: 0, longitude: 0, speedMps: 10, time: Date())
        vs.gear = .drive
        var n = sent.withLock { $0.count }
        svc.vehicleChanged(vs, nowMs: 10_000)
        check(sent.withLock { $0.count } == n + 1
                && inner(sent.withLock { $0.last?.messages.first ?? [] })["values"] == .dict([pair(.int(770), .int(36)), pair(.int(771), .int(22)), pair(.int(775), .int(36)),
                                                                                       pair(.int(1026), .int(68)), pair(.int(1027), .int(2))]),
              "simulator change: one updateNotify with the changed values (speed, gear D2)")
        n = sent.withLock { $0.count }
        vs.fix?.speedMps = 20
        svc.vehicleChanged(vs, nowMs: 10_050)
        vs.fix?.speedMps = 30
        svc.vehicleChanged(vs, nowMs: 10_100)
        check(sent.withLock { $0.count } == n && svc.state.carValues[770] == .int(36), "within \(VDPService.vehicleMinIntervalMs) ms: held back")
        svc.flushVehicle(nowMs: 10_200)
        check(sent.withLock { $0.count } == n + 1
                && inner(sent.withLock { $0.last?.messages.first ?? [] })["values"] == .dict([pair(.int(770), .int(108)), pair(.int(771), .int(67)), pair(.int(775), .int(108)), pair(.int(1027), .int(5))]),
              "then one batch with the latest value only")
        svc.flushVehicle(nowMs: 10_300)
        svc.vehicleChanged(vs, nowMs: 20_000)
        check(sent.withLock { $0.count } == n + 1, "nothing pending / unchanged state: nothing sent")
        // A value set by hand stays until the simulator changes that field.
        _ = set("set vdp 1026 P")
        n = sent.withLock { $0.count }
        vs.outsideTemperatureC = 4
        svc.vehicleChanged(vs, nowMs: 30_000)
        check(svc.state.carValues[1026] == .int(80) && svc.state.carValues[2050] == .real(4) && sent.withLock { $0.count } == n + 1,
              "a hand-set value is not overwritten by an unrelated simulator change")
        // The phone writes a shared value: confirmed, and it becomes the provided value.
        svc.handle(DSData(stream: 41, kind: DSData.kindAsyn, type: DSData.typeComm,
                          payload: request("writeRequest", 7, .dict([pair(.int(2562), .int(12)), pair(.int(2565), .bool(true))]))))
        let run = sent.withLock { $0.last }
        check(run?.messages.count == 2 && inner(run?.messages[1] ?? [])["values"] == .dict([pair(.int(2562), .int(12)), pair(.int(2565), .bool(true))])
                && svc.state.carValues[2562] == .int(12) && svc.state.carValues[2565] == .bool(true) && svc.state.phoneWrites[2562]?.text == "12",
              "phone write of shared values: writeResponse + echo; get vdp shows the new value")
        // A play control: answered, recorded, and playbackState follows with an updateNotify.
        svc.handle(DSData(stream: 41, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("controlRequest", 8, .dict([pair(.int(2824), .dict([]))]))))
        let ctl = sent.withLock { $0.last }
        check(ctl?.messages.count == 2 && inner(ctl?.messages[0] ?? [])["values"] == .dict([pair(.int(2824), .null)])
                && inner(ctl?.messages[1] ?? [])["values"] == .dict([pair(.int(Int64(VDPCatalog.playbackStateIID)), .int(1))])
                && svc.state.carValues[VDPCatalog.playbackStateIID] == .int(1) && svc.state.controlCalls[2824]?.count == 1,
              "play: controlResponse, then playbackState 1 as updateNotify")
        let snap = svc.json()
        let accs = snap["accessories"] as? [[String: Any]]
        check(JSONSerialization.isValidJSONObject(snap) && accs?.count == 13 && accs?.filter { $0["enabled"] as? Bool == true }.count == 5
                && accs?.first?["type"] as? String == "09000001" && accs?.first?["source"] as? String == "3P"
                && ((snap["controls"] as? [[String: Any]])?.first?["name"] as? String) == "NowPlayingInformation.NowPlaying.play",
              "get vdp: accessories (id, type, enabled) and controls")
        // A toggle change with a stream up waits for the stream to close.
        svc.configure(accessories: ["climate"])
        check(svc.enabledAccessories.count == 5, "configure with a stream up: deferred")
        svc.streamClosed(stream: 41)
        check(svc.enabledAccessories == ["climate"] && svc.state.carValues[770] == nil && svc.state.carValues[2306] == .bool(true)
                && svc.state.carValues[264] == .bool(true), "applied when the last stream closes: old values dropped, new initial values provided")
        check(svc.resetValues() == false && svc.state.carValues[2322] == .int(3), "reset restores the enabled accessories' initial values")
        svc.configure(accessories: [])
        check(svc.state.carValues == VDP.defaultCarValues && svc.enabledAccessories.isEmpty, "all off: back to the Navigation values")
        svc.detach()
    }

    runClimateRadioTests()
    runClusterContentTests()

    section("Ultra D6 — displayPanels")
    do {
        func panels(_ t: VDPTree) -> [VDPTree] { if case .list(let p) = t { return p } else { return [] } }
        let plain = UltraProbeOptions()
        let d = ultraDisplays(plain)
        check(d.main == UltraDisplay(uuid: UltraProbe.mainDisplayUUID, widthPixels: 1920, heightPixels: 720, widthMm: 300, heightMm: 120)
                && d.alt == UltraDisplay(uuid: UltraProbe.altDisplayUUID, widthPixels: 800, heightPixels: 480), "displays as the adapter declares them (physical 0 when not stated)")
        var p = panels(UltraProbe.displayPanels(main: d.main, alt: d.alt, theme: nil, plugins: false))
        check(p.count == 2 && p[0] == .map([
            .init("uid", .string("\(UltraProbe.mainDisplayUUID)-panel")), .init("widthPixels", .int(1920)), .init("heightPixels", .int(720)),
            .init("widthPhysical", .int(300)), .init("heightPhysical", .int(120)), .init("properties", .list([])),
            .init("initialVideoStreams", .list([.map([.init("uuid", .string(UltraProbe.mainDisplayUUID)), .init("originXPixels", .int(0)),
                                                      .init("originYPixels", .int(0)), .init("zIndex", .int(0))])])),
        ]), "main panel: keys in order, its stream")
        check(p[1]["uid"] == .string("\(UltraProbe.altDisplayUUID)-panel") && p[1]["properties"] == .list([.string("showsInstruments")])
                && p[1]["displayPlugins"] == nil, "cluster panel: showsInstruments, no plug-in")
        p = panels(UltraProbe.displayPanels(main: d.main, alt: d.alt, theme: nil, plugins: true))
        check(p.count == 3 && p[1]["displayPlugins"] == nil && p[2]["uid"] == .string("\(UltraProbe.virtualClusterUID)-panel")
                && p[2]["widthPixels"] == .int(800) && p[2]["initialVideoStreams"] == .list([])
                && p[2]["displayPlugins"] == .list([.map([.init("uid", .string("\(UltraProbe.virtualClusterUID)-plugin")), .init("videoStreams", .list([]))])]),
              "plug-ins without theme ids: a third panel without a stream carries the plug-in")
        p = panels(UltraProbe.displayPanels(main: d.main, alt: nil, theme: nil, plugins: true))
        check(p.count == 2 && p[1]["widthPixels"] == .int(1920) && p[1]["displayPlugins"] != nil, "no cluster display: the plug-in panel takes the main size")
        let themed = ultraFullOptions()
        let td = ultraDisplays(themed)
        check(td.main.uuid == "Center" && td.alt?.uuid == "Cluster", "theme ids name the displays")
        p = panels(UltraProbe.displayPanels(main: td.main, alt: td.alt, theme: themed.themeDisplays, plugins: true))
        check(p.count == 2 && p[0]["uid"] == .string("Center") && p[1]["uid"] == .string("Cluster")
                && p[1]["displayPlugins"] == .list([.map([.init("uid", .string("Cluster")), .init("videoStreams", .list([.string("Cluster")]))])]),
              "theme ids + plug-ins: the cluster panel carries the plug-in with its stream")
        p = panels(UltraProbe.displayPanels(main: td.main, alt: td.alt, theme: themed.themeDisplays, plugins: false))
        check(p.count == 2 && p[1]["displayPlugins"] == nil, "plug-ins off: none")
        var only = UltraProbeOptions()
        only.displayPanels = true
        let y = UltraProbe.pushedYAML(vdp: false, options: only, main: d.main, alt: d.alt)
        check(y.hasPrefix("info_extensions:\n  displayPanels:\n    - uid: \"\(UltraProbe.mainDisplayUUID)-panel\"\n      widthPixels: 1920\n")
                && y.contains("      properties: []\n      initialVideoStreams:\n        - uuid: \"\(UltraProbe.mainDisplayUUID)\"\n          originXPixels: 0\n")
                && !y.contains("data_streams") && !y.contains("display_uuids"), "displayPanels alone: only the /info extension")
    }

    section("Ultra — cluster display identifier + cluster knob (showsInstrumentsIdentifier)")
    do {
        func panels(_ t: VDPTree) -> [VDPTree] { if case .list(let p) = t { return p } else { return [] } }
        let d = ultraDisplays(UltraProbeOptions())
        // Default (off): no key on any panel, nothing in the pushed document.
        let offPanels = panels(UltraProbe.displayPanels(main: d.main, alt: d.alt, theme: nil, plugins: true, clusterIdentifier: "off"))
        check(offPanels.allSatisfy { $0["showsInstrumentsIdentifier"] == nil }, "off: no showsInstrumentsIdentifier on any panel")
        // panel: the key is on the cluster (instruments) panel ONLY, value = that panel's own uid.
        let pp = panels(UltraProbe.displayPanels(main: d.main, alt: d.alt, theme: nil, plugins: false, clusterIdentifier: "panel"))
        check(pp.count == 2 && pp[0]["showsInstrumentsIdentifier"] == nil
                && pp[1]["showsInstrumentsIdentifier"] == .string("\(UltraProbe.altDisplayUUID)-panel"),
              "panel: showsInstrumentsIdentifier on the cluster panel only, = its uid")
        // panel, themed + plug-ins: value tracks the themed cluster uid.
        let themed = ultraFullOptions()
        let td = ultraDisplays(themed)
        let tp = panels(UltraProbe.displayPanels(main: td.main, alt: td.alt, theme: themed.themeDisplays, plugins: true, clusterIdentifier: "panel"))
        check(tp[1]["showsInstrumentsIdentifier"] == .string("Cluster"), "panel themed: value = the themed cluster uid")

        // Full options with each lever off = byte-identical to the pre-change document.
        var base = ultraFullOptions()
        base.clusterIdentifier = "off"; base.clusterKnob = false
        let baseYAML = UltraProbe.pushedYAML(vdp: true, options: base, main: td.main, alt: td.alt)
        check(!baseYAML.contains("showsInstrumentsIdentifier") && !baseYAML.contains("cluster_knob"),
              "levers off: neither key appears in the pushed document")

        // info: a top-level info_extensions scalar = the cluster display uuid; no panel key.
        var infoOpt = base; infoOpt.clusterIdentifier = "info"
        let infoYAML = UltraProbe.pushedYAML(vdp: true, options: infoOpt, main: td.main, alt: td.alt)
        check(infoYAML.contains("\n  showsInstrumentsIdentifier: \"Cluster\"\n"), "info: top-level /info string = the cluster uuid")
        let ip = panels(UltraProbe.displayPanels(main: td.main, alt: td.alt, theme: themed.themeDisplays, plugins: true, clusterIdentifier: "info"))
        check(ip.allSatisfy { $0["showsInstrumentsIdentifier"] == nil }, "info: nothing added to the panels")
        // info with no cluster: nothing to name, so no key.
        let noAlt = UltraProbe.pushedYAML(vdp: false, options: { var o = UltraProbeOptions(); o.clusterIdentifier = "info"; return o }(),
                                          main: d.main, alt: nil)
        check(!noAlt.contains("showsInstrumentsIdentifier"), "info without a cluster: no key")

        // clusterknob: a top-level cluster_knob flag, independent of the identifier probe.
        var knobOpt = UltraProbeOptions(); knobOpt.clusterKnob = true
        check(UltraProbe.pushedYAML(vdp: false, options: knobOpt, main: d.main, alt: d.alt).contains("cluster_knob: true\n"),
              "clusterknob: pushes cluster_knob: true")
        check(!UltraProbe.pushedYAML(vdp: false, options: UltraProbeOptions(), main: d.main, alt: d.alt).contains("cluster_knob"),
              "clusterknob off: absent")

        // Lever parsing + round-trip.
        check(UltraProbeOptions.clusterIdentifierModes == ["off", "panel", "info"], "the three placements")
        let full = ultraFullOptions()
        var f = full; f.clusterIdentifier = "info"; f.clusterKnob = true
        let data = (try? JSONEncoder().encode(f)) ?? Data()
        check((try? JSONDecoder().decode(UltraProbeOptions.self, from: data)) == f, "clusterIdentifier/clusterKnob survive a round trip")
        check((try? JSONDecoder().decode(UltraProbeOptions.self, from: Data(#"{"clusterIdentifier":"bogus"}"#.utf8)))?.clusterIdentifier == "off",
              "an unknown placement decodes to off")
    }

    section("Ultra D7/D8 — options, uiSync gate, SETUP token, theme ids, stream log")
    do {
        let off = UltraProbeOptions()
        check(off.accessories.isEmpty && !off.displayPanels && !off.displayPlugins && !off.uiSync && !off.uiSyncActive
                && off.themeDisplays == nil && off.themeAsset == nil && off.themeAssetText == "", "defaults: everything off / empty")
        let full = ultraFullOptions()
        let data = (try? JSONEncoder().encode(full)) ?? Data()
        check((try? JSONDecoder().decode(UltraProbeOptions.self, from: data)) == full, "options survive an encode/decode round trip")
        check((try? JSONDecoder().decode(UltraProbeOptions.self, from: Data("{}".utf8))) == off
                && (try? JSONDecoder().decode(UltraProbeOptions.self, from: Data(#"{"uiSync":true}"#.utf8)))?.uiSync == true, "a missing key keeps its default")
        check(VehicleConfig().ultraProbe == off, "VehicleConfig carries the default options")
        var cfg = VehicleConfig()
        cfg.ultraProbe = full
        check((try? JSONDecoder().decode(VehicleConfig.self, from: (try? JSONEncoder().encode(cfg)) ?? Data())) == cfg, "VehicleConfig round trip with options")
        // Theme ids.
        var o = UltraProbeOptions()
        o.themeMainDisplayID = "Center"
        check(o.themeDisplays == nil, "one theme display id is no theme")
        o.themeClusterDisplayID = "Center"
        check(o.themeDisplays == nil, "equal ids are refused")
        o.themeClusterDisplayID = "Cluster 1"
        check(o.themeDisplays == nil && !UltraProbeOptions.isDisplayID("") && !UltraProbeOptions.isDisplayID(String(repeating: "a", count: 65))
                && UltraProbeOptions.isDisplayID("A-b_c.9"), "display id rule = the adapter's")
        o.themeClusterDisplayID = "Cluster"
        check(o.themeDisplays == .init(main: "Center", cluster: "Cluster"), "two valid ids = theme set")
        // Theme asset.
        check(o.setThemeAsset("44C9FA31EC:985:19.0") && o.themeAsset == .init(identifier: "44C9FA31EC", version: 985, sdkVersion: "19.0")
                && o.themeAssetText == "44C9FA31EC:985:19.0", "theme asset id:version:sdk")
        check(o.setThemeAsset("ABC:7") && o.themeAsset == .init(identifier: "ABC", version: 7, sdkVersion: nil), "sdk version is optional")
        check(!o.setThemeAsset("ABC") && !o.setThemeAsset("A B:1") && !o.setThemeAsset("ABC:x") && !o.setThemeAsset("ABC:2147483648") && !o.setThemeAsset("a:1:2:3")
                && o.themeAssetIdentifier == "ABC", "a malformed theme asset is refused and changes nothing")
        check(o.setThemeAsset("none") && o.themeAsset == nil, "none clears it")
        // uiSync gate: the toggle AND (theme ids OR the override).
        var g = UltraProbeOptions()
        g.uiSync = true
        check(!g.uiSyncActive, "uiSync without theme ids is not in force")
        g.uiSyncWithoutTheme = true
        check(g.uiSyncActive, "the override puts it in force")
        g.uiSyncWithoutTheme = false; g.themeMainDisplayID = "Center"; g.themeClusterDisplayID = "Cluster"
        check(g.uiSyncActive, "theme ids put it in force")
        g.uiSync = false
        check(!g.uiSyncActive, "toggle off: not in force")
        let d = ultraDisplays(g)
        check(UltraProbe.pushedYAML(vdp: false, options: g, main: d.main, alt: d.alt) == "display_uuids:\n  main: \"Center\"\n  alt: \"Cluster\"\n",
              "theme ids alone push only display_uuids")
        // SETUP: uiSync is answered only when proposed and in force; position after vehicleStateProtocol.
        var on = VehicleConfig(), plain = VehicleConfig()
        on.enablesHEVC = true; plain.enablesHEVC = true
        on.ultraProbeVehicleState = true
        on.ultraProbe = ultraFullOptions()
        let proposed = ["hevc", "vehicleStateProtocol", "uiSync", "videoPlayback"]
        check(plain.enabledFeatures(proposed: proposed) == ["hevc"], "default: nothing extra is answered")
        check(on.enabledFeatures(proposed: proposed) == ["hevc", "vehicleStateProtocol", "uiSync"], "in force + proposed: answered, after vehicleStateProtocol")
        check(on.enabledFeatures(proposed: ["hevc"]) == ["hevc"] && on.enabledFeatures(proposed: nil) == ["hevc"], "not proposed: not answered")
        var gated = on
        gated.ultraProbe.themeClusterDisplayID = ""
        check(gated.enabledFeatures(proposed: proposed) == ["hevc", "vehicleStateProtocol"], "toggle on but not in force (no theme ids): not answered")
        let legacy = AirPlaySetupSession.authorPhase1(local: AirPlaySetupSession.toBinary(["enabledFeatures": ["hevc"], "timingPort": 1]), config: plain, proposed: proposed)
        var optionsOnly = plain
        optionsOnly.ultraProbe.accessories = VDPCatalog.ids; optionsOnly.ultraProbe.displayPanels = true; optionsOnly.ultraProbe.uiSync = true
        check(AirPlaySetupSession.authorPhase1(local: AirPlaySetupSession.toBinary(["enabledFeatures": ["hevc"], "timingPort": 1]), config: optionsOnly, proposed: proposed) == legacy,
              "SETUP answer bytes are unchanged by options that are not in force")
        // Client type names and the log-only stream path.
        check(UltraProbe.clientTypeName(VDP.clientType.lowercased()) == "VehicleDataProtocol" && UltraProbe.clientTypeName("75AD9926-4777-42B2-A7D8-823EBEECF7AA") == "LogTransfer"
                && UltraProbe.clientTypeName(UltraProbe.uiSyncClientType3P) == "uiSync [3P]" && UltraProbe.clientTypeName("11111111-2222-4333-8444-555555555555") == "unknown",
              "client type names")
        var log = UltraProbeStreamLog()
        check(log.opened(stream: 9, clientType: "11111111-2222-4333-8444-555555555555")
                == "ultra probe: stream 9 clientTypeUUID=11111111-2222-4333-8444-555555555555 (unknown) — relayed by the adapter, no protocol of this app owns it: logged, not answered",
              "open line carries the clientTypeUUID")
        check(log.data(DSData(stream: 9, kind: DSData.kindAsyn, type: DSData.typeComm, messageID: 3, payload: [0xE1, 0x41, 0x61, 0x08]))
                == "ultra probe: stream 9 (unknown) message 1: kind=asyn type=comm id=3 status=0 4 B e1416108", "message line: envelope fields, size and hex")
        check(log.data(DSData(stream: 10, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1])) == nil, "a stream not opened here is not logged")
        let long = log.data(DSData(stream: 9, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [UInt8](repeating: 0xAB, count: 100)))
        check(long?.hasSuffix(String(repeating: "ab", count: 64) + "…") == true && long?.contains(" 100 B ") == true, "a long message is cut at 64 bytes")
        // Every message is logged up to `linesPerSecond` per stream per second; the rest are counted.
        var rate = UltraProbeStreamLog()
        _ = rate.opened(stream: 9, clientType: "11111111-2222-4333-8444-555555555555")
        let m = DSData(stream: 9, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1])
        let burst = (0..<(UltraProbeStreamLog.linesPerSecond + 5)).map { rate.data(m, now: 100.0 + Double($0) * 0.001) }
        check(burst.prefix(UltraProbeStreamLog.linesPerSecond).allSatisfy { $0 != nil } && burst.suffix(5).allSatisfy { $0 == nil },
              "\(UltraProbeStreamLog.linesPerSecond) lines per second, then counted")
        let next = rate.data(m, now: 101.5)
        check(next?.contains("message \(UltraProbeStreamLog.linesPerSecond + 6): ") == true && next?.hasSuffix(" (5 earlier not logged)") == true,
              "the next second logs again and carries the count")
        check(rate.closed(stream: 9) == "ultra probe: stream 9 (unknown) closed after \(UltraProbeStreamLog.linesPerSecond + 6) messages (5 not logged)"
                && rate.closed(stream: 9) == nil, "the close line has the counts")
        for i in 0..<40 { check(log.data(DSData(stream: 9, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1]), now: 1e9 + Double(i)) != nil, "one per second: every message logged") }
        check(log.closed(stream: 9) == "ultra probe: stream 9 (unknown) closed after 42 messages", "close line without skips")
    }

    section("fileTransfer option — pushed blocks, SETUP token, store")
    do {
        let d = (main: UltraDisplay(uuid: UltraProbe.mainDisplayUUID, widthPixels: 1920, heightPixels: 1080, widthMm: 0, heightMm: 0), alt: UltraDisplay?.none)
        var o = UltraProbeOptions()
        check(!o.fileTransfer && (try? JSONDecoder().decode(UltraProbeOptions.self, from: Data(#"{"uiSync":true}"#.utf8)))?.fileTransfer == false,
              "default off; a stored value without the key stays off")
        o.fileTransfer = true
        check((try? JSONDecoder().decode(UltraProbeOptions.self, from: (try? JSONEncoder().encode(o)) ?? Data())) == o, "round trip")
        let y = UltraProbe.pushedYAML(vdp: false, options: o, main: d.main, alt: d.alt)
        let except = UltraProbe.knownClientTypes.map { "    - \($0.uuid)\n" }.joined()
        check(y == "data_streams:\n  relay_unlisted_except:\n" + except
                + "setup_features:\n  if_proposed:\n    - fileTransfer\ninfo_extensions:\n  fileTransferInfo: {}\n",
              "option alone: exception list, token, empty fileTransferInfo")
        var both = o
        both.uiSync = true; both.uiSyncWithoutTheme = true
        let y2 = UltraProbe.pushedYAML(vdp: true, options: both, main: d.main, alt: d.alt)
        check(y2.contains("if_proposed:\n    - vehicleStateProtocol\n    - uiSync\n    - fileTransfer\ninfo_extensions:\n")
                && y2.contains("\n  uiSyncInfo: {}\n  fileTransferInfo: {}\n"), "with the other probes: token and key after uiSync")
        // SETUP: answered only when proposed and on; after uiSync.
        var on = VehicleConfig(), plain = VehicleConfig()
        on.enablesHEVC = true; plain.enablesHEVC = true
        on.ultraProbe = both
        on.ultraProbeVehicleState = true
        // The 2026-12-09 proposal order (iOS 27.3, wireless).
        let proposed = ["hevc", "fileTransfer", "uiSync", "vehicleStateProtocol", "logTransfer"]
        check(on.enabledFeatures(proposed: proposed) == ["hevc", "vehicleStateProtocol", "uiSync", "fileTransfer"], "on + proposed: answered, after uiSync")
        check(on.enabledFeatures(proposed: ["hevc"]) == ["hevc"] && on.enabledFeatures(proposed: nil) == ["hevc"], "not proposed: not answered")
        check(plain.enabledFeatures(proposed: proposed) == ["hevc"], "off: not answered")
        // The box's local answer echoes the pushed tokens too (recorded 2026-12-09: host list carried
        // "fileTransfer" twice); the authored list carries each token once, in the box's order.
        let boxLocal = AirPlaySetupSession.toBinary(
            ["enabledFeatures": ["hevc", "vehicleStateProtocol", "uiSync", "fileTransfer", "iAPChannel", "sessionManagement"],
             "timingPort": 1])
        let authoredFT = AirPlaySetupSession.authorPhase1(local: boxLocal, config: on, proposed: proposed)
        check((AirPlaySetupSession.parseDict(authoredFT)?["enabledFeatures"] as? [String])
                == ["hevc", "vehicleStateProtocol", "uiSync", "fileTransfer", "iAPChannel", "sessionManagement"],
              "SETUP answer: each token once, order preserved")
        check(AirPlaySetupSession.oracleDiff(authored: authoredFT, local: boxLocal).isEmpty, "oracle clean")

        // Store: one directory per link, every message as received, an index, XML for a bplist.
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("carlink-filestore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = PhoneFileStore(base: base, now: { Date(timeIntervalSince1970: 0) })
        let ct = "11111111-2222-4333-8444-555555555555"
        check(store.directory == nil && store.data(DSData(stream: 4, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1])) == nil
                && !FileManager.default.fileExists(atPath: base.path), "nothing is written before a stream opens")
        let dirName = PhoneFileStore.directoryName(Date(timeIntervalSince1970: 0))
        check(dirName.hasPrefix("phone-") && dirName.count == "phone-yyyyMMdd-HHmmss".count, "directory name phone-<time>")
        let dir = base.appendingPathComponent(dirName, isDirectory: true)
        check(store.opened(stream: 4, clientType: ct.lowercased()) == "file transfer store: stream 4 clientTypeUUID=\(ct) → \(dir.path)"
                && store.directory == dir, "open line names the directory")
        let raw: [UInt8] = [0xE1, 0x41, 0x61, 0x08]
        check(store.data(DSData(stream: 4, kind: DSData.kindAsyn, type: DSData.typeComm, messageID: 7, payload: raw))
                == "file transfer store: stream 4 message 1: kind=asyn type=comm id=7 4 B → stream4-\(ct)/000001-asyn-comm.bin", "message line")
        store.flush()
        check((try? Data(contentsOf: dir.appendingPathComponent("stream4-\(ct)/000001-asyn-comm.bin"))) == Data(raw), "payload bytes stored unchanged")
        let bplist = (try? PropertyListSerialization.data(fromPropertyList: ["chunkIndex": 2, "data": Data([9, 8, 7])] as [String: Any], format: .binary, options: 0)) ?? Data()
        let line2 = store.data(DSData(stream: 4, kind: DSData.kindSync, type: [0x63, 0x2F, 0x00, 0x6D], messageID: 8, status: 5, payload: [UInt8](bplist)))
        check(line2 == "file transfer store: stream 4 message 2: kind=sync type=c__m id=8 \(bplist.count) B → stream4-\(ct)/000002-sync-c__m.bin (+ .plist.xml)",
              "a binary property list is also written as XML; a 4CC is made file-name safe")
        store.flush()
        let xml = (try? Data(contentsOf: dir.appendingPathComponent("stream4-\(ct)/000002-sync-c__m.plist.xml"))) ?? Data()
        check(((try? PropertyListSerialization.propertyList(from: xml, format: nil)) as? [String: Any])?["chunkIndex"] as? Int == 2, "the XML decodes to the same dictionary")
        check(store.data(DSData(stream: 5, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1])) == nil, "a stream not opened here is not stored")
        for _ in 0..<20 { _ = store.data(DSData(stream: 4, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1, 2])) }
        check(store.data(DSData(stream: 4, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1, 2])) == nil, "16 lines per stream")
        check(store.closed(stream: 4) == "file transfer store: stream 4 clientTypeUUID=\(ct) closed: 23 messages, \(4 + bplist.count + 42) B in \(dir.path)"
                && store.closed(stream: 4) == nil, "close line: counts")
        store.flush()
        let index = (try? String(contentsOf: dir.appendingPathComponent("index.tsv"), encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        check(index.count == 25 && index.first == "open\t4\t\(ct)"
                && index[1] == "1\t4\t\(ct)\tasyn\tcomm\t7\t0\t4\tstream4-\(ct)/000001-asyn-comm.bin"
                && index[2] == "2\t4\t\(ct)\tsync\tc__m\t8\t5\t\(bplist.count)\tstream4-\(ct)/000002-sync-c__m.bin"
                && index.last == "close\t4\t\(ct)\t23\t\(4 + bplist.count + 42)", "index.tsv: open, one line per message, close")
        check((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("stream4-\(ct)").path))?.count == 24, "23 payload files and one XML")
    }

    section("Ultra D7 — relay admission of an unknown client type (host end)")
    do {
        // The adapter (probe mode) relays a client type nobody listed: the relay opens it, the VDP
        // service does not take it, its data reaches the log-only path and nothing is sent back.
        let unknown = "11111111-2222-4333-8444-555555555555"
        let tx = Mutex<[[UInt8]]>([])
        let relay = DataStreamRelay(transmit: { f in tx.withLock { $0.append(f) } })
        let svc = VDPService()
        let lines = Mutex<[String]>([])
        let log = Mutex(UltraProbeStreamLog())
        relay.onOpen = { st in
            if !svc.streamOpened(stream: st.id, clientType: st.clientType) {
                lines.withLock { $0.append(log.withLock { $0.opened(stream: st.id, clientType: st.clientType) }) }
            }
        }
        relay.onData = { st, d in
            guard VDP.lane(clientType: st.clientType) != nil else {
                if let l = log.withLock({ $0.data(d) }) { lines.withLock { $0.append(l) } }
                return
            }
            svc.handle(d)
        }
        relay.onClose = { st, _ in if let l = log.withLock({ $0.closed(stream: st.id) }) { lines.withLock { $0.append(l) } } }
        svc.attach { stream, messages in relay.send(messages.map { DSData.outbound(stream: stream, payload: $0) }) }
        func open(_ stream: UInt32, _ type: String) -> [UInt8] {
            DSFrameBuf.frame([OCBM.dsOpen, 0, 0, 0, UInt8(stream), 0, 0, 0, 1] + Array(type.utf8))
        }
        relay.feed(open(7, unknown.lowercased()))
        relay.feed(open(8, VDP.clientTypeHigh))
        check(relay.openStreams.map(\.clientType) == [unknown, VDP.clientTypeHigh] && svc.state.streams == ["vdp-high"], "both streams open; only the VDP one has a handler")
        relay.feed(DSFrameBuf.frame(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm, payload: fixture("config_request")).message))
        check(tx.withLock { $0.isEmpty } && svc.state.received == 0, "a message on the unknown stream is not answered and not given to the VDP responder")
        check(lines.withLock { $0.count } == 2 && lines.withLock { $0[0] }.contains("clientTypeUUID=\(unknown) (unknown)")
                && lines.withLock { $0[1] }.hasPrefix("ultra probe: stream 7 (unknown) message 1: kind=asyn type=comm"), "its client type and first message are logged")
        relay.feed(DSFrameBuf.frame(DSData(stream: 8, kind: DSData.kindAsyn, type: DSData.typeComm, payload: fixture("config_request")).message))
        check(tx.withLock { $0.count } == 1 && svc.state.configRequests == 1, "the VDP stream is answered as before")
        relay.feed(DSFrameBuf.frame([OCBM.dsClose, 0, 0, 0, 7, 0]))
        check(lines.withLock { $0.last } == "ultra probe: stream 7 (unknown) closed after 1 messages", "close line")
    }

    section("Unowned DataStream callbacks off the main actor — synthetic box, OCBM read queue, background queues")
    do {
        // Wired as the app wires it: the relay's callbacks run on the OCBM read queue, never the
        // main thread; the D7 log and the store take every message; files land via the store's queue.
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("carlink-unowned-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let box = SyntheticOCBMBox()
        let c = OCBMClient(transport: box)
        c.sessionConfig = Data(("name: \"T\"\n" + VDPInfo.pushedYAML(enabled: true)).utf8)
        let lines = Mutex<[String]>([])
        let onMain = Mutex(0)
        let unowned = UnownedStreamHandler(base: base, now: { Date(timeIntervalSince1970: 0) }, clock: { 0 },
                                           log: { l in lines.withLock { $0.append(l) } })
        let svc = VDPService()
        let relay = DataStreamRelay(transmit: { [weak c] framed in c?.sendDataStream(framed) })
        relay.onOpen = { st in
            if Thread.isMainThread { onMain.withLock { $0 += 1 } }
            if !svc.streamOpened(stream: st.id, clientType: st.clientType) { unowned.opened(stream: st.id, clientType: st.clientType, store: true) }
        }
        relay.onData = { st, d in
            if Thread.isMainThread { onMain.withLock { $0 += 1 } }
            guard VDP.lane(clientType: st.clientType) != nil else { unowned.data(d); return }
            svc.handle(d)
        }
        relay.onClose = { st, _ in
            if Thread.isMainThread { onMain.withLock { $0 += 1 } }
            unowned.closed(stream: st.id)
            svc.streamClosed(stream: st.id)
        }
        c.onDataStream = { relay.feed($0) }
        c.connect()
        check(waitUntil(3.0) { box.subscribeCount == 1 && c.pushedConfig != nil }, "synthetic box subscribed")
        let ct = "09A8AA2D-0000-4000-8000-000000000001"
        box.openDataStream(51, session: 3, clientType: ct)
        let header = [UInt8]("bplist00".utf8) + [UInt8](repeating: 0x5A, count: 120)
        box.phoneSends(51, header)
        for i in 0..<5 { box.phoneSends(51, [UInt8](repeating: UInt8(i), count: 1000 + i)) }
        box.closeDataStream(51)
        check(waitUntil(3.0) { lines.withLock { $0.contains { $0.hasPrefix("file transfer store: stream 51 clientTypeUUID=\(ct) closed: 6 messages") } } },
              "open, 6 messages and close reach the handler")
        check(onMain.withLock { $0 } == 0, "every relay callback ran off the main thread")
        let all = lines.withLock { $0 }
        check(all.first?.contains("ultra probe: stream 51 clientTypeUUID=\(ct)") == true, "open line")
        let msgLines = all.filter { $0.hasPrefix("ultra probe: stream 51 (unknown) message ") }
        check(msgLines.count == 6 && msgLines[0].contains(" 128 B 62706c6973743030" + String(repeating: "5a", count: 56) + "…"),
              "every message: size and the first 64 bytes as hex")
        unowned.store.flush()
        let dir = base.appendingPathComponent(PhoneFileStore.directoryName(Date(timeIntervalSince1970: 0)), isDirectory: true)
        let index = (try? String(contentsOf: dir.appendingPathComponent("index.tsv"), encoding: .utf8))?.split(separator: "\n") ?? []
        check(index.count == 8 && index.first == "open\t51\t\(ct)" && index.last?.hasPrefix("close\t51\t\(ct)\t6\t") == true, "index.tsv: open, 6 messages, close")
        check((try? Data(contentsOf: dir.appendingPathComponent("stream51-\(ct)/000001-asyn-comm.bin"))) == Data(header), "header bytes stored unchanged")
        c.disconnect()

        // The handler and store driven from several background queues at once.
        let ct2 = "11111111-2222-4333-8444-555555555555"
        let lines2 = Mutex<[String]>([])
        let h = UnownedStreamHandler(base: base.appendingPathComponent("b"), now: { Date(timeIntervalSince1970: 0) },
                                     log: { l in lines2.withLock { $0.append(l) } })
        for st in 1...4 { h.opened(stream: UInt32(st), clientType: ct2, store: true) }
        let g = DispatchGroup()
        for st in 1...4 {
            DispatchQueue.global(qos: .userInitiated).async(group: g) {
                for i in 0..<50 { h.data(DSData(stream: UInt32(st), kind: DSData.kindAsyn, type: DSData.typeComm, messageID: UInt64(i), payload: [UInt8(st), UInt8(i)])) }
                h.closed(stream: UInt32(st))
            }
        }
        check(g.wait(timeout: .now() + 5) == .success, "4 queues × 50 messages finished")
        h.store.flush()
        let dir2 = base.appendingPathComponent("b").appendingPathComponent(PhoneFileStore.directoryName(Date(timeIntervalSince1970: 0)), isDirectory: true)
        let index2 = (try? String(contentsOf: dir2.appendingPathComponent("index.tsv"), encoding: .utf8))?.split(separator: "\n") ?? []
        let files = (1...4).reduce(0) { $0 + ((try? FileManager.default.contentsOfDirectory(atPath: dir2.appendingPathComponent("stream\($1)-\(ct2)").path))?.count ?? 0) }
        check(index2.count == 4 + 200 + 4 && files == 200, "every message indexed and stored (\(index2.count) index lines, \(files) files)")
        check(lines2.withLock { $0.filter { $0.contains("closed after 50 messages") }.count } == 4, "4 close lines, no message lost")
        check(!lines2.withLock { $0.contains { $0.contains("failed") } }, "no file system failure")
    }
}

// MARK: - Climate add-on (`climate.full`) and radio add-on (`radio`)

/// VDPTree → property list object (the shape the adapter merges into `/info`).
private func plistObject(_ t: VDPTree) -> Any {
    switch t {
    case .bool(let b): return b
    case .int(let n): return NSNumber(value: n)
    case .real(let f): return NSNumber(value: f)
    case .string(let s): return s
    case .list(let l): return l.map(plistObject)
    case .map(let e): return Dictionary(e.map { ($0.key, plistObject($0.value)) }, uniquingKeysWith: { a, _ in a })
    }
}

private func treeNodes(_ t: VDPTree) -> Int {
    switch t {
    case .list(let l): return 1 + l.map(treeNodes).reduce(0, +)
    case .map(let e): return 1 + e.map { treeNodes($0.value) }.reduce(0, +)
    default: return 1
    }
}

private func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

/// OPACK bytes of the seat heatingCoolingLevel characteristic as advertised (configResponse).
private let seatLevelOPACK = "eb4369696431020f4474797065322100003146666f726d61740f476d757461626c6501487772697461626c65014b6f656d5772697461626c6501487072696f72697479094c6d696e696d756d56616c7565084c6d6178696d756d56616c75650a497374657056616c7565094c696e697469616c56616c756508"

func runClimateRadioTests() {
    section("Climate / radio add-ons — toggles, tree, default unchanged")
    do {
        check(VDPCatalog.enabled(["climate.full"]).map(\.id) == ["climate", "climate.full"]
                && VDPCatalog.enabled(["radio"]).map(\.id) == ["nowPlayingInformation", "radio"], "an add-on brings the accessory it extends")
        check(VDPCatalog.toggled(["climate", "climate.full", "radio"], "climate", on: false) == ["nowPlayingInformation", "radio"]
                && VDPCatalog.toggled([], "climate.full", on: true) == ["climate", "climate.full"]
                && VDPCatalog.toggled(["climate", "climate.full"], "climate.full", on: false) == ["climate"], "toggled(): off removes the add-ons too")
        // Add-ons off: tree, info and responder bytes are the ones without them.
        let base = VDPInfo.accessories(enabled: ["climate", "nowPlayingInformation"])
        let baseText = base.yamlLines(key: "a", indent: 0).joined(separator: "\n")
        check(base.opack.encoded() == VDPInfo.accessories(enabled: ["climate", "nowPlayingInformation", "bogus"]).opack.encoded()
                && !baseText.contains("iid: 3840") && !baseText.contains("iid: 2828") && !baseText.contains("iid: 2336"),
              "add-ons off: no defrost, seat, media or tune control")
        var a = VDPResponder(), b = VDPResponder(accessories: VDPInfo.accessories(enabled: []))
        a.streamUp(1, lane: "vdp-high"); b.streamUp(1, lane: "vdp-high")
        check(a.onPhone(stream: 1, payload: fixture("config_request")).replies == b.onPhone(stream: 1, payload: fixture("config_request")).replies,
              "default responder unchanged")

        // climate.full: Climate gets two Defrost services, a Seat accessory follows.
        guard case .list(let accs) = VDPInfo.accessories(enabled: ["climate.full"]), accs.count == 3,
              case .list(let cs)? = accs[1]["services"], case .list(let seatServices)? = accs[2]["services"] else {
            check(false, "climate.full tree shape"); return
        }
        check(accs[1]["iid"] == .int(2304) && cs.count == 9 && cs[7]["iid"] == .int(2336) && cs[7]["type"] == .int(0x1100_0005)
                && cs[8]["iid"] == .int(2340), "Climate: seven services + front / rear Defrost")
        check(accs[2]["iid"] == .int(3840) && accs[2]["type"] == .int(0x0150_0001) && seatServices.count == 2
                && seatServices[0]["type"] == .int(0x2200_0001), "Seat accessory with two SeatHeatingCooling services")
        if case .list(let d)? = cs[7]["characteristics"], case .list(let seat)? = seatServices[0]["characteristics"] {
            check(d[0] == .map([.init("iid", .int(2337)), .init("type", .int(0x3000_0004)), .init("format", .int(1)), .init("mutable", .bool(true)),
                                .init("writable", .bool(true)), .init("oemWritable", .bool(true)), .init("priority", .int(1)),
                                .init("minimumValue", .int(0)), .init("maximumValue", .int(1)), .init("stepValue", .int(1)),
                                .init("initialValue", .int(0))]), "defrost level: uint8 0…1, both sides write")
            check(d[1]["format"] == .int(4) && d[1]["initialValue"] == .int(2) && d[1]["mutable"] == .bool(false)
                    && d[2]["initialValue"] == .string("windshield_front"), "defrostTypes uint64 = 2 (filament); layout key")
            check(seat[0] == .map([.init("iid", .int(3842)), .init("type", .int(0x3100_0021)), .init("format", .int(7)), .init("mutable", .bool(true)),
                                   .init("writable", .bool(true)), .init("oemWritable", .bool(true)), .init("priority", .int(1)),
                                   .init("minimumValue", .int(0)), .init("maximumValue", .int(2)), .init("stepValue", .int(1)),
                                   .init("initialValue", .int(0))]), "seat heatingCoolingLevel: int32 (format 7) 0…2")
            let got = hex(seat[0].opack.encoded())
            if got != seatLevelOPACK { print("seat level OPACK: \(got)") }
            check(got == seatLevelOPACK, "seat level characteristic OPACK bytes")
        } else {
            check(false, "defrost / seat characteristics present")
        }

        // radio: Media accessory + tune controls on NowPlaying.
        guard case .list(let ra) = VDPInfo.accessories(enabled: ["radio"]), ra.count == 3,
              case .list(let np)? = ra[1]["services"], case .list(let ctrls)? = np[0]["controls"],
              case .list(let media)? = ra[2]["services"], case .list(let fm)? = media[0]["characteristics"] else {
            check(false, "radio tree shape"); return
        }
        check(ra[1]["iid"] == .int(2816) && ctrls.count == 7 && ctrls[5] == .map([
            .init("iid", .int(2829)), .init("type", .int(0x0F00_004C)), .init("sender", .int(0)), .init("hasResponse", .bool(true)),
            .init("priority", .int(1)), .init("requestParameters", .list([
                .map([.init("name", .string("frequency")), .init("format", .int(3))]),
                .map([.init("name", .string("sourceIdentifier")), .init("format", .int(10))]),
            ]))]), "NowPlaying carries play/pause/next/previous + tuneToIdentifier/tuneToFrequency/changeMediaSource")
        check(ra[2]["iid"] == .int(4096) && ra[2]["type"] == .int(0x0300_0001) && media.count == 2 && media[0]["type"] == .int(0x1400_0006)
                && fm.count == 7 && fm[5]["minimumValue"] == .int(87_500) && fm[5]["maximumValue"] == .int(108_000) && fm[5]["stepValue"] == .int(100)
                && fm[5]["supportsInvalid"] == .bool(true) && fm[1]["initialValue"] == .int(2) && fm[6]["format"] == .int(13)
                && fm[6]["initialValue"] == nil, "Media: FM source (semantic 2, frequency 87.5–108 MHz in kHz, items array)")
        if case .list(let dab)? = media[1]["characteristics"] {
            check(dab.count == 6 && dab[0]["initialValue"] == .string("DAB") && dab[1]["initialValue"] == .int(6) && dab[3]["initialValue"] == .string("DAB+"),
                  "Media: DAB source (semantic 6, no frequency)")
        } else {
            check(false, "DAB source present")
        }
        // Everything on: the info block stays within the adapter's limits.
        let info = VDPInfo.info(enabled: VDPCatalog.ids)
        let bin = (try? PropertyListSerialization.data(fromPropertyList: plistObject(info), format: .binary, options: 0)) ?? Data()
        check(!bin.isEmpty && bin.count < 32 * 1024 && treeNodes(info) < 8192,
              "every accessory + add-on: vehicleStateProtocolInfo \(bin.count) B binary plist, \(treeNodes(info)) nodes (adapter limits 64 KiB / 8192)")
    }

    section("Climate add-on — phone writes, rules, echo, veh set")
    do {
        struct Sent: Equatable { let stream: UInt32; let messages: [[UInt8]] }
        let sent = Mutex<[Sent]>([])
        let svc = VDPService()
        svc.schedulesFlush = false
        svc.attach { stream, messages in sent.withLock { $0.append(Sent(stream: stream, messages: messages)) } }
        func since(_ n: Int) -> [[UInt8]] { sent.withLock { Array($0.dropFirst(n)) }.flatMap(\.messages) }
        check(svc.vehicleSet(field: "climate.driverTargetC", value: "22") != nil, "climate values need the toggle")
        svc.configure(accessories: ["climate.full"])
        check(svc.enabledAccessories == ["climate", "climate.full"] && svc.state.carValues[3842] == .int(0) && svc.state.carValues[2337] == .int(0),
              "climate.full: initial values of defrost / seat")
        svc.streamOpened(stream: 7, clientType: VDP.clientTypeHigh)
        svc.handle(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("registerRequest", 1, s("*"))))
        // Phone writes driver seat level 2: written + echoed with its bytes, then on = true.
        var n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm,
                          payload: request("writeRequest", 2, .dict([pair(.int(3842), .int(2))]))))
        var run = since(n)
        check(run.count == 3 && inner(run[0])["errors"] == .dict([pair(.int(3842), .int(0))])
                && inner(run[1])["values"] == .dict([pair(.int(3842), .int(2))])
                && inner(run[2])["values"] == .dict([pair(.int(3843), .bool(true))]),
              "seat level write: writeResponse, echo, then on = true (updateNotify)")
        check(svc.vehicleState.climate?.driverSeatLevel == 2 && svc.vehicleState.climate?.driverSeatOn == true
                && svc.state.carValues[3843] == .bool(true), "VehicleState.climate follows the phone")
        // Phone turns the seat off: level 0; on again: level 2 restored.
        n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm,
                          payload: request("writeRequest", 3, .dict([pair(.int(3843), .bool(false))]))))
        run = since(n)
        check(run.count == 3 && inner(run[2])["values"] == .dict([pair(.int(3842), .int(0))]), "seat off: level 0")
        svc.handle(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm,
                          payload: request("writeRequest", 4, .dict([pair(.int(3843), .bool(true))]))))
        check(svc.vehicleState.climate?.driverSeatLevel == 2, "seat on at level 0: last level restored")
        // A float temperature write: echoed as f32, stored, not sent again.
        n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm,
                          payload: phoneMessage(.dict([pair(s("command"), s("writeRequest")), pair(s("transactionID"), .int(5)),
                                                       pair(s("values"), .dict([pair(.int(2312), .float(23.5))]))]))))
        run = since(n)
        check(run.count == 2 && find([0x35] + le(Float(23.5).bitPattern), in: innerBytes(run[1])) != nil
                && svc.vehicleState.climate?.driverTargetC == 23.5, "temperature write: echo of the phone's f32, VehicleState 23.5, no further update")
        // The simulator's state changes do not undo it.
        var vs = VehicleState()
        vs.outsideTemperatureC = 5
        n = sent.withLock { $0.count }
        svc.vehicleChanged(vs, nowMs: 50_000)
        check(svc.vehicleState.climate?.driverTargetC == 23.5
                && since(n).allSatisfy { inner($0)["values"]?.dictValue?.contains { $0.key == .int(2312) } != true }, "vehicleChanged keeps climate")
        // veh set climate.*: sent at once; range and toggle checks.
        check(svc.vehicleSet(field: "climate.passengerTargetC", value: "19.5") == nil
                && inner(sent.withLock { $0.last?.messages.last ?? [] })["values"] == .dict([pair(.int(2317), .real(19.5))]),
              "veh set climate.passengerTargetC: updateNotify")
        check(svc.vehicleSet(field: "climate.passengerTargetC", value: "40")?.contains("16.0…28.0") == true
                && svc.vehicleSet(field: "climate.fanLevel", value: "9") != nil && svc.vehicleSet(field: "climate.nope", value: "1") != nil,
              "out of range / unknown field refused")
        check(svc.vehicleSet(field: "climate.rearDefrost", value: "1") == nil && svc.state.carValues[2341] == .int(1)
                && svc.vehicleSet(field: "climate.hvacOn", value: "off") == nil && svc.state.carValues[2306] == .bool(false),
              "defrost level and HVAC")
        let j = svc.vehicleJSON()
        check(JSONSerialization.isValidJSONObject(j) && (j["climate"] as? [String: Any])?["driverTargetC"] as? Double == 23.5
                && (j["climate"] as? [String: Any])?["rearDefrost"] as? Int == 1, "vehicleJSON: climate values")
        // set vdp on a climate iid updates VehicleState too.
        _ = svc.set(iid: 2322, text: "6")
        check(svc.vehicleState.climate?.fanLevel == 6, "set vdp 2322 → VehicleState.climate.fanLevel")
        check(svc.resetValues() && svc.vehicleState.climate == nil && svc.state.carValues[2312] == .real(21), "reset: climate back to initial")
        svc.streamClosed(stream: 7)
        svc.configure(accessories: ["climate"])
        check(svc.state.carValues[3842] == nil && svc.vehicleSet(field: "climate.driverSeatLevel", value: "1")?.contains("climate.full") == true,
              "climate without full: seat values dropped, seat field refused")
        svc.detach()
    }

    section("Radio add-on — controls, synthetic tuner, veh set")
    do {
        var r = RadioState()
        check(r.tune(frequencyKHz: 94_340) && r.fmFrequencyKHz == 94_300 && r.fmCurrent == "fm-94300" && !r.tune(frequencyKHz: 70_000),
              "tune: to the 100 kHz step, station on it; outside the band refused")
        r.step(1)
        check(r.fmCurrent == "fm-101700", "seek up: next listed station")
        r.tune(frequencyKHz: 99_000)
        r.step(-1)
        check(r.fmCurrent == "fm-94300", "seek down from an unlisted frequency")
        check(RadioState.parseStations("90100:A, 95500:B", fm: true)?.map(\.id) == ["fm-90100", "fm-95500"]
                && RadioState.parseStations("90150:A", fm: true) == nil && RadioState.parseStations("X,Y", fm: false)?.count == 2,
              "station list parsing")
        struct Sent: Equatable { let stream: UInt32; let messages: [[UInt8]] }
        let sent = Mutex<[Sent]>([])
        let svc = VDPService()
        svc.schedulesFlush = false
        svc.attach { stream, messages in sent.withLock { $0.append(Sent(stream: stream, messages: messages)) } }
        func since(_ n: Int) -> [[UInt8]] { sent.withLock { Array($0.dropFirst(n)) }.flatMap(\.messages) }
        svc.configure(accessories: ["radio"])
        check(svc.enabledAccessories == ["nowPlayingInformation", "radio"] && svc.state.carValues[4103] == .int(88_500)
                && svc.state.carValues[4102] == .string("fm-88500") && svc.state.carValues[2819] == .string("OCBM Test FM 88.5")
                && svc.state.carValues[4104]?.arrayValue?.count == 4, "radio on: simulated stations, FM 88.5 tuned")
        if let item = svc.state.carValues[4104]?.arrayValue?.first {
            check(item["identifier"] == s("fm-88500") && item["mediaItemName"] == s("OCBM Test FM 88.5") && item["frequency"] == .int(88_500)
                    && item["mediaItemType"] == s("fm"), "MediaItem dictionary keys")
        } else {
            check(false, "FM items present")
        }
        svc.streamOpened(stream: 9, clientType: VDP.clientType)
        svc.handle(DSData(stream: 9, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("registerRequest", 1, s("*"))))
        var n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 9, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("controlRequest", 2,
            .dict([pair(.int(2829), .dict([pair(s("frequency"), .int(101_700)), pair(s("sourceIdentifier"), s("FM"))]))]))))
        var run = since(n)
        check(run.count == 2 && inner(run[0])["values"] == .dict([pair(.int(2829), .null)])
                && inner(run[1])["values"] == .dict([pair(.int(2819), s("OCBM Test FM 101.7")), pair(.int(4102), s("fm-101700")), pair(.int(4103), .int(101_700))]),
              "tuneToFrequency: controlResponse, then frequency / station / title updateNotify")
        n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 9, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("controlRequest", 3,
            .dict([pair(.int(2828), .dict([pair(s("identifier"), s("dab-2")), pair(s("sourceIdentifier"), s("DAB"))])), pair(.int(2824), .dict([]))]))))
        run = since(n)
        check(run.count == 2
                && inner(run[1])["values"] == .dict([pair(.int(2818), s("DAB")), pair(.int(2819), s("OCBM Test DAB Two")), pair(.int(2820), s("OCBM Mux")),
                                                    pair(.int(Int64(VDPCatalog.playbackStateIID)), .int(1)), pair(.int(4117), s("dab-2"))]),
              "tuneToIdentifier + play: DAB source, station, playing")
        check(svc.vehicleState.radio?.source == .dab && svc.vehicleState.radio?.playing == true && svc.state.controlCalls[2828]?.count == 1,
              "VehicleState.radio follows; control recorded")
        n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 9, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("controlRequest", 4,
            .dict([pair(.int(2828), .dict([pair(s("identifier"), s("nope"))]))]))))
        run = since(n)
        check(run.count == 1 && inner(run[0])["values"] == .dict([pair(.int(2828), .null)]), "unknown station: answered, nothing changes")
        svc.handle(DSData(stream: 9, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("controlRequest", 5,
            .dict([pair(.int(2830), .dict([pair(s("identifier"), s("FM"))])), pair(.int(2826), .dict([]))]))))
        check(svc.vehicleState.radio?.source == .fm && svc.vehicleState.radio?.fmCurrent == "fm-106100" && svc.state.carValues[2818] == s("FM"),
              "changeMediaSource FM + nextItem: next FM station")
        // veh set radio.*
        n = sent.withLock { $0.count }
        check(svc.vehicleSet(field: "radio.frequency", value: "95000") == nil && svc.state.carValues[4103] == .int(95_000)
                && svc.state.carValues[4102] == s("") && svc.state.carValues[2819] == s("FM 95.0") && sent.withLock { $0.count } == n + 1,
              "veh set radio.frequency: unlisted frequency, title FM 95.0, one updateNotify")
        check(svc.vehicleSet(field: "radio.fmStations", value: "95000:Bench FM") == nil && svc.state.carValues[4102] == s("fm-95000")
                && svc.state.carValues[2819] == s("Bench FM"), "veh set radio.fmStations: list replaced, tuned station found")
        check(svc.vehicleSet(field: "radio.playing", value: "false") == nil && svc.state.carValues[2822] == .int(0)
                && svc.vehicleSet(field: "radio.source", value: "AM") != nil && svc.vehicleSet(field: "radio.station", value: "zzz") != nil,
              "veh set radio.playing / refused values")
        let j = svc.vehicleJSON()
        check(JSONSerialization.isValidJSONObject(j) && (j["radio"] as? [String: Any])?["fmFrequencyKHz"] as? Int == 95_000, "vehicleJSON: radio")
        svc.streamClosed(stream: 9)
        svc.configure(accessories: ["nowPlayingInformation"])
        check(svc.vehicleSet(field: "radio.seek", value: "up")?.contains("radio") == true && svc.state.carValues[4103] == nil, "radio off: refused, values dropped")
        svc.detach()
    }
}

/// Every iid in an accessories tree (accessories, services, characteristics, controls).
private func allIIDs(_ t: VDPTree) -> [Int64] {
    var out: [Int64] = []
    func walk(_ v: VDPTree) {
        switch v {
        case .list(let l): l.forEach(walk)
        case .map(let e):
            for x in e {
                if x.key == "iid", case .int(let n) = x.value { out.append(n) } else { walk(x.value) }
            }
        default: break
        }
    }
    walk(t)
    return out
}

func runClusterContentTests() {
    section("Cluster content — tree, iids, default unchanged")
    do {
        let others = VDPCatalog.ids.filter { $0 != "clusterContent" }
        let without = VDPInfo.accessories(enabled: others)
        check(!allIIDs(without).contains(3072) && !allIIDs(without).contains(3328)
                && without.opack.encoded() == VDPInfo.accessories(enabled: others + ["bogus"]).opack.encoded(),
              "clusterContent off: no 3072 / 3328 accessory")
        check(UltraProbeOptions().clusterZone1 == "" && UltraProbeOptions().clusterZone2 == ""
                && UltraProbeOptions().clusterConfig() == .standard, "defaults: zones empty, panel Cluster_Display")
        let decoded = try? JSONDecoder().decode(UltraProbeOptions.self, from: Data("{\"accessories\":[\"clusterContent\"]}".utf8))
        check(decoded?.clusterZone1 == "" && decoded?.accessories == ["clusterContent"], "stored options without zone keys decode with defaults")
        var themed = UltraProbeOptions()
        themed.themeMainDisplayID = "Center"; themed.themeClusterDisplayID = "Cluster"; themed.clusterZone1 = "maps:/car/instrumentcluster/map"
        check(themed.clusterConfig() == VDPCatalog.ClusterConfig(panel: "Cluster", zones: ["maps:/car/instrumentcluster/map", ""]),
              "panel = theme cluster display id; zones from the options")
        let off = UltraProbeOptions(), d = ultraDisplays(off)
        check(UltraProbe.pushedYAML(vdp: true, options: off, main: d.main, alt: d.alt) == VDPInfo.pushedYAML(enabled: true),
              "vehicle data on, cluster off: byte-identical")

        // Renumbered add-on accessories.
        guard case .list(let cf) = VDPInfo.accessories(enabled: ["climate.full", "radio"]) else { check(false, "tree"); return }
        check(cf.map { $0["iid"] } == [.int(256), .int(2304), .int(3840), .int(2816), .int(4096)], "Seat at 3840, Media at 4096")

        // Tree shape and characteristic layout (default config).
        guard case .list(let accs) = VDPInfo.accessories(enabled: ["clusterContent"]), accs.count == 3,
              case .list(let req)? = accs[1]["services"], case .list(let el)? = accs[2]["services"],
              req.count == 4, el.count == 3 else {
            check(false, "cluster tree shape"); return
        }
        check(accs[1]["iid"] == .int(3072) && accs[1]["type"] == .int(0x0120_0001) && accs[2]["iid"] == .int(3328) && accs[2]["type"] == .int(0x0600_0001),
              "ClusterContent 3072 / 0x01200001, ClusterNotifications 3328 / 0x06000001")
        check(req.map { $0["iid"] } == [.int(3073), .int(3079), .int(3085), .int(3091)]
                && req.map { $0["type"] } == [.int(0x1700_0004), .int(0x1700_0004), .int(0x1700_000C), .int(0x1700_000C)]
                && el.map { $0["iid"] } == [.int(3329), .int(3335), .int(3360)]
                && el.map { $0["type"] } == [.int(0x1700_000B), .int(0x1700_000B), .int(0x1700_0005)],
              "service iids / types: RequestContent ×2, RequestTemporaryContent ×2, DynamicContentElement ×2, MinimalRemoteNotification")
        func chars(_ s: VDPTree) -> [VDPTree] { if case .list(let c)? = s["characteristics"] { return c }; return [] }
        let r1 = chars(req[0]), t1 = chars(req[2]), e1 = chars(el[0]), nt = chars(el[2])
        check(r1.count == 5 && t1.count == 4 && e1.count == 4 && nt.count == 8, "characteristic counts 5 / 4 / 4 / 8")
        guard r1.count == 5, t1.count == 4, e1.count == 4, nt.count == 8 else { return }
        check(r1[0] == .map([.init("iid", .int(3074)), .init("type", .int(0x3000_0007)), .init("format", .int(10)), .init("mutable", .bool(true)),
                             .init("writable", .bool(false)), .init("oemWritable", .bool(true)), .init("priority", .int(1)),
                             .init("maximumLength", .int(65_535)), .init("initialValue", .string(""))]),
              "RequestContent contentURL: car-owned string")
        check(r1[1] == .map([.init("iid", .int(3075)), .init("type", .int(0x3000_0002)), .init("format", .int(0)), .init("mutable", .bool(true)),
                             .init("writable", .bool(true)), .init("oemWritable", .bool(true)), .init("priority", .int(1)),
                             .init("initialValue", .bool(false))]), "RequestContent on: shared bool, false while the url is empty")
        check(r1[2]["type"] == .int(0x3600_0063) && r1[2]["mutable"] == .bool(false) && r1[2]["initialValue"] == .bool(true)
                && r1[3]["type"] == .int(0x3700_0007) && r1[3]["initialValue"] == .string("Cluster_Display")
                && r1[4]["type"] == .int(0x3700_000B) && r1[4]["initialValue"] == .string("zone1")
                && chars(req[1]).last?["initialValue"] == .string("zone2"),
              "userDismissible true (constant), panel, zone ids")
        check(t1[0]["iid"] == .int(3086) && t1[0]["type"] == .int(0x3600_0069) && t1[0]["writable"] == .bool(true) && t1[0]["oemWritable"] == .bool(true)
                && t1[1]["iid"] == .int(3087) && t1[2]["iid"] == .int(3088) && t1[3]["iid"] == .int(3089),
              "RequestTemporaryContent: shared contentURL, on, panel, zone (no userDismissible)")
        check(e1[0]["iid"] == .int(3330) && e1[0]["type"] == .int(0x3700_0013) && e1[0]["writable"] == .bool(false)
                && e1[1]["type"] == .int(0x3600_0063) && e1[3]["iid"] == .int(3333), "DynamicContentElement: car-owned url, no on")
        check(nt.map { $0["iid"] } == (3361...3368).map { VDPTree.int(Int64($0)) }
                && nt[3]["format"] == .int(12) && nt[3]["initialValue"] == nil && nt[3]["maximumLength"] == .int(65_535)
                && nt[5]["initialValue"] == .string("zone1")
                && nt[7] == .map([.init("iid", .int(3368)), .init("type", .int(0x3700_000D)), .init("format", .int(1)), .init("mutable", .bool(true)),
                                  .init("writable", .bool(true)), .init("oemWritable", .bool(true)), .init("priority", .int(1))]),
              "MinimalRemoteNotification: no initial values, symbol dictionary, trailingButtonState shared uint8")
        let got = hex(VDPInfo.accessories(enabled: ["clusterContent"]).opack.encoded())
        if got != clusterTreeOPACK { print("cluster tree OPACK: \(got)") }
        check(got == clusterTreeOPACK, "Navigation + cluster tree OPACK bytes")

        // Config: zone url advertised, on true, panel = theme id.
        let cfg = VDPCatalog.ClusterConfig(panel: "Cluster", zones: ["maps:/car/instrumentcluster/map", ""])
        if case .list(let a2) = VDPInfo.accessories(enabled: ["clusterContent"], cluster: cfg), case .list(let q)? = a2[1]["services"] {
            let c = chars(q[0])
            check(c[0]["initialValue"] == .string("maps:/car/instrumentcluster/map") && c[1]["initialValue"] == .bool(true)
                    && c[3]["initialValue"] == .string("Cluster") && chars(q[1])[1]["initialValue"] == .bool(false),
                  "configured zone1: url advertised, on true; panel Cluster")
        } else {
            check(false, "configured tree")
        }
        var withCluster = themed
        withCluster.accessories = ["clusterContent"]
        let y = UltraProbe.pushedYAML(vdp: true, options: withCluster, main: d.main, alt: d.alt)
        check(y.contains("iid: 3072\n") && y.contains("initialValue: \"Cluster\"}\n") && y.contains("initialValue: \"maps:/car/instrumentcluster/map\"}\n"),
              "pushed /info carries the cluster tree with the options' panel and zone")

        // Every toggle on: no iid collision; /info within the adapter limits.
        let long = VDPCatalog.ClusterConfig(panel: String(repeating: "P", count: 64),
                                            zones: [String(repeating: "u", count: 1024), String(repeating: "v", count: 1024)])
        let everything = VDPInfo.accessories(enabled: VDPCatalog.ids, cluster: long)
        let iids = allIIDs(everything)
        check(iids.count == Set(iids).count, "every toggle on: \(iids.count) iids, no collision")
        check(Set(VDPCatalog.characteristics.keys).isDisjoint(with: VDPCatalog.controls.keys), "catalog characteristic and control iids are disjoint")
        let info = VDPInfo.info(enabled: VDPCatalog.ids, cluster: long)
        let bin = (try? PropertyListSerialization.data(fromPropertyList: plistObject(info), format: .binary, options: 0)) ?? Data()
        check(!bin.isEmpty && bin.count < 32 * 1024 && treeNodes(info) < 8192,
              "everything on (cluster with 1024-byte urls): \(bin.count) B binary plist, \(treeNodes(info)) nodes (< 32 KiB / 8192)")
    }

    section("Cluster content — phone writes, echo, veh set, cycle, notify")
    do {
        struct Sent: Equatable { let stream: UInt32; let messages: [[UInt8]] }
        let sent = Mutex<[Sent]>([])
        let svc = VDPService()
        svc.schedulesFlush = false
        svc.attach { stream, messages in sent.withLock { $0.append(Sent(stream: stream, messages: messages)) } }
        func since(_ n: Int) -> [[UInt8]] { sent.withLock { Array($0.dropFirst(n)) }.flatMap(\.messages) }
        check(svc.vehicleSet(field: "cluster.zone1", value: "map")?.contains("clusterContent") == true
                && svc.notify(title: "a", text: "b", symbol: "") != nil && svc.clusterNext() != nil, "cluster commands need the toggle")
        let cfg = VDPCatalog.ClusterConfig(panel: "Cluster", zones: ["maps:/car/instrumentcluster/map", ""])
        svc.configure(accessories: ["clusterContent"], cluster: cfg)
        check(svc.enabledAccessories == ["clusterContent"] && svc.state.carValues[3074] == s("maps:/car/instrumentcluster/map")
                && svc.state.carValues[3075] == .bool(true) && svc.state.carValues[3081] == .bool(false) && svc.state.carValues[3361] == nil,
              "initial values: configured zone1 url + on; notice fields without value")
        svc.streamOpened(stream: 7, clientType: VDP.clientTypeHigh)
        var n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm, payload: request("registerRequest", 1, s("*"))))
        if let reg = since(n).first, case .dict(let errs)? = inner(reg)["errors"], case .dict(let vals)? = inner(reg)["values"] {
            check(errs.contains { $0.key == .int(3361) } && errs.contains { $0.key == .int(3368) }
                    && vals.contains { $0.key == .int(3074) && $0.value == s("maps:/car/instrumentcluster/map") },
                  "register *: zone url held, notice fields report no value")
        } else {
            check(false, "register reply")
        }
        // Phone writes the shared temporary contentURL + on: accepted, echoed with its bytes.
        n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm,
                          payload: request("writeRequest", 2, .dict([pair(.int(3086), s("maps:/car/instrumentcluster/instructioncard")), pair(.int(3087), .bool(true))]))))
        var run = since(n)
        check(run.count == 2 && inner(run[0])["errors"] == .dict([pair(.int(3086), .int(0)), pair(.int(3087), .int(0))])
                && inner(run[1])["command"] == s("updateNotify")
                && inner(run[1])["values"] == .dict([pair(.int(3086), s("maps:/car/instrumentcluster/instructioncard")), pair(.int(3087), .bool(true))]),
              "temporary content write: writeResponse 0, echo updateNotify")
        svc.drainRecords()
        check(svc.state.carValues[3086] == s("maps:/car/instrumentcluster/instructioncard") && svc.state.carValues[3087] == .bool(true),
              "shared values follow the phone")
        // A car-owned url is refused with the value held.
        n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm,
                          payload: request("writeRequest", 3, .dict([pair(.int(3074), s("x"))]))))
        run = since(n)
        check(run.count == 1 && inner(run[0])["errors"] == .dict([pair(.int(3074), .int(VDP.statusUnsupported))])
                && inner(run[0])["values"] == .dict([pair(.int(3074), s("maps:/car/instrumentcluster/map"))]), "contentURL write refused, value returned")
        // Phone switches zone1 off (shared on): echoed.
        n = sent.withLock { $0.count }
        svc.handle(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm,
                          payload: request("writeRequest", 4, .dict([pair(.int(3075), .bool(false))]))))
        check(since(n).count == 2, "RequestContent on write: echoed")
        // veh set cluster.zone2: url + on in one updateNotify.
        n = sent.withLock { $0.count }
        check(svc.vehicleSet(field: "cluster.zone2", value: "charging") == nil, "veh set cluster.zone2 charging")
        run = since(n)
        check(run.count == 1 && inner(run[0])["values"] == .dict([pair(.int(3080), s("widget://?identifier=com.apple.charging")), pair(.int(3081), .bool(true))]),
              "zone2 url + on updateNotify")
        check(svc.vehicleSet(field: "cluster.zone3", value: "map") != nil && svc.vehicleSet(field: "cluster.zone1", value: "a\tb") != nil,
              "unknown zone / url with a control character refused")
        // Cycle zone2 through the presets.
        check(svc.clusterNext() == nil && svc.clusterZoneURL(1) == VDPCatalog.noticeURL
                && svc.clusterNext() == nil && svc.clusterZoneURL(1) == "" && svc.state.carValues[3081] == .bool(false)
                && svc.clusterNext() == nil && svc.clusterZoneURL(1) == "maps:/car/instrumentcluster/map",
              "veh cluster next: charging → notification → none (off) → map")
        // Notice: fields first, then temporary zone1 url + on.
        n = sent.withLock { $0.count }
        check(svc.notify(title: "Frost", text: "Road may be icy", symbol: "snowflake") == nil, "veh notify posts")
        run = since(n)
        if run.count == 2, case .dict(let f)? = inner(run[0])["values"], f.count == 6 {
            check(f.map(\.key) == [3361, 3362, 3363, 3364, 3367, 3368].map { OPACKValue.int($0) }
                    && f[0].value == s("Frost") && f[1].value == s("Road may be icy")
                    && f[3].value == .dict([pair(s("name"), s("snowflake")), pair(s("color"), .int(0))])
                    && f[4].value == .dict([pair(s("contentURLAction"), s("")), pair(s("type"), .int(1))]) && f[5].value == .int(0),
                  "notice fields: label, description, identifier, symbol, trailing button, button state")
            check(inner(run[1])["values"] == .dict([pair(.int(3086), s(VDPCatalog.noticeURL)), pair(.int(3087), .bool(true))]),
                  "then zone1 temporary content = minimalRemoteNotification://, on")
        } else {
            check(false, "notice: two updateNotify batches (\(run.count))")
        }
        n = sent.withLock { $0.count }
        check(svc.closeNotice() == nil && inner(since(n).first ?? [])["values"] == .dict([pair(.int(3087), .bool(false))]), "veh notify close: on false")
        let j = svc.clusterJSON()
        check(JSONSerialization.isValidJSONObject(j) && j["panel"] as? String == "Cluster"
                && (j["notice"] as? [String: Any])?["title"] as? String == "Frost" && (j["notice"] as? [String: Any])?["open"] as? Bool == false,
              "clusterJSON")
        check(JSONSerialization.isValidJSONObject(svc.vehicleJSON()) && svc.vehicleJSON()["cluster"] != nil, "get veh carries cluster")
        // Reconfigure with a new zone while the stream is up: deferred; applied when it closes.
        svc.configure(accessories: ["clusterContent"], cluster: .standard)
        check(svc.state.carValues[3074] == s("maps:/car/instrumentcluster/map"), "tree change waits for the stream to close")
        svc.streamClosed(stream: 7)
        check(svc.state.carValues[3074] == s("") && svc.state.carValues[3075] == .bool(false), "applied at close: zone1 empty, off")
        svc.configure(accessories: [])
        check(svc.state.carValues[3074] == nil && svc.state.carValues[3361] == nil && svc.vehicleSet(field: "cluster.zone1", value: "map") != nil,
              "cluster off: values dropped, refused")
        svc.detach()
    }
}

private let clusterTreeOPACK = "d3e4436969643100014474797065320200000e4776657273696f6e43312e30487365727669636573d3e3436969643101014474797065320401001e4f636861726163746572697374696373d7e8436969643102014474797065320301004546666f726d617408476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094f737570706f727473496e76616c696401eb436969643103014474797065321201004546666f726d61740b476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094c6d696e696d756d56616c7565084c6d6178696d756d56616c756533ffffffff00000000497374657056616c7565094f737570706f727473496e76616c696401e9436969643104014474797065320901004546666f726d617415476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094d6d6178696d756d4c656e67746832ffff00004f737570706f727473496e76616c696401ea436969643105014474797065320d01004546666f726d617409476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094c6d696e696d756d56616c7565084c6d6178696d756d56616c75650c497374657056616c756509e8436969643106014474797065320401004546666f726d617408476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094f737570706f727473496e76616c696401e9436969643107014474797065320e01004546666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565444f43424de8436969643108014474797065320501004546666f726d617408476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094c696e697469616c56616c756502e3436969643109014474797065320201001e4f636861726163746572697374696373d6e943696964310a014474797065320801004546666f726d617414476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094d6d6178696d756d4c656e67746832ffff00004f737570706f727473496e76616c696401ea43696964310b014474797065320601004546666f726d617409476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094c6d696e696d756d56616c7565084c6d6178696d756d56616c75650a497374657056616c756509e943696964310c014474797065320701004546666f726d617414476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094d6d6178696d756d4c656e67746832ffff00004f737570706f727473496e76616c696401ea43696964310d014474797065321001004546666f726d617409476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094c6d696e696d756d56616c7565084c6d6178696d756d56616c75650e497374657056616c756509ea43696964310e014474797065320101004546666f726d617409476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094c6d696e696d756d56616c7565084c6d6178696d756d56616c756531ff00497374657056616c756509e943696964310f014474797065320201004546666f726d617412476d757461626c6501487772697461626c65014b6f656d5772697461626c6502487072696f72697479094d6d6178696d756d4c656e67746832ffff00004f737570706f727473496e76616c696401e3436969643110014474797065320301001e4f636861726163746572697374696373d3eb436969643111014474797065320c01004546666f726d617409476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094c6d696e696d756d56616c7565084c6d6178696d756d56616c75650d497374657056616c7565094c696e697469616c56616c756508e9436969643112014474797065320a01004546666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565444f43424de9436969643113014474797065321101004546666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565444f43424de44369696431000c447479706532010020014776657273696f6e43312e30487365727669636573d4e34369696431010c447479706532040000174f636861726163746572697374696373d5e94369696431020c4474797065320700003046666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c756540e84369696431030c4474797065320200003046666f726d617408476d757461626c6501487772697461626c65014b6f656d5772697461626c6501487072696f72697479094c696e697469616c56616c756502e84369696431040c4474797065326300003646666f726d617408476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094c696e697469616c56616c756501e94369696431050c4474797065320700003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c75654f436c75737465725f446973706c6179e94369696431060c4474797065320b00003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565457a6f6e6531e34369696431070c447479706532040000174f636861726163746572697374696373d5e94369696431080c4474797065320700003046666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c756540e84369696431090c4474797065320200003046666f726d617408476d757461626c6501487772697461626c65014b6f656d5772697461626c6501487072696f72697479094c696e697469616c56616c756502e843696964310a0c4474797065326300003646666f726d617408476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094c696e697469616c56616c756501e943696964310b0c4474797065320700003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c75654f436c75737465725f446973706c6179e943696964310c0c4474797065320b00003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565457a6f6e6532e343696964310d0c4474797065320c0000174f636861726163746572697374696373d4e943696964310e0c4474797065326900003646666f726d617412476d757461626c6501487772697461626c65014b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c756540e843696964310f0c4474797065320200003046666f726d617408476d757461626c6501487772697461626c65014b6f656d5772697461626c6501487072696f72697479094c696e697469616c56616c756502e94369696431100c4474797065320700003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c75654f436c75737465725f446973706c6179e94369696431110c4474797065320b00003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565457a6f6e6531e34369696431130c4474797065320c0000174f636861726163746572697374696373d4e94369696431140c4474797065326900003646666f726d617412476d757461626c6501487772697461626c65014b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c756540e84369696431150c4474797065320200003046666f726d617408476d757461626c6501487772697461626c65014b6f656d5772697461626c6501487072696f72697479094c696e697469616c56616c756502e94369696431160c4474797065320700003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c75654f436c75737465725f446973706c6179e94369696431170c4474797065320b00003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565457a6f6e6532e44369696431000d447479706532010000064776657273696f6e43312e30487365727669636573d3e34369696431010d4474797065320b0000174f636861726163746572697374696373d4e94369696431020d4474797065321300003746666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c756540e84369696431030d4474797065326300003646666f726d617408476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094c696e697469616c56616c756501e94369696431040d4474797065320700003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c75654f436c75737465725f446973706c6179e94369696431050d4474797065320b00003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565457a6f6e6531e34369696431070d4474797065320b0000174f636861726163746572697374696373d4e94369696431080d4474797065321300003746666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c756540e84369696431090d4474797065326300003646666f726d617408476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094c696e697469616c56616c756501e943696964310a0d4474797065320700003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c75654f436c75737465725f446973706c6179e943696964310b0d4474797065320b00003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565457a6f6e6532e34369696431200d447479706532050000174f636861726163746572697374696373d8e84369696431210d4474797065320100003046666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff0000e84369696431220d4474797065320500003046666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff0000e84369696431230d4474797065321900003046666f726d617412476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff0000e84369696431240d4474797065320800003746666f726d617414476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff0000e94369696431250d4474797065320700003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c75654f436c75737465725f446973706c6179e94369696431260d4474797065320b00003746666f726d617412476d757461626c6502487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff00004c696e697469616c56616c7565457a6f6e6531e84369696431270d4474797065320c00003746666f726d617414476d757461626c6501487772697461626c65024b6f656d5772697461626c6501487072696f72697479094d6d6178696d756d4c656e67746832ffff0000e74369696431280d4474797065320d00003746666f726d617409476d757461626c6501487772697461626c65014b6f656d5772697461626c6501487072696f7269747909"
