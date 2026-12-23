// uiSync (cluster control) responder: the captured phone RESET (tests/fixtures/uisync_reset.bin,
// iPhone `asyn`/`comm`, 173 B), the state machine, reply framing, theme layout resolution.

import Foundation

private func frame(_ header: [String: Any]) -> [UInt8] {
    UISync.encode(panel: [OPACKPair(key: .string("displayUUID"), value: .string("Cluster_Display"))], header: header)
}

private func command(psn: Int64, _ type: UISync.Command, _ data: [String: Any], noAck: Bool = false) -> [UInt8] {
    var h: [String: Any] = ["type": Int64(2), "ssn": Int64(1), "psn": psn,
                            "data": Data(UISync.bplist(["type": type.rawValue, "data": data]))]
    if noAck { h["noAck"] = true }
    return frame(h)
}

func runUISyncTests() {
    section("uiSync — captured phone RESET")
    let raw = FileManager.default.contents(atPath: "tests/fixtures/uisync_reset.bin").map(Array.init) ?? []
    check(raw.count == 173, "fixture uisync_reset.bin 173 B")
    let f = UISync.decode(raw)
    check(f?.type == .reset && UISync.int(f?.header["version"]) == 4 && UISync.int(f?.header["ssn"]) == 1
            && UISync.int(f?.header["psn"]) == 1 && (f?.header["id"] as? String) == "FB0184AF-E018-4EEC-9240-FEF3CB3C39DD",
          "RESET: version 4, ssn 1, psn 1, id string")
    check(f?.panel.first?.value.stringValue == "Cluster_Display", "frame displayUUID Cluster_Display")
    check(UISync.describe(raw).contains("RESET displayUUID=Cluster_Display"), "describe names type and panel")

    section("uiSync — state machine")
    let layout = UISync.Layout(id: "0D38B526", palette: "blue", active: [.init(zone: "F0786093", component: "2B28C705")])
    let s = UISyncSession()
    check(s.select(layout).isEmpty, "nothing before RESET_COMPLETE")
    var out = s.handle(raw)
    check(out.count == 1, "RESET → one message")
    var h = UISync.decode(out[0])
    check(h?.type == .reset && UISync.int(h?.header["version"]) == 2 && UISync.int(h?.header["psn"]) == 1
            && UISync.int(h?.header["asn"]) == 0 && UISync.int(h?.header["ssn"]) == 1
            && (h?.header["id"] as? String) == "FB0184AF-E018-4EEC-9240-FEF3CB3C39DD", "RESET reply: version 2, id echoed")
    check(h?.panel.first?.value.stringValue == "Cluster_Display", "reply echoes displayUUID")
    check(s.handle(raw).isEmpty, "repeated RESET while awaiting RESET_COMPLETE: nothing")
    out = s.handle(frame(["type": Int64(1), "ssn": Int64(1), "psn": Int64(2), "version": Int64(4)]))
    check(out.count == 4, "RESET_COMPLETE → 4 messages")
    let types = out.compactMap { UISync.decode($0) }
    check(types[0].type == .resetComplete && UISync.int(types[0].header["version"]) == 2 && UISync.int(types[0].header["asn"]) == 2,
          "RESET_COMPLETE reply version 2 asn 2")
    check(types.map { $0.commandType } == [nil, .allowLayoutChange, .requestLayout, .giveFocus], "ALLOW_LAYOUT_CHANGE, REQUEST_LAYOUT, GIVE_FOCUS")
    let rl = types[2].command?["data"] as? [String: Any]
    check(rl?["layoutID"] as? String == "0D38B526" && rl?["paletteID"] as? String == "blue"
            && UISync.int(rl?["appearanceMode"]) == 1 && (rl?["activeComponents"] as? [String: Any])?["F0786093"] as? String == "2B28C705",
          "REQUEST_LAYOUT fields (dark = 1)")
    check(UISync.int((types[3].command?["data"] as? [String: Any])?["tokenID"]) == 4711, "GIVE_FOCUS token 4711")
    check(types.map { UISync.int($0.header["psn"]) } == [2, 3, 4, 5], "psn increments")

    out = s.handle(command(psn: 3, .paletteChange, ["layoutIdentifier": "0D38B526", "paletteIdentifier": "red"]))
    h = UISync.decode(out[0])
    check(out.count == 1 && h?.type == .commandAck && UISync.int(h?.header["asn"]) == 3, "COMMAND → COMMAND_ACK asn 3")
    check(s.takeChoices() == [.palette(layout: "0D38B526", palette: "red")], "PALETTE_CHANGE choice")
    out = s.handle(command(psn: 4, .requestFocus, ["tokenID": Int64(4711)]))
    check(out.count == 2 && UISync.decode(out[1])?.commandType == .giveFocus, "REQUEST_FOCUS → ACK + GIVE_FOCUS")
    check(s.handle(command(psn: 5, .appearancePreferenceChange, ["preference": Int64(2)], noAck: true)).isEmpty, "noAck: no ACK")
    check(s.takeChoices() == [.appearance("dark")], "APPEARANCE_PREFERENCE_CHANGE choice")
    s.dark = false
    out = s.select(UISync.Layout(id: "DB7C6944", palette: "vibrant", active: []))
    let rl2 = UISync.decode(out[0])?.command?["data"] as? [String: Any]
    check(rl2?["layoutID"] as? String == "DB7C6944" && UISync.int(rl2?["appearanceMode"]) == 0, "live select: REQUEST_LAYOUT light")
    check(s.handle(frame(["type": Int64(2), "ssn": Int64(9), "psn": Int64(6)])).isEmpty, "other ssn ignored")
    check(s.handle([0xff]).isEmpty, "garbage ignored")

    section("uiSync — responder framing")
    final class Box: @unchecked Sendable { var sent: [DSData] = []; var lines: [String] = [] }
    let box = Box()
    let r = UISyncResponder(stream: 2, layout: layout, dark: true, send: { box.sent += $0 }, log: { box.lines.append($0) })
    r.handle(DSData(stream: 2, kind: DSData.kindSync, type: DSData.typeComm, messageID: 77, payload: raw))
    check(box.sent.count == 2 && box.sent[0].kind == DSData.kindRply && box.sent[0].messageID == 77 && box.sent[0].payload.isEmpty,
          "sync → rply first, same messageID, no payload")
    check(box.sent[1].kind == DSData.kindAsyn && box.sent[1].type == DSData.typeCmnd && UISync.decode(box.sent[1].payload)?.type == .reset,
          "RESET reply asyn/cmnd")
    check(box.lines.contains { $0.contains("rx kind=sync") && $0.contains("hex e244") }, "rx logged decoded + hex")

    section("uiSync — theme resolution")
    let zone = ThemeSummary.Zone(id: "Z", component: "C")
    let theme = ThemeSummary(id: "t:1", source: "catalog", displays: [
        .init(id: "Cluster_Display", type: "cluster", kind: "cluster", width: nil, height: nil, layouts: [
            .init(id: "L1", name: "Cobranded", styleID: "S", palettes: ["custom"], mapZones: [zone]),
            .init(id: "L2", name: "DigiRing", styleID: "S2", palettes: ["green", "blue"], mapZones: []),
        ])], palettes: [], hasStyles: true)
    check(UISync.resolve(summary: theme, clusterDisplayID: "Cluster_Display", layout: "", palette: "")
            == UISync.Layout(id: "L1", palette: "custom", active: [.init(zone: "Z", component: "C")]), "default: first layout, its default palette")
    check(UISync.resolve(summary: theme, clusterDisplayID: "x", layout: "digiring", palette: "blue")?.palette == "blue", "by name, offered palette")
    check(UISync.resolve(summary: theme, clusterDisplayID: "x", layout: "L2", palette: "pink")?.palette == "green", "unoffered palette → default")
    check(UISync.resolve(summary: theme, clusterDisplayID: "x", layout: "nope", palette: "") == nil, "unknown layout → nil")
    check(UISync.resolve(summary: nil, clusterDisplayID: "", layout: "", palette: "") == nil, "no theme, no layout → nil")
}
