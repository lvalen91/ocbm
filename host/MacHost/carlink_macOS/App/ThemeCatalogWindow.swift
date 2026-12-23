// ThemeCatalogWindow.swift — "Theme catalog (test only)" window: manual fetch of a CarPlay theme
// package from Apple's asset catalog, or import of a local package.json / theme.json, and the
// parsed displays / layouts / palettes. "Use this theme" fills the Ultra probe settings fields
// (theme asset id:version, centre / cluster display ids) and nothing else; Save pushes them as
// usual. Gated by the app setting `ThemeCatalog.enabledDefaultsKey` (default off).
//
// `ThemeCatalogController` is the one runner; the window and the control server (`theme …`) go
// through it.

import AppKit
import OSLog
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ThemeCatalogController: ObservableObject {
    static let shared = ThemeCatalogController()
    nonisolated static let logger = Logger(subsystem: "com.carlink.app", category: "theme")

    @Published var idText = ""
    @Published private(set) var busy = false
    @Published private(set) var log: [String] = []
    @Published private(set) var summary: ThemeSummary?
    @Published private(set) var directory: URL?
    @Published private(set) var error: String?
    @Published private(set) var applied: String?

    private func note(_ line: String) {
        Self.logger.info("[theme] \(line, privacy: .public)")
        log.append(line)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }

    /// The request device fields from the connected phone (`CT_PHONE_IDENT`), else fixed values.
    var requestDevice: ThemeRequestDevice { ThemeRequestDevice.from(phone: CCPABridge.shared.phoneIdent) }

    /// Manual fetch. Returns nil on success, else the reason.
    @discardableResult
    func fetch(_ text: String, force: Bool = false) async -> String? {
        guard ThemeCatalog.userEnabled else { return "Theme catalog fetch (test only) is off" }
        guard !busy else { return "a fetch is in progress" }
        guard let id = ThemeID.parse(text) else { return "not <id>:<version> (id 1-64 of A-Z a-z 0-9 . _ -, version 0-2147483647)" }
        busy = true; error = nil; applied = nil
        defer { busy = false }
        idText = id.text
        note("fetch \(id.text)\(force ? " (force)" : "")")
        let device = requestDevice
        do {
            let r = try await ThemeCatalogFetcher.fetch(id, device: device, force: force) { line in
                Task { @MainActor in ThemeCatalogController.shared.note(line) }
            }
            summary = r.summary; directory = r.directory
            r.summary.lines.forEach(note)
            return nil
        } catch {
            let why = "\(error)"
            self.error = why
            note("FAILED: \(why)")
            return why
        }
    }

    /// Import package.json (required) and theme.json (optional), or a package .zip. Same parser;
    /// stored under themes/import-<time>/. The id field, when valid, becomes the summary id.
    func importFiles(_ urls: [URL]) {
        guard ThemeCatalog.userEnabled else { error = "Theme catalog fetch (test only) is off"; return }
        error = nil; applied = nil
        var package: Data?, styles: Data?
        do {
            for u in urls {
                let data = try Data(contentsOf: u)
                if u.pathExtension.lowercased() == "zip" {
                    let bytes = [UInt8](data)
                    package = Data(try ThemeZip.extract(bytes, name: ThemeCatalog.packageEntry))
                    styles = (try? ThemeZip.extract(bytes, name: ThemeCatalog.stylesEntry)).map { Data($0) }
                    continue
                }
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                if u.lastPathComponent == "package.json" || obj?["displays"] != nil { package = data } else { styles = data }
            }
            guard let package else { throw ThemeFetchError("no package.json among the selected files") }
            let id = ThemeID.parse(idText)?.text ?? ""
            let s = try ThemeSummary.parse(id: id, source: "import", package: package, styles: styles)
            let dir = ThemeStore.importDirectory()
            try ThemeStore.write(dir: dir, package: package, styles: styles, summary: s, fetch: nil)
            summary = s; directory = dir
            note("import \(urls.map(\.lastPathComponent).joined(separator: ", ")) → \(dir.path)")
            s.lines.forEach(note)
        } catch {
            self.error = "\(error)"
            note("import FAILED: \(error)")
        }
    }

    /// Fill the Ultra probe settings: theme asset id:version (the SDK version already set is
    /// kept) and the centre / cluster display ids when both pass the adapter's rule. Not saved.
    func useTheme() {
        guard let s = summary else { return }
        let m = VehicleConfigModel.shared
        var o = m.ultraProbe
        var done: [String] = []
        if let id = ThemeID.parse(s.id) {
            let sdk = o.themeSDKVersion
            if o.setThemeAsset(id.text + (sdk.isEmpty ? "" : ":\(sdk)")) { done.append("theme asset \(o.themeAssetText)") }
        }
        if let c = s.center?.id, let k = s.cluster?.id, UltraProbeOptions.isDisplayID(c), UltraProbeOptions.isDisplayID(k), c != k {
            o.themeMainDisplayID = c; o.themeClusterDisplayID = k
            done.append("display ids \(c), \(k)")
        } else {
            done.append("display ids unchanged (the package has no valid centre + cluster pair)")
        }
        m.ultraProbe = o
        applied = "Filled: " + done.joined(separator: "; ") + ". Not saved."
        note(applied!)
    }

    var json: [String: Any] {
        var out: [String: Any] = ["enabled": ThemeCatalog.userEnabled, "busy": busy, "error": error ?? ""]
        if let s = summary {
            out["theme"] = ["id": s.id, "source": s.source,
                            "displays": s.displays.map { ["kind": $0.kind, "type": $0.type, "id": $0.id, "size": $0.sizeText,
                                                          "layouts": $0.layouts.map(\.id)] },
                            "palettes": s.palettes.map(\.id)]
            out["directory"] = directory?.path ?? ""
        }
        return out
    }
}

// MARK: - View

struct ThemeCatalogPanel: View {
    @ObservedObject var controller = ThemeCatalogController.shared
    @AppStorage(ThemeCatalog.enabledDefaultsKey) private var enabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Theme catalog fetch (test only)", isOn: $enabled)
            Text("Manual only. POSTs model / OS version / build fields to \(ThemeCatalog.catalogURL.absoluteString) (Apple Root CA pinned), then reads package.json and theme.json from the package ZIP by byte ranges. Stored under ~/Library/Application Support/Carlink/themes/.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            let d = controller.requestDevice
            Text("Request: ProductType \(d.productType) (\(d.productTypeSource)), ProductVersion \(d.productVersion) / BuildVersion \(d.buildVersion) (\(d.versionSource))")
                .font(.caption.monospaced()).textSelection(.enabled)
            HStack {
                TextField("", text: $controller.idText, prompt: Text("id:version, e.g. 44C9FA31EC:985"))
                    .frame(width: 260)
                    .accessibilityLabel("themeCatalogID")
                Button("Fetch") { Task { await controller.fetch(controller.idText) } }
                Button("Fetch again") { Task { await controller.fetch(controller.idText, force: true) } }
                    .help("Ignore the stored copy")
                Button("Import theme.json/package.json…") { chooseFiles() }
                if controller.busy { ProgressView().controlSize(.small) }
            }
            .disabled(!enabled || controller.busy)
            if let e = controller.error { Text(e).foregroundStyle(.red).font(.caption).textSelection(.enabled) }
            if let s = controller.summary { summaryView(s) }
            GroupBox("Log") {
                ScrollView {
                    Text(controller.log.joined(separator: "\n"))
                        .font(.caption.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 120)
            }
        }
        .padding()
        .onAppear {
            if controller.idText.isEmpty, let a = VehicleConfigModel.shared.ultraProbe.themeAsset {
                controller.idText = "\(a.identifier):\(a.version)"
            }
        }
    }

    @ViewBuilder private func summaryView(_ s: ThemeSummary) -> some View {
        GroupBox("Theme \(s.id.isEmpty ? "(no id)" : s.id) — \(s.source)") {
            VStack(alignment: .leading, spacing: 4) {
                if let dir = controller.directory {
                    Text(dir.path).font(.caption.monospaced()).textSelection(.enabled)
                }
                Text("DISPLAYS").font(.caption2).foregroundStyle(.secondary)
                ForEach(Array(s.displays.enumerated()), id: \.offset) { _, d in
                    Text("\(d.kind)  \(d.id)  \(d.sizeText)  (type \(d.type), \(d.layouts.count) layouts)")
                        .font(.caption.monospaced()).textSelection(.enabled)
                    ForEach(Array(d.layouts.enumerated()), id: \.offset) { _, l in
                        Text("    \(l.id) \"\(l.name)\" style \(l.styleID ?? "—") palettes \(l.palettes.joined(separator: ", "))"
                             + (l.mapZones.isEmpty ? "" : " map zones \(l.mapZones.map { "\($0.id)/\($0.component)" }.joined(separator: ", "))"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                Text("PALETTES").font(.caption2).foregroundStyle(.secondary)
                ForEach(s.palettes, id: \.id) { p in
                    Text("\(p.id)  dark \(p.accentDark)  light \(p.accentLight)").font(.caption.monospaced()).textSelection(.enabled)
                }
                if s.palettes.isEmpty { Text("none").font(.caption) }
                HStack {
                    Button("Use this theme") { controller.useTheme() }
                        .help("Fill the Ultra probe theme asset and display ids in Settings ▸ Vehicle (not saved; nothing is started)")
                    if let a = controller.applied { Text(a).font(.caption).foregroundStyle(.secondary) }
                }
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.json, .zip]
        panel.message = "Select package.json (and theme.json), or a theme package .zip"
        if panel.runModal() == .OK { controller.importFiles(panel.urls) }
    }
}

// MARK: - AppKit host

final class ThemeCatalogWindowController: NSWindowController {
    static let shared = ThemeCatalogWindowController()

    private convenience init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = "Theme Catalog — TEST ONLY"
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: ThemeCatalogPanel())
        self.init(window: win)
    }

    func show() {
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }
}
