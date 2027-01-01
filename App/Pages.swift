import SwiftUI

struct OverviewView: View {
    @Environment(AppModel.self) private var app

    private var summary: [PrinterStatus.Field] {
        var out: [PrinterStatus.Field] = []
        func add(_ name: String, _ value: String?) { if let value { out.append(.init(name: name, value: value)) } }
        add("Serial number", app.serial ?? app.status?.serial)
        add("Firmware", app.firmware)
        add("MAC address", app.mac ?? app.networkInfo.first { $0.name.hasSuffix("MAC address") }?.value)
        add("First use", app.statistic("First TI received time"))
        add("Pages", app.statistic("Total print page counter") ?? app.networkInfo.first { $0.name == "Total printed pages" }?.value)
        add("Power off timer", app.networkInfo.first { $0.name == "Power off timer" }?.value)
        return out
    }

    var body: some View {
        Page {
            header
            if let problem = app.eepromProblem { Note(text: problem) }
            if let s = app.status {
                if let e = s.error { Note(text: e, symbol: "xmark.octagon.fill", color: .red) }
                ForEach(s.warnings, id: \.self) { Note(text: $0) }
                if !s.inks.isEmpty {
                    Card("Ink", symbol: "drop.fill") {
                        HStack(alignment: .top, spacing: 18) {
                            ForEach(Array(s.inks.enumerated()), id: \.offset) { _, ink in InkTank(ink: ink) }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            if !app.waste.isEmpty {
                Card("Waste ink", symbol: "drop.triangle") {
                    ForEach(app.waste, id: \.self) { WasteBar(level: $0) }
                }
            }
            Card("Printer", symbol: "printer") { FieldList(fields: summary) }
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(systemName: "printer.fill").font(.system(size: 36)).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.deviceName ?? app.modelName).font(.title2.bold())
                Text(app.status?.text ?? "Status unknown").foregroundStyle(app.status?.ready == true ? Color.green : Color.orange)
            }
            Spacer()
            if let url = app.webInterface { Link(destination: url) { Label("Web Interface", systemImage: "safari") } }
        }
    }
}

struct MaintenanceView: View {
    @Environment(AppModel.self) private var app
    @State private var group = ESCP2.NozzleGroup.all
    @State private var power = false
    @State private var confirmClean = false
    @State private var lines = 10
    @State private var sheets = 1

    private var usesMuchInk: Bool { power }

    var body: some View {
        Page {
            if !app.canPrint {
                Note(text: "The demo printer does not print. These functions need a real printer.", symbol: "info.circle.fill", color: .blue)
            }
            Group {
                Card("Test prints", symbol: "checkerboard.rectangle") {
                    Text("Print a nozzle check first. Clean only if lines are missing.").foregroundStyle(.secondary)
                    HStack {
                        Button("Nozzle Check") { app.printNozzleCheck(alternative: false) }.buttonStyle(.borderedProminent)
                        Button("Alternative Nozzle Check") { app.printNozzleCheck(alternative: true) }
                        Button("Color Pattern") { app.printColorPattern() }
                    }
                    Text("The color pattern is made for the XP-200 series. Other models may print it incorrectly.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Card("Head cleaning", symbol: "sparkles") {
                    Picker("Nozzles", selection: $group) {
                        ForEach(ESCP2.NozzleGroup.allCases) { Text($0.title).tag($0) }
                    }
                    .frame(maxWidth: 320)
                    Toggle("Power cleaning", isOn: $power)
                    Text("Not every printer can clean black and color separately. Every cleaning uses ink and fills the waste ink pads.")
                        .font(.callout).foregroundStyle(.secondary)
                    if usesMuchInk {
                        Note(text: group == .alternative
                            ? "With the alternative command this starts an initial ink charge, which uses a very large amount of ink."
                            : "Power cleaning uses much more ink than a normal cleaning.")
                    }
                    Button("Clean…") { confirmClean = true }
                }
                Card("Paper", symbol: "doc") {
                    HStack {
                        Stepper("Advance \(lines) lines", value: $lines, in: 1...200)
                        Button("Advance") { app.advancePaper(lines: lines) }
                    }
                    HStack {
                        Stepper("Feed \(sheets) sheet(s)", value: $sheets, in: 1...50)
                        Button("Feed") { app.feedSheets(sheets) }
                    }
                }
            }
            .disabled(!app.canPrint || app.busy != nil)
        }
        .confirmationDialog("Start cleaning: \(group.title)\(power ? ", power cleaning" : "")?", isPresented: $confirmClean) {
            Button("Start Cleaning") { app.clean(group, power: power) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Do not switch the printer off while it is cleaning.")
        }
    }
}

struct WasteView: View {
    @Environment(AppModel.self) private var app
    @State private var confirmTemporary = false

    var body: some View {
        Page {
            if let problem = app.eepromProblem { Note(text: problem) }
            Card("Fill levels", symbol: "drop.triangle") {
                if app.waste.isEmpty { Text("No counter values available.").foregroundStyle(.secondary) }
                ForEach(app.waste, id: \.self) { WasteBar(level: $0) }
                ForEach(Array((app.status?.boxes ?? []).enumerated()), id: \.offset) { n, box in
                    HStack {
                        Text("Maintenance box \(n + 1)")
                        Spacer()
                        Text(box.state + (box.resetCount.map { ", \($0) temporary reset(s)" } ?? "")).foregroundStyle(.secondary)
                    }
                }
            }
            Note(text: "The counters only estimate how much ink went into the absorbent pads. Resetting a counter does not empty the pads. Replace or check them first, otherwise ink can leak.")
            Card("Temporary reset", symbol: "lock.open") {
                Text("Lifts the printing lock until the printer is switched off. Changes nothing permanently and works on many printers with blocked EEPROM access.")
                Button("Lift Lock…") { confirmTemporary = true }.disabled(app.busy != nil)
            }
            Card("Permanent reset", symbol: "arrow.counterclockwise") {
                Text("Writes the reset values of the selected model to the EEPROM. All affected bytes are shown before anything is written.")
                Button("Review Reset…") { app.resetWaste() }
                    .disabled(!app.eepromReady || !app.canResetWaste || app.busy != nil)
                if app.config != nil && !app.canResetWaste {
                    Text("The reset values of this model are unknown.").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .confirmationDialog("Lift the waste ink lock?", isPresented: $confirmTemporary) {
            Button("Lift Lock") { app.temporaryWasteReset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Replace or check the waste ink pads first. Watch for leaking ink.")
        }
    }
}

struct PrinterSettingsView: View {
    @Environment(AppModel.self) private var app
    @State private var minutes = ""
    @State private var firstUse = Date()
    @State private var mac = ""
    @State private var serial = ""

    private let restart = "The change takes effect after the printer has been switched off and on again."

    private var timer: String? { app.statistic("Power off timer") }
    private var date: String? { app.statistic("First TI received time") }

    var body: some View {
        Page {
            if let problem = app.eepromProblem { Note(text: problem) }
            if app.eepromReady && timer == nil && date == nil && app.mac == nil && app.serial == nil {
                Note(text: "No adjustable settings are known for this model.", symbol: "info.circle.fill", color: .blue)
            }
            Group {
                if let timer {
                    Card("Power off timer", symbol: "power") {
                        current("\(timer) minutes")
                        HStack {
                            TextField("Minutes", text: $minutes).textFieldStyle(.roundedBorder).frame(width: 120)
                            Button("Review Change…") {
                                let value = Int(minutes.trimmingCharacters(in: .whitespaces)) ?? -1
                                app.prepare("Set power off timer", message: restart) { try EpsonPrinter.powerOffTimer($0, minutes: value) }
                            }
                            .disabled(minutes.isEmpty)
                        }
                    }
                }
                if let date {
                    Card("First use", symbol: "calendar") {
                        current(date)
                        HStack {
                            DatePicker("Date", selection: $firstUse, displayedComponents: .date).labelsHidden()
                            Button("Review Change…") {
                                let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: firstUse)
                                let value = FirstUseDate(year: c.year ?? 0, month: c.month ?? 0, day: c.day ?? 0)
                                app.prepare("Set date of first use", message: restart) { try EpsonPrinter.firstUse($0, date: value) }
                            }
                        }
                    }
                }
                if let address = app.mac {
                    Card("WiFi MAC address", symbol: "wifi") {
                        current(address)
                        HStack {
                            TextField("AA-BB-CC-DD-EE-FF", text: $mac).textFieldStyle(.roundedBorder).frame(width: 200)
                            Button("Review Change…") {
                                let value = mac
                                app.prepare("Set WiFi MAC address",
                                            message: "A wrong or duplicate address disconnects the printer from the network, and this app can then no longer reach it. \(restart)",
                                            acknowledgement: "I have noted the current address") { try EpsonPrinter.wifiMAC($0, text: value) }
                            }
                            .disabled(mac.isEmpty)
                        }
                    }
                }
                if let number = app.serial {
                    Card("Serial number", symbol: "number") {
                        current(number)
                        HStack {
                            TextField("10 characters", text: $serial).textFieldStyle(.roundedBorder).frame(width: 200)
                            Button("Review Change…") {
                                let value = serial.uppercased()
                                app.prepare("Set serial number",
                                            message: "Meant for restoring the number printed on the device, for example after an exchange of the main board. \(restart)",
                                            acknowledgement: "I have noted the current serial number") { try EpsonPrinter.serialNumber($0, text: value) }
                            }
                            .disabled(serial.isEmpty)
                        }
                    }
                }
            }
            .disabled(app.busy != nil)
        }
    }

    private func current(_ value: String) -> some View {
        HStack {
            Text("Current value").foregroundStyle(.secondary)
            Text(value).fontWeight(.medium).textSelection(.enabled)
        }
    }
}

struct DetailsView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Page {
            HStack {
                Spacer()
                Button("Copy Report") { Files.copy(app.report()) }
                Button("Save Report…") { Files.save(app.report(), name: "printer-report.txt", model: app) }
            }
            if let s = app.status, !s.details.isEmpty { Card("Status block", symbol: "waveform") { FieldList(fields: s.details) } }
            if !app.statistics.isEmpty { Card("Counters", symbol: "number.square") { FieldList(fields: app.statistics) } }
            if !app.inkCounters.isEmpty { Card("Ink replacement counters", symbol: "drop") { FieldList(fields: app.inkCounters) } }
            ForEach(app.cartridges, id: \.self) { c in
                Card("Cartridge \(c.slot)", symbol: "shippingbox") { FieldList(fields: c.fields) }
            }
            if app.headID != nil || !app.fatalErrors.isEmpty {
                Card("Hardware", symbol: "cpu") {
                    FieldList(fields: (app.headID.map { [.init(name: "Print head ID", value: $0)] } ?? [])
                        + (app.fatalErrors.isEmpty ? [] : [.init(name: "Last fatal errors", value: app.fatalErrors.joined(separator: " "))]))
                }
            }
            Card("Network", symbol: "network") { FieldList(fields: app.networkInfo) }
        }
    }
}

struct HistoryView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        if app.journal.isEmpty {
            ContentUnavailableView("No changes yet", systemImage: "clock.arrow.circlepath",
                                   description: Text("Every byte that OpenPrinterCom writes is recorded here and can be restored."))
        } else {
            Page {
                ForEach(app.journal) { entry in
                    Card(entry.title, symbol: entry.failure == nil ? "checkmark.circle" : "exclamationmark.triangle") {
                        Text("\(entry.date.formatted(date: .abbreviated, time: .shortened)), \(entry.model) at \(entry.host)")
                            .foregroundStyle(.secondary)
                        if let f = entry.failure { Text(f).foregroundStyle(.orange) }
                        Text(entry.records.map { "\($0.address): \($0.previous) → \($0.value)" }.joined(separator: ",  "))
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                        Button("Undo…") { app.undo(entry) }.disabled(!app.eepromReady || app.busy != nil)
                    }
                }
            }
        }
    }
}

struct LogView: View {
    @Environment(AppModel.self) private var app

    private func color(_ level: LogEntry.Level) -> Color {
        switch level {
        case .info: return .secondary
        case .note: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func line(_ e: LogEntry) -> String { "\(e.date.formatted(date: .omitted, time: .standard))  \(e.text)" }

    var body: some View {
        List(app.log) { entry in
            HStack(alignment: .firstTextBaseline) {
                Circle().fill(color(entry.level)).frame(width: 7, height: 7)
                Text(line(entry)).font(.callout.monospaced()).textSelection(.enabled)
            }
        }
        .toolbar {
            ToolbarItem { Button("Copy Log") { Files.copy(app.log.map(line).joined(separator: "\n")) } }
            ToolbarItem { Button("Clear Log") { app.clearLog() } }
        }
    }
}
