// Android Auto session features (plan P-01, P-03, LV-156 multi-touch, A04 cluster sink):
// wire encoders, the pure state machines AASession drives, and ServiceDiscoveryResponse byte
// identity with the new options off.
// Entry point: `runAASessionFeatureTests()`, called from tests/main.swift.
//
// Field-number sources (gearhead 17.5 decompile):
//   TouchEvent `xom`: 1 repeated pointer `xol` {x 1, y 2, id 3}, 2 action_index, 3 action
//     (xom.java:28, xol.java:28); actions 0, 1, 2, 5, 6 (ikb.java:61-67); POINTER_DOWN/UP carry
//     action_index (iob.java:1415-1465).
//   MediaSinkService `xko`: 6 display_id, 7 display_type (xko.java:36; ivc.java:167-176);
//     DisplayType MAIN 0, CLUSTER 1, AUXILIARY 2 (xjc.java:5-7).
// Byte vectors below are this file's own, hand-encoded from those field numbers.

import Foundation

private func hx(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
private func unhex(_ s: String) -> Data {
    var d = Data(); var i = s.startIndex
    while i < s.endIndex { let j = s.index(i, offsetBy: 2); d.append(UInt8(s[i..<j], radix: 16)!); i = j }
    return d
}

func runAASessionFeatureTests() {
    section("AA multi-touch — TouchEvent encoder (xom/xol field numbers)")
    do {
        // Pre-change single-pointer encoder output, hand-encoded: ts 1, x 100, y 200, id 0, index 0, DOWN.
        let single = "08011a0d" + "0a07" + "086410c8011800" + "1000" + "1800"
        check(hx(AAWire.inputReportTouch(timestamp: 1, x: 100, y: 200, action: 0)) == single,
              "single-pointer encoder unchanged (pointer{100,200,0}, index 0, action 0)")
        check(hx(AAWire.inputReportTouch(timestamp: 1, pointers: [AATouchPointer(x: 100, y: 200, id: 0)],
                                         actionIndex: 0, action: 0)) == single,
              "one-pointer frame == single-pointer encoder")
        let two = AAWire.inputReportTouch(timestamp: 1,
                                          pointers: [AATouchPointer(x: 100, y: 200, id: 0), AATouchPointer(x: 300, y: 400, id: 1)],
                                          actionIndex: 1, action: AAWire.inputActionPointerDown)
        check(hx(two) == "08011a17" + "0a07086410c8011800" + "0a0808ac021090031801" + "1001" + "1805",
              "POINTER_DOWN: two repeated pointer_data, action_index 1, action 5")
        check(AAWire.inputActionPointerDown == 5 && AAWire.inputActionPointerUp == 6, "POINTER_DOWN 5 / POINTER_UP 6")
        let ev = AAInputEvent.touchFrame(AATouchFrame(pointers: [AATouchPointer(x: 100, y: 200, id: 0)], actionIndex: 0,
                                                      action: AAWire.inputActionDown), timestamp: 1)
        check(hx(ev.body()) == single && ev.isTouchDown && ev.timestamp == 1, "AAInputEvent.touchFrame body/isTouchDown/timestamp")
    }

    section("AA multi-touch — MotionEvent ordering (AAMultiTouch)")
    do {
        var mt = AAMultiTouch()
        let p0 = AATouchPointer(x: 10, y: 20, id: 0), p1 = AATouchPointer(x: 30, y: 20, id: 1)
        let down = mt.apply([.init(phase: .down, x: 10, y: 20, id: 0), .init(phase: .down, x: 30, y: 20, id: 1)])
        check(down == [AATouchFrame(pointers: [p0], actionIndex: 0, action: AAWire.inputActionDown),
                       AATouchFrame(pointers: [p0, p1], actionIndex: 1, action: AAWire.inputActionPointerDown)],
              "pair down -> DOWN [p0], POINTER_DOWN [p0,p1] index 1")
        let move = mt.apply([.init(phase: .move, x: 12, y: 25, id: 0), .init(phase: .move, x: 32, y: 25, id: 1)])
        check(move == [AATouchFrame(pointers: [AATouchPointer(x: 12, y: 25, id: 0), AATouchPointer(x: 32, y: 25, id: 1)],
                                    actionIndex: 0, action: AAWire.inputActionMoved)],
              "pair move -> one MOVED with both pointers")
        let up = mt.apply([.init(phase: .up, x: 12, y: 25, id: 0), .init(phase: .up, x: 32, y: 25, id: 1)])
        check(up == [AATouchFrame(pointers: [AATouchPointer(x: 12, y: 25, id: 0), AATouchPointer(x: 32, y: 25, id: 1)],
                                  actionIndex: 0, action: AAWire.inputActionPointerUp),
                     AATouchFrame(pointers: [AATouchPointer(x: 32, y: 25, id: 1)], actionIndex: 0, action: AAWire.inputActionUp)],
              "pair up -> POINTER_UP [p0,p1] index 0, UP [p1]")
        check(mt.active.isEmpty, "no pointer active after the gesture")
        check(mt.apply([.init(phase: .move, x: 1, y: 1, id: 0)]).isEmpty && mt.apply([.init(phase: .up, x: 1, y: 1, id: 1)]).isEmpty,
              "move/up for a pointer that is not down is dropped")
        _ = mt.apply([.init(phase: .down, x: 5, y: 5, id: 1), .init(phase: .down, x: 1, y: 1, id: 0)])
        check(mt.active.map(\.id) == [0, 1], "pointers ordered by id")
        check(mt.apply([.init(phase: .down, x: 9, y: 9, id: 0)]).isEmpty, "down for an active pointer is dropped")
        let rel = mt.releaseAll()
        check(rel.map(\.action) == [AAWire.inputActionPointerUp, AAWire.inputActionUp] && mt.active.isEmpty,
              "releaseAll -> POINTER_UP then UP")
    }

    section("AA P-01 — CODEC_CONFIG content and parameter-set tracking")
    do {
        let sc = "00000001"
        let sps = "6742c01e", pps = "68ce3c80", idr = "65888400", pslice = "419a2000"
        let cfg = AACodecConfigContent.classify(unhex(sc + sps + sc + pps), hevc: false)
        check(cfg.parameterSets == [unhex(sps), unhex(pps)] && !cfg.hasSlices && !cfg.hasKeyframe,
              "H.264 SPS+PPS only: sets, no slice data")
        let withIDR = AACodecConfigContent.classify(unhex(sc + sps + sc + pps + sc + idr), hevc: false)
        check(withIDR.parameterSets != nil && withIDR.hasSlices && withIDR.hasKeyframe, "H.264 SPS+PPS+IDR: slices and keyframe")
        let p = AACodecConfigContent.classify(unhex(sc + pslice), hevc: false)
        check(p.parameterSets == nil && p.hasSlices && !p.hasKeyframe, "P slice alone: no sets, slice, not a keyframe")
        let vps = "40010c01", hsps = "42010101", hpps = "4401c172", hidr = "26018af0"
        let h = AACodecConfigContent.classify(unhex(sc + vps + sc + hsps + sc + hpps + sc + hidr), hevc: true)
        check(h.parameterSets == [unhex(vps), unhex(hsps), unhex(hpps)] && h.hasSlices && h.hasKeyframe,
              "HEVC VPS+SPS+PPS+IDR_W_RADL: three sets, keyframe")
        check(AACodecConfigContent.classify(unhex(sc + sps), hevc: false).parameterSets == nil, "SPS without PPS: no set")

        var t = AACodecConfigTracker()
        check(t.note([unhex(sps), unhex(pps)]) == .first, "first config of an encoder lifetime")
        check(t.note([unhex(sps), unhex(pps)]) == .unchanged, "byte-identical resend")
        check(t.note([unhex("6742c028"), unhex(pps)]) == .changed && t.changes == 1, "new SPS mid-stream -> changed")
        t.reset()
        check(t.note([unhex(sps), unhex(pps)]) == .first, "reset at MEDIA_START/STOP -> next config is first")
    }

    section("AA P-03 — link watchdog stages")
    do {
        var w = AALinkWatchdog(staleAfter: 3, pingLostAfter: 8, hardLimit: 15)
        check(w.poll(rxAge: 1, pingsAnswered: 5, unansweredSinceRx: 0) == .none, "live: none")
        check(w.poll(rxAge: 3.2, pingsAnswered: 5, unansweredSinceRx: 1) == .stale(quietFor: 3.2), "3 s quiet -> stale once")
        check(w.poll(rxAge: 5, pingsAnswered: 5, unansweredSinceRx: 2) == .none, "still stale: no repeat")
        check(w.poll(rxAge: 0.1, pingsAnswered: 6, unansweredSinceRx: 0) == .resumed(quietFor: 5), "data -> resumed with the longest quiet")
        check(w.poll(rxAge: 8.5, pingsAnswered: 6, unansweredSinceRx: 2) == .stale(quietFor: 8.5), "8 s quiet with 2 unanswered: stale, not lost")
        if case .lost = w.poll(rxAge: 9, pingsAnswered: 6, unansweredSinceRx: 3) { check(true, "≥ 8 s quiet + 3 unanswered pings -> lost") }
        else { check(false, "≥ 8 s quiet + 3 unanswered pings -> lost") }
        check(w.poll(rxAge: 20, pingsAnswered: 6, unansweredSinceRx: 9) == .none && w.lost, "after lost: no further events")

        var noPing = AALinkWatchdog(staleAfter: 3, pingLostAfter: 8, hardLimit: 15)
        _ = noPing.poll(rxAge: 4, pingsAnswered: 0, unansweredSinceRx: 0)
        check(noPing.poll(rxAge: 10, pingsAnswered: 0, unansweredSinceRx: 4) == .none,
              "phone never answered a ping: no early loss")
        if case .lost = noPing.poll(rxAge: 15, pingsAnswered: 0, unansweredSinceRx: 6) { check(true, "hard limit -> lost") }
        else { check(false, "hard limit -> lost") }

        var s = AAPingSchedule(interval: 2, start: 0)
        s.noteSent(timestamp: 1, now: 2); s.noteSent(timestamp: 2, now: 4); s.noteSent(timestamp: 3, now: 6)
        check(s.unanswered(sentSince: 3) == 2 && s.unanswered(sentSince: 0) == 3, "unanswered(sentSince:) counts pings after a time")
        check(!AAEndCause.linkLost.isLocalIntent, "linkLost is not a local intent (restart with back-off)")
        var r = AAReentryPolicy()
        check(r.sessionEnded(cause: .linkLost, now: 0) == .restartWithBackoff, "linkLost -> restart with back-off")
    }

    section("AA A04 — cluster video sink encoder")
    do {
        let c = AACapability.ClusterDisplay(resolution: .r800x480, frameRate: .fps30, density: 160)
        check(c.channel == 13 && c.displayId == 1 && c.displayType == 1, "cluster defaults: ch 13, display_id 1, CLUSTER")
        check(hx(AAWire.clusterVideoSink(c)) == "080d1a13" + "0803" + "220b" + "08011002180020002" + "8a001" + "3001" + "3801",
              "ServiceConfiguration { 13, MediaSinkService { H.264, VideoConfiguration, display_id 1, display_type 1 } }")
        check(AAWire.channelName(AAWire.chClusterVideo) == "cluster_video", "channel name")
        let off = AAWire.serviceDiscoveryResponseFull(resolution: 1, fps: 2, density: 160, tsW: 800, tsH: 480, cluster: nil)
        check(hx(off) == SDGolden.defaults, "cluster nil == pre-change bytes (builder defaults)")
        check(hx(AAWire.serviceDiscoveryResponseFull(resolution: 4, fps: 1, density: 240, widthMargin: 0, heightMargin: 416,
                tsW: 2560, tsH: 1024, name: "Bench HU",
                sinks: AACapability.audioSinkTable(telephony: true, voiceRate: 16000),
                driverPosition: AACapability.driverPositionRight, metadata: .all, hevc: true, touchscreen: false,
                cluster: nil)) == SDGolden.everyBranch, "cluster nil == pre-change bytes (every optional branch)")
        let on = hx(AAWire.serviceDiscoveryResponseFull(resolution: 1, fps: 2, density: 160, tsW: 800, tsH: 480, cluster: c))
        let entry = "0a17" + hx(AAWire.clusterVideoSink(c))
        if let r = SDGolden.defaults.range(of: "3002720c") {
            let expected = String(SDGolden.defaults[..<r.lowerBound]) + entry + String(SDGolden.defaults[r.lowerBound...])
            check(on == expected, "cluster on: one ServiceConfiguration inserted after the last service, before driver_position")
        } else {
            check(false, "golden carries driver_position + display_name")
        }
    }

    section("AA A04 / LV-156 — profile rendering")
    let env = ProcessInfo.processInfo.environment
    if env.keys.contains(where: { $0.hasPrefix("AA_") }) {
        check(true, "profile rendering skipped: AA_* environment lever set")
    } else {
        check(AndroidAutoExtensions().clusterDisplay == false, "profile default clusterDisplay = false")
        let def = AACapability(profile: .default, adapter: .default, warn: { _ in })
        check(def.cluster == nil && !def.multiTouch, "default capability: no cluster sink, multi-touch off")
        check(hx(AAWire.serviceDiscoveryResponse(for: def)) == SDGolden.defaultProfile, "default profile == pre-change bytes")
        check(!def.negotiationNotes.contains { $0.contains("cluster") || $0.contains("multi-touch") }, "options off add no note")

        var p = VehicleProfile.default
        p.androidAuto.clusterDisplay = true
        let noAlt = AACapability(profile: p, adapter: .default, warn: { _ in })
        check(noAlt.cluster == nil && noAlt.negotiationNotes.contains { $0.contains("second display is disabled") },
              "cluster on, second display off: nothing declared, note recorded")
        check(hx(AAWire.serviceDiscoveryResponse(for: noAlt)) == SDGolden.defaultProfile, "… and service discovery unchanged")

        p.altDisplay.enabled = true
        p.altDisplay.panel = PanelGeometry(width: 1280, height: 480, maxFPS: 30, dpi: 140)
        let on = AACapability(profile: p, adapter: .default, warn: { _ in })
        check(on.cluster == AACapability.ClusterDisplay(resolution: .r800x480, frameRate: .fps30, density: 140),
              "1280x480 cluster panel -> largest H.264 tier that fits (800x480), 30 fps, dpi 140")
        let sd = hx(AAWire.serviceDiscoveryResponse(for: on))
        check(sd.contains("0a17" + hx(AAWire.clusterVideoSink(on.cluster!))), "cluster sink present in service discovery")
        p.altDisplay.panel = PanelGeometry(width: 2560, height: 1440, maxFPS: 60, dpi: 200)
        check(AACapability(profile: p, adapter: .default, warn: { _ in }).cluster?.resolution == .r1920x1080,
              "cluster tier never above 1080p (H.264 only)")

        var mt = VehicleProfile.default
        mt.input.touchscreen?.multiTouch = true
        let mtCap = AACapability(profile: mt, adapter: .default, warn: { _ in })
        check(mtCap.multiTouch && hx(AAWire.serviceDiscoveryResponse(for: mtCap)) == SDGolden.defaultProfile,
              "multi-touch on: capability flag set, service discovery unchanged")

        var doc = VehicleProfileDocument()
        doc.vehicle.androidAuto.clusterDisplay = true
        if let data = try? VehicleProfileDocument.encode(doc), let back = try? VehicleProfileDocument.decode(data) {
            check(back.vehicle.androidAuto.clusterDisplay, "clusterDisplay round-trips through the profile document")
        } else {
            check(false, "profile document with clusterDisplay encodes and decodes")
        }
        let legacy = Data("{\"schemaVersion\":1,\"vehicle\":{\"androidAuto\":{\"preferHEVC\":true}}}".utf8)
        if let old = try? VehicleProfileDocument.decode(legacy) {
            check(!old.vehicle.androidAuto.clusterDisplay, "a document without the key decodes with clusterDisplay off")
        } else {
            check(false, "a document without clusterDisplay decodes")
        }
    }
    check(Feature.altDisplay.exclusiveKeys(on: .androidAuto) == ["aaClusterDisplay"], "key registered under altDisplay ▸ Android Auto")
}
