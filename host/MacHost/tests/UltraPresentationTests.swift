// CarPlay Ultra presentation (App/UltraPresentation.swift + ThemeSummary size parsing): theme
// package display size shapes, theme geometry selection / apply / restore, the cluster gate
// state machine, cluster window sizing, cluster stream statistics, the view-area fit.

import Foundation

private func pkg(_ displays: String) -> Data { Data("{ \"displays\": [\(displays)] }".utf8) }

private func ultraOptions(geometry: Bool = true) -> UltraProbeOptions {
    var o = UltraProbeOptions()
    o.themeGeometry = geometry
    _ = o.setThemeAsset("44C9FA31EC:985:19.0")
    o.themeMainDisplayID = "Center_Display"
    o.themeClusterDisplayID = "Cluster_Display"
    return o
}

private let userGeometry = DisplayGeometry(
    mainWidth: 1920, mainHeight: 1080, mainPhysicalWidthMm: 0, mainPhysicalHeightMm: 0, dpi: 160,
    mainSafe: [10, 20, 30, 40], altEnabled: true, altWidth: 1280, altHeight: 480,
    altPhysicalWidthMm: 0, altPhysicalHeightMm: 0, altSafe: [0, 0, 0, 0])

func runUltraPresentationTests() {
    section("Ultra presentation — theme package display size")
    do {
        // The shape of the fetched 44C9FA31EC:985 package.json: `size: [w, h]`, `density`.
        let s = try ThemeSummary.parse(id: "A:1", source: "catalog", package: pkg("""
            { "id": "Cluster_Display", "type": "cluster", "size": [1920, 720], "density": 157 },
            { "id": "Center_Display", "type": "centerConsole", "size": [1920, 720], "density": 157 }
            """), styles: nil)
        check(s.center?.width == 1920 && s.center?.height == 720 && s.center?.density == 157, "size: [w, h] array + density")
        check(s.cluster?.sizeText == "1920×720", "size: cluster array")
        check(s.lines.contains { $0.contains("size=1920×720 density=157") }, "size: summary line carries size and density")
        let shapes = try ThemeSummary.parse(id: "", source: "import", package: pkg("""
            { "id": "a", "type": "cluster", "size": { "width": 800, "height": 480 } },
            { "id": "b", "type": "cluster", "resolution": [640, 480] },
            { "id": "c", "type": "cluster", "pixelSize": { "width": "1280", "height": "720" } },
            { "id": "d", "type": "cluster", "width": 1024, "height": 600 },
            { "id": "e", "type": "cluster", "widthPixels": 2400, "heightPixels": 960 },
            { "id": "f", "type": "cluster", "size": [1920] },
            { "id": "g", "type": "cluster", "size": [0, 720], "density": 0 },
            { "id": "h", "type": "cluster", "size": [true, 720] },
            { "id": "i", "type": "cluster" }
            """), styles: nil)
        let sizes = shapes.displays.map(\.sizeText)
        check(sizes == ["800×480", "640×480", "1280×720", "1024×600", "2400×960", "—", "—", "—", "—"], "size: all shapes (\(sizes))")
        check(shapes.displays[6].density == nil, "density: 0 → absent")
        // A summary.json written before density existed still decodes.
        let old = Data(#"{"id":"A:1","source":"catalog","displays":[{"id":"x","type":"cluster","kind":"cluster","layouts":[]}],"palettes":[],"hasStyles":false}"#.utf8)
        let decoded = try? JSONDecoder().decode(ThemeSummary.self, from: old)
        check(decoded?.displays.first?.density == nil && decoded?.displays.first?.width == nil, "summary.json without size/density decodes")
        // ThemeStore.current re-parses package.json over a stale summary.json.
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ultra-theme-\(UUID().uuidString)")
        let id = ThemeID(asset: "44C9FA31EC", version: 985)
        let dir = ThemeStore.directory(id, base: base)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try old.write(to: dir.appendingPathComponent("summary.json"))
        check(ThemeStore.current(id, base: base)?.displays.first?.width == nil, "store: summary.json only → stored summary")
        try pkg(#"{ "id": "Center_Display", "type": "centerConsole", "size": [1920, 720], "density": 157 }"#)
            .write(to: dir.appendingPathComponent("package.json"))
        let cur = ThemeStore.current(id, base: base)
        check(cur?.center?.width == 1920 && cur?.center?.density == 157 && cur?.id == "44C9FA31EC:985", "store: package.json re-parsed")
        check(ThemeStore.current(ThemeID(asset: "none", version: 1), base: base) == nil, "store: no theme → nil")
        try? FileManager.default.removeItem(at: base)
    } catch {
        check(false, "size: unexpected error \(error)")
    }

    section("Ultra presentation — theme geometry selection")
    let theme = try? ThemeSummary.parse(id: "44C9FA31EC:985", source: "catalog", package: pkg("""
        { "id": "Cluster_Display", "type": "cluster", "size": [1920, 720], "density": 157 },
        { "id": "Center_Display", "type": "centerConsole", "size": [1920, 720], "density": 157 }
        """), styles: nil)
    check(ThemeGeometry.mm(px: 1920, density: 157) == 311 && ThemeGeometry.mm(px: 720, density: 157) == 116, "mm: px / density inches")
    check(ThemeGeometry.mm(px: 1920, density: 0) == 0 && ThemeGeometry.mm(px: 100_000, density: 10) == 0, "mm: no density / out of range → 0")
    let t = ThemeGeometry.target(options: ultraOptions(), summary: theme)
    check(t?.main == ThemeGeometry.Panel(id: "Center_Display", width: 1920, height: 720, density: 157), "target: centre display by id")
    check(t?.cluster?.id == "Cluster_Display" && t?.cluster?.width == 1920, "target: cluster display by id")
    check(ThemeGeometry.target(options: ultraOptions(geometry: false), summary: theme) == nil
          && ThemeGeometry.blocker(options: ultraOptions(geometry: false), summary: theme) == "setting off", "target: setting off → none")
    var noAsset = ultraOptions(); _ = noAsset.setThemeAsset("none")
    check(ThemeGeometry.target(options: noAsset, summary: theme) == nil, "target: no theme asset → none")
    var noIDs = ultraOptions(); noIDs.themeClusterDisplayID = ""
    check(ThemeGeometry.target(options: noIDs, summary: theme) == nil, "target: no theme display ids → none")
    check(ThemeGeometry.target(options: ultraOptions(), summary: nil) == nil
          && ThemeGeometry.blocker(options: ultraOptions(), summary: nil)?.hasPrefix("no parsed theme package") == true, "target: no package → none")
    var otherIDs = ultraOptions(); otherIDs.themeMainDisplayID = "Main"; otherIDs.themeClusterDisplayID = "Clu"
    check(ThemeGeometry.target(options: otherIDs, summary: theme)?.main.id == "Center_Display", "target: id not in package → by kind")
    let unsized = try? ThemeSummary.parse(id: "", source: "import", package: pkg(#"{ "id": "Center_Display", "type": "centerConsole" }"#), styles: nil)
    check(ThemeGeometry.target(options: ultraOptions(), summary: unsized) == nil, "target: centre without size → none")

    section("Ultra presentation — theme geometry apply / restore")
    if let t {
        let a = ThemeGeometry.applied(t, onto: userGeometry)
        check(a.mainWidth == 1920 && a.mainHeight == 720 && a.mainPhysicalWidthMm == 311 && a.mainPhysicalHeightMm == 116 && a.dpi == 157,
              "apply: main size, physical size, density")
        check(a.mainSafe == [0, 0, 0, 0] && a.altSafe == [0, 0, 0, 0], "apply: full-frame view areas")
        check(a.altEnabled && a.altWidth == 1920 && a.altHeight == 720 && a.altPhysicalWidthMm == 311, "apply: cluster from the theme")
        var noCluster = t; noCluster.cluster = nil
        let b = ThemeGeometry.applied(noCluster, onto: userGeometry)
        check(b.altWidth == 1280 && b.altHeight == 480 && b.altEnabled, "apply: cluster without size → cluster unchanged")
        // Step 1: on → back up, apply.
        let r1 = ThemeGeometry.reconcile(current: userGeometry, backup: nil, target: t)
        check(r1.backup == userGeometry && r1.geometry == a, "reconcile: on → user values backed up, theme applied")
        // Step 2: still on → backup kept.
        let r2 = ThemeGeometry.reconcile(current: r1.geometry, backup: r1.backup, target: t)
        check(r2.backup == userGeometry && r2.geometry == a, "reconcile: still on → backup is still the user's original")
        // Step 3: off → restored.
        let r3 = ThemeGeometry.reconcile(current: r2.geometry, backup: r2.backup, target: nil)
        check(r3.geometry == userGeometry && r3.backup == nil, "reconcile: off → user values restored, backup dropped")
        // Step 4: off, nothing backed up → unchanged.
        let r4 = ThemeGeometry.reconcile(current: userGeometry, backup: nil, target: nil)
        check(r4.geometry == userGeometry && r4.backup == nil, "reconcile: never on → unchanged")
        let enc = try? JSONEncoder().encode(userGeometry)
        check(enc.flatMap { try? JSONDecoder().decode(DisplayGeometry.self, from: $0) } == userGeometry, "backup round-trips")
    } else {
        check(false, "theme geometry: no target")
    }

    section("Ultra presentation — options")
    check(UltraProbeOptions().themeGeometry == false && UltraProbeOptions().clusterVideo == "auto", "defaults: geometry off, cluster video auto")
    var lever = ultraOptions(geometry: false)
    check(!lever.ultraLeverSet && !lever.clusterVideoWanted, "auto: no CarPlayStartSession arm → off")
    lever.startSessionWireless = true
    check(lever.ultraLeverSet && lever.clusterVideoWanted, "auto: Ultra lever set → on")
    lever.clusterVideo = "off"
    check(!lever.clusterVideoWanted, "off: forced off")
    var plain = UltraProbeOptions(); plain.clusterVideo = "on"
    check(plain.clusterVideoWanted, "on: forced on without the lever")
    let stored = try? JSONDecoder().decode(UltraProbeOptions.self, from: Data(#"{"clusterVideo":"bogus","themeGeometry":true}"#.utf8))
    check(stored?.clusterVideo == "auto" && stored?.themeGeometry == true, "decode: unknown cluster video mode → auto")
    check(UltraProbe.pushedYAML(vdp: false, options: { var o = UltraProbeOptions(); o.themeGeometry = true; o.clusterVideo = "on"; return o }(),
                                main: UltraDisplay(uuid: "m", widthPixels: 1, heightPixels: 1), alt: nil) == "",
          "presentation options push nothing")

    section("Ultra presentation — cluster gate")
    var g = ClusterAutoGate(enabled: false)
    check(!g.sessionReady(contentSelected: false) && g.phase == .idle, "gate: disabled → never opens")
    g = ClusterAutoGate(enabled: true)
    check(g.sessionReady(contentSelected: false) && g.phase == .requested, "gate: session ready → open command")
    check(!g.sessionReady(contentSelected: false), "gate: no second command while requested")
    g.autoSent(true)
    check(g.phase == .open && !g.sessionReady(contentSelected: false), "gate: sent → open, no re-send")
    g.reset()
    check(g.phase == .idle && g.sessionReady(contentSelected: false), "gate: new phone session → opens again")
    g.autoSent(false)
    check(g.phase == .idle && g.sessionReady(contentSelected: false), "gate: send failed → retried at the next ready edge")
    g.autoSent(true)
    g.userSelected(open: false)
    check(g.phase == .userClosed && !g.sessionReady(contentSelected: false), "gate: user None → stays closed this session")
    g.reset()
    check(g.sessionReady(contentSelected: false), "gate: user None does not carry into the next session")
    var r = ClusterAutoGate(enabled: true)
    check(!r.sessionReady(contentSelected: true) && r.phase == .open, "gate: content already selected (replay) → no auto command")
    r.autoSent(false)
    check(r.phase == .open, "gate: late auto outcome ignored once open")

    section("Ultra presentation — cluster window sizing")
    let s1 = ClusterWindowSizing.contentSize(width: 1920, height: 720, screenW: 2560, screenH: 1400)
    check(s1.w == 960 && s1.h == 360, "sizing: 1920x720 → 960x360 (\(s1))")
    let s2 = ClusterWindowSizing.contentSize(width: 1280, height: 480, screenW: 1000, screenH: 800)
    check(s2.w == 600 && s2.h == 225 && abs(s2.w / s2.h - 1280.0 / 480) < 0.01, "sizing: screen-limited, aspect kept (\(s2))")
    let s3 = ClusterWindowSizing.contentSize(width: 640, height: 480, screenW: 2560, screenH: 1400)
    check(s3.w == 640 && s3.h == 480, "sizing: never above the display's own size")
    let s4 = ClusterWindowSizing.contentSize(width: 3840, height: 400, screenW: 2560, screenH: 1400)
    check(s4.h == 200 && s4.w == 1920, "sizing: short edge floor, aspect kept (\(s4))")
    let s5 = ClusterWindowSizing.contentSize(width: 720, height: 1920, screenW: 2560, screenH: 1000)
    check(s5.h == 600 && s5.w == 225, "sizing: portrait (\(s5))")
    check(ClusterWindowSizing.contentSize(width: 0, height: 0, screenW: 0, screenH: 0) == (800, 480), "sizing: no size → 800x480")

    section("Ultra presentation — cluster stream statistics")
    var st = ClusterStreamStats()
    check(st.tick(now: 0) == .waiting && st.text(now: 0, size: (1920, 720)).contains("waiting"), "stats: waiting before the first frame")
    for k in 0..<30 { st.frame(now: 10 + Double(k) / 30) }
    check(st.tick(now: 11) == .live && st.fps == 30 && st.total == 30, "stats: 30 frames in a second → 30 fps (\(st.fps))")
    check(st.text(now: 11, size: (1920, 720)) == "Cluster 1920×720 · 30 fps · 30 frames", "stats: live text")
    check(st.tick(now: 14) == .stalled && st.fps == 0, "stats: no frame for > 2 s → stalled, 0 fps")
    check(st.text(now: 14, size: nil).contains("no frames for"), "stats: stalled text")
    st.frame(now: 15)
    check(st.state(now: 15) == .live && st.total == 31, "stats: stream back → live")
    st.reset()
    check(st.total == 0 && st.state(now: 20) == .waiting, "stats: reset")

    section("Ultra presentation — view-area fit")
    check(ViewAreaCrop.decide(codedW: 1920, codedH: 1080, x: 0, y: 0, w: 1920, h: 1080) == nil, "fit: full frame → none")
    let c = ViewAreaCrop.decide(codedW: 1920, codedH: 1080, x: 0, y: 0, w: 1920, h: 720)
    check(c != nil, "fit: 1920x720 sub-rect of 1920x1080 → fit")
    check(ViewAreaCrop.decide(codedW: 1920, codedH: 1080, x: 0, y: 0, w: 1920, h: 720, excluded: [(0, 0, 1920, 720)]) == nil,
          "fit: the declared second view area → unchanged")
    check(ViewAreaCrop.decide(codedW: 1920, codedH: 1080, x: 100, y: 0, w: 1920, h: 720) == nil, "fit: outside the frame → none")
    check(ViewAreaCrop.decide(codedW: 0, codedH: 0, x: 0, y: 0, w: 10, h: 10) == nil, "fit: no coded size → none")
    if let c {
        let f = c.layerFrame(boundsW: 960, boundsH: 360)
        check(f.x == 0 && f.w == 960 && f.h == 540 && f.y == -180, "fit: layer 960x540, top-aligned in a 960x360 view (\(f))")
        let (u, v) = c.touch(u: 0.5, v: 1)
        check(abs(u - 0.5) < 1e-9 && abs(v - 720.0 / 1080) < 1e-9, "fit: view bottom → coded y 720")
        let (u0, v0) = c.touch(u: -1, v: 0)
        check(u0 == 0 && v0 == 0, "fit: touch clamped into the view area")
    }
    let off = ViewAreaCrop(codedW: 2400, codedH: 960, x: 188, y: 118, w: 1416, h: 842)
    let fo = off.layerFrame(boundsW: 1416, boundsH: 842)
    check(abs(fo.x + 188) < 1e-9 && abs(fo.y - (842 + 118 - 960)) < 1e-9 && abs(fo.w - 2400) < 1e-9, "fit: offset view area at 1:1")
    let (ou, ov) = off.touch(u: 0, v: 0)
    check(abs(ou - 188.0 / 2400) < 1e-9 && abs(ov - 118.0 / 960) < 1e-9, "fit: offset touch origin")
}
