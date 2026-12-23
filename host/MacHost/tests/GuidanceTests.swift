// Route guidance model (F-12/F-13/O07), now-playing artwork rules (F-23), unserved audio input
// tokens (F-10) and the phones model (L12 stage 1).
// Entry point: `runGuidanceTests()`, called from tests/main.swift.
//
// Route-guidance vectors: the record ORDER, states, burst index ranges, totals and current indexes
// are those of the box log lines `[events] route_guidance: ...` of 2026-12-08 (wireless CarPlay).
// Those lines carry no text fields and the logs carry no JSON, so description/road strings here
// are placeholders.

import Foundation

private func rg(_ json: String) -> RouteGuidanceModel.Update {
    let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
    return RouteGuidanceModel.Update(object: obj)
}

private func burst(_ m: inout RouteGuidanceModel, _ range: ClosedRange<Int>, tag: String = "m", now: Date = Date()) {
    for i in range {
        let obj: [String: Any] = ["kind": "maneuver", "index": i, "description": "\(tag)\(i)",
                                  "afterManeuverRoadName": "road\(i)", "distanceText": "\(i)", "distanceUnits": 1]
        if let p = RouteGuidanceModel.parseManeuver(object: obj) { m.apply(maneuver: p.maneuver, index: p.index, now: now) }
    }
}

private func routeGuidanceTests() {
    section("RouteGuidanceModel — record parsing")
    check(rg(#"{"kind":"routeGuidance","routeGuidanceState":1}"#).currentList == nil,
          "no list key and no index key: selection absent")
    check(rg(#"{"kind":"routeGuidance","currentManeuverList":[]}"#).currentList == [],
          "present-and-empty list parses as empty, not absent")
    check(rg(#"{"kind":"routeGuidance","currentManeuverList":[4,5],"currentManeuverIndex":4}"#).currentList == [4, 5],
          "list key wins over the single-index key")
    check(rg(#"{"kind":"routeGuidance","currentManeuverIndex":7}"#).currentList == [7],
          "a box without the list key: the single index is the list")
    check(RouteGuidanceModel.parseManeuver(object: ["description": "x"]) == nil, "maneuver without index is refused")

    section("RouteGuidanceModel — log 10:23:39 sequence (82 maneuvers, route re-sent)")
    var m = RouteGuidanceModel()
    var log = m.apply(rg(#"{"routeGuidanceState":0}"#))
    check(m.card == nil && m.isEmpty, "state 0 first: nothing to present")
    burst(&m, 4...66); burst(&m, 67...81)
    check(m.maneuvers.count == 78 && m.card == nil, "bursts before state 1 are stored; no card while state is 0")
    log = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[4],"maneuverTotalCount":82,"destinationName":"D","distanceToManeuverText":"0.3","distanceToManeuverUnits":1}"#))
    check(log.contains { $0.contains("NoRouteSet(0) -> RouteSet(1)") } && log.contains { $0.contains("none -> 4 (held)") },
          "transition lines: state and current maneuver")
    check(m.card?.kind == .turn && m.card?.index == 4 && m.card?.headline == "m4" && m.card?.distance == "0.3 mi",
          "F-13: maneuver 4 of 82 is shown (a 64-entry lowest-index eviction had dropped 4..17)")
    check(m.maneuvers.count == 78 && m.evictedManeuvers == 0, "no eviction at 82 maneuvers")
    burst(&m, 0...3)
    check(m.maneuvers.count == 82 && m.card?.index == 4, "late burst 0..3 completes the list; selection unchanged")
    // 10:23:40.164 state 0 (params=6), same timestamp Loading(3), .420 burst 0..81, .921 RouteSet.
    let t = Date(timeIntervalSince1970: 2000)
    log = m.apply(rg(#"{"routeGuidanceState":0,"destinationName":"D"}"#), now: t)
    check(m.pendingEndSince == t && m.card?.index == 4 && m.maneuvers.count == 82 && m.phase == .routeSet
            && log == ["state RouteSet(1) -> NoRouteSet(0): held 1.0 s"],
          "state 0 while a route is held: not applied at once, the card stays")
    check(m.apply(rg(#"{"routeGuidanceState":0}"#), now: t.addingTimeInterval(0.1)).isEmpty && m.pendingEndSince == t,
          "a repeated state 0 inside the hold does not restart it")
    check(m.expire(now: t.addingTimeInterval(0.25)).isEmpty && m.card?.index == 4, "hold not over at 0.25 s")
    log = m.apply(rg(#"{"routeGuidanceState":3}"#), now: t.addingTimeInterval(0.25))
    check(m.pendingEndSince == nil && m.maneuvers.count == 82 && m.card?.kind == .status && m.card?.headline == "Loading route"
            && log.first == "held NoRouteSet(0) dropped after 0.25 s: state Loading(3) followed",
          "Loading(3) 0.25 s later drops the held end; records kept; status card")
    burst(&m, 0...81, tag: "n", now: t.addingTimeInterval(0.3))
    _ = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[4],"maneuverTotalCount":82}"#), now: t.addingTimeInterval(0.8))
    check(m.card?.headline == "n4" && m.maneuvers.count == 82, "re-sent list replaces by index")
    check(m.expire(now: t.addingTimeInterval(5)).isEmpty && m.card?.index == 4, "nothing pending afterwards")

    section("RouteGuidanceModel — route end (state 0 persists)")
    log = m.apply(rg(#"{"routeGuidanceState":0}"#), now: t.addingTimeInterval(10))
    check(m.card?.index == 4 && m.expire(now: t.addingTimeInterval(10.9)).isEmpty, "held for the first second")
    log = m.expire(now: t.addingTimeInterval(11))
    check(m.isEmpty && m.maneuvers.isEmpty && m.card == nil && m.currentIndex == nil && m.pendingEndSince == nil
            && log == ["state RouteSet(1) -> NoRouteSet(0): cleared (held 1.0 s)"],
          "state 0 still in force after 1 s: everything cleared")
    var late = RouteGuidanceModel()
    burst(&late, 0...2, now: t)
    _ = late.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[1]}"#), now: t)
    _ = late.apply(rg(#"{"routeGuidanceState":0}"#), now: t)
    burst(&late, 0...1, tag: "x", now: t.addingTimeInterval(2))
    check(late.rawState == 0 && late.maneuvers.count == 2 && late.maneuvers[0]?.description == "x0" && late.card == nil,
          "a record after the hold applies the end first; later maneuvers belong to the next route")
    let line = m.logLine(for: rg(#"{"routeGuidanceState":1,"currentManeuverList":[3],"maneuverTotalCount":22,"destinationName":"Secret St","distanceToManeuverText":"0.3","distanceToManeuverUnits":1}"#))
    check(line.hasPrefix("rx state=1 list=[3] total=22 toManeuver=0.3 mi timeLeft=- destB=9 | model state=NoRouteSet(0)")
            && !line.contains("Secret"), "log line: numbers and text lengths, no destination text")

    section("RouteGuidanceModel — log 11:15:28 sequence (55 maneuvers, index 0 never sent)")
    m = RouteGuidanceModel()
    _ = m.apply(rg(#"{"routeGuidanceState":0}"#))
    burst(&m, 1...44); burst(&m, 45...54)
    _ = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[1],"maneuverTotalCount":55}"#))
    check(m.card?.index == 1 && m.maneuvers[0] == nil, "current 1 shown; index 0 absent and not substituted")
    for i in [3, 5, 6, 7, 8, 9, 10, 11, 12, 14, 15, 16, 18] {
        _ = m.apply(rg("{\"routeGuidanceState\":1,\"currentManeuverList\":[\(i)]}"))
    }
    check(m.card?.index == 18, "current follows the list through skipped indexes")
    log = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[54]}"#))
    check(m.card?.index == 54 && log == ["current maneuver 18 -> 54 (held)"], "jump to the last maneuver (54) is followed")
    _ = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[20]}"#))
    check(m.card?.index == 20 && m.card?.headline == "m20", "and back to 20: the index is not assumed monotonic")
    check(m.apply(rg(#"{"routeGuidanceState":1,"timeRemainingSec":600}"#)).isEmpty && m.card?.index == 20,
          "delta without the list: selection unchanged, no transition line")

    section("RouteGuidanceModel — F-12 empty list, arrival, end")
    log = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[]}"#))
    check(m.currentIndex == nil && m.currentManeuver == nil && m.card?.kind == .status
            && m.card?.headline == "No current maneuver" && log == ["current maneuver 20 -> none (empty list)"],
          "empty list clears the current maneuver; the old turn is not kept")
    check(m.maneuvers.count == 54, "empty list does not drop the maneuver records")
    _ = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[21],"destinationName":"Home","distanceToManeuverText":"500","distanceToManeuverUnits":4,"timeRemainingSec":30}"#))
    check(m.card?.distance == "500 ft", "live distance-to-maneuver wins over the maneuver's own distance")
    log = m.apply(rg(#"{"routeGuidanceState":2}"#))
    check(m.phase == .arrived && m.card == RouteGuidanceModel.TurnCard(kind: .arrived, headline: "Arrived", afterRoad: "Home")
            && m.maneuvers.isEmpty && m.currentIndex == nil && m.timeRemainingSec == nil && m.distanceToTurn == nil,
          "state 2 (arrived): turn, maneuvers, distances and time cleared; destination kept")
    check(log.contains("state RouteSet(1) -> Arrived(2)"), "arrival transition line")
    _ = m.apply(rg(#"{"routeGuidanceState":2,"currentManeuverList":[21]}"#))
    check(m.currentIndex == nil, "a list in an arrived-state record selects nothing")
    _ = m.apply(rg(#"{"routeGuidanceState":0}"#))
    check(m.isEmpty && m.card == nil && m.destinationName == nil, "state 0 after arrival: empty")

    section("RouteGuidanceModel — reroute, missing record, proceed-to-route")
    m = RouteGuidanceModel()
    burst(&m, 0...30)
    _ = m.apply(rg(#"{"routeGuidanceState":6,"maneuverTotalCount":31,"destinationName":"D"}"#))
    check(m.card?.kind == .status && m.card?.headline == "Proceed to the route",
          "log 09:53:50: ProceedToRoute(6) with no current list -> status card, no lowest-index fallback")
    _ = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[0]}"#))
    check(m.card?.index == 0, "current 0 shown")
    _ = m.apply(rg(#"{"routeGuidanceState":5}"#))
    check(m.card?.kind == .status && m.card?.headline == "Rerouting" && m.currentIndex == 0,
          "Rerouting(5): status card; the pre-reroute turn is not presented")
    burst(&m, 0...11, tag: "r")
    log = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[2],"maneuverTotalCount":12}"#))
    check(m.maneuvers.count == 12 && m.maneuvers.keys.max() == 11 && m.card?.headline == "r2",
          "shorter replacement route: records at/above the new total are dropped")
    check(log.contains { $0.contains("dropped 19 record(s)") }, "the drop is logged")
    _ = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[40]}"#))
    check(m.card?.kind == .status && m.card?.headline == "Maneuver #40 not received" && m.currentManeuver == nil,
          "current index without a record: stated, no other maneuver substituted")
    var named = RouteGuidanceModel()
    named.apply(maneuver: .init(description: ""), index: 3)
    _ = named.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[3]}"#))
    check(named.card?.headline == "Maneuver #3", "empty description falls back to the index")

    section("RouteGuidanceModel — bound and staleness")
    m = RouteGuidanceModel()
    _ = m.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[1000]}"#))
    burst(&m, 0...(RouteGuidanceModel.maxManeuvers + 9))
    check(m.maneuvers.count == RouteGuidanceModel.maxManeuvers && m.maneuvers[1000] != nil && m.evictedManeuvers == 10
            && m.maneuvers[0] == nil && m.maneuvers[RouteGuidanceModel.maxManeuvers + 9] != nil,
          "over the bound: lowest indexes behind the current one go first; the current one stays")
    var top = RouteGuidanceModel()
    _ = top.apply(rg(#"{"routeGuidanceState":1,"currentManeuverList":[0]}"#))
    burst(&top, 0...RouteGuidanceModel.maxManeuvers)
    check(top.maneuvers[0] != nil && top.maneuvers[RouteGuidanceModel.maxManeuvers] == nil,
          "nothing behind the current one: the highest index is the one not kept")
    check(!m.apply(maneuver: .init(), index: -1) && !m.apply(maneuver: .init(), index: 70000) && m.rejectedManeuvers == 2,
          "indexes outside uint16 are rejected")
    let t0 = Date(timeIntervalSince1970: 1000)
    var s = RouteGuidanceModel()
    _ = s.apply(rg(#"{"routeGuidanceState":1}"#), now: t0)
    check(!s.isStale(now: t0.addingTimeInterval(RouteGuidanceModel.staleAfter))
            && s.isStale(now: t0.addingTimeInterval(RouteGuidanceModel.staleAfter + 1)), "stale after the interval while a route is set")
    _ = s.apply(rg(#"{"routeGuidanceState":2}"#), now: t0)
    check(!s.isStale(now: t0.addingTimeInterval(3600)), "arrived is not stale")
    check(RouteGuidanceModel.integer(true as NSNumber) == nil && RouteGuidanceModel.integer(1.5 as NSNumber) == nil
            && RouteGuidanceModel.integer(3 as NSNumber) == 3, "JSON booleans and fractions are not integers")
    check(RouteGuidanceModel.symbol(forManeuverType: 1) == "arrow.turn.up.left"
            && RouteGuidanceModel.symbol(forManeuverType: 30) == "arrow.triangle.2.circlepath"
            && RouteGuidanceModel.symbol(forManeuverType: 200) == nil && RouteGuidanceModel.symbol(forManeuverType: nil) == nil,
          "maneuver type symbols; unknown types have none")
}

private func artworkTests() {
    section("NowPlayingArtwork — F-23")
    var a = NowPlayingArtwork<String>()
    a.nowPlaying(titleChanged: false, artworkId: 5)
    check(a.image == nil && a.announcedId == 5, "announced, not yet received")
    a.received(id: 5, image: "A5")
    check(a.image == "A5" && a.imageId == 5, "image under the announced id is shown")
    a.nowPlaying(titleChanged: false, artworkId: nil)
    check(a.image == "A5", "elapsed-only delta keeps the cover")
    a.nowPlaying(titleChanged: true, artworkId: nil)
    check(a.image == nil && a.announcedId == nil, "track change without artworkId removes the cover")
    a.received(id: 9, image: "B9")
    check(a.image == "B9", "no id announced: a received image is shown")
    a.nowPlaying(titleChanged: true, artworkId: 261)
    check(a.image == nil, "new id 261: the image received under 9 is removed")
    a.received(id: 5, image: "X5")
    check(a.image == nil && a.heldIds == [5], "261 & 0xFF == 5: an image under id 5 is NOT shown for 261 (held)")
    a.nowPlaying(titleChanged: true, artworkId: 7)
    check(a.image == nil && a.heldIds.isEmpty, "track change: images held from before it are dropped")
    a.received(id: 8, image: "C8")
    check(a.image == nil && a.heldIds == [8], "image under another id while 7 is announced: held")
    a.nowPlaying(titleChanged: false, artworkId: 8)
    check(a.image == "C8" && a.heldIds.isEmpty, "announcing 8 afterwards shows the held image")
    a.nowPlaying(titleChanged: true, artworkId: 8)
    check(a.image == "C8", "next track announcing the same id keeps the cover until its image arrives")
    a.received(id: 8, image: "D8")
    check(a.image == "D8", "a new image under the announced id replaces the shown one")
    for i in 20..<30 { a.received(id: i, image: "h\(i)") }
    check(a.heldIds.count == NowPlayingArtwork<String>.maxHeld && a.heldIds.last == 29, "held images are bounded, newest kept")
    a.reset()
    check(a.image == nil && a.announcedId == nil && a.heldIds.isEmpty, "reset forgets everything")
}

private func unservedInputTests() {
    section("Settings — F-10 unserved input tokens")
    typealias Row = CarPlayExtensions.AudioFormat
    check(Row.inputCodecs == ["none", "pcm_16k_mono", "pcm_48k_stereo", "aac_eld_48k_stereo", "aac_eld_44k_stereo",
                              "aac_eld_16k_mono", "aac_eld_24k_mono", "aac_eld_32k_mono", "aac_eld_44k_mono", "aac_eld_48k_mono"],
          "input vocabulary: none, PCM, AAC-ELD")
    check(Row.inputRefusal(streamType: 100, codec: "aac_eld_16k_mono") == nil
            && Row.inputRefusal(streamType: 100, codec: "pcm_16k_mono") == nil
            && Row.inputRefusal(streamType: 102, codec: "none") == nil, "served inputs pass; none passes on any stream type")
    check(Row.inputRefusal(streamType: 100, codec: "aac_lc_48k_stereo") != nil, "AAC-LC input refused (no LC uplink encoder)")
    check(Row.inputRefusal(streamType: 101, codec: "aac_eld_16k_mono") != nil
            && Row.inputRefusal(streamType: 102, codec: "pcm_16k_mono") != nil, "input on stream type 101/102 refused")
    check(Row.inputRefusal(streamType: 100, codec: "opus_24k_mono") != nil, "Opus input refused")
    let rows = [
        Row(streamType: 100, audioType: "telephony", input: "aac_lc_44k_stereo", output: "aac_eld_16k_mono"),
        Row(streamType: 101, audioType: "alert", input: "aac_eld_16k_mono", output: "aac_eld_48k_stereo"),
        Row(streamType: 100, audioType: "default", input: "opus_24k_mono", output: "aac_eld_24k_mono"),
        Row(streamType: 102, audioType: "media", input: "none", output: "opus_48k_mono"),
        Row(streamType: 100, audioType: "media", input: "bogus}", output: "aac_lc_48k_stereo"),
    ]
    let r = Row.refusingUnserved(rows)
    check(r.rows.count == 4 && r.rows[0].input == "none" && r.rows[1].input == "none" && r.rows[2].input == "none",
          "unserved inputs become none; the Opus-output row is dropped")
    check(r.rows[0].output == "aac_eld_16k_mono" && r.rows[1].output == "aac_eld_48k_stereo", "outputs untouched")
    check(r.notes.count == 4, "one note per refusal (2 Opus, AAC-LC input, input on type 101)")
    check(r.rows[3].input == "bogus}" && r.rows[3].validated().input == "none",
          "an unknown spelling is left to validated(), which makes it none")
    check(Row.refusingUnserved(Row.defaultCustomFormats).rows == Row.defaultCustomFormats
            && Row.refusingUnserved(Row.defaultCustomFormats).notes.isEmpty, "shipped default rows pass unchanged")
}

private func phonesTests() {
    section("PhonesModel — L12 stage 1")
    func rec(_ n: Int, _ e: String) -> SessionStateRecord { SessionStateRecord(session: n, rawEvent: e) }
    let a = PhoneIdent(name: "Phone A", deviceID: "aa:bb:cc:00:00:01", model: "iPhone15,2", osName: "iPhone OS", osVersion: "19.1")
    let b = PhoneIdent(name: "Phone B", deviceID: "AA:BB:CC:00:00:02", model: "iPhone16,1", osName: "iPhone OS", osVersion: "19.2")
    let t = Date(timeIntervalSince1970: 5000)

    var m = PhonesModel(knownNames: ["AA:BB:CC:00:00:02": "Phone B"])
    m.setBonded(["AA:BB:CC:00:00:01", "AA:BB:CC:00:00:02"])
    check(m.phones.count == 2 && m.phones.allSatisfy { $0.bonded && !$0.connected }, "bonded list: two phones, none connected")
    check(m.phones.first { $0.id.hasSuffix("02") }?.name == "Phone B", "name from an earlier run is attached to the bonded address")

    m.apply(rec(1, "teardown"), now: t)
    check(m.sessionsSeen == 0 && !m.sessionActive, "a closing event with no session starts none")
    m.apply(rec(1, "eventChannelUp"), now: t)
    m.apply(rec(1, "recordDone"), now: t)
    check(m.sessionsSeen == 1 && m.boxSession == 1 && m.sessionActive && m.history.count == 1, "first opening event starts session 1; later events do not add one")
    m.setIdent(a, now: t)
    check(m.connected?.name == "Phone A" && m.connected?.id == "AA:BB:CC:00:00:01" && m.connected?.bonded == true,
          "identity matches the bonded entry case-insensitively")
    check(m.history[0].phoneName == "Phone A" && m.connected?.sessions == 1, "session bound to the identified phone")
    check(m.knownNames["AA:BB:CC:00:00:01"] == "Phone A", "name kept for persistence")

    // Phone B connects while A is in session: new box session number, no teardown of session 1.
    m.apply(rec(2, "eventChannelUp"), now: t.addingTimeInterval(60))
    check(m.sessionsSeen == 2 && m.history[0].end == .replaced && m.notice == "Session 2 replaced session 1 without teardown",
          "replacement without teardown is recorded and reported")
    m.setIdent(b, now: t.addingTimeInterval(61))
    check(m.connected?.name == "Phone B" && m.history[1].phoneName == "Phone B" && m.notice == "Phone changed: Phone A -> Phone B",
          "identity change rebinds the session in progress and is reported")
    check(m.phones.first?.name == "Phone B" && m.phones.first { $0.name == "Phone A" }?.connected == false
            && m.phones.first { $0.name == "Phone A" }?.sessions == 1 && m.connected?.sessions == 1,
          "connected phone first; session counts per phone")
    m.apply(rec(1, "teardown"), now: t.addingTimeInterval(62))
    check(m.sessionActive && m.staleRecords == 1, "late teardown of session 1 is ignored")
    m.apply(rec(2, "teardown"), now: t.addingTimeInterval(120))
    check(!m.sessionActive && m.history[1].end == .teardown && m.history[1].ended == t.addingTimeInterval(120), "teardown closes session 2")
    m.apply(rec(2, "dataStreamDown"), now: t.addingTimeInterval(121))
    check(m.sessionsSeen == 2, "closing events after teardown start nothing")
    // The box daemon restarted: its counter is at 1 again.
    m.setIdent(nil)
    m.apply(rec(1, "eventChannelUp"), now: t.addingTimeInterval(200))
    check(m.sessionsSeen == 3 && m.history.last?.id == 3 && m.history.last?.boxSession == 1 && m.history.last?.phoneId == nil,
          "a reused box number after teardown is a new session; unidentified until CT_PHONE_IDENT")
    m.apply(rec(1, "eventChannelUp"), now: t.addingTimeInterval(201))
    check(m.sessionsSeen == 3, "repeat opening event of the session in progress adds none")
    m.linkReset(now: t.addingTimeInterval(300))
    check(!m.sessionActive && m.boxSession == nil && m.history.last?.end == .linkLost && m.connected == nil && m.notice == nil,
          "link reset closes the session in progress; history and known phones are kept")
    check(m.phones.count == 2, "known phones survive the link reset")
    m.setBonded(["AA:BB:CC:00:00:02"])
    check(m.phones.first { $0.name == "Phone A" }?.bonded == false, "a phone no longer in the bonded list is marked not bonded")
    m.drop("aa:bb:cc:00:00:01")
    check(m.phones.count == 1, "forget removes the entry")
    m.apply(rec(4, "bogusEvent"))
    check(m.sessionsSeen == 3, "unknown events are ignored")
}

private func jsonLineTests() {
    section("JSONLine — non-finite numbers (ControlServer `get av` abort)")
    let nasty: [String: Any] = [
        "nan": Double.nan, "inf": Double.infinity, "ninf": -Double.infinity, "fnan": Float.nan,
        "ok": 1.5, "int": 3, "flag": true, "text": "x", "null": NSNull(),
        "nested": ["rate": Double.nan, "list": [1.0, Double.infinity, "s"] as [Any]] as [String: Any],
        "date": Date(timeIntervalSince1970: 0),
        "byInt": [1: Double.nan] as [Int: Double],
    ]
    let line = JSONLine.encode(nasty)
    let back = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    check(back != nil && !line.contains("\n"), "a snapshot with NaN/Inf encodes to one JSON line (no exception)")
    check(back?["nan"] is NSNull && back?["inf"] is NSNull && back?["ninf"] is NSNull && back?["fnan"] is NSNull,
          "non-finite Double/Float become null")
    check(back?["ok"] as? Double == 1.5 && back?["int"] as? Int == 3 && back?["flag"] as? Bool == true
            && back?["text"] as? String == "x" && back?["null"] is NSNull, "finite values, booleans, strings, null unchanged")
    let nested = back?["nested"] as? [String: Any]
    let list = nested?["list"] as? [Any]
    check(nested?["rate"] is NSNull && list?.count == 3 && list?[1] is NSNull && list?[0] as? Double == 1.0,
          "nested dictionaries and arrays are sanitised")
    check(back?["date"] is String && (back?["byInt"] as? [String: Any])?["1"] is NSNull,
          "a non-JSON value becomes its description; non-string keys become strings")
    check(JSONLine.encode(["a": 1, "b": [2, 3]]) == #"{"a":1,"b":[2,3]}"#, "keys sorted, compact")
}

private func gestureTests() {
    section("GestureScript — drag / pinch / scroll (ControlServer bench verbs)")
    func ok(_ verb: String, _ args: String) -> [GestureScript.Step]? {
        if case let .success(s) = GestureScript.parse(verb: verb, args: args.split(separator: " ").map(String.init)) { return s }
        return nil
    }
    func usage(_ verb: String, _ args: String) -> String? {
        if case let .failure(.usage(u)) = GestureScript.parse(verb: verb, args: args.split(separator: " ").map(String.init)) { return u }
        return nil
    }
    let d = ok("drag", "1000 2000 9000 2000 160") ?? []
    check(d.count == 12 && d.first?.atMs == 0 && d.last?.atMs == 160, "drag 160 ms: DOWN, 10 MOVE, UP")
    check(d.first?.points == [.init(action: .down, x: 0.1, y: 0.2, id: 0)] && d.last?.points == [.init(action: .up, x: 0.9, y: 0.2, id: 0)],
          "drag starts DOWN at (x1,y1) and ends UP at (x2,y2), finger 0")
    check(d.dropFirst().dropLast().allSatisfy { $0.points.count == 1 && $0.points[0].action == .move }
            && zip(d, d.dropFirst()).allSatisfy { $0.atMs <= $1.atMs && $0.points[0].x <= $1.points[0].x },
          "MOVE steps in between, time and x monotonic")
    check(d[d.count - 2].points[0].x == 0.9, "the last MOVE is at the end point")
    check(ok("drag", "0 0 10000 10000 1")?.last?.atMs == GestureScript.minDurationMs
            && ok("drag", "0 0 1 1 999999")?.last?.atMs == GestureScript.maxDurationMs, "duration clamped to 32 ms … 10 s")
    check(usage("drag", "1 2 3 4") == GestureScript.dragUsage && usage("drag", "1 2 3 10001 100") == GestureScript.dragUsage
            && usage("drag", "1 2 3 4 0") == GestureScript.dragUsage && usage("drag", "nan 2 3 4 100") == GestureScript.dragUsage,
          "drag: argument count, range, duration and NaN refused")

    let p = ok("pinch", "5000 5000 1.0 2.0 320") ?? []
    check(p.first?.points.map(\.id) == [0, 1] && p.allSatisfy { $0.points.count == 2 }, "pinch: two fingers, ids 0 and 1, every step")
    let first = p.first?.points ?? [], last = p.last?.points ?? []
    check(first.count == 2 && abs(first[0].x - 0.4) < 1e-5 && abs(first[1].x - 0.6) < 1e-5 && first[0].y == 0.5,
          "pinch scale 1.0: fingers 0.10 either side of the centre")
    check(last.count == 2 && abs(last[0].x - 0.3) < 1e-5 && abs(last[1].x - 0.7) < 1e-5 && last[0].action == .up && last[1].action == .up,
          "pinch to scale 2.0: separation doubled, both fingers UP at the end")
    check(ok("pinch", "500 5000 4 4 100")?.first?.points[0].x == 0, "positions are clamped to the surface")
    check(usage("pinch", "5000 5000 0 2 100") == GestureScript.pinchUsage && usage("pinch", "5000 5000 1 5 100") == GestureScript.pinchUsage
            && usage("pinch", "5000 5000 1 2") == GestureScript.pinchUsage, "pinch: scales outside 0.1…4 and short forms refused")

    let s = ok("scroll", "0 -3000") ?? []
    check(s.last?.atMs == GestureScript.scrollDurationMs && s.first?.points.count == 2, "scroll: two fingers, 300 ms default")
    check(abs((s.first?.points[0].x ?? 0) - 0.46) < 1e-5 && abs((s.first?.points[1].x ?? 0) - 0.54) < 1e-5
            && abs((s.last?.points[0].y ?? 0) - 0.2) < 1e-5 && abs((s.last?.points[1].y ?? 0) - 0.2) < 1e-5,
          "scroll dy -3000: both fingers move from y 0.5 to 0.2, separation kept")
    check(ok("scroll", "1000 0 500")?.last?.atMs == 500, "scroll: optional duration")
    check(usage("scroll", "1") == GestureScript.scrollUsage && usage("scroll", "0 20000") == GestureScript.scrollUsage
            && usage("scroll", "0 100 -5") == GestureScript.scrollUsage, "scroll: bad forms refused")
    check(usage("swipe", "") == "ERR unknown gesture 'swipe'", "unknown gesture")

    // Through the real touch path: the steps of a two-finger gesture reach the box as CH_INPUT
    // touches with finger ids when sent the way AppDelegate.didMultiTouchTwo sends them.
    check(OCBM.configArmsMultiTouch(Array("hidConfig:\n  touchScreenSupportsMultiTouch: true\n".utf8))
            && !OCBM.configArmsMultiTouch(Array("hidConfig:\n  touchScreenSupportsMultiTouch: false\n".utf8)),
          "two-finger gate: the pushed config line `touchScreenSupportsMultiTouch: true`")
}

func runGuidanceTests() {
    jsonLineTests()
    gestureTests()
    routeGuidanceTests()
    artworkTests()
    unservedInputTests()
    phonesTests()
}
