import SwiftUI

enum Pane: String, CaseIterable, Identifiable, Hashable {
    case overview, maintenance, waste, settings, eeprom, keys, details, history, log

    var id: String { rawValue }
    static let basic: [Pane] = [.overview, .maintenance, .waste, .settings]
    static let advanced: [Pane] = [.eeprom, .keys, .details, .history, .log]

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .maintenance: return "Maintenance"
        case .waste: return "Waste Ink"
        case .settings: return "Printer Settings"
        case .eeprom: return "EEPROM"
        case .keys: return "Access Keys"
        case .details: return "Details"
        case .history: return "Change History"
        case .log: return "Log"
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.50percent"
        case .maintenance: return "wrench.and.screwdriver"
        case .waste: return "drop.triangle"
        case .settings: return "slider.horizontal.3"
        case .eeprom: return "memorychip"
        case .keys: return "key"
        case .details: return "list.bullet.rectangle"
        case .history: return "clock.arrow.circlepath"
        case .log: return "text.alignleft"
        }
    }

    var needsConnection: Bool { self != .history && self != .log }
}

struct ContentView: View {
    @Environment(AppModel.self) private var app
    @State private var section: Pane? = .overview

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            List(selection: $section) {
                Section("Printer") { ForEach(Pane.basic) { row($0) } }
                Section("Advanced") { ForEach(Pane.advanced) { row($0) } }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 280)
            .safeAreaInset(edge: .bottom) { ConnectionBadge().padding(10) }
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .bottom) { if app.busy != nil { BusyBar() } }
                .navigationTitle(section?.title ?? "OpenPrinterCom")
                .toolbar {
                    ToolbarItem { ModelPicker() }
                    ToolbarItem {
                        Button { app.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                            .disabled(!app.isConnected || app.busy != nil)
                            .help("Read all values again")
                    }
                }
        }
        .sheet(item: $app.plan) { plan in ChangePlanSheet(plan: plan).environment(app) }
        .alert("Operation failed", isPresented: presence($app.errorMessage)) {
            Button("OK") {}
        } message: { Text(app.errorMessage ?? "") }
        .alert("Done", isPresented: presence($app.noticeMessage)) {
            Button("OK") {}
        } message: { Text(app.noticeMessage ?? "") }
    }

    private func presence(_ message: Binding<String?>) -> Binding<Bool> {
        Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })
    }

    private func row(_ s: Pane) -> some View {
        Label(s.title, systemImage: s.symbol).tag(s)
    }

    @ViewBuilder private var detail: some View {
        let current = section ?? .overview
        if current.needsConnection && !app.isConnected {
            ConnectView()
        } else {
            switch current {
            case .overview: OverviewView()
            case .maintenance: MaintenanceView()
            case .waste: WasteView()
            case .settings: PrinterSettingsView()
            case .eeprom: EEPROMView()
            case .keys: KeysView()
            case .details: DetailsView()
            case .history: HistoryView()
            case .log: LogView()
            }
        }
    }
}

struct ConnectionBadge: View {
    @Environment(AppModel.self) private var app

    private var color: Color {
        switch app.connection {
        case .connected: return app.isDemo ? .blue : .green
        case .connecting: return .yellow
        case .failed: return .red
        case .none: return .gray
        }
    }

    private var text: String {
        switch app.connection {
        case .connected: return app.isDemo ? "Demo printer" : app.isUSB ? "USB: \(app.deviceName ?? app.modelName)" : app.host
        case .connecting: return "Connecting"
        case .failed: return "Connection failed"
        case .none: return "Not connected"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(text).lineLimit(1)
            Spacer()
            if app.isConnected {
                Button { app.disconnect() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .disabled(app.busy != nil)
                    .help("Disconnect")
            }
        }
        .font(.callout)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct BusyBar: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 12) {
            if let p = app.progress {
                ProgressView(value: p).frame(width: 160)
                Text("\(Int(p * 100)) %").monospacedDigit().foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(app.busy ?? "")
            Spacer()
            Button("Cancel") { app.cancel() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

/// Lists old and new values of all affected bytes before anything is written.
struct ChangePlanSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var acknowledged = false
    private let plan: ChangePlan

    init(plan: ChangePlan) { self.plan = plan }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(plan.title).font(.title2.bold())
            Text(plan.message).fixedSize(horizontal: false, vertical: true)
            Table(plan.rows) {
                TableColumn("Address") { (row: ChangePlan.Row) in Text(String(format: "%d (0x%04X)", row.write.address, row.write.address)).monospacedDigit() }
                TableColumn("Current") { (row: ChangePlan.Row) in Text("\(row.current)").monospacedDigit() }
                TableColumn("New") { (row: ChangePlan.Row) in
                    Text("\(row.target)")
                        .monospacedDigit()
                        .fontWeight(row.changes ? .semibold : .regular)
                        .foregroundStyle(row.changes ? Color.accentColor : Color.secondary)
                }
            }
            .frame(height: 220)
            Text(plan.changeCount == 0 ? "All cells already hold these values." : "\(plan.changeCount) of \(plan.rows.count) byte(s) will change. Each byte is read back, and the old values are kept in Change History.")
                .font(.callout)
                .foregroundStyle(.secondary)
            if let text = plan.acknowledgement { Toggle(text, isOn: $acknowledged) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Write to Printer") { app.apply(plan) }
                    .buttonStyle(.borderedProminent)
                    .disabled(plan.changeCount == 0 || (plan.acknowledgement != nil && !acknowledged))
            }
        }
        .padding(22)
        .frame(width: 540)
    }
}
