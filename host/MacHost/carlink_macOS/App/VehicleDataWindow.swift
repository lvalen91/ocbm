// VehicleDataWindow.swift — Window ▸ Vehicle Data: location source picker, live fix, iAP2
// LocationInformation subscription state, last sentence and counters (plan items G6 / L10);
// simulated VehicleStatus values and the 0xA101 feed state, PowerSourceUpdate state (L11 / L09).
//
// `VehicleDataController` is the one writer of the location source and the feed enable; the window,
// the Metadata window's "Vehicle data" pane and the control server (`gps …`) all go through it.
// `VehicleDataPanel` is the shared SwiftUI body of the window and that pane.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class VehicleDataController: ObservableObject {
    static let shared = VehicleDataController()

    private static let sourceKey = "gps.source"
    private static let feedKey = "gps.feedEnabled"

    @Published private(set) var snapshot = LocationFeedService.shared.snapshot()
    /// VehicleDataProtocol state (CarPlay Ultra step D3), refreshed with `snapshot`.
    @Published private(set) var vdp = VDPService.shared.state
    /// Climate / radio values as `VDPService` holds them (`VehicleState.climate` / `.radio`).
    @Published private(set) var vdpVehicle = VDPService.shared.vehicleState
    /// VehicleStatus / PowerSource / SetNowPlaying state (`AccessoryFeedsService`).
    @Published private(set) var accessory = AccessoryFeedsService.shared.snapshot()
    private var refresh: Timer?
    private var observers = 0

    /// The persisted source spec: "none", "corelocation", "file <path>" or "fixed <lat>,<lon>,<speed>,<heading>".
    private(set) var sourceSpec = "none"

    /// Launch: restore the feed enable (default on) and the source. A source that no longer loads
    /// is reported as the source error and nothing is selected.
    func restore() {
        let ud = UserDefaults.standard
        LocationFeedService.shared.setFeedEnabled(ud.object(forKey: Self.feedKey) as? Bool ?? true)
        if let spec = ud.string(forKey: Self.sourceKey), spec != "none" { _ = selectSource(spec, persist: false) }
        reload()
    }

    /// `corelocation` | `file <path>` | `fixed <lat>,<lon>[,<speed_mps>,<heading>]` | `none`.
    /// Returns nil on success, else the reason; on failure the current source is kept.
    @discardableResult
    func selectSource(_ spec: String, persist: Bool = true) -> String? {
        let trimmed = spec.trimmingCharacters(in: .whitespaces)
        let word = trimmed.split(separator: " ").first.map { $0.lowercased() } ?? ""
        let rest = trimmed.dropFirst(word.count).trimmingCharacters(in: .whitespaces)
        let source: LocationSource?
        let stored: String
        switch word {
        case "none":
            source = nil; stored = "none"
        case "corelocation":
            source = CoreLocationSource(); stored = "corelocation"
        case "file":
            guard !rest.isEmpty else { return "gps source file <path>" }
            do {
                let s = try FileReplayLocationSource(path: (rest as NSString).expandingTildeInPath)
                source = s; stored = "file \(s.path)"
            } catch {
                if !persist { LocationFeedService.shared.setSource(nil, error: "\(rest): \(error)") }
                return "\(rest): \(error)"
            }
        case "fixed":
            guard let s = FixedLocationSource(spec: rest.replacingOccurrences(of: " ", with: "")) else {
                return "gps source fixed <lat>,<lon>[,<speed_mps>,<heading>] (lat ±90, lon ±180, speed ≥ 0)"
            }
            source = s; stored = "fixed \(s.spec)"
        default:
            return "gps source corelocation|file <path>|fixed <lat>,<lon>[,<speed_mps>,<heading>]|none"
        }
        LocationFeedService.shared.setSource(source)
        sourceSpec = stored
        if persist { UserDefaults.standard.set(stored, forKey: Self.sourceKey) }
        reload()
        return nil
    }

    func setFeedEnabled(_ on: Bool) {
        LocationFeedService.shared.setFeedEnabled(on)
        UserDefaults.standard.set(on, forKey: Self.feedKey)
        reload()
    }

    func reload() {
        snapshot = LocationFeedService.shared.snapshot(pollSource: true)
        accessory = AccessoryFeedsService.shared.snapshot()
        let now = VDPService.shared.state
        if now != vdp { vdp = now }
        let v = VDPService.shared.vehicleState
        if v.climate != vdpVehicle.climate || v.radio != vdpVehicle.radio { vdpVehicle = v }
    }

    /// A visible panel polls at 4 Hz; nothing runs while no panel is on screen.
    func panelAppeared() {
        observers += 1
        guard refresh == nil else { return }
        reload()
        refresh = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated { VehicleDataController.shared.reload() }
        }
    }

    func panelDisappeared() {
        observers = max(0, observers - 1)
        if observers == 0 { refresh?.invalidate(); refresh = nil }
    }
}

// MARK: - Panel

struct SimulatedBadge: View {
    var body: some View {
        Text("SIMULATED")
            .font(.caption).fontWeight(.bold)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(.white)
            .background(Color.orange, in: Capsule())
            .help("Every NMEA sentence is generated by this app. The Mac has no GNSS receiver.")
    }
}

private struct VDCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct VDRow: View {
    let label: String
    let value: String
    var body: some View {
        LabeledContent(label) {
            Text(value).fontWeight(.medium).textSelection(.enabled)
                .multilineTextAlignment(.trailing)
        }
    }
}

struct VehicleDataPanel: View {
    @ObservedObject var controller = VehicleDataController.shared
    @ObservedObject var model = VehicleConfigModel.shared
    /// The Metadata pane shows state only; the window also carries the source editor.
    var showsSourceEditor = true
    /// "Theme catalog fetch (test only)" app setting (default off).
    @AppStorage(ThemeCatalog.enabledDefaultsKey) private var themeCatalogEnabled = false

    @State private var kind = "none"
    @State private var filePath = ""
    @State private var lat = ""
    @State private var lon = ""
    @State private var speed = "0"
    @State private var heading = "0"
    @State private var error: String?
    /// "Advanced" raw 0xA101 param 26/27 drafts and the last apply result.
    @State private var chargingDraft = ""
    @State private var consumptionDraft = ""
    @State private var evError: String?

    private var feed: LocationFeed { controller.snapshot.feed }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                if showsSourceEditor { sourceEditor }
                fixCard
                subscriptionCard
                countersCard
                vehicleStatusCard
                evRoutingCard
                aaEVCard
                powerCard
                vdpCard
                ultraDisplayCard
                if controller.vdp.accessories.contains("climate") { climateCard }
                if controller.vdp.accessories.contains("radio") { radioCard }
                if controller.vdp.accessories.contains("clusterContent") { clusterCard }
                if controller.vdp.accessories.contains(where: { ["vehicleMotion", "driveState", "engine"].contains($0) }) { gaugesCard }
            }
            .padding(18)
        }
        .onAppear { controller.panelAppeared(); loadEditor() }
        .onDisappear { controller.panelDisappeared() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            SimulatedBadge()
            Text(stateLine).font(.callout).foregroundStyle(.secondary)
            Spacer()
            Toggle("Feed", isOn: Binding(get: { feed.feedEnabled }, set: { controller.setFeedEnabled($0) }))
                .toggleStyle(.switch)
                .help("gps on|off — sending also needs the saved \"Provide GPS to the phone\" setting")
        }
    }

    private var stateLine: String {
        if !feed.settingEnabled {
            return model.provideGPS ? "\"Provide GPS to the phone\" is on but not saved — nothing is sent"
                                    : "\"Provide GPS to the phone\" is off (Settings ▸ Vehicle) — nothing is sent"
        }
        if feed.declared.isEmpty { return "No NMEA sentence declared — nothing is sent" }
        if !feed.feedEnabled { return "Feed off — nothing is sent" }
        if !feed.isSubscribed { return "Waiting for the iPhone's StartLocationInformation (0xFFFA)" }
        if feed.served.isEmpty { return "Subscribed, but the iPhone requested no declared sentence" }
        return "Sending \(feed.served.map { $0.rawValue.uppercased() }.joined(separator: " + ")) to the iPhone"
    }

    private var sourceEditor: some View {
        VDCard(title: "Location source") {
            Picker("Source", selection: $kind) {
                Text("None").tag("none")
                Text("This Mac (CoreLocation)").tag("corelocation")
                Text("File replay (NMEA / GPX)").tag("file")
                Text("Fixed point").tag("fixed")
            }
            .pickerStyle(.segmented).labelsHidden()
            switch kind {
            case "file":
                HStack {
                    TextField("Path to .nmea / .gpx", text: $filePath)
                    Button("Choose…") { chooseFile() }
                }
            case "fixed":
                HStack {
                    TextField("Latitude", text: $lat).frame(width: 110)
                    TextField("Longitude", text: $lon).frame(width: 110)
                    TextField("Speed m/s", text: $speed).frame(width: 80)
                    TextField("Heading °", text: $heading).frame(width: 80)
                }
            case "corelocation":
                Text("Wi-Fi derived position of this Mac. macOS asks for location permission.")
                    .font(.caption).foregroundStyle(.secondary)
            default:
                EmptyView()
            }
            HStack {
                Button("Apply") { apply() }
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            VDRow(label: "Active", value: controller.snapshot.sourceSummary)
            if !controller.snapshot.sourceStatus.isEmpty { VDRow(label: "Status", value: controller.snapshot.sourceStatus) }
            if let e = controller.snapshot.sourceError { VDRow(label: "Error", value: e) }
        }
    }

    private var fixCard: some View {
        VDCard(title: "Live fix") {
            if !showsSourceEditor { VDRow(label: "Source", value: controller.snapshot.sourceSummary) }
            if let f = controller.snapshot.fix {
                VDRow(label: "Latitude", value: String(format: "%.6f", f.latitude))
                VDRow(label: "Longitude", value: String(format: "%.6f", f.longitude))
                VDRow(label: "Speed", value: f.speedMps.map { String(format: "%.1f m/s", $0) } ?? "—")
                VDRow(label: "Heading", value: f.headingDeg.map { String(format: "%.1f°", $0) } ?? "—")
                VDRow(label: "Altitude", value: f.altitudeM.map { String(format: "%.1f m", $0) } ?? "—")
                VDRow(label: "Fix age", value: String(format: "%.1f s", max(0, Date().timeIntervalSince(f.time))))
            } else {
                Text("No fix").foregroundStyle(.secondary)
            }
        }
    }

    private var subscriptionCard: some View {
        VDCard(title: "iPhone subscription (0xFFFA / 0xFFFC)") {
            VDRow(label: "State", value: feed.isSubscribed ? "subscribed" : "idle")
            if let sub = feed.subscription {
                VDRow(label: "Selectors", value: sub.selectors.map(String.init).joined(separator: ", "))
                ForEach(sub.requested, id: \.self) { s in
                    VDRow(label: "\(s.rawValue.uppercased()) interval",
                          value: "\(sub.intervalMs(s)) ms"
                              + (sub.intervalMinMs[s.intervalParam].map { " (requested minimum \($0) ms)" } ?? " (default)")
                              + (feed.declared.contains(s) ? "" : " — not declared"))
                }
            } else if let c = feed.lastIdleCause {
                VDRow(label: "Last idle cause", value: c.rawValue)
            }
            VDRow(label: "Declared", value: feed.declared.isEmpty ? "—" : feed.declared.map { $0.rawValue.uppercased() }.joined(separator: ", "))
            VDRow(label: "Starts / stops", value: "\(feed.starts) / \(feed.stops)")
        }
    }

    private var countersCard: some View {
        VDCard(title: "LocationInformation (0xFFFB)") {
            VDRow(label: "Sent", value: "\(feed.sent)")
            VDRow(label: "Box result ok / fail", value: "\(feed.ok) / \(feed.fail)" + (feed.lastFailWhy.map { " (last: \($0))" } ?? ""))
            VDRow(label: "Write failed", value: "\(feed.writeFailed)")
            VDRow(label: "Refused: stale fix / no fix", value: "\(feed.staleRefused) / \(feed.noFix)")
            Text(feed.lastSentence?.trimmingCharacters(in: .newlines) ?? "No sentence sent")
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .foregroundStyle(feed.lastSentence == nil ? .secondary : .primary)
            Button("Reset counters") { LocationFeedService.shared.clearCounters(); controller.reload() }
                .controlSize(.small)
        }
    }

    // MARK: VehicleStatus (0xA100 / 0xA101 / 0xA102) and PowerSourceUpdate (0xAE03)

    private func numberField(_ title: String, _ field: String, _ value: Double?) -> some View {
        LabeledContent(title) {
            TextField("", text: Binding(
                get: { value.map { String(format: "%g", $0) } ?? "" },
                set: { t in
                    let v = t.trimmingCharacters(in: .whitespaces)
                    _ = AccessoryFeedsService.shared.set(field: field, value: v.isEmpty ? "none" : v)
                    controller.reload()
                }), prompt: Text("not sent"))
            .frame(width: 110).multilineTextAlignment(.trailing)
            .accessibilityLabel(title)
        }
    }

    private func flagPicker(_ title: String, _ field: String, _ value: Bool?) -> some View {
        Picker(title, selection: Binding(
            get: { value.map { $0 ? "true" : "false" } ?? "none" },
            set: { _ = AccessoryFeedsService.shared.set(field: field, value: $0); controller.reload() })) {
            Text("not sent").tag("none"); Text("yes").tag("true"); Text("no").tag("false")
        }
    }

    private var vehicleStatusCard: some View {
        let a = controller.accessory
        let f = a.vehicleFeed
        let v = a.vehicle
        var selectors: [Int] = []
        if case let .subscribed(sel) = f.state { selectors = sel }
        return VDCard(title: "Vehicle status (0xA100 / 0xA101 / 0xA102) — SIMULATED") {
            VDRow(label: "State", value: !f.settingEnabled ? "\"Declare vehicle status\" is off (Settings ▸ Vehicle)"
                  : (f.isSubscribed ? "subscribed" : "waiting for the iPhone's StartVehicleStatusUpdates (0xA100)"))
            if f.isSubscribed {
                VDRow(label: "Selectors", value: selectors.isEmpty ? "none (every declared parameter)" : selectors.map(String.init).joined(separator: ", "))
            }
            VDRow(label: "Sending parameters", value: f.wanted.isEmpty ? "—" : f.wanted.sorted().map(String.init).joined(separator: ", "))
            numberField("Range (km)", "rangeKm", v.rangeKm)
            numberField("Range electric (km)", "rangeElectricKm", v.rangeElectricKm)
            numberField("Max range electric (km)", "maxRangeElectricKm", v.maxRangeElectricKm)
            numberField("Outside temperature (°C)", "outsideTemperatureC", v.outsideTemperatureC)
            flagPicker("Range warning", "rangeWarning", v.rangeWarning)
            numberField("Battery minimum (kWh)", "batteryMinKWh", v.batteryMinKWh)
            numberField("Battery current (kWh)", "batteryCurrentKWh", v.batteryCurrentKWh)
            numberField("Battery maximum (kWh)", "batteryMaxKWh", v.batteryMaxKWh)
            numberField("Displayed battery (%)", "displayedBatteryPercent", v.displayedBatteryPercent)
            flagPicker("Charging", "charging", v.charging)
            Picker("Active connector", selection: Binding(
                get: { v.activeConnector ?? "none" },
                set: { _ = AccessoryFeedsService.shared.set(field: "activeConnector", value: $0); controller.reload() })) {
                Text("not sent").tag("none")
                ForEach(VehicleStatusValues.connectorNames, id: \.self) { Text($0).tag($0) }
            }
            VDRow(label: "Sent / ok / fail", value: "\(f.sent) / \(f.ok) / \(f.fail)" + (f.lastFailWhy.map { " (last: \($0))" } ?? ""))
            VDRow(label: "Starts / stops", value: "\(f.starts) / \(f.stops)")
            Text(f.lastBody.map { "0xA101 " + $0.map { String(format: "%02x", $0) }.joined() } ?? "No 0xA101 sent")
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .foregroundStyle(f.lastBody == nil ? .secondary : .primary)
        }
    }

    // MARK: EV routing (0xA101 params 26 / 27; Identify param 20 engine type + connectors)

    private func evOverrideEditor(_ title: String, field: String, draft: Binding<String>, active: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title + (active != nil ? " — override active" : " — estimate")).font(.caption)
            TextEditor(text: draft)
                .font(.system(.caption, design: .monospaced))
                .frame(minHeight: 60, maxHeight: 120)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                .accessibilityLabel(title)
            HStack {
                Button("Apply") {
                    evError = AccessoryFeedsService.shared.set(field: field, value: draft.wrappedValue)
                    controller.reload()
                }
                Button("Use estimate") {
                    _ = AccessoryFeedsService.shared.set(field: field, value: "none")
                    draft.wrappedValue = ""; evError = nil
                    controller.reload()
                }
                Text("\(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count) / \(EVRoutingJSON.maxBytes) B")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .controlSize(.small)
        }
    }

    private var evRoutingCard: some View {
        let v = controller.accessory.vehicle
        let wire = AccessoryFeedsService.shared.vehicleValues()
        let engines = VehicleConfigModel.engineTypeNames.filter { model.engineTypes.contains($0) }
        let conns = model.engineTypes.contains("electric") ? model.chargingConnectors : []
        return VDCard(title: "EV routing (0xA101 params 26 / 27) — SIMULATED") {
            VDRow(label: "Engine types (Settings ▸ Vehicle)", value: engines.isEmpty ? "not set (Identify: gasoline)" : engines.joined(separator: ", "))
            VDRow(label: "Charging connectors", value: conns.isEmpty ? "none"
                  : conns.map { $0.type + ($0.powerWatts.map { " \($0) W" } ?? "") }.joined(separator: ", "))
            let evCaps = ["electricChargeInfo", "maxRangeInfo"].filter { model.vehicleStatusCaps.contains($0) }
            VDRow(label: "Declared EV capabilities", value: evCaps.isEmpty ? "none" : evCaps.joined(separator: ", "))
            numberField("Average charge power (kW)", "chargePowerKW", v.chargePowerKW)
                .help("Charge power on every point of the param 26 charge axis. Empty = the highest connector power above.")
            Text("Estimate: param 26 from battery maximum + charge power; param 27 = battery current Wh / range (electric, else total) m.")
                .font(.caption).foregroundStyle(.secondary)
            Text(wire.chargingParameter.map { "26 (\($0.utf8.count) B) \($0)" } ?? "26 not sent (needs battery current + maximum 10-250 kWh + charge power)")
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .foregroundStyle(wire.chargingParameter == nil ? .secondary : .primary)
            Text(wire.consumptionParameter.map { "27 (\($0.utf8.count) B) \($0)" } ?? "27 not sent (needs battery current + range; 0.001-2 Wh/m)")
                .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .foregroundStyle(wire.consumptionParameter == nil ? .secondary : .primary)
            DisclosureGroup("Advanced: raw JSON override") {
                evOverrideEditor("ChargingParameter (26)", field: "chargingParameterJSON",
                                 draft: $chargingDraft, active: v.chargingParameterJSON)
                evOverrideEditor("ConsumptionParameter (27)", field: "consumptionParameterJSON",
                                 draft: $consumptionDraft, active: v.consumptionParameterJSON)
                if let evError { Text(evError).font(.caption).foregroundStyle(.red) }
            }
            .onAppear {
                if chargingDraft.isEmpty { chargingDraft = v.chargingParameterJSON ?? "" }
                if consumptionDraft.isEmpty { consumptionDraft = v.consumptionParameterJSON ?? "" }
            }
        }
    }

    // MARK: Android Auto EV sensors (FUEL 6 / VEHICLE_ENERGY_MODEL 23; AAEVSensor.swift)

    private var aaEVCard: some View {
        let profile = AccessoryFeedsService.shared.evProfile()
        let decl = AAEV.declaration(share: model.aaShareEVData, powertrain: model.profile.powertrain)
        let (feed, active) = AAEVStatus.shared.snapshot()
        func list(_ v: [UInt64]) -> String { v.isEmpty ? "none" : v.map(String.init).joined(separator: ", ") }
        func fuelText(_ d: AAWire.FuelData?) -> String {
            guard let d else { return "none" }
            return "level \(d.levelPercent.map { "\($0) %" } ?? "–"), range \(d.rangeKm.map { "\($0) km" } ?? "–"), "
                + "low \(d.lowFuel.map { $0 ? "yes" : "no" } ?? "–")"
        }
        func vemText(_ m: AAWire.EnergyModel?) -> String {
            guard let m else { return "none" }
            return "\(m.currentWh) / \(m.capacityWh) Wh, charge \(m.chargePowerW.map { "\($0) W" } ?? "–"), "
                + "\(m.drivingWhPerKm.map { String(format: "%.1f Wh/km", $0) } ?? "Wh/km –")"
        }
        return VDCard(title: "Android Auto EV sensors (FUEL 6 / VEHICLE_ENERGY_MODEL 23) — SIMULATED") {
            VDRow(label: "Setting (Settings ▸ Vehicle)", value: model.aaShareEVData
                  ? (decl.sensorTypes.isEmpty ? "on — no electric engine, nothing declared" : "on") : "off")
            VDRow(label: "Declares at next session", value: decl.sensorTypes.isEmpty ? "nothing"
                  : "sensors \(list(decl.sensorTypes)); fuel types \(list(decl.fuelTypes)); connectors \(list(decl.connectorTypes))")
            VDRow(label: "Would send FUEL now", value: fuelText(AAEV.fuelData(profile)))
            VDRow(label: "Would send energy model now", value: vemText(AAEV.energyModel(profile)))
            VDRow(label: "Session", value: feed == nil ? "none yet" : (active ? "active" : "ended"))
            VDRow(label: "Declared / started by the phone", value: "\(list(feed?.declared ?? [])) / \(list(feed?.startedTypes ?? []))")
            VDRow(label: "FUEL sent / energy model sent", value: "\(feed?.fuelSent ?? 0) / \(feed?.energyModelSent ?? 0)")
            VDRow(label: "Requests with no value / write failures", value: "\(feed?.noData ?? 0) / \(feed?.writeFailed ?? 0)")
            VDRow(label: "Last FUEL sent", value: fuelText(feed?.lastFuel))
            VDRow(label: "Last energy model sent", value: vemText(feed?.lastEnergyModel))
            if let m = feed?.lastEnergyModel ?? AAEV.energyModel(profile) {
                Text(AAWire.energyModel(m).map { String(format: "%02x", $0) }.joined())
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled).foregroundStyle(.secondary)
            }
            Text("Sent on the phone's request and then on change (FUEL ≤ every 2 s, energy model ≤ every 10 s). Field meanings past battery Wh / capacity Wh are not verified.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var powerCard: some View {
        let p = controller.accessory.power
        let n = controller.accessory.nowPlaying
        return VDCard(title: "Power source (0xAE03) / seek (0x5003)") {
            VDRow(label: "Power setting", value: p.settingEnabled ? "\(p.availableCurrentMa) mA, charge \(p.shouldCharge ? "yes" : "no")" : "off")
            VDRow(label: "Wired link declares 0xAE03", value: p.linkReady ? "yes" : "no")
            VDRow(label: "Power sent / ok / fail", value: "\(p.sent) / \(p.ok) / \(p.fail)" + (p.lastFailWhy.map { " (last: \($0))" } ?? ""))
            VDRow(label: "Seek setting", value: n.settingEnabled ? "on" : "off")
            VDRow(label: "Link declares 0x5003", value: n.declaredOnLink ? "yes" : "no")
            VDRow(label: "iPhone: set elapsed available", value: n.setElapsedAvailable.map { $0 ? "yes" : "no" } ?? "not reported")
            VDRow(label: "Seek sent / ok / fail", value: "\(n.sent) / \(n.ok) / \(n.fail)")
        }
    }

    // MARK: CarPlay Ultra displays (theme geometry, cluster video; App/UltraPresentation.swift)

    private var ultraDisplayCard: some View {
        let o = model.ultraProbe
        let g = model.displayGeometry
        let cluster = AltVideoWindowController.shared.clusterSnapshot
        let gate = ControlsBridge.shared.clusterGateSnapshot
        let crop = AppDelegate.mainCropSnapshot
        return VDCard(title: "CarPlay Ultra — displays") {
            VDRow(label: "Theme geometry", value: o.themeGeometry
                  ? (model.themeGeometryBlocker.map { "not in force: \($0)" } ?? "in force") : "off")
            VDRow(label: "Theme displays", value: model.themeGeometryTarget.map {
                "main \($0.main.text); cluster \($0.cluster?.text ?? "no size")" } ?? "—")
            VDRow(label: "Applied (main / cluster)", value: "\(g.mainText) \(g.mainPhysicalWidthMm)×\(g.mainPhysicalHeightMm) mm, dpi \(g.dpi) / \(g.altText)")
            VDRow(label: "Your values (restored when off)", value: model.themeGeometryBackup.map { "main \($0.mainText), cluster \($0.altText)" } ?? "in use")
            VDRow(label: "Cluster video", value: "\(o.clusterVideo) → \(o.clusterVideoWanted ? "on" : "off"); gate \(gate["phase"] ?? "—")")
            VDRow(label: "Cluster window", value: "\(cluster["state"] ?? "—"), \(cluster["fps"] ?? 0) fps, \(cluster["frames"] ?? 0) frames, decoded \(cluster["decoded"] ?? "—")")
            VDRow(label: "Main view-area fit", value: (crop["active"] as? Bool ?? false) ? "\(crop["viewArea"] ?? "") of \(crop["coded"] ?? "")" : "full frame")
        }
    }

    // MARK: Vehicle Data Protocol (answered by this app; `VDPService`)

    private var vdpCard: some View {
        let vdp = controller.vdp
        return VDCard(title: "Vehicle Data Protocol — \(VDP.accessoryName) / Route Sharing") {
            VDRow(label: "Streams", value: vdp.streams.isEmpty
                  ? (model.ultraProbeVehicleState ? "none (waiting for the iPhone)" : "none — Ultra probe setting is off")
                  : vdp.streams.sorted().joined(separator: ", "))
            VDRow(label: "Registered by the iPhone", value: vdp.registered.isEmpty ? "none"
                  : "\(vdp.registered.count): " + vdp.registered.sorted().map(String.init).joined(separator: " "))
            VDRow(label: "Requests: config / read", value: "\(vdp.configRequests) / \(vdp.readRequests)")

            Text("PROVIDED BY THIS APP").font(.caption2).foregroundStyle(.secondary).padding(.top, 4)
            ForEach(vdp.carValues.keys.sorted(), id: \.self) { iid in
                VDRow(label: "\(iid)  \(VDP.name(iid: iid))", value: VDP.describe(iid: iid, value: vdp.carValues[iid]!))
            }
            if let c = VDP.characteristic(iid: 264) {
                Toggle(c.path, isOn: Binding(
                    get: { vdp.carValues[264] == .bool(true) },
                    set: { VDPService.shared.set(iid: 264, text: $0 ? "true" : "false"); controller.reload() }))
                    .toggleStyle(.switch)
                    .help("set vdp 264 true|false — the vehicle enables route sharing (saved across restarts)")
            }
            // Catalog accessories (steps D4 / D5): the simulator fields the enabled ones read.
            if !vdp.accessories.isEmpty {
                Text("ACCESSORIES: " + vdp.accessories.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary).padding(.top, 4)
                if vdp.accessories.contains("driveState") {
                    Picker("Gear", selection: Binding(
                        get: { controller.accessory.vehicle.gear?.rawValue ?? "none" },
                        set: { _ = AccessoryFeedsService.shared.set(field: "gear", value: $0); controller.reload() })) {
                        Text("none").tag("none")
                        ForEach(VehicleState.Gear.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .help("veh set gear park|reverse|neutral|drive|none — DriveState.TransmissionStatus")
                }
                if vdp.accessories.contains("driverAssistance") {
                    HStack {
                        Text("Target speed (km/h)")
                        Slider(value: Binding(
                            get: { controller.accessory.vehicle.targetSpeedKmh ?? 0 },
                            set: { _ = AccessoryFeedsService.shared.set(field: "targetSpeedKmh", value: $0 > 0 ? String(Int($0)) : "none"); controller.reload() }),
                               in: 0...Double(VDPCatalog.maxKmh), step: 5)
                        Text(controller.accessory.vehicle.targetSpeedKmh.map { "\(Int($0))" } ?? "none").monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                    .help("veh set targetSpeedKmh <n>|none — DriverAssistance.TargetSpeed (0 = none)")
                }
                if vdp.accessories.contains("audioSettings") {
                    HStack {
                        Text("Volume")
                        Slider(value: Binding(
                            get: { Double(vdp.carValues[2562]?.intValue ?? 50) },
                            set: { VDPService.shared.set(iid: 2562, text: String(Int($0))); controller.reload() }), in: 0...100, step: 1)
                        Toggle("Mute", isOn: Binding(
                            get: { vdp.carValues[2565] == .bool(true) },
                            set: { VDPService.shared.set(iid: 2565, text: $0 ? "true" : "false"); controller.reload() }))
                    }
                    .help("set vdp 2562 <0-100> / set vdp 2565 true|false — AudioSettings.Volume (the phone writes these too)")
                }
                ForEach(vdp.controlCalls.keys.sorted(), id: \.self) { iid in
                    VDRow(label: "Control \(VDP.name(iid: iid))", value: "×\(vdp.controlCalls[iid]!.count)  \(vdp.controlCalls[iid]!.text)")
                }
            }
            Button("Reset vehicle data values") { VDPService.shared.resetValues(); controller.reload() }
                .controlSize(.small)
                .help("set vdp reset — forget saved values; provide the defaults (264 true, 273 1 DeviceUnchanged)")
            if themeCatalogEnabled {
                Button("Fetch theme…") { ThemeCatalogWindowController.shared.show() }
                    .controlSize(.small)
                    .help("Theme catalog (test only): manual theme package fetch / import — 'theme fetch <id>:<version>'")
            }
            VDRow(label: "Messages received / sent", value: "\(vdp.received) / \(vdp.sent)")
            VDRow(label: "Not sent by the adapter", value: "\(vdp.boxErrors)"
                  + (vdp.lastBoxError.map { " (last: \($0))" } ?? ""))
            VDRow(label: "Values notified to the iPhone", value: "\(vdp.notified)")
            VDRow(label: "Largest write confirmation", value: vdp.largestEcho == 0 ? "none"
                  : "\(vdp.largestEcho) B for a \(vdp.largestEchoRequest) B write")
            VDRow(label: "Reply time: last write / max", value: String(format: "%.2f / %.2f ms", vdp.lastWriteHandlingMs, vdp.maxHandlingMs))

            Text("LAST WRITTEN BY THE IPHONE").font(.caption2).foregroundStyle(.secondary).padding(.top, 4)
            if vdp.phoneWrites.isEmpty {
                Text("Nothing written").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(vdp.phoneWrites.keys.sorted(), id: \.self) { iid in
                let w = vdp.phoneWrites[iid]!
                VDRow(label: "\(iid)  \(VDP.name(iid: iid))",
                      value: w.text + (w.status == 0 ? "" : "  [refused \(w.status)]") + (w.count > 1 ? "  ×\(w.count)" : ""))
            }
        }
    }

    // MARK: Climate / radio (VehicleDataProtocol add-ons; values held by `VDPService`)

    /// The value shown: what this app provides now (`carValues`: the phone's writes included).
    private func climateValue(_ name: String) -> OPACKValue? {
        guard let f = VDPCatalog.climateField(named: name) else { return nil }
        return controller.vdp.carValues[f.iid] ?? controller.vdpVehicle.climate.map(f.get)
    }

    private func vehSet(_ field: String, _ value: String) {
        _ = VDPService.shared.vehicleSet(field: field, value: value)
        controller.reload()
    }

    private func climateFlag(_ title: String, _ name: String) -> some View {
        Toggle(title, isOn: Binding(
            get: { climateValue(name) == .bool(true) },
            set: { vehSet("climate." + name, $0 ? "true" : "false") }))
            .help("veh set climate.\(name) true|false")
    }

    private func climateLevel(_ title: String, _ name: String, _ range: ClosedRange<Int>) -> some View {
        Stepper("\(title) \(climateValue(name)?.intValue ?? 0)", value: Binding(
            get: { Int(climateValue(name)?.intValue ?? 0) },
            set: { vehSet("climate." + name, String($0)) }), in: range)
            .help("veh set climate.\(name) \(range.lowerBound)…\(range.upperBound)")
    }

    private func climateCelsius(_ title: String, _ name: String) -> some View {
        let v: Double
        switch climateValue(name) {
        case .real(let x)?: v = x
        case .float(let x)?: v = Double(x)
        case .fragment(let f)?:
            if case .float(let x)? = try? f.decoded() { v = Double(x) } else if case .real(let x)? = try? f.decoded() { v = x } else { v = 21 }
        default: v = 21
        }
        let r = VDP.characteristic(iid: VDPCatalog.climateField(named: name)?.iid ?? 0)?.floatRange
        return HStack {
            Text(title)
            Spacer()
            if let r {
                Stepper(String(format: "%.1f °C", v), value: Binding(
                    get: { v },
                    set: { vehSet("climate." + name, String(format: "%.1f", $0)) }), in: r.min...r.max, step: r.step)
            }
        }
        .help("veh set climate.\(name) <°C>")
    }

    private var climateCard: some View {
        let full = controller.vdp.accessories.contains("climate.full")
        return VDCard(title: "Climate (VDP, SIMULATED) — the iPhone writes these too") {
            HStack { climateFlag("HVAC", "hvacOn"); climateFlag("A/C", "acOn"); climateFlag("MAX A/C", "maxAC"); climateFlag("MAX defrost", "maxDefrost") }
            HStack { climateFlag("AUTO", "autoClimate"); climateFlag("Recirculation", "recirculation"); climateFlag("Zones synced", "zonesSynced") }
            HStack { climateFlag("Driver zone", "driverOn"); climateFlag("Passenger zone", "passengerOn") }
            climateCelsius("Driver target", "driverTargetC")
            climateCelsius("Driver current", "driverCurrentC")
            climateCelsius("Passenger target", "passengerTargetC")
            climateCelsius("Passenger current", "passengerCurrentC")
            HStack { climateFlag("Fan", "fanOn"); climateLevel("Fan level", "fanLevel", 0...7); climateFlag("Fan AUTO", "fanAuto") }
            if full {
                HStack { climateLevel("Front defrost", "frontDefrost", 0...1); climateLevel("Rear defrost", "rearDefrost", 0...1) }
                HStack {
                    climateLevel("Driver seat", "driverSeatLevel", 0...Int(VDPCatalog.seatLevelMax)); climateFlag("on", "driverSeatOn")
                    climateLevel("Passenger seat", "passengerSeatLevel", 0...Int(VDPCatalog.seatLevelMax)); climateFlag("on", "passengerSeatOn")
                }
            } else {
                Text("Defrost and seat heating: set ultraprobe.accessory.climate.full on").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var radioCard: some View {
        let r = controller.vdpVehicle.radio ?? RadioState()
        return VDCard(title: "Radio (VDP Media, SIMULATED tuner) — the iPhone tunes it too") {
            Picker("Source", selection: Binding(get: { r.source.rawValue }, set: { vehSet("radio.source", $0) })) {
                ForEach(RadioState.Source.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            HStack {
                Text("FM")
                Stepper(String(format: "%.1f MHz", Double(r.fmFrequencyKHz) / 1000), value: Binding(
                    get: { r.fmFrequencyKHz },
                    set: { vehSet("radio.frequency", String($0)) }), in: RadioState.fmLowKHz...RadioState.fmHighKHz, step: RadioState.fmStepKHz)
                Spacer()
                Button("Seek ◀") { vehSet("radio.seek", "down") }
                Button("Seek ▶") { vehSet("radio.seek", "up") }
                Toggle("Playing", isOn: Binding(get: { r.playing }, set: { vehSet("radio.playing", $0 ? "true" : "false") }))
            }
            .controlSize(.small)
            VDRow(label: "Tuned", value: r.station.map { "\($0.name) (\($0.id))" } ?? "no listed station")
            ForEach(RadioState.Source.allCases, id: \.rawValue) { src in
                Text("\(src.rawValue) STATIONS").font(.caption2).foregroundStyle(.secondary)
                ForEach(r.stations(src), id: \.id) { st in
                    Button {
                        vehSet("radio.station", st.id)
                    } label: {
                        Text((r.current(src) == st.id ? "● " : "○ ") + st.name
                             + (st.frequencyKHz.map { String(format: "  %.1f MHz", Double($0) / 1000) } ?? ""))
                    }
                    .buttonStyle(.link)
                }
            }
            Text("veh set radio.source|frequency|station|playing|seek|fmStations|dabStations").font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Cluster content (VDP `clusterContent`; values held by `VDPService`)

    @State private var noticeTitle = "OCBM"
    @State private var noticeText = "Test notice"
    @State private var noticeSymbol = "info.circle"
    @State private var clusterError: String?

    private func clusterString(_ iid: Int) -> String {
        switch controller.vdp.carValues[iid] {
        case .string(let s)?: return s
        case .fragment(let f)?: if case .string(let s)? = try? f.decoded() { return s }; return ""
        default: return ""
        }
    }

    private func clusterFlag(_ iid: Int) -> Bool {
        switch controller.vdp.carValues[iid] {
        case .bool(let b)?: return b
        case .fragment(let f)?: if case .bool(let b)? = try? f.decoded() { return b }; return false
        default: return false
        }
    }

    private func zonePicker(_ zone: Int) -> some View {
        let iids = VDPCatalog.requestContent(zone)
        let current = clusterString(iids.url)
        let choices = VDPCatalog.clusterPresets.contains(current) ? VDPCatalog.clusterPresets : VDPCatalog.clusterPresets + [current]
        return HStack {
            Picker(VDPCatalog.clusterZones[zone], selection: Binding(
                get: { current },
                set: { clusterError = VDPService.shared.clusterSet(zone: zone, url: $0.isEmpty ? "none" : $0); controller.reload() })) {
                ForEach(choices, id: \.self) { Text($0.isEmpty ? "none" : $0).tag($0) }
            }
            Text(clusterFlag(iids.on) ? "on" : "off").font(.caption).foregroundStyle(.secondary)
        }
        .help("veh set cluster.\(VDPCatalog.clusterZones[zone]) <url|none>")
    }

    private var clusterCard: some View {
        let temp = VDPCatalog.temporaryContent(0)
        return VDCard(title: "Cluster content (VDP, SIMULATED) — zone urls and notices") {
            ForEach(VDPCatalog.clusterZones.indices, id: \.self) { zonePicker($0) }
            Button("Next preset (\(VDPCatalog.clusterZones[VDPCatalog.clusterCycleZone]))") {
                clusterError = VDPService.shared.clusterNext(); controller.reload()
            }
            .controlSize(.small)
            HStack {
                TextField("Title", text: $noticeTitle).frame(width: 120)
                TextField("Text", text: $noticeText)
                TextField("SF Symbol", text: $noticeSymbol).frame(width: 140)
            }
            HStack {
                Button("Post notice") {
                    clusterError = VDPService.shared.notify(title: noticeTitle, text: noticeText, symbol: noticeSymbol); controller.reload()
                }
                Button("Close notice") { clusterError = VDPService.shared.closeNotice(); controller.reload() }
                Spacer()
                Text("temporary zone1: \(clusterString(temp.url).isEmpty ? "—" : clusterString(temp.url)) \(clusterFlag(temp.on) ? "on" : "off")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .controlSize(.small)
            if let clusterError { Text(clusterError).font(.caption).foregroundStyle(.red) }
            Text("veh set cluster.zone1|zone2 <url> | veh cluster next | veh notify <title>|<text>|<symbol> | veh notify close")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Cluster gauges: the simulator fields (`veh set speed|rpm|gear|fuel|power`), the demo drive,
    /// and the values the enabled VehicleMotion / DriveState / engine accessories provide.
    private var gaugesCard: some View {
        let v = controller.accessory.vehicle, cv = controller.vdp.carValues
        func sent(_ iid: Int) -> String { cv[iid].map { VDP.describe(iid: iid, value: $0) } ?? "—" }
        func slider(_ label: String, _ field: String, _ value: Double?, _ range: ClosedRange<Double>, _ step: Double, _ unit: String) -> some View {
            HStack {
                Text(label).frame(width: 90, alignment: .leading)
                Slider(value: Binding(get: { value ?? range.lowerBound },
                                      set: { _ = AccessoryFeedsService.shared.set(field: field, value: String(Int($0))); controller.reload() }),
                       in: range, step: step)
                Text(value.map { "\(Int($0)) \(unit)" } ?? "auto").monospacedDigit().frame(width: 80, alignment: .trailing)
                Button("auto") { _ = AccessoryFeedsService.shared.set(field: field, value: "none"); controller.reload() }.controlSize(.small)
            }
        }
        return VDCard(title: "Gauges (VDP VehicleMotion / DriveState / engine, SIMULATED)") {
            Toggle("Demo drive (0–\(Int(DriveSimulator.demoTopKmh)) km/h, gear changes, 1 change/s)", isOn: Binding(
                get: { VDPService.shared.demoDrive },
                set: { VDPService.shared.setDemoDrive($0); controller.reload() }))
                .toggleStyle(.switch)
                .help("veh demo on|off — overrides speed, rpm, gear, power while on")
            slider("Speed", "speed", v.speedKmh, 0...Double(VDPCatalog.maxKmh), 1, "km/h")
            slider("RPM", "rpm", v.engineRpm, 0...8000, 50, "rpm")
            slider("Fuel", "fuel", v.fuelPercent, 0...100, 1, "%")
            Picker("Gear", selection: Binding(
                get: { v.gear.map { g in g == .drive ? (v.gearPosition.map { "D\($0)" } ?? "D") : g.rawValue } ?? "none" },
                set: { _ = AccessoryFeedsService.shared.set(field: "gear", value: $0); controller.reload() })) {
                Text("auto").tag("none")
                ForEach(["park", "reverse", "neutral", "D", "D1", "D2", "D3", "D4", "D5", "D6"], id: \.self) { Text($0).tag($0) }
            }
            .help("veh set gear P|R|N|D|D<n>|none — none: D while moving / P standing, position from the speed")
            VDRow(label: "Sent: speed km/h / mph", value: "\(sent(770)) / \(sent(771))")
            VDRow(label: "Sent: transmission / position", value: "\(sent(1026)) / \(sent(1027))")
            VDRow(label: "Sent: rpm / state", value: "\(sent(VDPCatalog.rpmIID)) / \(sent(VDPCatalog.rpmStateIID))")
            VDRow(label: "Sent: fuel % / state", value: "\(sent(VDPCatalog.fuelLevelIID)) / \(sent(VDPCatalog.fuelStateIID))")
            VDRow(label: "Sent: power kW / uiSceneState", value: "\(sent(VDPCatalog.powerIID)) / \(sent(VDPCatalog.uiSceneStateIID))")
            if !controller.vdp.accessories.contains("engine") {
                Text("RPM, fuel, coolant and uiSceneState: set ultraprobe.accessory.engine on").font(.caption).foregroundStyle(.secondary)
            }
            Text("veh set speed|rpm|gear|fuel|power <v|none> | veh demo on|off").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func loadEditor() {
        let spec = controller.sourceSpec
        if spec.hasPrefix("file ") {
            kind = "file"; filePath = String(spec.dropFirst(5))
        } else if spec.hasPrefix("fixed ") {
            kind = "fixed"
            let p = spec.dropFirst(6).split(separator: ",").map(String.init)
            if p.count == 4 { lat = p[0]; lon = p[1]; speed = p[2]; heading = p[3] }
        } else {
            kind = spec
        }
    }

    private func apply() {
        let spec: String
        switch kind {
        case "file": spec = "file \(filePath)"
        case "fixed": spec = "fixed \(lat),\(lon),\(speed.isEmpty ? "0" : speed),\(heading.isEmpty ? "0" : heading)"
        default: spec = kind
        }
        error = controller.selectSource(spec)
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "gpx"), UTType(filenameExtension: "nmea"),
                                     .plainText, .xml, .data].compactMap { $0 }
        if panel.runModal() == .OK, let url = panel.url { filePath = url.path }
    }
}

// MARK: - AppKit host

final class VehicleDataWindowController: NSWindowController {
    static let shared = VehicleDataWindowController()

    private convenience init() {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        win.title = "Vehicle Data — SIMULATED"
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: VehicleDataPanel())
        self.init(window: win)
    }

    func show() {
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }
}
