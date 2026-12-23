import AppKit
import AVFoundation
import os
import Synchronization

/// Application entry point. Creates the window, discovers USB devices, and wires together the OCBM
/// session, video decoders, and audio player.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private nonisolated static let logger = Logger(subsystem: "com.carlink.app", category: "AppDelegate")

    /// Fallback AA test-cert PKCS#12 password when `AA_P12_PASS` is unset (locally-generated bench
    /// cert, not device/network credential material — 09-L7). Hoisted to one site so the literal isn't
    /// duplicated; a Keychain-backed lookup is a separate follow-up, not landed here.
    private nonisolated static let defaultAAP12Password = "carlink"

    /// The AA head-unit PKCS#12, repo-relative `host/aa-headunit/certs/headunit.p12`. Resolution order:
    /// `AA_P12` (the file itself), then `OCBM_ROOT` (the `ocbm/` checkout root), then the checkout this
    /// binary was compiled from — `#filePath` is `<root>/host/MacHost/carlink_macOS/App/AppDelegate.swift`,
    /// so five components up is the root. No home-relative literal: the checkout can live anywhere.
    nonisolated static func aaP12Path(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let root: URL
        if let r = env["OCBM_ROOT"], !r.isEmpty {
            root = URL(fileURLWithPath: r, isDirectory: true)
        } else {
            var u = URL(fileURLWithPath: #filePath)
            for _ in 0..<5 { u.deleteLastPathComponent() }
            root = u
        }
        // AA_P12, then ~/Library/Application Support/Carlink/headunit.p12, then the checkout.
        return AAIdentityFile.resolvePath(env: env, checkoutRoot: root.path)
    }

    private var windowController: MainWindowController!
    private var usbManager: USBDeviceManager!
    private var transport: USBTransport?
    /// OCBM committed-model host session (replaces `adapter` for the A/V-verification build).
    private var ocbmClient: OCBMClient?
    private var ocbmBridge: OCBMAVBridge?
    private var ocbmCoordinator: OCBMSessionCoordinator?   // task #29: delegate reactions + A/V watchdog
    // App-driven SETUP (plan P3): the host authors the RTSP/SETUP response the phone sees, relayed from
    // the box over CH_RTSP. Both nil unless the pushed config sets `appDrivenSetup` — box-driven otherwise.
    private var controlRelay: OCBMControlRelay?
    private var setupSession: AirPlaySetupSession?
    private var mainDecoder: VideoDecoder?
    /// Dedicated decoder for the ALT / navigation (instrument-cluster) video stream.
    private var altDecoder: VideoDecoder?
    /// Live AA head-unit session (AA_CONNECT / mode-event driven) — retained for its lifetime.
    private var aaSession: AASession?
    /// The CarPlay decoder + video layer parked while an AA session owns the window. AA installs its
    /// OWN decoder into `carPlayView`, so without this a box mode change back to CarPlay would render
    /// into an orphaned layer. Non-nil exactly while `aaSession` is live over OCBM.
    private var parkedCarPlayDecoder: VideoDecoder?
    private var parkedCarPlayLayer: AVSampleBufferDisplayLayer?
    /// Bumped by every AA start AND every AA stop. `AASession` is built on a background queue, so
    /// `aaSession` is assigned some milliseconds AFTER the start — a stop landing in that window
    /// (box re-arbitrates, phone yanked) would otherwise find `aaSession` nil, skip `shutdown()`,
    /// and then have the late session assign itself over the cleared state: a zombie that never
    /// sends BYEBYE and permanently fails the `aaSession == nil` guard on the next start. The
    /// background block re-checks this generation before adopting the session.
    private var aaGeneration: Int = 0
    /// The CH_IP transport of the current (or still-being-built) AA session. Tracked SEPARATELY from
    /// `aaSession` because the stream is opened synchronously at start while the session that owns it
    /// is built on a background queue: a stop in that window has to close the stream itself, or the
    /// box keeps relaying a conn nobody reads.
    private var aaTransport: AAOCBMTransport?
    /// Plan A04: decoder of the AA cluster sink while a session declares one; its layer is in the
    /// Nav / Alt Video window for that session (the CarPlay alt layer is re-attached at stop).
    private var aaClusterDecoder: VideoDecoder?
    /// AA presentation holds: P-02 seed keyframe, P-03 stale link. The layer shows when both are off.
    private var aaSeedHold = false
    private var aaLinkStale = false
    private var audioPlayer: AudioPlayer?
    /// One log line per launch when two-finger input is withheld (multi-touch not in the pushed config).
    private var multiTouchOffLogged = false
    /// One app-log line per touch contact start/end with its origin (HostDiagnostics.swift).
    private var touchLog = TouchContactLog()

    private func logTouch(lane: String, id: UInt32, phase: TouchContactLog.Phase, x: Float, y: Float) {
        if let line = touchLog.note(lane: lane, id: id, phase: phase, x: x, y: y, origin: TouchOriginContext.current) {
            Self.logger.info("\(line, privacy: .public)")
        }
    }
    private var controlServer: ControlServer?
    private var micCapture: MicCapture?
    /// The AA-over-OCBM Siri/telephony mic, separate from `micCapture` (09-M1): `startAAOverOCBM` used
    /// to overwrite `micCapture` with an AA-only instance, so `stopAAOverOCBM` operated on what was by
    /// then the AA mic and never restored the CarPlay uplink — the next CarPlay `onUplinkGate` fired on
    /// a `MicCapture` whose `onPCMData` had been nilled, capturing audio into a silent no-op.
    private var aaMicCapture: MicCapture?
    // Wireless SSP Numeric-Comparison pairing: the live 6-digit code (nil = none) + the last watchdog
    // status, so the code can take priority over "Waiting for phone…" while pairing and restore after.
    private var activePairingCode: String?
    private var lastCoordStatus: String = ""

    /// Consecutive USB-claim failures for the currently attached adapter;
    /// bounds the automatic re-scan retries in setupDevice.
    private var claimRetryCount = 0

    /// Monotonic USB hotplug-event generation (audit A1). Bumped synchronously in each IOKit
    /// connect/disconnect callback (delivered in order on the manager's serial notifyQueue), so a
    /// disconnect Task can tell whether a NEWER event (a fast replug's connect) has already superseded
    /// it — preventing a stale `endSession` from tearing down a freshly-built session when the two
    /// unstructured `Task { @MainActor }` hops run out of order. A `Mutex` because it is read/written from
    /// the nonisolated callbacks AND the main actor.
    private let usbEventGen = Mutex<UInt64>(0)

    /// Highest `CT_PROJ_MODE` sequence already applied. OCBMClient stamps each mode event on its
    /// serial read queue (the box's emission order); each event is applied on the main actor via its
    /// own `Task` hop, and two hops can land out of order — the `usbEventGen` hazard. Without this
    /// the loser would win: a stale `pmWiredAa` applied after a newer `pmNone` would park CarPlay and
    /// open a CH_IP stream to a bridge the box has already torn down. ocbmd does NOT throttle its
    /// first emission after a SUBSCRIBE reset, so back-to-back modes are reachable in practice.
    private var lastProjModeSeq: UInt64 = 0
    /// Last projection mode the box reported (wire code). Drives the self-restart below: ocbmd only
    /// forwards CHANGES of the owner flag (500 ms poll), and a wireless-AA re-bootstrap flips it
    /// wireless-aa → '' → wireless-aa within 2 ms, so after a session that ended on its own no new
    /// mode edge ever arrives (device-measured 2026-09-04: the pump dropped the phone every 30 s for
    /// "no host app opened the AA stream" while the app sat idle). The app owns the retry.
    private var lastProjMode: UInt8 = 0
    private var aaRestartWork: DispatchWorkItem?
    private var aaRestartDelay: TimeInterval = 2
    /// F-31: no automatic re-entry after a phone-initiated exit (see `AAReentryPolicy`).
    private var aaReentry = AAReentryPolicy()
    /// F-33: start ownership for the running AA session's mic capture.
    private var aaMicGate: AAMicGate?
    /// Target and transport label of the last AA start, for "Return to Android Auto".
    private var aaLastStart: (target: String, label: String)?
    /// Diagnostic lever — see the touch handler.
    private static let edgeClampBug = ProcessInfo.processInfo.environment["AA_EDGE_CLAMP_BUG"] == "1"

    nonisolated static let logFileURL: URL = {
        let tmp = FileManager.default.temporaryDirectory
        return tmp.appendingPathComponent("carlink_macOS.log")
    }()
    private var logFileHandle: FileHandle?

    // MARK: - App Lifecycle

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// `carlink://` control URLs (scheme registered in Info.plist). Lets an operator or a tooling
    /// session drive the few box-management actions without the Settings UI while the app holds the
    /// USB interface: `open -a <this app> carlink://box/enter-ncm` puts the adapter into sticky NCM maintenance
    /// (the `-a` form: LaunchServices does not bind the scheme for a bundle living in a build directory)
    /// mode (same MGMT verb as the Settings button; the button confirms, this path logs). Unknown
    /// paths are logged and ignored.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.scheme?.lowercased() == "carlink" else { continue }
            let target = "\(url.host ?? "")\(url.path)".lowercased()
            switch target {
            case "box/enter-ncm":
                guard ocbmClient != nil else {
                    Self.logger.error("carlink://box/enter-ncm: no OCBM client — box not connected")
                    continue
                }
                Self.logger.warning("carlink://box/enter-ncm: sending MGMT_ENTER_NCM — box reboots into NCM (return over ssh)")
                CCPABridge.shared.enterNCM()
            case "box/reboot":
                Self.logger.warning("carlink://box/reboot: sending MGMT_REBOOT")
                CCPABridge.shared.reboot()
            default:
                Self.logger.error("carlink:// URL ignored — unknown target \(target, privacy: .public)")
            }
        }
    }

    /// Simulator state → the VehicleDataProtocol catalog accessories (step D4): on every change
    /// of the simulated values and four times a second for the location source's speed. Nothing
    /// is read while no catalog accessory is enabled; `VDPService.vehicleChanged` sends changes only.
    private func startVDPVehicleFeed() {
        let push: @Sendable () -> Void = {
            guard !VDPService.shared.enabledAccessories.isEmpty else { return }
            var s = AccessoryFeedsService.shared.vehicleState()
            s.fix = LocationFeedService.shared.snapshot(pollSource: true).fix
            VDPService.shared.vehicleChanged(s)
        }
        NotificationCenter.default.addObserver(forName: AccessoryFeedsService.didChange, object: nil, queue: nil) { _ in push() }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "carlink.vdp.vehicle", qos: .utility))
        t.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(50))
        t.setEventHandler(handler: push)
        t.resume()
        vdpVehicleTimer = t
    }
    private var vdpVehicleTimer: DispatchSourceTimer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupFileLogging()
        FileLogger.shared.start()
        Self.logger.info("CarLink macOS starting...")
        // Debug control server (off unless CARLINK_CTRL_PORT is set). At LAUNCH, not on device
        // attach: it must be reachable with no adapter present, and its whole point is to be
        // available before anyone starts pressing things. See ControlServer for why it exists.
        if let ctrl = ControlServer() { ctrl.start(); self.controlServer = ctrl }
        // Main-window fit to a view area that is a sub-rect of the coded frame (CarPlay).
        ScreenGeometry.onChange = { g in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { (NSApp.delegate as? AppDelegate)?.applyViewAreaFit(g) }
            }
        }
        // Vehicle data (plan G6 / L10): the model's init hands the saved "Provide GPS to the phone"
        // setting to the location feed; then restore the feed enable and the location source.
        _ = VehicleConfigModel.shared
        VehicleDataController.shared.restore()
        startVDPVehicleFeed()
        // Read the Android Auto identity file now, off the session start path: a macOS privacy
        // prompt for its folder is raised at launch, not during a phone's 10 s connect window.
        let aaIdentity = Self.aaP12Path()
        AASession.defaultLog("AA identity: path \(aaIdentity)"
            + (AAIdentityFile.isUnderProtectedFolder(aaIdentity)
               ? " — under a macOS privacy-protected folder; the read can wait on a consent prompt for each new build. "
                 + "Preferred location: \(AAIdentityFile.applicationSupportPath())" : ""))
        AAIdentityFile.shared.preload(aaIdentity)
        // Route scripted taps through the real delegate entry point, so injected touches take the
        // identical path (and identical coordinate scaling) as a tap from the trackpad.
        // 11-M2: route through the delegate entry point matching whichever protocol is ACTIVE — the AA
        // path (`didTouch`) is a no-op with `aaSession == nil`, which under CarPlay silently dropped
        // every scripted tap while `ControlServer.tap` still reported "OK". CarPlay's delegate entry
        // point is `didMultiTouch`, in normalized 0..1 Float32 (not `didTouch`'s 0..10000 UInt32 AA
        // space), so convert here rather than at the CarPlayView layer.
        ControlsBridge.shared.injectTouch = { [weak self] action, x, y in
            guard let self else { return }
            if ControlsBridge.shared.isAndroidAuto {
                self.carPlayView(self.windowController.carPlayView, didTouch: action, x: x, y: y)
            } else {
                let mtAction: MultiTouchAction
                switch action {
                case .down: mtAction = .down
                case .up:   mtAction = .up
                case .move: mtAction = .move
                }
                self.carPlayView(self.windowController.carPlayView, didMultiTouch: mtAction,
                                  x: Float32(x) / 10000, y: Float32(y) / 10000)
            }
        }
        ControlsBridge.shared.injectTouchTwo = { [weak self] points in
            guard let self else { return }
            self.carPlayView(self.windowController.carPlayView, didMultiTouchTwo: points)
        }
        if let url = FileLogger.shared.currentLogURL {
            Self.logger.info("Session log: \(url.path, privacy: .public)")
        }

        // Create window
        windowController = MainWindowController()
        windowController.window?.delegate = self
        observeSleepWake()
        windowController.showWindow(nil)
        windowController.window?.makeKeyAndOrderFront(nil)
        // The borderless video window's controls live in its attached floating control box, created by
        // the window controller as a child window that moves with the video.

        // AA visual-proof player (docs/androidauto/01_SESSION_AND_AV.md Phase 1): AA_PLAY=/path.h264 plays a captured
        // Android Auto stream through the real decoder+view, no box/phone. Skips USB.
        if let aaPath = ProcessInfo.processInfo.environment["AA_PLAY"] {
            let decoder = VideoDecoder()
            decoder.label = "aa-debug"
            self.mainDecoder = decoder
            windowController.window?.title = "CarLink — AA debug player"
            AADebugPlayer.start(path: aaPath, view: windowController.carPlayView, decoder: decoder)
            Self.logger.info("AA debug player: \(aaPath, privacy: .public)")
            return
        }

        // AA LIVE head-unit session (docs/androidauto/01_SESSION_AND_AV.md Phase 1): AA_CONNECT=host:port runs the
        // full AA engine (TLS+GAL+demux) against the phone's head-unit server (adb
        // forward), rendering into the real decoder/view. Skips USB.
        if let aaConn = ProcessInfo.processInfo.environment["AA_CONNECT"] {
            startAALiveSession(target: aaConn)
            return
        }

        // Reset USB devices from any stale state, then start scanning
        usbManager = USBDeviceManager()
        usbManager.delegate = self
        let mgr = usbManager!
        DispatchQueue.global(qos: .userInitiated).async {
            mgr.resetDevicesOnLaunch()
            mgr.startScanning()
        }

        Self.logger.info("Waiting for CPC200-CCPA adapter...")
    }

    /// System sleep suspends the renderer and the USB link without telling the decoder. Before
    /// sleep, lift any finger still down; after wake, flush both lanes and ask for a keyframe so
    /// the picture restarts on an IDR instead of continuing a chain the renderer no longer holds.
    private func observeSleepWake() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                Self.logger.info("system will sleep — releasing touches")
                self?.ocbmClient?.releaseAllTouches(reason: "system sleep")
            }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resyncVideo(reason: "system wake") }
        }
    }

    /// Flush the video lanes and request a keyframe on each (through the decoder's owner callback,
    /// so it reaches whichever protocol feeds the lane).
    private func resyncVideo(reason: String) {
        mainDecoder?.resync(reason: reason)
        altDecoder?.resync(reason: reason)
    }

    /// Main-window occlusion state at the last `windowDidChangeOcclusionState`.
    private var mainWindowVisible = true

    // Note: windowWillClose terminates the app when the main window closes,
    // which also covers the "last window" case — a separate
    // applicationShouldTerminateAfterLastWindowClosed would be unreachable.

    func applicationWillTerminate(_ notification: Notification) {
        aaSession?.shutdown(cause: .appQuit)   // clean AA BYEBYE so the phone doesn't retain a stale session
        teardown()
        // STDERR_FILENO was dup2'd onto logFileHandle's descriptor at launch. Point stderr at
        // /dev/null BEFORE closing the handle, or late teardown writes (framework NSLog etc.) land
        // on whatever recycles that fd number.
        redirectStderrToDevNull()
        try? logFileHandle?.close()
        // FileLogger.stop() drains OSLogStore synchronously — under a large backlog that can take
        // seconds. Run it on a background queue and bound the wait so quit proceeds within ~2 s
        // either way (a truncated final batch beats a beachballed quit).
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            FileLogger.shared.stop()
            drained.signal()
        }
        _ = drained.wait(timeout: .now() + 2.0)
    }

    /// Repoint stderr at /dev/null. Called at quit before closing the log file handle that
    /// STDERR_FILENO was dup2'd onto (see setupFileLogging), so stderr never aliases a recycled fd.
    private func redirectStderrToDevNull() {
        let devnull = open("/dev/null", O_WRONLY)
        guard devnull >= 0 else { return }
        dup2(devnull, STDERR_FILENO)
        close(devnull)
    }

    /// Start a live AA head-unit session against `host:port` (from AA_CONNECT), rendering
    /// into the main window's decoder/view. Runs the blocking session on a background thread.
    private func startAALiveSession(target: String) {
        let parts = target.split(separator: ":")
        let host = parts.count >= 2 ? String(parts[0]) : "127.0.0.1"
        let port = UInt16(parts.count >= 2 ? String(parts[1]) : target) ?? 5277
        let p12 = Self.aaP12Path()
        let password = ProcessInfo.processInfo.environment["AA_P12_PASS"] ?? Self.defaultAAP12Password

        let decoder = VideoDecoder()
        decoder.label = "aa-live"
        self.mainDecoder = decoder
        let view = windowController.carPlayView
        view.videoLayer.removeFromSuperlayer()
        view.videoLayer = decoder.displayLayer
        decoder.displayLayer.videoGravity = .resizeAspect
        decoder.displayLayer.frame = view.bounds
        view.layer?.addSublayer(decoder.displayLayer)
        view.isAndroidAuto = true
        view.delegate = self   // route mouse->touch to the AA input channel
        applyAAVideoSize(width: 800, height: 480) // initial; refined from the decoder below
        windowController.window?.title = "CarLink — Android Auto (live)"
        // Drive the window/video geometry from the ACTUAL decoded resolution (not a
        // hardcoded tier), so AA's negotiated video size scales correctly — the same
        // onDimensions auto-sizing the CarPlay/cluster path uses.
        decoder.onDimensions = { [weak self] w, h in
            DispatchQueue.main.async { self?.applyAAVideoSize(width: w, height: h) }
        }

        // Snapshot the vehicle profile HERE, on the main actor, and hand the value to the session
        // thread — the AA engine must not reach into the observable model from its own thread.
        // Rendered from the NEUTRAL profile (W2, 2026-09-04), not the six CarPlay-shaped fields;
        // `theme == .auto` is resolved here because AACapability must stay AppKit-free.
        let cap = AACapability(profile: VehicleConfigModel.shared.profile,
                               adapter: VehicleConfigModel.shared.adapterSettings,
                               autoThemeIsDark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        let player = self.audioPlayer   // AA's three sinks play through the same engine as CarPlay
        DispatchQueue.global(qos: .userInitiated).async {
            guard let transport = AATCPTransport(host: host, port: port) else {
                AASession.defaultLog("TCP connect to \(host):\(port) failed"); return
            }
            guard let session = AASession(transport: transport, decoder: decoder,
                                          p12Path: p12, p12Password: password,
                                          capability: cap, audio: player,
                                          log: AASession.defaultLog) else {
                AASession.defaultLog("session init failed (p12?)"); return
            }
            DispatchQueue.main.async {
                AASession.defaultLog("AA start 4/5: session adopted on the main thread (TCP)")
                self.aaSession = session
                ControlsBridge.shared.aaSession = session
                ControlsBridge.shared.isAndroidAuto = true
            }
            session.run()
            // run() returns when the session ends. Hand the Controls window back rather than leaving
            // `isAndroidAuto` latched: a stale true routes every control at a dead AA session, and
            // disables the decoder's keyframe recovery for whatever runs next. The OCBM path clears
            // this in stopAAOverOCBM; this debug path had no equivalent.
            DispatchQueue.main.async {
                guard self.aaSession === session else { return }   // a newer session already took over
                self.aaSession = nil
                ControlsBridge.shared.aaSession = nil
                ControlsBridge.shared.isAndroidAuto = false
                AASession.defaultLog("TCP session ended — Controls handed back")
            }
        }
        Self.logger.info("AA live session -> \(host):\(port, privacy: .public)")
    }

    /// AA over the OCBM link (§4e): the app is already OCBM-connected + SUBSCRIBEd (which drives the box
    /// session_supervisor to arm_aa → launch aa-bridge). This opens a CH_IP stream to the box aa-bridge
    /// and runs the SAME AASession engine over `AAOCBMTransport` instead of a TCP socket — Android Auto
    /// on the same USB channel as CarPlay. Normally driven by the box's `ctProjMode` mode event
    /// (`pmWiredAa`); `AA_OCBM=1` (+ optional `AA_OCBM_TARGET`, default the box aa-bridge loopback)
    /// forces it for a box whose ocbmd predates that event.
    /// Re-open the AA stream after a session ended on its own while the box still reports an AA mode
    /// (see `lastProjMode`). Back-off 2 s → 4 s → 8 s → 10 s cap, reset by any mode event or by a
    /// session that ran long enough to have been real. A mode change to anything else cancels it.
    private func scheduleAARestart(client: OCBMClient, target: String, transportLabel: String,
                                   ranFor: TimeInterval) {
        guard lastProjMode == OCBM.pmWiredAa || lastProjMode == OCBM.pmWirelessAa,
              client === ocbmClient, aaReentry.allowsAutoRestart else { return }
        if ranFor > 30 { aaRestartDelay = 2 }
        let delay = aaRestartDelay
        aaRestartDelay = min(aaRestartDelay * 2, 10)
        Self.logger.info("AA session ended while the box still reports \(OCBM.projModeName(self.lastProjMode), privacy: .public) — reopening the stream in \(Int(delay), privacy: .public) s")
        aaRestartWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak client] in
            guard let self, let client, client === self.ocbmClient,
                  self.lastProjMode == OCBM.pmWiredAa || self.lastProjMode == OCBM.pmWirelessAa,
                  self.aaReentry.allowsAutoRestart
            else { return }
            self.startAAOverOCBM(client: client, target: target, transportLabel: transportLabel)
        }
        aaRestartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startAAOverOCBM(client: OCBMClient, target: String, transportLabel: String = "wired") {
        guard aaSession == nil, parkedCarPlayDecoder == nil else {
            Self.logger.info("AA-over-OCBM already running — ignoring duplicate start")
            return
        }
        let p12 = Self.aaP12Path()
        let password = ProcessInfo.processInfo.environment["AA_P12_PASS"] ?? Self.defaultAAP12Password

        let decoder = VideoDecoder()
        decoder.label = "aa-ocbm"
        let view = windowController.carPlayView
        // Park the CarPlay decoder/layer rather than dropping it: the box can hand the session back
        // (Android unplugged → iPhone plugged → pmWiredCp), and the OCBM A/V bridge still feeds the
        // parked decoder. `stopAAOverOCBM` puts it back on screen.
        parkedCarPlayDecoder = mainDecoder
        parkedCarPlayLayer = view.videoLayer
        self.mainDecoder = decoder
        // Rebind the metrics monitor to the AA decoder — it was bound to the (now-parked) CarPlay
        // decoder in setupDevice and would otherwise keep sampling a decoder no longer receiving frames,
        // reporting 0 fps for the whole AA session while AA video plays fine.
        StreamMetricsMonitor.shared.bindDecoders(main: decoder, alt: altDecoder)
        view.videoLayer.removeFromSuperlayer()
        view.videoLayer = decoder.displayLayer
        decoder.displayLayer.videoGravity = .resizeAspect
        decoder.displayLayer.frame = view.bounds
        view.layer?.addSublayer(decoder.displayLayer)
        view.isAndroidAuto = true
        view.delegate = self
        applyAAVideoSize(width: 800, height: 480)
        windowController.window?.title = "CarLink — Android Auto (OCBM)"
        decoder.onDimensions = { [weak self] w, h in
            DispatchQueue.main.async { self?.applyAAVideoSize(width: w, height: h) }
        }

        aaGeneration &+= 1
        let gen = aaGeneration
        // Distinct CH_IP conn id per attempt. With a fixed id, a superseded session's late
        // `ipClose` would tear down the stream a NEWER session had already opened under the same id.
        let transport = AAOCBMTransport(client: client,
                                        connId: 0x00AA &+ UInt16(truncatingIfNeeded: gen & 0x3F),
                                        target: target)
        // Mic source: the phone opens channel 9 on an Assistant tap and waits for audio. Reuse the
        // CarPlay capture engine at AA's advertised 16 kHz mono.
        let aaMic = MicCapture()
        self.aaMicCapture = aaMic
        let micGate = AAMicGate()
        self.aaMicGate = micGate
        aaLastStart = (target, transportLabel)
        ControlsBridge.shared.aaReturnAvailable = false
        aaTransport = transport
        let cap = AACapability(profile: VehicleConfigModel.shared.profile,   // main-actor snapshot; see above
                               adapter: VehicleConfigModel.shared.adapterSettings,
                               autoThemeIsDark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        // T4: margins → the window follows the VISIBLE size and the view centre-crops the codec frame.
        aaVisibleSize = cap.hasMargins ? (Int(cap.touchSize.w), Int(cap.touchSize.h)) : nil
        view.aaMarginCrop = cap.hasMargins
        // P-04: crop anchor from the profile option; `auto` starts centred and follows the probe.
        let codecW = Int(cap.resolution.size.w), codecH = Int(cap.resolution.size.h)
        let visW = Int(cap.touchSize.w), visH = Int(cap.touchSize.h)
        let anchorOption = cap.marginAnchor
        view.aaCropGeometry = cap.hasMargins ? (codecW, codecH, visW, visH) : nil
        view.aaCropPlacement = cap.hasMargins ? AAMarginProbe.placement(option: anchorOption, probe: nil) : .centered
        view.aaMultiTouch = cap.multiTouch
        aaSeedHold = false
        aaLinkStale = false
        // Plan A04: a cluster sink renders into the Nav / Alt Video window. The window opens on the
        // first cluster frame (`onClusterFrame`), as it does for CarPlay's alt stream.
        var clusterDecoder: VideoDecoder?
        if let cl = cap.cluster {
            let d = VideoDecoder()
            d.label = "aa-cluster"
            d.onDimensions = { w, h in AltVideoWindowController.shared.applyVideoSize(width: w, height: h) }
            AltVideoWindowController.shared.attach(layer: d.displayLayer)
            clusterDecoder = d
            aaClusterDecoder = d
            AASession.defaultLog("AA cluster display: decoder attached to the Nav / Alt Video window "
                                 + "(declared \(cl.resolution.size.w)x\(cl.resolution.size.h), ch \(cl.channel))")
        }
        if cap.hasMargins {
            AASession.defaultLog("AA margin crop: codec=\(codecW)x\(codecH) margins=\(codecW - visW)x\(codecH - visH) "
                                 + "option=\(anchorOption.rawValue) crop=\(view.aaCropPlacement.label) (probe on the first IDR)")
            // Keyframe-only shadow decode of the first IDRs: measure the margin bands, log them, and
            // under `auto` apply a detected top/left placement. Up to 5 IDRs if inconclusive.
            let tap = FrameTap()
            let attempts = Atomic<Int>(0)
            tap.probe = { [weak self] pb in
                guard let lines = FrameTap.lumaLines(pb) else { return false }
                let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
                let r = AAMarginProbe.classify(rows: lines.rows, cols: lines.cols, visibleW: visW, visibleH: visH)
                let n = attempts.add(1, ordering: .relaxed).newValue
                let done = r.conclusive || n >= 5
                let applied = AAMarginProbe.placement(option: anchorOption, probe: r.conclusive ? r : nil)
                AASession.defaultLog(AAMarginProbe.logLine(codecW: w, codecH: h, visibleW: visW, visibleH: visH,
                                                           r: r, option: anchorOption, applied: applied)
                                     + " attempt=\(n)" + (done ? "" : " (inconclusive — retrying on the next IDR)"))
                if done {
                    DispatchQueue.main.async {
                        guard let self, self.aaGeneration == gen else { return }
                        self.windowController.carPlayView.aaCropPlacement = applied
                    }
                }
                return !done
            }
            decoder.frameTap = tap
        }
        decoder.displayLayer.opacity = 1
        applyAAVideoSize(width: Int(cap.resolution.size.w), height: Int(cap.resolution.size.h))
        // AA owns the view: assert it visible now (isStreaming true, overlay hidden) so a stale
        // CarPlay !streaming state or a coordinator phone-ABSENT cannot leave the AA layer hidden.
        view.setStreaming(true)
        let player = self.audioPlayer   // AA's three sinks play through the same engine as CarPlay
        DispatchQueue.global(qos: .userInitiated).async {
            guard let session = AASession(transport: transport, decoder: decoder,
                                          p12Path: p12, p12Password: password,
                                          capability: cap, audio: player, transportLabel: transportLabel,
                                          clusterDecoder: clusterDecoder,
                                          log: AASession.defaultLog) else {
                AASession.defaultLog("OCBM session init failed (p12? \(p12))")
                transport.close()   // the CH_IP stream is already open — don't leak it
                DispatchQueue.main.async {
                    // Give the window back to CarPlay. Without this the parked state stays set, and
                    // the re-entry guard above silently swallows EVERY later start — one missing p12
                    // would disable Android Auto for the life of the app. Skip if a newer start has
                    // since taken ownership of that state.
                    guard self.aaGeneration == gen else { return }
                    self.stopAAOverOCBM(reason: "AA session init failed")
                }
                return
            }
            DispatchQueue.main.async {
                guard self.aaGeneration == gen else {
                    // A stop ran while this session was being built. Never adopt it — shut it down
                    // (sends BYEBYE + closes the CH_IP stream) and leave the cleared state alone.
                    AASession.defaultLog("session start superseded — shutting it down without adopting")
                    DispatchQueue.global(qos: .utility).async { session.shutdown(cause: .superseded) }
                    return
                }
                session.onMicStart = { [weak session] rate, ch in
                    // A denied/busy mic otherwise fails silently inside MicCapture and the phone's
                    // Assistant waits forever for audio that will never come. Say so plainly.
                    let auth = AVCaptureDevice.authorizationStatus(for: .audio)
                    if auth != .authorized {
                        AASession.defaultLog("MIC NOT AUTHORIZED (status=\(auth.rawValue)) — Assistant will hear silence")
                    }
                    // F-33: start only while this session still owns the mic. `stopAAOverOCBM`
                    // revokes the gate before it stops the capture, so a MIC OPEN handled after the
                    // stop cannot leave the Mac microphone running.
                    let started = micGate.startIfLive {
                        aaMic.onPCMData = { [weak session] pcm in session?.sendMicPCM(pcm) }
                        aaMic.startCapture(sampleRate: rate, channels: ch)
                    }
                    if !started { AASession.defaultLog("MIC OPEN after the session was stopped — Mac mic NOT started") }
                }
                // F-04 / D11: NATIVE focus hides the AA surface and shows the host's idle view;
                // PROJECTED (phone request or the user's return) shows it again.
                session.onVideoFocus = { [weak self] projected in
                    DispatchQueue.main.async {
                        guard let self, self.aaGeneration == gen else { return }
                        let view = self.windowController.carPlayView
                        if projected {
                            view.setStreaming(true)
                            ControlsBridge.shared.aaReturnAvailable = false
                        } else {
                            view.presentSessionEnded(status: "Android Auto is in the background — Help ▸ Return to Android Auto")
                            ControlsBridge.shared.aaReturnAvailable = true
                        }
                    }
                }
                // P-02: withhold presentation while the seed-keyframe hold is open.
                session.onVideoHold = { [weak self] hold in
                    DispatchQueue.main.async {
                        guard let self, self.aaGeneration == gen else { return }
                        self.aaSeedHold = hold
                        self.applyAAPresentationHold(decoder)
                    }
                }
                // P-03: no inbound bytes for the stale threshold — withhold the frozen frame until
                // data resumes (or the watchdog ends the session).
                session.onLinkStale = { [weak self] stale in
                    DispatchQueue.main.async {
                        guard let self, self.aaGeneration == gen else { return }
                        self.aaLinkStale = stale
                        self.applyAAPresentationHold(decoder)
                    }
                }
                session.onClusterFrame = { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, self.aaGeneration == gen else { return }
                        AltVideoWindowController.shared.noteActivity()
                    }
                }
                session.onMicStop = { aaMic.stopCapture(); aaMic.onPCMData = nil }
                session.onMetadata = { ev in
                    DispatchQueue.main.async { MetadataStore.shared.applyAndroidAuto(ev) }
                }
                AASession.defaultLog("AA start 4/5: session adopted on the main thread (generation \(gen))")
                self.aaSession = session
                // The Controls window routes its intents per protocol (see ControlsBridge): point it
                // at this session so Play/Home/Back/D-Pad become AA key events instead of silently
                // going to a CarPlay client that does not own the box.
                ControlsBridge.shared.aaSession = session
                ControlsBridge.shared.isAndroidAuto = true
                let startedAt = Date()
                DispatchQueue.global(qos: .userInitiated).async {
                    session.run()
                    // run() returned on its OWN (stream ended, protocol error) — nothing else clears
                    // the session, so without this the next pmWiredAa is swallowed by the re-entry
                    // guard and AA stays dark until the box happens to emit pmNone first.
                    DispatchQueue.main.async {
                        guard self.aaGeneration == gen else { return }
                        let cause = session.endCause
                        self.stopAAOverOCBM(reason: "AA session ended on its own (\(cause.rawValue))", cause: cause)
                        // F-31: the phone's own ByeBye is a user exit — no restart; stay idle until
                        // the user returns or a later, separate AA announce.
                        switch self.aaReentry.sessionEnded(cause: cause, now: ProcessInfo.processInfo.systemUptime) {
                        case .stayIdle:
                            if cause == .remoteByebye {
                                Self.logger.info("AA ended by the phone (ByeBye) — staying idle; no automatic re-entry until the user returns or a new AA announce after \(Int(self.aaReentry.quietSeconds), privacy: .public) s quiet")
                                self.windowController.carPlayView.updateStatus("Android Auto closed on the phone — Help ▸ Return to Android Auto")
                                ControlsBridge.shared.aaReturnAvailable = true
                            }
                        case .restartWithBackoff:
                            self.scheduleAARestart(client: client, target: target,
                                                   transportLabel: transportLabel,
                                                   ranFor: Date().timeIntervalSince(startedAt))
                        }
                    }
                }
            }
        }
        Self.logger.info("AA-over-OCBM session -> CH_IP \(target, privacy: .public)")
    }

    /// Tear the AA-over-OCBM session down and give the window back to CarPlay — the box's mode event
    /// left `pmWiredAa` (Android unplugged, or an iPhone took the box). `shutdown()` sends the AA
    /// BYEBYE, without which the phone keeps the stale session and the next connect hits
    /// `IllegalStateException: Already connected` (docs/androidauto/01_SESSION_AND_AV.md Phase 1).
    /// `drainTimeout`: how long to wait for the AA BYEBYE to reach the wire. Mid-session (a box mode
    /// change) this runs on the main actor with a live UI, so it stays short; at teardown/quit the UI
    /// is going away and a single USB write can legitimately take up to ~1.5 s to fail, so give it
    /// room — a lost BYEBYE leaves the phone holding a stale session that breaks the NEXT attach.
    /// User action (Help menu, Controls window): return to Android Auto. With a live session in the
    /// NATIVE-focus state it sends VideoFocusNotification PROJECTED (D11); after a phone-initiated
    /// exit it lifts the re-entry hold and opens the stream again (F-31).
    @MainActor @objc func returnToAndroidAuto(_ sender: Any?) {
        if let session = aaSession {
            let sent = session.requestProjectedFocus()
            Self.logger.info("Return to Android Auto: live session, PROJECTED focus \(sent ? "sent" : "not needed", privacy: .public)")
            if !sent { windowController.carPlayView.setStreaming(true) }
            ControlsBridge.shared.aaReturnAvailable = false
            return
        }
        aaReentry.userRequestedReturn()
        ControlsBridge.shared.aaReturnAvailable = false
        guard let client = ocbmClient, let last = aaLastStart else {
            Self.logger.info("Return to Android Auto: no adapter link or no earlier Android Auto session")
            return
        }
        Self.logger.info("Return to Android Auto: re-entry hold lifted — opening the stream (box mode \(OCBM.projModeName(self.lastProjMode), privacy: .public))")
        startAAOverOCBM(client: client, target: last.target, transportLabel: last.label)
    }

    private func stopAAOverOCBM(reason: String, cause: AAEndCause = .boxModeChange,
                                drainTimeout: TimeInterval = 0.5) {
        guard aaSession != nil || parkedCarPlayDecoder != nil else { return }
        Self.logger.info("AA stop: \(reason, privacy: .public) cause=\(cause.rawValue, privacy: .public)")
        // Supersede any session still being built on the background queue (see `aaGeneration`).
        aaGeneration &+= 1
        // F-33: revoke mic start ownership BEFORE the session is shut down and the capture stopped.
        aaMicGate?.revoke()
        aaMicGate = nil
        // F-30: `shutdown` sends the ByeByeRequest only for an intentional local end (AAByePolicy)
        // and waits up to 500 ms for the phone's response.
        aaSession?.shutdown(cause: cause)
        aaSession = nil
        ControlsBridge.shared.aaReturnAvailable = false
        // F-32: every AA stop clears the AA metadata panes.
        MetadataStore.shared.clearAndroidAuto()
        // Hand the Controls window back to CarPlay. Leaving `isAndroidAuto` set would strand every
        // button on a dead AA session — they would report "cannot express this" instead of reaching
        // the CarPlay client that now owns the box.
        ControlsBridge.shared.aaSession = nil
        ControlsBridge.shared.isAndroidAuto = false
        // Close the stream directly as well: if the session is still being built, `shutdown()` above
        // was a no-op and this is the only thing that closes it. Closing twice is harmless.
        aaTransport?.close()
        aaTransport = nil
        // Stop the mic HERE, not only in endSession: this is the box's normal way of ending AA (phone
        // unplugged, iPhone took the port, re-arbitration). A phone that vanishes mid-utterance never
        // sends MediaStop on channel 9, so without this the capture engine keeps running — a live
        // microphone with nowhere to send audio, until the app quits.
        aaMicCapture?.stopCapture()
        aaMicCapture?.onPCMData = nil
        aaMicCapture = nil
        // shutdown() queues the BYEBYE fire-and-forget on the client's CH_IP write queue; wait (with a
        // bound — see drainIpWrites) for it to reach the wire, because the caller may stop the USB
        // transport immediately after.
        ocbmClient?.drainIpWrites(timeout: drainTimeout)
        // Take the AA decoder's last frame OFF the screen, not just stop feeding it (2026-09-09): a
        // plain flush leaves the presented image, and this layer is what the user is looking at.
        mainDecoder?.clearPresentedFrame()
        let view = windowController.carPlayView
        view.isAndroidAuto = false
        view.aaMarginCrop = false
        view.aaMultiTouch = false
        aaSeedHold = false
        aaLinkStale = false
        // Plan A04: take the cluster frame off the Nav window and give the window back to CarPlay's alt lane.
        if let cluster = aaClusterDecoder {
            cluster.clearPresentedFrame()
            aaClusterDecoder = nil
            AltVideoWindowController.shared.sessionEnded()
            if let alt = altDecoder { AltVideoWindowController.shared.attach(layer: alt.displayLayer) }
        }
        aaVisibleSize = nil
        view.clearAndroidAutoVideoMode()
        if let parked = parkedCarPlayLayer {
            view.videoLayer.removeFromSuperlayer()
            view.videoLayer = parked
            parked.frame = view.bounds
            view.layer?.addSublayer(parked)
        }
        // The parked CarPlay layer comes back holding the last frame of the CarPlay session that
        // PRECEDED AA (measured: remove + re-add restores it). Clear it too, or the first unhide on
        // the next CarPlay attach flashes a screen from minutes ago before the fresh IDR lands.
        parkedCarPlayDecoder?.clearPresentedFrame()
        mainDecoder = parkedCarPlayDecoder
        parkedCarPlayDecoder = nil
        parkedCarPlayLayer = nil
        // Back to the loading presentation NOW — the CarPlay lane has no A/V at this instant, and the
        // coordinator's own setStreaming(false) never reached the view while AA held it (the guard in
        // onStreaming). The resync below re-drives the coordinator so its next progressing tick
        // re-announces streaming; when this runs from endSession the resync's hop is dropped by the
        // coordinator-identity guard and endSession's own "Waiting for adapter" wins.
        view.presentSessionEnded(status: "Waiting for phone…")
        ocbmCoordinator?.resyncAfterAAHandback()
        // Restore the monitor to the CarPlay decoder now back in `mainDecoder`.
        StreamMetricsMonitor.shared.bindDecoders(main: mainDecoder, alt: altDecoder)
        // Restore the CarPlay window geometry the AA 800x480 aspect lock replaced.
        let committed = VehicleConfigModel.persistedMainResolution()
        windowController.window?.contentAspectRatio = NSSize(width: committed.width, height: committed.height)
        windowController.applyResolution(width: CGFloat(committed.width), height: CGFloat(committed.height))
        windowController.window?.title = "CarLink"
        Self.logger.info("AA-over-OCBM stopped — \(reason, privacy: .public)")
    }

    /// Size the AA window/video to the actual decoded resolution: lock the window's
    /// content aspect so the video is displayed 1:1 (no fill-crop, no letterbox), and
    /// tell CarPlayView the video aspect so its AA crop/pillarbox math is correct.
    private func applyAAVideoSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        // The view needs the CODEC aspect (its fill/crop maths); the window is locked to the
        // VISIBLE aspect when margins are declared (T4), else to the coded size as before.
        windowController.carPlayView.updateVideoAspect(width: CGFloat(width), height: CGFloat(height))
        let (ww, wh) = aaVisibleSize ?? (width, height)
        if let win = windowController.window {
            win.contentAspectRatio = NSSize(width: ww, height: wh)
            var f = win.frame
            f.size.height = f.size.width * CGFloat(wh) / CGFloat(ww)
            win.setFrame(f, display: true, animate: false)
        }
    }
    /// Visible (margin-cropped) size of the running AA session, nil when the tier is declared whole.
    private var aaVisibleSize: (Int, Int)?

    /// AA layer opacity from the two presentation holds (P-02 seed keyframe, P-03 stale link).
    private func applyAAPresentationHold(_ decoder: VideoDecoder) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        decoder.displayLayer.opacity = (aaSeedHold || aaLinkStale) ? 0 : 1
        CATransaction.commit()
    }

    // MARK: - File Logging

    private func setupFileLogging() {
        let url = AppDelegate.logFileURL
        // Create/truncate log file
        FileManager.default.createFile(atPath: url.path, contents: nil)
        logFileHandle = FileHandle(forWritingAtPath: url.path)
        _ = try? logFileHandle?.seekToEnd()

        // Redirect stderr to the log file so NSLog output is captured
        let fd = logFileHandle?.fileDescriptor ?? -1
        if fd >= 0 {
            // Duplicate stderr to the log file — NSLog writes to stderr
            dup2(fd, STDERR_FILENO)
        }

        Self.logger.info("Log file: \(url.path, privacy: .public)")
    }

    @MainActor @objc func showKeyboardShortcuts(_ sender: Any?) {
        KeyboardShortcutsPresenter.present(on: windowController.window)
    }

    private static func timestampString() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HHmmss"
        return df.string(from: Date())
    }

    @MainActor @objc func exportLog(_ sender: Any?) {
        let panel = NSSavePanel()
        panel.title = "Export CarLink Log"
        panel.nameFieldStringValue = "carlink_macOS_\(Self.timestampString()).log"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true

        guard let hostWindow = windowController.window else { return }
        panel.beginSheetModal(for: hostWindow) { response in
            guard response == .OK, let dest = panel.url else { return }
            guard let source = FileLogger.shared.currentLogURL else {
                let alert = NSAlert()
                alert.messageText = "Export Failed"
                alert.informativeText = "No active session log. Try restarting the app."
                alert.alertStyle = .warning
                alert.runModal()
                return
            }

            // Flush latest entries to disk, then read the file and append the stderr tail
            // (NSLog / print / crash output) for completeness. All of that — flushSync's
            // OSLogStore drain + fsync, two full-file reads and the write — used to run on the
            // main thread and beachballed the app on large session logs; do it on a utility
            // queue and hop back to main only to report the outcome.
            DispatchQueue.global(qos: .utility).async {
                FileLogger.shared.flushSync()
                let outcome: Result<Int, Error>
                do {
                    var body = try String(contentsOf: source, encoding: .utf8)
                    if let stderrData = try? Data(contentsOf: AppDelegate.logFileURL),
                       !stderrData.isEmpty,
                       let stderrText = String(data: stderrData, encoding: .utf8) {
                        body.append("\n\n=== stderr (NSLog / print / crash output) ===\n")
                        body.append(stderrText)
                    }
                    try body.write(to: dest, atomically: true, encoding: .utf8)
                    outcome = .success(body.utf8.count)
                } catch {
                    outcome = .failure(error)
                }
                Task { @MainActor in
                    switch outcome {
                    case .success(let bytes):
                        Self.logger.info("Log exported: \(dest.path, privacy: .public) (\(bytes) bytes)")
                    case .failure(let error):
                        Self.logger.error("Log export failed: \(error.localizedDescription, privacy: .public)")
                        let alert = NSAlert()
                        alert.messageText = "Export Failed"
                        alert.informativeText = error.localizedDescription
                        alert.runModal()
                    }
                }
            }
        }
    }

    @MainActor @objc func revealLogsInFinder(_ sender: Any?) {
        let dir = FileLogger.logsDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    // MARK: - Help > Adapter Info

    /// CarLink ▸ Settings… — the host-authoritative VehicleConfig editor (the YAML pushed at connect).
    @MainActor @objc func showSettings(_ sender: Any?) {
        SettingsWindowController.shared.show()
    }

    /// Window ▸ Alt Video — the dedicated cluster / navigation video decoder's render surface.
    @MainActor @objc func showAltVideoWindow(_ sender: Any?) {
        AltVideoWindowController.shared.show()
    }

    /// Window ▸ Metadata — live, sidebar-categorized view of every metadata event the box forwards.
    @MainActor @objc func showMetadataWindow(_ sender: Any?) {
        MetadataWindowController.shared.show()
    }

    /// Window ▸ Vehicle Data — location source, live fix and the iAP2 LocationInformation feed state.
    @MainActor @objc func showVehicleDataWindow(_ sender: Any?) {
        VehicleDataWindowController.shared.show()
    }

    /// Window ▸ Box Log — live tail of the box's universal log stream (CH_LOG), combined with the
    /// app's own log via BoxLogStore.
    @MainActor @objc func showBoxLogWindow(_ sender: Any?) {
        BoxLogWindowController.shared.show()
    }

    /// Window ▸ Controls — on-screen buttons for the CarPlay HID/command surfaces.
    @MainActor @objc func showControlsWindow(_ sender: Any?) {
        ControlsWindowController.shared.show()
    }

    /// Window ▸ Control Box — show/hide the main video window's attached control box.
    @MainActor @objc func toggleControlHUD(_ sender: Any?) {
        windowController.toggleControlBox()
    }

    @MainActor @objc func showAdapterInfo(_ sender: Any?) {
        // Repointed (12-M2) at the live box_info_json snapshot: CCPABridge.shared.info is the same
        // CCPAInfo Settings ▸ CCPA renders, kept current by OCBMClient.onBoxInfo →
        // CCPABridge.receiveInfo on every GET_INFO reply. The `state` field still reflects the real
        // session; the fabricated BoxSettings/SWVERSION/session-token/device-info-blob sections from
        // the retired riddlebox info plane are gone.
        let state: String
        if ocbmClient == nil {
            state = "disconnected"
        } else if ControlsBridge.shared.sessionActive {
            state = "streaming"
        } else {
            state = "connected — awaiting stream"
        }
        let snapshot = AdapterInfoPresenter.Snapshot(
            state: state, info: CCPABridge.shared.info, lastUpdated: CCPABridge.shared.lastUpdated,
            boxHealth: CCPABridge.shared.boxHealth, btPhase: CCPABridge.shared.btPhase,
            phoneIdent: CCPABridge.shared.phoneIdent, bundle: CCPABridge.shared.bundleSummary
        )
        AdapterInfoPresenter.present(snapshot: snapshot, on: windowController.window)
    }

    // MARK: - Teardown

    /// Stops all per-session helpers and clears session state. Shared by USB
    /// disconnect, Reset Session, resolution-change re-init, and app quit so
    /// no path can forget a piece (stale voice mode, zombie nav window,
    /// still-ticking call timer, un-nil'd adapter/transport…).
    // MARK: - Main-window fit to the phone's view area (CarPlay)

    /// The view-area fit in force (`get session` → `ultraPresentation.mainCrop`).
    @MainActor private static var currentCrop: ViewAreaCrop?
    @MainActor static var mainCropSnapshot: [String: Any] {
        guard let c = currentCrop else { return ["active": false] }
        return ["active": true, "coded": "\(Int(c.codedW))x\(Int(c.codedH))",
                "viewArea": "\(Int(c.w))x\(Int(c.h))@\(Int(c.x)),\(Int(c.y))"]
    }

    /// A new view-area geometry from the phone: when the view area is a sub-rect of the coded frame
    /// (and not the app's own declared second view area), show only that rect and size the window
    /// to it with the same call the decoder's stream-size change makes
    /// (`MainWindowController.applyResolution`). Full frame again = back to the coded size.
    /// Android Auto owns its own scaling: nothing here while it holds the view.
    @MainActor func applyViewAreaFit(_ g: ScreenGeometry) {
        guard aaSession == nil, parkedCarPlayDecoder == nil else { return }
        let m = VehicleConfigModel.shared
        var excluded: [(Double, Double, Double, Double)] = []
        if m.viewArea2Active {
            excluded.append((Double(m.viewArea2X), Double(m.viewArea2Y), Double(m.viewArea2W), Double(m.viewArea2H)))
        }
        let crop = ViewAreaCrop.decide(codedW: Double(g.codedWidth), codedH: Double(g.codedHeight),
                                       x: Double(g.originX), y: Double(g.originY), w: Double(g.width), h: Double(g.height),
                                       excluded: excluded)
        let view = windowController.carPlayView
        guard crop != view.viewAreaCrop else { return }
        view.viewAreaCrop = crop
        Self.currentCrop = crop
        if let c = crop {
            Self.logger.info("view-area fit: \(g.summary, privacy: .public) — window follows the view area \(Int(c.w))x\(Int(c.h))")
            windowController.applyResolution(width: CGFloat(c.w), height: CGFloat(c.h))
        } else {
            Self.logger.info("view-area fit off: \(g.summary, privacy: .public)")
            windowController.applyResolution(width: CGFloat(g.codedWidth), height: CGFloat(g.codedHeight))
        }
    }

    /// Session teardown: no view-area fit; the window returns to the committed resolution.
    @MainActor private func clearViewAreaFit() {
        let view = windowController.carPlayView
        guard view.viewAreaCrop != nil else { return }
        view.viewAreaCrop = nil
        Self.currentCrop = nil
        let r = VehicleConfigModel.persistedMainResolution()
        windowController.applyResolution(width: CGFloat(r.width), height: CGFloat(r.height))
    }

    @MainActor private func endSession() {
        // HARD requirement: flush + close the box-log session file BEFORE anything below tears the
        // OCBM link down (ocbmClient?.disconnect() sends CT_STOP, and the box may still have CH_LOG
        // frames in flight right up to that point) — a flush that ran after disconnect risks losing
        // the session's last lines to a closed handle. Synchronous by design (BoxLogStore.endSession).
        BoxLogStore.shared.endSession()
        BoxLogSettings.shared.applyNow = nil
        // AA first: its BYEBYE must go out while the OCBM link is still up, or the phone keeps a stale
        // session (docs/androidauto/01_SESSION_AND_AV.md Phase 1 — the next connect then crashes gearhead's :projection process).
        stopAAOverOCBM(reason: "session ended", cause: .userAction, drainTimeout: 2.0)
        // stopAAOverOCBM already stops/clears aaMicCapture; this covers the CarPlay uplink mic.
        micCapture?.stopCapture()
        MetadataStore.shared.onPhoneAudioCommand = nil
        MetadataStore.shared.onSessionState = nil
        MetadataStore.shared.onPhoneRequestUI = nil
        SessionStateTracker.shared.linkReset()
        PhonesStore.shared.linkReset()
        UltraProbeTracker.shared.linkReset()
        LocationFeedService.shared.detach()
        AccessoryFeedsService.shared.detach()
        DataStreamRelay.active?.linkReset()
        DataStreamRelay.active = nil
        VDPService.shared.detach()
        audioPlayer?.stop()
        ocbmClient?.disconnect()   // OCBM: STOP + stop the pipe; lifts any finger still down first
        transport?.stop()
        ocbmClient = nil
        ocbmBridge = nil
        ocbmCoordinator = nil
        controlRelay = nil       // app-driven SETUP relay/session — dropped with the session (plan P3)
        setupSession = nil
        transport = nil
        // clearPresentedFrame, not flush (2026-09-09): flush() keeps the presented image, so the last
        // CarPlay frame stayed on screen after an adapter restart / NCM switch, looking like a live
        // session. It also captured `self` weakly, so with the reference dropped on the next line it
        // usually never ran at all.
        mainDecoder?.clearPresentedFrame()
        mainDecoder = nil   // symmetric with altDecoder — don't keep a stale VideoToolbox session alive
        altDecoder?.clearPresentedFrame()
        altDecoder = nil
        AltVideoWindowController.shared.sessionEnded()   // hide the floating Nav/Alt window
        MetadataStore.shared.resetSession()  // clear stale media/nav/call/artwork across the session (audit M-g)
        // Controls window: drop the session gate + the stale surfaces. Leftover clusterContent would
        // re-arm the alt-window gate on the next connect, and a stale limitedUI/lastSent readout
        // would claim phone state that no longer exists.
        ControlsBridge.shared.sessionEnded()
        // CCPA tab: the OCBM link is gone — clear any latched busy, stop claiming "Connected", and
        // mark the last snapshot stale so pre-unplug data doesn't read as live.
        CCPABridge.shared.sessionEnded()
        // A view-area rect from the previous session must not read as live on the next one — same
        // reasoning as CCPABridge.sessionEnded()'s own clearing of box health / BT phase.
        ScreenGeometry.reset()
        clearViewAreaFit()
        ConfigIntegrity.shared.sessionEnded()   // same reasoning: no stale verdict/RS_OPEN across sessions
        SessionFailureTracker.shared.sessionEnded()   // the APP ended this — drop the open attempt, keep the history
        // Stop the A/V performance sampler + write a final sessionActive:false metrics snapshot.
        StreamMetricsMonitor.shared.stop()
        // Nil the per-session helper too: a stale Task queued before teardown could otherwise touch it
        // on an instance that setupDevice is about to abandon.
        micCapture = nil
        audioPlayer = nil
        // A fresh attach (replug) starts with a clean claim-retry budget.
        claimRetryCount = 0
        // Drop any live SSP Numeric-Comparison code (2026-07-25). The box clears `/tmp/pairing_code`
        // and re-emits CT_PAIRING_CODE on the next SUBSCRIBE, but a teardown that lands MID-pairing
        // (unplug, box reboot) would otherwise leave "Pairing code … — confirm it matches your iPhone"
        // on screen while disconnected, and it takes priority over normal status text on reconnect
        // until the box's clear arrives. Numeric mode only; Just-Works never publishes a code.
        activePairingCode = nil
        // ...and the panel with it, which is what actually takes the Pair/Cancel buttons off screen.
        // Leaving them up over a dead transport offers the user an answer that can no longer be sent.
        windowController.carPlayView.showPairingCode(nil)
        windowController.carPlayView.isAndroidAuto = false
        windowController.carPlayView.clearAndroidAutoVideoMode()
        // Back to the loading screen (2026-09-09). Every path that ends here — USB gone (unplug, adapter
        // restart, NCM switch), transport read-errors, Reset Session, resolution re-init — used to rely
        // on the coordinator's onStreaming(false) to hide the video layer, and none of those paths
        // produces one (the coordinator is nilled above; no phone-ABSENT arrives when the BOX goes).
        // The last frame stayed up, indistinguishable from a live session. "Waiting for adapter" is
        // the truthful state for all of them: a re-init re-enumerates, an unplug awaits the replug.
        windowController.carPlayView.presentSessionEnded(status: "Waiting for adapter...")
    }

    private func teardown() {
        endSession()
        usbManager?.stopScanning()
    }

    /// Format a 6-digit SSP Numeric-Comparison code for the status area, e.g. "418926" →
    /// "Pairing code 418 926 — confirm it matches your iPhone". Grouped 3+3 for legibility.
    /// One-line status while a Numeric-Comparison code is on screen (the code itself renders in
    /// `CarPlayView`'s cell panel — HIG: one piece of information, one place).
    /// One-line status while a Numeric-Comparison code is on screen (the code itself renders in
    /// `CarPlayView`'s cell panel). Wording follows who answers: the phone (default) or this app.
    private static var pairingInstruction: String {
        UserDefaults.standard.bool(forKey: "vc.pairingInteractiveAnswer")
            ? "Does this code match the one on your phone?"
            : "Confirm this code on your phone"
    }


    /// Task #29: a hard USB transport loss (USBTransport's 5-consecutive-read-error disconnect) means the
    /// OCBM pipe is dead — revive the safety net that was dead in the OCBM path by re-initializing the
    /// session, which re-enumerates the still-attached adapter so it reconnects (data hiccup) or awaits a
    /// physical re-plug. Guarded so a duplicate callback during teardown is a no-op.
    @MainActor private func handleOCBMTransportLost(reason: String) {
        guard ocbmClient != nil else { return }
        Self.logger.error("OCBM transport lost: \(reason, privacy: .public) — re-initializing session")
        reinitializeAdapterSession(reason: "OCBM transport lost")
    }

    /// Tears down the current session and re-enumerates the still-attached
    /// adapter so it reappears via IOKit notification → setupDevice →
    /// runInitSequence. The USB scanner stays alive throughout. No-op when
    /// no session is active.
    @MainActor private func reinitializeAdapterSession(reason: String) {
        guard ocbmClient != nil else { return }   // #29: re-init the OCBM session
        Self.logger.info("Re-initializing adapter (\(reason, privacy: .public))...")
        endSession()
        // 09-L1: currently unreachable here (ocbmClient != nil implies a USB path already assigned
        // usbManager), but guard rather than force-unwrap costs nothing.
        guard let mgr = usbManager else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // A legacy adapter re-enumerates and re-attaches through its own IOKit notification.
            if mgr.resetDevicesOnLaunch() { return }
            // An OCBM box (1314:2d00, 1f3a:ace2) is never re-enumerated, so no attach notification
            // follows: the manager still holds the device this session just released. Re-arm the
            // scan so the still-attached box is delivered again and re-claimed (OpenSeize path).
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.reattachSettle) {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // A replug inside the settle window already built a session; leave it alone.
                    guard self.transport == nil, self.ocbmClient == nil, !self.resetInProgress else { return }
                    Self.logger.info("Re-scanning for the still-attached adapter (\(reason, privacy: .public))")
                    mgr.restartScanning()
                }
            }
        }
    }

    /// Delay between releasing a lost transport and re-claiming the device; same settle as Reset Session.
    private static let reattachSettle: TimeInterval = 2.0

    // MARK: - Reset Session (Help menu)

    /// Soft session reset — mirrors carlink_native's "Reset Connection" timing (stop → 2s → start).
    /// The actual disconnect mechanism is endSession() → OCBMClient.disconnect(), whose CT_STOP tells
    /// the box to tear the session down and return to its holding pattern; we then re-enumerate the
    /// still-attached adapter and re-initialize it — recovering from a stuck/flaky CarPlay reconnect
    /// with no physical replug.
    /// True between a Reset Session request and its re-scan; a second ⌃⌘R in
    /// that window would otherwise tear down the session being rebuilt.
    private var resetInProgress = false

    @MainActor @objc func resetSession(_ sender: Any?) {
        guard !resetInProgress else {
            Self.logger.info("[Reset] Reset already in progress — ignoring")
            return
        }
        Self.logger.info("[Reset] Reset Session requested")
        guard transport != nil else {
            // No session — nothing to reset; just refresh the scan. `usbManager` is an IUO never
            // assigned on the AA_PLAY/AA_CONNECT debug paths (09-L1) — guard rather than force-unwrap,
            // or ⌃⌘R with no transport traps here.
            guard let usbManager else { return }
            Self.logger.info("[Reset] No active session — restarting scan")
            usbManager.stopScanning()
            usbManager.startScanning()
            return
        }
        resetInProgress = true
        // STOP: the teardown's OCBMClient.disconnect() sends CT_STOP — the real drop-the-session
        // signal in the committed model. (The legacy header-only DisconnectPhone(0x0F) +
        // CloseDongle(0x15) frames that used to be queued here were removed: they are 0x55AA55AA
        // legacy-protocol messages the OCBM box resync-skips as junk, so they never did anything.)
        // Never block the main thread on the write pipe here — a wedged pipe is often the very
        // reason the user is resetting. The 0.5s grace gives a healthy pipe room to flush the STOP;
        // stop() aborts a stuck one.
        windowController.window?.title = "CarLink — Resetting…"
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.teardown()  // endSession + stopScanning (zeroes currentDeviceService)
            // START: after a short settle, re-scan → re-detect the still-attached
            // adapter → usbDeviceDidConnect → setupDevice → runInitSequence.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                Self.logger.info("[Reset] Re-scanning for adapter…")
                self.resetInProgress = false
                // 09-L5: a fresh attach overwrites this via setupDevice, but if the re-scan finds
                // nothing the title was otherwise stuck at "Resetting…" forever.
                self.windowController.window?.title = "CarLink"
                self.usbManager.startScanning()
            }
        }
    }

    // MARK: - Device Setup

    // (Removed the old hardcoded `vehicleConfigYAML(width:height:)` template — dead code superseded by
    // `VehicleConfigModel` (Settings ▸ Configuration), which is the sole source of the pushed YAML. Audit.)

    private func setupDevice(service: io_service_t) {
        // USBDeviceManager handed us a retained reference for this async hop.
        defer { IOObjectRelease(service) }

        // Re-entry guard (audit H2): if a session is somehow already live (a duplicate
        // usbDeviceDidConnect without an intervening disconnect), tear it down first so we never abandon
        // a running OCBMClient (whose bulk-read loop keeps going) or put two clients on the same USB pipe.
        if transport != nil || ocbmClient != nil {
            Self.logger.info("setupDevice: a session was already live — ending it before re-setup")
            endSession()
        }
        // Clear any stale "Disconnected" title from a prior teardown; it advances to "CarLink — CarPlay"
        // when frames flow (audit M-d — the old phone-type title path is dead over OCBM).
        windowController.window?.title = "CarLink"

        // Claim the USB interface. On failure (lost exclusive-access race,
        // enumeration hiccup) the manager still holds this device, so no new
        // attach will ever fire — re-scan a few times instead of sitting idle
        // until a physical replug.
        guard let claimed = USBInterfaceClaimer.claim(deviceService: service) else {
            Self.logger.error("Failed to claim USB interface")
            claimRetryCount += 1
            if claimRetryCount <= 3 {
                Self.logger.info("Retrying adapter claim (attempt \(self.claimRetryCount, privacy: .public)/3) in 2s")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self else { return }
                    self.usbManager.stopScanning()
                    self.usbManager.startScanning()
                }
            }
            return
        }
        claimRetryCount = 0

        // Create transport
        let transport = USBTransport(
            interfaceRef: claimed.interfaceRef,
            deviceRef: claimed.deviceRef,
            bulkIn: claimed.bulkInPipe,
            bulkOut: claimed.bulkOutPipe
        )
        self.transport = transport

        // Create H.264 decoder — give it the view's display layer
        let decoder = VideoDecoder()
        decoder.label = "main"
        // Bench-only shadow decode for the ControlServer's `shot` (see FrameTap): the CarPlay MAIN
        // lane only, and only when the control server is on — a second hardware decode nobody can
        // read would be a pure cost. The AA and alt/cluster lanes are deliberately not tapped.
        if controlServer != nil { decoder.frameTap = FrameTap.shared }
        self.mainDecoder = decoder
        // 05-M3 (verify_02, APPROVED): mirror the alt lane's onDimensions wiring below (`altDecoder
        // .onDimensions`) — without this the main lane's window sizing/aspect never followed the
        // decoded stream, only the configured resolution, which skewed touch mapping when they diverged.
        decoder.onDimensions = { [weak self] w, h in
            guard let self else { return }
            // A view-area fit keeps the window on the view area's size (`applyViewAreaFit`).
            if let c = self.windowController.carPlayView.viewAreaCrop {
                self.windowController.applyResolution(width: CGFloat(c.w), height: CGFloat(c.h))
            } else {
                self.windowController.applyResolution(width: CGFloat(w), height: CGFloat(h))
            }
        }

        // Replace the view's video layer with the decoder's layer
        let view = windowController.carPlayView
        view.videoLayer.removeFromSuperlayer()
        view.videoLayer = decoder.displayLayer
        decoder.displayLayer.videoGravity = .resizeAspect
        decoder.displayLayer.frame = view.bounds
        view.layer?.addSublayer(decoder.displayLayer)

        // Create audio player
        let audio = AudioPlayer()
        audio.start()
        self.audioPlayer = audio

        // ── OCBM committed-model chain (A/V verification) ──────────────────────────────────────────
        // Replaces the riddlebox AdapterProtocol. As the host app in the committed model, our SUBSCRIBE
        // commands the box IDLE→projection→ARM (docs/carplay/02_SESSION_LIFECYCLE.md); the heartbeat keeps the session alive. The box
        // forwards ENCRYPTED A/V + hands the per-stream key; OCBMAVDecrypt decrypts (ChaCha20) and the
        // OCBMAVBridge feeds the reused VideoDecoder + AudioPlayer. Input (touch/mic), nav, calls, and
        // now-playing are deferred past this A/V-verification milestone.
        // Dedicated ALT / navigation (cluster) decoder — a full duplicate of the main video decoder,
        // rendered in the Alt Video window. Fed only when the box forwards CH_ALT_VIDEO (a second
        // screen stream); dormant otherwise.
        let altDecoder = VideoDecoder()
        altDecoder.label = "alt"
        self.altDecoder = altDecoder
        AltVideoWindowController.shared.attach(layer: altDecoder.displayLayer)
        // Auto-size the floating Nav/Alt window to the cluster stream's ACTUAL coded resolution and
        // lock its aspect (no letterbox; aspect-preserving user resize) — same behavior as the main
        // window. iOS picks the cluster size, so drive it from the decoder, not the requested config.
        altDecoder.onDimensions = { w, h in AltVideoWindowController.shared.applyVideoSize(width: w, height: h) }
        // Cluster video (Ultra): from the committed config — the one this link pushes.
        let committed = VehicleConfigModel.shared.committedConfig
        let clusterVideo = (committed?.ultraProbe.clusterVideoWanted ?? false) && (committed?.altVideoStreamsPresent ?? false)
        ControlsBridge.shared.configureClusterVideo(clusterVideo)
        AltVideoWindowController.shared.configureCluster(clusterVideo, width: committed?.altWidth ?? 0, height: committed?.altHeight ?? 0)
        if clusterVideo {
            Self.logger.info("cluster video on: cluster \(committed?.altWidth ?? 0)x\(committed?.altHeight ?? 0) — gate opens at session start, window \(AltVideoWindowController.clusterTitle, privacy: .public)")
        }

        let bridge = OCBMAVBridge(decoder: decoder, altDecoder: altDecoder, audio: audio)
        // Floating Nav/Alt window: appears on the first alt frame, hides when the stream stops, never
        // opens if no alt video ever arrives (user directive 2026-07-12).
        bridge.onAltFrame = {
            DispatchQueue.main.async {
                AltVideoWindowController.shared.noteFrame()
                // Only surface the cluster window when the user has the Nav Video toggle ON. The box
                // releases cluster focus by default, but a few straggler frames can arrive right after a
                // stopUI (or before it lands) — ignoring them here keeps the toggle-off from bouncing back
                // on and stops the window flashing open when the user turned it off.
                guard ControlsBridge.shared.navVideoOn else { return }
                AltVideoWindowController.shared.noteActivity()
            }
        }
        self.ocbmBridge = bridge
        let client = OCBMClient(transport: transport)   // USBTransport conforms to RawBulkTransport
        client.av.delegate = bridge
        // Surface the per-lane video codec (HEVC vs H.264) in the metrics — the bridge's config parse is
        // the authoritative source. Latches on each VideoConfig (main → mainVideo, alt → altVideo).
        bridge.main.onCodec = { [weak client] c in client?.av.setVideoCodec(c.rawValue, stream: .mainVideo) }
        bridge.alt.onCodec = { [weak client] c in client?.av.setVideoCodec(c.rawValue, stream: .altVideo) }
        // Video-loss recovery (task #33): on a detected frame gap, ask the box to request an iOS keyframe.
        client.av.onVideoGap = { [weak client] in client?.requestKeyframe() }
        // ALT/cluster lane uses requestAltKeyframe so the box re-IDRs VideoStream.Alt1 specifically —
        // a bare keyframe only repaints the main console, leaving the nav feed frozen after a view switch.
        client.av.onAltVideoGap = { [weak client] in client?.requestAltKeyframe() }
        altDecoder.onNeedsKeyFrame = { [weak client] in client?.requestAltKeyframe() }
        AltVideoWindowController.shared.requestKeyframe = { [weak client] in client?.requestAltKeyframe() }
        // V4 backpressure: a frame dropped at the decode/enqueue slot breaks the P-frame chain — ask
        // the box for a fresh IDR (reuses requestKeyframe's ≤1/500 ms throttle) so the decoder re-syncs.
        decoder.onFrameDropped = { [weak client] in client?.requestKeyframe() }
        altDecoder.onFrameDropped = { [weak client] in client?.requestAltKeyframe() }
        // Wire the previously-dead delegates (task #29): box SESSION_EVENT + USBTransport's 5-read-error
        // disconnect + write-failure + the A/V-progress watchdog now drive UI status + reconnect, instead
        // of being dropped (which left the app silently at "waiting for adapter").
        let coord = OCBMSessionCoordinator()
        // Every coordinator callback checks that `coord` is STILL the live coordinator (2026-09-09).
        // They fire from main-queue `hop` blocks that can land after endSession nilled this one — and
        // after setupDevice built the next session. A stale onStreaming(false) landing on the new
        // session would hide its video layer, and the new coordinator would never unhide it
        // (`if !self.streaming` is already true there): the same out-of-order family as `usbEventGen`.
        coord.onStatus = { [weak self, weak coord] s in
            guard let self, let coord, coord === self.ocbmCoordinator else { return }
            self.lastCoordStatus = s
            // Same AA-ownership guard as onStreaming: the CarPlay status must not overwrite the AA screen.
            if self.aaSession != nil || self.parkedCarPlayDecoder != nil { return }
            // A live pairing code takes priority over the watchdog status while the user is matching it.
            let text = self.activePairingCode == nil ? s : Self.pairingInstruction
            self.windowController.carPlayView.updateStatus(text)
        }
        // Second overlay line (2026-09-05): the last session failure in the box's words, or nil when
        // there is none. Same AA guard; a pending pairing code keeps the overlay to its instruction.
        coord.onStatusDetail = { [weak self, weak coord] d in
            guard let self, let coord, coord === self.ocbmCoordinator else { return }
            if self.aaSession != nil || self.parkedCarPlayDecoder != nil { return }
            self.windowController.carPlayView.updateStatusDetail(self.activePairingCode == nil ? d : nil)
        }
        coord.onStreaming = { [weak self, weak coord] on in
            guard let self, let coord, coord === self.ocbmCoordinator else { return }
            // AA owns the view whenever a session is up or the CarPlay decoder is parked. The
            // coordinator only tracks the CarPlay A/V lane; on WIRED AA the box emits phone-ABSENT
            // ~1.3 s after pmWiredAa (the Pixel re-enumerates through the AOAP switch), and a
            // setStreaming(false) here would hide the swapped-in AA layer — video decodes but never
            // shows (device-confirmed 2026-09-04, two agents). Leave the AA view alone.
            if self.aaSession != nil || self.parkedCarPlayDecoder != nil { return }
            self.windowController.carPlayView.setStreaming(on)
            // A/V stopped on a link that is still up — phone ABSENT, host GONE (subscription loss),
            // or the 8 s stall with the phone gone: every one is the end of THIS projection, and what
            // follows is a fresh one that starts on an IDR. setStreaming(false) only hid the layer;
            // take the frame out too, or the unhide on the next attach shows the old screen until
            // that IDR decodes (2026-09-09). Both lanes: the Nav/Alt window stays open across this.
            if !on {
                self.mainDecoder?.clearPresentedFrame()
                self.altDecoder?.clearPresentedFrame()
                // The projection ended with the link up: no finger may stay down on the phone, and
                // the phone's duck/volume state does not carry into the next projection.
                self.ocbmClient?.releaseAllTouches(reason: "projection ended")
                self.audioPlayer?.resetPhoneAudioState()
            }
            // Controls-window honesty gate: the client silently drops sends until the box accepts
            // the SUBSCRIBE and streams, so `client != nil` alone can't prove a control reached the
            // wire. This streaming signal is the arm/disarm; endSession() also clears it.
            ControlsBridge.shared.sessionActive = on
            // `get box` / Adapter tab: re-query MGMT_INFO at projection start (the Refresh call).
            if on { CCPABridge.shared.refreshIfIdle() }
            // Drive the window title from the live OCBM streaming signal — the legacy phone-type title
            // path (adapterDidDetectPhoneType) is dead over OCBM, which left the title stuck (audit M-d).
            self.windowController.window?.title = on ? "CarLink — CarPlay" : "CarLink"
        }
        coord.onTransportLost = { [weak self, weak coord] reason in
            guard let self, let coord, coord === self.ocbmCoordinator else { return }
            self.handleOCBMTransportLost(reason: reason)
        }
        // Truthful SUBSCRIBE state → Controls window (C2). Distinct from onStreaming (first A/V): commands
        // reach the wire during the SUBSCRIBE→first-frame window, so the Controls "did it send" logic gates
        // on this, not on streaming. Fires on the client's control `queue`; hop to main for the @Published.
        client.onSubscriptionState = { on in
            // The box holds no session for an unsubscribed host: the location feed returns to idle.
            if !on { LocationFeedService.shared.reset(.linkDown); AccessoryFeedsService.shared.reset() }
            Task { @MainActor [weak client] in
                ControlsBridge.shared.subscribed = on
                // Transport (re)attach: `sessionEnded` left the box status "Disconnected"; re-query
                // MGMT_INFO with the Adapter tab Refresh call so `get box` reflects the live box.
                if on, let client, CCPABridge.shared.client === client { CCPABridge.shared.refreshIfIdle() }
            }
        }
        // Host-authored iAP2 LocationInformation (CH_IAP_TX): the feed sends through this client.
        LocationFeedService.shared.attach { [weak client] id, body, done in
            guard let client else { done(false); return }
            client.sendIap(id: id, body: body, completion: done)
        }
        // VehicleStatusUpdate / SetNowPlayingInformation / PowerSourceUpdate (plan L11 / L08 / L09).
        AccessoryFeedsService.shared.attach { [weak client] id, body, done in
            guard let client else { done(false); return }
            client.sendIap(id: id, body: body, completion: done)
        }
        // Relayed CarPlay DataStreams (CH_DATASTREAM): the box hands this app every message of the
        // type-130 streams listed in the pushed `data_streams.relay` and writes what this app
        // sends. VehicleDataProtocol is answered here (`VDPService`), on the OCBM read queue.
        let dataStreams = DataStreamRelay(transmit: { [weak client] framed in client?.sendDataStream(framed) })
        dataStreams.log = { s in Self.logger.info("[datastream] \(s, privacy: .public)") }
        // Step D7: a relayed stream of a client type no protocol here owns (admitted by the pushed
        // `data_streams.relay_unlisted_except`) is logged, never answered; with the `fileTransfer`
        // option on at stream open its messages are also stored as received (`PhoneFileStore`), and
        // the `CarPlayUpdateData` stream is answered (`FileTransferResponder`).
        // Every relay callback is `@Sendable` and runs on the OCBM read queue: nothing in them is
        // main-actor state; UI updates hop with `Task { @MainActor }`.
        let unowned = UnownedStreamHandler(send: { [weak dataStreams] messages in dataStreams?.send(messages) },
                                           log: { s in Self.logger.info("[datastream] \(s, privacy: .public)") })
        dataStreams.onOpen = { [weak client] s in
            let vdp = VDPService.shared.streamOpened(stream: s.id, clientType: s.clientType)
            if !vdp {
                let o = client?.pushedConfig?.structured?.ultraProbe
                unowned.opened(stream: s.id, clientType: s.clientType, store: o?.fileTransfer == true,
                               replyMode: o.flatMap { FileTransfer.ReplyMode.parse($0.fileTransferReply) } ?? .empty,
                               uiSync: o?.uiSyncActive == true ? UISyncService.shared : nil)
            }
            UltraProbeTracker.shared.apply(VDPProbeRecord(rawEvent: "streamUp", clientType: s.clientType, bytes: 0, keys: []))
            Task { @MainActor in
                MetadataStore.shared.noteDataStream("dataStream up \(VDP.lane(clientType: s.clientType) ?? s.clientType)",
                                                    body: "stream: \(s.id)\nsession: \(s.session)\nclientType: \(s.clientType)\nhandler: \(vdp ? "VehicleDataProtocol" : "none")")
            }
        }
        dataStreams.onData = { s, d in
            guard VDP.lane(clientType: s.clientType) != nil else { unowned.data(d); return }
            // Answer first; the counters and the key summary come after the replies are queued.
            VDPService.shared.handle(d)
            UltraProbeTracker.shared.apply(VDPProbeRecord(rawEvent: "frame", clientType: s.clientType, bytes: d.payload.count,
                                                          keys: VDPResponder.summaryKeys(d.payload)))
        }
        dataStreams.onClose = { s, reason in
            unowned.closed(stream: s.id)
            VDPService.shared.streamClosed(stream: s.id)
            UltraProbeTracker.shared.apply(VDPProbeRecord(rawEvent: "streamDown", clientType: s.clientType, bytes: s.receivedBytes, keys: []))
            Task { @MainActor in
                MetadataStore.shared.noteDataStream("dataStream down \(VDP.lane(clientType: s.clientType) ?? s.clientType)",
                                                    body: "stream: \(s.id)\nreason: \(reason)\nmessages: \(s.received)\nbytes: \(s.receivedBytes)")
            }
        }
        dataStreams.onError = { stream, code in VDPService.shared.boxError(stream: stream, code: code) }
        client.onDataStream = { dataStreams.feed($0) }
        DataStreamRelay.active = dataStreams
        VDPService.shared.attach { [weak dataStreams] stream, messages in
            dataStreams?.send(messages.map { DSData.outbound(stream: stream, payload: $0) })
        }
        VDPService.shared.log = { s in Self.logger.info("[vdp] \(s, privacy: .public)") }
        VDPService.shared.onRecord = { r, line in
            Self.logger.info("\(line, privacy: .public)")
            Task { @MainActor in MetadataStore.shared.noteVDP(r, line: line) }
        }
        // The two user-visible names default to the head-unit name setting.
        let headUnitName = VehicleConfigModel.shared.name.trimmingCharacters(in: .whitespaces)
        if !headUnitName.isEmpty {
            VDPService.shared.setDefault(iid: 274, .string(headUnitName))
            VDPService.shared.setDefault(iid: 275, .string(headUnitName))
        }
        client.delegate = coord
        transport.delegate = coord
        self.ocbmCoordinator = coord
        self.ocbmClient = client
        // Box log stream (CH_LOG / CT_LOG_CTL): a fresh per-session combined-log file, and the setting
        // from Settings ▸ Diagnostics (arms CH_LOG on the NEXT SUBSCRIBE — see OCBMClient.subscribe).
        // A live toggle re-sends CT_LOG_CTL immediately via sendLogCtl rather than waiting for a
        // reconnect. `[weak client]` because `applyNow` outlives this session in BoxLogSettings.shared.
        BoxLogStore.shared.startSession()
        client.logStreamEnabled = BoxLogSettings.shared.streamEnabled
        client.logStreamCapKB = UInt16(clamping: BoxLogSettings.shared.capKB)
        // The same entries also feed the session-failure classifier (2026-09-05): it reads the
        // receiver's teardown/rejection lines out of this stream so the status overlay, the app log
        // and `get session` can say WHY a session died instead of cycling two hopeful strings. It is
        // told whether the stream is armed so the UI can admit blindness when it is off.
        SessionFailureTracker.shared.noteLogStream(enabled: BoxLogSettings.shared.streamEnabled)
        client.onBoxLog = { entries in
            BoxLogStore.shared.ingest(entries)
            SessionFailureTracker.shared.ingest(entries)
        }
        // A wireless session the iPhone ended before any A/V, with no new session after it: request
        // the box's clean wireless bring-up (the step an app relaunch performed in the 2026-12-08 run).
        SessionFailureTracker.shared.onWirelessRestart = { [weak client] _ in client?.boxRestartWireless() }
        BoxLogSettings.shared.applyNow = { [weak client] enabled, cap in
            SessionFailureTracker.shared.noteLogStream(enabled: enabled)
            client?.logStreamEnabled = enabled
            client?.logStreamCapKB = cap
            client?.sendLogCtl(enabled: enabled, capKB: cap)
        }
        // Live A/V stream-performance monitor: arm the ~1 Hz sampler on the decrypt layer's per-stream
        // counters. Publishes to Settings ▸ CCPA, writes /tmp/carlink_metrics.json, and logs a throttled
        // "AVmon" summary. Stopped in endSession(). Read-only over the mutex-guarded counters — never
        // touches the A/V hot path. start() resets the shared anomaly log; hand that SAME log to both
        // feeders (video events from the decrypt layer, audio DSP/underrun events from the player).
        StreamMetricsMonitor.shared.start(av: client.av)
        StreamMetricsMonitor.shared.bindDecoders(main: mainDecoder, alt: altDecoder) // AD/drop accounting
        client.av.anomalyLog = StreamMetricsMonitor.shared.anomalyLog
        audio.anomalyLog = StreamMetricsMonitor.shared.anomalyLog
        // Metadata window feed (2026-07-12): box-forwarded inbound /command plists over CH_METADATA.
        client.onMetadata = { chunk in MetadataStore.shared.ingest(chunk) }
        // Phone duckAudio / unduckAudio / flushAudio / setVolume drive the player.
        MetadataStore.shared.onPhoneAudioCommand = { [weak audio] command in audio?.handlePhoneCommand(command) }
        // RTSP FLUSH forwarded by the box: also drop in-flight media before the flush point.
        MetadataStore.shared.onPhoneFlushPoint = { [weak bridge] ts in bridge?.armFlushGate(untilTS: ts) }
        // L14: host playout position for the box's POST /feedback reply (opt-in setting).
        bridge.sendPlayout = { [weak client] payload in client?.sendPlayout(payload) }
        // Microphone uplink: capture the mic ONLY while the box says the iPhone has an active type-100
        // `input` SETUP (Siri/telephony), at the box-negotiated format, and ship the PCM back over
        // CH_MIC. The gate arrives on the transport read queue; hop to the main actor for the
        // AVAudioEngine lifecycle. onPCMData feeds straight into the client (its own queue serializes).
        let mic = MicCapture()
        mic.onPCMData = { [weak client] pcm in client?.sendMicPCM(pcm) }
        mic.onELDData = { [weak client] au, generation, synthetic in
            client?.sendMicELD(au, generation: generation, synthetic: synthetic)
        }
        self.micCapture = mic
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let wav = environment["CARLINK_DEBUG_MIC_WAV"] {
            mic.configureDebugFixture(path: wav, outputPath: environment["CARLINK_DEBUG_MIC_AU_OUT"])
        } else {
            mic.requestPermission()
        }
        #else
        mic.requestPermission()
        #endif
        let eldBackend = HostEldEncoder.availableBackend
        client.supportsHostMicEld = eldBackend != nil
        Self.logger.info("host AAC-ELD mic encoder: \(eldBackend ?? "unavailable", privacy: .public)")
        client.onUplinkGate = { [weak self, weak client, weak mic] gate, revision in
            Task { @MainActor in
                guard let self, let mic, self.micCapture === mic,
                      client?.isCurrentMicGate(revision) == true else { return }
                if let gate {
                    mic.startCapture(sampleRate: Double(gate.rate), channels: UInt32(gate.channels),
                                     codec: gate.codec, generation: gate.generation)
                } else {
                    mic.stopCapture()
                }
            }
        }
        // Wireless SSP Numeric-Comparison code: show it in the status area for the user to match against
        // the iPhone; clear it (restore the watchdog status) when pairing completes.
        client.onPairingCode = { [weak self] code in
            Task { @MainActor in
                guard let self else { return }
                self.activePairingCode = code
                // The code itself renders in the overlay's cell panel; the one-line status only carries
                // the instruction while a code is pending, then restores the watchdog text. Pair/Cancel
                // only when the box is configured to wait for this app's answer.
                self.windowController.carPlayView.pairingAnswerEnabled =
                    UserDefaults.standard.bool(forKey: "vc.pairingInteractiveAnswer")
                self.windowController.carPlayView.showPairingCode(code)
                let text = code == nil ? self.lastCoordStatus : Self.pairingInstruction
                self.windowController.carPlayView.updateStatus(text)
            }
        }
        // ...and the answer back. SSP Numeric Comparison is a yes/no a HUMAN makes on BOTH devices;
        // the box no longer replies for us, it waits ~55 s for this. Repointed per connect like the
        // callbacks above; `client` is captured weakly so a stale view callback cannot resurrect a
        // torn-down session's client.
        windowController.carPlayView.onPairingAnswer = { [weak client] accept in
            client?.sendPairConfirm(accept: accept)
        }
        // Controls window (2026-07-12): point the SwiftUI bridge at the live client. Repointed on
        // every (re)connect, so a reconnect never leaves a stale send path.
        ControlsBridge.shared.client = client
        ControlsBridge.shared.refreshLimitedUIDeclared()
        // F-16: the alt window's `attach` ran `syncNavAppearance` before this client existed. Push
        // the persisted flags now; the bridge repeats it on the SUBSCRIBE edge (the client drops
        // sends until subscribed) and at `eventChannelUp`.
        ControlsBridge.shared.syncPersistedNavAppearance()
        // Box `sessionState` records (docs/carplay/05_METADATA_AND_CONTROLS.md §4.2): phone-session
        // boundaries and channel state on a link that stays up. Main actor (MetadataStore hop).
        SessionStateTracker.shared.linkReset()
        PhonesStore.shared.linkReset()
        UltraProbeTracker.shared.linkReset()
        MetadataStore.shared.onSessionState = { [weak self, weak client, weak coord] record in
            guard let self, let client, self.ocbmClient === client else { return }
            for action in SessionStateTracker.shared.apply(record) {
                switch action {
                case let .resetPerPhone(cause):
                    // F-19. A reset raised by the NEXT session's first record (`sessionChanged`)
                    // keeps what that session may already have delivered: its corner mask and its
                    // view-area geometry.
                    Self.logger.info("sessionState: per-phone reset (\(cause.rawValue, privacy: .public), session \(record.session, privacy: .public))")
                    MetadataStore.shared.resetSession(phoneSessionOnly: true, clearCornerMask: cause == .teardown)
                    ControlsBridge.shared.phoneSessionReset()
                    LocationFeedService.shared.reset(cause == .teardown ? .sessionTeardown : .sessionChanged)
                    AccessoryFeedsService.shared.reset()
                    self.windowController.carPlayView.resetInputState()
                    client.releaseAllTouches(reason: "phone session \(cause.rawValue)")
                    if cause == .teardown { ScreenGeometry.reset(); self.clearViewAreaFit() }
                    coord?.notePhoneRequestUI(nil)
                case .replay:
                    Self.logger.info("sessionState: eventChannelUp (session \(record.session, privacy: .public)) — replaying stored state")
                    ControlsBridge.shared.replayForEventChannelUp()
                case let .notice(text):
                    coord?.setSessionNotice(text)
                }
            }
        }
        // F-21: phone `requestUI` (return to the car UI) → status line + control-box notice.
        MetadataStore.shared.onPhoneRequestUI = { [weak coord] text in coord?.notePhoneRequestUI(text) }
        coord.onSessionNotice = { [weak self, weak coord] text in
            guard let self, let coord, coord === self.ocbmCoordinator else { return }
            if ControlsBridge.shared.sessionNotice != text { ControlsBridge.shared.sessionNotice = text }
        }
        // CCPA management tab: point the bridge at the live client + deliver its CH_MGMT responses on the
        // main actor. Repointed each (re)connect. The onBoxInfo/onBoxAck fire on the transport read queue.
        CCPABridge.shared.client = client
        client.onBoxInfo = { info in Task { @MainActor in CCPABridge.shared.receiveInfo(info) } }
        client.onBoxAck = { verb, status in Task { @MainActor in CCPABridge.shared.receiveAck(verb: verb, status: status) } }
        // Box state telemetry (CT_BOX_HEALTH/CT_BT_PHASE/CT_PHONE_IDENT) — same repoint-per-connect,
        // main-actor-hop pattern as onBoxInfo above.
        client.onBoxHealth = { bits in Task { @MainActor in CCPABridge.shared.receiveBoxHealth(bits) } }
        client.onBtPhase = { phase in Task { @MainActor in CCPABridge.shared.receiveBtPhase(phase) } }
        client.onPhoneIdent = { ident in Task { @MainActor in CCPABridge.shared.receivePhoneIdent(ident) } }
        // Bundle identity from the CT_HELLO_ACK tail. Two differences from the three above, both because
        // this hop is an unstructured Task: (1) it delivers `client.boxBundle` as read ON the main actor,
        // not the callback's argument, so two hops landing out of order still end on the latest value;
        // (2) it applies only while `client` is still the live session's client. `endSession` nils
        // `ocbmClient` before `CCPABridge.sessionEnded()` clears the identity, so a hop queued by an ACK
        // that raced the teardown cannot repopulate it for a box that is gone.
        client.onBoxBundle = { [weak self, weak client] _ in
            Task { @MainActor in
                guard let self, let client, self.ocbmClient === client else { return }
                CCPABridge.shared.receiveBundle(client.boxBundle)
            }
        }
        // Host-authoritative VehicleConfig (task #5 / docs/carplay/04_CAPABILITIES_AND_CONFIG.md): an Apple-schema YAML pushed at SUBSCRIBE.
        // ocbmd lands it at /tmp/carplay_cfg.yaml; airplayd reads the main-panel pixelDimensions per
        // connection to build /info (docs/carplay/06_AV_PIPELINE.md). The box ignores fields it doesn't yet consume, so
        // this grows toward the full Apple template as the box learns to act on each.
        //
        // The **Settings ▸ Configuration** window (`VehicleConfigModel`) is now the single source of
        // truth for the config: it renders the YAML pushed here, and its main-video resolution also
        // drives the app window geometry so the window shape matches what the iPhone encodes.
        let cfg = VehicleConfigModel.shared
        client.sessionConfig = cfg.data()
        // The structured twin of those bytes, for the config-in-force check (2026-09-05). Same
        // source `AirPlaySetupSession` authors from below: the COMMITTED config, i.e. what was
        // rendered into `cfg.data()`, never the live form.
        client.sessionConfigStructured = cfg.committedConfig ?? cfg.config
        // App-driven SETUP (plan P3): gate on the pushed config's `appDrivenSetup` toggle (default ON —
        // wired since 2026-08-09, wireless since the 2026-08-10 flip; it now drives both transports).
        // When ON, the box relays each RTSP/SETUP exchange over CH_RTSP and THIS app authors the response
        // the phone sees (AirPlaySetupSession); the box's own local response is the fallback on any relay
        // error. When OFF, `onControlRelay` stays nil ⇒ the box never receives an RS_RESP ⇒ fully
        // box-driven, matching P1's lever. The box also gates on its own `appDrivenSetup` YAML field, so
        // this and the box agree via the same pushed config.
        if cfg.appDrivenSetup {
            // Author from the COMMITTED config (audit A4) — the same source the box was pushed above via
            // cfg.data(). Building from live `cfg.config` would let unsaved form edits make the phone's
            // SETUP response contradict what the box advertised. Falls back to live only pre-first-load.
            // Resolved per SETUP from the client's pushed snapshot — the config the box holds and
            // built `/info` from. A Save held back while CarPlay owns the box changes
            // `committedConfig` only, so authoring from that would contradict the box. The committed
            // config is the fallback before any SUBSCRIBE has landed.
            let session = AirPlaySetupSession(configProvider: { [weak client] in
                client?.pushedConfig?.structured ?? cfg.committedConfig ?? cfg.config
            }, mode: .author)
            let relay = OCBMControlRelay(send: { [weak client] _, framed in client?.sendControlRelay(framed) })
            session.log = { s in Self.logger.info("[setup] \(s, privacy: .public)") }
            session.onProposedFeatures = { UltraProbeTracker.shared.noteProposed($0) }
            relay.log = { s in Self.logger.info("[relay] \(s, privacy: .public)") }
            // docs/carplay/04_CAPABILITIES_AND_CONFIG.md #6 — the box ships `cfg_crc` in every RS_OPEN and this handler used to discard
            // all four parameters. That CRC is taken over the EXACT YAML bytes the box's `/info` was
            // built from, so comparing it against the bytes we pushed is the only cross-process check
            // that the box is serving the config we think it is. Authoring a SETUP response from a
            // config the box never loaded is precisely the drift this detects.
            relay.onOpen = { [weak coord, weak client] _, _, boxCRC, _ in
                session.reset()
                // Config-in-force check (2026-09-05): record that THIS stream had an RS_OPEN at all.
                // The `cfg_crc == 0` arm below detects a box on defaults ONLY IF an RS_OPEN arrives —
                // and on 2026-09-05 none did, because the no-config path also clears `appsetup`
                // and SETUP went box-driven. `ConfigIntegrity` raises the same verdict from the
                // ABSENCE of this callback once A/V flows (its `noteCoded`).
                ConfigIntegrity.shared.noteSetupOpen(boxCRC: boxCRC)
                // The box hashes the whole config file ocbmd wrote, i.e. the SUBSCRIBE tail
                // including the appended `mic_host_eld` line — compare against those bytes' CRC.
                let detail = ConfigIntegrity.crcVerdict(
                    boxCRC: boxCRC, pushedCRC: client?.pushedConfig?.crc).detail
                Self.logger.info("[relay] RS_OPEN \(detail, privacy: .public)")
                coord?.noteSetupRelay("RS_OPEN — authoring a fresh session (\(detail))")
            }
            relay.onClose = { [weak coord] _, _ in
                session.reset()
                coord?.noteSetupRelay("RS_CLOSE — session ended")
            }
            relay.onRequest = { [weak coord] _, _, route, _, local, req in
                switch route {
                case OCBM.routeSetup:
                    let body = session.onSetup(local: local, req: req)
                    let diff = AirPlaySetupSession.oracleDiff(authored: body, local: local)
                    if !diff.isEmpty {
                        coord?.noteSetupRelay("SETUP oracle divergence: \(diff.joined(separator: ", "))")
                    }
                    return (200, body)
                case OCBM.routeRecord:
                    return (200, session.onRecord(local: local))
                case OCBM.routeTeardown:
                    session.onTeardown(req: req)
                    return nil   // NOTIFY — box tore down + answered already; no reply owed
                default:
                    return nil   // reserved route — decline so the box falls back to its local response
                }
            }
            client.onControlRelay = { [weak relay] payload in relay?.feed(payload) }
            self.setupSession = session
            self.controlRelay = relay
            Self.logger.info("app-driven SETUP ARMED — host will author RTSP/SETUP (plan P3)")
        }
        // Size the window from the PERSISTED resolution (the same vc.* keys save() writes — the
        // source committedYAML derives from), NOT the live @Published cfg.mainWidth/mainHeight:
        // those are unsaved form edits, and sizing from them while pushing the committed YAML
        // skewed the window aspect + touch mapping vs. what the iPhone actually encodes.
        let committedRes = VehicleConfigModel.persistedMainResolution()
        windowController.applyResolution(width: CGFloat(committedRes.width), height: CGFloat(committedRes.height))

        // The box requests a ForceKeyFrame on the A/V seam connect, so the host doesn't drive keyframes;
        // if the renderer flushes, it resumes on the next natural IDR.
        // Renderer-driven recovery (task #33): when VideoToolbox reports it needs an IDR to resume
        // (flush-required), actively force one via the box instead of passively waiting for a natural IDR.
        // Reuses the ≤1/500 ms throttle in requestKeyframe(). Complements the seq-gap keyframe path.
        // 2026-09-03: the per-call `logger.info` here is GONE — it ran unthrottled on the MAIN THREAD at
        // up to ~50/s during a decode-failure burst (2,289 lines in one 8-minute session), doubling the
        // main-queue log traffic of the decoder's own warning while carrying no lane tag and no reason.
        // VideoDecoder now logs the cause itself, lane-tagged and rate-limited; the alt lane below never
        // had this line, so dropping it also makes the two lanes symmetric. Behaviour is unchanged.
        decoder.onNeedsKeyFrame = { [weak client] in client?.requestKeyframe() }

        // Wire touch/keyboard input (delegate exists; the input uplink over OCBM is the next milestone).
        windowController.carPlayView.delegate = self

        // §4e: AA over OCBM, selected by the BOX. The box owns arbitration — it sees the USB bus,
        // classifies the phone, runs the AOAP switch and claims /tmp/projection_owner — and mirrors the
        // result as ctProjMode. On pmWiredAa we open the CH_IP stream to aa-bridge and run the AA engine;
        // on any other mode we hand the window back to CarPlay. This retires the AA_OCBM env stand-in,
        // which remains as a forced start for a box whose ocbmd predates the mode event.
        let aaTarget = ProcessInfo.processInfo.environment["AA_OCBM_TARGET"] ?? "127.0.0.1:5277"
        // Per-CLIENT sequence: OCBMClient's counter starts at 1, so a replug (new client on the same
        // AppDelegate) would have every event rejected against the previous client's high-water mark.
        lastProjModeSeq = 0
        aaReentry.linkReset()
        ControlsBridge.shared.returnToAndroidAuto = { [weak self] in self?.returnToAndroidAuto(nil) }
        ControlsBridge.shared.endAndroidAuto = { [weak self] cause in
            guard let self, self.aaSession != nil else { return }
            self.stopAAOverOCBM(reason: "intentional end", cause: cause)
        }
        client.onProjectionMode = { [weak self, weak client] mode, seq in
            Task { @MainActor in
                guard let self, let client else { return }
                // Ignore anything from a superseded client (a replug builds a new one): its sequence
                // is from a different counter, and acting on it would fight the live session.
                guard client === self.ocbmClient else { return }
                guard seq > self.lastProjModeSeq else {
                    Self.logger.info("projection mode superseded by a newer event — ignoring")
                    return
                }
                self.lastProjModeSeq = seq
                self.lastProjMode = mode
                // CH_IAP_TX is relayed only while CarPlay owns the box.
                if mode != OCBM.pmWiredCp && mode != OCBM.pmWirelessCp {
                    LocationFeedService.shared.reset(.projectionChanged)
                    AccessoryFeedsService.shared.reset()
                }
                self.aaRestartWork?.cancel()
                self.aaRestartWork = nil
                self.aaRestartDelay = 2
                // Wired (AOAP pump) and wireless (aa-bridge --wireless TCP pump) both serve the AA
                // stream on the same box-local port; the transport behind it is the box's business.
                // Device-proven 2026-09-04: without this arm the phone completed the Bluetooth
                // bootstrap, joined the AP and dialled the pump, and the pump dropped it after 30 s
                // because no host ever opened the stream — the phone then re-bootstrapped in a loop.
                if mode == OCBM.pmWiredCp || mode == OCBM.pmWirelessCp { self.aaReentry.carPlayModeSeen() }
                if mode == OCBM.pmWiredAa || mode == OCBM.pmWirelessAa {
                    let label = mode == OCBM.pmWirelessAa ? "wireless" : "wired"
                    self.aaLastStart = (aaTarget, label)
                    // F-31: after a phone-initiated exit the bridge re-announces the same phone
                    // (box/aa-bridge/src/main.rs:285-297). Not opened until the user returns.
                    guard self.aaReentry.aaAnnounced(now: ProcessInfo.processInfo.systemUptime) else {
                        Self.logger.info("AA announce (\(OCBM.projModeName(mode), privacy: .public)) ignored — the phone ended the last session; waiting for Return to Android Auto")
                        ControlsBridge.shared.aaReturnAvailable = true
                        return
                    }
                    self.startAAOverOCBM(client: client, target: aaTarget, transportLabel: label)
                } else {
                    self.stopAAOverOCBM(reason: "box mode = \(OCBM.projModeName(mode))")
                }
            }
        }

        // Wired BEFORE connect(): the box re-emits the mode on our SUBSCRIBE, and a callback assigned
        // after the read loop starts could miss it.
        client.connect()   // start the bulk read loop + HELLO + SUBSCRIBE + ~1 Hz heartbeat
        Self.logger.info("OCBM host connected — SUBSCRIBE sent (commanding box projection)")

        if ProcessInfo.processInfo.environment["AA_OCBM"] != nil {
            // Forced (pre-mode-event box): arm_aa needs a moment to launch aa-bridge after SUBSCRIBE.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                self?.startAAOverOCBM(client: client, target: aaTarget)
            }
        }
    }
}

// MARK: - USBDeviceManagerDelegate

extension AppDelegate: USBDeviceManagerDelegate {
    nonisolated func usbDeviceDidConnect(device: io_service_t) {
        Self.logger.info("CPC200-CCPA adapter connected")
        // Bump the generation so any in-flight disconnect Task sees itself superseded. `setupDevice` always
        // runs (its re-entry guard tears down any prior session, and its `defer` releases `device`), so a
        // replug collapses to just this connect — no stale teardown of the session it builds.
        usbEventGen.withLock { $0 &+= 1 }
        Task { @MainActor in
            setupDevice(service: device)
        }
    }

    nonisolated func usbDeviceDidDisconnect() {
        Self.logger.info("Adapter disconnected")
        let gen = usbEventGen.withLock { $0 &+= 1; return $0 }
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Skip teardown if a newer USB event (a fast replug's connect) has already superseded this
            // disconnect — otherwise the stale endSession would kill the just-built session (audit A1).
            guard self.usbEventGen.withLock({ $0 }) == gen else {
                Self.logger.info("stale disconnect superseded by a newer USB event — skipping teardown")
                return
            }
            self.endSession()
            self.windowController.window?.title = "CarLink — Disconnected"
        }
    }
}

// MARK: - CarPlayViewDelegate

extension AppDelegate: CarPlayViewDelegate {
    func carPlayView(_ view: CarPlayView, didMultiTouch action: MultiTouchAction, x: Float32, y: Float32) {
        // OCBM/CarPlay path (task #20): forward single-touch to the box → airplayd → iPhone hidSendReport.
        logTouch(lane: "single", id: 0, phase: action == .down ? .down : (action == .up ? .up : .move), x: x, y: y)
        guard let client = ocbmClient else { return }
        let phase: UInt8
        switch action {
        case .down: phase = OCBM.touchDown
        case .move: phase = OCBM.touchMove
        case .up:   phase = OCBM.touchUp
        }
        client.sendTouch(phase: phase, nx: x, ny: y)
    }

    /// Two-finger gesture (scroll wheel, trackpad scroll, pinch): each point goes to the box as a
    /// CH_INPUT touch with its finger id (0 or 1). Sent only when the config the box holds arms the
    /// two-contact HID descriptor (`touchScreenSupportsMultiTouch: true`); under the single-contact
    /// descriptor the box's report has no finger id and the two points would alternate as one finger.
    func carPlayView(_ view: CarPlayView, didMultiTouchTwo points: [(action: MultiTouchAction, x: Float32, y: Float32, id: UInt32)]) {
        // LV-156: under Android Auto (multi-touch on, see CarPlayView.aaMultiTouch) the same points
        // become multi-pointer TouchEvents in the advertised touchscreen space.
        for p in points {
            logTouch(lane: "two", id: p.id, phase: p.action == .down ? .down : (p.action == .up ? .up : .move), x: p.x, y: p.y)
        }
        if let session = aaSession {
            let (sw, sh) = session.touchSurface
            let pts = points.map { p -> AAMultiTouch.Point in
                let phase: AAMultiTouch.Phase
                switch p.action {
                case .down: phase = .down
                case .move: phase = .move
                case .up:   phase = .up
                }
                let nx = Double(min(max(p.x, 0), 1)), ny = Double(min(max(p.y, 0), 1))
                return AAMultiTouch.Point(phase: phase,
                                          x: UInt32(min(Double(sw - 1), (nx * Double(sw)).rounded(.down))),
                                          y: UInt32(min(Double(sh - 1), (ny * Double(sh)).rounded(.down))),
                                          id: p.id)
            }
            session.enqueueTouchPoints(pts)
            return
        }
        guard let client = ocbmClient else { return }
        guard let pushed = client.pushedConfig, OCBM.configArmsMultiTouch(pushed.bytes) else {
            if !multiTouchOffLogged {
                multiTouchOffLogged = true
                Self.logger.info("two-finger input not sent — the pushed config does not enable touchScreenSupportsMultiTouch")
            }
            return
        }
        for p in points where p.id < UInt32(TouchSequencer.maxFingers) {
            let phase: UInt8
            switch p.action {
            case .down: phase = OCBM.touchDown
            case .move: phase = OCBM.touchMove
            case .up:   phase = OCBM.touchUp
            }
            client.sendTouch(phase: phase, nx: p.x, ny: p.y, finger: UInt8(p.id))
        }
    }

    func carPlayView(_ view: CarPlayView, didTouch action: TouchAction, x: UInt32, y: UInt32) {
        // AA mode: sendAATouch hands x,y in 0..10000 (crop-aware normalized). Map to the
        // touchscreen we ACTUALLY ADVERTISED and push up the input channel.
        logTouch(lane: "single", id: 0, phase: action == .down ? .down : (action == .up ? .up : .move),
                 x: Float(x) / 10000, y: Float(y) / 10000)
        guard let session = aaSession else { return }
        // Scale from the session's own advertised surface, never a literal. This was hardcoded
        // 800x480, which was correct only while the SD response was also hardcoded 800x480; once the
        // declaration became configurable (AACapability) the two silently disagreed and every touch
        // landed compressed into the top-left of the screen — a 1280x720 session mapped its far right
        // edge to x=799 of 1280. Device-observed 2026-08-27, immediately after 720p was negotiated.
        let (sw, sh) = session.touchSurface
        // Clamp to the LAST valid pixel (w-1/h-1), not the width/height: x == width is off the
        // surface, and a tap on the extreme right/bottom edge would hand gearhead an out-of-range
        // pointer.
        // `AA_EDGE_CLAMP_BUG=1` restores the OLD off-by-one (clamping to the width/height rather than
        // the last pixel) so the pre-fix behaviour can be reproduced on demand — it is how the
        // tap-triggered teardown gets attributed by experiment instead of by assumption.
        let hi = Self.edgeClampBug
        let ax = UInt32(min(Int(hi ? sw : sw - 1), Int(x) * Int(sw) / 10000))
        let ay = UInt32(min(Int(hi ? sh : sh - 1), Int(y) * Int(sh) / 10000))
        let aaAction: UInt64
        switch action {
        case .down: aaAction = 0
        case .up: aaAction = 1
        default: aaAction = 2
        }
        session.enqueueTouch(x: ax, y: ay, action: aaAction)
    }

    func carPlayView(_ view: CarPlayView, didPressCommand command: CommandID) {
        // OCBM/CarPlay path (task #35): media keys become HID media-button taps (uid 2) on the box;
        // Siri becomes an AirPlay /command dispatch (requestSiri, integer hold pair). Home and the
        // D-pad ride the uid-3 HID D-Pad device, which IS advertised (dPadSupport defaults true);
        // knob is uid 4 behind hidConfig.knobSupport. The 2026-07-06 third-HID-device incident no
        // longer gates them. Legacy adapter fallback for the old carlink USB protocol.
        // 11-M1: under Android Auto, the ocbmClient sends below still ride CH_INPUT to airplayd's
        // :9110 listener, which only exists inside a CarPlay session — so every key silently no-op'd
        // under AA. Route through ControlsBridge's dual-mode router instead, which already knows how
        // to speak AA keycodes on aaSession's input channel (see ControlsBridge.media/nav/siriPress).
        if ControlsBridge.shared.isAndroidAuto {
            let bridge = ControlsBridge.shared
            switch command {
            case .mediaPlay:      bridge.media(OCBM.mbtnPlay, Wire.play)
            case .mediaPause:     bridge.media(OCBM.mbtnPause, Wire.pause)
            case .mediaPlayPause: bridge.media(OCBM.mbtnPlayPause, Wire.playPause)
            case .mediaNext:      bridge.media(OCBM.mbtnNext, Wire.next)
            case .mediaPrev:      bridge.media(OCBM.mbtnPrev, Wire.prev)
            case .mediaHome, .requestHostUI: bridge.nav(OCBM.navHome, Wire.home)
            case .dpadBack:              bridge.nav(OCBM.navBack, Wire.back)
            case .dpadUp, .knobUp:       bridge.nav(OCBM.navUp, Wire.up)
            case .dpadDown, .knobDown:   bridge.nav(OCBM.navDown, Wire.down)
            case .dpadLeft:              bridge.nav(OCBM.navLeft, Wire.left)
            case .dpadRight:             bridge.nav(OCBM.navRight, Wire.right)
            case .dpadEnter:             bridge.nav(OCBM.navSelect, Wire.select)
            case .siriDown:
                // ControlsBridge.siriPress() already sends the AA down/up pair itself — no separate
                // 0.3 s hold synthesis needed here (unlike the CarPlay branch below).
                bridge.siriPress()
            case .siriUp:
                break   // already sent by .siriDown's siriPress() above
            default:
                Self.logger.debug("command \(command.rawValue) has no AA backend — dropped")
            }
            return
        }
        guard let client = ocbmClient else { return }
        switch command {
        case .mediaPlay:      client.sendMediaButton(OCBM.mbtnPlay)
        case .mediaPause:     client.sendMediaButton(OCBM.mbtnPause)
        case .mediaPlayPause: client.sendMediaButton(OCBM.mbtnPlayPause)
        case .mediaNext:      client.sendMediaButton(OCBM.mbtnNext)
        case .mediaPrev:      client.sendMediaButton(OCBM.mbtnPrev)
        case .mediaHome, .requestHostUI:
            // Home is the D-Pad HID AC Home usage (uid 3, SDK HIDDPad), NOT requestUI (which only
            // foregrounds the accessory UI and did nothing as a Home button — 2026-07-12).
            client.sendNav(OCBM.navHome)
        case .dpadBack:              client.sendNav(OCBM.navBack)
        case .dpadUp, .knobUp:       client.sendNav(OCBM.navUp)
        case .dpadDown, .knobDown:   client.sendNav(OCBM.navDown)
        case .dpadLeft:              client.sendNav(OCBM.navLeft)
        case .dpadRight:             client.sendNav(OCBM.navRight)
        case .dpadEnter:             client.sendNav(OCBM.navSelect)
        case .siriDown:
            // Siri is a HOLD (SDK AirPlaySiriAction, docs/carplay/05_METADATA_AND_CONTROLS.md §2.4). The keyboard has no reliable
            // key-up path here, so a tap synthesizes the pair with a short hold gap.
            client.sendCommand(OCBM.cmdSiriDown)
            // Capture `client` STRONGLY: with [weak client] an endSession() racing this window
            // deallocated the client and DROPPED the paired UP, leaving iOS holding a phantom
            // Siri button. A bounded 0.3 s lifetime extension is safe, and if the session died
            // meanwhile sendCommand's own subscribed gate drops the UP harmlessly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                client.sendCommand(OCBM.cmdSiriUp)
            }
        case .siriUp:
            client.sendCommand(OCBM.cmdSiriUp)
        default:
            Self.logger.debug("command \(command.rawValue) has no OCBM backend — dropped")
        }
    }
}

// MARK: - Window lifecycle

extension AppDelegate: NSWindowDelegate {

    /// Closing the main CarLink window quits the whole app.
    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === windowController.window {
            Self.logger.info("Main window closed — quitting app")
            ocbmClient?.releaseAllTouches(reason: "window closed")
            NSApplication.shared.terminate(nil)
        }
    }

    /// The window server stops compositing an occluded window and the renderer may discard its
    /// decode state meanwhile. On the hidden -> visible edge, flush the main lane and request a
    /// keyframe; on the visible -> hidden edge, lift any finger still down.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === windowController.window else { return }
        let visible = window.occlusionState.contains(.visible)
        guard visible != mainWindowVisible else { return }
        mainWindowVisible = visible
        if visible {
            mainDecoder?.resync(reason: "window visible again")
        } else {
            ocbmClient?.releaseAllTouches(reason: "window occluded")
        }
    }

    // Fullscreen support was removed 2026-08-02: the video windows are borderless, floating, and
    // aspect-locked (collectionBehavior = .fullScreenNone), so `windowDidEnter/ExitFullScreen` are
    // unreachable. The old "Match Screen Resolution?" prompt lived only in the enter callback; per owner
    // decision it is dropped (resolution stays fully configurable in Settings), and the now-dead
    // `fullscreenResolutionPromptDeclined` UserDefault is simply left unread.
}

// MARK: - AA visual-proof player (docs/androidauto/01_SESSION_AND_AV.md Phase 1)

// Plays a captured Android Auto H.264 elementary stream (Annex-B, from host/aa-headunit)
// through the REAL VideoDecoder + CarPlayView — no box, no live phone. AA video is
// Annex-B; the app's decoder wants AVCC, so each frame goes through AVCCFastPath (the
// same shim the box CH_AA path will use). Enable: AA_PLAY=/tmp/aa_tap.h264.
enum AADebugPlayer {
    // 09-L2: `CarPlayView` is MainActor-isolated (AppKit default isolation); this synchronous UI setup
    // block was in a nonisolated static func, which was the source of 7 of the file's 9 build warnings.
    // The only caller (`applicationDidFinishLaunching`) is already @MainActor, so this costs nothing;
    // the background decode/pump loop below stays on its own DispatchQueue and never touches `view`.
    @MainActor
    static func start(path: String, view: CarPlayView, decoder: VideoDecoder) {
        // Host the decoder's display layer in the CarPlayView (mirrors the live wiring).
        view.videoLayer.removeFromSuperlayer()
        view.videoLayer = decoder.displayLayer
        decoder.displayLayer.videoGravity = .resizeAspect
        decoder.displayLayer.frame = view.bounds
        view.layer?.addSublayer(decoder.displayLayer)
        view.isAndroidAuto = true
        view.updateVideoAspect(width: 800, height: 480)

        DispatchQueue.global(qos: .userInitiated).async {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                NSLog("[AA-play] cannot read \(path)"); return
            }
            let nals = Self.splitAnnexB(data)
            guard !nals.isEmpty else { NSLog("[AA-play] no NAL units in \(path)"); return }

            var sps: Data?
            var pps: Data?
            for n in nals where !n.isEmpty {
                switch n[n.startIndex] & 0x1F {
                case 7: if sps == nil { sps = n }
                case 8: if pps == nil { pps = n }
                default: break
                }
            }
            guard let s = sps, let p = pps else { NSLog("[AA-play] no SPS/PPS found"); return }
            decoder.configure(codec: .h264, parameterSets: [s, p])

            let frames = nals.filter { !$0.isEmpty && ($0[$0.startIndex] & 0x1F == 1 || $0[$0.startIndex] & 0x1F == 5) }
            NSLog("[AA-play] \(frames.count) frames from \(path) — looping at 30fps")
            let interval = 1.0 / 30.0
            while true {
                for f in frames {
                    let isKF = (f[f.startIndex] & 0x1F) == 5
                    decoder.decodeAndDisplay(avcc: Self.avccWrap(f), keyframe: isKF)
                    Thread.sleep(forTimeInterval: interval)
                }
            }
        }
    }

    private static func avccWrap(_ nal: Data) -> Data {
        var out = Data(capacity: 4 + nal.count)
        let len = UInt32(nal.count).bigEndian
        withUnsafeBytes(of: len) { out.append(contentsOf: $0) }
        out.append(nal)
        return out
    }

    private static func splitAnnexB(_ data: Data) -> [Data] {
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Data] in
            guard let base = raw.baseAddress else { return [] }
            return AVCCFastPath.annexBNALRanges(raw).map { r in
                Data(bytes: base + r.lowerBound, count: r.count)
            }
        }
    }
}
