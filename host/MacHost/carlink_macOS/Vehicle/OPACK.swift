// OPACK.swift — OPACK decoder, encoder and fragment relinker (host side).
//
// Foundation-only (compiled by tests/run_tests.sh).
//
// OPACK is the encoding of VehicleDataProtocol messages: `_VehicleDataProtocolServerCreateEncoded`
// calls `_OPACKEncoderCreateData` and `…CreateDecoded` calls `_OPACKDecodeData` (CarPlaySDK 509.11,
// call sites 0xafea0 / 0xafdd0).
//
// SOURCE OF THE FORMAT [APPLE]: static disassembly of the decoder compiled into
// `CarPlaySDK.framework` (CarPlay Simulator, authority 1; md5 a00261a6d5ea505486919995dea3db17):
// `__OPACKDecodeObject` @0x5c320, `__OPACKDecodeUID` @0x2a80ac, `__OPACKDecodeDictionary`
// @0x2a81bc, `__OPACKDecodeArray` @0x2a830c, `__OPACKDecodeData` @0x2a841c,
// `__OPACKDecodeDataChunks` @0x2a8594, `__OPACKInitializeOnce` @0x5b4f4, and the jump tables at
// 0x2e28ad (UID widths `00 12 05 0d`) and 0x2e28b1 (data length widths `00 1a 05 0a`).
//
// Tag table (all multi-byte fields little-endian):
//
//   0x01 true          0x02 false         0x03 terminator    0x04 null
//   0x05 UUID (16 B)   0x06 date (f64, 8 B)
//   0x07 integer -1    0x08..=0x2F integers 0..=39
//   0x30 i8   0x31 i16   0x32 i32   0x33 i64   0x34 128-bit integer (16 B)
//   0x35 f32  0x36 f64
//   0x40..=0x60 string, length = tag-0x40      0x61/62/63/64 string, length in 1/2/4/8 B
//   0x6F string, NUL-terminated
//   0x70..=0x90 data, length = tag-0x70        0x91/92/93/94 data, length in 1/2/4/8 B
//   0x9F data in chunks (each chunk a 0x70..=0x94 item), ended by 0x03
//   0xA0..=0xC0 reference to object-table entry tag-0xA0    0xC1/C2/C3/C4 reference, index in 1/2/3/4 B
//   0xD0..=0xDE array of tag-0xD0 items        0xDF array ended by 0x03
//   0xE0..=0xEE dictionary of tag-0xE0 pairs   0xEF dictionary ended by 0x03
//
// Object table (the targets of 0xA0..=0xC4): the decoder appends, in decode order, every
// non-empty string, every data item of length >= 2 (chunked data counted by its total length),
// every UUID, date and float, and every 0x30..=0x34 integer whose value is outside -1..=39.
// Booleans, null, the one-byte integers and containers are never appended.
//
// Container nesting is limited to 32 levels (`cmp depth, #0x1f` in the dictionary/array decoders).
//
// A FRAGMENT (`OPACKFragment`) is one value's encoded bytes as the sender wrote them, with its
// object-table references renumbered relative to the fragment's own start. It can be placed into
// another document without decoding and re-encoding: every scalar keeps its wire form (an f32
// stays an f32, an integer keeps its width, a repeated string stays a reference).

import Foundation

// MARK: - Values

/// An OPACK value. `dict` keeps the order given / received; keys are arbitrary values (integers
/// are used for iids).
indirect enum OPACKValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    /// A 0x34 integer that does not fit `Int64`: its 16 little-endian bytes.
    case bigInt([UInt8])
    /// f64 (0x36).
    case real(Double)
    /// f32 (0x35).
    case float(Float)
    /// Seconds as an f64, as carried on the wire (0x06).
    case date(Double)
    case string(String)
    case data([UInt8])
    /// 16 bytes (0x05).
    case uuid([UInt8])
    case array([OPACKValue])
    case dict([OPACKPair])
    /// Encoded bytes taken from a received document, written back as they were (encoder only;
    /// the decoder never produces it).
    case fragment(OPACKFragment)

    /// Encoded form. Scalars: shortest integer (0x07…0x2F, then i8/i16/i32/i64), `real` as f64
    /// (0x36), `float` as f32 (0x35), inline lengths to 32 then 1/2/4/8-byte lengths, counted
    /// containers to 14 entries and 0xDF / 0xEF + 0x03 above — the forms the phone's own encoder
    /// chose in the captured frames. No object-table reference is written except those a
    /// `fragment` carries, which are renumbered for their position.
    func encoded() -> [UInt8] {
        var w = OPACKWriter()
        w.append(self)
        return w.bytes
    }

    /// Dictionary lookup by string key.
    subscript(key: String) -> OPACKValue? {
        guard case .dict(let pairs) = self else { return nil }
        return pairs.first { $0.key == .string(key) }?.value
    }

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var intValue: Int64? { if case .int(let n) = self { return n }; return nil }
    var dataValue: [UInt8]? { if case .data(let d) = self { return d }; return nil }
    var arrayValue: [OPACKValue]? { if case .array(let a) = self { return a }; return nil }
    var dictValue: [OPACKPair]? { if case .dict(let d) = self { return d }; return nil }

    /// Text for the window, `get vdp` and log lines: scalars in full (strings capped at 48
    /// characters), containers as a count.
    var text: String {
        switch self {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let n): return String(n)
        case .bigInt: return "int128"
        case .real(let f), .date(let f): return String(f)
        case .float(let f): return String(f)
        case .string(let s): return "\"\(s.count > 48 ? String(s.prefix(48)) + "…" : s)\""
        case .data(let d): return "data[\(d.count)]"
        case .uuid: return "uuid"
        case .array(let a): return "array[\(a.count)]"
        case .dict(let d): return "dict[\(d.count)]"
        case .fragment(let f): return "opack[\(f.bytes.count) B]"
        }
    }

    /// JSON-serialisable form for `get vdp` (scalars carry their value; everything else its text).
    var jsonObject: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let n): return n
        case .real(let f): return f
        case .float(let f): return Double(f)
        case .string(let s): return s
        default: return text
        }
    }
}

struct OPACKPair: Equatable, Sendable {
    var key: OPACKValue
    var value: OPACKValue
}

// MARK: - Fragments

/// One value's encoded bytes with its references renumbered from 0 (see the file header).
struct OPACKFragment: Equatable, Sendable {
    struct Ref: Equatable, Sendable {
        /// Offset of the reference item in `bytes`.
        var at: Int
        /// Encoded length of the reference item in `bytes`.
        var length: Int
        /// Index relative to the fragment's own first table entry.
        var index: Int
    }

    /// The value's bytes. Reference items are those listed in `refs`.
    let bytes: [UInt8]
    let refs: [Ref]
    /// Object-table entries the fragment appends when decoded.
    let tableCount: Int

    /// The fragment as a standalone document.
    func standalone() -> [UInt8] {
        var w = OPACKWriter()
        w.append(self)
        return w.bytes
    }

    /// The decoded value (for display; the fragment itself is what is sent).
    func decoded() throws -> OPACKValue { try OPACK.decode(standalone()) }
}

// MARK: - Writer

/// Builds one document, counting the object-table entries a decoder will have appended so that
/// fragments placed into it reference the right entries.
struct OPACKWriter {
    private(set) var bytes: [UInt8] = []
    private(set) var tableCount = 0

    init(capacity: Int = 0) { bytes.reserveCapacity(capacity) }

    private mutating func le<T: FixedWidthInteger>(_ v: T) {
        withUnsafeBytes(of: v.littleEndian) { bytes.append(contentsOf: $0) }
    }

    private mutating func length(_ base: UInt8, _ n: Int) {
        if n <= 32 { bytes.append(base + UInt8(n)) }
        else if n <= 0xFF { bytes.append(base + 0x21); bytes.append(UInt8(n)) }
        else if n <= 0xFFFF { bytes.append(base + 0x22); le(UInt16(n)) }
        else if n <= 0xFFFF_FFFF { bytes.append(base + 0x23); le(UInt32(n)) }
        else { bytes.append(base + 0x24); le(UInt64(n)) }
    }

    /// A reference item for table entry `index`, shortest form.
    static func reference(_ index: Int) -> [UInt8] {
        if index <= 0x20 { return [0xA0 + UInt8(index)] }
        if index <= 0xFF { return [0xC1, UInt8(index)] }
        if index <= 0xFFFF { return [0xC2, UInt8(index & 0xFF), UInt8(index >> 8)] }
        if index <= 0xFF_FFFF { return [0xC3, UInt8(index & 0xFF), UInt8((index >> 8) & 0xFF), UInt8(index >> 16)] }
        return [0xC4, UInt8(index & 0xFF), UInt8((index >> 8) & 0xFF), UInt8((index >> 16) & 0xFF), UInt8((index >> 24) & 0xFF)]
    }

    mutating func appendInt(_ n: Int64) {
        if (-1...39).contains(n) { bytes.append(UInt8(n + 8)); return }
        if let v = Int8(exactly: n) { bytes.append(0x30); le(v) }
        else if let v = Int16(exactly: n) { bytes.append(0x31); le(v) }
        else if let v = Int32(exactly: n) { bytes.append(0x32); le(v) }
        else { bytes.append(0x33); le(n) }
        tableCount += 1
    }

    mutating func appendString(_ s: String) {
        let u = Array(s.utf8)
        length(0x40, u.count)
        bytes.append(contentsOf: u)
        if !u.isEmpty { tableCount += 1 }
    }

    mutating func appendData(_ d: [UInt8]) {
        length(0x70, d.count)
        bytes.append(contentsOf: d)
        if d.count >= 2 { tableCount += 1 }
    }

    /// Open a dictionary of exactly `count` pairs (≤ 14: counted; above: 0xEF, close with `end()`).
    /// Returns whether `end()` must be called.
    @discardableResult
    mutating func beginDict(count: Int) -> Bool {
        bytes.append(count <= 14 ? 0xE0 + UInt8(count) : 0xEF)
        return count > 14
    }

    @discardableResult
    mutating func beginArray(count: Int) -> Bool {
        bytes.append(count <= 14 ? 0xD0 + UInt8(count) : 0xDF)
        return count > 14
    }

    mutating func end() { bytes.append(0x03) }

    /// Place a fragment: its bytes as received, references renumbered for this position.
    mutating func append(_ f: OPACKFragment) {
        let base = tableCount
        var cursor = 0
        for r in f.refs {
            bytes.append(contentsOf: f.bytes[cursor..<r.at])
            bytes.append(contentsOf: Self.reference(base + r.index))
            cursor = r.at + r.length
        }
        bytes.append(contentsOf: f.bytes[cursor...])
        tableCount += f.tableCount
    }

    mutating func append(_ v: OPACKValue) {
        switch v {
        case .null: bytes.append(0x04)
        case .bool(let b): bytes.append(b ? 0x01 : 0x02)
        case .int(let n): appendInt(n)
        case .bigInt(let raw):
            bytes.append(0x34)
            bytes.append(contentsOf: raw.prefix(16))
            if raw.count < 16 { bytes.append(contentsOf: [UInt8](repeating: 0, count: 16 - raw.count)) }
            tableCount += 1
        case .real(let f): bytes.append(0x36); le(f.bitPattern); tableCount += 1
        case .float(let f): bytes.append(0x35); le(f.bitPattern); tableCount += 1
        case .date(let f): bytes.append(0x06); le(f.bitPattern); tableCount += 1
        case .uuid(let u):
            bytes.append(0x05)
            bytes.append(contentsOf: u.prefix(16))
            if u.count < 16 { bytes.append(contentsOf: [UInt8](repeating: 0, count: 16 - u.count)) }
            tableCount += 1
        case .string(let s): appendString(s)
        case .data(let d): appendData(d)
        case .array(let items):
            let open = beginArray(count: items.count)
            for i in items { append(i) }
            if open { end() }
        case .dict(let pairs):
            let open = beginDict(count: pairs.count)
            for p in pairs { append(p.key); append(p.value) }
            if open { end() }
        case .fragment(let f): append(f)
        }
    }
}

// MARK: - Scanner / decoder

enum OPACK {
    /// Container nesting limit (Apple: 32).
    static let maxDepth = 32
    /// Ceiling on the memory one decode may produce. An object-table reference costs one byte on
    /// the wire and can repeat an item of any size, so the input length does not bound the output.
    /// (A 256 KiB message of small items that reference each other — a route — expands to several
    /// megabytes of values.)
    static let maxDecodedBytes = 32 * 1024 * 1024

    /// Why a buffer did not decode.
    enum Failure: Error, Equatable {
        /// The buffer ends inside an item (at this offset).
        case truncated(Int)
        /// A tag with no meaning in the table.
        case unknownTag(tag: UInt8, at: Int)
        /// A reference to an object-table entry that does not exist.
        case badReference(index: Int, at: Int)
        /// A 0x03 terminator where a value was required.
        case unexpectedTerminator(Int)
        /// More than `maxDepth` nested containers.
        case tooDeep(Int)
        /// A length that does not fit, or with its top bit set.
        case badLength(Int)
        /// The decoded value would exceed `maxDecodedBytes`.
        case tooLarge
        /// A complete value was decoded and this many bytes follow it.
        case trailingBytes(Int)
    }

    /// Decode exactly one value that fills `buf`.
    static func decode(_ buf: [UInt8]) throws -> OPACKValue {
        let scan = try OPACKScan(buf)
        if scan.end != buf.count { throw Failure.trailingBytes(buf.count - scan.end) }
        return try scan.value(0)
    }

    /// Decode one value from the start of `buf`; returns it with the number of bytes it occupied.
    static func decodePrefix(_ buf: [UInt8]) throws -> (value: OPACKValue, used: Int) {
        let scan = try OPACKScan(buf)
        return (try scan.value(0), scan.end)
    }

    /// Nesting depth of a value (a scalar is 0).
    static func depth(_ v: OPACKValue) -> Int {
        switch v {
        case .array(let items): return 1 + (items.map(depth).max() ?? 0)
        case .dict(let pairs): return 1 + (pairs.map { max(depth($0.key), depth($0.value)) }.max() ?? 0)
        default: return 0
        }
    }
}

/// The structure of one encoded document: every item in pre-order with its byte range. Built in
/// one pass without materialising values; values and fragments are produced on request.
struct OPACKScan {
    enum Kind: UInt8 {
        case null, bool, int, bigInt, float, real, date, uuid, string, cString, data, chunkedData, reference, array, dict
    }

    struct Item {
        var kind: Kind
        var tag: UInt8
        /// Byte range of the whole item (containers: through their last child / terminator).
        var start: Int
        var end: Int
        /// Scalars: the payload range (string / data bytes, number bytes).
        var payload: Range<Int>
        /// Index of the item after this item's subtree.
        var next: Int
        /// The object-table index this item was appended at, or -1.
        var table: Int
        /// `reference`: the table index named. Containers: the number of children / pairs.
        var count: Int
    }

    let buf: [UInt8]
    private(set) var items: [Item] = []
    /// Item index of each object-table entry.
    private(set) var table: [Int] = []
    /// Bytes the root item occupies.
    private(set) var end = 0

    init(_ buf: [UInt8]) throws {
        self.buf = buf
        items.reserveCapacity(min(buf.count / 3 + 4, 1 << 16))
        var at = 0
        guard try item(&at, depth: 0) else { throw OPACK.Failure.unexpectedTerminator(0) }
        end = at
    }

    private func need(_ at: Int, _ n: Int) throws {
        if n < 0 || n > buf.count - at { throw OPACK.Failure.truncated(min(at, buf.count)) }
    }

    private func uint(_ at: Int, _ width: Int) throws -> UInt64 {
        try need(at, width)
        var v: UInt64 = 0
        for i in 0..<width { v |= UInt64(buf[at + i]) << (8 * UInt64(i)) }
        return v
    }

    /// A length field of `width` bytes. Apple rejects an 8-byte length with its top bit set.
    private func length(_ at: Int, _ width: Int) throws -> Int {
        let n = try uint(at, width)
        if n > UInt64(Int64.max) { throw OPACK.Failure.badLength(at) }
        return Int(n)
    }

    /// Header length and payload length of a data item whose tag (0x70..=0x94) is at `at`.
    private func dataHead(_ at: Int, _ tag: UInt8) throws -> (head: Int, len: Int) {
        switch tag {
        case 0x70...0x90: return (1, Int(tag - 0x70))
        case 0x91: return (2, try length(at + 1, 1))
        case 0x92: return (3, try length(at + 1, 2))
        case 0x93: return (5, try length(at + 1, 4))
        default: return (9, try length(at + 1, 8))
        }
    }

    private mutating func leaf(_ kind: Kind, _ tag: UInt8, start: Int, payload: Range<Int>, end: Int, remember: Bool, count: Int = 0) {
        var t = -1
        if remember { t = table.count; table.append(items.count) }
        items.append(Item(kind: kind, tag: tag, start: start, end: end, payload: payload, next: items.count + 1, table: t, count: count))
    }

    /// One item at `at`. Returns false for the 0x03 terminator (consumed).
    private mutating func item(_ at: inout Int, depth: Int) throws -> Bool {
        let start = at
        try need(at, 1)
        let tag = buf[at]
        func fixed(_ n: Int) throws -> Range<Int> { try need(start + 1, n); return (start + 1)..<(start + 1 + n) }
        switch tag {
        case 0x01, 0x02:
            leaf(.bool, tag, start: start, payload: start..<start, end: start + 1, remember: false)
        case 0x03:
            at = start + 1
            return false
        case 0x04:
            leaf(.null, tag, start: start, payload: start..<start, end: start + 1, remember: false)
        case 0x05:
            let p = try fixed(16)
            leaf(.uuid, tag, start: start, payload: p, end: p.upperBound, remember: true)
        case 0x06:
            let p = try fixed(8)
            leaf(.date, tag, start: start, payload: p, end: p.upperBound, remember: true)
        case 0x07...0x2F:
            leaf(.int, tag, start: start, payload: start..<start, end: start + 1, remember: false)
        case 0x30...0x33:
            let width = 1 << Int(tag - 0x30)
            let p = try fixed(width)
            let raw = try uint(p.lowerBound, width)
            let v: Int64
            switch width {
            case 1: v = Int64(Int8(truncatingIfNeeded: raw))
            case 2: v = Int64(Int16(truncatingIfNeeded: raw))
            case 4: v = Int64(Int32(truncatingIfNeeded: raw))
            default: v = Int64(bitPattern: raw)
            }
            leaf(.int, tag, start: start, payload: p, end: p.upperBound, remember: !(-1...39).contains(v))
        case 0x34:
            let p = try fixed(16)
            let lo = try uint(p.lowerBound, 8), hi = try uint(p.lowerBound + 8, 8)
            // In -1..=39 when the 128-bit value is: hi all-zero with lo <= 39, or all ones.
            let small = (hi == 0 && lo <= 39) || (hi == UInt64.max && lo == UInt64.max)
            leaf(.bigInt, tag, start: start, payload: p, end: p.upperBound, remember: !small)
        case 0x35:
            let p = try fixed(4)
            leaf(.float, tag, start: start, payload: p, end: p.upperBound, remember: true)
        case 0x36:
            let p = try fixed(8)
            leaf(.real, tag, start: start, payload: p, end: p.upperBound, remember: true)
        case 0x40...0x64:
            let head: Int, len: Int
            switch tag {
            case 0x40...0x60: (head, len) = (1, Int(tag - 0x40))
            case 0x61: (head, len) = (2, try length(start + 1, 1))
            case 0x62: (head, len) = (3, try length(start + 1, 2))
            case 0x63: (head, len) = (5, try length(start + 1, 4))
            default: (head, len) = (9, try length(start + 1, 8))
            }
            try need(start + head, len)
            let p = (start + head)..<(start + head + len)
            leaf(.string, tag, start: start, payload: p, end: p.upperBound, remember: len != 0)
        case 0x6F:
            var e = start + 1
            while e < buf.count, buf[e] != 0 { e += 1 }
            if e >= buf.count { throw OPACK.Failure.truncated(buf.count) }
            leaf(.cString, tag, start: start, payload: (start + 1)..<e, end: e + 1, remember: e != start + 1)
        case 0x70...0x94:
            let (head, len) = try dataHead(start, tag)
            try need(start + head, len)
            let p = (start + head)..<(start + head + len)
            leaf(.data, tag, start: start, payload: p, end: p.upperBound, remember: len >= 2)
        case 0x9F:
            var c = start + 1
            var total = 0
            while true {
                try need(c, 1)
                let t = buf[c]
                if t == 0x03 { c += 1; break }
                guard (0x70...0x94).contains(t) else { throw OPACK.Failure.unknownTag(tag: t, at: c) }
                let (head, len) = try dataHead(c, t)
                try need(c + head, len)
                c += head + len
                total += len
            }
            leaf(.chunkedData, tag, start: start, payload: (start + 1)..<(c - 1), end: c, remember: total >= 2, count: total)
        case 0xA0...0xC4:
            let index: Int, e: Int
            if tag <= 0xC0 { index = Int(tag - 0xA0); e = start + 1 } else {
                let width = Int(tag - 0xC0)
                index = Int(try uint(start + 1, width))
                e = start + 1 + width
            }
            if index >= table.count { throw OPACK.Failure.badReference(index: index, at: start) }
            leaf(.reference, tag, start: start, payload: start..<start, end: e, remember: false, count: index)
        case 0xD0...0xDF, 0xE0...0xEF:
            if depth >= OPACK.maxDepth { throw OPACK.Failure.tooDeep(start) }
            let isDict = tag >= 0xE0
            let open = tag == 0xDF || tag == 0xEF
            let counted = open ? -1 : Int(tag & 0x0F)
            let me = items.count
            items.append(Item(kind: isDict ? .dict : .array, tag: tag, start: start, end: start + 1, payload: start..<start,
                              next: me + 1, table: -1, count: 0))
            at = start + 1
            var n = 0
            while n != counted {
                let keyAt = at
                if try !item(&at, depth: depth + 1) {
                    if open { break }
                    throw OPACK.Failure.unexpectedTerminator(keyAt)
                }
                if isDict {
                    let valueAt = at
                    if try !item(&at, depth: depth + 1) { throw OPACK.Failure.unexpectedTerminator(valueAt) }
                }
                n += 1
            }
            items[me].end = at
            items[me].next = items.count
            items[me].count = n
            return true
        default:
            throw OPACK.Failure.unknownTag(tag: tag, at: start)
        }
        at = items[items.count - 1].end
        return true
    }

    // MARK: Navigation

    /// The children of an array item, or the alternating key / value items of a dictionary item.
    func children(_ i: Int) -> [Int] {
        var out: [Int] = []
        var c = i + 1
        let stop = items[i].next
        while c < stop { out.append(c); c = items[c].next }
        return out
    }

    /// `(key item, value item)` pairs of a dictionary item; [] for anything else.
    func pairs(_ i: Int) -> [(key: Int, value: Int)] {
        guard items[i].kind == .dict else { return [] }
        let c = children(i)
        return stride(from: 0, to: c.count - 1, by: 2).map { (c[$0], c[$0 + 1]) }
    }

    /// The item a reference names (references are followed); other items are themselves.
    func resolved(_ i: Int) -> Int {
        items[i].kind == .reference ? table[items[i].count] : i
    }

    /// The value item of a dictionary item for a string key.
    func member(_ dict: Int, _ key: String) -> Int? {
        let want = Array(key.utf8)
        for p in pairs(dict) {
            let k = items[resolved(p.key)]
            if (k.kind == .string || k.kind == .cString), buf[k.payload].elementsEqual(want) { return p.value }
        }
        return nil
    }

    /// An integer item's value (references followed); nil for anything else or beyond Int64.
    func int(_ i: Int) -> Int64? {
        let it = items[resolved(i)]
        guard it.kind == .int else { return nil }
        if it.payload.isEmpty { return Int64(it.tag) - 8 }
        var raw: UInt64 = 0
        for (n, b) in buf[it.payload].enumerated() { raw |= UInt64(b) << (8 * UInt64(n)) }
        switch it.payload.count {
        case 1: return Int64(Int8(truncatingIfNeeded: raw))
        case 2: return Int64(Int16(truncatingIfNeeded: raw))
        case 4: return Int64(Int32(truncatingIfNeeded: raw))
        default: return Int64(bitPattern: raw)
        }
    }

    /// A string item's text (references followed); nil for anything else.
    func string(_ i: Int) -> String? {
        let it = items[resolved(i)]
        guard it.kind == .string || it.kind == .cString else { return nil }
        return String(decoding: buf[it.payload], as: UTF8.self)
    }

    /// A data item's bytes (references followed, chunks joined); nil for anything else.
    func data(_ i: Int) -> [UInt8]? {
        let it = items[resolved(i)]
        switch it.kind {
        case .data: return Array(buf[it.payload])
        case .chunkedData: return chunks(it)
        default: return nil
        }
    }

    private func chunks(_ it: Item) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(it.count)
        var c = it.payload.lowerBound
        while c < it.payload.upperBound {
            // Lengths were validated by the scan.
            let t = buf[c]
            var head = 1, len = Int(t &- 0x70)
            if t > 0x90 {
                let width = [1, 2, 4, 8][Int(t - 0x91)]
                head = 1 + width
                len = 0
                for n in 0..<width { len |= Int(buf[c + 1 + n]) << (8 * n) }
            }
            out.append(contentsOf: buf[(c + head)..<(c + head + len)])
            c += head + len
        }
        return out
    }

    // MARK: Values

    /// Materialise item `i` (references expanded), within `OPACK.maxDecodedBytes`.
    func value(_ i: Int) throws -> OPACKValue {
        var budget = OPACK.maxDecodedBytes
        return try value(i, &budget)
    }

    private func charge(_ bytes: Int, _ budget: inout Int) throws {
        // Every value costs a fixed overhead so an array of references to a small item is bounded too.
        let cost = bytes + 16
        if cost > budget { throw OPACK.Failure.tooLarge }
        budget -= cost
    }

    private func value(_ i: Int, _ budget: inout Int) throws -> OPACKValue {
        let it = items[i]
        switch it.kind {
        case .null: return .null
        case .bool: return .bool(it.tag == 0x01)
        case .int:
            try charge(0, &budget)
            return .int(int(i) ?? 0)
        case .bigInt:
            try charge(16, &budget)
            let raw = Array(buf[it.payload])
            // Fits Int64 when the high half is the sign extension of the low half.
            var lo: UInt64 = 0, hi: UInt64 = 0
            for n in 0..<8 { lo |= UInt64(raw[n]) << (8 * UInt64(n)); hi |= UInt64(raw[8 + n]) << (8 * UInt64(n)) }
            let small = Int64(bitPattern: lo)
            if (hi == 0 && small >= 0) || (hi == UInt64.max && small < 0) { return .int(small) }
            return .bigInt(raw)
        case .float:
            try charge(8, &budget)
            var raw: UInt32 = 0
            for (n, b) in buf[it.payload].enumerated() { raw |= UInt32(b) << (8 * UInt32(n)) }
            return .float(Float(bitPattern: raw))
        case .real, .date:
            try charge(8, &budget)
            var raw: UInt64 = 0
            for (n, b) in buf[it.payload].enumerated() { raw |= UInt64(b) << (8 * UInt64(n)) }
            return it.kind == .real ? .real(Double(bitPattern: raw)) : .date(Double(bitPattern: raw))
        case .uuid:
            try charge(16, &budget)
            return .uuid(Array(buf[it.payload]))
        case .string, .cString:
            try charge(it.payload.count, &budget)
            return .string(String(decoding: buf[it.payload], as: UTF8.self))
        case .data:
            try charge(it.payload.count, &budget)
            return .data(Array(buf[it.payload]))
        case .chunkedData:
            try charge(it.count, &budget)
            return .data(chunks(it))
        case .reference:
            return try value(table[it.count], &budget)
        case .array:
            try charge(0, &budget)
            var out: [OPACKValue] = []
            out.reserveCapacity(it.count)
            var c = i + 1
            while c < it.next { out.append(try value(c, &budget)); c = items[c].next }
            return .array(out)
        case .dict:
            try charge(0, &budget)
            var out: [OPACKPair] = []
            out.reserveCapacity(it.count)
            var c = i + 1
            while c < it.next {
                let k = try value(c, &budget)
                c = items[c].next
                let v = try value(c, &budget)
                c = items[c].next
                out.append(OPACKPair(key: k, value: v))
            }
            return .dict(out)
        }
    }

    // MARK: Fragments

    /// Item `i` as a fragment: its bytes as received. A reference to an entry defined inside the
    /// item is renumbered; a reference to an entry defined before the item is replaced, at its
    /// first use, by that entry's own bytes (later uses reference the copy).
    func fragment(_ i: Int) -> OPACKFragment {
        let root = items[i]
        var out: [UInt8] = []
        out.reserveCapacity(root.end - root.start)
        var refs: [OPACKFragment.Ref] = []
        /// Original table index → index relative to the fragment.
        var local: [Int: Int] = [:]
        var count = 0
        var cursor = root.start
        var c = i
        while c < root.next {
            let it = items[c]
            if it.kind == .reference {
                out.append(contentsOf: buf[cursor..<it.start])
                cursor = it.end
                if let l = local[it.count] {
                    let enc = OPACKWriter.reference(l)
                    refs.append(.init(at: out.count, length: enc.count, index: l))
                    out.append(contentsOf: enc)
                } else {
                    // Defined before the fragment: a table entry is always a scalar item.
                    let def = items[table[it.count]]
                    out.append(contentsOf: buf[def.start..<def.end])
                    local[it.count] = count
                    count += 1
                }
            } else if it.table >= 0 {
                local[it.table] = count
                count += 1
            }
            c += 1
        }
        out.append(contentsOf: buf[cursor..<root.end])
        return OPACKFragment(bytes: out, refs: refs, tableCount: count)
    }
}
