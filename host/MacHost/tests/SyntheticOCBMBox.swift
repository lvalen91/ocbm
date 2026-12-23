// SyntheticOCBMBox — an in-process stand-in for the box end of the OCBM bulk pipe.
//
// Conforms to `RawBulkTransport`, so `OCBMClient(transport: box)` talks to it exactly as it talks to
// `USBTransport`. It models the parts of ocbmd/carplayd the host-side state machines depend on:
//   - CT_HELLO      -> CT_HELLO_ACK (with `caps`)
//   - CT_SUBSCRIBE  -> the payload after the opcode becomes the "config file" (what ocbmd writes and
//                      carplayd hashes); the current projection mode is announced again
//   - CT_STOP       -> config file cleared
// and it plays scripted box->host frames: CH_CTRL, CH_METADATA (including the accessory-feed records
// iapStart / iapStop / iapTxResult), CH_RTSP (RS_OPEN carrying the CRC of the stored config file, as
// carplayd reports it). CH_IAP_TX messages are recorded and, with `iapTxVerdict` set, answered.
// CH_DATASTREAM is modelled as carplayd's DataStream relay: `openDataStream` / `phoneSends` /
// `closeDataStream` play DS_OPEN / DS_DATA / DS_CLOSE; host DS_DATA messages are reassembled from
// the seam bytes and either recorded as written to the phone (stream open) or refused with DS_ERR.
//
// Box->host bytes are delivered on a private serial queue, the analogue of the transport read queue;
// never on the caller's thread and never from inside `writeBulk`.

import Foundation
import Synchronization

final class SyntheticOCBMBox: RawBulkTransport, @unchecked Sendable {

    struct State {
        var started = false
        var stopCount = 0
        /// Bytes after the opcode of the last accepted SUBSCRIBE; nil when none is held.
        var configFile: [UInt8]?
        var subscribeCount = 0
        var helloCount = 0
        var stopFrames = 0
        var projMode: UInt8 = OCBM.pmNone
        /// Every reassembled host->box frame, in order.
        var received: [OCBMFrame] = []
    }

    private let state = Mutex<State>(State())
    private let readQueue = DispatchQueue(label: "synthetic-ocbm-box.read")
    private let reassembler = OCBMReassembler()   // touched only inside `writeLock`
    private var dsFrames = DSFrameBuf()           // touched only inside `writeLock`
    private let dataStreams = Mutex<DataStreams>(DataStreams())

    struct DataStreams {
        var open: Set<UInt32> = []
        /// Host DS_DATA messages written "to the phone", in order.
        var toPhone: [DSData] = []
        var refused: [(stream: UInt32, code: UInt8)] = []
    }
    private let writeLock = NSLock()
    private var handler: (([UInt8]) -> Void)?

    /// Capability bits placed in CT_HELLO_ACK. Set before `connect()`.
    var caps: UInt32 = 0
    /// When false the box stays silent on CT_HELLO (a box still booting). Set before `connect()`.
    var answersHello = true
    /// Whether a host write "reaches the wire". Receives the framed bytes. Set before `connect()`.
    var writeDecider: ([UInt8]) -> Bool = { _ in true }

    // MARK: RawBulkTransport

    func writeBulk(_ bytes: [UInt8]) -> Bool {
        guard writeDecider(bytes) else { return false }
        writeLock.lock()
        reassembler.push(bytes)
        var frames: [OCBMFrame] = []
        while let f = reassembler.next() { frames.append(f) }
        writeLock.unlock()
        var relayed: [[UInt8]] = []
        writeLock.lock()
        for f in frames where f.channel == OCBM.chDatastream {
            dsFrames.push(f.payload)
            while let m = dsFrames.next() { relayed.append(m) }
        }
        writeLock.unlock()
        for f in frames { handle(f) }
        for m in relayed { handleDataStream(m) }
        return true
    }

    func setReadHandler(_ handler: @escaping ([UInt8]) -> Void) { self.handler = handler }
    func start() { state.withLock { $0.started = true } }
    func stop() { state.withLock { $0.stopCount += 1 } }

    // MARK: Observed state

    var snapshot: State { state.withLock { $0 } }
    var configFile: [UInt8]? { state.withLock { $0.configFile } }
    var subscribeCount: Int { state.withLock { $0.subscribeCount } }
    /// carplayd's RS_OPEN `cfg_crc`: CRC-32 of the config file, 0 when none is held.
    var cfgCRC: UInt32 { state.withLock { $0.configFile.map { CRC32.compute($0) } ?? 0 } }

    // MARK: Scripted box->host frames

    /// Deliver one whole frame on `channel` to the host.
    func play(channel: UInt16, _ payload: [UInt8]) {
        let framed = OCBM.frame(channel: channel, flags: OCBM.fSom | OCBM.fEom, seq: 0, payload: payload)
        readQueue.async { [weak self] in self?.handler?(framed) }
    }

    func playCtrl(_ payload: [UInt8]) { play(channel: OCBM.chCtrl, payload) }
    func playMetadata(_ payload: [UInt8]) { play(channel: OCBM.chMetadata, payload) }

    /// Change the projection owner and announce it (CT_PROJ_MODE).
    func setProjMode(_ mode: UInt8) {
        state.withLock { $0.projMode = mode }
        playCtrl([OCBM.ctProjMode, mode])
    }

    /// RS_OPEN on the SETUP control relay, carrying the CRC of the config file now held.
    func playRelayOpen(conn: UInt32, wireless: Bool = false) {
        let crc = cfgCRC
        var m: [UInt8] = [OCBM.rsOpen]
        for v in [conn, UInt32(0)] { for i in 0..<4 { m.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) } }
        m.append(OCBM.rsVer)
        m.append(wireless ? OCBM.openFlagWireless : 0)
        for i in 0..<4 { m.append(UInt8((crc >> (8 * UInt32(i))) & 0xFF)) }
        m.append(contentsOf: [0, 0, 0, 0])   // ctx_len = 0
        play(channel: OCBM.chRtsp, OCBMControlRelay.frameMsg(m))
    }

    /// One META_JSON record on CH_METADATA, seam-framed as the box frames it.
    func playMetaJSON(_ json: String) {
        playMetadata(MetaSeamDeframer.frame(marker: 0x02, payload: Array(json.utf8)))
    }

    /// `iapStart` for 0xFFFA StartLocationInformation (`iap2_core::metadata::iap_start`).
    func playIapStartLocation(selectors: [Int], intervalMinMs: [Int: Int] = [:]) {
        let sel = selectors.map(String.init).joined(separator: ",")
        let iv = intervalMinMs.keys.sorted().map { "\"\($0)\":\(intervalMinMs[$0]!)" }.joined(separator: ",")
        playMetaJSON("{\"kind\":\"iapStart\",\"id\":65530,\"feed\":\"location\",\"selectors\":[\(sel)],\"intervalMinMs\":{\(iv)}}")
    }

    /// `iapStop` for 0xFFFC StopLocationInformation.
    func playIapStopLocation() {
        playMetaJSON("{\"kind\":\"iapStop\",\"id\":65532,\"feed\":\"location\"}")
    }

    /// `iapTxResult` (`iap2_core::iap_tx::result_json`).
    func playIapTxResult(id: UInt16, ok: Bool, why: String = "") {
        playMetaJSON("{\"kind\":\"iapTxResult\",\"id\":\(id),\"ok\":\(ok),\"why\":\"\(why)\"}")
    }

    /// Verdict for each CH_IAP_TX message, answered with one `iapTxResult` (nil closure = no
    /// answer). Arguments: message id, TLV body. Returns the `why` token, "" = ok.
    /// Set before `connect()`.
    var iapTxVerdict: ((UInt16, [UInt8]) -> String)?

    /// CH_IAP_TX payloads received, in order (`[msg id u16 BE][TLV body]`).
    var iapTxPayloads: [[UInt8]] {
        state.withLock { $0.received.filter { $0.channel == OCBM.chIapTx }.map(\.payload) }
    }

    // MARK: DataStream relay (CH_DATASTREAM)

    private func playDS(_ msg: [UInt8], chunk: Int = OCBM.maxPayload) {
        // ocbmd chunks the seam bytes; chunk boundaries are arbitrary.
        let framed = DSFrameBuf.frame(msg)
        var i = 0
        while i < framed.count {
            let end = min(i + chunk, framed.count)
            play(channel: OCBM.chDatastream, Array(framed[i..<end]))
            i = end
        }
    }

    /// The phone opened a relayed type-130 stream: DS_OPEN.
    func openDataStream(_ stream: UInt32, session: UInt32 = 1, clientType: String) {
        dataStreams.withLock { _ = $0.open.insert(stream) }
        var m: [UInt8] = [OCBM.dsOpen]
        for v in [stream, session] { for s in [24, 16, 8, 0] { m.append(UInt8(truncatingIfNeeded: v >> UInt32(s))) } }
        m.append(contentsOf: Array(clientType.uppercased().utf8))
        playDS(m)
    }

    /// One RCS message from the phone on `stream` (`asyn` / `comm`, as the phone sends): DS_DATA.
    func phoneSends(_ stream: UInt32, _ payload: [UInt8], kind: [UInt8] = DSData.kindAsyn, chunk: Int = OCBM.maxPayload) {
        playDS(DSData(stream: stream, kind: kind, type: DSData.typeComm, payload: payload).message, chunk: chunk)
    }

    func closeDataStream(_ stream: UInt32) {
        dataStreams.withLock { _ = $0.open.remove(stream) }
        var m: [UInt8] = [OCBM.dsClose]
        for s in [24, 16, 8, 0] { m.append(UInt8(truncatingIfNeeded: stream >> UInt32(s))) }
        m.append(0)
        playDS(m)
    }

    /// What the host has sent on the relay so far.
    var dataStreamState: DataStreams { dataStreams.withLock { $0 } }

    private func handleDataStream(_ msg: [UInt8]) {
        var code: UInt8?
        var stream: UInt32 = 0
        if case .data(let d)? = DSMessage.parse(msg) {
            stream = d.stream
            let known = [DSData.kindAsyn, DSData.kindSync, DSData.kindRply].contains(d.kind)
            code = dataStreams.withLock { s -> UInt8? in
                if !known { return OCBM.dsErrMalformed }
                if !s.open.contains(d.stream) { return OCBM.dsErrNoStream }
                s.toPhone.append(d)
                return nil
            }
        } else {
            code = OCBM.dsErrMalformed
        }
        if let code {
            dataStreams.withLock { $0.refused.append((stream, code)) }
            var m: [UInt8] = [OCBM.dsErr]
            for s in [24, 16, 8, 0] { m.append(UInt8(truncatingIfNeeded: stream >> UInt32(s))) }
            m.append(code)
            playDS(m)
        }
    }

    /// Block until every frame played so far has been handed to the host's read handler.
    func drain() { readQueue.sync {} }

    // MARK: Host->box handling

    private func handle(_ f: OCBMFrame) {
        state.withLock { $0.received.append(f) }
        if f.channel == OCBM.chIapTx, let verdict = iapTxVerdict {
            guard f.payload.count >= 2 else { playIapTxResult(id: 0, ok: false, why: "malformed"); return }
            let id = UInt16(f.payload[0]) << 8 | UInt16(f.payload[1])
            let why = verdict(id, Array(f.payload[2...]))
            playIapTxResult(id: id, ok: why.isEmpty, why: why)
            return
        }
        guard f.channel == OCBM.chCtrl, let op = f.payload.first else { return }
        switch op {
        case OCBM.ctHello:
            state.withLock { $0.helloCount += 1 }
            guard answersHello else { return }
            var ack: [UInt8] = [OCBM.ctHelloAck, OCBM.version]
            for i in 0..<4 { ack.append(UInt8((caps >> (8 * UInt32(i))) & 0xFF)) }
            playCtrl(ack)
        case OCBM.ctSubscribe:
            let mode = state.withLock { s -> UInt8 in
                s.configFile = Array(f.payload.dropFirst())
                s.subscribeCount += 1
                return s.projMode
            }
            playCtrl([OCBM.ctProjMode, mode])
        case OCBM.ctStop:
            state.withLock { $0.stopFrames += 1; $0.configFile = nil }
        default:
            break
        }
    }
}
