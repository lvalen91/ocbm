// Phase 3 tests (Android Auto fault fixes): version admission, audio/video focus mapping, ByeBye
// policy, re-entry after a phone exit, mic gate, input timestamps, ping schedule, seed-keyframe gate,
// margin probe and crop-anchor math.
// Entry point: `runPhase3Tests()`, called from tests/main.swift.

import Foundation

private func versionBody(_ major: UInt16, _ minor: UInt16, _ status: UInt16) -> Data {
    Data([UInt8(major >> 8), UInt8(major & 0xff), UInt8(minor >> 8), UInt8(minor & 0xff),
          UInt8(status >> 8), UInt8(status & 0xff)])
}

private func isAbort(_ o: AAVersionCheck.Outcome) -> Bool { if case .abort = o { return true }; return false }

func runPhase3Tests() {

    section("L14 — PlayoutReporter (host playout position for /feedback)")
    do {
        check(OCBM.inputPlayout == 0x09, "inputPlayout is CH_INPUT sub-type 0x09 (ocbm-proto INPUT_PLAYOUT)")
        let p = PlayoutReporter.payload(scid: 0x1122_3344_5566_7788, sampleTime: 0xDEAD_BEEF)
        check(p == [0x09, 0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 0xEF, 0xBE, 0xAD, 0xDE],
              "payload = [0x09][scid u64 LE][sampleTime u32 LE] (receiver::playout::decode_input_playout)")
        // 480 frames fed at ts 48000; 0.5 s queued + 0.01 s output latency at 48 kHz = 24480 behind.
        let f = PlayoutReporter.Fed(rtpTs: 48_000, frames: 480, rate: 48_000)
        check(PlayoutReporter.sampleTime(f, queuedSeconds: 0.5, outputLatency: 0.01) == 24_000,
              "sampleTime = ts + frames - (queued + latency) * rate")
        let w = PlayoutReporter.Fed(rtpTs: 100, frames: 0, rate: 48_000)
        check(PlayoutReporter.sampleTime(w, queuedSeconds: 0.01, outputLatency: 0) == UInt32.max - 379,
              "wraps like an RTP timestamp")
        var r = PlayoutReporter()
        check(r.report(scid: 1, queuedSeconds: 0, outputLatency: 0, nowNs: 0) == nil, "nothing fed: no report")
        r.noteFed(scid: 1, rtpTs: 1000, frames: 100, rate: 16_000)
        check(r.report(scid: 1, queuedSeconds: 0, outputLatency: 0, nowNs: 5_000_000_000)?.suffix(4) == [0x4C, 0x04, 0, 0],
              "first report is due at once (1100 LE)")
        check(r.report(scid: 1, queuedSeconds: 0, outputLatency: 0, nowNs: 5_500_000_000) == nil, "rate-limited to 1/s")
        check(r.report(scid: 1, queuedSeconds: 0, outputLatency: 0, nowNs: 6_000_000_000) != nil, "due again after 1 s")
        r.forget(scid: 1)
        check(r.report(scid: 1, queuedSeconds: 0, outputLatency: 0, nowNs: 9_000_000_000) == nil, "forgotten stream")
    }

    section("RTSP FLUSH forward — flushAudio from the box + RTPFlushGate")
    do {
        func viaPlist(_ d: [String: Any]) -> [String: Any] {
            let data = try! PropertyListSerialization.data(fromPropertyList: d, format: .binary, options: 0)
            return (try! PropertyListSerialization.propertyList(from: data, format: nil)) as! [String: Any]
        }
        // The shape receiver::playout::flush_command_plist emits.
        let bare = viaPlist(["type": "flushAudio", "params": ["source": "rtspFlush"]])
        check(PhoneAudioCommand.parse(bare) == .flush, "box-forwarded FLUSH drives the existing flushAudio handling")
        check(RTPFlushGate.flushPoint(bare) == nil, "no range: no gate")
        let hdr = viaPlist(["type": "flushAudio", "params": ["source": "rtspFlush", "rtpInfo": "seq=10;rtptime=4800",
                                                              "rtpInfoSeq": 10, "rtpInfoRtptime": 4800]])
        check(RTPFlushGate.flushPoint(hdr) == 4800, "RTP-Info rtptime is the flush point")
        let body = viaPlist(["type": "flushAudio", "params": ["source": "rtspFlush", "flushUntilTS": 9600, "rtpInfoRtptime": 1]])
        check(RTPFlushGate.flushPoint(body) == 9600, "flushUntilTS wins over RTP-Info")
        check(RTPFlushGate.flushPoint(viaPlist(["type": "duckAudio", "params": ["flushUntilTS": 1]])) == nil, "other commands: none")

        var g = RTPFlushGate()
        check(!g.shouldDrop(rtpTs: 1), "unarmed gate drops nothing")
        g.arm(untilTS: 4800)
        check(g.shouldDrop(rtpTs: 4000) && g.shouldDrop(rtpTs: 4799), "packets before the flush point are dropped")
        check(!g.shouldDrop(rtpTs: 4800) && g.untilTS == nil, "the first packet at the point passes and disarms")
        check(!g.shouldDrop(rtpTs: 100), "disarmed: later packets pass")
        g.arm(untilTS: 100)
        check(g.shouldDrop(rtpTs: UInt32.max - 10), "serial arithmetic across the 2^32 wrap")
        check(!g.shouldDrop(rtpTs: 200), "after the point (wrapped) passes")
    }

    section("P-16 — iAP2 EndCall")
    do {
        check(OCBM.iapEndCall == 0x415C, "EndCall id 0x415C (iap2-core spec::MSG_END_CALL)")
    }

    section("AA F-06 — VERSION_RESPONSE admission")
    do {
        check(AAVersionCheck.evaluate(body: versionBody(6, 2, 0), requestedMajor: 6)
                == .proceed(major: 6, minor: 2, mediaAcks: false), "6.2 status 0 for a 6.x request proceeds, no media acks (D12)")
        check(AAVersionCheck.evaluate(body: versionBody(1, 7, 0), requestedMajor: 1)
                == .proceed(major: 1, minor: 7, mediaAcks: true), "1.7 for a 1.x request proceeds with media acks")
        check(isAbort(AAVersionCheck.evaluate(body: Data([0, 6, 0, 1]), requestedMajor: 6)), "4-byte body aborts")
        check(isAbort(AAVersionCheck.evaluate(body: Data(), requestedMajor: 6)), "empty body aborts")
        check(isAbort(AAVersionCheck.evaluate(body: versionBody(1, 7, 0), requestedMajor: 6)), "major 1 for a 6.x request aborts")
        check(isAbort(AAVersionCheck.evaluate(body: versionBody(6, 1, 0xFFFF), requestedMajor: 6)), "status 0xFFFF aborts")
        check(AAVersionCheck.evaluate(body: versionBody(7, 0, 0), requestedMajor: 6)
                == .proceed(major: 7, minor: 0, mediaAcks: false), "a higher major proceeds")
        // A Data slice with a non-zero startIndex must parse the same.
        let padded = Data([9, 9]) + versionBody(6, 2, 0)
        check(AAVersionCheck.evaluate(body: padded.dropFirst(2), requestedMajor: 6)
                == .proceed(major: 6, minor: 2, mediaAcks: false), "slice with non-zero startIndex parses")
    }

    section("AA F-05 — audio focus mapping")
    do {
        check(AAAudioFocus.state(forRequest: 1) == AAAudioFocus.stateGain, "GAIN -> GAIN")
        check(AAAudioFocus.state(forRequest: 2) == AAAudioFocus.stateGainTransient, "GAIN_TRANSIENT -> GAIN_TRANSIENT")
        check(AAAudioFocus.state(forRequest: 3) == AAAudioFocus.stateGainTransientGuidanceOnly,
              "GAIN_TRANSIENT_MAY_DUCK -> GAIN_TRANSIENT_GUIDANCE_ONLY")
        check(AAAudioFocus.state(forRequest: 4) == AAAudioFocus.stateLoss, "RELEASE -> LOSS")
        check(AAAudioFocus.state(forRequest: nil) == AAAudioFocus.stateGain, "missing type keeps GAIN")
        check(AAAudioFocus.state(forRequest: 9) == AAAudioFocus.stateGain, "unknown type keeps GAIN")
        check(AAAudioFocus.state(forRequest: 2, legacy: true) == AAAudioFocus.stateGain, "legacy: transient -> GAIN")
        check(AAAudioFocus.state(forRequest: 4, legacy: true) == AAAudioFocus.stateLoss, "legacy: RELEASE -> LOSS")
        check(AAAudioFocus.stateGain == AAWire.audioFocusStateGain && AAAudioFocus.stateLoss == AAWire.audioFocusStateLoss
                && AAAudioFocus.requestRelease == AAWire.audioFocusTypeRelease, "repo-source constants agree with AAWire")
        check(AAAudioFocus.requestName(3) == "GAIN_TRANSIENT_MAY_DUCK" && AAAudioFocus.requestName(nil) == "MISSING", "request names")
    }

    section("AA F-04 — video focus decision (D11)")
    do {
        let native = AAVideoFocus.decide(requestedMode: 2)
        check(native.reply == AAVideoFocus.modeNative && native.surface == .hide, "NATIVE -> reply NATIVE, hide surface")
        let proj = AAVideoFocus.decide(requestedMode: 1)
        check(proj.reply == AAVideoFocus.modeProjected && proj.surface == .show, "PROJECTED -> reply PROJECTED, show")
        check(AAVideoFocus.decide(requestedMode: nil).reply == AAVideoFocus.modeProjected, "missing mode keeps PROJECTED")
        check(AAVideoFocus.decide(requestedMode: 3).reply == AAVideoFocus.modeProjected, "NATIVE_TRANSIENT keeps PROJECTED")
        check(AAVideoFocus.decide(requestedMode: 4).surface == .show, "PROJECTED_NO_INPUT_FOCUS keeps the surface")
        // Wire: request {1: disp, 2: mode, 3: reason} parses; reply is {1: mode, 2: unsolicited=false}.
        var req = Data(); AAWire.putVarintField(&req, 1, 0); AAWire.putVarintField(&req, 2, 2); AAWire.putVarintField(&req, 3, 1)
        let d = AAVideoFocus.decide(requestedMode: AAWire.getFieldVarint(req, AAVideoFocus.requestModeField))
        let reply = AAWire.videoFocus(d.reply, unsolicited: false)
        check(AAWire.getFieldVarint(reply, 1) == 2 && AAWire.getFieldVarint(reply, 2) == 0, "NATIVE reply bytes: mode 2, unsolicited false")
        check(AAVideoFocus.modeProjected == AAWire.videoFocusModeProjected, "PROJECTED constant agrees with AAWire")
    }

    section("AA F-30 — ByeBye policy")
    do {
        for c in [AAEndCause.appQuit, .boxModeChange, .boxReboot, .androidAutoDisabled, .userAction, .superseded] {
            check(AAByePolicy.shouldSend(cause: c, tlsReady: true, alreadySent: false, loopEnded: false), "\(c.rawValue): ByeBye sent")
        }
        for c in [AAEndCause.decryptFailure, .transportClosed, .remoteByebye, .handshakeFailure] {
            check(!AAByePolicy.shouldSend(cause: c, tlsReady: true, alreadySent: false, loopEnded: false), "\(c.rawValue): no ByeBye")
        }
        check(!AAByePolicy.shouldSend(cause: .boxReboot, tlsReady: false, alreadySent: false, loopEnded: false), "no ByeBye before TLS")
        check(!AAByePolicy.shouldSend(cause: .boxReboot, tlsReady: true, alreadySent: true, loopEnded: false), "no second ByeBye")
        check(!AAByePolicy.shouldSend(cause: .boxModeChange, tlsReady: true, alreadySent: false, loopEnded: true),
              "no ByeBye into a session whose loop ended (decrypt failure, then stop)")
        check(AAByePolicy.shouldWaitForResponse(sent: true, loopRunning: true), "wait when sent and a reader runs")
        check(!AAByePolicy.shouldWaitForResponse(sent: true, loopRunning: false), "no wait without a reader")
        check(!AAByePolicy.shouldWaitForResponse(sent: false, loopRunning: true), "no wait when the send failed")
        check(AAByePolicy.responseWait == 0.5, "bounded wait is 500 ms")
        let b = AAWire.byebyeRequest()
        check(AAWire.getFieldVarint(b, 1) == 1, "ByeByeRequest reason = USER_SELECTION(1)")
    }

    section("AA F-31 — re-entry after a phone ByeBye")
    do {
        var p = AAReentryPolicy(quietSeconds: 45)
        check(p.aaAnnounced(now: 0), "first announce opens the stream")
        check(p.sessionEnded(cause: .transportClosed, now: 10) == .restartWithBackoff, "transport loss restarts")
        check(p.sessionEnded(cause: .decryptFailure, now: 11) == .restartWithBackoff, "decrypt failure restarts")
        check(p.allowsAutoRestart, "no hold after a transport loss")
        check(p.sessionEnded(cause: .remoteByebye, now: 100) == .stayIdle, "phone ByeBye: stay idle")
        check(p.held && !p.allowsAutoRestart, "hold set, auto restart refused")
        check(!p.aaAnnounced(now: 104), "bridge re-announce 4 s later is ignored")
        check(!p.aaAnnounced(now: 140), "a repeat within the quiet window is ignored (window restarts at 104)")
        check(p.aaAnnounced(now: 186), "an announce after 45 s without AA activity is a new session")
        check(!p.held, "hold cleared by the new session")

        var u = AAReentryPolicy()
        _ = u.sessionEnded(cause: .remoteByebye, now: 0)
        u.userRequestedReturn()
        check(u.allowsAutoRestart && u.aaAnnounced(now: 1), "user return lifts the hold")
        var c = AAReentryPolicy()
        _ = c.sessionEnded(cause: .remoteByebye, now: 0)
        c.carPlayModeSeen()
        check(c.aaAnnounced(now: 2), "a CarPlay mode in between lifts the hold")
        var l = AAReentryPolicy()
        _ = l.sessionEnded(cause: .remoteByebye, now: 0)
        l.linkReset()
        check(!l.held, "a new OCBM link lifts the hold")
        var s = AAReentryPolicy()
        check(s.sessionEnded(cause: .boxModeChange, now: 0) == .stayIdle && !s.held, "local end: idle, no hold")
    }

    section("AA F-33 — mic gate")
    do {
        let g = AAMicGate()
        var starts = 0
        check(g.startIfLive { starts += 1 } && starts == 1, "live owner: mic start runs")
        g.revoke()
        check(!g.startIfLive { starts += 1 } && starts == 1, "after revoke: mic start does not run")
        check(!g.isLive, "gate reports revoked")
    }

    section("AA F-03 — input events carry their own timestamps")
    do {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let down = AAInputEvent.touch(x: 10, y: 20, action: AAWire.inputActionDown,
                                      timestamp: AAInputEvent.touchTimestamp(sessionStart: t0, now: t0.addingTimeInterval(1.000)))
        let move = AAInputEvent.touch(x: 11, y: 21, action: AAWire.inputActionMoved,
                                      timestamp: AAInputEvent.touchTimestamp(sessionStart: t0, now: t0.addingTimeInterval(1.017)))
        let up = AAInputEvent.touch(x: 12, y: 22, action: AAWire.inputActionUp,
                                    timestamp: AAInputEvent.touchTimestamp(sessionStart: t0, now: t0.addingTimeInterval(1.120)))
        let ts = [down, move, up].map { AAWire.getFieldVarint($0.body(), 1) ?? 0 }
        check(ts[0] < ts[1] && ts[1] < ts[2], "down/move/up bodies carry three increasing timestamps")
        check(abs(Double(ts[1]) - Double(ts[0]) - 17_000_000) < 1000, "move is 17 ms after down on the wire (ns)")
        check(down.body() == AAWire.inputReportTouch(timestamp: down.timestamp, x: 10, y: 20, action: AAWire.inputActionDown),
              "touch body is AAWire.inputReportTouch with the enqueue timestamp")
        check(down.isTouchDown && !move.isTouchDown && !up.isTouchDown, "only DOWN is latency-logged")
        let kd = AAInputEvent.key(code: 0x55, down: true, timestamp: AAInputEvent.keyTimestamp(now: t0))
        let ku = AAInputEvent.key(code: 0x55, down: false, timestamp: AAInputEvent.keyTimestamp(now: t0.addingTimeInterval(0.09)))
        let kts = [kd, ku].map { AAWire.getFieldVarint($0.body(), 1) ?? 0 }
        check(kts[1] - kts[0] == 90_000, "key up is 90 ms after key down on the wire (µs since epoch)")
        check(kts[0] == 1_800_000_000_000_000, "key timestamp is microseconds since the epoch")
        check(!kd.isTouchDown, "a key is not a touch DOWN")
        let sc = AAInputEvent.scroll(delta: -1, timestamp: 5)
        check(sc.body() == AAWire.inputReportScroll(timestamp: 5, delta: -1), "scroll body")
    }

    section("AA F-03 — head-unit ping schedule")
    do {
        var p = AAPingSchedule(interval: 2, start: 100)
        check(!p.poll(now: 100.5) && !p.poll(now: 101.99), "no ping before the first interval")
        check(p.poll(now: 102.0), "ping at start + interval")
        check(!p.poll(now: 102.4), "one ping per interval")
        check(p.poll(now: 104.1), "second ping one interval later")
        check(!p.poll(now: 105.9) && p.poll(now: 106.0), "a late poll does not shift the schedule (third at 106.0)")
        check(p.poll(now: 115.0) && !p.poll(now: 115.5), "several missed intervals send one ping")
        check(p.poll(now: 116.0), "schedule stays on the 2 s grid after a gap")
        p.noteSent(timestamp: 7, now: 200)
        check(p.sent == 1 && p.unanswered == 1, "sent ping tracked")
        check(p.noteResponse(timestamp: 8, now: 200.1) == nil, "a response with another timestamp matches nothing")
        let rtt = p.noteResponse(timestamp: 7, now: 200.025)
        check(rtt != nil && abs(rtt! - 0.025) < 1e-9 && p.answered == 1 && p.unanswered == 0, "round trip measured from the echo")
        var off = AAPingSchedule(interval: 0, start: 0)
        check(!off.poll(now: 1000) && !off.enabled, "interval 0 disables the ping")
        check(AAPingSchedule.defaultInterval == 2, "default interval 2 s")
        var many = AAPingSchedule(interval: 2, start: 0)
        for i in 0..<40 { many.noteSent(timestamp: UInt64(i), now: Double(i)) }
        check(many.unanswered <= 16, "outstanding pings are bounded")
        let body = AAWire.pingRequest(123)
        check(AAWire.getFieldVarint(body, 1) == 123, "PingRequest carries the timestamp in field 1")
    }

    section("AA P-02 — seed keyframe gate")
    do {
        var g = AASeedKeyframeGate()
        check(g.keyframe(bytes: 3295, hevc: false, now: 0) == .hold(bytes: 3295, limit: 8192), "H.264 first IDR 3295 B is held (<= 8 KB)")
        check(g.holding, "gate holding")
        check(g.poll(now: 1) == .none, "no timeout yet")
        check(g.keyframe(bytes: 40_000, hevc: false, now: 2) == .release("next IDR (40000 B)"), "the next IDR releases")
        check(!g.holding && g.keyframe(bytes: 100, hevc: false, now: 4) == .none, "later small IDRs are not held")

        var big = AASeedKeyframeGate()
        check(big.keyframe(bytes: 8193, hevc: false, now: 0) == .none && !big.holding, "H.264 first IDR above 8 KB is displayed")
        var h = AASeedKeyframeGate()
        check(h.keyframe(bytes: 2048, hevc: true, now: 0) == .hold(bytes: 2048, limit: 2048), "H.265 first IDR of 2 KB is held")
        var h2 = AASeedKeyframeGate()
        check(h2.keyframe(bytes: 2049, hevc: true, now: 0) == .none, "H.265 first IDR above 2 KB is displayed")

        var t = AASeedKeyframeGate(holdSeconds: 3)
        _ = t.keyframe(bytes: 500, hevc: true, now: 10)
        check(t.poll(now: 12.9) == .none, "held inside the timeout")
        check(t.poll(now: 13.0) == .release("no second IDR within 3 s") && !t.holding, "timeout releases the hold")

        var off = AASeedKeyframeGate(enabled: false)
        check(off.keyframe(bytes: 100, hevc: false, now: 0) == .none, "disabled gate never holds")

        var r = AASeedKeyframeGate()
        _ = r.keyframe(bytes: 100, hevc: false, now: 0)
        check(r.reset() == .release("video session reset"), "a video session reset releases an open hold")
        check(r.keyframe(bytes: 100, hevc: false, now: 5) == .hold(bytes: 100, limit: 8192), "the next session's first IDR is gated again")
        check(r.reset() != .none && r.reset() == .none, "reset without a hold is a no-op")
    }

    section("AA P-04 — margin probe")
    do {
        // 2560x1440 codec, visible 2560x1024, height margin 416 (208 + 208 centred; 416 at the bottom top-aligned).
        func rows(_ f: (Int) -> Double) -> [Double] { (0..<1440).map(f) }
        let centred = rows { $0 >= 208 && $0 < 1232 ? 90 : 2 }
        let top = rows { $0 < 1024 ? 90 : 2 }
        let black = rows { _ in 1 }
        let green = rows { _ in 150 }
        let c = AAMarginProbe.classifyAxis(line: centred, visible: 1024)
        check(c.verdict == .center && c.leading < 20 && c.trailing < 20 && c.inner > 20, "centred frame: top and bottom bands dark")
        let t = AAMarginProbe.classifyAxis(line: top, visible: 1024)
        check(t.verdict == .top && t.leading > 20 && t.inner < 20 && t.trailing < 20, "top-aligned frame: 416 dark rows at the bottom")
        check(AAMarginProbe.classifyAxis(line: black, visible: 1024).verdict == .unknown, "all-black frame is inconclusive")
        check(AAMarginProbe.classifyAxis(line: green, visible: 1024).verdict == .unknown, "uniform bright frame is inconclusive")
        check(AAMarginProbe.classifyAxis(line: rows { _ in 90 }, visible: 1440).verdict == .none, "no margin on the axis: none")

        let cols = [Double](repeating: 90, count: 2560)
        let rc = AAMarginProbe.classify(rows: centred, cols: cols, visibleW: 2560, visibleH: 1024)
        check(rc.conclusive && rc.placement == .centered, "centred result is conclusive, placement centred")
        let rt = AAMarginProbe.classify(rows: top, cols: cols, visibleW: 2560, visibleH: 1024)
        check(rt.conclusive && rt.placement == AACropPlacement(topAnchored: true, leftAnchored: false), "top result -> top-anchored crop")
        let rb = AAMarginProbe.classify(rows: black, cols: cols, visibleW: 2560, visibleH: 1024)
        check(!rb.conclusive, "black frame is not conclusive")

        check(AAMarginProbe.placement(option: .center, probe: rt) == .centered, "option center ignores a top detection")
        check(AAMarginProbe.placement(option: .top, probe: nil) == AACropPlacement(topAnchored: true, leftAnchored: true), "option top anchors top-left")
        check(AAMarginProbe.placement(option: .auto, probe: nil) == .centered, "auto before the probe is centred")
        check(AAMarginProbe.placement(option: .auto, probe: rt).topAnchored, "auto follows a top detection")
        check(AAMarginProbe.placement(option: .auto, probe: rc) == .centered, "auto stays centred on a centred detection")
        let line = AAMarginProbe.logLine(codecW: 2560, codecH: 1440, visibleW: 2560, visibleH: 1024, r: rt,
                                         option: .auto, applied: rt.placement)
        check(line.hasPrefix("AA margin probe codec=2560x1440 margins=0x416 luma top=90.0 bottom=2.0")
                && line.hasSuffix("-> vertical=top horizontal=none option=auto crop=top"), "probe log line: \(line)")
        check(AAMarginAnchor(rawValue: "auto") == .auto && AAMarginAnchor.allCases.count == 3, "option vocabulary center|top|auto")
        check(AndroidAutoExtensions().marginAnchor == .auto, "profile default marginAnchor = auto")
    }

    section("AA P-04 — crop-anchor math")
    do {
        // View 1200x480 showing visible 2560x1024 of codec 2560x1440.
        let c = AACropMath.layerFrame(boundsW: 1200, boundsH: 480, codecW: 2560, codecH: 1440,
                                      visibleW: 2560, visibleH: 1024, placement: .centered)
        check(c.w == 1200 && abs(c.h - 675) < 1e-9 && c.x == 0 && abs(c.y + 97.5) < 1e-9, "centred: layer 1200x675, 97.5 pt cropped top and bottom")
        let t = AACropMath.layerFrame(boundsW: 1200, boundsH: 480, codecW: 2560, codecH: 1440,
                                      visibleW: 2560, visibleH: 1024,
                                      placement: AACropPlacement(topAnchored: true, leftAnchored: false))
        check(abs(t.y + 195) < 1e-9 && abs(t.y + t.h - 480) < 1e-9, "top: layer top edge on the view top, 195 pt cropped at the bottom")
        let l = AACropMath.layerFrame(boundsW: 1000, boundsH: 500, codecW: 1920, codecH: 1080,
                                      visibleW: 1600, visibleH: 1080,
                                      placement: AACropPlacement(topAnchored: false, leftAnchored: true))
        check(l.x == 0 && abs(l.w - 1200) < 1e-9 && l.h == 500 && l.y == 0, "left: layer starts at x=0, 200 pt cropped on the right")
        let lc = AACropMath.layerFrame(boundsW: 1000, boundsH: 500, codecW: 1920, codecH: 1080,
                                       visibleW: 1600, visibleH: 1080, placement: .centered)
        check(abs(lc.x + 100) < 1e-9, "horizontal centred: 100 pt cropped each side")
        let z = AACropMath.layerFrame(boundsW: 0, boundsH: 0, codecW: 1, codecH: 1, visibleW: 1, visibleH: 1, placement: .centered)
        check(z.w == 0 && z.h == 0, "empty bounds: no division")
        check(AACropPlacement(topAnchored: true, leftAnchored: true).label == "top+left" && AACropPlacement.centered.label == "center", "placement labels")
    }

    section("AA P-04 — profile option reaches the capability")
    do {
        let cap = AACapability(mainWidth: 2400, mainHeight: 960, maxFPS: 60, name: "T", nightMode: false,
                               marginAnchor: .top, warn: { _ in })
        check(cap.marginAnchor == .top || ProcessInfo.processInfo.environment["AA_MARGIN_ANCHOR"] != nil, "marginAnchor carried by AACapability")
        check(cap.hasMargins && cap.resolution.size.w == 2560 && cap.resolution.size.h == 1440
                && cap.touchSize.w == 2560 && cap.touchSize.h == 1024,
              "2400x960 with margins: tier 2560x1440, visible 2560x1024 (height margin 416)")
    }
}
