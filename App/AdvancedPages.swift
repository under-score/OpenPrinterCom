import SwiftUI

struct EEPROMView: View {
    @Environment(AppModel.self) private var app
    @State private var selected: Int?
    @State private var newValue = ""
    @State private var batch = ""
    @State private var showBatch = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problem = app.eepromProblem { Note(text: problem) }
            HStack {
                Button(app.eeprom.isEmpty ? "Read EEPROM" : "Read Again") { app.readEEPROM() }
                    .buttonStyle(.borderedProminent)
                Button("Save Backup…") { saveBackup() }.disabled(app.eeprom.isEmpty)
                Button("Restore Backup…") { if let data = Files.open(model: app) { app.restore(from: data) } }.disabled(app.eeprom.isEmpty)
                Button("Write List…") { showBatch = true }
                Spacer()
            }
            .disabled(!app.eepromReady || app.busy != nil)

            if app.eeprom.isEmpty {
                ContentUnavailableView("EEPROM not read yet", systemImage: "memorychip",
                                       description: Text("Reading can take a few minutes. Save a backup before you change anything."))
            } else {
                if !app.previousEEPROM.isEmpty {
                    Text("Orange: changed since the previous reading.").font(.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(stride(from: 0, to: app.eeprom.count, by: 16)), id: \.self) { row($0) }
                    }
                    .padding(8)
                }
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                editor
            }
        }
        .padding(20)
        .sheet(isPresented: $showBatch) { batchSheet }
    }

    private func row(_ start: Int) -> some View {
        HStack(spacing: 2) {
            Text(String(format: "%04X", start)).foregroundStyle(.secondary).frame(width: 46, alignment: .leading)
            ForEach(start..<min(start + 16, app.eeprom.count), id: \.self) { cell($0) }
            Text(text(start)).foregroundStyle(.secondary).padding(.leading, 10)
        }
        .font(.system(.callout, design: .monospaced))
    }

    private func cell(_ address: Int) -> some View {
        let value = app.eeprom[address]
        let changed = app.previousEEPROM.indices.contains(address) && app.previousEEPROM[address] != value
        return Text(String(format: "%02X", value))
            .foregroundStyle(changed ? Color.orange : value == 0 ? Color.secondary : Color.primary)
            .frame(width: 26, height: 20)
            .background(selected == address ? Color.accentColor.opacity(0.3) : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .onTapGesture { selected = address; newValue = String(value) }
            .help("\(address)")
    }

    private func text(_ start: Int) -> String {
        String(String.UnicodeScalarView(app.eeprom[start..<min(start + 16, app.eeprom.count)].map {
            (32...126).contains($0) ? Unicode.Scalar(UInt8($0)) : "."
        }))
    }

    @ViewBuilder private var editor: some View {
        if let a = selected, app.eeprom.indices.contains(a) {
            HStack {
                Text(String(format: "Address %d (0x%04X): %d (0x%02X)", a, a, app.eeprom[a], app.eeprom[a])).monospacedDigit()
                TextField("New value", text: $newValue).textFieldStyle(.roundedBorder).frame(width: 90)
                Button("Review Change…") { propose("\(a): \(newValue)") }
                    .disabled(!app.eepromReady || app.busy != nil)
                Spacer()
                if let use = usage(a) { Text(use).foregroundStyle(.secondary) }
            }
        } else {
            Text("Click a byte to inspect or change it.").foregroundStyle(.secondary)
        }
    }

    private var batchSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Write a list of bytes").font(.title2.bold())
            Text("Pairs of address and value, decimal or hexadecimal, for example 24: 0, 0x19: 0x00.").foregroundStyle(.secondary)
            TextEditor(text: $batch).font(.body.monospaced()).frame(height: 120).border(.separator)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { showBatch = false }.keyboardShortcut(.cancelAction)
                Button("Review Change…") {
                    showBatch = false
                    // Let this sheet close before the confirmation sheet opens.
                    Task {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        propose(batch)
                    }
                }
                .disabled(batch.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func propose(_ text: String) {
        do {
            let writes = try AppModel.parseWrites(text)
            app.prepare("Write EEPROM", message: "Wrong values can make the printer unusable. Save a backup first.",
                        acknowledgement: "I know what these cells do") { _ in writes }
        } catch { app.errorMessage = error.localizedDescription }
    }

    private func saveBackup() {
        do {
            let stamp = Date().formatted(.iso8601.year().month().day())
            Files.save(try app.backup(), name: "eeprom-\(app.modelName)-\(stamp).json", model: app)
        } catch { app.errorMessage = error.localizedDescription }
    }

    /// Meaning of a cell according to the printer table.
    private func usage(_ a: Int) -> String? {
        guard let c = app.config else { return nil }
        if let s = c.stats?.first(where: { $0.oids.contains(a) }) { return s.name }
        if let w = c.waste?.first(where: { $0.oids.contains(a) }) { return WasteBar.title(w.name) }
        if c.serialNumber?.contains(where: { $0.contains(a) }) == true { return "Serial number" }
        if c.wifiMAC?.contains(a) == true { return "WiFi MAC address" }
        if let i = c.inkCounters?.first(where: { $0.oid == a }) { return "Ink counter \(i.color) \(i.counter)" }
        if c.fatalErrors?.contains(a) == true { return "Error history" }
        if c.rawWasteReset?.contains(where: { $0.first == a }) == true { return "Changed by the waste ink reset" }
        return nil
    }
}

struct KeysView: View {
    @Environment(AppModel.self) private var app
    @State private var testWriteKey = false
    @State private var confirm = false
    @State private var name = ""

    var body: some View {
        Page {
            if let c = app.config {
                Card("Selected model: \(app.modelName)", symbol: "key") {
                    FieldList(fields: [
                        .init(name: "Read key", value: c.readKey.map(String.init).joined(separator: ", ")),
                        .init(name: "Write key", value: c.writeKey.map(AppModel.keyText) ?? "Unknown"),
                    ])
                }
            }
            Card("Detect keys", symbol: "magnifyingglass") {
                Text("For printers that are not in the table. The known keys are tried first, then all 65536 combinations. That can take a long time. Disable the automatic power off of the printer before.")
                Toggle("Also determine the write key", isOn: $testWriteKey)
                if testWriteKey {
                    Note(text: "To test a write key, the last byte of the serial number is changed, read back and restored immediately. Do not switch the printer off during the test.")
                }
                Button("Start Detection…") { confirm = true }.disabled(app.busy != nil)
            }
            if let d = app.detection {
                Card("Result", symbol: "checkmark.seal") {
                    FieldList(fields: [
                        .init(name: "Read key", value: d.readKey.map(String.init).joined(separator: ", ")),
                        .init(name: "Write key", value: d.writeKey.map(AppModel.keyText) ?? "Not determined"),
                        .init(name: "Serial number", value: d.serial ?? "Not found"),
                        .init(name: "Models with the same keys", value: d.matchingModels.isEmpty ? "None" : d.matchingModels.joined(separator: ", ")),
                    ])
                    HStack {
                        TextField("Name of the new model", text: $name).textFieldStyle(.roundedBorder).frame(width: 220)
                        Button("Add to Table") { app.saveDetection(as: name) }.disabled(name.isEmpty || app.busy != nil)
                    }
                    Text("Equal keys do not prove an equal memory layout. Compare the readings before using the reset of another model.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .confirmationDialog("Start the key detection?", isPresented: $confirm) {
            Button("Start") { app.detectKeys(includeWriteKey: testWriteKey) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(testWriteKey ? "One byte of the serial number is changed and restored for each tested write key." : "Only read requests are sent.")
        }
    }
}
