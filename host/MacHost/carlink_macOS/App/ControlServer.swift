import AppKit
import Foundation
import OSLog

/// A localhost line-protocol server that drives the Controls window's INTENTS programmatically.
///
/// WHY THIS EXISTS. Diagnosing a control that "does not work" needs three facts: did the app send
/// anything, did it reach the phone, did the phone act. Only the third is visible to a human at the
/// bench, so the first two get inferred — and on 2026-08-27 that cost hours: Android Auto HOME/BACK
/// were "broken at the protocol level" through several rounds of field-number theorising, when in
/// fact the knob panel's buttons were being swallowed by our own router and no HOME had ever been
/// transmitted. The fix was found in one minute by TALLYING WHAT WE SENT against gearhead's own
/// `CAR.CAM: Received keycode` log. This server makes that loop cheap and repeatable: drive a
/// control, then read both logs, with no human in the actuation path.
///
/// Google's own Desktop Head Unit does the same thing (a stdin command reader — `dpad back`,
/// `keycode home`, `mic begin`), which is why its behaviour can be A/B-tested against ours at all.
///
/// **It deliberately goes through `ControlsBridge`, exactly like the buttons do.** A side path
/// straight to the transport would prove the transport works while missing every routing bug in the
/// layer under test — precisely the bug this exists to catch. If a control is broken in the UI it
/// must be broken here too.
///
/// OFF unless `CARLINK_CTRL_PORT` is set, and bound to 127.0.0.1 only: this is an unauthenticated
/// remote control for whatever phone is plugged in, and it has no business listening on a LAN.
///
///     CARLINK_CTRL_PORT=8765 open -a carlink_macOS
///     printf 'key home\n' | nc 127.0.0.1 8765
@MainActor
final class ControlServer {

    private let port: UInt16
    private var server: LineSocketServer?
    /// Verb log (`ControlVerbLog.line`). `com.carlink.*`, so it reaches the session log file.
    nonisolated static let verbLog = Logger(subsystem: "com.carlink.app", category: "ctrl")

    /// Returns nil unless `CARLINK_CTRL_PORT` names a usable port.
    init?() {
        guard let raw = ProcessInfo.processInfo.environment["CARLINK_CTRL_PORT"],
              let p = UInt16(raw), p > 0 else { return nil }
        port = p
    }

    func start() {
        // Called on a per-client socket thread (`LineSocketServer`), one command line at a time.
        let server = LineSocketServer(port: port) { line in
            // `shot` is the one verb that does real work (a PNG encode of up to a 4K frame) and
            // touches no main-actor state — FrameTap is its own lock — so it runs on the socket
            // thread rather than freezing the UI for the encode. Everything else is a main-actor
            // intent and runs on the main queue.
            let lower = line.lowercased()
            if lower == "shot" || lower.hasPrefix("shot ") {
                Self.verbLog.info("\(ControlVerbLog.line(line), privacy: .public)")
                return Self.shot(line)
            }
            // `theme fetch` waits for the network on this socket thread; the main actor stays free.
            if lower == "theme" || lower.hasPrefix("theme ") {
                Self.verbLog.info("\(ControlVerbLog.line(line), privacy: .public)")
                return Self.theme(line)
            }
            return DispatchQueue.main.sync { MainActor.assumeIsolated { Self.dispatch(line) } }
        }
        guard let bound = server.start() else {
            NSLog("[ctrl] bind/listen on \(port) failed (errno \(errno))"); return
        }
        self.server = server
        NSLog("[ctrl] control server on 127.0.0.1:\(bound) — 'help' for commands")
    }

    // MARK: - Theme catalog (test only, owner decision D7)

    private final class LineBox: @unchecked Sendable { var text = "" }

    /// `theme on|off` (app setting "Theme catalog fetch (test only)", applies at once) |
    /// `theme fetch <id>:<version> [force]` (blocks this socket thread up to 180 s) |
    /// `theme get` | `theme use` (fill the Ultra probe theme fields; not saved).
    nonisolated static func theme(_ line: String) -> String {
        let t = line.split(separator: " ").map(String.init)
        let usage = "ERR theme on|off | theme fetch <id>:<version> [force] | theme get | theme use"
        let verb = t.count > 1 ? t[1].lowercased() : ""
        switch verb {
        case "on", "off":
            UserDefaults.standard.set(verb == "on", forKey: ThemeCatalog.enabledDefaultsKey)
            return jsonLine(["ok": true, "enabled": verb == "on", "note": "app setting; applies at once, not pushed to the box"])
        case "get":
            return DispatchQueue.main.sync { MainActor.assumeIsolated { jsonLine(ThemeCatalogController.shared.json) } }
        case "use":
            return DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    let c = ThemeCatalogController.shared
                    guard ThemeCatalog.userEnabled else { return jsonLine(["ok": false, "reason": "Theme catalog fetch (test only) is off ('theme on')"]) }
                    guard c.summary != nil else { return jsonLine(["ok": false, "reason": "no theme fetched or imported"]) }
                    c.useTheme()
                    return jsonLine(["ok": true, "applied": c.applied ?? "", "dirty": VehicleConfigModel.shared.dirty,
                                     "stored": ultraProbeSnapshot(VehicleConfigModel.shared.ultraProbe), "note": "not pushed until 'save'"])
                }
            }
        case "fetch":
            guard t.count >= 3 else { return usage }
            guard ThemeCatalog.userEnabled else { return jsonLine(["ok": false, "reason": "Theme catalog fetch (test only) is off ('theme on')"]) }
            let text = t[2], force = t.count > 3 && t[3].lowercased() == "force"
            let box = LineBox()
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                let c = ThemeCatalogController.shared
                if let why = await c.fetch(text, force: force) {
                    box.text = jsonLine(["ok": false, "reason": why])
                } else {
                    var out = c.json
                    out["ok"] = true
                    out["request"] = ThemeCatalogRequest.body(c.requestDevice)
                    box.text = jsonLine(out)
                }
                done.signal()
            }
            guard done.wait(timeout: .now() + 180) == .success else {
                return jsonLine(["ok": false, "reason": "still running after 180 s; 'theme get' reads the result"])
            }
            return box.text
        default:
            return usage
        }
    }

    // MARK: - Snapshot helpers for the read surfaces
    //
    // Each returns a plain `[String: Any]` that `jsonLine` serialises. They read the SAME observable
    // singletons the UI renders from — never a private path to the transport — for exactly the
    // reason the class docstring gives about actuation: a reader that bypasses the layer under test
    // reports health the user cannot see.

    /// Serialise one snapshot to a single line. `sortedKeys` so repeated polls diff cleanly.
    /// nonisolated: pure, and `shot` calls it from the socket thread.
    /// Non-finite numbers become null (`JSONLine`): `JSONSerialization` aborts the process on them.
    private nonisolated static func jsonLine(_ obj: [String: Any]) -> String { JSONLine.encode(obj) }

    // MARK: - Scripted gestures (bench automation)

    /// Time the gesture in progress ends; a second gesture is refused until then.
    private static var gestureBusyUntil = Date.distantPast

    /// `drag` / `pinch` / `scroll`: plan the steps (`GestureScript`) and feed them, timed, to the
    /// delegate entry points a trackpad gesture uses. One finger goes through `injectTouch`
    /// (CarPlay and Android Auto); two fingers through `injectTouchTwo` (CarPlay, and only when
    /// the pushed config arms `touchScreenSupportsMultiTouch`).
    private static func gesture(verb: String, args: [String]) -> String {
        let b = ControlsBridge.shared
        let steps: [GestureScript.Step]
        switch GestureScript.parse(verb: verb, args: args) {
        case let .failure(.usage(text)): return text
        case let .success(s): steps = s
        }
        let fingers = steps.first?.points.count ?? 0
        let durationMs = steps.last?.atMs ?? 0
        guard Date() >= gestureBusyUntil else {
            return jsonLine(["ok": false, "reason": "a scripted gesture is in progress"])
        }
        if fingers == 1 {
            guard let inject = b.injectTouch else { return "ERR no view attached" }
            run(steps) { step in
                guard let p = step.points.first else { return }
                let action: TouchAction = p.action == .down ? .down : (p.action == .up ? .up : .move)
                TouchOriginContext.run(.benchGesture) {
                    inject(action, UInt32((p.x * 10000).rounded()), UInt32((p.y * 10000).rounded()))
                }
            }
        } else {
            guard !b.isAndroidAuto else {
                return jsonLine(["ok": false, "reason": "two-finger gestures are sent on CarPlay only"])
            }
            guard let inject = b.injectTouchTwo else { return "ERR no view attached" }
            guard let pushed = b.client?.pushedConfig, OCBM.configArmsMultiTouch(pushed.bytes) else {
                return jsonLine(["ok": false,
                                 "reason": "the pushed config does not enable touchScreenSupportsMultiTouch "
                                         + "('set multitouch on', 'save', then a new session)"])
            }
            run(steps) { step in
                TouchOriginContext.run(.benchGesture) { inject(step.points.map { ($0.action, $0.x, $0.y, $0.id) }) }
            }
        }
        return jsonLine(["ok": true, "gesture": verb, "fingers": fingers, "steps": steps.count,
                         "durationMs": durationMs,
                         "note": "accepted for send; verify with 'shot' and the box log 'hid' lines"])
    }

    private static func run(_ steps: [GestureScript.Step], _ send: @escaping @MainActor (GestureScript.Step) -> Void) {
        gestureBusyUntil = Date().addingTimeInterval(Double(steps.last?.atMs ?? 0) / 1000 + 0.05)
        let start = DispatchTime.now()
        for step in steps {
            DispatchQueue.main.asyncAfter(deadline: start + .milliseconds(step.atMs)) {
                MainActor.assumeIsolated { send(step) }
            }
        }
    }

    private static func sessionSnapshot() -> [String: Any] {
        let b = ControlsBridge.shared
        let m = VehicleConfigModel.shared
        var out: [String: Any] = [
            "sessionActive": b.sessionActive,
            "subscribed": b.subscribed,
            "projection": b.isAndroidAuto ? "androidAuto" : "carPlay",
            "limitedUIOn": b.limitedUIOn,
            "lastSent": b.lastSent,
            "settingsDirty": m.dirty,
            "limitedUIDeclared": b.limitedUIDeclared,
            "lastRequestUI": MetadataStore.shared.lastRequestUI.map { $0.text as Any } ?? NSNull(),
            // 0x5200 sent (from `iapIdentified`) vs first `routeGuidance` record (HostDiagnostics.swift).
            "routeGuidance": MetadataStore.shared.routeWatchdog.snapshot,
        ]
        // Box `sessionState` records (docs/carplay/05_METADATA_AND_CONTROLS.md §4.2): `sessionNumber`
        // (carplayd's phone-session counter), `lastSessionState` (last event of that session),
        // `eventChannelUp` / `dataStreamUp` (null = no record yet), `sessionNotice` (a channel down
        // while the session is up).
        out.merge(SessionStateTracker.shared.state.snapshot) { _, new in new }
        // `setupProposedFeatures` (the last phase-1 SETUP request's `features`, verbatim; null =
        // none relayed), `setupProposed` (flags), `vdpProbe` (VDP stream / message counts),
        // `dataStreams` (relayed DataStreams: open streams, counters, adapter refusals),
        // `ultraProbe` (the stored setting and what the last SUBSCRIBE pushed).
        out.merge(UltraProbeTracker.shared.state.snapshot) { _, new in new }
        out["dataStreams"] = DataStreamRelay.active?.snapshot ?? NSNull()
        // `options` = the further stored Ultra probe settings; `optionsPushed` = whether the last
        // SUBSCRIBE carried exactly these; `uiSyncActive` = the uiSync probe is in force.
        let pushedCfg = CCPABridge.shared.client?.pushedConfig?.structured
        var probe: [String: Any] = ["stored": m.ultraProbeVehicleState, "options": ultraProbeSnapshot(m.ultraProbe)]
        if let pushedCfg {
            probe["pushed"] = pushedCfg.ultraProbeVehicleState
            probe["optionsPushed"] = pushedCfg.ultraProbe == m.ultraProbe
        } else {
            probe["pushed"] = NSNull()
            probe["optionsPushed"] = NSNull()
        }
        out["ultraProbe"] = probe
        out["ultraPresentation"] = ultraPresentationSnapshot()
        out["uiSync"] = UISyncService.shared.snapshot
        // Session-failure state (2026-09-05): a bench loop polls this instead of grepping the box
        // log for `full TEARDOWN reason=`. `phase` is idle/connecting/recorded/streaming;
        // `failure.consecutive` is the number of teardowns since the last attempt that streamed
        // (0 on a healthy box); `failure.last` is the most recent teardown of any kind, with the
        // box's own `reason=` token (NSNull when the box printed none — never a guess), the
        // precursor line it printed before it, and the same one-line summary the overlay shows.
        // `failure.repeating` is true when every failure in the current run has the same signature —
        // the retry-loop tell.
        let fs = SessionFailureTracker.shared.snapshot
        out["phase"] = fs.phase.rawValue
        var failure: [String: Any] = [
            "consecutive": fs.consecutiveFailures,
            "repeating": fs.repeating,
            "boxLogStream": fs.boxLogStreamEnabled,
        ]
        if let f = fs.last {
            failure["last"] = [
                "at": f.date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
                "kind": f.kind.rawValue,
                "reason": f.boxReason.map { $0 as Any } ?? NSNull(),
                "precursor": f.precursor.map { $0 as Any } ?? NSNull(),
                "lastCommandSent": f.lastCommandSent.map { $0 as Any } ?? NSNull(),
                "reachedRecord": f.reachedRecord,
                "streamed": f.streamed,
                "iphoneClosedEventChannel": f.iphoneClosedEventChannel,
                "summary": f.summary,
            ]
        } else {
            failure["last"] = NSNull()
        }
        out["failure"] = failure
        return out
    }

    private static func boxSnapshot() -> [String: Any] {
        let s = CCPABridge.shared
        var out: [String: Any] = ["status": s.statusText, "stale": s.stale, "busy": s.busy]
        if let i = s.info {
            // Identity (BT/Wi-Fi MAC, serial) is deliberately INCLUDED: a caller diagnosing a
            // pairing fault needs it, and the app already shows it on the Adapter tab. It must not
            // be copied into anything durable — see the credentials rule in the repo's CLAUDE.md.
            out["identity"] = ["name": i.name, "btMac": i.bt_mac, "wifiMac": i.wifi_mac, "serial": i.serial]
            out["health"] = ["uptimeSec": i.uptime_s, "rootfsPct": i.rootfs_pct,
                             "hciUp": i.hci_up, "ssp": i.ssp, "wlanAp": i.wlan_ap,
                             "transport": i.transport, "phonePresent": i.phone_present]
            out["daemons"] = BoxSnapshotFields.daemons(ocbmd: i.daemons.ocbmd, iap2d: i.daemons.iap2d,
                                                       airplayd: i.daemons.airplayd,
                                                       carplayWireless: i.daemons.carplay_wireless)
            out["pairedDeviceCount"] = i.devices.count
        }
        if let h = s.boxHealth {
            out["boxHealth"] = Dictionary(uniqueKeysWithValues: h.checklist.map { ($0.label, $0.ok) })
        }
        if let p = s.btPhase { out["btPhase"] = p.displayName }
        // Time of the last MGMT_INFO answer (refreshed at each SUBSCRIBE and streaming start).
        out["infoUpdatedAt"] = s.lastUpdated.map {
            $0.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) as Any } ?? NSNull()
        return out
    }

    /// The CarPlay view-area rect as iOS reports it in the screen header (Stage 0 — observation only).
    ///
    /// `changes` is the number the experiment turns on: with a single full-panel view area it must be
    /// 1 for an entire session. A 2 means something moved the rect; a -1 means the header parse is
    /// wrong (non-finite floats), which is a bug in us, not a message from the phone.
    private static func viewAreaSnapshot() -> [String: Any] {
        var out: [String: Any]
        if let (g, changes) = ScreenGeometry.latest {
            out = [
                "observed": true,
                "changes": changes,
                "coded": ["width": Int(g.codedWidth), "height": Int(g.codedHeight)],
                "viewArea": ["originX": Int(g.originX), "originY": Int(g.originY),
                             "width": Int(g.width), "height": Int(g.height)],
                "isFullFrame": g.isFullFrame,
                "summary": g.summary,
            ]
        } else {
            out = ["observed": false,
                   "note": "no VideoConfig record yet this session — connect a phone and start projection"]
        }
        // Config-in-force verdict (2026-09-05): is the box coding what we pushed? `matchesProfile` is
        // true/false once a VideoConfig has been seen, NSNull while pending. `pushed` is the main
        // panel + codec + SETUP mode the last landed SUBSCRIBE carried, plus what has been observed
        // against it. A false here with `observed: true` is the 2026-09-05 failure — the box on its
        // compiled 1920x720/H.264 while the app believed 2400x960/HEVC — which nothing else surfaced.
        let ci = ConfigIntegrity.shared.snapshot
        out["matchesProfile"] = ci.verdict.matches.map { $0 as Any } ?? NSNull()
        var pushed: [String: Any] = [:]
        if let p = ci.pushed {
            pushed["width"] = p.mainWidth
            pushed["height"] = p.mainHeight
            pushed["codec"] = p.enablesHEVC ? "HEVC" : "H.264"
            pushed["appDrivenSetup"] = p.appDrivenSetup
        } else {
            pushed["note"] = "no SUBSCRIBE has landed yet"
        }
        pushed["observedCodec"] = ci.codec.map { $0 as Any } ?? NSNull()
        pushed["rsOpenSeen"] = ci.setupOpenSeen
        if let crc = ci.setupOpenCRC { pushed["rsOpenCfgCRC"] = String(format: "0x%08X", crc) }
        pushed["verdict"] = ci.verdict.detail.map { $0 as Any } ?? "pending"
        out["pushed"] = pushed
        // The ARMED second area (2026-09-07): what the model holds and whether it is legal — the third
        // leg beside `observed` (what iOS reports) and `pushed` (what the last SUBSCRIBE carried).
        // `armed.active` true with `pushed` not yet carrying it means "save and reconnect".
        out["armed"] = armedViewArea()
        return out
    }

    private static func avSnapshot() -> [String: Any] {
        let m = StreamMetricsMonitor.shared
        var out: [String: Any] = ["active": m.active, "uptimeSec": Int(m.uptime)]
        if !m.eventCounts.isEmpty { out["anomalies"] = m.eventCounts }
        // Per-stream rates, spelled out. This was `String(describing: report)` in the first cut,
        // which emitted Swift's synthesised struct dump (`carlink_macOS.StreamKind.altVideo: ...`) —
        // the one surface here a caller could not parse, on a door whose whole reason to exist is
        // being parseable. `report` is the DECRYPT-LAYER truth (what actually arrived and decoded),
        // worth more than any UI-side frame counter, so it is the number to get right.
        if let r = m.report {
            out["intervalSec"] = r.dt
            var streams: [String: Any] = [:]
            for kind in StreamKind.allCases {
                let s = r[kind]
                var row: [String: Any] = [
                    "mbps": (s.mbps * 1000).rounded() / 1000,
                    "framesPerSec": (s.framesPerSec * 10).rounded() / 10,
                    "avgFrameBytes": Int(s.avgFrameBytes.rounded()),
                    "minFrameBytes": s.minFrameBytes,
                    "maxFrameBytes": s.maxFrameBytes,
                    "lossPerSec": (s.lossPerSec * 100).rounded() / 100,
                    "gapsDelta": s.gapsDelta,
                    // The one field a caller should alert on: anything non-zero here is corruption,
                    // not slowness.
                    "decryptFailDelta": s.decryptFailDelta,
                    "jitterMs": (s.jitterMs * 10).rounded() / 10,
                ]
                if let f = s.format { row["format"] = f }
                if let c = s.videoCodec { row["videoCodec"] = c }
                streams[kind.label] = row
            }
            out["streams"] = streams
        }
        // Same treatment for the AA side — it is a flat rate struct, so spell it out rather than
        // leaving a second unparseable field behind.
        if let aa = m.aa {
            func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
            out["androidAuto"] = [
                "transport": aa.transport,
                "backlog": aa.backlog,
                "rxMbps": r2(aa.rxMbps), "txMbps": r2(aa.txMbps),
                "videoRxPerSec": r2(aa.videoRxPerSec),
                "videoDecodedPerSec": r2(aa.videoDecodedPerSec),
                // Non-zero means frames arrived and did not reach the screen.
                "videoDropPerSec": r2(aa.videoDropPerSec),
                "audioMediaPerSec": r2(aa.audioMediaPerSec),
                "audioGuidancePerSec": r2(aa.audioGuidancePerSec),
                "audioSystemPerSec": r2(aa.audioSystemPerSec),
                "audioTelephonyPerSec": r2(aa.audioTelephonyPerSec),
                "micPerSec": r2(aa.micPerSec),
            ]
        }
        return out
    }

    /// The NEUTRAL profile document — the same bytes `Export profile…` writes.
    private static func profileJSON() -> String {
        do { return String(decoding: try VehicleProfileDocument.encode(VehicleConfigModel.shared.document),
                           as: UTF8.self).replacingOccurrences(of: "\n", with: "") }
        catch { return "ERR could not encode profile: \(error)" }
    }

    /// What Android Auto WOULD declare for the current profile, including everything the renderer
    /// had to approximate. Buildable with no phone attached, which is the point: a caller can check
    /// a geometry change without a session.
    private static func aaSnapshot() -> [String: Any] {
        let m = VehicleConfigModel.shared
        let dark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let cap = AACapability(profile: m.profile, adapter: m.adapterSettings,
                               autoThemeIsDark: dark, warn: { _ in })
        return [
            "tier": "\(cap.resolution.size.w)x\(cap.resolution.size.h)",
            "tierEnum": cap.resolution.rawValue,
            "fps": cap.frameRate == .fps60 ? 60 : 30,
            "codec": cap.videoCodecHEVC ? "H.265" : "H.264",
            "density": cap.density,
            "visible": cap.visibleWidth > 0 ? "\(cap.visibleWidth)x\(cap.visibleHeight)" : "whole tier",
            "margins": "\(cap.margins.w)x\(cap.margins.h)",
            "driverPositionWire": cap.driverPosition,
            "drivingMask": cap.drivingMask.rawValue,
            "touchscreen": cap.declaresTouchscreen,
            // The honesty channel — empty means the profile went out as authored.
            "negotiationNotes": cap.negotiationNotes,
            // Content insets / stable content insets / UiConfig.margins: `requested` = the profile's
            // values in visible px (t,l,b,r), `sent` = what service discovery carries ("off" when
            // not written), `verdict` = why a requested set is not sent, `uiConfigHex` = the
            // VideoConfiguration field 11 payload ("" when absent).
            "insets": insetsSnapshot(cap.insetsPlan),
            // Sensor service: `wouldDeclare` = the location-fed types the CURRENT profile adds
            // (1 LOCATION, 3 SPEED); `declared` / `started` (type -> period ms) / `locationSent` /
            // `lastSentFixAgeMs` = the live or last session; `lastFixAgeMs` / `source` /
            // `simulated` = the host location source now.
            "sensors": AASensorStatus.shared.json(provideLocation: cap.provideLocation,
                                                  wouldDeclare: [AAWire.sensorTypeDrivingStatus, AAWire.sensorTypeNightMode]
                                                      + cap.locationSensorTypes,
                                                  reading: LocationFeedService.shared.reading()),
            // EV sensors (`androidAuto.shareEVData`, AAEVSensor.swift): `wouldDeclare` = what the
            // CURRENT profile declares (sensor types 6/23, fuel types, EV connector types);
            // `nowFuel` / `nowEnergyModel` = what the EV profile would send now; the remaining keys
            // = the live or last session (started types, sent counters, last values, VEM hex).
            "evSensors": AAEVStatus.shared.json(shareEVData: cap.shareEVData, wouldDeclare: cap.evDeclaration,
                                                profile: AccessoryFeedsService.shared.evProfile()),
        ]
    }

    private static func insetsSnapshot(_ p: AAInsetsRule.Plan) -> [String: Any] {
        func one(_ r: AAInsetsRule.Resolved) -> [String: Any] {
            var o: [String: Any] = ["requested": r.requested?.description ?? "off", "sent": r.sent?.description ?? "off"]
            if let v = r.verdict { o["verdict"] = v }
            if let s = r.sent {
                let c = AAInsetsRule.contentRect(s, visibleW: p.visibleW, visibleH: p.visibleH)
                o["rect"] = "\(c.w)x\(c.h)@\(c.x),\(c.y)"
            }
            return o
        }
        return [
            "order": "top,left,bottom,right (visible px)",
            "source": p.source,
            "content": one(p.content),
            "stable": one(p.stable),
            "stableFieldVerified": false,
            "uiMargins": p.uiConfig?.margins?.description ?? "off",
            // Not an option: field 1 accompanies every UiConfig on a tier with margins.
            "uiMarginsRule": p.uiConfig == nil ? "no UiConfig sent"
                : (p.codecW != p.visibleW || p.codecH != p.visibleH) ? "mandatory: UiConfig on a margin tier"
                : "none: tier has no margins",
            "codec": "\(p.codecW)x\(p.codecH)",
            "visible": "\(p.visibleW)x\(p.visibleH)",
            "uiConfigHex": p.uiConfig.map { AAWire.uiConfigMessage($0).map { String(format: "%02x", $0) }.joined() } ?? "",
            "log": p.logLine,
        ]
    }

    /// `shot [path]` — dump the CURRENT decoded main-lane picture to a PNG and describe it.
    ///
    /// The pixels are the verdict (2026-09-07): over WIRED CarPlay there is no phone log on this Mac,
    /// and iOS renders its view-area lockout banner INTO the stream, so a frame dump is the only
    /// detector for a LOCKOUT this side owns. The frame comes from `FrameTap` — a shadow decode of the
    /// exact sample buffer the renderer accepted, not a screen capture (no permission, no window
    /// scaling, no chrome). `frameAgeMs` is how old the newest decoded picture is: a number that keeps
    /// growing between shots means the stream has stopped, and a shot of a stale frame is a shot of
    /// the last thing iOS sent, not of a black screen. `sequence` lets two shots prove they saw
    /// different frames. `ok:false` with `reason` is the honest answer before the first IDR.
    ///
    /// nonisolated: runs on the socket thread (see `serve`); touches only FrameTap and the filesystem.
    private nonisolated static func shot(_ line: String) -> String {
        let t = line.split(separator: " ", maxSplits: 1).map(String.init)
        let path = t.count > 1 && !t[1].isEmpty
            ? t[1]
            : "/tmp/vashots/shot-\(Int(Date().timeIntervalSince1970)).png"
        guard let snap = FrameTap.shared.snapshot() else {
            return jsonLine(["ok": false, "path": path,
                             "reason": "no decoded frame yet — no session, no IDR since launch, or the "
                                     + "tap is off (CARLINK_CTRL_PORT unset at launch)",
                             "decodeFailures": Int(FrameTap.shared.decodeFailures.load(ordering: .relaxed))])
        }
        do {
            try FrameTap.writePNG(snap.pixelBuffer, to: URL(fileURLWithPath: path))
        } catch {
            return jsonLine(["ok": false, "path": path, "reason": "PNG write failed: \(error)"])
        }
        return jsonLine(["ok": true, "path": path,
                         "width": snap.width, "height": snap.height,
                         "frameAgeMs": snap.ageMs, "sequence": Int(snap.sequence),
                         "decodeFailures": Int(FrameTap.shared.decodeFailures.load(ordering: .relaxed))])
    }

    /// The ARMED second view area as the model holds it — the same fields the Settings form edits —
    /// with the verdict the form would show. Shared by `get viewarea` (read) and `viewarea arm` (the
    /// reply after a write), so a caller sees one shape in both places.
    private static func armedViewArea() -> [String: Any] {
        let m = VehicleConfigModel.shared
        let verdict = m.viewArea2Verdict
        let floor = m.viewArea2MinimumSize
        return [
            "enabled": m.viewArea2Enabled,
            "rect": ["x": m.viewArea2X, "y": m.viewArea2Y, "width": m.viewArea2W, "height": m.viewArea2H],
            "spec": ViewAreaSpec(x: m.viewArea2X, y: m.viewArea2Y, w: m.viewArea2W, h: m.viewArea2H).description,
            "panel": ["width": m.mainWidth, "height": m.mainHeight],
            // Non-empty when the last Save stored a panel (or fps/inset/area field) differently
            // from what was set — a sweep that armed a portrait panel and got a landscape one back
            // reads it here, beside the panel it is about to verdict against (2026-09-07).
            "clampNotes": m.clampNotes,
            // nil verdict = legal for the current panel. A string is the SAME message the form shows,
            // in ViewArea2Rule's severity order (containment, parity, positivity are teardowns; the
            // product floor is a lockout).
            "verdict": verdict.map { $0 as Any } ?? NSNull(),
            "legal": verdict == nil,
            "floor": ["width": floor.width, "height": floor.height],
            // What will actually be EMITTED as viewAreas[1] at the next push: enabled AND legal.
            "active": m.viewArea2Active,
        ]
    }

    /// `viewarea arm <WxH@X,Y>` / `viewarea arm off` / `viewarea request <index>`.
    ///
    /// `arm` writes the SAME `VehicleConfigModel` fields the Settings form writes (viewArea2Enabled/X/Y/
    /// W/H) and answers with the form's own verdict — it does not push. `save` commits, and the rect
    /// lands at the next SUBSCRIBE, exactly as a human's edit would. This replaces `defaults write`
    /// against a stopped app and the app-less `/tmp/carplay_viewarea2` bench file as the way to arm a
    /// rect. An illegal rect IS written (so `get viewarea` shows what was asked for, as the form does)
    /// but `active` stays false and the emitter leaves the YAML byte-identical — the same gate the
    /// form has. Parity, containment and the product floor are the app's rules, and this is the app.
    ///
    /// `request` commands the transition through ControlsBridge (the intent table, the AA refusal, the
    /// `lastSent` readout) → OCBMClient `[inputCommand][cmdViewArea][index]` → airplayd, which answers
    /// `updateViewArea` itself and refuses an index `/info` never declared. `ok` here means the command
    /// was ACCEPTED FOR SEND — it is not proof that iOS moved: read `get viewarea` (`changes` and the
    /// observed rect) and `shot` for that.
    private static func viewAreaCommand(_ t: [String]) -> String {
        let usage = "ERR viewarea arm <WxH@X,Y> | viewarea arm off | viewarea off | viewarea request <index 0-255>"
        let m = VehicleConfigModel.shared
        switch (t.dropFirst().first ?? "").lowercased() {
        // `viewarea off` is the spelling `tools/va_wired_sweep.sh` disarms with; `arm off` reads
        // better in a transcript. Same write either way: the enable flag, rect left as typed.
        case "off":
            m.viewArea2Enabled = false
            return jsonLine(["ok": true, "armed": armedViewArea(), "dirty": m.dirty,
                             "note": "not pushed until 'save'"])
        case "arm":
            guard let arg = t.dropFirst(2).first, !arg.isEmpty else { return usage }
            if arg.lowercased() == "off" {
                m.viewArea2Enabled = false
                return jsonLine(["ok": true, "armed": armedViewArea(), "dirty": m.dirty,
                                 "note": "not pushed until 'save'"])
            }
            guard let spec = ViewAreaSpec.parse(arg) else {
                return "ERR viewarea arm: '\(arg)' is not WxH@X,Y (four non-negative integers; "
                     + "':initial' is not authored by the app model)"
            }
            m.viewArea2Enabled = true
            m.viewArea2X = spec.x; m.viewArea2Y = spec.y
            m.viewArea2W = spec.w; m.viewArea2H = spec.h
            return jsonLine(["ok": true, "armed": armedViewArea(), "dirty": m.dirty,
                             "note": "not pushed until 'save'"])
        case "request":
            guard let raw = t.dropFirst(2).first, let idx = UInt8(raw) else { return usage }
            let b = ControlsBridge.shared
            guard !b.isAndroidAuto else {
                return jsonLine(["ok": false, "index": Int(idx),
                                 "reason": b.unavailableReason(.viewArea) ?? "unavailable"])
            }
            guard b.client != nil else {
                return jsonLine(["ok": false, "index": Int(idx), "reason": "no session (no OCBM client)"])
            }
            b.requestViewArea(idx)
            return jsonLine(["ok": true, "index": Int(idx),
                             "wire": "/command updateViewArea {viewAreaIndex: \(idx)}",
                             "note": "accepted for send; the box refuses an undeclared index (box log "
                                   + "'[events] host viewArea index=N REFUSED'). Verify the transition "
                                   + "with 'get viewarea' (changes/observed rect) and 'shot'."])
        default:
            return usage
        }
    }

    /// `get session` / `set ultraprobe.*` view of the Ultra probe options.
    static func ultraProbeSnapshot(_ o: UltraProbeOptions) -> [String: Any] {
        ["accessories": VDPCatalog.enabled(o.accessories).map(\.id),
         "displayPanels": o.displayPanels, "displayPlugins": o.displayPlugins,
         "uiSync": o.uiSync, "uiSyncWithoutTheme": o.uiSyncWithoutTheme, "uiSyncActive": o.uiSyncActive,
         "uiSyncLayout": o.uiSyncLayout, "uiSyncPalette": o.uiSyncPalette, "uiSyncAppearance": o.uiSyncAppearance,
         "fileTransfer": o.fileTransfer, "fileTransferReply": o.fileTransferReply,
         "themeAsset": o.themeAssetText,
         "themeDisplays": o.themeDisplays.map { "\($0.main),\($0.cluster)" } ?? "",
         "clusterIdentifier": o.clusterIdentifier, "clusterKnob": o.clusterKnob,
         "themeGeometry": o.themeGeometry, "clusterVideo": o.clusterVideo, "clusterVideoWanted": o.clusterVideoWanted,
         "clusterZones": [o.clusterZone1, o.clusterZone2], "clusterPanel": o.clusterConfig().panel,
         "startSession": startSessionSnapshot(o)]
    }

    /// `get session` → `ultraPresentation`: theme geometry (target, why not in force, the user's
    /// values kept for restore, the values in the model), the cluster gate and cluster window
    /// statistics, the main-window view-area crop.
    @MainActor static func ultraPresentationSnapshot() -> [String: Any] {
        let m = VehicleConfigModel.shared
        let g = m.displayGeometry
        var out: [String: Any] = [
            "themeGeometry": [
                "inForce": m.themeGeometryBackup != nil,
                "blocker": m.themeGeometryBlocker.map { $0 as Any } ?? NSNull(),
                "target": m.themeGeometryTarget.map { t -> Any in
                    ["main": t.main.text, "cluster": t.cluster?.text ?? NSNull()] as [String: Any] } ?? NSNull(),
                "userValues": m.themeGeometryBackup.map { b -> Any in ["main": b.mainText, "cluster": b.altText] } ?? NSNull(),
                "model": ["main": g.mainText, "mainMm": "\(g.mainPhysicalWidthMm)×\(g.mainPhysicalHeightMm)", "dpi": g.dpi,
                          "cluster": g.altText, "clusterMm": "\(g.altPhysicalWidthMm)×\(g.altPhysicalHeightMm)"] as [String: Any],
            ],
        ]
        out["clusterGate"] = ControlsBridge.shared.clusterGateSnapshot
        out["clusterWindow"] = AltVideoWindowController.shared.clusterSnapshot
        out["mainCrop"] = AppDelegate.mainCropSnapshot
        return out
    }

    /// `set startsession.*` view of the 0x4300 / 0x4301 lever. `pushed` = what `save` puts in the
    /// document ("" while neither arm is on).
    static func startSessionSnapshot(_ o: UltraProbeOptions) -> [String: Any] {
        ["wired": o.startSessionWired, "wireless": o.startSessionWireless,
         "sourceVersion": o.startSessionSourceVersion, "sdkVersion": o.startSessionSDKVersion,
         "mutualAuth": o.startSessionMutualAuth, "themeAssets": o.startSessionThemeAssets,
         "securityType": o.startSessionSecurityType,
         "pushed": o.startSessionYAML]
    }

    /// `set ultraprobe.<option> <value>` (the "vehicle data" setting itself is `set ultraprobe on|off`):
    ///   ultraprobe.accessory.<id> on|off      one catalog accessory (`get vdp` → accessories)
    ///   ultraprobe.accessories a,b,…|all|none
    ///   ultraprobe.displaypanels on|off       ultraprobe.displayplugins on|off
    ///   ultraprobe.uisync on|off              ultraprobe.uisyncwithouttheme on|off
    ///   ultraprobe.filetransfer on|off
    ///   ultraprobe.filetransfer.reply empty|opack-empty|echo-keys|none
    ///   ultraprobe.themeasset <identifier>:<version>[:<sdk version>]|none
    ///   ultraprobe.themedisplays <centre id>,<cluster id>|none
    ///   ultraprobe.clusteridentifier off|panel|info   ultraprobe.clusterknob on|off
    ///   ultraprobe.themegeometry on|off   ultraprobe.clustervideo auto|on|off
    ///   ultraprobe.cluster.zone1|zone2 <url>|none|map|instructioncard|charging|notification
    /// nil = stored; else the error line.
    private static func applyUltraProbe(option: String, value: String, model m: VehicleConfigModel) -> String? {
        func bool(_ s: String) -> Bool { !["off", "false", "0", "no"].contains(s.lowercased()) }
        var o = m.ultraProbe
        if option.hasPrefix("accessory.") {
            let wanted = String(option.dropFirst("accessory.".count))
            guard let id = VDPCatalog.ids.first(where: { $0.lowercased() == wanted }) else {
                return "ERR unknown accessory '\(wanted)' — \(VDPCatalog.ids.joined(separator: " "))"
            }
            o.accessories = VDPCatalog.toggled(o.accessories, id, on: bool(value))
        } else {
            switch option {
            case "accessories":
                switch value.lowercased() {
                case "none", "off": o.accessories = []
                case "all": o.accessories = VDPCatalog.ids
                default:
                    var ids: [String] = []
                    for part in value.split(separator: ",") {
                        guard let id = VDPCatalog.ids.first(where: { $0.lowercased() == part.lowercased() }) else {
                            return "ERR unknown accessory '\(part)' — \(VDPCatalog.ids.joined(separator: " "))"
                        }
                        ids.append(id)
                    }
                    o.accessories = ids
                }
            case "displaypanels": o.displayPanels = bool(value)
            case "displayplugins": o.displayPlugins = bool(value)
            case "uisync": o.uiSync = bool(value)
            case "uisyncwithouttheme": o.uiSyncWithoutTheme = bool(value)
            case "uisync.layout": o.uiSyncLayout = ["none", "default"].contains(value.lowercased()) ? "" : value
            case "uisync.palette": o.uiSyncPalette = ["none", "default"].contains(value.lowercased()) ? "" : value
            case "uisync.appearance":
                let v = value.lowercased() == "automatic" ? "auto" : value.lowercased()
                guard UISync.appearances.contains(v) else { return "ERR ultraprobe.uisync.appearance auto|light|dark" }
                o.uiSyncAppearance = v
            case "filetransfer": o.fileTransfer = bool(value)
            case "filetransfer.reply":
                guard let mode = FileTransfer.ReplyMode.parse(value) else {
                    return "ERR ultraprobe.filetransfer.reply " + FileTransfer.ReplyMode.allCases.map(\.rawValue).joined(separator: "|")
                }
                o.fileTransferReply = mode.rawValue
            case "themeasset":
                guard o.setThemeAsset(value) else {
                    return "ERR ultraprobe.themeasset <identifier>:<version>[:<sdk version>] | none (1-64 printable characters each, version 0-2147483647)"
                }
            case "themedisplays":
                if ["none", "off"].contains(value.lowercased()) {
                    o.themeMainDisplayID = ""; o.themeClusterDisplayID = ""
                } else {
                    let parts = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                    guard parts.count == 2, UltraProbeOptions.isDisplayID(parts[0]), UltraProbeOptions.isDisplayID(parts[1]),
                          parts[0] != parts[1] else {
                        return "ERR ultraprobe.themedisplays <centre id>,<cluster id> | none (1-64 characters of A-Z a-z 0-9 . _ -, two different ids)"
                    }
                    o.themeMainDisplayID = parts[0]; o.themeClusterDisplayID = parts[1]
                }
            case "clusteridentifier":
                let v = value.lowercased()
                guard UltraProbeOptions.clusterIdentifierModes.contains(v) else {
                    return "ERR ultraprobe.clusteridentifier " + UltraProbeOptions.clusterIdentifierModes.joined(separator: "|")
                }
                o.clusterIdentifier = v
            case "clusterknob": o.clusterKnob = bool(value)
            case "cluster.zone1", "cluster.zone2":
                guard let url = VDPCatalog.clusterURL(value) else {
                    return "ERR ultraprobe.\(option) <url>|none|map|instructioncard|charging|notification"
                }
                if option == "cluster.zone1" { o.clusterZone1 = url } else { o.clusterZone2 = url }
            case "themegeometry": o.themeGeometry = bool(value)
            case "clustervideo":
                let v = value.lowercased()
                guard UltraProbeOptions.clusterVideoModes.contains(v) else {
                    return "ERR ultraprobe.clustervideo " + UltraProbeOptions.clusterVideoModes.joined(separator: "|")
                }
                o.clusterVideo = v
            default:
                return "ERR unknown key 'ultraprobe.\(option)' — ultraprobe.accessory.<id> ultraprobe.accessories ultraprobe.displaypanels "
                     + "ultraprobe.displayplugins ultraprobe.uisync ultraprobe.uisyncwithouttheme ultraprobe.filetransfer ultraprobe.filetransfer.reply ultraprobe.themeasset ultraprobe.themedisplays "
                     + "ultraprobe.clusteridentifier ultraprobe.clusterknob ultraprobe.themegeometry ultraprobe.clustervideo "
                     + "ultraprobe.cluster.zone1 ultraprobe.cluster.zone2"
            }
        }
        o.accessories = VDPCatalog.enabled(o.accessories).map(\.id)
        m.ultraProbe = o
        return nil
    }

    /// The `set` allowlist. Every entry writes a field the UI also writes, so the two cannot diverge.

    private static func applySet(key: String, value: String) -> String {
        let m = VehicleConfigModel.shared
        func int(_ s: String) -> Int? { Int(s) }
        func bool(_ s: String) -> Bool { !["off", "false", "0", "no"].contains(s.lowercased()) }
        // `set startsession.<option> <value>` — the iAP2 0x4300 / 0x4301 lever:
        //   startsession.wired on|off        startsession.wireless on|off
        //   startsession.mutualauth on|off   startsession.themeassets on|off
        //   startsession.sourceversion <text>|none   startsession.sdkversion <text>|none
        //   startsession.securitytype <0-255>|none
        if key.lowercased().hasPrefix("startsession.") {
            var o = m.ultraProbe
            guard o.setStartSession(option: String(key.dropFirst("startsession.".count)), value: value) else {
                return "ERR startsession.<" + UltraProbeOptions.startSessionOptions.joined(separator: "|")
                     + "> — wired wireless mutualauth themeassets: on|off; sourceversion sdkversion: 1-64 printable characters | none; "
                     + "securitytype: 0-255 | none"
            }
            m.ultraProbe = o
            return jsonLine(["ok": true, "set": key, "value": value, "dirty": m.dirty,
                             "stored": startSessionSnapshot(m.ultraProbe),
                             "note": "not pushed until 'save'; wired applies at the next iap2d start (replug), wireless at the next Bluetooth session"])
        }
        if key.lowercased().hasPrefix("ultraprobe.") {
            if let err = applyUltraProbe(option: String(key.lowercased().dropFirst("ultraprobe.".count)), value: value, model: m) { return err }
            return jsonLine(["ok": true, "set": key, "value": value, "dirty": m.dirty,
                             "stored": ultraProbeSnapshot(m.ultraProbe),
                             "note": "not pushed until 'save'; the adapter applies it at the next phone session"])
        }
        switch key.lowercased() {
        case "width":          guard let v = int(value) else { return "ERR width <int>" }; m.mainWidth = v
        case "height":         guard let v = int(value) else { return "ERR height <int>" }; m.mainHeight = v
        case "fps":            guard let v = int(value) else { return "ERR fps <30|60>" }; m.maxFPS = v
        case "dpi":            guard let v = int(value) else { return "ERR dpi <int>" }; m.dpi = v
        case "hevc":           m.enablesHEVC = bool(value)
        case "androidauto":    m.androidAutoEnabled = bool(value)
        case "aaprovidelocation": m.aaProvideLocation = bool(value)
        case "aashareevdata":  m.aaShareEVData = bool(value)
        case "aacluster":      m.aaClusterDisplay = bool(value)
        case "aainsets":
            // Content insets, visible video px: `t,l,b,r` (custom) | `panel` (from the main display
            // insets) | `off`. An illegal set IS stored and is not sent; `get aa` carries the verdict.
            switch value.lowercased() {
            case "off":   m.aaContentInsetsSource = AAContentInsetsSource.off.rawValue
            case "panel": m.aaContentInsetsSource = AAContentInsetsSource.panel.rawValue
            default:
                guard let e = AAEdgeInsets.parse(value) else { return "ERR aainsets <top,left,bottom,right> (visible px) | panel | off" }
                m.aaInsetTop = e.top; m.aaInsetLeft = e.left; m.aaInsetBottom = e.bottom; m.aaInsetRight = e.right
                m.aaContentInsetsSource = AAContentInsetsSource.custom.rawValue
            }
        case "aastableinsets":
            // UiConfig field 3 — number unverified. `t,l,b,r` | `off`.
            if value.lowercased() == "off" {
                m.aaStableInsetsEnabled = false
            } else {
                guard let e = AAEdgeInsets.parse(value) else { return "ERR aastableinsets <top,left,bottom,right> (visible px) | off" }
                m.aaStableInsetTop = e.top; m.aaStableInsetLeft = e.left
                m.aaStableInsetBottom = e.bottom; m.aaStableInsetRight = e.right
                m.aaStableInsetsEnabled = true
            }
        case "aauimargins":
            return "ERR aauimargins was removed: UiConfig.margins is always sent with a UiConfig on a margin tier "
                 + "(without it the phone lays the UI out in the full codec frame)"
        case "wireless":       m.wirelessEnabled = bool(value)
        case "wifiap":         m.wifiAccessPoint = bool(value)
        case "mfitestsigner":  m.mfiTestSignerEnabled = bool(value)
        case "ultraprobe":     m.ultraProbeVehicleState = bool(value)
        // `touchScreenSupportsMultiTouch` (the Vehicle tab's "Touchscreen: multi-touch"). The box
        // arms the two-contact HID descriptor from the pushed config at session start: 'save',
        // then a new phone session.
        case "multitouch":     m.touchScreenSupportsMultiTouch = bool(value)
        case "theme":
            guard let v = AppearanceTheme(rawValue: value.lowercased()) else { return "ERR theme <auto|light|dark>" }
            m.theme = v.rawValue; m.nightMode = (v == .dark)
        case "driverposition":
            guard let v = DriverPosition(rawValue: value.lowercased()) else { return "ERR driverposition <left|right|center>" }
            m.driverPosition = v.rawValue; m.rightHandDrive = (v == .right)
        case "statusbaredge":
            guard let v = StatusBarEdge(rawValue: value.lowercased()) else { return "ERR statusbaredge <auto|bottom|driver>" }
            m.statusBarEdge = v.rawValue
        case "physicalmm":
            // Main panel `physicalDimensions`: `<w>x<h>` in mm (each 1…2000), or `off` to unset.
            if value.lowercased() == "off" {
                m.mainPhysicalWidthMm = 0; m.mainPhysicalHeightMm = 0
            } else {
                let parts = value.lowercased().split(separator: "x", omittingEmptySubsequences: false)
                guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]),
                      PhysicalSize.emittable(widthMm: w, heightMm: h) != nil
                else { return "ERR physicalmm <w>x<h> (mm, each 1-2000) | off" }
                m.mainPhysicalWidthMm = w; m.mainPhysicalHeightMm = h
            }
        default:
            return "ERR unknown key '\(key)' — allowlist: width height fps dpi hevc androidauto aaprovidelocation aainsets aastableinsets "
                 + "wireless wifiap mfitestsigner ultraprobe ultraprobe.<option> startsession.<option> multitouch theme driverposition statusbaredge physicalmm"
        }
        // The value IS stored as given (a caller composing a portrait panel needs `set width 480`
        // to survive until its `set height 800` arrives — clamping per write would be order-
        // dependent), but Save clamps, so say NOW what Save will store. `pendingClamp` is non-empty
        // exactly when a read-back after `save` would differ from what was just written; a caller
        // that ignores it has been told. `stored` is the model's read-back of this key.
        let pending = m.clampInPlace(dryRun: true)
        var out: [String: Any] = ["ok": true, "set": key, "value": value, "dirty": m.dirty,
                                  "pendingClamp": pending,
                                  "note": pending.isEmpty ? "not pushed until 'save'"
                                                          : "not pushed until 'save'; save WILL CLAMP — see pendingClamp"]
        switch key.lowercased() {
        case "width":  out["stored"] = m.mainWidth
        case "height": out["stored"] = m.mainHeight
        case "fps":    out["stored"] = m.maxFPS
        case "dpi":    out["stored"] = m.dpi
        case "mfitestsigner": out["stored"] = m.mfiTestSignerEnabled
        case "ultraprobe": out["stored"] = m.ultraProbeVehicleState
        case "multitouch":
            out["stored"] = m.touchScreenSupportsMultiTouch
            out["pushed"] = (CCPABridge.shared.client?.pushedConfig).map { OCBM.configArmsMultiTouch($0.bytes) as Any } ?? NSNull()
            out["note"] = "not pushed until 'save'; the box arms the touch descriptor at the next phone session"
        case "statusbaredge": out["stored"] = m.statusBarEdge
        case "aainsets", "aastableinsets":
            out["insets"] = insetsSnapshot(m.aaInsetsPlan)
        case "physicalmm":
            out["stored"] = PhysicalSize.emittable(widthMm: m.mainPhysicalWidthMm, heightMm: m.mainPhysicalHeightMm)
                .map { "\($0.widthMm)x\($0.heightMm)" } ?? "off"
        default: break
        }
        return jsonLine(out)
    }

    /// Map a command line onto a ControlsBridge intent. Names mirror the Controls window's labels so
    /// a bug report and a repro command use the same vocabulary.
    private static func dispatch(_ line: String) -> String {
        let t = line.split(separator: " ").map(String.init)
        let b = ControlsBridge.shared
        verbLog.info("\(ControlVerbLog.line(line), privacy: .public)")

        switch (t.first ?? "").lowercased() {
        case "help":
            return "commands: key <home|back|select|up|down|left|right|play|pause|playpause|next|prev|"
                 + "answer|end|assistant> | knob <select|home|back|cw|ccw|up|down|left|right> | "
                 + "set focusclick <on|off> (pass the window-activating click to the phone; default on) | "
                 + "tap <x 0-10000> <y 0-10000> | night <on|off> | limitedui <on|off> | siri | "
                 + "drag <x1> <y1> <x2> <y2> <ms> | pinch <cx> <cy> <scaleFrom> <scaleTo> <ms> | scroll <dx> <dy> [ms] "
                 + "(bench gestures, 0-10000 space; pinch/scroll are two-finger: CarPlay, and only after "
                 + "'set multitouch on' + 'save' + a new session) | "
                 + "dark <on|off> | night <on|off> | limitedui <on|off> | siri | status\n"
                 + "READ (one-line JSON): get session | get box | get av | get profile | get aa | get viewarea | get presets | get gps\n"
                 + "GPS (one-line JSON; SIMULATED, needs the saved 'Provide GPS to the phone' setting): "
                 + "gps source corelocation|file <path>|fixed <lat>,<lon>[,<speed_mps>,<heading>]|none | gps on|off\n"
                 + "VDP (one-line JSON; needs the saved Ultra probe setting): get vdp | set vdp <iid> <value> "
                 + "(iid decimal or 0x…; car-owned Navigation characteristics 263 264 273 274 275; saved across restarts) "
                 + "| set vdp reset (saved values -> defaults)\n"
                 + "THEME CATALOG (one-line JSON; TEST ONLY, manual, off by default): theme on|off | "
                 + "theme fetch <id>:<version> [force] | theme get | theme use (fills the Ultra probe theme fields; not saved)\n"
                 + "VEHICLE STATUS / SEEK (one-line JSON; SIMULATED, needs the saved settings): get veh | "
                 + "veh set <rangeKm|rangeElectricKm|maxRangeElectricKm|outsideTemperatureC|batteryMinKWh|"
                 + "batteryCurrentKWh|batteryMaxKWh|displayedBatteryPercent|chargePowerKW|rangeWarning|charging|activeConnector> <value|none> | "
                 + "veh set <chargingParameterJSON|consumptionParameterJSON> <JSON object with model_id + vehicle_parameters, ≤4096 B|none> | "
                 + "veh set climate.<field> <value> | veh set radio.<field> <value> (VDP add-ons; "
                 + "'set ultraprobe.accessory.climate.full on' / 'set ultraprobe.accessory.radio on') | "
                 + "veh set cluster.zone1|cluster.zone2 <url|none|map|instructioncard|charging|notification> | "
                 + "veh cluster next [zone1|zone2] | veh notify <title>|<text>|<symbol> | veh notify close "
                 + "(cluster content; 'set ultraprobe.accessory.clusterContent on') | "
                 + "veh set speed <km/h>|rpm <n>|gear <P|R|N|D|D<n>|n>|fuel <percent>|power <kW> <…|none> | veh demo on|off "
                 + "(cluster gauges; 'set ultraprobe.accessory.vehicleMotion|driveState|engine on') | "
                 + "veh seek <ms>\n"
                 + "WRITE: preset <id> | set <key> <value> | save | help\n"
                 + "ANDROID AUTO INSETS (visible video px; applied at the next session after 'save'; state in 'get aa' -> insets): "
                 + "set aainsets <top,left,bottom,right>|panel|off | set aastableinsets <top,left,bottom,right>|off "
                 + "(stable = UiConfig field 3, number unverified). UiConfig.margins is sent automatically with any "
                 + "inset on a margin tier.\n"
                 + "VIEW AREA (one-line JSON): viewarea arm <WxH@X,Y> | viewarea off | viewarea request <index>\n"
                 + "FRAME (one-line JSON): shot [path] — PNG of the current decoded main-lane frame "
                 + "(default /tmp/vashots/shot-<epoch>.png)"

        case "status":
            return "androidAuto=\(b.isAndroidAuto) aaSession=\(b.aaSession != nil) "
                 + "sessionActive=\(b.sessionActive) siriAvailable=\(b.siriAvailable)"

        // The D-Pad / nav panel — the same calls its buttons make.
        case "key":
            guard let a = t.dropFirst().first?.lowercased() else { return "ERR key <name>" }
            switch a {
            case "home":      b.nav(OCBM.navHome, "ctrl key home")
            case "back":      b.nav(OCBM.navBack, "ctrl key back")
            case "select":    b.nav(OCBM.navSelect, "ctrl key select")
            case "up":        b.nav(OCBM.navUp, "ctrl key up")
            case "down":      b.nav(OCBM.navDown, "ctrl key down")
            case "left":      b.nav(OCBM.navLeft, "ctrl key left")
            case "right":     b.nav(OCBM.navRight, "ctrl key right")
            case "play":      b.media(OCBM.mbtnPlay, "ctrl key play")
            case "pause":     b.media(OCBM.mbtnPause, "ctrl key pause")
            case "playpause": b.media(OCBM.mbtnPlayPause, "ctrl key playpause")
            case "next":      b.media(OCBM.mbtnNext, "ctrl key next")
            case "prev":      b.media(OCBM.mbtnPrev, "ctrl key prev")
            case "answer":    b.telephony(OCBM.telAnswer, "ctrl key answer")
            case "end":       b.telephony(OCBM.telEnd, "ctrl key end")
            case "assistant": b.assistant()
            default:          return "ERR unknown key '\(a)'"
            }
            return "OK key \(a)"

        // The KNOB panel — a separate set of call sites from the D-Pad panel's, which is exactly the
        // distinction that hid the 2026-08-27 HOME/BACK bug. Both are reachable here on purpose.
        case "knob":
            guard let a = t.dropFirst().first?.lowercased() else { return "ERR knob <name>" }
            switch a {
            case "select": b.knob(flags: 0x01, "ctrl knob select")
            case "home":   b.knob(flags: 0x02, "ctrl knob home")
            case "back":   b.knob(flags: 0x04, "ctrl knob back")
            case "cw":     b.knob(rotation: 1, "ctrl knob cw")
            case "ccw":    b.knob(rotation: -1, "ctrl knob ccw")
            case "up":     b.knob(nudgeY: -127, "ctrl knob up")
            case "down":   b.knob(nudgeY: 127, "ctrl knob down")
            case "left":   b.knob(nudgeX: -127, "ctrl knob left")
            case "right":  b.knob(nudgeX: 127, "ctrl knob right")
            default:       return "ERR unknown knob '\(a)'"
            }
            return "OK knob \(a)"

        // Coordinates are the view's normalized 0..10000 space, the same values a real tap produces,
        // so scaling and clamping are exercised rather than bypassed. A tap is down-then-up.
        case "tap":
            let xs = t.dropFirst().first, ys = t.dropFirst(2).first
            guard let xs, let ys, let x = UInt32(xs), let y = UInt32(ys),
                  x <= 10000, y <= 10000 else { return "ERR tap <x 0-10000> <y 0-10000>" }
            guard let inject = b.injectTouch else { return "ERR no view attached" }
            TouchOriginContext.run(.benchTap) { inject(.down, x, y) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                MainActor.assumeIsolated { TouchOriginContext.run(.benchTap) { inject(.up, x, y) } }
            }
            return "OK tap \(x) \(y)"

        // Scripted gestures (bench automation). Same 0..10000 space as `tap`.
        case "drag", "pinch", "scroll":
            return gesture(verb: t[0].lowercased(), args: Array(t.dropFirst()))

        // The video window's control-box sun/moon path (setDisplayDark), which is a DIFFERENT call
        // site from `night` (setNightMode) — and under AA it used to send CarPlay appearance commands
        // and do nothing. Reachable separately so the two cannot be confused again.
        case "dark":
            let on = (t.dropFirst().first?.lowercased() ?? "on") != "off"
            b.setDisplayDark(alt: false, dark: on)
            return "OK dark \(on ? "on" : "off")"

        case "night":
            let on = (t.dropFirst().first?.lowercased() ?? "on") != "off"
            b.setNightMode(on)
            return "OK night \(on ? "on" : "off")"

        case "limitedui":
            let on = (t.dropFirst().first?.lowercased() ?? "on") != "off"
            b.setLimitedUI(on)
            return "OK limitedui \(on ? "on" : "off")"

        case "siri":
            b.siriPress()
            return "OK siri"

        // ---- READ SURFACES (one-line JSON) --------------------------------------------------
        //
        // WHY JSON, when every verb above answers in prose: these exist to be READ BY A PROGRAM —
        // an agent driving the bench over this socket instead of through macOS UI automation. Prose
        // replies are for a human reading a repro transcript; a caller that has to regex "OK dark on"
        // is one wording change away from silently misparsing. One command still yields exactly one
        // line, so the framing above is unchanged and `nc | jq` works.
        //
        // These are READ-ONLY and side-effect-free. Anything that changes state stays a named verb.
        case "get":
            switch (t.dropFirst().first ?? "").lowercased() {
            case "session":  return jsonLine(sessionSnapshot())
            case "box":      return jsonLine(boxSnapshot())
            case "av":       return jsonLine(avSnapshot())
            case "profile":  return profileJSON()
            case "aa":       return jsonLine(aaSnapshot())
            case "viewarea": return jsonLine(viewAreaSnapshot())
            case "presets":  return jsonLine(["presets": VehicleProfilePreset.builtIn.map {
                                 ["id": $0.id, "title": $0.title] }])
            // Host location feed (iAP2 LocationInformation): `setting` = the saved "Provide GPS to
            // the phone" setting, `subscribed` = a device 0xFFFA Start is in force, `selectors` =
            // its presence params, `intervals` = the per-sentence interval applied (ms), `sent` =
            // sentences written to CH_IAP_TX, `ok` / `fail` = box iapTxResult verdicts.
            case "gps":      return jsonLine(LocationFeedService.shared.json())
            // VehicleDataProtocol (answered by this app): `streams` = VDP streams the adapter relays,
            // `registered` = iids the phone registered, `car` = values this app provides,
            // `phoneWrites` = last value the phone wrote per iid (Apple names / enumerations, size),
            // `received` / `sent` = messages on the VDP streams, `box` = adapter refusals (DS_ERR),
            // `echo` = largest write confirmation, `handlingMs` = time to queue the replies.
            case "vdp":
                var out = VDPService.shared.json()
                out["vehicle"] = VDPService.shared.vehicleJSON()
                return jsonLine(out)
            // Host iAP2 accessory messages (plan L11 / L09 / L08): `vehicleStatus` = 0xA100 state,
            // `wanted` params, simulated `values`, 0xA101 counters; `powerSource` = 0xAE03 setting and
            // whether the wired link declared it; `nowPlayingSet` = 0x5003 enable state.
            case "veh":
                var out = AccessoryFeedsService.shared.json()
                out.merge(VDPService.shared.vehicleJSON()) { a, _ in a }
                return jsonLine(out)
            default: return "ERR get <session|box|av|profile|aa|viewarea|presets|gps|vdp|veh>"
            }

        // ---- GPS (plan G6 / L10) — the same controller the Vehicle Data window drives ----------
        case "gps":
            let usage = "ERR gps source corelocation|file <path>|fixed <lat>,<lon>[,<speed_mps>,<heading>]|none | gps on|off"
            switch (t.dropFirst().first ?? "").lowercased() {
            case "on", "off":
                let on = t[1].lowercased() == "on"
                VehicleDataController.shared.setFeedEnabled(on)
                var out = LocationFeedService.shared.json()
                out["ok"] = true
                if on && !(out["setting"] as? Bool ?? false) {
                    out["note"] = "feed enabled; nothing is sent until 'Provide GPS to the phone' is saved on"
                }
                return jsonLine(out)
            case "source":
                // The remainder of the LINE, not token 3: a file path may contain spaces.
                guard let r = line.range(of: "source", options: .caseInsensitive) else { return usage }
                let spec = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                guard !spec.isEmpty else { return usage }
                if let why = VehicleDataController.shared.selectSource(spec) {
                    return jsonLine(["ok": false, "reason": why])
                }
                var out = LocationFeedService.shared.json()
                out["ok"] = true
                return jsonLine(out)
            default:
                return usage
            }

        // ---- Vehicle status / seek (plan L11 / L08) — simulated values, not the pushed YAML ----
        case "veh":
            let usage = "ERR veh set <field> <value|none> | veh seek <ms> | veh cluster next [zone1|zone2] | veh notify <title>|<text>|<symbol> | veh notify close | veh demo on|off"
            switch (t.dropFirst().first ?? "").lowercased() {
            case "set":
                guard t.count >= 4 else { return usage }
                // The *ParameterJSON and radio.* fields take the remainder of the LINE (JSON and
                // station names contain spaces).
                var value = String(t[3])
                let group = t[2].lowercased()
                if t[2].hasSuffix("ParameterJSON") || group.hasPrefix("radio."), let r = line.range(of: String(t[2])) {
                    value = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                }
                // Climate / radio / cluster (VehicleDataProtocol add-ons): held by VDPService.
                if group.hasPrefix("climate.") || group.hasPrefix("radio.") || group.hasPrefix("cluster.") {
                    if let why = VDPService.shared.vehicleSet(field: String(t[2]), value: value) {
                        return jsonLine(["ok": false, "reason": why])
                    }
                    var out = VDPService.shared.vehicleJSON()
                    out["ok"] = true
                    return jsonLine(out)
                }
                if let why = AccessoryFeedsService.shared.set(field: String(t[2]), value: value) {
                    return jsonLine(["ok": false, "reason": why])
                }
                var out = AccessoryFeedsService.shared.json()
                out["ok"] = true
                return jsonLine(out)
            case "demo":
                // `veh demo on|off`: demo drive on the cluster gauges (`DriveSimulator.demo`).
                guard t.count >= 3, ["on", "off"].contains(t[2].lowercased()) else { return usage }
                VDPService.shared.setDemoDrive(t[2].lowercased() == "on")
                var out = VDPService.shared.gaugesJSON()
                out["ok"] = true
                if !VDPService.shared.enabledAccessories.contains(where: { ["vehicleMotion", "driveState", "engine"].contains($0) }) {
                    out["note"] = "no gauge accessory enabled: set ultraprobe.accessory.vehicleMotion|driveState|engine on, save"
                }
                return jsonLine(out)
            case "cluster":
                // `veh cluster next [zone1|zone2]`: next preset url in the zone.
                guard t.count >= 3, t[2].lowercased() == "next" else { return usage }
                var zone = VDPCatalog.clusterCycleZone
                if t.count >= 4 {
                    guard let z = VDPCatalog.clusterZone(named: String(t[3])) else { return usage }
                    zone = z
                }
                if let why = VDPService.shared.clusterNext(zone: zone) { return jsonLine(["ok": false, "reason": why]) }
                var out = VDPService.shared.clusterJSON()
                out["ok"] = true
                return jsonLine(out)
            case "notify":
                // `veh notify <title>|<text>|<symbol>` (remainder of the line) or `veh notify close`.
                guard let r = line.range(of: String(t[1])) else { return usage }
                let spec = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                let why: String?
                if spec.lowercased() == "close" {
                    why = VDPService.shared.closeNotice()
                } else {
                    let p = spec.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                    why = VDPService.shared.notify(title: p[0], text: p.count > 1 ? p[1] : "", symbol: p.count > 2 ? p[2] : "")
                }
                if let why { return jsonLine(["ok": false, "reason": why]) }
                var out = VDPService.shared.clusterJSON()
                out["ok"] = true
                return jsonLine(out)
            case "seek":
                guard t.count >= 3, let ms = Int(t[2]), ms >= 0 else { return usage }
                let sent = AccessoryFeedsService.shared.seek(elapsedMs: ms)
                var out = AccessoryFeedsService.shared.json()
                out["ok"] = sent
                if !sent { out["reason"] = "seek not enabled (setting, 0x5003 declared on this link, PlaybackSetElapsedTimeAvailable)" }
                return jsonLine(out)
            default:
                return usage
            }

        // ---- WRITE SURFACES -------------------------------------------------------------------
        //
        // Deliberately NOT a generic key/value writer over the whole model: `set` takes an explicit
        // allowlist. A door that can write any field is a door that can push a config the emitter
        // has never seen, and the pushed YAML is the one artefact in this app that must stay
        // byte-predictable. Everything here mutates the SAME `VehicleConfigModel` the UI edits, so
        // the dirty/Save semantics a human sees are the ones a caller gets.
        case "preset":
            guard let id = t.dropFirst().first else { return "ERR preset <id> — 'get presets' lists them" }
            guard let preset = VehicleProfilePreset.named(id) else { return "ERR no preset '\(id)'" }
            VehicleConfigModel.shared.apply(preset: preset)
            return jsonLine(["ok": true, "applied": id, "dirty": true,
                             "note": "not pushed until 'save'"])

        case "set":
            let key = t.dropFirst().first ?? ""
            // `set vdp <iid> <value>` is live vehicle data, not a profile field: it goes to the
            // VDP service (sent at once when the phone registered the iid), never into the pushed YAML.
            if key.lowercased() == "vdp" { return VDPService.shared.setCommand(line: line, tokens: t) }
            // App setting (not in the pushed YAML), applied at the next window-activating click.
            if key.lowercased() == "focusclick" {
                guard let v = t.dropFirst(2).first, let on = FocusClickPolicy.parse(v) else { return "ERR set focusclick on|off" }
                FocusClickPolicy.set(on, .standard)
                return jsonLine(["ok": true, "set": "focusclick", "stored": FocusClickPolicy.passes(.standard),
                                 "note": "app setting; applies at once, not pushed to the box"])
            }
            let val = t.dropFirst(2).first ?? ""
            guard !key.isEmpty, !val.isEmpty else { return "ERR set <key> <value>" }
            return applySet(key: key, value: val)

        case "save":
            let m = VehicleConfigModel.shared
            let wasDirty = m.dirty
            // Non-interactive: a refused save answers with `reason` instead of a modal alert,
            // which would block this socket (and the main thread) until someone clicks it.
            let ok = m.save(interactive: false)
            if !ok, let reason = m.lastSaveRefusal {
                return jsonLine(["ok": false, "reason": reason, "wasDirty": wasDirty])
            }
            // `clamped` names every value Save stored differently from what was set — the same
            // lines the Vehicle tab shows under the field. Empty = the model holds what was asked.
            return jsonLine(["ok": ok, "wasDirty": wasDirty, "clamped": m.clampNotes,
                             "panel": ["width": m.mainWidth, "height": m.mainHeight],
                             "note": ok ? (m.clampNotes.isEmpty ? "committed; pushed at the next SUBSCRIBE"
                                                                : "committed WITH CLAMPS (see clamped); pushed at the next SUBSCRIBE")
                                        : "save refused (see the app log)"])

        // `uisync layout|palette|appearance <value>`: live REQUEST_LAYOUT on the open uiSync stream
        // (not saved; `set ultraprobe.uisync.*` + `save` stores the setting).
        case "uisync":
            let what = t.count > 1 ? t[1].lowercased() : ""
            let v = t.count > 2 ? t[2] : ""
            guard !v.isEmpty, ["layout", "palette", "appearance"].contains(what) else {
                return "ERR uisync layout <id|name> | uisync palette <id> | uisync appearance auto|light|dark"
            }
            let s = UISyncService.shared
            let why: String?
            switch what {
            case "layout": why = s.live(layout: v)
            case "palette": why = s.live(palette: v)
            default: why = s.live(appearance: v.lowercased())
            }
            if let why { return jsonLine(["ok": false, "reason": why]) }
            var out = s.snapshot
            out["ok"] = true
            return jsonLine(out)

        // ---- VIEW AREA (2026-09-07) — arm a rect through the model, or command a transition ------
        case "viewarea":
            return viewAreaCommand(t)

        // ---- CLUSTER — the Controls window's cluster content selection / zoom, and a cluster IDR ----
        //   cluster none|map|card|app   cluster zoomin|zoomout   cluster keyframe
        case "cluster":
            let b = ControlsBridge.shared
            let arg = t.count > 1 ? t[1].lowercased() : ""
            switch arg {
            case "none": b.setClusterContent(.none)
            case "map": b.setClusterContent(.map)
            case "card": b.setClusterContent(.instructionCard)
            case "app": b.setClusterContent(.navigationApp)
            case "zoomin", "zoomout":
                guard let c = b.client else { return "ERR no session" }
                c.sendCommand(arg == "zoomin" ? OCBM.cmdNavZoomIn : OCBM.cmdNavZoomOut)
            case "keyframe":
                guard let c = b.client else { return "ERR no session" }
                c.requestAltKeyframe()
            default:
                return "ERR cluster none|map|card|app|zoomin|zoomout|keyframe"
            }
            return jsonLine(["ok": true, "cluster": arg, "note": "accepted for send; see get session → ultraPresentation"])

        // `shot` is intercepted in `serve` before the main-queue hop; this arm only exists so a
        // caller that reaches dispatch with it (there is none) gets a real answer, not "unknown".
        case "shot":
            return shot(line)

        default:
            return "ERR unknown command — try 'help'"
        }
    }
}
