// OCBMClient.swift — the host-side OCBM session controller (replaces the riddlebox AdapterProtocol).
//
// Ties the pieces together: it drives a raw USB bulk pipe (via `RawBulkTransport`, which the existing
// IOKit `USBTransport` adapts to), frames/reassembles OCBM (OCBMFraming), runs the docs/carplay/02_SESSION_LIFECYCLE.md host role
// (HELLO → SUBSCRIBE → ~1 Hz HEARTBEAT → STOP), and routes CH_VIDEO/CH_MEDIA_AUDIO to the decrypt layer
// (OCBMAVDecrypt) whose plaintext A/V feeds the VideoToolbox decoder + audio player. This is the host
// counterpart of the box's `ocbmd` + `ocbm-host avdec`, now inside a real macOS app.
//
// Being the "host app" in the committed model, SUBSCRIBE is what commands the box IDLE→projection→ARM;
// the heartbeat keeps the session alive; STOP (or app exit / heartbeat lapse) tears it down.

import Foundation
import os
import Synchronization

/// Minimal raw bulk pipe the client needs. `USBTransport` provides this over the claimed OCBM interface.
protocol RawBulkTransport: AnyObject {
    /// Write raw bytes to the OUT bulk endpoint (a full framed OCBM frame). Returns success.
    @discardableResult func writeBulk(_ bytes: [UInt8]) -> Bool
    /// Register a callback invoked on the read queue with each raw bulk IN chunk.
    func setReadHandler(_ handler: @escaping ([UInt8]) -> Void)
    func start()
    func stop()
}

/// Outcome of a UI-facing send, delivered once on the main queue (C3). Distinguishes the three ways a
/// control can end up: it reached the wire (`sent`); it was silently swallowed because the box has no
/// session yet, so it never left the host (`droppedNotSubscribed`); or the USB bulk write itself failed
/// (`writeFailed`). The Controls UI reports each differently instead of always claiming "sent".
enum SendOutcome: Sendable { case sent; case droppedNotSubscribed; case writeFailed }

protocol OCBMClientDelegate: AnyObject {
    func ocbmSessionEvent(present: Bool)          // box CT_SESSION_EVENT
    func ocbmDidUpdateStats(video: (ok: UInt64, fail: UInt64), audio: (ok: UInt64, fail: UInt64))
    /// HELLO went unanswered through the fast retry phase (~15 s) — the box is absent or still
    /// booting. Retries continue in the background; this is the UI's cue to say "box not ready"
    /// instead of the misleading "waiting for phone". (#34)
    func ocbmBoxNotReady()
    func ocbmMfiTestSignerUnavailable()
    /// Truthful phone presence from the box (SEV_PHONE_*): the supervisor scans the adapter's
    /// phone-facing bus every second, so this arrives within ~1–2 s of a plug/unplug — the UI can
    /// say "waiting for phone" immediately instead of a 20 s no-A/V watchdog. (2026-07-12)
    func ocbmPhonePresence(present: Bool)
}

extension OCBMClientDelegate {
    func ocbmMfiTestSignerUnavailable() {}
}

// Thread-safety: `subscribed`/heartbeat/helloLoop state is confined to `queue`; `seq` is guarded by
// `sendLock` (send() is callable from both `queue` and `aaWriteQueue`, see its doc comment); the read
// path (reasm, av) runs on the transport's read queue and shares no mutable state with the above.
final class OCBMClient: @unchecked Sendable {
    private let transport: RawBulkTransport
    private let reasm = OCBMReassembler()
    let av = OCBMAVDecrypt()
    weak var delegate: OCBMClientDelegate?

    private let log = Logger(subsystem: "com.carlink.ocbm", category: "client")
    private var seq: UInt32 = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "carplay-host.ocbm", qos: .userInteractive)
    /// Android Auto CH_IP writes run here, NOT on `queue`, so an AA backlog does not delay the 1 Hz
    /// heartbeat's DISPATCH.
    ///
    /// CORRECTION (2026-08-25): this does NOT decouple them on the wire, and the previous comment
    /// claiming AA writes "can never delay the heartbeat" was wrong. Both queues funnel into
    /// USBTransport's single serial `writeQueue.sync`, where one write can occupy up to
    /// `rawWriteCompletionTimeoutMs` (1500 ms). ~7 stalled AA frames therefore starve the heartbeat
    /// past ocbmd's 10 s `HEARTBEAT_GRACE`, and the box declares the host gone — which tears down the
    /// CH_IP relay and bounces the phone. AA is the first workload that writes at this rate (per-frame
    /// video + audio ACKs, 50+/s); CarPlay barely writes, which is why only AA exposes it.
    /// `writeStallMs` below exists to make that visible instead of silent.
    private let aaWriteQueue = DispatchQueue(label: "carplay-host.ocbm.aa", qos: .userInitiated)
    private var subscribed = false

    // Last-logged decrypt tallies, so the 1 Hz heartbeat only emits a line when they change.
    private var lastVideoOK: UInt64 = 0, lastVideoFail: UInt64 = 0
    private var lastAudioOK: UInt64 = 0, lastAudioFail: UInt64 = 0
    private var lastAltOK: UInt64 = 0, lastAltFail: UInt64 = 0

    /// The ephemeral session config (YAML) pushed on SUBSCRIBE. Sent verbatim; the box stores it.
    var sessionConfig: Data = Data()
    /// The structured twin of `sessionConfig` — the same `VehicleConfig` the YAML was rendered from.
    /// Handed to `ConfigIntegrity` when a SUBSCRIBE actually lands (2026-09-05), so "what we pushed"
    /// is what the box was last TOLD, not what the settings form currently shows. Kept next to the
    /// bytes so the two cannot drift: every path that assigns one assigns the other.
    var sessionConfigStructured: VehicleConfig?

    /// What the box holds: the config tail of the last SUBSCRIBE whose write succeeded.
    struct PushedConfig: Sendable {
        /// Exact bytes after `ctSubscribe` (`OCBM.subscribeConfig`) — the box's config file content.
        let bytes: [UInt8]
        /// CRC-32 of `bytes`; equals the box's RS_OPEN `cfg_crc` while that config is in force.
        let crc: UInt32
        /// The `VehicleConfig` `bytes` was rendered from.
        let structured: VehicleConfig?
    }
    private let pushedBox = Mutex<PushedConfig?>(nil)
    /// Nil until a SUBSCRIBE lands on the current link, and again after disconnect. Thread-safe.
    /// `sessionConfig` can be newer than this while a Save is held back (`repushConfig`).
    var pushedConfig: PushedConfig? { pushedBox.withLock { $0 } }
    /// A Save arrived while a CarPlay mode owned the box and has not been sent. Confined to `queue`.
    private var configHeldBack = false

    /// Raw CH_METADATA payload chunks (box-forwarded inbound /command plists) — the Metadata window's
    /// feed. Invoked on the transport read queue; the consumer (MetadataStore) is thread-safe.
    var onMetadata: (([UInt8]) -> Void)?

    /// Raw CH_RTSP payload chunks — the app-driven SETUP control relay's seam feed (plan P3). Invoked on
    /// the transport read queue; the consumer (OCBMControlRelay) reassembles + authors. Nil (default) when
    /// app-driven SETUP is off, so the box's local response is what the phone sees (box-driven fallback).
    var onControlRelay: (([UInt8]) -> Void)?
    /// CH_DATASTREAM payload bytes (relayed CarPlay DataStreams), on the read queue. The app wires it
    /// to `DataStreamRelay.feed`. `@Sendable`: never main-actor isolated (see `DataStreamRelay.onOpen`).
    var onDataStream: (@Sendable ([UInt8]) -> Void)?

    /// CH_IP stream-mux inbound (used by the Android Auto transport, which rides CH_IP to reach the
    /// box's aa-bridge). Called per IP_DATA sub-frame with (conn id, bytes); an empty payload signals
    /// IP_CLOSE for that id. INVOKED on the transport read queue — but unlike the other `on*`
    /// callbacks (set once before `connect()`), this one and `onIpWriteFailed` are (re)ASSIGNED
    /// mid-session by `AAOCBMTransport.init` (`AASession.swift`), reached off the transport read queue
    /// via `onProjectionMode → Task { @MainActor … } → startAAOverOCBM` with no synchronization against
    /// a concurrent read-queue call — a genuine data race on the stored closure (func ptr + context
    /// word), caught the same way `projMode` was. Lock-guarded like `projMode` for the same reason.
    var onIpData: ((UInt16, [UInt8]) -> Void)? {
        get { ipCallbackLock.lock(); defer { ipCallbackLock.unlock() }; return _onIpData }
        set { ipCallbackLock.lock(); _onIpData = newValue; ipCallbackLock.unlock() }
    }
    private var _onIpData: ((UInt16, [UInt8]) -> Void)?
    private let ipCallbackLock = NSLock()

    /// The box raises the gate for type-100 input SETUP or SCO and lowers it on teardown.
    /// The revision lets the main actor discard notifications superseded during its queue hop.
    var onUplinkGate: (@Sendable (OCBM.MicUplinkGate?, UInt64) -> Void)?
    var supportsHostMicEld = false

    // AVAudioEngine delivers 100 ms batches (three or four AUs). Allow a full batch
    // plus two frames of dispatch jitter, with one 30 ms frame of start-up buffering.
    private static let micEldInterval: DispatchTimeInterval = .milliseconds(30)
    private static let micEldQueueLimit = 6

    private struct MicEldStats {
        var sent = 0
        var failed = 0
        var overflow = 0
        var highWater = 0
        var late = 0
        var maxLateMs: UInt64 = 0
        var maxWriteMs: UInt64 = 0
    }

    private struct MicGateChange {
        let revision: UInt64
        let ended: (generation: UInt32, stats: MicEldStats, flushed: Int)?
    }

    private struct MicEldFrame {
        let bytes: [UInt8]
        let flags: UInt8
    }

    private struct MicUplinkState {
        var connected = false
        var acceptsGate = false
        var hostEld = false
        var gate: OCBM.MicUplinkGate?
        var revision: UInt64 = 0
        var pending: [MicEldFrame] = []
        var draining = false
        var nextDeadline: DispatchTime?
        var reportAfter = DispatchTime.distantFuture
        var stats = MicEldStats()

        mutating func setGate(_ newGate: OCBM.MicUplinkGate?) -> MicGateChange? {
            guard gate != newGate else { return nil }
            let ended = gate?.generation.map { (generation: $0, stats: stats, flushed: pending.count) }
            gate = newGate
            revision &+= 1
            pending.removeAll(keepingCapacity: true)
            draining = false
            nextDeadline = nil
            reportAfter = .now() + .seconds(1)
            stats = MicEldStats()
            return MicGateChange(revision: revision, ended: ended)
        }
    }
    private let micUplink = Mutex(MicUplinkState())

    /// CH_MIC frames shipped since launch (one per `sendMicPCM` call — MicCapture emits exact 20 ms
    /// frames). Read at 1 Hz by StreamMetricsMonitor for the AVmon `mictx=` rate; an Atomic so the
    /// sampler never contends with the audio IO thread that produces them.
    static let micTxFrames = Atomic<UInt64>(0)

    /// Wireless SSP Numeric-Comparison pairing code (CH_CTRL `ctPairingCode`): a non-nil 6-digit string
    /// is the code to DISPLAY for the user to match against the iPhone; `nil` clears it (pairing done or
    /// Just-Works). Invoked on the transport read queue.
    var onPairingCode: ((String?) -> Void)?

    /// Which projection transport the box armed (CH_CTRL `ctProjMode`, one of `OCBM.pm*`). The box owns
    /// arbitration — it sees the USB bus, runs the AOAP switch and claims `/tmp/projection_owner` — so
    /// this is the app's only signal for WHICH engine to run: `pmWiredAa` means drive the AA head-unit
    /// engine over CH_IP; a CarPlay mode (or `pmNone`) means the normal decode path. Delivered on change
    /// and once per fresh SUBSCRIBE. Invoked on the transport read queue.
    /// `(mode, seq)`. `seq` is stamped HERE, on the serial read queue, so it is the box's own
    /// emission order — the handler hops to the main actor and two hops can land out of order, so it
    /// must be able to tell it has been superseded (the `usbEventGen` hazard, same shape).
    var onProjectionMode: ((UInt8, UInt64) -> Void)?
    /// Monotonic counter for the above. Confined to the transport read queue.
    private var projModeSeq: UInt64 = 0
    /// Last mode the box announced. Read by `repushConfig` to refuse a live re-push while a CarPlay
    /// transport owns the box (the re-SUBSCRIBE dips box-side presence, which re-spawns airplayd).
    /// WRITTEN on the USB read loop (`handleCtrl`) and READ on `queue`, so it is lock-guarded —
    /// ThreadSanitizer caught exactly this as a data race the first time it shipped unguarded.
    private var lastProjMode: UInt8 = OCBM.pmNone
    private let modeLock = NSLock()
    private var projMode: UInt8 {
        get { modeLock.lock(); defer { modeLock.unlock() }; return lastProjMode }
        set { modeLock.lock(); lastProjMode = newValue; modeLock.unlock() }
    }

    /// adapter-tab responses (CH_MGMT). `onBoxInfo` delivers a parsed GET_INFO snapshot (nil = parse failed);
    /// `onBoxAck` delivers an action result `(verb, status)` (status 0 = ok). Both on the read queue.
    var onBoxInfo: ((CCPAInfo?) -> Void)?
    var onBoxAck: ((UInt8, UInt8) -> Void)?

    /// The bundle identity the box put in its CT_HELLO_ACK tail (`OCBM.helloAckBundle`): fired for EVERY
    /// ACK, `nil` when the ACK carries no tail (a box older than 2026-11-11, or a cut one). HELLO is
    /// retransmitted until the ACK is seen, so this can fire more than once per connect with the same
    /// value. Invoked on the transport read queue. The value is advisory: nothing in the handshake reads
    /// it, and SUBSCRIBE proceeds identically whatever the tail says.
    var onBoxBundle: ((BoxBundleIdentity?) -> Void)?
    /// The value last delivered on `onBoxBundle`; `nil` before the first ACK of this connect. WRITTEN on
    /// the transport read queue (`handleCtrl`) and by `connect()`, READ from anywhere (the UI reads it on
    /// the main actor), so it lives behind a lock like `lastProjMode`. A consumer that hops threads
    /// should read THIS at delivery time rather than trust the callback's argument: two hops can land
    /// out of order, and the retained value is always the latest one.
    var boxBundle: BoxBundleIdentity? { boxBundleBox.withLock { $0 } }
    private let boxBundleBox = Mutex<BoxBundleIdentity?>(nil)

    /// Box readiness bitmask (CH_CTRL `ctBoxHealth`, `OCBM.bh*` bits). Sent only while subscribed, on
    /// change only, re-emitted after each fresh SUBSCRIBE — a reconnect always refreshes this rather
    /// than the app caching a stale value across sessions. Invoked on the transport read queue.
    var onBoxHealth: ((UInt8) -> Void)?
    /// Bluetooth/iAP2 handshake progress (CH_CTRL `ctBtPhase`, one of `OCBM.btp*`). Advisory — never
    /// gate on ordering. Same emission discipline as `onBoxHealth`. Invoked on the transport read queue.
    var onBtPhase: ((UInt8) -> Void)?
    /// Identity of the connected phone (CH_CTRL `ctPhoneIdent`); `nil` = no identity yet / cleared.
    /// Same emission discipline as `onBoxHealth`. Invoked on the transport read queue.
    var onPhoneIdent: ((PhoneIdent?) -> Void)?

    /// Decoded CH_LOG entries — the box's universal log stream (docs/ocbm/00_PROTOCOL.md
    /// CH_LOG). Invoked on the transport read queue, in wire order; `BoxLogStore` is the consumer. A
    /// `seq` jump is synthesized as an extra `source: logSourceTailer` marker entry ahead of the entry
    /// that revealed the gap.
    var onBoxLog: (([LogEntry]) -> Void)?

    /// Whether to auto-arm CH_LOG (`sendLogCtl`) right after each successful SUBSCRIBE — the box resets
    /// this to disabled on STOP/host-gone, so it must be re-sent every time (see `subscribe()`). Set
    /// from `BoxLogSettings` before `connect()`; a live toggle re-sends immediately via `sendLogCtl`.
    var logStreamEnabled: Bool = true
    /// KB cap for the box's log ring; 0 = box default (256 KB). Same source as `logStreamEnabled`.
    var logStreamCapKB: UInt16 = 256

    /// Truthful SUBSCRIBE state (C2): fires `true` when a SUBSCRIBE write lands (box now streaming-capable)
    /// and `false` the moment the box declares the host GONE, BEFORE the re-subscribe attempt. The UI gates
    /// its "did it reach the wire" logic on this — during the SUBSCRIBE→first-frame window commands DO reach
    /// the wire, so gating on first-frame/streaming would wrongly report those as dropped. Invoked on `queue`.
    var onSubscriptionState: (@Sendable (Bool) -> Void)?

    init(transport: RawBulkTransport) {
        self.transport = transport
        transport.setReadHandler { [weak self] chunk in self?.onRead(chunk) }
    }

    // MARK: - Lifecycle

    // #34 boot-race fix: HELLO is retransmitted until the box ACKs; SUBSCRIBE + heartbeat are GATED
    // on that ACK. Without this, an app that connects while the box gadget is still settling loses
    // its one-shot HELLO, SUBSCRIBEs into the void, and sits at a misleading "Waiting for phone…"
    // (bit repeatedly on 2026-07-12 after box reboots). All state below is confined to `queue`.
    private var helloAcked = false
    private var mfiTestSignerAvailable = false
    private var hostMicEldAvailable = false
    private var reportedMfiTestSignerUnavailable = false
    private var connectGeneration = 0

    /// Connect: start the pipe, then HELLO→(ACK)→SUBSCRIBE→heartbeat, retrying HELLO as needed.
    func connect() {
        // A fresh link has no ACK yet: whatever an earlier connect on this client learned is not a
        // statement about the box now on the pipe. Before `transport.start()`, so it cannot race the
        // read loop's own write of this value.
        boxBundleBox.withLock { $0 = nil }
        pushedBox.withLock { $0 = nil }
        micUplink.withLock { $0.connected = true }
        transport.start()
        queue.async { [weak self] in
            guard let self else { return }
            self.configHeldBack = false
            self.helloAcked = false
            self.mfiTestSignerAvailable = false
            self.hostMicEldAvailable = false
            self.reportedMfiTestSignerUnavailable = false
            self.connectGeneration &+= 1
            self.helloLoop(generation: self.connectGeneration, attempt: 0)
        }
    }

    /// On `queue`. Fast phase: HELLO every 500 ms for ~15 s; then flag "box not ready" once and drop
    /// to a 2 s cadence forever (the box may legitimately still be booting — ~50 s cold).
    private func helloLoop(generation: Int, attempt: Int) {
        guard generation == connectGeneration else { return } // superseded by disconnect/reconnect
        if helloAcked {
            subscribe()
            startHeartbeat()
            return
        }
        if attempt == 30 {
            log.error("no HELLO_ACK after 15s — box absent or still booting; retrying every 2s")
            delegate?.ocbmBoxNotReady()
        }
        sendHello()
        let delay: TimeInterval = attempt < 30 ? 0.5 : 2.0
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.helloLoop(generation: generation, attempt: attempt + 1)
        }
    }

    func disconnect() {
        clearMicGate(disconnecting: true)
        // Confine the timer cancel + generation bump + helloAcked reset to `queue` (cancels any
        // in-flight helloLoop and keeps those flags race-free; the heartbeat timer is CREATED on
        // `queue` by startHeartbeat, so it must be cancelled there too — cancelling from the caller
        // thread was a data race on `heartbeatTimer`). ASYNC, not sync (audit #7): a main-thread
        // `queue.sync` here re-introduces the exact UI freeze the STOP semaphore path below was
        // written to avoid — if `queue` is mid read/op, the caller (main) blocks until it drains.
        // `queue` never blocks back on main (its delegate hops are all async), so this is
        // deadlock-free, and the serial FIFO guarantees the cancel precedes any later timer tick.
        // These flags only gate the helloLoop chain (already guarded by the generation compare), and
        // this async is enqueued BEFORE the STOP async block below, so ordering is preserved without
        // blocking the caller.
        queue.async { [weak self] in
            guard let self else { return }
            self.stopHeartbeat()
            self.connectGeneration &+= 1 // cancels any in-flight helloLoop chain
            self.helloAcked = false
            self.configHeldBack = false
        }
        // Send STOP best-effort, but NEVER freeze the (main-thread) caller waiting for it. On a healthy
        // pipe WritePipeTO returns in ~1 ms, so the semaphore is signalled and we proceed immediately
        // with STOP delivered. On a wedged/unplugged pipe WritePipeTO can park for its full
        // 2 s + 5 s (× retry) budget — which previously froze the UI for up to ~14 s during teardown
        // (unplug / Reset / quit). Bound the wait to a short grace; the parked write sits on
        // `writeQueue` (NOT the caller), and `transport.stop()` below AbortPipes the endpoint so that
        // write returns kIOReturnAborted right after. `seq`/`subscribed` stay confined to `queue`.
        let sent = DispatchSemaphore(value: 0)
        let stopSent = Mutex<Bool?>(nil) // nil = wasn't subscribed (no STOP owed)
        queue.async { [weak self] in
            self?.releaseTouchesOnQueue(reason: "disconnect")
            self?.keyframeGate.cancelPending()
            self?.altKeyframeGate.cancelPending()
            if let self, self.subscribed {
                self.subscribed = false
                // Best-effort — the box also resets CH_LOG to disabled on its own STOP/host-gone path,
                // but sending it explicitly here means an app-initiated STOP never races that.
                self.send(channel: OCBM.chCtrl, payload: OCBM.logCtl(enabled: false, capKB: 0))
                let ok = self.send(channel: OCBM.chCtrl, payload: [OCBM.ctStop])
                stopSent.withLock { $0 = ok }
            }
            sent.signal()
        }
        switch sent.wait(timeout: .now() + 0.3) {
        case .success:
            switch stopSent.withLock({ $0 }) {
            case true?:
                log.info("STOP delivered")
            case false?:
                log.error("STOP write FAILED — box will tear down via its heartbeat watchdog instead")
            case nil:
                log.info("disconnect: not subscribed — no STOP owed")
            }
        case .timedOut:
            log.warning("STOP abandoned after 300ms — write still in flight; transport.stop() aborts it")
        }
        transport.stop()
        pushedBox.withLock { $0 = nil }
    }

    /// Per-process, non-zero instance nonce sent in HELLO bytes 2..6 — mirrors `ocbm-host`'s
    /// `host_instance_nonce()` (`host/ocbm-host/src/main.rs:146-156`). Fixed for the process lifetime so
    /// `ocbmd`'s `CT_HELLO` arm (`box/ocbmd/src/main.rs:2446-2473`, `if inst != 0`) can detect a host
    /// RELAUNCH (new nonce) vs. a retransmitted HELLO from the same host instance (same nonce). A
    /// permanent zero — the previous behavior — was a no-op for that replacement detection.
    /// `.random(in: 1...UInt32.max)` already excludes 0, so no extra floor is needed.
    private static let instanceNonce: UInt32 = .random(in: 1...UInt32.max)

    private func sendHello() {
        // [CT_HELLO][version][instance nonce u32 LE] — the box replies HELLO_ACK (drained by the read
        // handler).
        let n = Self.instanceNonce
        let p: [UInt8] = [OCBM.ctHello, OCBM.version,
                           UInt8(n & 0xff), UInt8((n >> 8) & 0xff), UInt8((n >> 16) & 0xff), UInt8(n >> 24)]
        send(channel: OCBM.chCtrl, payload: p)
    }

    /// Push a NEW config to a box we are already connected to, by re-sending SUBSCRIBE.
    ///
    /// Without this, Settings ▸ Save changed only what the box would receive on the NEXT connection:
    /// `sessionConfig` was assigned once at connect and never again, so every lever the box reads out
    /// of the pushed YAML was inert for the life of a session. `android_auto` made that visible —
    /// turning Android Auto off did nothing until the app was relaunched, no matter what the box did
    /// with the key (docs/androidauto/02_ARBITRATION.md F3).
    ///
    /// REFUSED while a CarPlay transport owns the box. ocbmd's re-SUBSCRIBE deliberately dips
    /// `/tmp/host_present` for 2 s (`rearm_presence_silently`) so the shell supervisor sees a
    /// GONE→PRESENT edge and re-spawns airplayd — harmless when idle or on AA (aa-bridge confirms
    /// host absence over 5 s and rides it out), but on a live CarPlay session that is a session
    /// restart. A settings Save must not bounce the screen someone is driving by; the change is held
    /// back and sent by `flushHeldBackConfig` when the box announces a non-CarPlay mode. Until then
    /// `pushedConfig` stays the config the box holds.
    /// Runs on `queue` (where every other `subscribe()` caller already runs) and never blocks the
    /// caller: this is invoked from the main thread on a Settings Save, and a `queue.sync` here would
    /// freeze the UI behind an in-flight USB write.
    func repushConfig(_ data: Data, structured: VehicleConfig? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.sessionConfig = data
            self.sessionConfigStructured = structured
            guard self.subscribed else { return }  // not connected — applies at the next connect
            // Read here, not on the caller: `handleCtrl` stores the mode before it enqueues
            // `flushHeldBackConfig`, so a hold decided on this value is always followed by a flush.
            let mode = self.projMode
            if mode == OCBM.pmWiredCp || mode == OCBM.pmWirelessCp {
                self.configHeldBack = true
                self.log.info("config change held back — \(OCBM.projModeName(mode), privacy: .public) owns the box; sent when CarPlay mode ends")
                return
            }
            self.log.info("config changed (\(data.count) B) — re-SUBSCRIBE to apply it to the live box")
            self.subscribe()
        }
    }

    /// On `queue`. Sends a held-back config once no CarPlay mode owns the box.
    private func flushHeldBackConfig() {
        guard configHeldBack, subscribed else { return }
        let mode = projMode
        guard mode != OCBM.pmWiredCp, mode != OCBM.pmWirelessCp else { return }
        log.info("CarPlay mode ended — re-SUBSCRIBE with the held-back config (\(self.sessionConfig.count) B)")
        subscribe()
    }

    private func subscribe() {
        let testSigner = sessionConfig.split(separator: 10).contains {
            $0.elementsEqual("mfi_test_signer: true".utf8)
        }
        if testSigner && !mfiTestSignerAvailable {
            clearMicGate()
            if subscribed {
                releaseTouchesOnQueue(reason: "subscription withheld")
                subscribed = false
                send(channel: OCBM.chCtrl, payload: [OCBM.ctStop])
                pushedBox.withLock { $0 = nil }
                onSubscriptionState?(false)
            }
            if !reportedMfiTestSignerUnavailable {
                reportedMfiTestSignerUnavailable = true
                log.error("AuthV3 test signer unavailable on this adapter; projection subscription withheld")
                delegate?.ocbmMfiTestSignerUnavailable()
            }
            return
        }
        reportedMfiTestSignerUnavailable = false
        let hostEld = hostMicEldAvailable && supportsHostMicEld && HostEldEncoder.userEnabled
        // `mic_host_eld` is always stated: true = this Mac encodes AAC-ELD, false = the box encodes
        // the PCM uplink. The generated YAML never carries the key itself.
        let pushedStructured = sessionConfigStructured
        let tail = OCBM.subscribeConfig(sessionConfig, hostEld: hostEld)
        let p: [UInt8] = [OCBM.ctSubscribe] + tail
        // The read queue can get a gate before the USB write returns.
        let change = micUplink.withLock { state -> MicGateChange? in
            guard state.connected else { return nil }
            state.acceptsGate = true
            state.hostEld = hostEld
            if !hostEld && state.gate?.generation != nil {
                return state.setGate(nil)
            }
            return nil
        }
        notifyMicGate(nil, change: change)
        let ok = send(channel: OCBM.chCtrl, payload: p)
        // C2: only claim subscribed if the write actually landed. A failed SUBSCRIBE leaves the box
        // uncommanded, so telling the UI/senders we're subscribed would silently swallow every control.
        // When it fails we stay unsubscribed and the 1 Hz heartbeat tick re-sends SUBSCRIBE next second.
        subscribed = ok
        if !ok { clearMicGate() }
        if ok {
            // Before `onSubscriptionState`, so a consumer woken by it reads the new snapshot.
            pushedBox.withLock {
                $0 = PushedConfig(bytes: tail, crc: CRC32.compute(tail), structured: pushedStructured)
            }
            configHeldBack = false
        }
        onSubscriptionState?(ok)
        if ok {
            log.info("SUBSCRIBE sent (\(p.count - 1) B config, host AAC-ELD mic: \(hostEld, privacy: .public)) — commanding box projection")
            // The config-in-force check's "pushed" side (2026-09-05): set ONLY when the write landed —
            // a failed SUBSCRIBE pushed nothing, and the check must compare against what the box
            // actually received, including a re-SUBSCRIBE after SEV_HOST_GONE.
            ConfigIntegrity.shared.notePushed(sessionConfigStructured)
            // R2 (quick-relaunch grace): a within-grace session REUSE keeps the box's host_present flag
            // at 1, so airplayd's 0→1 keyframe edge never fires for this fresh decoder — it would sit on
            // undecodable P-frames. Proactively request an IDR on both lanes. Harmless on a cold launch
            // (airplayd forces one on the real 0→1 edge; requestKeyframe is ≤1/500ms throttled) and a
            // decode-failure fallback still backstops any race.
            requestKeyframe()
            requestAltKeyframe()
            // Clock sync FIRST (device-proven 2026-09-03: the box booted with its clock at 2020-01-02 and
            // every box log line — ocbmd's read-time stamps and the daemons' write-time stamps — carried
            // that date; the Android client has always sent CT_SETTIME here, the macOS client never did).
            sendSetTime()
            // Re-arm CH_LOG every fresh SUBSCRIBE — the box drops it to disabled on STOP/host-gone
            // (docs/ocbm/00_PROTOCOL.md CH_LOG), so caching "already sent" here would leave the
            // stream dark after any re-subscribe (SEV_HOST_GONE, Settings ▸ Save, etc).
            if logStreamEnabled {
                send(channel: OCBM.chCtrl, payload: OCBM.logCtl(enabled: true, capKB: logStreamCapKB))
            }
        } else {
            log.error("SUBSCRIBE write FAILED (\(self.sessionConfig.count) B config) — box was NOT commanded to project; heartbeat will retry")
        }
    }

    /// CT_SETTIME: hand the box the host's wall clock (unix seconds, u64 LE). Sent on the caller's queue
    /// right after SUBSCRIBE; the box acks `[0x05][secs][status]` (see docs/ocbm/00_PROTOCOL.md).
    private func sendSetTime() {
        let secs = UInt64(Date().timeIntervalSince1970)
        var p: [UInt8] = [OCBM.ctSetTime]
        for i in 0..<8 { p.append(UInt8((secs >> (8 * UInt64(i))) & 0xff)) }
        _ = send(channel: OCBM.chCtrl, payload: p)
        log.info("CT_SETTIME sent (\(secs, privacy: .public))")
    }

    /// Arm/disarm the box's CH_LOG stream mid-session (e.g. a live Settings toggle). Also sent
    /// automatically after every successful SUBSCRIBE when `logStreamEnabled` is true — see
    /// `subscribe()`. No-op when not subscribed (the box has no session to arm).
    func sendLogCtl(enabled: Bool, capKB: UInt16) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.subscribed else { return }
            self.send(channel: OCBM.chCtrl, payload: OCBM.logCtl(enabled: enabled, capKB: capKB))
        }
    }

    /// App-commanded mid-session radio switch (CH_CTRL `ctRadio`, docs/carplay/04_CAPABILITIES_AND_CONFIG.md radio gating). `false`
    /// powers the box radios (BT + WiFi AP) off NOW without touching a live wired session; `true`
    /// clears the inhibit and the pushed config governs again. Radios-on is otherwise implied by
    /// SUBSCRIBE + config push, and the box powers radios off itself on app loss.
    /// NOTE: not yet called — wiring to the Settings wireless toggle was deferred (plan_A C4);
    /// the box-side surface is complete and this is the seam the toggle will call.
    @discardableResult
    func sendRadio(_ on: Bool) -> Bool {
        send(channel: OCBM.chCtrl, payload: [OCBM.ctRadio, on ? 1 : 0])
    }

    /// The user's answer to the wireless SSP Numeric-Comparison prompt (CH_CTRL `ctPairConfirm`).
    /// `true` = the codes match, pair; `false` = cancel, which also makes the box raise its
    /// pair-rejected flag so the reconnect driver backs off instead of retrying into the same prompt.
    ///
    /// Off the calling thread (`send` does a BLOCKING bulk write) so a click cannot stall the UI, and
    /// unguarded by `subscribed` on purpose — the box only publishes a code to a subscribed host, so
    /// the guard could only ever refuse an answer the user really gave. The box waits ~55 s and then
    /// answers NO itself, so a dropped send costs the pairing attempt, never a hang.
    func sendPairConfirm(accept: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let ok = self.send(channel: OCBM.chCtrl, payload: [OCBM.ctPairConfirm, accept ? 1 : 0])
            if ok {
                self.log.info("pair confirm sent: \(accept ? "PAIR" : "CANCEL", privacy: .public)")
            } else {
                self.log.error("pair confirm \(accept ? "PAIR" : "CANCEL", privacy: .public) FAILED to write — the box will time the prompt out")
            }
        }
    }

    private func startHeartbeat() {
        // Defensive: cancel any existing timer first so two callers of connect() without an
        // intervening disconnect() can't leave two live 1 Hz timers running (releasing an active
        // resumed dispatch source without cancel() is legal but leaks a second ticker).
        stopHeartbeat()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            // Heartbeat STARVATION detector. The tick is 1 Hz; a materially larger gap means this
            // queue was blocked behind USB writes (see `aaWriteQueue`), which is how ocbmd's 10 s
            // grace gets missed and the whole AA session is torn down from the box side. Log the gap
            // and the AA backlog that caused it — silent starvation was undiagnosable before.
            let now = Date()
            let gap = now.timeIntervalSince(self.lastHeartbeatTick)
            self.lastHeartbeatTick = now
            let peak = self.aaBacklogPeak.withLock { p -> Int in let v = p; p = 0; return v }
            if gap > 3.0 {
                self.log.error("heartbeat gap \(String(format: "%.1f", gap), privacy: .public)s (AA backlog peak \(peak, privacy: .public)) — ocbmd cuts at 10s")
            } else if peak > 16 {
                self.log.info("AA write backlog peak \(peak, privacy: .public) in the last second")
            }
            // C2: bounded SUBSCRIBE retry that RIDES this 1 Hz timer (no new timer — cancelled on
            // disconnect, so the retry is session-bounded). If we're not subscribed — the first
            // SUBSCRIBE write failed, or a SEV_HOST_GONE dropped us — re-send SUBSCRIBE this tick
            // instead of a heartbeat (SUBSCRIBE also stamps liveness box-side) and try again next tick
            // until it lands.
            guard self.subscribed else { self.subscribe(); return }
            self.send(channel: OCBM.chCtrl, payload: [OCBM.ctHeartbeat])
            // Log the decrypt tally only when it moves — a fixed 1 Hz line would flood /tmp during idle.
            // One consistent snapshot under one lock (six unsynchronized reads of read-queue-mutated
            // counters were torn/racy).
            let s = self.av.statsSnapshot()
            if s.videoOK != self.lastVideoOK || s.videoFail != self.lastVideoFail
                || s.audioOK != self.lastAudioOK || s.audioFail != self.lastAudioFail
                || s.altOK != self.lastAltOK || s.altFail != self.lastAltFail {
                self.log.info("A/V decrypt — video ok=\(s.videoOK, privacy: .public) fail=\(s.videoFail, privacy: .public), audio ok=\(s.audioOK, privacy: .public) fail=\(s.audioFail, privacy: .public), alt ok=\(s.altOK, privacy: .public) fail=\(s.altFail, privacy: .public)")
                self.lastVideoOK = s.videoOK; self.lastVideoFail = s.videoFail
                self.lastAudioOK = s.audioOK; self.lastAudioFail = s.audioFail
                self.lastAltOK = s.altOK; self.lastAltFail = s.altFail
            }
            self.delegate?.ocbmDidUpdateStats(
                video: (s.videoOK, s.videoFail),
                audio: (s.audioOK, s.audioFail))
        }
        t.resume()
        heartbeatTimer = t
    }

    /// On `queue` ONLY — `heartbeatTimer` is created (startHeartbeat via helloLoop) and cancelled
    /// exclusively on `queue`; disconnect() hops here rather than calling from the caller thread.
    private func stopHeartbeat() { heartbeatTimer?.cancel(); heartbeatTimer = nil }

    // MARK: - HID input uplink (task #20)

    /// Send a touch event to the box (→ ocbmd → carplayd → iPhone `hidSendReport`). `nx`/`ny` are
    /// normalized 0..1 (letterbox-corrected by `CarPlayView`); the box scales them to the advertised
    /// resolution. `finger` is the contact id (0 or 1). Events pass through `TouchSequencer` on
    /// `queue`: MOVEs are coalesced to one per finger per 8 ms, and ill-formed events are discarded.
    func sendTouch(phase: UInt8, nx: Float32, ny: Float32, finger: UInt8 = 0) {
        let xi = UInt16((max(0, min(1, nx)) * 65535).rounded())
        let yi = UInt16((max(0, min(1, ny)) * 65535).rounded())
        queue.async { [weak self] in
            guard let self else { return }
            // No session: a DOWN or MOVE has nowhere to go and must not mark the finger down. An UP
            // still goes through the sequencer, which emits it only for a finger the box was told
            // is down.
            if !self.subscribed && phase != OCBM.touchUp { self.noteInputDrop("touch"); return }
            let now = DispatchTime.now().uptimeNanoseconds
            self.writeTouch(self.touchSequencer.submit(phase: phase, x: xi, y: yi, finger: finger, nowNs: now))
            self.armTouchFlush()
        }
    }

    /// Lift every finger the box was told is down. Called when the surface that owns the touches
    /// goes away (phone session end, window close, system sleep); `disconnect()`, a withheld
    /// subscription and SEV_HOST_GONE do the same internally. Any thread.
    func releaseAllTouches(reason: String) {
        queue.async { [weak self] in self?.releaseTouchesOnQueue(reason: reason) }
    }

    /// Confined to `queue`.
    private var touchSequencer = TouchSequencer()
    private var touchFlushArmed = false

    /// On `queue`. Sent regardless of `subscribed`: the box may still hold the contact, and an UP
    /// for a contact it does not track is discarded there.
    private func releaseTouchesOnQueue(reason: String) {
        let ups = touchSequencer.releaseAll()
        guard !ups.isEmpty else { return }
        log.info("touch: synthesised UP for \(ups.count, privacy: .public) active finger(s) — \(reason, privacy: .public)")
        writeTouch(ups)
    }

    /// On `queue`. Write touch events in order. A failed UP write is retried once: a lost UP leaves
    /// the contact down on the phone until the next DOWN/UP pair.
    private func writeTouch(_ events: [TouchSequencer.Event]) {
        for e in events {
            if send(channel: OCBM.chInput, payload: e.payload) { continue }
            guard e.phase == OCBM.touchUp else { continue }
            let ok = send(channel: OCBM.chInput, payload: e.payload)
            log.error("touch UP finger=\(e.finger, privacy: .public) write failed — retry \(ok ? "delivered" : "FAILED", privacy: .public)")
        }
    }

    /// On `queue`. One timer at a time; it re-arms itself while MOVEs are still held back.
    private func armTouchFlush() {
        guard !touchFlushArmed, let due = touchSequencer.nextDeadlineNs else { return }
        touchFlushArmed = true
        queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: due)) { [weak self] in
            guard let self else { return }
            self.touchFlushArmed = false
            self.writeTouch(self.touchSequencer.flushDue(nowNs: DispatchTime.now().uptimeNanoseconds))
            self.armTouchFlush()
        }
    }

    /// Send a media-key tap (task #35): the box turns the Consumer array `index` into a press+release
    /// pair on the advertised media-buttons HID device (uid 2). Same confinement/gating as sendTouch.
    func sendMediaButton(_ index: UInt8, completion: (@MainActor @Sendable (SendOutcome) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { Self.deliver(completion, .droppedNotSubscribed); return }
            guard self.subscribed else {
                self.noteInputDrop("media key index=\(index)")
                Self.deliver(completion, .droppedNotSubscribed)
                return
            }
            self.log.info("media key index=\(index, privacy: .public)")
            let ok = self.send(channel: OCBM.chInput, payload: [OCBM.inputMediaBtn, index])
            Self.deliver(completion, ok ? .sent : .writeFailed)
        }
    }

    /// Send a mapped /command (task #35) — Siri hold (cmdSiriDown/Up), cluster content (cmdNav*),
    /// limitedUI (cmdLimitedUI*). The box owns the encrypted event channel, so it does the actual
    /// `{type:...}` dispatch.
    func sendCommand(_ cmd: UInt8, completion: (@MainActor @Sendable (SendOutcome) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { Self.deliver(completion, .droppedNotSubscribed); return }
            guard self.subscribed else {
                self.noteInputDrop("command 0x\(String(cmd, radix: 16))")
                Self.deliver(completion, .droppedNotSubscribed)
                return
            }
            self.log.info("command 0x\(String(cmd, radix: 16), privacy: .public)")
            let ok = self.send(channel: OCBM.chInput, payload: [OCBM.inputCommand, cmd])
            Self.deliver(completion, ok ? .sent : .writeFailed)
        }
    }

    /// L14: one `inputPlayout` report (`PlayoutReporter.payload`) on CH_INPUT. Dropped silently when
    /// not subscribed; a lost report is replaced by the next one a second later.
    func sendPlayout(_ payload: [UInt8]) {
        queue.async { [weak self] in
            guard let self, self.subscribed, payload.first == OCBM.inputPlayout, payload.count == 13 else { return }
            _ = self.send(channel: OCBM.chInput, payload: payload)
        }
    }

    /// P-16: iAP2 `EndCall` (0x415C, empty body: accessoryd falls back to End/Decline) on CH_IAP_TX.
    /// The box sends it only on a link whose Identify declared it; its verdict arrives as an
    /// `iapTxResult` record. The default End button stays the HID Telephony Drop.
    func sendEndCallIap(completion: (@Sendable (Bool) -> Void)? = nil) {
        sendIap(id: OCBM.iapEndCall, body: [], completion: completion)
    }

    /// Send one host-authored iAP2 accessory message on CH_IAP_TX: `[msg id u16 BE][TLV body]`
    /// (`ocbm-proto` `iap_tx_encode`; docs/carplay/05_METADATA_AND_CONTROLS.md §5.9). Dropped unless
    /// subscribed. `completion(written)` runs on the control queue: true when the bulk write
    /// succeeded. The box's own verdict arrives later as a CH_METADATA `iapTxResult` record.
    func sendIap(id: UInt16, body: [UInt8], completion: (@Sendable (Bool) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { completion?(false); return }
            guard self.subscribed else {
                self.noteInputDrop("iap tx 0x\(String(id, radix: 16))")
                completion?(false)
                return
            }
            guard body.count <= OCBM.maxPayload - 2 else {
                self.log.error("iap tx 0x\(String(id, radix: 16), privacy: .public) REFUSED: body \(body.count, privacy: .public) B")
                completion?(false)
                return
            }
            let ok = self.send(channel: OCBM.chIapTx, payload: [UInt8(id >> 8), UInt8(id & 0xFF)] + body)
            completion?(ok)
        }
    }

    // MARK: - DataStream relay (CH_DATASTREAM)

    /// Ship seam-framed DataStream relay bytes (one or more whole `[u32 "DSTR"][u32 len][msg]`
    /// messages, `DataStreamRelay.send`) to the box over CH_DATASTREAM. ocbmd is a byte pipe, so a
    /// run above maxPayload is split across OCBM frames here, back to back on the control queue —
    /// nothing else is written to this channel in between. Not gated on `subscribed`: the box only
    /// relays streams of a live session, and refuses (DS_ERR) a message for a stream it does not hold.
    func sendDataStream(_ framed: [UInt8]) {
        guard !framed.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            var i = 0
            while i < framed.count {
                let end = min(i + OCBM.maxPayload, framed.count)
                self.send(channel: OCBM.chDatastream, payload: Array(framed[i..<end]))
                i = end
            }
        }
    }

    /// Cluster appearance toggles (speed limit / compass / ETA) — sends the 3-byte
    /// `[inputCommand, cmdNavAppearance, flags]`; the box rebuilds the current cluster surface's showUI
    /// URL from `flags` and re-showUIs it. `flags` is a bitmask of `OCBM.navAp*`.
    func sendNavAppearance(_ flags: UInt8, completion: (@MainActor @Sendable (SendOutcome) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { Self.deliver(completion, .droppedNotSubscribed); return }
            guard self.subscribed else {
                self.noteInputDrop("navAppearance")
                Self.deliver(completion, .droppedNotSubscribed)
                return
            }
            self.log.info("navAppearance flags=0x\(String(flags, radix: 16), privacy: .public)")
            let ok = self.send(channel: OCBM.chInput, payload: [OCBM.inputCommand, OCBM.cmdNavAppearance, flags])
            Self.deliver(completion, ok ? .sent : .writeFailed)
        }
    }

    /// Display appearance (Light/Dark). `stream` = `OCBM.appearanceStreamMain`/`Alt`; `dark` picks
    /// AppearanceMode. `isMap` sends `mapAppearanceUpdate` (map content) vs `uiAppearanceUpdate` (UI).
    /// The box does the actual `{type:...}` dispatch on the encrypted event channel.
    func sendAppearance(stream: UInt8, dark: Bool, isMap: Bool,
                        completion: (@MainActor @Sendable (SendOutcome) -> Void)? = nil) {
        let cmd = isMap ? OCBM.cmdMapAppearance : OCBM.cmdUIAppearance
        let mode = dark ? OCBM.appearanceModeDark : OCBM.appearanceModeLight
        queue.async { [weak self] in
            guard let self else { Self.deliver(completion, .droppedNotSubscribed); return }
            guard self.subscribed else {
                self.noteInputDrop("appearance")
                Self.deliver(completion, .droppedNotSubscribed)
                return
            }
            self.log.info("appearance cmd=0x\(String(cmd, radix: 16), privacy: .public) stream=\(stream, privacy: .public) dark=\(dark, privacy: .public)")
            let ok = self.send(channel: OCBM.chInput, payload: [OCBM.inputCommand, cmd, stream, mode])
            Self.deliver(completion, ok ? .sent : .writeFailed)
        }
    }

    /// Global night mode — `setNightMode{nightMode:on}`. One input (with iOS's own logic) into whether
    /// the CarPlay UI goes dark; distinct from the explicit per-display appearance above.
    func sendNightMode(_ on: Bool, completion: (@MainActor @Sendable (SendOutcome) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { Self.deliver(completion, .droppedNotSubscribed); return }
            guard self.subscribed else {
                self.noteInputDrop("nightMode")
                Self.deliver(completion, .droppedNotSubscribed)
                return
            }
            self.log.info("nightMode \(on, privacy: .public)")
            let ok = self.send(channel: OCBM.chInput,
                               payload: [OCBM.inputCommand, OCBM.cmdNightMode, on ? 1 : 0])
            Self.deliver(completion, ok ? .sent : .writeFailed)
        }
    }

    /// Command a MAIN-display view-area transition (2026-09-07): `[inputCommand][cmdViewArea][index]`.
    /// The box answers `updateViewArea` itself (it owns the encrypted event channel) and refuses an
    /// index `/info` never declared — with one area declared, every index but 0 is refused box-side
    /// and logged there, not here. `.sent` means the box received the command, not that iOS moved.
    func sendViewArea(_ index: UInt8, completion: (@MainActor @Sendable (SendOutcome) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { Self.deliver(completion, .droppedNotSubscribed); return }
            guard self.subscribed else {
                self.noteInputDrop("viewArea")
                Self.deliver(completion, .droppedNotSubscribed)
                return
            }
            self.log.info("viewArea index=\(index, privacy: .public)")
            let ok = self.send(channel: OCBM.chInput,
                               payload: [OCBM.inputCommand, OCBM.cmdViewArea, index])
            Self.deliver(completion, ok ? .sent : .writeFailed)
        }
    }

    /// Send a Telephony HID button (uid 5): Answer/End/Flash/Mute or a DTMF digit. The box emits the
    /// 1-byte HID report `[index]` then a release `[0]`. Requires "Telephony buttons" armed in Settings.
    func sendTelephony(_ index: UInt8, completion: (@MainActor @Sendable (SendOutcome) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { Self.deliver(completion, .droppedNotSubscribed); return }
            guard self.subscribed else {
                self.noteInputDrop("telephony")
                Self.deliver(completion, .droppedNotSubscribed)
                return
            }
            self.log.info("telephony idx=\(index, privacy: .public)")
            let ok = self.send(channel: OCBM.chInput, payload: [OCBM.inputTelephony, index])
            Self.deliver(completion, ok ? .sent : .writeFailed)
        }
    }

    /// Send a Knob report (uid 4): the CarPlay Simulator's real navigation device. `flags` bit0 Select /
    /// bit1 Home / bit2 Back; `nudgeX`/`nudgeY` are signed (±127 = a 4-way arrow); `rotation` is a signed
    /// relative delta (±1 per detent). The box sends this report then an all-zero release.
    func sendKnob(flags: UInt8, nudgeX: Int8, nudgeY: Int8, rotation: Int8,
                  completion: (@MainActor @Sendable (SendOutcome) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { Self.deliver(completion, .droppedNotSubscribed); return }
            guard self.subscribed else {
                self.noteInputDrop("knob")
                Self.deliver(completion, .droppedNotSubscribed)
                return
            }
            let ok = self.send(channel: OCBM.chInput,
                               payload: [OCBM.inputKnob, flags, UInt8(bitPattern: nudgeX),
                                         UInt8(bitPattern: nudgeY), UInt8(bitPattern: rotation)])
            Self.deliver(completion, ok ? .sent : .writeFailed)
        }
    }

    /// Send a D-Pad nav action (uid 3): the box taps Apple's exact HIDDPad report. Distinct from the
    /// media buttons (uid 2) and from a rotary knob (a separate wheel device we don't advertise).
    func sendNav(_ nav: UInt8, completion: (@MainActor @Sendable (SendOutcome) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { Self.deliver(completion, .droppedNotSubscribed); return }
            guard self.subscribed else {
                self.noteInputDrop("nav \(nav)")
                Self.deliver(completion, .droppedNotSubscribed)
                return
            }
            self.log.info("nav \(nav, privacy: .public)")
            let ok = self.send(channel: OCBM.chInput, payload: [OCBM.inputNav, nav])
            Self.deliver(completion, ok ? .sent : .writeFailed)
        }
    }

    /// Video-loss recovery: ask the box to request an iOS keyframe on the main lane. At most one
    /// request per 500 ms reaches the wire; a request inside the window is deferred to its end, and
    /// a failed write is retried (`KeyframeRequestGate`). While unsubscribed the request is dropped:
    /// `subscribe()` requests a keyframe on both lanes when the SUBSCRIBE lands.
    func requestKeyframe() {
        queue.async { [weak self] in self?.keyframeRequested(alt: false) }
    }

    /// Same for the ALT/cluster lane (`VideoStream.Alt1`), with its own gate: a bare `inputKeyframe`
    /// only re-IDRs the main console box-side.
    func requestAltKeyframe() {
        queue.async { [weak self] in self?.keyframeRequested(alt: true) }
    }

    /// Confined to `queue`.
    private var keyframeGate = KeyframeRequestGate()
    private var altKeyframeGate = KeyframeRequestGate()

    private func withKeyframeGate<T>(alt: Bool, _ body: (inout KeyframeRequestGate) -> T) -> T {
        alt ? body(&altKeyframeGate) : body(&keyframeGate)
    }

    private func keyframeRequested(alt: Bool) {
        guard subscribed else { noteInputDrop(alt ? "keyframe-alt" : "keyframe"); return }
        let now = DispatchTime.now().uptimeNanoseconds
        switch withKeyframeGate(alt: alt, { $0.request(nowNs: now) }) {
        case .sendNow: writeKeyframeRequest(alt: alt)
        case .deferred(let at): armKeyframeTimer(alt: alt, atNs: at)
        case .alreadyPending: break
        }
    }

    private func writeKeyframeRequest(alt: Bool) {
        let ok = send(channel: OCBM.chInput, payload: [alt ? OCBM.inputKeyframeAlt : OCBM.inputKeyframe])
        let now = DispatchTime.now().uptimeNanoseconds
        if let retryAt = withKeyframeGate(alt: alt, { $0.sent(ok: ok, nowNs: now) }) {
            armKeyframeTimer(alt: alt, atNs: retryAt)
        }
    }

    private func armKeyframeTimer(alt: Bool, atNs: UInt64) {
        queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: atNs)) { [weak self] in
            guard let self else { return }
            guard self.subscribed else {
                self.withKeyframeGate(alt: alt) { $0.cancelPending() }
                return
            }
            if self.withKeyframeGate(alt: alt, { $0.due(nowNs: DispatchTime.now().uptimeNanoseconds) }) {
                self.writeKeyframeRequest(alt: alt)
            }
        }
    }

    // MARK: - Mic uplink

    func isCurrentMicGate(_ revision: UInt64) -> Bool {
        micUplink.withLock { $0.revision == revision }
    }

    private func clearMicGate(disconnecting: Bool = false) {
        let change = micUplink.withLock { state -> MicGateChange? in
            if disconnecting { state.connected = false }
            state.acceptsGate = false
            state.hostEld = false
            return state.setGate(nil)
        }
        notifyMicGate(nil, change: change)
    }

    private func notifyMicGate(_ gate: OCBM.MicUplinkGate?, change: MicGateChange?) {
        guard let change else { return }
        if let ended = change.ended {
            logMicELD(ended.stats, generation: ended.generation, queued: 0, flushed: ended.flushed)
        }
        onUplinkGate?(gate, change.revision)
    }

    func sendMicELD(_ au: Data, generation: UInt32, synthetic: Bool = false) {
        guard let bytes = OCBM.micHostEldPayload(au, generation: generation) else { return }
        var flags = OCBM.fSom | OCBM.fEom | OCBM.micFlagHostEld
        #if DEBUG
        if synthetic { flags |= OCBM.micFlagSynthetic }
        #endif
        let schedule = micUplink.withLock { state -> (revision: UInt64, deadline: DispatchTime)? in
            guard state.gate?.generation == generation else { return nil }
            if state.pending.count == Self.micEldQueueLimit {
                state.pending.removeFirst()
                state.stats.overflow += 1
            }
            state.pending.append(MicEldFrame(bytes: bytes, flags: flags))
            state.stats.highWater = max(state.stats.highWater, state.pending.count)
            guard !state.draining else { return nil }
            state.draining = true
            let now = DispatchTime.now()
            let deadline: DispatchTime
            if let next = state.nextDeadline, now <= next + Self.micEldInterval {
                deadline = max(now, next)
            } else {
                deadline = now + Self.micEldInterval
            }
            return (state.revision, deadline)
        }
        if let schedule { scheduleMicELD(revision: schedule.revision, at: schedule.deadline) }
    }

    private func scheduleMicELD(revision: UInt64, at deadline: DispatchTime) {
        queue.asyncAfter(deadline: deadline) { [weak self] in
            self?.drainMicELD(revision: revision, deadline: deadline)
        }
    }

    /// Send one AU on the write queue each 30 ms. A delayed write never triggers catch-up writes.
    private func drainMicELD(revision: UInt64, deadline: DispatchTime) {
        let frame = micUplink.withLock { state -> MicEldFrame? in
            guard state.revision == revision, !state.pending.isEmpty else { return nil }
            return state.pending.removeFirst()
        }
        guard let frame, isCurrentMicGate(revision) else { return }
        let started = DispatchTime.now()
        let ok = subscribed && send(channel: OCBM.chMic, payload: frame.bytes, flags: frame.flags)
        let ended = DispatchTime.now()
        if ok {
            Self.micTxFrames.wrappingAdd(1, ordering: .relaxed)
        }
        let (next, report) = micUplink.withLock { state
            -> (DispatchTime?, (generation: UInt32, stats: MicEldStats, queued: Int)?) in
            guard state.revision == revision, let generation = state.gate?.generation else { return (nil, nil) }
            if ok { state.stats.sent += 1 } else { state.stats.failed += 1 }
            let behindMs = started > deadline ? (started.uptimeNanoseconds - deadline.uptimeNanoseconds) / 1_000_000 : 0
            if behindMs >= 5 { state.stats.late += 1 }
            state.stats.maxLateMs = max(state.stats.maxLateMs, behindMs)
            let writeMs = (ended.uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
            state.stats.maxWriteMs = max(state.stats.maxWriteMs, writeMs)

            // Keep the 30 ms phase through small timer jitter. A late or blocked USB
            // write starts a new interval so a delayed batch cannot collapse into a burst.
            let target = (behindMs < 5 ? deadline : started) + Self.micEldInterval
            let nextDeadline = ended < target ? target : ended + Self.micEldInterval
            state.nextDeadline = nextDeadline
            state.draining = !state.pending.isEmpty
            var report: (generation: UInt32, stats: MicEldStats, queued: Int)?
            if ended >= state.reportAfter {
                state.reportAfter = ended + .seconds(1)
                report = (generation, state.stats, state.pending.count)
            }
            return (state.draining ? nextDeadline : nil, report)
        }
        if let report {
            logMicELD(report.stats, generation: report.generation, queued: report.queued, flushed: 0)
        }
        if let next { scheduleMicELD(revision: revision, at: next) }
    }

    private func logMicELD(_ stats: MicEldStats, generation: UInt32, queued: Int, flushed: Int) {
        log.info("mic host AAC-ELD gen=\(generation, privacy: .public) sent=\(stats.sent, privacy: .public) usb_failed=\(stats.failed, privacy: .public) queue=\(queued, privacy: .public) high_water=\(stats.highWater, privacy: .public) overflow=\(stats.overflow, privacy: .public) flushed=\(flushed, privacy: .public) late=\(stats.late, privacy: .public) max_late_ms=\(stats.maxLateMs, privacy: .public) max_usb_ms=\(stats.maxWriteMs, privacy: .public)")
    }

    /// Ship one captured mic chunk to the box over CH_MIC — S16LE PCM at the gate's negotiated
    /// rate/channels, or, when the gate asked for `OCBM.seamCodecMsbc`, one whole 60-byte mSBC eSCO
    /// packet (H2 header + 57-byte frame + pad) that the box writes to the SCO socket verbatim. ocbmd relays it to airplayd, which RTP-uplinks it to the iPhone on the active
    /// type-100 `input` SETUP. Confined to `queue` for `seq` safety, like the HID uplink; only sent while
    /// subscribed (no session ⇒ the box has no uplink armed and drops it). The capture is itself gated by
    /// `onUplinkGate`, so this is a no-op stream between Siri/call turns.
    func sendMicPCM(_ pcm: Data) {
        guard !pcm.isEmpty else { return }
        let revision = micUplink.withLock { state -> UInt64? in
            guard let gate = state.gate, gate.generation == nil else { return nil }
            return state.revision
        }
        guard let revision else { return }
        // Counted HERE, not in MicCapture: this is the CH_MIC lane specifically. An AA session drives a
        // SECOND MicCapture whose frames go to the phone over AA channel 9 and must not be folded in.
        Self.micTxFrames.wrappingAdd(1, ordering: .relaxed)
        let bytes = [UInt8](pcm)
        queue.async { [weak self] in
            guard let self else { return }
            guard self.isCurrentMicGate(revision) else { return }
            guard self.subscribed else { self.noteInputDrop("mic pcm"); return }
            // CH_MIC is a boundary-less PCM byte stream, so an oversize capture chunk can be split
            // across frames safely — never hand frame() a payload over maxPayload (C8).
            var i = 0
            while i < bytes.count {
                let end = min(i + OCBM.maxPayload, bytes.count)
                self.send(channel: OCBM.chMic, payload: Array(bytes[i..<end]))
                i = end
            }
        }
    }

    // MARK: - App-driven SETUP control relay (plan P3)

    /// Ship one seam-framed control-relay message (RS_RESP / RS_ERR) to the box over CH_RTSP. The relay
    /// (OCBMControlRelay) has already framed it as `[u32 BE "RTSP"][u32 BE len][msg]`; ocbmd is a dumb
    /// byte pipe, so an over-maxPayload frame is split across OCBM frames here (like CH_MIC) — the box's
    /// seam reassembler stitches them back. Confined to `queue` for `seq` safety. NOT gated on
    /// `subscribed`: the relay is only ever active mid-session, and the box needs the answer within its
    /// rpc timeout or it falls back to local — either way the phone never sees a relay-caused error.
    func sendControlRelay(_ framed: [UInt8]) {
        guard !framed.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            var i = 0
            while i < framed.count {
                let end = min(i + OCBM.maxPayload, framed.count)
                self.send(channel: OCBM.chRtsp, payload: Array(framed[i..<end]))
                i = end
            }
        }
    }

    // MARK: - I/O

    // Consecutive writeBulk failures (confined to `queue`, like `seq`). Every host→box message
    // funnels through `send`, so this is the single choke point where a dying OUT pipe shows up
    // host-side; the transport escalates its own 5-failure streak to a disconnect.
    private var consecutiveSendFailures = 0

    /// Serializes ONLY the seq counter + failure tally, so `send()` is safe to call from both the
    /// control `queue` (heartbeat/subscribe) and the separate `aaWriteQueue` (Android Auto CH_IP). The
    /// blocking `writeBulk` runs OUTSIDE this lock — the whole point is that a stalled/backlogged AA
    /// write must never hold up the heartbeat. seq being briefly non-monotonic across the two writers
    /// is harmless: the wire seq is "global across channels; debug only" (reassembly uses SOM/EOM +
    /// per-channel buffers, never seq).
    private let sendLock = NSLock()

    /// Frame + write one OCBM message. Returns whether the bulk write succeeded. Thread-safe.
    @discardableResult
    private func send(channel: UInt16, payload: [UInt8], flags: UInt8 = OCBM.fSom | OCBM.fEom) -> Bool {
        // Belt-and-braces alongside frame()'s precondition (C8): an oversize header would make the
        // box's reassembler treat the frame as junk and byte-resync through the whole payload.
        guard payload.count <= OCBM.maxPayload else {
            log.error("send REFUSED: payload \(payload.count, privacy: .public) B > maxPayload \(OCBM.maxPayload, privacy: .public) ch=0x\(String(channel, radix: 16), privacy: .public)")
            return false
        }
        sendLock.lock()
        let s = seq
        seq &+= 1
        sendLock.unlock()
        let f = OCBM.frame(channel: channel, flags: flags, seq: s, payload: payload)
        let ok = transport.writeBulk(f)   // blocking USB write — deliberately NOT under sendLock
        sendLock.lock()
        if ok {
            consecutiveSendFailures = 0
        } else {
            consecutiveSendFailures += 1
            log.error("writeBulk FAILED ch=0x\(String(channel, radix: 16), privacy: .public) op=0x\(String(payload.first ?? 0, radix: 16), privacy: .public) seq=\(s, privacy: .public) len=\(payload.count, privacy: .public) consecutive=\(self.consecutiveSendFailures, privacy: .public)")
        }
        sendLock.unlock()
        return ok
    }

    // C9: throttled visibility for frames that silently fell through the switch defaults — a
    // truncated SEV_HOST_GONE (short ctSessionEvent) or an unknown op/channel used to vanish
    // without a trace. Confined to the transport read queue (onRead/handleCtrl/handleMgmt all
    // run there), ≤1 line/s.
    private var lastUnhandledLogNs: UInt64 = 0
    private func logUnhandled(channel: UInt16, _ payload: [UInt8]) {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now &- lastUnhandledLogNs >= 1_000_000_000 else { return }
        lastUnhandledLogNs = now
        log.warning("unhandled frame ch=0x\(String(channel, radix: 16), privacy: .public) op=0x\(String(payload.first ?? 0, radix: 16), privacy: .public) len=\(payload.count, privacy: .public)")
    }

    // C3: an input the client swallowed because the box has no session yet used to vanish silently.
    // Count every drop and log ≤1 line/s (same throttle shape as logUnhandled). Confined to `queue`
    // (every input sender hops here before touching it), a SEPARATE counter from logUnhandled's so the
    // two never race across the control `queue` / transport read queue boundary.
    private var lastInputDropLogNs: UInt64 = 0
    private var inputDropCount: UInt64 = 0
    private func noteInputDrop(_ what: String) {
        inputDropCount &+= 1
        let now = DispatchTime.now().uptimeNanoseconds
        guard now &- lastInputDropLogNs >= 1_000_000_000 else { return }
        lastInputDropLogNs = now
        log.warning("input dropped — no session: \(what, privacy: .public) (total dropped=\(self.inputDropCount, privacy: .public))")
    }

    // C3: deliver a UI-facing send outcome EXACTLY ONCE on the main queue. Static so every return path —
    // including the `guard let self` failure when the client deallocated mid-send — can call it without a
    // live `self`. Main queue is the MainActor executor, so assumeIsolated is sound and keeps the callback
    // FIFO-ordered with the rest of the UI's main-queue work.
    private static func deliver(_ completion: (@MainActor @Sendable (SendOutcome) -> Void)?, _ outcome: SendOutcome) {
        guard let completion else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { completion(outcome) } }
    }

    private func onRead(_ chunk: [UInt8]) {
        reasm.push(chunk)
        while let frame = reasm.next() {
            switch frame.channel {
            // fNewSource: the box accepted a NEW producer on that seam and dropped the previous one
            // without draining it, so the decrypt layer's reassembly buffer for this channel may hold a
            // partial message that will never be completed. Surface the bit so it resets the buffer
            // BEFORE appending; otherwise the new producer's SEAM_KEY lands mid-message and the lane
            // desyncs for the rest of the session (2026-09-02, media audio on a re-SETUP).
            case OCBM.chVideo:
                av.feedVideo(frame.payload, newSource: frame.flags & OCBM.fNewSource != 0)
            case OCBM.chAltVideo:
                av.feedAltVideo(frame.payload, newSource: frame.flags & OCBM.fNewSource != 0)
            case OCBM.chMediaAudio:
                av.feedAudio(frame.payload, newSource: frame.flags & OCBM.fNewSource != 0)
            case OCBM.chAltAudio:
                av.feedVoice(frame.payload, newSource: frame.flags & OCBM.fNewSource != 0)
            case OCBM.chMetadata:
                onMetadata?(frame.payload)
            case OCBM.chRtsp:
                onControlRelay?(frame.payload)
            case OCBM.chDatastream:
                onDataStream?(frame.payload)
            case OCBM.chIp:
                handleIp(frame.payload)
            case OCBM.chCtrl:
                handleCtrl(frame.payload)
            case OCBM.chMgmt:
                handleMgmt(frame.payload)
            case OCBM.chLog:
                handleLog(frame.payload)
            default:
                // ECHO/CONSOLE/etc — not used by the A/V receiver, but say so (throttled).
                logUnhandled(channel: frame.channel, frame.payload)
            }
        }
    }

    // MARK: - CH_IP stream-mux relay (Android Auto transport)
    // Sub-frame = [type u8][conn_id u16 LE][data]; mirrors ocbmd's handle_ip (IP_OPEN/IP_DATA/IP_CLOSE).
    // The box connect()s IP_OPEN's "host:port" target and relays the byte stream both ways over CH_IP.

    /// Open a relayed stream to `target` ("host:port") tagged with `id`. AA uses this to reach the
    /// box's aa-bridge (e.g. "127.0.0.1:5277").
    func ipOpen(id: UInt16, target: String) {
        aaWriteQueue.async { [weak self] in
            guard let self else { return }
            var p: [UInt8] = [OCBM.ipOpen, UInt8(id & 0xff), UInt8(id >> 8)]
            p.append(contentsOf: Array(target.utf8))
            _ = self.send(channel: OCBM.chIp, payload: p)
        }
    }

    /// How many CH_IP writes are queued but not yet on the wire. `aaWriteQueue` keeps AA traffic off
    /// the heartbeat's dispatch, but every frame still funnels into USBTransport's ONE serial write
    /// queue, where a stalled pipe can block ~1.5 s. Droppable AA traffic (mic PCM) checks this so it
    /// cannot pile up behind a stall and starve the writes that are NOT droppable — video/audio ACKs
    /// and the 1 Hz heartbeat, whose loss makes the box declare the host gone.
    private let aaPending = Mutex<Int>(0)
    var aaWriteBacklog: Int { aaPending.withLock { $0 } }

    /// Fires when a CH_IP write FAILS to reach the wire. The AA stream is TLS: a dropped frame is a
    /// hole in the record sequence that nothing can repair, so the peer's decrypt fails and it tears
    /// the session down with no protocol teardown — a freeze with no diagnosis. USBTransport
    /// deliberately does not retry a timed-out write (a retry could duplicate partially-sent bytes),
    /// so the only sound response is to fail the stream FAST and let it be rebuilt. Lock-guarded like
    /// `onIpData` above — same mid-session (re)assignment hazard.
    var onIpWriteFailed: ((UInt16) -> Void)? {
        get { ipCallbackLock.lock(); defer { ipCallbackLock.unlock() }; return _onIpWriteFailed }
        set { ipCallbackLock.lock(); _onIpWriteFailed = newValue; ipCallbackLock.unlock() }
    }
    private var _onIpWriteFailed: ((UInt16) -> Void)?

    /// Write stream bytes to conn `id`. Split into ≤maxPayload IP_DATA sub-frames (header = 3 B).
    func ipWrite(id: UInt16, _ bytes: [UInt8]) {
        let depth = aaPending.withLock { $0 += 1; return $0 }
        aaBacklogPeak.withLock { if depth > $0 { $0 = depth } }
        // Pre-emptive fail-fast. A backlog this deep means the USB pipe is stalling (each write can
        // take up to 1.5 s), and the consequence downstream is worse than stopping: gearhead's ACK
        // watchdog kills the session after ~400 blocked sends (~7-13 s of starved ACKs) via a path
        // that sends NO ByeBye and leaves the phone bounced out of accessory mode. Failing the stream
        // here costs a ~2 s clean rebuild instead.
        if depth > Self.aaBacklogFailAt {
            log.error("CH_IP backlog \(depth, privacy: .public) — pipe stalling, failing the AA stream before the phone's ACK watchdog does")
            onIpWriteFailed?(id)
            aaPending.withLock { $0 -= 1 }
            return
        }
        aaWriteQueue.async { [weak self] in
            guard let self else { return }
            defer { self.aaPending.withLock { $0 -= 1 } }
            let cap = OCBM.maxPayload - 3
            var off = 0
            while off < bytes.count {
                let end = min(off + cap, bytes.count)
                var p: [UInt8] = [OCBM.ipData, UInt8(id & 0xff), UInt8(id >> 8)]
                p.append(contentsOf: bytes[off..<end])
                if !self.send(channel: OCBM.chIp, payload: p) {
                    self.log.error("CH_IP write FAILED (conn \(id, privacy: .public)) — stream corrupt, failing it")
                    self.onIpWriteFailed?(id)
                    return
                }
                off = end
            }
        }
    }

    /// Close conn `id`.
    func ipClose(id: UInt16) {
        aaWriteQueue.async { [weak self] in
            guard let self else { return }
            _ = self.send(channel: OCBM.chIp, payload: [OCBM.ipClose, UInt8(id & 0xff), UInt8(id >> 8)])
        }
    }

    /// High-water backlog since the last report, logged by the heartbeat tick.
    private let aaBacklogPeak = Mutex<Int>(0)
    /// Backlog at which we declare the pipe stalled. ~2 s of AA ACK traffic (50+/s): well past any
    /// healthy burst, well before gearhead's 400-frame watchdog.
    private static let aaBacklogFailAt = 96
    /// Wall clock of the last heartbeat tick (confined to `queue`), for the starvation detector.
    private var lastHeartbeatTick = Date()

    /// Wait, up to `timeout`, for the CH_IP writes queued so far to reach the wire.
    ///
    /// `ipWrite`/`ipClose` are fire-and-forget onto `aaWriteQueue`, so a teardown that shuts the AA
    /// session down and then immediately stops the USB transport can abort the pipe with the AA
    /// BYEBYE still queued — leaving the phone holding a stale session, which breaks its NEXT attach
    /// (docs/androidauto/02_ARBITRATION.md Phase 1). Draining first fixes that.
    ///
    /// It is TIME-BOUNDED, not a plain `aaWriteQueue.sync {}` barrier, because the caller is the main
    /// actor and the queue's work is blocking USB I/O: each queued write can sit in `WritePipeTO` for
    /// up to ~1.5 s, and a failed write is dropped without closing the pipe, so the NEXT one waits the
    /// same again. Exactly when this runs — the box hung or the cable pulled mid-AA — there can be a
    /// backlog of them, which as an unbounded barrier froze the UI (and beat `applicationWillTerminate`'s
    /// own ~2 s bound) for as long as the pipe took to give up. A missed BYEBYE costs one stale phone
    /// session; a frozen main thread costs the whole app.
    func drainIpWrites(timeout: TimeInterval = 0.5) {
        let drained = DispatchSemaphore(value: 0)
        aaWriteQueue.async { drained.signal() }
        _ = drained.wait(timeout: .now() + timeout)
    }

    private func handleIp(_ payload: [UInt8]) {
        guard payload.count >= 3 else { return }
        let type = payload[0]
        let id = UInt16(payload[1]) | (UInt16(payload[2]) << 8)
        switch type {
        case OCBM.ipData:
            onIpData?(id, Array(payload[3...]))
        case OCBM.ipClose:
            onIpData?(id, []) // empty payload == EOF for that stream
        default:
            break
        }
    }

    private func handleCtrl(_ payload: [UInt8]) {
        guard let op = payload.first else { return }
        switch op {
        case OCBM.ctHelloAck:
            // The ACK is accepted at ANY length (a bare opcode included, as before): the bundle tail is
            // read only when the payload has it, and its absence or content never gates the handshake.
            let bundle = OCBM.helloAckBundle(payload)
            if let bundle {
                let hex = bundle.contentIDHex
                log.info("HELLO_ACK from box: bundle \(hex.isEmpty ? "-" : String(hex.prefix(12)), privacy: .public) \(OCBM.bundleStateName(bundle.state), privacy: .public)")
            } else {
                log.info("HELLO_ACK from box (\(payload.count, privacy: .public) B, no bundle tail)")
            }
            // Runs on the transport read queue; hop to `queue` where helloAcked is confined. The
            // in-flight helloLoop tick (≤500 ms away) observes it and proceeds to SUBSCRIBE.
            let caps = payload.count >= 6 ? OCBM.readLE32(payload, 2) : 0
            queue.async { [weak self] in
                self?.mfiTestSignerAvailable = caps & OCBM.capMfiTestSigner != 0
                self?.hostMicEldAvailable = caps & OCBM.capMicHostEld != 0
                self?.helloAcked = true
            }
            // Retain BEFORE notifying, so a consumer reading `boxBundle` from the callback (or from a
            // later hop) never sees a value older than the one it was told about.
            boxBundleBox.withLock { $0 = bundle }
            onBoxBundle?(bundle)
        case OCBM.ctUplink:
            let (gate, change) = micUplink.withLock { state in
                let gate = state.acceptsGate ? OCBM.micUplinkGate(payload, hostEld: state.hostEld) : nil
                return (gate, state.setGate(gate))
            }
            if let gate {
                let codec = gate.generation != nil ? "host AAC-ELD" : (gate.codec == OCBM.seamCodecMsbc ? "mSBC" : "PCM")
                log.info("mic uplink gate: ON \(gate.rate, privacy: .public)Hz \(gate.channels, privacy: .public)ch \(codec, privacy: .public) generation=\(gate.generation ?? 0, privacy: .public)")
            } else if payload.count >= 2 && payload[1] == 0 {
                log.info("mic uplink gate: OFF")
            } else {
                log.warning("mic uplink gate rejected (\(payload.count, privacy: .public) B)")
            }
            notifyMicGate(gate, change: change)
        case OCBM.ctPairingCode:
            // [ctPairingCode][6 ascii digits | empty] — the wireless SSP Numeric-Comparison code.
            let digits = String(bytes: payload.dropFirst(), encoding: .ascii)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            log.info("pairing code: \(digits.isEmpty ? "cleared" : digits, privacy: .public)")
            onPairingCode?(digits.isEmpty ? nil : digits)
        case OCBM.ctProjMode where payload.count >= 2:
            // [ctProjMode][pm*] — the box telling us which transport owns it (docs/androidauto/02_ARBITRATION.md).
            let mode = payload[1]
            log.info("projection mode: \(OCBM.projModeName(mode), privacy: .public)")
            projMode = mode
            projModeSeq &+= 1
            onProjectionMode?(mode, projModeSeq)
            if mode != OCBM.pmWiredCp && mode != OCBM.pmWirelessCp {
                queue.async { [weak self] in self?.flushHeldBackConfig() }
            }
        case OCBM.ctBtPhase where payload.count >= 2:
            // [ctBtPhase][BTP_*] — Bluetooth/iAP2 handshake progress; advisory (never gate on
            // ordering — docs/ocbm/00_PROTOCOL.md).
            let phase = payload[1]
            log.info("[box] bt phase: \(OCBM.btPhaseName(phase), privacy: .public)")
            onBtPhase?(phase)
        case OCBM.ctPhoneIdent:
            // [ctPhoneIdent][utf8 JSON | empty] — who the connected phone is; empty payload = cleared.
            let body = Array(payload.dropFirst())
            if body.isEmpty {
                log.info("[box] phone: cleared")
                onPhoneIdent?(nil)
            } else if let ident = try? JSONDecoder().decode(PhoneIdent.self, from: Data(body)) {
                log.info("[box] phone: \(ident.model, privacy: .public) \(ident.osName, privacy: .public) \(ident.osVersion, privacy: .public)")
                onPhoneIdent?(ident)
            } else {
                // Malformed JSON — never trap; throttled visibility like every other unhandled case.
                logUnhandled(channel: OCBM.chCtrl, payload)
            }
        case OCBM.ctBoxHealth where payload.count >= 2:
            // [ctBoxHealth][BH_* bitmask] — the box's own readiness; re-emitted on change / after a
            // fresh SUBSCRIBE, so the app never needs to cache this across a reconnect.
            let bits = payload[1]
            log.info("[box] health: \(OCBM.boxHealthNames(bits), privacy: .public)")
            onBoxHealth?(bits)
        case OCBM.ctSessionEvent where payload.count >= 2:
            switch payload[1] {
            case OCBM.sevPhonePresent, OCBM.sevPhoneAbsent:
                let phone = payload[1] == OCBM.sevPhonePresent
                log.info("box session event: phone \(phone ? "PRESENT" : "ABSENT", privacy: .public)")
                delegate?.ocbmPhonePresence(present: phone)
                if !phone { releaseAllTouches(reason: "phone absent") }
            case OCBM.sevHostPresent, OCBM.sevHostGone:
                let present = payload[1] == OCBM.sevHostPresent
                log.info("box session event: \(present ? "PRESENT" : "GONE", privacy: .public)")
                delegate?.ocbmSessionEvent(present: present)
                if !present {
                    clearMicGate()
                    // Box declared the host GONE (its heartbeat watchdog expired while we were
                    // stalled, e.g. laptop sleep/App-Nap) and set ITS side subscribed=false. Our
                    // heartbeat timer keeps running, but the box now ignores heartbeats until a
                    // fresh SUBSCRIBE, so without this the session sits at "Waiting for phone…"
                    // forever. Re-project by re-sending SUBSCRIBE. Confined to `queue`, where
                    // subscribed/helloAcked live, so `seq` and those flags stay race-free.
                    queue.async { [weak self] in
                        guard let self else { return }
                        // C2: the box set ITS subscribed=false, so ours is now a lie. Drop it and tell
                        // the UI BEFORE re-subscribing — during the re-project window controls would be
                        // silently swallowed, and the UI must report that truthfully. The heartbeat tick
                        // also re-sends SUBSCRIBE while unsubscribed, so this is belt-and-braces.
                        self.releaseTouchesOnQueue(reason: "host GONE")
                        self.subscribed = false
                        self.onSubscriptionState?(false)
                        guard self.helloAcked else { return }
                        self.log.info("host GONE — re-subscribing to re-establish projection")
                        self.subscribe()
                    }
                }
            default:
                // Undefined SEV_* byte (payload has no checksum beyond the frame's `hcheck`) — log and
                // ignore rather than falling into "not present"/HOST GONE. Previously the `default:` arm
                // computed `present = (payload[1] == sevHostPresent)`, so this and a real SEV_HOST_GONE
                // were indistinguishable and both dropped `subscribed` + re-SUBSCRIBEd.
                logUnhandled(channel: OCBM.chCtrl, payload)
            }
        default:
            // Unknown op, or a KNOWN op whose payload was too short for its `where` guard (a
            // truncated ctUplink/ctSessionEvent lands here) — surface it, throttled.
            logUnhandled(channel: OCBM.chCtrl, payload)
        }
    }

    // MARK: - CH_LOG (the box's universal log stream)

    // Confined to the transport read queue (onRead runs there); the box's own per-channel u16 counter,
    // not shared with `seq` above.
    private var lastLogSeq: UInt16?
    private var lastLogParseWarnNs: UInt64 = 0

    /// Decode one CH_LOG frame and hand it to `onBoxLog`. `parseLogEntries` is pure/bounds-checked
    /// (OCBMFraming.swift); a malformed remainder is logged here (throttled) rather than in the
    /// decoder, and never traps. A `seq` gap is loss — synthesize a `logSourceTailer` marker entry
    /// immediately ahead of the entry that revealed it, so the combined log shows exactly where.
    private func handleLog(_ payload: [UInt8]) {
        let entries = parseLogEntries(payload)
        let consumed = entries.reduce(0) { $0 + 14 + $1.rawLen }
        if consumed < payload.count {
            let now = DispatchTime.now().uptimeNanoseconds
            if now &- lastLogParseWarnNs >= 1_000_000_000 {
                lastLogParseWarnNs = now
                log.warning("CH_LOG malformed remainder (\(payload.count - consumed, privacy: .public) B) dropped")
            }
        }
        guard !entries.isEmpty else { return }
        var out: [LogEntry] = []
        out.reserveCapacity(entries.count)
        for e in entries {
            if let last = lastLogSeq, e.seq != last &+ 1 {
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                // Stamped with `e.source` (NOT logSourceTailer) — the gap is per-source, and the box
                // line that revealed it tells us which per-daemon log lost the range.
                out.append(LogEntry(source: e.source, flags: 0, seq: e.seq, unixMs: nowMs,
                                     text: "seq gap \(last) -> \(e.seq)", droppedCount: nil, rawLen: 0,
                                     isGapMarker: true))
            }
            lastLogSeq = e.seq
            out.append(e)
        }
        onBoxLog?(out)
    }

    // MARK: - CH_MGMT (the adapter/management tab)

    // NB: these hop to `queue` before `send` (whose `seq` mutation is actually guarded by `sendLock`,
    // not `queue`), exactly like sendTouch/sendCommand/etc — the hop is for ordering with the rest of
    // the control plane on `queue`, not for `seq` safety.
    /// Ask the box for a fresh info/health snapshot (reply arrives on `onBoxInfo`).
    func requestBoxInfo() { mgmtSend([OCBM.mgmtGetInfo]) }
    /// Reboot the adapter (box ACKs, then reboots). Reply on `onBoxAck`.
    func boxReboot() { mgmtSend([OCBM.mgmtReboot]) }
    /// Clear ALL paired BT devices + restart wireless. Reply on `onBoxAck`.
    func boxForgetAll() { mgmtSend([OCBM.mgmtForgetAll]) }
    /// Forget one paired device by MAC ("AA:BB:.."). Reply on `onBoxAck`.
    func boxForgetDevice(_ mac: String) { mgmtSend([OCBM.mgmtForgetDevice] + Array(mac.utf8)) }
    /// Restart the wireless stack (re-advertise CarLink) without a full reboot. Reply on `onBoxAck`.
    func boxRestartWireless() { mgmtSend([OCBM.mgmtRestartWireless]) }
    /// Put the adapter into NCM maintenance mode: the box arms `/script/ncm_only` and reboots. Sticky —
    /// the operator returns it over ssh (`rm /script/ncm_only; reboot`). Reply on `onBoxAck`, then the
    /// OCBM link drops.
    func boxEnterNCM() { mgmtSend([OCBM.mgmtEnterNCM]) }

    private func mgmtSend(_ payload: [UInt8]) {
        queue.async { [weak self] in self?.send(channel: OCBM.chMgmt, payload: payload) }
    }

    private func handleMgmt(_ payload: [UInt8]) {
        guard let op = payload.first else { return }
        switch op {
        case OCBM.mgmtInfo:
            let json = Data(payload.dropFirst())
            let info = try? JSONDecoder().decode(CCPAInfo.self, from: json)
            if info == nil { log.error("CCPA info: JSON decode failed") }
            onBoxInfo?(info)
        case OCBM.mgmtAck where payload.count >= 3:
            log.info("CCPA action ack: verb \(payload[1], privacy: .public) status \(payload[2], privacy: .public)")
            onBoxAck?(payload[1], payload[2])
        default:
            // Unknown mgmt op or a truncated mgmtAck — surface it, throttled.
            logUnhandled(channel: OCBM.chMgmt, payload)
        }
    }
}

/// Identity of the connected phone (CH_CTRL `CT_PHONE_IDENT`, `{name,deviceID,model,osName,osVersion}`
/// lifted from its own AirPlay phase-1 SETUP plist). Property names match the box's JSON keys exactly.
struct PhoneIdent: Codable, Equatable {
    let name: String
    let deviceID: String
    let model: String
    let osName: String
    let osVersion: String
}

/// A snapshot of CCPA adapter identity + health + bonded devices (the box's `MGMT_INFO` JSON). Property
/// names match the box's JSON keys exactly (no CodingKeys needed).
struct CCPAInfo: Codable, Equatable {
    struct Daemons: Codable, Equatable {
        let ocbmd: Bool
        let iap2d: Bool
        let airplayd: Bool
        let carplay_wireless: Bool
    }
    let bt_mac: String
    let wifi_mac: String
    let serial: String
    let name: String
    let uptime_s: Int
    let rootfs_pct: Int
    let rootfs_free_kb: Int
    let ssp: Bool
    let hci_up: Bool
    let wlan_ap: Bool
    let transport: String
    let host_present: Bool
    let phone_present: Bool
    let daemons: Daemons
    let devices: [String]
    /// The OCBM bundle the box runs (added 2026-11-11); `nil` from a box that predates it.
    let bundle: BundleInfo?

    /// `MGMT_INFO`'s `bundle` object: `{commit, dirty, built, content_id, state}`. Decoding it
    /// NEVER throws: this object is diagnostics, and one missing or mistyped member must not cost the
    /// whole adapter snapshot (the enclosing `CCPAInfo` decode fails as a unit). A missing string is "",
    /// a `content_id` that is not exactly 64 hex digits is "" (the box's own spelling of "none"), and
    /// `dirty` stays `nil` unless the box sent a boolean: "clean" is a claim, so absence does not make it.
    struct BundleInfo: Codable, Equatable {
        let commit: String
        let dirty: Bool?
        let built: String
        /// 64 lowercase hex digits, or "".
        let content_id: String
        /// The state NAME (`OCBM.bundleStateName`); "" when the box sent none.
        let state: String

        init(commit: String = "", dirty: Bool? = nil, built: String = "",
             content_id: String = "", state: String = "") {
            self.commit = commit
            self.dirty = dirty
            self.built = built
            self.content_id = Self.normalizedContentID(content_id)
            self.state = state
        }

        init(from decoder: Decoder) {
            let c = try? decoder.container(keyedBy: CodingKeys.self)
            func str(_ key: CodingKeys) -> String { (try? c?.decodeIfPresent(String.self, forKey: key)) ?? "" }
            commit = str(.commit)
            dirty = try? c?.decodeIfPresent(Bool.self, forKey: .dirty)
            built = str(.built)
            content_id = Self.normalizedContentID(str(.content_id))
            state = str(.state)
        }

        /// Exactly 64 ASCII hex digits and not all zero, lowercased; anything else is "".
        static func normalizedContentID(_ s: String) -> String {
            let u = Array(s.utf8)
            guard u.count == 2 * OCBM.bundleIdLen else { return "" }
            var out = [UInt8]()
            out.reserveCapacity(u.count)
            for b in u {
                switch b {
                case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "a")...UInt8(ascii: "f"): out.append(b)
                case UInt8(ascii: "A")...UInt8(ascii: "F"): out.append(b | 0x20)
                default: return ""
                }
            }
            guard out.contains(where: { $0 != UInt8(ascii: "0") }) else { return "" }
            return String(decoding: out, as: UTF8.self)
        }
    }
}

/// What the UI shows for the box's OCBM bundle: ONE answer built from the two places the box reports it,
/// the CT_HELLO_ACK tail (`BoxBundleIdentity`: id + state, once per connect) and `MGMT_INFO`
/// (`CCPAInfo.BundleInfo`: the same plus commit/dirty/built, on every Refresh). Pure, so the
/// rules below are pinned by tests/main.swift rather than by a view.
struct BoxBundleSummary: Equatable {
    enum State: Equatable {
        case absent, ok, mixed, corrupt, unchecked
        /// A state this build has no name for (a newer box); carries the text to show.
        case unknown(String)

        enum Severity: Equatable { case good, neutral, caution, fault }

        /// From the HELLO_ACK state byte.
        init(wire: UInt8) {
            switch wire {
            case OCBM.bundleAbsent: self = .absent
            case OCBM.bundleOk: self = .ok
            case OCBM.bundleMixed: self = .mixed
            case OCBM.bundleCorrupt: self = .corrupt
            case OCBM.bundleUnchecked: self = .unchecked
            default: self = .unknown("unknown (\(wire))")
            }
        }

        /// From `MGMT_INFO`'s state name.
        init(name: String) {
            switch name {
            case "absent": self = .absent
            case "ok": self = .ok
            case "mixed": self = .mixed
            case "corrupt": self = .corrupt
            case "unchecked": self = .unchecked
            default: self = .unknown(name.isEmpty ? "unknown" : name)
            }
        }

        /// The protocol's own word for the state.
        var name: String {
            switch self {
            case .absent: return "absent"
            case .ok: return "ok"
            case .mixed: return "mixed"
            case .corrupt: return "corrupt"
            case .unchecked: return "unchecked"
            case .unknown(let text): return text
            }
        }

        /// `good` only for a check that ran and passed. `fault` = the id does not describe what runs
        /// (mixed) or cannot be trusted at all (corrupt). `caution` = nothing was checked, or this build
        /// cannot tell. `neutral` = the box simply has no bundle identity, which is not an error.
        var severity: Severity {
            switch self {
            case .ok: return .good
            case .absent: return .neutral
            case .unchecked, .unknown: return .caution
            case .mixed, .corrupt: return .fault
            }
        }

        /// What the reader sees: the two fault states are upper-cased so they cannot pass for "ok" in a
        /// monochrome or colour-blind reading; colour and symbol only repeat it.
        var displayName: String { severity == .fault ? name.uppercased() : name }

        /// One short clause saying what the state means (docs/ocbm/00_PROTOCOL.md, *Bundle identity*).
        var detail: String {
            switch self {
            case .absent: return "this box has no bundle identity"
            case .ok: return "verified at boot"
            case .mixed: return "files on the box differ from the bundle"
            case .corrupt: return "bundle identity files are unusable"
            case .unchecked: return "not verified: the ID is only a claim"
            case .unknown: return "state not known to this app"
            }
        }
    }

    /// 64 lowercase hex digits, or "" when the box reports none.
    let contentID: String
    let state: State
    /// "" = not reported (ACK only, or the metadata on hand describes a different bundle).
    let commit: String
    /// `nil` = not reported. `true` = built from a tree with uncommitted changes.
    let dirty: Bool?
    let built: String

    /// The 12-hex-digit short id `ocbm-host` prints, or "—" when there is none.
    var shortID: String { contentID.isEmpty ? "—" : String(contentID.prefix(12)) }
    /// True for the conditions that must be visible without expanding anything: a failed integrity state
    /// or a dirty build.
    var needsAttention: Bool { state.severity == .fault || dirty == true }
    /// "ok — verified at boot" / "MIXED — files on the box differ from the bundle".
    var stateLine: String { "\(state.displayName) — \(state.detail)" }
    /// The words for the always-visible warning; nil when nothing needs attention.
    var attentionText: String? {
        switch (state.severity == .fault, dirty == true) {
        case (true, true): return "bundle \(state.displayName) · DIRTY"
        case (true, false): return "bundle \(state.displayName)"
        case (false, true): return "bundle DIRTY"
        case (false, false): return nil
        }
    }

    init(contentID: String, state: State, commit: String = "", dirty: Bool? = nil, built: String = "") {
        self.contentID = contentID
        self.state = state
        self.commit = commit
        self.dirty = dirty
        self.built = built
    }

    /// - `infoIsNewer`: the `MGMT_INFO` snapshot was received AFTER the HELLO_ACK. The box re-reads its
    ///   bundle files for both, so the later report is the truer one and wins outright.
    /// - Otherwise the ACK (this connect's own report) supplies id and state, and the snapshot's
    ///   commit/dirty/built are attached ONLY when its `content_id` is this same, non-empty id.
    ///   The snapshot outlives a session (it is kept, marked stale, across a reconnect), so after a
    ///   re-flash it still names the PREVIOUS bundle: printing its commit beside the new id would label
    ///   one build with another's provenance, which is the exact mistake this identity exists to prevent.
    static func merge(ack: BoxBundleIdentity?, info: CCPAInfo.BundleInfo?, infoIsNewer: Bool) -> BoxBundleSummary? {
        func from(_ i: CCPAInfo.BundleInfo) -> BoxBundleSummary {
            BoxBundleSummary(contentID: i.content_id, state: State(name: i.state), commit: i.commit,
                             dirty: i.dirty, built: i.built)
        }
        switch (ack, info) {
        case (nil, nil):
            return nil
        case (nil, let i?):
            return from(i)
        case (let a?, nil):
            return BoxBundleSummary(contentID: a.contentIDHex, state: State(wire: a.state))
        case (let a?, let i?):
            if infoIsNewer { return from(i) }
            let id = a.contentIDHex
            guard !id.isEmpty, id == i.content_id else {
                return BoxBundleSummary(contentID: id, state: State(wire: a.state))
            }
            return BoxBundleSummary(contentID: id, state: State(wire: a.state), commit: i.commit,
                                    dirty: i.dirty, built: i.built)
        }
    }
}
