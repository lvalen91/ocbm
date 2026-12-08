// L10 / G6 tests: NMEA GGA/RMC generation and checksum, the 0xFFFB TLV encoder, CH_IAP_TX framing,
// accessory-feed record parsing, the LocationFeed state machine (rate limit, freshness, idle
// causes), location sources, the emitter lines, and the feed end to end over the synthetic box.
// Entry point: `runL10Tests()`, called from tests/main.swift.

import Foundation
import Synchronization

private func l10Connected(_ box: SyntheticOCBMBox) -> OCBMClient {
    let c = OCBMClient(transport: box)
    c.sessionConfig = Data("name: \"T\"\n".utf8)
    c.connect()
    check(waitUntil(3.0) { box.subscribeCount == 1 && c.pushedConfig != nil }, "synthetic box subscribed")
    return c
}

func runL10Tests() {
    // 2026-12-07 12:34:56.78 UTC
    let t0 = Date(timeIntervalSince1970: 1_796_646_896.78)
    let full = GPSFix(latitude: 37.3349, longitude: -122.00902, altitudeM: 12.3, speedMps: 10,
                      headingDeg: 90, hdop: 0.9, satellites: 8, time: t0)
    let bare = GPSFix(latitude: -33.99999999, longitude: 0.5, time: Date(timeIntervalSince1970: 0))

    section("NMEA — checksum")
    do {
        check(NMEA.checksum("GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,") == 0x47, "published GGA vector → 47")
        check(NMEA.checksum("GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W") == 0x6A, "published RMC vector → 6A")
        check(NMEA.hex2(0x0A) == "0A" && NMEA.hex2(0xF0) == "F0", "two uppercase hex digits, zero-padded")
        check(NMEA.isValid("$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47"), "valid sentence accepted without CRLF")
        check(NMEA.isValid("$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47\r\n"), "valid sentence accepted with CRLF")
        check(!NMEA.isValid("$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*48"), "wrong checksum refused")
        check(!NMEA.isValid("GPGGA,1*00") && !NMEA.isValid("$GPGGA,1") && !NMEA.isValid("$*00"), "missing $, missing *, empty body refused")
    }

    section("NMEA — GGA / RMC format vectors")
    do {
        check(NMEA.gga(full) == "$GPGGA,123456.78,3720.0940,N,12200.5412,W,1,08,0.9,12.3,M,,,,*1C\r\n", "GGA, all fields: \(NMEA.gga(full).debugDescription)")
        check(NMEA.rmc(full) == "$GPRMC,123456.78,A,3720.0940,N,12200.5412,W,19.4,90.0,071226,,,A*49\r\n", "RMC, all fields: \(NMEA.rmc(full).debugDescription)")
        check(NMEA.gga(bare) == "$GPGGA,000000.00,3400.0000,S,00030.0000,E,1,,,,,,,,*6B\r\n", "GGA, optionals empty; minutes carry into degrees")
        check(NMEA.rmc(bare) == "$GPRMC,000000.00,A,3400.0000,S,00030.0000,E,,,010170,,,A*40\r\n", "RMC, optionals empty")
        check(NMEA.isValid(NMEA.gga(full)) && NMEA.isValid(NMEA.rmc(full)), "generated sentences validate")
        check(NMEA.gga(full).utf8.count <= 82 && NMEA.rmc(full).utf8.count <= 82, "within the 82-character sentence limit")
        check(NMEA.gga(full).split(separator: ",", omittingEmptySubsequences: false).count == 15, "GGA has 14 data fields")
        check(NMEA.rmc(full).split(separator: ",", omittingEmptySubsequences: false).count == 13, "RMC has 12 data fields")
        check(NMEA.courseField(359.96) == "0.0" && NMEA.courseField(-90) == "270.0" && NMEA.courseField(720.5) == "0.5", "course normalised into 0..<360")
        check(NMEA.fixed1(nil) == "" && NMEA.fixed1(.nan) == "" && NMEA.fixed1(-0.04) == "0.0" && NMEA.fixed1(-1.25) == "-1.3", "one-decimal formatting")
        check(NMEA.latitudeField(90) == "9000.0000,N" && NMEA.longitudeField(-180) == "18000.0000,W", "pole / antimeridian")
        check(NMEA.timeField(Date(timeIntervalSince1970: 86399.999)) == "000000.00", "centisecond rounding carries across midnight")
    }

    section("NMEA — parse round trip")
    do {
        let g = NMEA.parse(NMEA.gga(full)), r = NMEA.parse(NMEA.rmc(full))
        check(g?.kind == .gga && r?.kind == .rmc, "kinds")
        check(abs((g?.latitude ?? 0) - 37.3349) < 1e-6 && abs((g?.longitude ?? 0) + 122.00902) < 1e-6, "GGA position")
        check(g?.altitudeM == 12.3 && g?.satellites == 8 && g?.hdop == 0.9, "GGA altitude / satellites / HDOP")
        check(abs((r?.speedMps ?? 0) - 19.4 / NMEA.knotsPerMps) < 1e-9 && r?.headingDeg == 90, "RMC speed / course")
        check(r?.date?.day == 7 && r?.date?.month == 12 && r?.date?.year == 26, "RMC date")
        check(g?.secondsOfDay == r?.secondsOfDay && abs((g?.secondsOfDay ?? 0) - 45296.78) < 1e-6, "time of day")
        check(NMEA.parse("$GNRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W*74") != nil
                || NMEA.parse(NMEA.sentence(body: "GNRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W")) != nil,
              "another talker id is accepted")
        check(NMEA.parse(NMEA.sentence(body: "GPRMC,123519,V,4807.038,N,01131.000,E,,,230394,,")) == nil, "RMC status V refused")
        check(NMEA.parse(NMEA.sentence(body: "GPGGA,123519,4807.038,N,01131.000,E,0,00,,,M,,M,,")) == nil, "GGA quality 0 refused")
        check(NMEA.parse(NMEA.sentence(body: "GPGSV,3,1,11,03,03,111,00")) == nil, "other sentence types refused")
        check(NMEA.parse(NMEA.sentence(body: "GPGGA,123519,9907.038,N,01131.000,E,1,08,0.9,545.4,M,,M,,")) == nil, "latitude over 90 refused")
    }

    section("IAP2Encode — 0xFFFB LocationInformation TLV")
    do {
        check(IAP2Encode.locationInformation(sentences: ["AB"]) == [0x00, 0x07, 0x00, 0x00, 0x41, 0x42, 0x00],
              "one sentence: [len 7][param 0]\"AB\\0\" (the box's Tlv::str layout)")
        check(IAP2Encode.locationInformation(sentences: ["A", "BC"]) == [0, 6, 0, 0, 0x41, 0, 0, 7, 0, 0, 0x42, 0x43, 0],
              "two sentences: two param-0 TLVs in order")
        check(IAP2Encode.locationInformation(sentences: []) == nil && IAP2Encode.locationInformation(sentences: [""]) == nil,
              "no sentence / empty sentence → nil")
        let gga = NMEA.gga(full)
        let body = IAP2Encode.locationInformation(sentences: [gga]) ?? []
        check(body.count == 4 + gga.utf8.count + 1, "length = header + utf8 + NUL")
        check(Int(body[0]) << 8 | Int(body[1]) == body.count && body[2] == 0 && body[3] == 0, "len field counts the whole parameter; id 0")
        check(Array(body[4..<body.count - 1]) == Array(gga.utf8) && body.last == 0, "value = the sentence bytes, NUL-terminated")
        check(Array(body.suffix(3)) == [0x0D, 0x0A, 0x00], "CR LF precede the NUL")
        check(IAP2Encode.locationInformation(sentences: [String(repeating: "x", count: IAP2TLV.maxValue)]) == nil, "value + NUL over the u16 length → nil")
        var t = IAP2TLV()
        t.flag(1); t.u8(2, 0xAB); t.u16(3, 0x1234); t.u32(32769, 1000); t.utf8(4, "a\0b")
        check(t.bytes == [0, 4, 0, 1, 0, 5, 0, 2, 0xAB, 0, 6, 0, 3, 0x12, 0x34, 0, 8, 0x80, 0x01, 0, 0, 0x03, 0xE8, 0, 6, 0, 4, 0x61, 0],
              "flag / u8 / u16 / u32 big-endian; utf8 stops at an embedded NUL")
        check(IAP2Encode.iapTxPayload(id: 0xFFFB, body: [1, 2]) == [0xFF, 0xFB, 1, 2], "CH_IAP_TX payload: [id u16 BE][body]")
        check(IAP2Encode.msgStartLocationInformation == 0xFFFA && IAP2Encode.msgLocationInformation == 0xFFFB
                && IAP2Encode.msgStopLocationInformation == 0xFFFC, "message ids")
        check(OCBM.chIapTx == 0x0032, "CH_IAP_TX = 0x0032")
    }

    section("IapFeedRecord — parse the box's JSON")
    do {
        func p(_ s: String) -> IapFeedRecord? { IapFeedRecord.parse(json: Data(s.utf8)) }
        check(p(#"{"kind":"iapStart","id":65530,"feed":"location","selectors":[2,1],"intervalMinMs":{"32769":500,"32770":2000}}"#)
                == .start(id: 65530, feed: "location", selectors: [1, 2], intervalMinMs: [32769: 500, 32770: 2000]), "iapStart")
        check(p(#"{"kind":"iapStart","id":41216,"feed":"vehicle_status","selectors":[3,4],"intervalMinMs":{}}"#)
                == .start(id: 41216, feed: "vehicle_status", selectors: [3, 4], intervalMinMs: [:]), "iapStart 0xA100")
        check(p(#"{"kind":"iapStop","id":65532,"feed":"location"}"#) == .stop(id: 65532, feed: "location"), "iapStop")
        check(p(#"{"kind":"iapTxResult","id":65531,"ok":true,"why":""}"#) == .txResult(id: 65531, ok: true, why: ""), "iapTxResult ok (box literal)")
        check(p(#"{"kind":"iapTxResult","id":41217,"ok":false,"why":"not_started"}"#) == .txResult(id: 41217, ok: false, why: "not_started"), "iapTxResult refused (box literal)")
        check(p(#"{"kind":"iapTxResult","id":65531,"why":""}"#) == nil, "iapTxResult without ok → nil")
        check(p(#"{"kind":"iapStart","id":"65530"}"#) == nil && p(#"{"kind":"iapStart","id":true}"#) == nil
                && p(#"{"kind":"iapStart","id":70000}"#) == nil, "id must be an integer 0…65535")
        check(p(#"{"kind":"sessionState","session":1,"event":"teardown"}"#) == nil && p("not json") == nil, "other kinds / garbage → nil")
    }

    section("LocationFeed — state machine")
    do {
        var f = LocationFeed()
        check(f.state == .idle && !f.settingEnabled && f.feedEnabled && f.declared.isEmpty, "defaults: idle, setting off, feed enable on")
        f.settingEnabled = true
        f.declared = LocationFeed.Sentence.resolve(["rmc", "GGA", "gsv", "gga"])
        check(f.declared == [.gga, .rmc], "declared sentences: known names once, canonical order")
        f.apply(.start(id: 0xA100, feed: "vehicle_status", selectors: [3], intervalMinMs: [:]))
        check(f.state == .idle && f.starts == 0, "iapStart for another feed is ignored")
        f.apply(.start(id: 0xFFFA, feed: "location", selectors: [1, 2, 4], intervalMinMs: [32769: 500]))
        check(f.isSubscribed && f.starts == 1, "iapStart 0xFFFA → subscribed")
        check(f.subscription?.selectors == [1, 2, 4] && f.subscription?.requested == [.gga, .rmc], "selectors kept; GGA + RMC requested")
        check(f.subscription?.intervalMs(.gga) == 500 && f.subscription?.intervalMs(.rmc) == 1000, "requested minimum honoured; default 1000 ms")
        f.apply(.stop(id: 0xA102, feed: "vehicle_status"))
        check(f.isSubscribed, "iapStop for another feed is ignored")
        f.apply(.stop(id: 0xFFFC, feed: "location"))
        check(f.state == .idle && f.stops == 1 && f.lastIdleCause == .stop, "iapStop 0xFFFC → idle")

        for cause in [LocationFeed.IdleCause.sessionTeardown, .sessionChanged, .phoneAbsent, .linkDown, .projectionChanged] {
            f.apply(.start(id: 0xFFFA, feed: "location", selectors: [1], intervalMinMs: [:]))
            check(f.isSubscribed && f.lastIdleCause == nil, "re-subscribed before \(cause.rawValue)")
            f.reset(cause)
            check(f.state == .idle && f.lastIdleCause == cause, "\(cause.rawValue) → idle")
        }
        f.reset(.phoneAbsent)
        check(f.lastIdleCause == .projectionChanged, "reset while idle changes nothing")

        f.apply(.start(id: 0xFFFA, feed: "location", selectors: [3, 5], intervalMinMs: [:]))
        check(f.isSubscribed && f.served.isEmpty && !f.isActive, "subscribed to GSV / gyro only: nothing served")
        check(f.poll(nowMs: 0, fix: full, now: t0).isEmpty, "no requested GGA/RMC → nothing sent")

        f.apply(.start(id: 0xFFFA, feed: "location", selectors: [1, 2], intervalMinMs: [:]))
        f.declared = [.rmc]
        check(f.served == [.rmc] && f.poll(nowMs: 0, fix: full, now: t0) == [.rmc], "only declared ∩ requested sentences are served")

        f.apply(.txResult(id: 0xFFFB, ok: true, why: ""))
        f.apply(.txResult(id: 0xFFFB, ok: false, why: "too_long"))
        f.apply(.txResult(id: 0xA101, ok: false, why: "not_started"))
        check(f.ok == 1 && f.fail == 1 && f.lastFailWhy == "too_long" && f.isSubscribed, "iapTxResult counted for 0xFFFB only; too_long keeps the subscription")
        f.apply(.txResult(id: 0xFFFB, ok: false, why: "seam_down"))
        check(f.fail == 2 && f.isSubscribed, "seam_down keeps the subscription")
        f.apply(.txResult(id: 0xFFFB, ok: false, why: "not_started"))
        check(f.fail == 3 && f.state == .idle && f.lastIdleCause == .boxRefused, "not_started → idle (the box holds no Start)")
        for why in ["not_declared", "no_link", "no_carplay_session"] {
            f.apply(.start(id: 0xFFFA, feed: "location", selectors: [1], intervalMinMs: [:]))
            f.apply(.txResult(id: 0xFFFB, ok: false, why: why))
            check(f.state == .idle, "\(why) → idle")
        }
    }

    section("LocationFeed — gating by setting and feed enable")
    do {
        var f = LocationFeed()
        f.declared = [.gga, .rmc]
        f.apply(.start(id: 0xFFFA, feed: "location", selectors: [1, 2], intervalMinMs: [:]))
        check(f.poll(nowMs: 0, fix: full, now: t0).isEmpty && !f.isActive, "setting off (the default): nothing sent although subscribed")
        f.settingEnabled = true
        f.feedEnabled = false
        check(f.poll(nowMs: 0, fix: full, now: t0).isEmpty, "feed off: nothing sent")
        f.feedEnabled = true
        check(f.poll(nowMs: 0, fix: full, now: t0) == [.gga, .rmc], "setting on + feed on + subscribed: both sentences")
    }

    section("LocationFeed — per-sentence rate limit")
    do {
        var f = LocationFeed()
        f.settingEnabled = true
        f.declared = [.gga, .rmc]
        // GGA minimum 100 ms (below the floor), RMC minimum 2000 ms.
        f.apply(.start(id: 0xFFFA, feed: "location", selectors: [1, 2], intervalMinMs: [32769: 100, 32770: 2000]))
        check(f.subscription?.intervalMs(.gga) == 250, "requested 100 ms is raised to the 250 ms floor")
        check(f.subscription?.intervalMs(.rmc) == 2000, "requested 2000 ms honoured")
        var gga = 0, rmc = 0
        var ms: UInt64 = 10_000
        while ms <= 14_000 {   // 4 s in 50 ms ticks, fix always fresh
            let due = f.poll(nowMs: ms, fix: full, now: t0)
            gga += due.filter { $0 == .gga }.count
            rmc += due.filter { $0 == .rmc }.count
            ms += 50
        }
        check(gga == 17, "GGA every 250 ms over 4 s: 17 (got \(gga))")
        check(rmc == 3, "RMC every 2000 ms over 4 s: 3 (got \(rmc))")

        var d = LocationFeed()
        d.settingEnabled = true
        d.declared = [.gga]
        d.apply(.start(id: 0xFFFA, feed: "location", selectors: [1], intervalMinMs: [:]))
        check(d.poll(nowMs: 0, fix: full, now: t0) == [.gga], "first poll after Start sends at once")
        check(d.poll(nowMs: 999, fix: full, now: t0).isEmpty, "999 ms: inside the default 1000 ms interval")
        check(d.poll(nowMs: 1000, fix: full, now: t0) == [.gga], "1000 ms: due")
        d.apply(.start(id: 0xFFFA, feed: "location", selectors: [1], intervalMinMs: [:]))
        check(d.poll(nowMs: 1001, fix: full, now: t0) == [.gga], "a new Start restarts the per-sentence clocks")
        check(LocationFeed.defaultIntervalMs == 1000 && LocationFeed.floorIntervalMs == 250, "default 1000 ms, floor 250 ms")
    }

    section("LocationFeed — fix freshness")
    do {
        var f = LocationFeed()
        f.settingEnabled = true
        f.declared = [.gga, .rmc]
        f.apply(.start(id: 0xFFFA, feed: "location", selectors: [1, 2], intervalMinMs: [:]))
        check(f.poll(nowMs: 0, fix: full, now: t0.addingTimeInterval(3.0)) == [.gga, .rmc], "fix exactly 3 s old is sent")
        check(f.poll(nowMs: 1000, fix: full, now: t0.addingTimeInterval(3.001)).isEmpty && f.staleRefused == 1, "fix older than 3 s is refused")
        check(f.poll(nowMs: 1050, fix: full, now: t0.addingTimeInterval(3.05)).isEmpty && f.staleRefused == 1, "a refusal consumes the slot: counted once per interval")
        check(f.poll(nowMs: 2000, fix: nil, now: t0).isEmpty && f.noFix == 1, "no fix: nothing sent, counted")
        var bad = full
        bad.latitude = 91
        check(f.poll(nowMs: 3000, fix: bad, now: t0).isEmpty && f.noFix == 2, "out-of-range fix is treated as no fix")
        check(f.poll(nowMs: 4000, fix: full, now: t0) == [.gga, .rmc], "fresh fix resumes sending")
        check(LocationFeed.maxFixAge == 3, "limit is 3 s")
    }

    section("Location sources — fixed point")
    do {
        let s = FixedLocationSource(spec: "37.3349,-122.00902")
        let fx = s?.currentFix(now: t0)
        check(fx?.latitude == 37.3349 && fx?.longitude == -122.00902 && fx?.speedMps == 0 && fx?.headingDeg == 0 && fx?.time == t0,
              "lat,lon: speed and heading default to 0; fix time = now")
        let m = FixedLocationSource(spec: " 48.1 , 11.5 , 13.9 , 450 ")
        check(m?.speedMps == 13.9 && m?.headingDeg == 90 && m?.kind == .fixed, "lat,lon,speed,heading; heading normalised")
        check(m?.summary == "fixed 48.1,11.5,13.9,90.0", "summary")
        for bad in ["", "1", "1,2,3", "91,0", "0,181", "0,0,-1,0", "a,b", "1,2,3,4,5", "nan,0"] {
            check(FixedLocationSource(spec: bad) == nil, "refused: '\(bad)'")
        }
    }

    section("Location sources — NMEA / GPX track and replay")
    do {
        func fixAt(_ lat: Double, _ lon: Double, _ sec: Double, speed: Double? = nil, heading: Double? = nil) -> GPSFix {
            GPSFix(latitude: lat, longitude: lon, altitudeM: 100, speedMps: speed, headingDeg: heading, hdop: 1.0, satellites: 9,
                   time: Date(timeIntervalSince1970: 1_796_646_000 + sec))
        }
        let a = fixAt(48.0, 11.0, 0, speed: 5, heading: 0), b = fixAt(48.001, 11.0, 10, speed: 5, heading: 0)
        let text = [NMEA.gga(a), NMEA.rmc(a), "garbage line", "$GPGGA,bad*00", NMEA.rmc(b), NMEA.gga(b)].joined()
        let track = try? LocationTrack.parse(text: text)
        check(track?.format == .nmea && track?.points.count == 2, "GGA + RMC of one time merge into one point; bad lines skipped")
        check(track?.duration == 10, "duration from the time fields")
        check(track?.points.first?.altitudeM == 100 && track?.points.first?.satellites == 9 && track?.points.first?.headingDeg == 0, "merged fields")
        check(abs((track?.points.first?.speedMps ?? 0) - 5) < 0.06, "RMC speed (knots, one decimal) back to m/s")
        check(abs((track?.sample(at: 5)?.latitude ?? 0) - 48.0005) < 1e-9, "linear interpolation at the midpoint")
        check(track?.sample(at: -1)?.latitude == 48.0 && track?.sample(at: 99)?.latitude == track?.points.last?.latitude, "clamped at both ends")
        check((try? LocationTrack.parse(text: "nothing here\n")) == nil, "a file with no usable sentence is refused")

        let gpx = """
        <?xml version="1.0"?><gpx version="1.1"><trk><trkseg>
        <trkpt lat="48.0" lon="11.0"><ele>500</ele><time>2026-12-07T10:00:00Z</time></trkpt>
        <trkpt lat="48.0" lon="11.001"><ele>510</ele><time>2026-12-07T10:00:10Z</time></trkpt>
        <trkpt lat="95" lon="11.0"><time>2026-12-07T10:00:20Z</time></trkpt>
        </trkseg></trk></gpx>
        """
        let g = try? LocationTrack.parse(text: gpx)
        check(g?.format == .gpx && g?.points.count == 2 && g?.duration == 10, "GPX trkpt with times; out-of-range point skipped")
        check(abs((g?.points.first?.headingDeg ?? 0) - 90) < 0.01, "heading derived from the segment (due east)")
        let dist = Geo.distanceM(48.0, 11.0, 48.0, 11.001)
        check(abs((g?.points.first?.speedMps ?? 0) - dist / 10) < 1e-9 && dist > 70 && dist < 80, "speed derived from distance / time")
        check(g?.sample(at: 5)?.altitudeM == 505, "altitude interpolated")
        let untimed = try? LocationTrack.parse(text: "<gpx><wpt lat=\"1\" lon=\"2\"/><wpt lat=\"1\" lon=\"3\"/><wpt lat=\"1\" lon=\"4\"/></gpx>")
        check(untimed?.points.map(\.t) == [0, 1, 2], "GPX without times: 1 s apart")

        if let g {
            let loop = FileReplayLocationSource(path: "/x.gpx", track: g)
            check(loop.currentFix(now: t0) == nil, "no fix before start")
            loop.start(at: t0)
            let mid = loop.currentFix(now: t0.addingTimeInterval(5))
            check(abs((mid?.longitude ?? 0) - 11.0005) < 1e-9 && mid?.time == t0.addingTimeInterval(5), "replay: position at t=5, fix time = now")
            let wrapped = loop.currentFix(now: t0.addingTimeInterval(15))
            check(abs((wrapped?.longitude ?? 0) - 11.0005) < 1e-9 && wrapped?.time == t0.addingTimeInterval(15), "looping replay wraps and stays current")
            let once = FileReplayLocationSource(path: "/x.gpx", track: g, loops: false)
            once.start(at: t0)
            let done = once.currentFix(now: t0.addingTimeInterval(60))
            check(done?.longitude == 11.001 && done?.time == t0.addingTimeInterval(10), "finished replay holds the last point at its own end time")
            var f = LocationFeed()
            f.settingEnabled = true
            f.declared = [.gga]
            f.apply(.start(id: 0xFFFA, feed: "location", selectors: [1], intervalMinMs: [:]))
            check(f.poll(nowMs: 0, fix: done, now: t0.addingTimeInterval(60)).isEmpty && f.staleRefused == 1, "…which the feed refuses as stale")
            loop.stop()
            check(loop.currentFix(now: t0) == nil && loop.kind == .file && loop.summary == "file /x.gpx", "stop; kind; summary")
        }
        let tmp = NSTemporaryDirectory() + "l10-\(UUID().uuidString).nmea"
        try? text.write(toFile: tmp, atomically: true, encoding: .utf8)
        check((try? FileReplayLocationSource(path: tmp))?.track.points.count == 2, "file source loads an NMEA file from disk")
        try? FileManager.default.removeItem(atPath: tmp)
        check((try? FileReplayLocationSource(path: tmp)) == nil, "missing file is refused")
    }

    section("Emitter — location lines only when the setting is on")
    do {
        check(YamlEmit.locationSentenceNames == ["gga", "rmc"], "vocabulary: gga, rmc")
        check(YamlEmit.locationSentences(enabled: false, selected: ["gga", "rmc"]).isEmpty, "setting off → no sentences")
        check(YamlEmit.locationBlock(YamlEmit.locationSentences(enabled: false, selected: ["gga", "rmc"])) == "", "setting off → no iapConfig.location block")
        check(YamlEmit.metadataAddLine([]) == "", "no opt-in row → no add line")
        check(YamlEmit.locationSentences(enabled: true, selected: ["rmc", "gga"]) == ["gga", "rmc"], "canonical order")
        check(YamlEmit.locationSentences(enabled: true, selected: ["RMC", "gsv", "x]: y"]) == ["rmc"], "unknown / hostile names never reach the document")
        check(YamlEmit.locationSentences(enabled: true, selected: []).isEmpty, "setting on with no sentence → nothing declared")
        check(YamlEmit.locationBlock(["gga", "rmc"]) == "  location:\n    sentences: [gga, rmc]\n", "iapConfig.location block")
        check(YamlEmit.locationBlock(["rmc"]) == "  location:\n    sentences: [rmc]\n", "single sentence")
        check(YamlEmit.metadataAddLine(["location"]) == "  add: [location]\n", "metadata.add line")
        let cp = CarPlayExtensions()
        check(cp.provideGPS == false && cp.gpsSentences == ["gga", "rmc"], "profile default: off, both sentences preselected")
        check(Feature.powertrain.exclusiveKeys(on: .carPlay).contains("provideGPS")
                && Feature.powertrain.exclusiveKeys(on: .carPlay).contains("gpsSentences"), "keys registered under powertrain ▸ CarPlay")
        var doc = VehicleProfileDocument()
        doc.vehicle.carPlay.provideGPS = true
        doc.vehicle.carPlay.gpsSentences = ["rmc"]
        if let data = try? VehicleProfileDocument.encode(doc), let back = try? VehicleProfileDocument.decode(data) {
            check(back.vehicle.carPlay.provideGPS && back.vehicle.carPlay.gpsSentences == ["rmc"], "profile document round trip")
        } else {
            check(false, "profile document round trip")
        }
        let old = #"{"schemaVersion":1,"vehicle":{"carPlay":{"metadataTier":"proven"}}}"#
        if let back = try? VehicleProfileDocument.decode(Data(old.utf8)) {
            check(back.vehicle.carPlay.provideGPS == false && back.vehicle.carPlay.gpsSentences == ["gga", "rmc"], "pre-L10 document imports with the setting off")
        } else {
            check(false, "pre-L10 document imports")
        }
    }

    section("OCBMClient.sendIap — CH_IAP_TX framing; dropped unless subscribed")
    do {
        let box = SyntheticOCBMBox()
        let idle = OCBMClient(transport: box)
        let dropped = Mutex<Bool?>(nil)
        idle.sendIap(id: 0xFFFB, body: [1, 2, 3]) { ok in dropped.withLock { $0 = ok } }
        check(waitUntil(1.0) { dropped.withLock { $0 } == false }, "not subscribed: completion(false)")
        check(box.iapTxPayloads.isEmpty, "not subscribed: nothing written")

        let c = l10Connected(box)
        let wrote = Mutex<Bool?>(nil)
        let body = IAP2Encode.locationInformation(sentences: ["$GPGGA,x*00\r\n"]) ?? []
        c.sendIap(id: 0xFFFB, body: body) { ok in wrote.withLock { $0 = ok } }
        check(waitUntil(1.0) { wrote.withLock { $0 } == true }, "subscribed: completion(true)")
        check(box.iapTxPayloads == [[0xFF, 0xFB] + body], "payload = [msg id u16 BE][TLV body]")
        let frame = box.snapshot.received.last { $0.channel == OCBM.chIapTx }
        check(frame?.flags == OCBM.fSom | OCBM.fEom, "one whole frame (SOM|EOM)")
        c.sendIap(id: 0xA101, body: [])
        check(waitUntil(1.0) { box.iapTxPayloads.count == 2 }, "empty body is sent")
        check(box.iapTxPayloads.last == [0xA1, 0x01], "empty body: the id alone")
        let big = Mutex<Bool?>(nil)
        c.sendIap(id: 0xFFFB, body: [UInt8](repeating: 0, count: OCBM.maxPayload - 1)) { ok in big.withLock { $0 = ok } }
        check(waitUntil(1.0) { big.withLock { $0 } == false } && box.iapTxPayloads.count == 2, "body over the frame budget is refused")
        c.disconnect()
        let after = Mutex<Bool?>(nil)
        c.sendIap(id: 0xFFFB, body: body) { ok in after.withLock { $0 = ok } }
        check(waitUntil(1.0) { after.withLock { $0 } == false } && box.iapTxPayloads.count == 2, "after disconnect: dropped")
    }

    section("L10 end to end — scripted iapStart / iapStop / iapTxResult over the synthetic box")
    do {
        let box = SyntheticOCBMBox()
        // The box's TxGate rule for an accessory-feed data id: sent only between Start and Stop.
        let started = Mutex<Bool>(false)
        box.iapTxVerdict = { id, _ in
            guard id == 0xFFFB else { return "not_declared" }
            return started.withLock { $0 } ? "" : "not_started"
        }
        let c = l10Connected(box)
        let svc = LocationFeedService(runsTimer: false)
        svc.attach { [weak c] id, body, done in
            guard let c else { done(false); return }
            c.sendIap(id: id, body: body, completion: done)
        }
        // The app's CH_METADATA path: seam deframe, JSON marker, IapFeedRecord.
        let deframer = Mutex<MetaSeamDeframer>(MetaSeamDeframer())
        let records = Mutex<Int>(0)
        c.onMetadata = { chunk in
            for (marker, payload) in deframer.withLock({ $0.push(chunk) }) where marker == 0x02 {
                if let r = IapFeedRecord.parse(json: Data(payload)) {
                    svc.apply(r)
                    records.withLock { $0 += 1 }
                }
            }
        }
        func feed() -> LocationFeed { svc.snapshot().feed }
        let src = FixedLocationSource(latitude: 37.3349, longitude: -122.00902, speedMps: 10, headingDeg: 90)
        svc.setSource(src)
        check(svc.json()["source"] as? String == "fixed 37.3349,-122.00902,10.0,90.0", "get gps: source")

        check(svc.tick(nowMs: 0, now: t0).isEmpty && box.iapTxPayloads.isEmpty, "idle: nothing sent")
        started.withLock { $0 = true }
        box.playIapStartLocation(selectors: [1, 2], intervalMinMs: [32769: 500])
        check(waitUntil(2.0) { feed().isSubscribed }, "scripted iapStart → subscribed")
        check(svc.tick(nowMs: 0, now: t0).isEmpty && box.iapTxPayloads.isEmpty, "setting off (default): subscribed but nothing sent")
        check(svc.json()["setting"] as? Bool == false && svc.json()["subscribed"] as? Bool == true, "get gps: setting false, subscribed true")

        svc.setSetting(enabled: true, sentences: ["gga", "rmc"])
        svc.setFeedEnabled(false)
        check(svc.tick(nowMs: 0, now: t0).isEmpty && box.iapTxPayloads.isEmpty, "gps off: nothing sent")
        svc.setFeedEnabled(true)
        let first = svc.tick(nowMs: 0, now: t0)
        check(first.count == 2, "setting on, feed on: GGA and RMC due")
        check(waitUntil(2.0) { box.iapTxPayloads.count == 2 }, "two CH_IAP_TX messages reached the box")
        let fx = src!.currentFix(now: t0)!
        check(box.iapTxPayloads.first == [0xFF, 0xFB] + (IAP2Encode.locationInformation(sentences: [NMEA.gga(fx)]) ?? []),
              "message 1 = 0xFFFB + TLV(GGA)")
        check(box.iapTxPayloads.last == [0xFF, 0xFB] + (IAP2Encode.locationInformation(sentences: [NMEA.rmc(fx)]) ?? []),
              "message 2 = 0xFFFB + TLV(RMC)")
        check(waitUntil(2.0) { feed().ok == 2 }, "two iapTxResult ok counted")
        check(feed().sent == 2 && feed().fail == 0 && feed().lastSentence == NMEA.rmc(fx), "sent 2, fail 0, last sentence = RMC")

        check(svc.tick(nowMs: 400, now: t0.addingTimeInterval(0.4)).isEmpty, "400 ms: nothing due (GGA 500 ms, RMC 1000 ms)")
        check(svc.tick(nowMs: 500, now: t0.addingTimeInterval(0.5)).count == 1, "500 ms: GGA only")
        check(svc.tick(nowMs: 1000, now: t0.addingTimeInterval(1.0)).count == 2, "1000 ms: GGA and RMC")
        check(waitUntil(2.0) { feed().ok == 5 }, "five results counted")

        let j = svc.json(now: t0.addingTimeInterval(1.0))
        check(j["subscribed"] as? Bool == true && j["selectors"] as? [Int] == [1, 2], "get gps: subscribed, selectors")
        check((j["intervals"] as? [String: Int]) == ["gga": 500, "rmc": 1000], "get gps: intervals")
        check((j["intervalMinMs"] as? [String: Int]) == ["32769": 500], "get gps: requested minimum intervals")
        check(j["sent"] as? Int == 5 && j["ok"] as? Int == 5 && j["fail"] as? Int == 0, "get gps: sent / ok / fail")
        check((j["lastSentence"] as? String)?.hasPrefix("$GPRMC,") == true && j["simulated"] as? Bool == true, "get gps: lastSentence, simulated")
        check(JSONSerialization.isValidJSONObject(j), "get gps serialises")

        // A stale source: nothing is written.
        svc.setSource(FileReplayLocationSource(path: "/t", track: LocationTrack(format: .nmea, points: [
            .init(t: 0, latitude: 1, longitude: 2), .init(t: 1, latitude: 1, longitude: 2.001)]), loops: false))
        let n = box.iapTxPayloads.count
        check(svc.tick(nowMs: 5000, now: Date().addingTimeInterval(60)).isEmpty && feed().staleRefused == 1, "stale fix refused by the service")
        pump(0.05)
        check(box.iapTxPayloads.count == n, "…and nothing reached the box")
        svc.setSource(src)

        box.playIapStopLocation()
        started.withLock { $0 = false }
        check(waitUntil(2.0) { !feed().isSubscribed }, "scripted iapStop → idle")
        check(svc.tick(nowMs: 9000, now: t0).isEmpty && box.iapTxPayloads.count == n, "idle after Stop: nothing sent")
        check(feed().lastIdleCause == .stop && feed().stops == 1, "idle cause recorded")

        // The box refuses (its gate was rebuilt): the host follows.
        box.playIapStartLocation(selectors: [2])
        check(waitUntil(2.0) { feed().isSubscribed }, "second Start")
        check(svc.tick(nowMs: 20_000, now: t0).count == 1, "RMC only (selector 2)")
        check(waitUntil(2.0) { feed().fail == 1 }, "box verdict not_started counted as fail")
        check(!feed().isSubscribed && feed().lastIdleCause == .boxRefused && feed().lastFailWhy == "not_started", "not_started → idle")

        // Session teardown / link loss.
        started.withLock { $0 = true }
        box.playIapStartLocation(selectors: [1])
        check(waitUntil(2.0) { feed().isSubscribed }, "third Start")
        box.playMetaJSON(SessionStateRecord(session: 1, rawEvent: "teardown").jsonLine)
        box.drain(); pump(0.05)
        check(feed().isSubscribed, "sessionState is not an accessory-feed record")
        svc.reset(.sessionTeardown)
        check(!feed().isSubscribed && feed().lastIdleCause == .sessionTeardown, "session teardown → idle")
        box.playIapStartLocation(selectors: [1])
        check(waitUntil(2.0) { feed().isSubscribed }, "fourth Start")
        let before = box.iapTxPayloads.count
        c.disconnect()
        check(svc.tick(nowMs: 30_000, now: t0).count == 1, "subscribed, client disconnected: the feed still hands the sentence to the sender")
        check(waitUntil(2.0) { feed().writeFailed == 1 }, "…the client drops it: write failure counted")
        check(box.iapTxPayloads.count == before && feed().sent == 6, "nothing reached the box; sent unchanged")
        svc.detach()
        check(!feed().isSubscribed && feed().lastIdleCause == .linkDown, "detach → idle (link down)")
        check(records.withLock { $0 } >= 11, "records came through the CH_METADATA seam (\(records.withLock { $0 }))")
    }
}
