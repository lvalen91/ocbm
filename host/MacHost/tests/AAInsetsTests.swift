// Android Auto content insets / stable content insets / UiConfig.margins (plan A01, A02, A03):
// encoder bytes against the Android host's encoding, off => ServiceDiscoveryResponse byte identity,
// the legality rule, panel -> visible scaling, profile round-trip.
// Entry point: `runAAInsetsTests()`, called from tests/main.swift.
//
// Expected bytes and their sources:
//   kotlinVector — host/CarlinkAndroid/app/src/test/kotlin/com/carlink/aa/AaWireTest.kt:35-63
//     (panel 2914x968, H.264 only, safe PixelRect(0, 2, 2628, 966); AaWireTest.kt:28-30).
//   Field numbers 11 / 1 / 2 and Insets top 1, bottom 2, left 3, right 4, zero edges written —
//     host/CarlinkAndroid/app/src/main/kotlin/com/carlink/aa/AaWire.kt:304-325.
//   envB — the same encoder applied to the logged case in host/CarlinkAndroid/docs/android-auto.md:
//     86, 89 (visible 1920x640, margins 0x440, insets left 0, top 57, right 542, bottom 0).
//   Field 3 (stable content insets): gearhead 17.5 decompile (UiConfig `xop` message info, xop.java:33;
//     xop.f -> DisplayParams.stableInsets, ivf.java:263-270). The byte vector is this file's own.

import Foundation

private func hx(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

private enum InsetsGolden {
    /// AaWireTest.kt:35-63, from the field-11 tag on.
    static let kotlinVector = "5a17" + "0a0a08de0110de0118002000" + "12090802100018002" + "0bd01"
    static let envB = "5a17" + "0a0a08dc0110dc0118002000" + "1209083910001800209e04"
}

func runAAInsetsTests() {
    section("AA insets — encoder bytes (AaWire.kt:304-325, AaWireTest.kt:35-63)")
    do {
        check(hx(AAWire.insetsMessage(AAEdgeInsets(top: 2, left: 0, bottom: 0, right: 189))) == "080210001800" + "20bd01",
              "Insets: top 1, bottom 2, left 3, right 4; zero edges written")
        let ui = AAUiConfig(margins: AAEdgeInsets(top: 222, left: 0, bottom: 222, right: 0),
                            contentInsets: AAEdgeInsets(top: 2, left: 0, bottom: 0, right: 189),
                            stableContentInsets: nil)
        check("5a17" + hx(AAWire.uiConfigMessage(ui)) == InsetsGolden.kotlinVector, "UiConfig == AaWireTest.kt vector")
        check(hx(AAWire.uiConfigMessage(AAUiConfig(margins: nil, contentInsets: AAEdgeInsets(top: 1, left: 2, bottom: 3, right: 4),
                                                   stableContentInsets: nil))) == "12080801100318022004",
              "no margins member -> field 2 only")
        check(hx(AAWire.uiConfigMessage(AAUiConfig(margins: nil, contentInsets: nil,
                                                   stableContentInsets: AAEdgeInsets(top: 1, left: 2, bottom: 3, right: 4))))
                == "1a080801100318022004", "stable content insets -> field 3 (gearhead xop.java:33; own vector)")
        let sd = AAWire.serviceDiscoveryResponseFull(resolution: 3, fps: 1, density: 200, widthMargin: 0, heightMargin: 444,
                                                     tsW: 1920, tsH: 636, uiConfig: ui)
        // VideoConfiguration: 08 03 10 01 18 00 20 bc 03 28 c8 01, then field 11.
        check(hx(sd).contains("0803100118002" + "0bc0328c801" + InsetsGolden.kotlinVector),
              "field 11 follows density in VideoConfiguration (H.264: no field 10)")
        let hevc = AAWire.serviceDiscoveryResponseFull(resolution: 4, fps: 1, density: 160, widthMargin: 0, heightMargin: 416,
                                                       tsW: 2560, tsH: 1024, hevc: true, uiConfig: ui)
        check(hx(hevc).contains("5007" + InsetsGolden.kotlinVector), "field 11 follows field 10 when H.265 is declared")
    }

    section("AA insets — off => ServiceDiscoveryResponse byte identity")
    do {
        check(hx(AAWire.serviceDiscoveryResponseFull(resolution: 1, fps: 2, density: 160, tsW: 800, tsH: 480, uiConfig: nil))
                == SDGolden.defaults, "uiConfig nil == pre-change bytes (builder defaults)")
        check(hx(AAWire.serviceDiscoveryResponseFull(resolution: 4, fps: 1, density: 240, widthMargin: 0, heightMargin: 416,
                tsW: 2560, tsH: 1024, name: "Bench HU",
                sinks: AACapability.audioSinkTable(telephony: true, voiceRate: 16000),
                driverPosition: AACapability.driverPositionRight, metadata: .all, hevc: true, touchscreen: false,
                uiConfig: nil)) == SDGolden.everyBranch, "uiConfig nil == pre-change bytes (every optional branch)")
        let d = AndroidAutoExtensions()
        check(d.contentInsetsSource == .off && d.contentInsets.isZero && !d.stableContentInsetsEnabled
                && d.stableContentInsets.isZero, "profile defaults: insets off, stable off")
    }

    let env = ProcessInfo.processInfo.environment
    let lever = env.keys.contains(where: { $0.hasPrefix("AA_") })

    section("AA insets — capability rendering")
    if lever {
        check(true, "capability rendering skipped: AA_* environment lever set")
    } else {
        let def = AACapability(profile: .default, adapter: .default, warn: { _ in })
        check(def.insetsPlan.uiConfig == nil && hx(AAWire.serviceDiscoveryResponse(for: def)) == SDGolden.defaultProfile,
              "default profile == pre-change bytes")
        check(def.insetsPlan.logLine == "AA insets: content=off stable=off uiMargins=off (codec 1920x1080, visible 1920x1080)",
              "log line, everything off (got \(def.insetsPlan.logLine))")
        // Main-display insets present but the AA option off: still pre-change bytes, with a note.
        var p = VehicleProfile.default
        p.display.insets = PanelInsets(left: 100, top: 0, right: 100, bottom: 0)
        let offCap = AACapability(profile: p, adapter: .default, warn: { _ in })
        check(hx(AAWire.serviceDiscoveryResponse(for: offCap)) == SDGolden.defaultProfile, "panel insets with the option off == pre-change bytes")
        check(offCap.negotiationNotes.contains { $0.contains("not sent to Android Auto") }, "option off with panel insets is noted")
        for preset in VehicleProfilePreset.builtIn {
            let c = AACapability(profile: preset.vehicle, adapter: .default, warn: { _ in })
            check(c.insetsPlan.uiConfig == nil && preset.vehicle.androidAuto.contentInsetsSource == .off,
                  "preset \(preset.id): no UiConfig by default")
        }

        // AaWireTest.kt:28-33: 2914x968 without HEVC -> 1920x1080, visible 1920x636, height_margin 444.
        let k = AACapability(mainWidth: 2914, mainHeight: 968, maxFPS: 60, dpi: 200, name: "HU", nightMode: false,
                             hevcAllowed: false,
                             contentInsets: .panel(left: 0, top: 2, right: 2914 - 2628, bottom: 968 - 2 - 966,
                                                   panelW: 2914, panelH: 968),
                             warn: { _ in })
        check(k.resolution == .r1920x1080 && k.visibleWidth == 1920 && k.visibleHeight == 636 && k.margins.h == 444,
              "2914x968 H.264 -> 1920x1080 visible 1920x636 (got \(k.visibleWidth)x\(k.visibleHeight))")
        check(k.insetsPlan.content.sent == AAEdgeInsets(top: 2, left: 0, bottom: 0, right: 189),
              "panel safe rect -> visible px, rounded up: top 2, right 189 (AaWireTest.kt:30)")
        check(hx(AAWire.serviceDiscoveryResponse(for: k)).contains("20bc0328c801" + InsetsGolden.kotlinVector),
              "capability SDR carries the AaWireTest.kt bytes")
        check(k.touchSize.w == 1920 && k.touchSize.h == 636, "touch space is the visible rect, unchanged by insets")
        check(k.insetsPlan.logLine == "AA insets: content=2,0,0,189 stable=off uiMargins=222,0,222,0 (codec 1920x1080, visible 1920x636)",
              "log line (got \(k.insetsPlan.logLine))")

        // android-auto.md:86, 89: 3950x1320 -> 1920x1080, visible 1920x640, insets l0 t57 r542 b0.
        let b = AACapability(mainWidth: 3950, mainHeight: 1320, maxFPS: 60, name: "HU", nightMode: false,
                             hevcAllowed: false,
                             contentInsets: .custom(AAEdgeInsets(top: 57, left: 0, bottom: 0, right: 542)),
                             warn: { _ in })
        check(b.visibleWidth == 1920 && b.visibleHeight == 640 && b.margins.h == 440, "3950x1320 -> visible 1920x640, margins 0x440")
        let bHex = hx(AAWire.serviceDiscoveryResponse(for: b))
        check(bHex.contains(InsetsGolden.envB), "environment-B case bytes")

        // Same geometry with the option off differs from it only by the field-11 bytes.
        let bOff = AACapability(mainWidth: 3950, mainHeight: 1320, maxFPS: 60, name: "HU", nightMode: false,
                                hevcAllowed: false, warn: { _ in })
        let offHex = hx(AAWire.serviceDiscoveryResponse(for: bOff))
        check(!offHex.contains("5a17"), "option off: no field 11")
        check(bHex.replacingOccurrences(of: InsetsGolden.envB, with: "").count == offHex.count
                && bOff.touchSize == b.touchSize && bOff.margins == b.margins && bOff.resolution == b.resolution,
              "insets change tier, margins, visible rect and touch space by nothing")

        // UiConfig.margins is mandatory on a margin tier. Device result 2026-12-08 (Pixel 10,
        // gearhead 18.3): 2560x1440 / visible 2560x1024 with UiConfig = 120908001000180020ac02
        // (field 2 only) -> UI laid out in the full codec frame. That payload must not be produced.
        let dev = AACapability(mainWidth: 2400, mainHeight: 960, maxFPS: 60, name: "HU", nightMode: false,
                               contentInsets: .custom(AAEdgeInsets(top: 0, left: 0, bottom: 0, right: 300)), warn: { _ in })
        let devUi = dev.insetsPlan.uiConfig.map { hx(AAWire.uiConfigMessage($0)) } ?? ""
        check(devUi == "0a0a08d00110d00118002000" + "120908001000180020ac02",
              "margin tier: UiConfig = margins 208,0,208,0 then content 0,0,0,300 (got \(devUi))")
        check(devUi != "120908001000180020ac02", "the field-2-only payload that failed on device is not produced")
        // Every way a UiConfig can arise on a margin tier carries field 1; stable-only included.
        let stOnly = AACapability(mainWidth: 2400, mainHeight: 960, maxFPS: 60, name: "HU", nightMode: false,
                                  stableContentInsets: AAEdgeInsets(top: 0, left: 0, bottom: 0, right: 300), warn: { _ in })
        check(stOnly.insetsPlan.uiConfig?.margins == AAEdgeInsets(top: 208, left: 0, bottom: 208, right: 0)
                && stOnly.insetsPlan.uiConfig?.contentInsets == nil, "stable-only UiConfig on a margin tier carries margins")
        for (w, h) in [(2400, 960), (3950, 1320), (2914, 968), (1000, 1900), (1024, 600)] {
            for anchor in AAMarginAnchor.allCases {
                let c = AACapability(mainWidth: w, mainHeight: h, maxFPS: 60, name: "HU", nightMode: false, marginAnchor: anchor,
                                     contentInsets: .custom(AAEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)), warn: { _ in })
                let m = c.insetsPlan.uiConfig?.margins
                check(c.insetsPlan.uiConfig != nil && (c.hasMargins ? m != nil : m == nil)
                        && (m.map { $0.left + $0.right == Int(c.margins.w) && $0.top + $0.bottom == Int(c.margins.h) } ?? true),
                      "\(w)x\(h) anchor \(anchor.rawValue): UiConfig.margins present iff the tier has margins, summing to the legacy totals")
            }
        }
        let exact = AACapability(mainWidth: 1920, mainHeight: 1080, maxFPS: 60, name: "HU", nightMode: false,
                                 contentInsets: .custom(AAEdgeInsets(top: 10, left: 20, bottom: 30, right: 40)), warn: { _ in })
        check(exact.insetsPlan.uiConfig?.margins == nil && exact.insetsPlan.content.sent != nil
                && exact.insetsPlan.visibleW == 1920 && exact.insetsPlan.visibleH == 1080,
              "exact tier: no UiConfig.margins; insets resolved in the codec size")
        let top = AACapability(mainWidth: 2400, mainHeight: 960, maxFPS: 60, name: "HU", nightMode: false, marginAnchor: .top,
                               contentInsets: .custom(AAEdgeInsets(top: 0, left: 0, bottom: 64, right: 0)), warn: { _ in })
        check(top.insetsPlan.uiConfig?.margins == AAEdgeInsets(top: 0, left: 0, bottom: 416, right: 0),
              "top anchor: the whole margin on the bottom edge")
        let centre = AACapability(mainWidth: 2400, mainHeight: 960, maxFPS: 60, name: "HU", nightMode: false, marginAnchor: .auto,
                                  contentInsets: .custom(AAEdgeInsets(top: 0, left: 0, bottom: 64, right: 0)), warn: { _ in })
        check(centre.insetsPlan.uiConfig?.margins == AAEdgeInsets(top: 208, left: 0, bottom: 208, right: 0),
              "auto / center anchor: even split (AaWire.kt:320-322)")

        // Zero and illegal sets are not sent: bytes identical to off.
        let zero = AACapability(mainWidth: 3950, mainHeight: 1320, maxFPS: 60, name: "HU", nightMode: false, hevcAllowed: false,
                                contentInsets: .custom(.zero), warn: { _ in })
        check(zero.insetsPlan.uiConfig == nil && hx(AAWire.serviceDiscoveryResponse(for: zero)) == offHex,
              "zero insets -> no UiConfig (AaWire.kt:305)")
        let bad = AACapability(mainWidth: 3950, mainHeight: 1320, maxFPS: 60, name: "HU", nightMode: false, hevcAllowed: false,
                               contentInsets: .custom(AAEdgeInsets(top: 400, left: 0, bottom: 300, right: 0)), warn: { _ in })
        check(bad.insetsPlan.uiConfig == nil && bad.insetsPlan.content.verdict != nil
                && hx(AAWire.serviceDiscoveryResponse(for: bad)) == offHex, "illegal insets -> not sent, verdict recorded")
        check(bad.negotiationNotes.contains { $0.contains("not sent") }, "illegal insets are a negotiation note")
        check(bad.insetsPlan.logLine.contains("content=off(rejected 400,0,300,0)"), "log line names the rejected set")

        // Stable content insets: separate switch, field 3, flagged unverified.
        let st = AACapability(mainWidth: 3950, mainHeight: 1320, maxFPS: 60, name: "HU", nightMode: false, hevcAllowed: false,
                              contentInsets: .custom(AAEdgeInsets(top: 57, left: 0, bottom: 0, right: 542)),
                              stableContentInsets: AAEdgeInsets(top: 57, left: 0, bottom: 0, right: 0), warn: { _ in })
        check(hx(AAWire.serviceDiscoveryResponse(for: st)).contains("5a21" + "0a0a08dc0110dc0118002000"
                + "1209083910001800209e04" + "1a080839100018002000"), "content + stable: fields 1, 2, 3 in order")
        check(st.negotiationNotes.contains { $0.contains("field 3") && $0.contains("phone effect unverified") }, "stable insets note: field 3 source + phone effect unverified")
        check(st.insetsPlan.logLine.contains("stable=57,0,0,0"), "log line carries the stable set")
    }

    section("AA insets — legality rule and scaling")
    do {
        func v(_ t: Int, _ l: Int, _ b: Int, _ r: Int) -> String? {
            AAInsetsRule.verdict(AAEdgeInsets(top: t, left: l, bottom: b, right: r), visibleW: 1920, visibleH: 640)
        }
        check(v(0, 0, 0, 0) == nil && v(57, 0, 0, 542) == nil, "zero and the environment-B set are legal")
        check(v(-1, 0, 0, 0)?.contains("Negative inset: top -1") == true, "negative edge refused, named")
        check(v(0, -2, 0, -3)?.contains("left -2, right -3") == true, "every negative edge is listed")
        check(v(0, 952, 0, 952) == nil && v(0, 953, 0, 952) != nil, "horizontal: exactly 16 px left is legal, 15 is not")
        check(v(312, 0, 312, 0) == nil && v(312, 0, 313, 0) != nil, "vertical: exactly 16 px left is legal, 15 is not")
        check(v(Int.max, 0, Int.max, 0) != nil && v(0, Int.max, 0, 1) != nil, "overflowing sums are refused, not trapped")
        check(AAInsetsRule.verdict(AAEdgeInsets(top: 1, left: 0, bottom: 0, right: 0), visibleW: 0, visibleH: 0) != nil,
              "no room at all is refused")
        check(AAInsetsRule.scaledEdge(2, visible: 636, panel: 968) == 2 && AAInsetsRule.scaledEdge(286, visible: 1920, panel: 2914) == 189,
              "panel -> visible rounds up (AaCapability.kt:131-135)")
        check(AAInsetsRule.scaledEdge(0, visible: 636, panel: 968) == 0 && AAInsetsRule.scaledEdge(-5, visible: 636, panel: 968) == 0
                && AAInsetsRule.scaledEdge(5, visible: 636, panel: 0) == 0, "zero / negative edge and zero panel scale to 0")
        check(AAInsetsRule.fromPanel(left: 0, top: 0, right: 0, bottom: 0, panelW: 2914, panelH: 968, visibleW: 1920, visibleH: 636).isZero,
              "a full-panel safe rect is no inset (AaWireTest.kt:64)")
        check(AAInsetsRule.fromPanel(left: 100, top: 0, right: 100, bottom: 0, panelW: 1920, panelH: 1080, visibleW: 1920, visibleH: 1080)
                == AAEdgeInsets(top: 0, left: 100, bottom: 0, right: 100), "1:1 panel and visible: unchanged")
        let r = AAInsetsRule.contentRect(AAEdgeInsets(top: 57, left: 0, bottom: 0, right: 542), visibleW: 1920, visibleH: 640)
        check(r.x == 0 && r.y == 57 && r.w == 1378 && r.h == 583, "content rect 1378x583 @ (0, 57)")
        // The CarPlay safe-area clamp now reads the same shared rule.
        check(PanelInsetRule.isValid(left: 100, top: 0, right: 100, bottom: 0, width: 1920, height: 720)
                && !PanelInsetRule.isValid(left: 1000, top: 0, right: 905, bottom: 0, width: 1920, height: 720),
              "PanelInsetRule: ≥16 px per axis")
        check(PanelInsetRule.clamped(left: -4, top: 5000, right: 2000, bottom: 10, width: 1920, height: 720) == (0, 704, 1904, 0),
              "PanelInsetRule.clamped: negatives to 0, trailing edge trimmed first, then leading")
        check(PanelInsetRule.clamped(left: 8, top: 4, right: 8, bottom: 12, width: 1920, height: 720) == (8, 4, 8, 12),
              "PanelInsetRule.clamped leaves a legal set alone")
        check(AAEdgeInsets.parse("0,57,0,542") == AAEdgeInsets(top: 0, left: 57, bottom: 0, right: 542), "parse t,l,b,r")
        check(AAEdgeInsets.parse("0,57,0") == nil && AAEdgeInsets.parse("0,-1,0,0") == nil && AAEdgeInsets.parse("0, 1,0,0") == nil
                && AAEdgeInsets.parse("a,1,0,0") == nil && AAEdgeInsets.parse("") == nil, "parse refuses short, signed, spaced and non-numeric specs")
        check(AAEdgeInsets(top: 1, left: 2, bottom: 3, right: 4).description == "1,2,3,4", "description is t,l,b,r")
    }

    section("AA insets — profile round-trip and placement")
    do {
        var doc = VehicleProfileDocument()
        doc.vehicle.androidAuto.contentInsetsSource = .custom
        doc.vehicle.androidAuto.contentInsets = AAEdgeInsets(top: 57, left: 1, bottom: 2, right: 542)
        doc.vehicle.androidAuto.stableContentInsetsEnabled = true
        doc.vehicle.androidAuto.stableContentInsets = AAEdgeInsets(top: 3, left: 4, bottom: 5, right: 6)
        if let data = try? VehicleProfileDocument.encode(doc), let back = try? VehicleProfileDocument.decode(data) {
            check(back == doc, "all four options round-trip through the profile document")
            check((try? VehicleProfileDocument.encode(back)) == data, "re-encode is byte-identical")
        } else {
            check(false, "profile document with AA insets encodes and decodes")
        }
        var pdoc = VehicleProfileDocument()
        pdoc.vehicle.androidAuto.contentInsetsSource = .panel
        if let data = try? VehicleProfileDocument.encode(pdoc), let back = try? VehicleProfileDocument.decode(data) {
            check(back.vehicle.androidAuto.contentInsetsSource == .panel, "source 'panel' round-trips")
        } else { check(false, "source 'panel' encodes and decodes") }
        let legacy = Data("{\"schemaVersion\":1,\"vehicle\":{\"androidAuto\":{\"preferHEVC\":true}}}".utf8)
        if let old = try? VehicleProfileDocument.decode(legacy) {
            check(old.vehicle.androidAuto.contentInsetsSource == .off && !old.vehicle.androidAuto.stableContentInsetsEnabled
                    && old.vehicle.androidAuto.contentInsets.isZero,
                  "a document without the keys takes the defaults (off)")
        } else { check(false, "document without the AA inset keys decodes") }
        let partial = Data("{\"schemaVersion\":1,\"vehicle\":{\"androidAuto\":{\"contentInsetsSource\":\"custom\",\"contentInsets\":{\"top\":9}}}}".utf8)
        if let d = try? VehicleProfileDocument.decode(partial) {
            check(d.vehicle.androidAuto.contentInsets == AAEdgeInsets(top: 9, left: 0, bottom: 0, right: 0), "missing edges default to 0")
        } else { check(false, "partial contentInsets object decodes") }
        // A build-11 document may carry the removed `uiConfigMargins: false`; it is ignored.
        let b11 = Data("{\"schemaVersion\":1,\"vehicle\":{\"androidAuto\":{\"contentInsetsSource\":\"custom\",\"contentInsets\":{\"right\":300},\"uiConfigMargins\":false}}}".utf8)
        if let d = try? VehicleProfileDocument.decode(b11), !lever {
            var p = d.vehicle
            p.display.panel = PanelGeometry(width: 2400, height: 960, maxFPS: 60, dpi: 160)
            let c = AACapability(profile: p, adapter: .default, warn: { _ in })
            check(c.insetsPlan.uiConfig?.margins == AAEdgeInsets(top: 208, left: 0, bottom: 208, right: 0),
                  "a document with the removed uiConfigMargins:false still sends margins")
        } else { check(lever, "document carrying the removed uiConfigMargins key decodes") }
        let badSource = Data("{\"schemaVersion\":1,\"vehicle\":{\"androidAuto\":{\"contentInsetsSource\":\"sideways\"}}}".utf8)
        check((try? VehicleProfileDocument.decode(badSource)) == nil, "an unknown source spelling is refused, not defaulted")
        for preset in VehicleProfilePreset.builtIn {
            if let data = try? VehicleProfileDocument.encode(preset.document), let back = try? VehicleProfileDocument.decode(data) {
                check(back == preset.document, "preset \(preset.id) round-trips with the new keys")
            } else { check(false, "preset \(preset.id) encodes and decodes") }
        }
        check(Feature.insets.exclusiveKeys(on: .androidAuto) == ["aaContentInsetsSource", "aaInsetTop", "aaInsetLeft", "aaInsetBottom", "aaInsetRight",
                                                                  "aaStableInsetsEnabled", "aaStableInsetTop", "aaStableInsetLeft",
                                                                  "aaStableInsetBottom", "aaStableInsetRight"],
              "insets ▸ Android Auto exclusive = source, four content edges, stable switch + four edges")
        let s = FeatureMatrix.support(.insets, on: .androidAuto)
        check(s.level == .limited && s.verification.status == .unverified, "insets ▸ Android Auto: limited, unverified on a phone from this app")
        if !lever {
            var p = VehicleProfile.default
            p.display.panel = PanelGeometry(width: 2400, height: 960, maxFPS: 60, dpi: 160)
            p.display.insets = PanelInsets(left: 0, top: 30, right: 150, bottom: 0)
            p.androidAuto.contentInsetsSource = .panel
            let c = AACapability(profile: p, adapter: .default, warn: { _ in })
            // 2400x960 -> 2560x1440 visible 2560x1024: top ceil(30*1024/960) = 32, right ceil(150*2560/2400) = 160.
            check(c.insetsPlan.content.sent == AAEdgeInsets(top: 32, left: 0, bottom: 0, right: 160)
                    && c.insetsPlan.uiConfig?.margins == AAEdgeInsets(top: 208, left: 0, bottom: 208, right: 0),
                  "profile source 'panel': main-display insets scaled to 2560x1024 (got \(String(describing: c.insetsPlan.content.sent)))")
            p.androidAuto.contentInsetsSource = .custom
            p.androidAuto.contentInsets = AAEdgeInsets(top: 0, left: 0, bottom: 64, right: 0)
            p.androidAuto.stableContentInsetsEnabled = true
            p.androidAuto.stableContentInsets = AAEdgeInsets(top: 0, left: 0, bottom: 64, right: 0)
            let c2 = AACapability(profile: p, adapter: .default, warn: { _ in })
            check(c2.insetsPlan.content.sent == p.androidAuto.contentInsets && c2.insetsPlan.stable.sent == p.androidAuto.stableContentInsets,
                  "profile source 'custom' and the stable switch reach the capability")
        }
    }
}
