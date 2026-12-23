// Host diagnostics (HostDiagnostics.swift): route-guidance watchdog, `get box` daemon keys, touch
// contact log, control verb log, focus-click setting.
// Entry point: `runHostDiagnosticsTests()`, called from tests/main.swift.

import Foundation

private let ids5200: [Int] = [0x5000, 0x5002, 0x5200, 0x5203, 0x4154, 0xFFFB]

private func pw(_ text: String, _ date: Date) -> VDPState.PhoneWrite {
    VDPState.PhoneWrite(text: text, status: 0, count: 1, date: date)
}

private func watchdogTests() {
    section("RouteGuidanceWatchdog")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    var w = RouteGuidanceWatchdog()
    check(!w.identified(sent: [0x5000, 0x4154], now: t0) && !w.armed, "Identify without 0x5200: no request")
    check(w.identified(sent: ids5200, now: t0) && w.armed && w.requestedAt == t0, "Identify with 0x5200: request at accept time")
    check(w.evaluate(now: t0 + 30, routeSignalSince: nil) == nil && !w.stalled,
          "first session, no route signal: no stall")
    let sig = t0 + 2
    check(w.evaluate(now: t0 + 11, routeSignalSince: sig) == nil, "signal at +2 s: not stalled before signal+10 s")
    let line = w.evaluate(now: t0 + 12, routeSignalSince: sig)
    check(line?.hasPrefix(RouteGuidanceWatchdog.stallLine) == true && w.stalled, "signal +10 s, no record: stall line")
    check(w.evaluate(now: t0 + 20, routeSignalSince: sig) == nil, "stall logged once per request")
    check(w.routeGuidanceRecord(now: t0 + 25)?.contains("after stall") == true && !w.stalled && w.firstRecordAt == t0 + 25,
          "record after stall: stalled clears, firstRecordAt set, one line")
    check(w.routeGuidanceRecord(now: t0 + 26) == nil && w.firstRecordAt == t0 + 25, "later records keep firstRecordAt")

    // Session with guidance closed by a reset (box drop); next session gets none.
    w.reset(now: t0 + 100)
    check(w.previousSessionHadGuidance && !w.armed && w.requestedAt == nil, "reset keeps 'previous session had guidance'")
    w.identified(sent: ids5200, now: t0 + 140)
    check(w.evaluate(now: t0 + 149.9, routeSignalSince: nil) == nil, "previous had guidance: nothing before 10 s")
    let l2 = w.evaluate(now: t0 + 150, routeSignalSince: nil)
    check(l2?.contains("previous session had guidance") == true && w.stalled, "previous had guidance: stall at 10 s")
    let snap = w.snapshot
    check(snap["stalled"] as? Bool == true && snap["firstRecordAt"] is NSNull && snap["requestedAt"] is String,
          "snapshot: requestedAt string, firstRecordAt null, stalled true")
    // That session had none → the next one is not flagged on history alone.
    w.reset(now: t0 + 200)
    check(!w.previousSessionHadGuidance, "a session without guidance clears the history flag")
    w.identified(sent: ids5200, now: t0 + 210)
    check(w.evaluate(now: t0 + 300, routeSignalSince: nil) == nil, "no history, no signal: no stall")
    check(w.routeGuidanceRecord(now: t0 + 301) == nil && !w.stalled, "record without stall: no line")
    // Re-Identify within a session closes the previous request.
    w.identified(sent: ids5200, now: t0 + 400)
    check(w.previousSessionHadGuidance && w.firstRecordAt == nil, "re-Identify: history from the closed request")

    section("RouteGuidanceWatchdog — route signal from VDP phone writes")
    let e = t0 + 1000
    check(RouteGuidanceWatchdog.routeSignalSince([:], notBefore: e) == nil, "no writes: no signal")
    check(RouteGuidanceWatchdog.routeSignalSince([261: pw("2 (Loading)", e + 1)], notBefore: e) == nil, "Loading: no signal")
    check(RouteGuidanceWatchdog.routeSignalSince([261: pw("3 (Active)", e + 1)], notBefore: e) == e + 1, "SharingState Active")
    check(RouteGuidanceWatchdog.routeSignalSince([261: pw("3 (Active)", e - 1)], notBefore: e) == nil,
          "Active written before the session epoch: ignored")
    check(RouteGuidanceWatchdog.routeSignalSince([271: pw("Apple Maps", e + 3), 261: pw("3 (Active)", e + 5)], notBefore: e) == e + 3,
          "app name known: earliest signal")
    check(RouteGuidanceWatchdog.routeSignalSince([271: pw(" ", e + 3), 262: pw("true", e + 1)], notBefore: e) == nil,
          "UserEnabled only / empty app name: no signal (2026-12-08 13:20 pattern)")
}

private func boxTests() {
    section("get box — daemons")
    let d = BoxSnapshotFields.daemons(ocbmd: true, iap2d: false, airplayd: true, carplayWireless: true)
    check(d["iap2d"] as? Bool == false, "old key iap2d kept")
    check(d["iap2dWired"] as? Bool == false && d["iap2dWiredOnly"] as? Bool == true, "iap2d labelled wired-only")
    check(d["ocbmd"] as? Bool == true && d["airplayd"] as? Bool == true && d["carplayWireless"] as? Bool == true, "other daemons")
    check(BoxSnapshotFields.daemons(ocbmd: true, iap2d: true, airplayd: false, carplayWireless: false)["iap2dWired"] as? Bool == true,
          "iap2dWired follows iap2d")
}

private func touchLogTests() {
    section("TouchContactLog")
    var t = TouchContactLog()
    let s = t.note(lane: "single", id: 0, phase: .down, x: 0.27, y: 0.861, origin: .focusClick)
    check(s == "touch start #1 origin=focus click single id=0 x=0.2700 y=0.8610", "start line")
    check(t.note(lane: "single", id: 0, phase: .move, x: 0.3, y: 0.8, origin: .mouse) == nil, "move: no line")
    let e = t.note(lane: "single", id: 0, phase: .up, x: 0.3, y: 0.8, origin: .mouse)
    check(e == "touch end #1 origin=focus click single id=0 x=0.3000 y=0.8000", "end keeps the start's origin")
    _ = t.note(lane: "two", id: 0, phase: .down, x: 0.4, y: 0.5, origin: .benchGesture)
    _ = t.note(lane: "two", id: 1, phase: .down, x: 0.5, y: 0.5, origin: .benchGesture)
    check(t.note(lane: "two", id: 1, phase: .up, x: 0.5, y: 0.5, origin: .mouse)?.contains("#3 origin=bench gesture two id=1") == true,
          "two-finger contacts tracked per id")
    check(t.note(lane: "single", id: 0, phase: .up, x: 0, y: 0, origin: .benchTap)?.hasPrefix("touch end #? origin=bench tap") == true,
          "end without start: current origin, #?")
    check(TouchOrigin.benchTap.rawValue == "bench tap" && TouchOrigin.mouse.rawValue == "mouse", "origin names")
}

private func verbLogTests() {
    section("ControlVerbLog")
    check(ControlVerbLog.line("tap 2700 8610") == "ctrl <- tap 2700 8610", "verb + args")
    check(ControlVerbLog.line("key home\n") == "ctrl <- key home", "`key` is a verb, not a secret")
    check(ControlVerbLog.line("set wifipassword hunter2") == "ctrl <- set wifipassword <redacted>", "password value redacted")
    check(ControlVerbLog.line("set psk abc def") == "ctrl <- set psk <redacted> def", "only the value token")
    let long = ControlVerbLog.line("veh set chargingParameterJSON " + String(repeating: "x", count: 1000))
    check(long.count < ControlVerbLog.maxLength + 30 && long.contains("chars)"), "long line capped")
}

private func focusClickTests() {
    section("FocusClickPolicy")
    let d = UserDefaults(suiteName: "carlink.tests.focusclick.\(UUID().uuidString)")!
    check(FocusClickPolicy.passes(d), "never set: pass (behaviour before the setting)")
    FocusClickPolicy.set(false, d)
    check(!FocusClickPolicy.passes(d), "off: swallow")
    FocusClickPolicy.set(true, d)
    check(FocusClickPolicy.passes(d), "on: pass")
    check(FocusClickPolicy.parse("ON") == true && FocusClickPolicy.parse("off") == false && FocusClickPolicy.parse("x") == nil,
          "parse on/off")
}

/// The iAP2 0x4300 / 0x4301 lever: settings, pushed block, `set startsession.*`, adapter records.
private func startSessionTests() {
    section("CarPlayStartSession lever — settings and pushed block")
    let off = UltraProbeOptions()
    check(!off.startSessionWired && !off.startSessionWireless && !off.startSessionMutualAuth && !off.startSessionThemeAssets
            && off.startSessionSecurityType == -1
            && off.startSessionSourceVersion.isEmpty && off.startSessionSDKVersion.isEmpty && off.startSessionYAML.isEmpty,
          "defaults: everything off, nothing pushed")
    let d = UltraDisplay(uuid: "m", widthPixels: 1920, heightPixels: 720, widthMm: 300, heightMm: 110)
    check(UltraProbe.pushedYAML(vdp: false, options: off, main: d, alt: nil).isEmpty, "default options push no document text")

    var o = UltraProbeOptions()
    // Values without an arm: stored, not pushed.
    check(o.setStartSession(option: "mutualauth", value: "on") && o.setStartSession(option: "sourceVersion", value: "950.7.1")
            && o.startSessionMutualAuth && o.startSessionSourceVersion == "950.7.1" && o.startSessionYAML.isEmpty,
          "values without wired/wireless are stored and not pushed")
    check(o.setStartSession(option: "mutualauth", value: "off") && o.setStartSession(option: "sourceversion", value: "none")
            && o == off, "off / none restore the defaults")
    check(o.setStartSession(option: "wired", value: "on")
            && o.startSessionYAML == "carplay_start_session:\n  wired: true\n  wireless: false\n  mutual_auth: false\n  theme_assets: false\n",
          "wired on: the block with every other value at its default")
    check(UltraProbe.pushedYAML(vdp: false, options: o, main: d, alt: nil) == o.startSessionYAML, "the block is the only text pushed")
    check(o.setStartSession(option: "wired", value: "off") && o.setStartSession(option: "wireless", value: "true")
            && o.startSessionYAML.hasPrefix("carplay_start_session:\n  wired: false\n  wireless: true\n"), "wireless on alone")
    // Everything on equals the fixture the adapter's tests parse.
    check(o.setStartSession(option: "wired", value: "1") && o.setStartSession(option: "sourceversion", value: "950.7.1")
            && o.setStartSession(option: "sdkversion", value: "19.0") && o.setStartSession(option: "mutualauth", value: "yes")
            && o.setStartSession(option: "themeassets", value: "on") && o.setStartSession(option: "securitytype", value: "2")
            && o.startSessionSecurityType == 2, "every option accepts a value")
    let path = "../../crates/vendor/receiver/tests/fixtures_vdp/pushed_start_session.yaml"
    if ProcessInfo.processInfo.environment["OCBM_WRITE_FIXTURES"] == "1" {
        FileManager.default.createFile(atPath: path, contents: Data(o.startSessionYAML.utf8))
    }
    let file = FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    check(file != nil && o.startSessionYAML == file, "everything on equals crates/…/fixtures_vdp/pushed_start_session.yaml")
    // Refused values change nothing.
    let before = o
    check(!o.setStartSession(option: "wired", value: "maybe") && !o.setStartSession(option: "sourceversion", value: "a b")
            && !o.setStartSession(option: "sdkversion", value: String(repeating: "x", count: 65))
            && !o.setStartSession(option: "securitytype", value: "256") && !o.setStartSession(option: "securitytype", value: "wpa2")
            && !o.setStartSession(option: "port", value: "5000") && o == before, "an unknown option or refused value changes nothing")
        var sec = before
        check(sec.setStartSession(option: "securitytype", value: "none") && sec.startSessionSecurityType == -1
                && !sec.startSessionYAML.contains("security_type"), "securitytype none: the sub-parameter is absent")
    var q = UltraProbeOptions()
    q.startSessionWireless = true
    q.startSessionSourceVersion = "a\"b\\c"
    check(q.startSessionYAML.contains("  source_version: \"a\\\"b\\\\c\"\n"), "a quote or backslash is escaped")
    q.startSessionSourceVersion = "has space"
    check(!q.startSessionYAML.contains("source_version"), "a stored value the adapter would refuse is left out")
    // Persistence.
    let data = (try? JSONEncoder().encode(o)) ?? Data()
    check((try? JSONDecoder().decode(UltraProbeOptions.self, from: data)) == o, "the lever survives an encode/decode round trip")
    check((try? JSONDecoder().decode(UltraProbeOptions.self, from: Data(#"{"uiSync":true}"#.utf8)))?.startSessionWired == false,
          "stored options from before the lever decode with it off")
    check(UltraProbeOptions.startSessionOptions == ["wired", "wireless", "sourceversion", "sdkversion", "securitytype", "mutualauth", "themeassets"],
          "set startsession.* option names")

    section("CarPlayStartSession lever — adapter records")
    func record(_ json: String) -> StartSessionRecord? {
        ((try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]).flatMap(StartSessionRecord.init(object:))
    }
    // The exact strings the adapter's tests pin (iap2-core session.rs).
    let rx = record(#"{"kind":"carPlayAvailability","arm":"usb","wired":{"available":true,"id":"000081500001343C2EC0401C"},"wireless":{"available":true,"id":"64:31:35:8c:29:69"},"themeAssets":null,"bytes":69}"#)
    check(rx?.line == #"RX 0x4300 CarPlayAvailability [usb] wired{available=1 id="000081500001343C2EC0401C"} wireless{available=1 id="64:31:35:8c:29:69"} (69 B)"#
            && rx?.title == "RX 0x4300 CarPlayAvailability" && rx?.arm == "usb", "carPlayAvailability: the recorded wired 0x4300")
    let rxTheme = record(#"{"kind":"carPlayAvailability","arm":"bt","wired":null,"wireless":{"available":false},"themeAssets":{"available":true},"unknown":{"3":"0005000001","0.7":"beef"},"bytes":27}"#)
    check(rxTheme?.line == "RX 0x4300 CarPlayAvailability [bt] wired{-} wireless{available=0} themeAssets{available=1} unknown{0.7=beef 3=0005000001} (27 B)",
          "carPlayAvailability: theme assets group and unknown parameters")
    check(record(#"{"kind":"carPlayAvailability","arm":"bt","error":"undecodable","bytes":5}"#)?.line == "RX 0x4300 CarPlayAvailability [bt] undecodable (5 B)",
          "carPlayAvailability: undecodable body")
    let tx = record(#"{"kind":"carPlayStartSession","arm":"usb","sent":true,"ip":"fe80::a8bb:ccff:fedd:ee02","port":5000,"deviceId":"AA:BB:CC:DD:EE:01","publicKey":"dd52a0b0-5435-42ea-99dc-0a6b96bb433b","sourceVersion":"320.17","asset":"","mutualAuth":false,"bytes":116}"#)
    check(tx?.line == "TX 0x4301 CarPlayStartSession [usb] ip=fe80::a8bb:ccff:fedd:ee02 port=5000 device_id=AA:BB:CC:DD:EE:01 "
            + "pk=dd52a0b0-5435-42ea-99dc-0a6b96bb433b src=320.17 asset=- (116 B)" && tx?.sent == true && tx?.title == "TX 0x4301 CarPlayStartSession",
          "carPlayStartSession sent, wired")
    let txBT = record(#"{"kind":"carPlayStartSession","arm":"bt","sent":true,"ip":"fe80::1","port":5000,"deviceId":"A2:00:00:00:00:01","publicKey":"p","sourceVersion":"950.7.1","asset":"44C9FA31EC:985","mutualAuth":true,"bytes":150,"sdkVersion":"19.0","ssid":"CarLink-b0df","channel":36}"#)
    check(txBT?.line == "TX 0x4301 CarPlayStartSession [bt] ip=fe80::1 port=5000 device_id=A2:00:00:00:00:01 pk=p src=950.7.1 asset=44C9FA31EC:985 "
            + #"ssid="CarLink-b0df" ch=36 sec=- sdk=19.0 mutual_auth=1 (150 B)"#, "carPlayStartSession sent, wireless with asset and mutual auth")
    let no = record(#"{"kind":"carPlayStartSession","arm":"usb","sent":false,"reason":"no address (no link-local address on \"ncm0\")"}"#)
    check(no?.line == #"0x4301 CarPlayStartSession [usb] not sent: no address (no link-local address on "ncm0")"# && no?.sent == false
            && no?.title == "0x4301 not sent", "carPlayStartSession not sent: the reason")
    check(record(#"{"kind":"nowPlaying"}"#) == nil && StartSessionRecord.kinds == ["carPlayAvailability", "carPlayStartSession"],
          "other kinds are not start-session records")
}

func runHostDiagnosticsTests() {
    startSessionTests()
    watchdogTests()
    boxTests()
    touchLogTests()
    verbLogTests()
    focusClickTests()
}
