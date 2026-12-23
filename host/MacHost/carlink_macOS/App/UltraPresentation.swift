// UltraPresentation.swift — host presentation of a CarPlay Ultra session: display geometry
// authored from the theme package, the cluster forward gate opened at session start, the
// cluster window's size and stream statistics, and the main-window fit to a phone-reported
// view area. Pure (Foundation only) so tests/run_tests.sh compiles it; the AppKit side is in
// SettingsWindow.swift (reconcile at Save), ControlsWindow.swift (gate), AltVideoWindow.swift
// (cluster window) and CarPlayView.swift (crop).
//
// Contents:
//   DisplayGeometry      the display fields of VehicleConfigModel that theme geometry writes
//   ThemeGeometry        theme → target sizes; apply / restore against the user's own values
//   ClusterAutoGate      opens the cluster forward gate once per phone session
//   ClusterWindowSizing  initial cluster window content size
//   ClusterStreamStats   cluster frame count / fps / waiting-live-stalled
//   ViewAreaCrop         layer frame + touch mapping for a view-area crop

import Foundation

/// The display fields of `VehicleConfigModel` that theme geometry authors. Insets are
/// left, top, right, bottom (px).
struct DisplayGeometry: Codable, Equatable, Sendable {
    var mainWidth: Int
    var mainHeight: Int
    var mainPhysicalWidthMm: Int
    var mainPhysicalHeightMm: Int
    var dpi: Int
    var mainSafe: [Int]
    var altEnabled: Bool
    var altWidth: Int
    var altHeight: Int
    var altPhysicalWidthMm: Int
    var altPhysicalHeightMm: Int
    var altSafe: [Int]

    var mainText: String { "\(mainWidth)×\(mainHeight)" }
    var altText: String { altEnabled ? "\(altWidth)×\(altHeight)" : "off" }
}

enum ThemeGeometry {
    /// One theme display as the app authors it.
    struct Panel: Equatable, Sendable {
        var id: String
        var width: Int
        var height: Int
        /// 0 = the package states no density (physical size not authored).
        var density: Int
        var widthMm: Int { ThemeGeometry.mm(px: width, density: density) }
        var heightMm: Int { ThemeGeometry.mm(px: height, density: density) }
        var text: String { "\(id) \(width)×\(height)" + (density > 0 ? " @\(density) (\(widthMm)×\(heightMm) mm)" : "") }
    }

    struct Target: Equatable, Sendable {
        var main: Panel
        /// nil = the theme's cluster display has no size; the cluster fields stay as they are.
        var cluster: Panel?
    }

    /// Pixels at `density` pixels per inch → mm, rounded; 0 when outside the adapter's
    /// `physicalDimensions` range 1…2000 or without a density.
    static func mm(px: Int, density: Int) -> Int {
        guard density > 0, px > 0 else { return 0 }
        let v = Int((Double(px) * 25.4 / Double(density)).rounded())
        return (1...2000).contains(v) ? v : 0
    }

    /// Why theme geometry is not in force (nil = in force), for the UI and the control socket.
    static func blocker(options o: UltraProbeOptions, summary: ThemeSummary?) -> String? {
        if !o.themeGeometry { return "setting off" }
        guard o.themeAsset != nil else { return "no theme asset" }
        guard o.themeDisplays != nil else { return "no theme display ids" }
        guard let s = summary else { return "no parsed theme package for \(o.themeAssetText)" }
        guard panel(s, id: o.themeMainDisplayID, kind: "center") != nil else {
            return "theme centre display \(o.themeMainDisplayID) has no size"
        }
        return nil
    }

    /// The display `id` of the summary, else the first of `kind`, with a size.
    static func panel(_ s: ThemeSummary, id: String, kind: String) -> Panel? {
        let d = s.displays.first { $0.id == id } ?? s.displays.first { $0.kind == kind }
        guard let d, let w = d.width, let h = d.height, w > 0, h > 0 else { return nil }
        return Panel(id: d.id, width: w, height: h, density: d.density ?? 0)
    }

    /// The target sizes; nil when theme geometry is not in force (`blocker`).
    static func target(options o: UltraProbeOptions, summary: ThemeSummary?) -> Target? {
        guard blocker(options: o, summary: summary) == nil, let s = summary,
              let main = panel(s, id: o.themeMainDisplayID, kind: "center") else { return nil }
        return Target(main: main, cluster: panel(s, id: o.themeClusterDisplayID, kind: "cluster"))
    }

    /// `g` with the target written in: main size, physical size and density; full-frame main
    /// view area (insets 0, so the safe area stays inside the new frame); with a sized cluster
    /// display the alt stream on, at the cluster size, full frame. Everything else kept.
    static func applied(_ t: Target, onto g: DisplayGeometry) -> DisplayGeometry {
        var n = g
        n.mainWidth = t.main.width
        n.mainHeight = t.main.height
        n.mainPhysicalWidthMm = t.main.widthMm
        n.mainPhysicalHeightMm = t.main.heightMm
        if t.main.density > 0 { n.dpi = t.main.density }
        n.mainSafe = [0, 0, 0, 0]
        if let c = t.cluster {
            n.altEnabled = true
            n.altWidth = c.width
            n.altHeight = c.height
            n.altPhysicalWidthMm = c.widthMm
            n.altPhysicalHeightMm = c.heightMm
            n.altSafe = [0, 0, 0, 0]
        }
        return n
    }

    /// One reconcile step. `backup` = the user's own values saved when theme geometry took
    /// over (nil = not in force).
    /// * target, no backup → back up `current`, apply.
    /// * target, backup    → apply (the backup stays the user's original).
    /// * no target, backup → restore the backup, drop it.
    /// * neither           → unchanged.
    static func reconcile(current: DisplayGeometry, backup: DisplayGeometry?, target: Target?)
        -> (geometry: DisplayGeometry, backup: DisplayGeometry?) {
        switch (target, backup) {
        case let (t?, nil): return (applied(t, onto: current), current)
        case let (t?, b?): return (applied(t, onto: current), b)
        case let (nil, b?): return (b, nil)
        case (nil, nil): return (current, nil)
        }
    }
}

/// Opens the cluster forward gate once per phone session when cluster video is wanted
/// (`UltraProbeOptions.clusterVideoWanted`). The gate is the box's `nav_forward`, opened by
/// the same command the Controls window's cluster Map selection sends (CMD_NAV_START).
struct ClusterAutoGate: Equatable, Sendable {
    enum Phase: String, Sendable {
        /// Nothing sent this phone session.
        case idle
        /// The open command is on its way.
        case requested
        /// The open command reached the box (or the user selected content).
        case open
        /// The user selected None this phone session; no automatic re-open until the next.
        case userClosed
    }

    var enabled = false
    private(set) var phase: Phase = .idle

    init(enabled: Bool = false) { self.enabled = enabled }

    /// Commands can reach the phone (event channel up, or streaming without that record).
    /// true = send the open command now. `contentSelected` = some cluster content is already
    /// wanted (the replay sends it).
    mutating func sessionReady(contentSelected: Bool) -> Bool {
        guard enabled, phase == .idle else { return false }
        if contentSelected { phase = .open; return false }
        phase = .requested
        return true
    }

    /// Outcome of the automatic open command.
    mutating func autoSent(_ ok: Bool) {
        guard phase == .requested else { return }
        phase = ok ? .open : .idle
    }

    /// A cluster content selection by the user (or the replay of one) reached the box.
    mutating func userSelected(open: Bool) { phase = open ? .open : .userClosed }

    /// The phone session ended or changed, or the link went down.
    mutating func reset() { phase = .idle }
}

enum ClusterWindowSizing {
    /// Initial content size for a `w`×`h` cluster: the display's aspect, long edge at most
    /// `maxLong` and at most `screenFraction` of the screen's matching side, short edge at
    /// least `minShort`.
    static func contentSize(width w: Int, height h: Int, screenW: Double, screenH: Double,
                            maxLong: Double = 960, screenFraction: Double = 0.6, minShort: Double = 200) -> (w: Double, h: Double) {
        guard w > 0, h > 0 else { return (800, 480) }
        let aspect = Double(w) / Double(h)
        var cw: Double, ch: Double
        if aspect >= 1 {
            cw = min(maxLong, Double(w), screenW > 0 ? screenW * screenFraction : maxLong)
            ch = cw / aspect
            if ch < minShort { ch = minShort; cw = ch * aspect }
        } else {
            ch = min(maxLong, Double(h), screenH > 0 ? screenH * screenFraction : maxLong)
            cw = ch * aspect
            if cw < minShort { cw = minShort; ch = cw / aspect }
        }
        return (cw.rounded(), ch.rounded())
    }
}

/// Cluster stream statistics for the cluster window: frames received, frames in the last
/// second, and whether the stream is waiting (no frame yet), live, or stalled.
struct ClusterStreamStats: Equatable, Sendable {
    enum State: String, Sendable { case waiting, live, stalled }

    /// No frame for this long = stalled.
    static let stallAfter = 2.0

    private(set) var total = 0
    private(set) var fps = 0
    private(set) var lastFrame: Double?
    private var windowStart: Double?
    private var inWindow = 0

    mutating func frame(now: Double) {
        total += 1
        lastFrame = now
        if windowStart == nil { windowStart = now }
        inWindow += 1
    }

    /// Call about once a second: updates `fps` (0 unless live) and returns the state.
    mutating func tick(now: Double) -> State {
        if let s = windowStart, now - s >= 1 {
            fps = Int((Double(inWindow) / (now - s)).rounded())
            windowStart = now
            inWindow = 0
        }
        let st = state(now: now)
        if st != .live { fps = 0 }
        return st
    }

    func state(now: Double) -> State {
        guard let l = lastFrame else { return .waiting }
        return now - l > Self.stallAfter ? .stalled : .live
    }

    mutating func reset() { self = ClusterStreamStats() }

    func text(now: Double, size: (Int, Int)?) -> String {
        let dims = size.map { "\($0.0)×\($0.1)" } ?? "—"
        switch state(now: now) {
        case .waiting: return "Cluster \(dims) · waiting for the cluster stream"
        case .live: return "Cluster \(dims) · \(fps) fps · \(total) frames"
        case .stalled:
            let gap = lastFrame.map { Int(now - $0) } ?? 0
            return "Cluster \(dims) · no frames for \(gap) s · \(total) frames"
        }
    }
}

/// Crop of the main video to the phone's view area (`ScreenGeometry`, the in-band VideoConfig
/// header): the window takes the view area's aspect (`MainWindowController.applyResolution`, the
/// same call the decoder's stream-size change makes), the coded frame is scaled so the view area
/// fills the view, and touch is mapped from the view into the coded frame. CarPlay only.
///
/// A view area the app itself declared as the second main area (`viewArea2*`, the Dock resize
/// button) is excluded: that transition keeps its existing presentation.
struct ViewAreaCrop: Equatable, Sendable {
    var codedW: Double
    var codedH: Double
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    /// The crop for a reported geometry; nil when the view area covers the whole frame, is not
    /// inside the frame, or equals one of `excluded` (x, y, w, h).
    static func decide(codedW: Double, codedH: Double, x: Double, y: Double, w: Double, h: Double,
                       excluded: [(Double, Double, Double, Double)] = []) -> ViewAreaCrop? {
        guard codedW > 0, codedH > 0, w > 0, h > 0, x >= 0, y >= 0,
              x + w <= codedW + 0.5, y + h <= codedH + 0.5 else { return nil }
        if x == 0 && y == 0 && w >= codedW && h >= codedH { return nil }
        if excluded.contains(where: { abs($0.0 - x) < 1 && abs($0.1 - y) < 1 && abs($0.2 - w) < 1 && abs($0.3 - h) < 1 }) { return nil }
        return ViewAreaCrop(codedW: codedW, codedH: codedH, x: x, y: y, w: w, h: h)
    }

    /// The video layer frame in a view of `bw`×`bh` (AppKit, origin bottom-left; the coded
    /// frame's origin is top-left).
    func layerFrame(boundsW bw: Double, boundsH bh: Double) -> (x: Double, y: Double, w: Double, h: Double) {
        let sx = bw / w, sy = bh / h
        let lw = codedW * sx, lh = codedH * sy
        return (-x * sx, bh + y * sy - lh, lw, lh)
    }

    /// A view-normalized point (0…1, origin top-left) → coded-frame-normalized (0…1).
    func touch(u: Double, v: Double) -> (Double, Double) {
        let cu = (x + max(0, min(1, u)) * w) / codedW
        let cv = (y + max(0, min(1, v)) * h) / codedH
        return (cu, cv)
    }
}
