import Foundation
import Observation

struct LogEntry: Identifiable, Hashable, Sendable {
    enum Level: Sendable { case info, note, warning, error }
    let id = UUID()
    var date = Date()
    var level: Level
    var text: String
}

/// A completed write operation, kept on disk so that it can be undone.
struct JournalEntry: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var date = Date()
    var host: String
    var model: String
    var title: String
    var records: [WriteRecord]
    var failure: String?
}

/// A change that waits for confirmation. Current values are already read.
struct ChangePlan: Identifiable, Sendable {
    struct Row: Identifiable, Hashable, Sendable {
        var write: PlannedWrite
        var current: Int
        var id: Int { write.address }
        var target: Int { write.target(current: current) }
        var changes: Bool { target != current }
    }

    let id = UUID()
    var title: String
    var message: String
    /// Text of a checkbox that must be ticked before the change can be applied.
    var acknowledgement: String?
    var rows: [Row]
    var changeCount: Int { rows.filter(\.changes).count }
}

struct EEPROMBackup: Codable, Sendable {
    var created = Date()
    var model: String
    var serial: String?
    var start: Int
    var bytes: [Int]
}

struct KeyDetectionResult: Hashable, Sendable {
    var readKey: [Int]
    var writeKey: [Int]?
    var serial: String?
    var serialAddresses: [Int]
    var matchingModels: [String]
}

@MainActor
@Observable
final class AppModel {
    enum Connection: Equatable { case none, connecting, connected, failed(String) }

    // Selection
    var host = ""
    var modelName = "" { didSet { if oldValue != modelName { modelChanged() } } }
    private(set) var database: PrinterDatabase

    // State
    private(set) var connection = Connection.none
    private(set) var isDemo = false
    private(set) var busy: String?
    private(set) var progress: Double?
    var errorMessage: String?
    var noticeMessage: String?
    var plan: ChangePlan?

    // Data
    private(set) var discovered: [DiscoveredPrinter] = []
    private(set) var otherDevices: [DiscoveredPrinter] = []
    private(set) var scanFinished = false
    private(set) var status: PrinterStatus?
    private(set) var deviceName: String?
    private(set) var firmware: String?
    private(set) var networkInfo: [PrinterStatus.Field] = []
    private(set) var statistics: [PrinterStatus.Field] = []
    private(set) var inkCounters: [PrinterStatus.Field] = []
    private(set) var cartridges: [Cartridge] = []
    private(set) var waste: [WasteLevel] = []
    private(set) var serial: String?
    private(set) var mac: String?
    private(set) var headID: String?
    private(set) var fatalErrors: [String] = []
    /// Reason why the EEPROM cannot be read, or nil if access works.
    private(set) var eepromProblem: String?
    private(set) var eeprom: [Int] = []
    private(set) var previousEEPROM: [Int] = []
    private(set) var detection: KeyDetectionResult?
    private(set) var lastRefresh: Date?

    private(set) var log: [LogEntry] = []
    private(set) var journal: [JournalEntry] = []

    private let defaults: UserDefaults
    private let folder: URL
    private let colorPattern: [UInt8]
    private let usb: (any USBProvider)?
    private var transport: (any PrinterTransport)?
    private var currentTask: Task<Void, Never>?
    private var restoring = true

    init(databaseJSON: Data, colorPattern: Data = Data(), defaults: UserDefaults = .standard, folder: URL? = nil, usb: (any USBProvider)? = nil) {
        self.usb = usb
        self.defaults = defaults
        self.colorPattern = Array(colorPattern)
        self.folder = folder ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OpenPrinterCom", isDirectory: true)
        do { database = try PrinterDatabase(json: databaseJSON) } catch {
            database = PrinterDatabase()
            errorMessage = "The printer table could not be read: \(error.localizedDescription)"
        }
        if let data = try? Data(contentsOf: userDatabaseURL), let own = try? PrinterDatabase(json: data) { database.merge(own) }
        if let data = try? Data(contentsOf: journalURL), let j = try? JSONDecoder().decode([JournalEntry].self, from: data) { journal = j }
        host = defaults.string(forKey: "host") ?? ""
        modelName = defaults.string(forKey: "model") ?? ""
        restoring = false
    }

    private var userDatabaseURL: URL { folder.appendingPathComponent("my-printers.json") }
    private var journalURL: URL { folder.appendingPathComponent("journal.json") }

    var config: PrinterConfig? { database.models[modelName] }
    var isConnected: Bool { connection == .connected }
    var isUSB: Bool { transport is USBTransport }
    var canPrint: Bool { isConnected && transport?.supportsPrinting == true }
    var eepromReady: Bool { isConnected && config != nil && eepromProblem == nil }
    var webInterface: URL? { isConnected && !isDemo && !isUSB ? URL(string: "http://\(transport?.host ?? host)/") : nil }

    private func printer() throws -> EpsonPrinter {
        guard let transport else { throw PrinterError.invalidInput("Connect to a printer first.") }
        return EpsonPrinter(transport: transport, config: config)
    }

    // MARK: Logging

    func add(_ level: LogEntry.Level, _ text: String) {
        log.append(LogEntry(level: level, text: text))
        if log.count > 2000 { log.removeFirst(log.count - 2000) }
    }

    func clearLog() { log = [] }

    // MARK: Running one operation at a time

    /// Starts an operation. Returns the task so that tests can wait for it.
    @discardableResult
    func run(_ title: String, _ work: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard busy == nil else { return nil }
        busy = title
        progress = nil
        let task = Task {
            do {
                try await work()
            } catch is CancellationError {
                add(.warning, "\(title): cancelled.")
            } catch {
                add(.error, "\(title): \(error.localizedDescription)")
                errorMessage = error.localizedDescription
            }
            busy = nil
            progress = nil
            currentTask = nil
        }
        currentTask = task
        return task
    }

    func cancel() { currentTask?.cancel() }

    // MARK: Discovery and connection

    @discardableResult
    func discover() -> Task<Void, Never>? {
        run("Searching USB and network") { [self] in
            let attached = await usbPrinters()
            discovered = attached
            for p in attached { add(.info, "\(p.name) on USB\(p.usb?.busy == true ? ", in use by another program" : "")") }
            let all: [DiscoveredPrinter]
            do { all = try await Discovery.scan() } catch let e as PrinterError {
                scanFinished = true
                if attached.isEmpty { throw e }
                add(.warning, "Network search: \(e.localizedDescription)")
                return
            }
            discovered = attached + all.filter(\.isEpson)
            otherDevices = all.filter { !$0.isEpson }
            scanFinished = true
            add(.info, "Search finished: \(discovered.count) Epson printer(s), \(otherDevices.count) other device(s).")
            for p in discovered where p.usb == nil { add(.info, "\(p.name) at \(p.ip)") }
        }
    }

    private func usbPrinters() async -> [DiscoveredPrinter] {
        guard let usb else { return [] }
        let list = await Task.detached { usb.list() }.value
        return list.map { DiscoveredPrinter(ip: $0.uri, name: $0.name, usb: $0) }
    }

    /// Shows attached printers without a full search.
    func lookForUSB() async {
        guard busy == nil, !isConnected else { return }
        let attached = await usbPrinters()
        guard busy == nil, !isConnected else { return }
        discovered = attached + discovered.filter { $0.usb == nil }
    }

    @discardableResult
    func connect(to found: DiscoveredPrinter) -> Task<Void, Never>? {
        host = found.ip
        modelName = database.match(found.name) ?? ""
        if let device = found.usb, let usb { return open(USBTransport(printer: device, provider: usb), demo: false) }
        return connect()
    }

    @discardableResult
    func connect() -> Task<Void, Never>? {
        let address = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { errorMessage = "Enter the IP address of the printer or search the network."; return nil }
        guard busy == nil else { return nil }
        if address.lowercased().hasPrefix("usb://") {
            guard let usb, let device = USBPrinter.find(address, in: usb.list()) else {
                errorMessage = PrinterError.usbNotFound.localizedDescription
                return nil
            }
            return open(USBTransport(printer: device, provider: usb), demo: false)
        }
        return open(SNMPTransport(host: address), demo: false)
    }

    @discardableResult
    func connectDemo() -> Task<Void, Never>? {
        guard busy == nil, let demo = database.models["XP-205"] else { return nil }
        modelName = "XP-205"
        return open(SimulatedPrinter(config: demo, latencyNanoseconds: 30_000_000), demo: true)
    }

    @discardableResult
    func open(_ new: any PrinterTransport, demo: Bool) -> Task<Void, Never>? {
        guard busy == nil else { return nil }
        clearData()
        transport = new
        isDemo = demo
        connection = .connecting
        return run("Connecting to \(new.host)") { [self] in
            do {
                try await refreshAll()
                connection = .connected
                if !demo {
                    defaults.set(new.host, forKey: "host")
                    defaults.set(modelName, forKey: "model")
                }
                add(.info, "Connected to \(deviceName ?? new.host).")
            } catch {
                connection = .failed(error is CancellationError ? "Cancelled." : error.localizedDescription)
                transport = nil
                throw error
            }
        }
    }

    func disconnect() {
        guard busy == nil else { return }
        transport = nil
        isDemo = false
        connection = .none
        clearData()
    }

    private func clearData() {
        status = nil; deviceName = nil; firmware = nil; networkInfo = []; cartridges = []
        lastRefresh = nil; detection = nil; plan = nil
        clearModelData()
    }

    private func clearModelData() {
        statistics = []; inkCounters = []; waste = []; serial = nil; mac = nil; headID = nil; fatalErrors = []
        eeprom = []; previousEEPROM = []; eepromProblem = nil
    }

    private func modelChanged() {
        guard !restoring else { return }
        clearModelData()
        plan = nil
        guard isConnected, busy == nil else { return }
        if !isDemo { defaults.set(modelName, forKey: "model") }
        run("Reading \(modelName.isEmpty ? "printer" : modelName)") { [self] in try await refreshModelData() }
    }

    @discardableResult
    func refresh() -> Task<Void, Never>? {
        guard isConnected else { return nil }
        return run("Updating") { [self] in try await refreshAll() }
    }

    private func refreshAll() async throws {
        let p = try printer()
        networkInfo = try await p.networkInfo()
        deviceName = networkInfo.first { $0.name == "Model" }?.value
        if modelName.isEmpty, let d = deviceName, let m = database.match(d) { modelName = m }
        do { status = try await p.status() } catch let e as PrinterError {
            if networkInfo.isEmpty { throw e }
            status = nil
            add(.warning, "Status: \(e.localizedDescription)")
        }
        firmware = try await p.firmware()
        cartridges = try await p.cartridges()
        try await refreshModelData()
        lastRefresh = Date()
    }

    private func refreshModelData() async throws {
        eepromProblem = nil
        guard let c = config else {
            eepromProblem = "Select a printer model to read waste levels, counters and settings."
            return
        }
        let p = try printer()
        do {
            _ = try await p.read(0)
        } catch let e as PrinterError {
            eepromProblem = e.localizedDescription
            add(.warning, e.localizedDescription)
            return
        }
        func optional<T>(_ what: String, _ work: () async throws -> T) async throws -> T? {
            do { return try await work() } catch let e as PrinterError { add(.warning, "\(what): \(e.localizedDescription)"); return nil }
        }
        waste = try await optional("Waste ink") { try await p.wasteLevels() } ?? []
        statistics = try await optional("Statistics") { try await p.statistics() } ?? []
        inkCounters = try await optional("Ink counters") { try await p.inkCounters() } ?? []
        if c.serialNumber != nil { serial = try await optional("Serial number") { try await p.serialNumber() } }
        if c.wifiMAC != nil { mac = try await optional("MAC address") { try await p.wifiMAC() } }
        if c.headIDHigh != nil, c.headIDLow != nil { headID = try await optional("Print head ID") { try await p.headID() } }
        if c.fatalErrors != nil { fatalErrors = try await optional("Error history") { try await p.fatalErrors() } ?? [] }
    }

    func statistic(_ name: String) -> String? { statistics.first { $0.name == name }?.value }

    // MARK: Changes: read, confirm, write, journal

    @discardableResult
    func prepare(_ title: String, message: String, acknowledgement: String? = nil,
                 _ writes: @escaping @Sendable (PrinterConfig) throws -> [PlannedWrite]) -> Task<Void, Never>? {
        run("Reading current values") { [self] in
            guard let c = config else { throw PrinterError.noModel }
            guard c.writeKey != nil else { throw PrinterError.unsupported("Write key") }
            let list = try writes(c)
            guard Set(list.map(\.address)).count == list.count else { throw PrinterError.invalidInput("An address occurs more than once.") }
            guard list.allSatisfy({ (0...255).contains($0.value) && (0...0xFFFF).contains($0.address) }) else {
                throw PrinterError.invalidInput("Addresses must be 0 to 65535 and values 0 to 255.")
            }
            let current = try await printer().read(list.map(\.address))
            plan = ChangePlan(title: title, message: message, acknowledgement: acknowledgement,
                              rows: zip(list, current).map { .init(write: $0, current: $1) })
        }
    }

    @discardableResult
    func apply(_ plan: ChangePlan) -> Task<Void, Never>? {
        self.plan = nil
        return run(plan.title) { [self] in
            let p = try printer()
            var entry = JournalEntry(host: p.transport.host, model: modelName, title: plan.title, records: [])
            // Detached from the cancel button: a multi-byte value must not be left half written.
            let result = await Task.detached { () -> ([WriteRecord], PrinterError?) in
                var done: [WriteRecord] = []
                for row in plan.rows {
                    do {
                        done.append(try await p.write(row.write))
                    } catch {
                        let failure = error as? PrinterError ?? .socket(error.localizedDescription)
                        // The cell may hold the new value although the confirmation got lost.
                        if let now = try? await p.read(row.write.address), now != row.current {
                            done.append(WriteRecord(address: row.write.address, previous: row.current, value: now))
                        }
                        return (done, failure)
                    }
                }
                return (done, nil)
            }.value
            entry.records = result.0.filter(\.changed)
            entry.failure = result.1?.localizedDescription
            if !entry.records.isEmpty {
                journal.insert(entry, at: 0)
                saveJournal()
                add(.note, "\(plan.title). Previous values: " + entry.records.map { "\($0.address): \($0.previous)" }.joined(separator: ", "))
            }
            if let e = result.1 {
                let stopped = entry.records.isEmpty ? "Nothing was changed." : "\(entry.records.count) byte(s) were already changed. Undo them in Change History."
                try? await refreshModelData()
                throw PrinterError.invalidInput("\(e.localizedDescription) \(stopped)")
            }
            noticeMessage = entry.records.isEmpty
                ? "All cells already held the requested values. Nothing was changed."
                : "\(entry.records.count) byte(s) written and verified. Switch the printer off and on again for the change to take effect."
            add(.info, "\(plan.title): " + (noticeMessage ?? ""))
            for r in entry.records where eeprom.indices.contains(r.address) { eeprom[r.address] = r.value }
            try await refreshModelData()
            status = try? await p.status()
        }
    }

    func undo(_ entry: JournalEntry) {
        guard entry.model == modelName else {
            errorMessage = "This change was made on the model \(entry.model). Select that model and printer first."
            return
        }
        prepare("Undo: \(entry.title)",
                message: "Writes back the values from \(entry.date.formatted(date: .abbreviated, time: .shortened)), recorded for \(entry.host). Make sure that the same printer is connected.") { _ in
            entry.records.reversed().map { PlannedWrite(address: $0.address, value: $0.previous) }
        }
    }

    private func saveJournal() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)
        } catch { add(.error, "The change history could not be saved: \(error.localizedDescription)") }
    }

    func resetWaste() {
        prepare("Reset waste ink counters",
                message: "This clears the counters permanently. It does not empty the waste ink pads. If they are saturated, ink can leak into the printer and onto the surface below.",
                acknowledgement: "The waste ink pads have been replaced or checked") { try EpsonPrinter.wasteReset($0) }
    }

    var canResetWaste: Bool { config.flatMap { try? EpsonPrinter.wasteReset($0) } != nil && config?.writeKey != nil }

    @discardableResult
    func temporaryWasteReset() -> Task<Void, Never>? {
        run("Temporary waste reset") { [self] in
            let p = try printer()
            try await p.temporaryWasteReset()
            status = try? await p.status()
            noticeMessage = "The waste ink lock is lifted until the printer is switched off."
            add(.info, "Temporary waste reset confirmed by the printer.")
        }
    }

    // MARK: Printing

    private func sendJob(_ title: String, done: String, _ data: @escaping @Sendable () -> [UInt8]) {
        run(title) { [self] in
            guard canPrint, let transport else { throw PrinterError.unsupported("Printing") }
            try await transport.printJob(data(), title: title)
            noticeMessage = done
            add(.info, done)
        }
    }

    func printNozzleCheck(alternative: Bool) {
        sendJob("Nozzle check", done: "The nozzle check was sent to the printer.") { ESCP2.nozzleCheck(alternative: alternative) }
    }

    func printColorPattern() {
        let pattern = colorPattern
        guard !pattern.isEmpty else { errorMessage = "The color pattern is missing from the app."; return }
        sendJob("Color pattern", done: "The color pattern was sent to the printer.") { pattern }
    }

    func clean(_ group: ESCP2.NozzleGroup, power: Bool) {
        sendJob(power ? "Power cleaning" : "Head cleaning", done: "The cleaning command was sent to the printer.") {
            ESCP2.clean(group, power: power)
        }
    }

    func advancePaper(lines: Int) { sendJob("Advance paper", done: "The paper feed was sent.") { ESCP2.advancePaper(lines: lines) } }
    func feedSheets(_ n: Int) { sendJob("Feed sheets", done: "The paper feed was sent.") { ESCP2.feedSheets(n) } }

    // MARK: EEPROM

    @discardableResult
    func readEEPROM() -> Task<Void, Never>? {
        run("Reading EEPROM") { [self] in
            progress = 0
            let size = config?.memorySize ?? 2048
            let bytes = try await printer().dump(0..<size) { value in await MainActor.run { self.progress = value } }
            previousEEPROM = eeprom
            eeprom = bytes
            add(.info, "EEPROM read, \(bytes.count) bytes.")
        }
    }

    func backup() throws -> Data {
        guard !eeprom.isEmpty else { throw PrinterError.invalidInput("Read the EEPROM first.") }
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return try e.encode(EEPROMBackup(model: modelName, serial: serial, start: 0, bytes: eeprom))
    }

    /// Compares a backup with the current EEPROM and offers to write the differences.
    func restore(from data: Data) {
        do {
            let d = JSONDecoder()
            d.dateDecodingStrategy = .iso8601
            guard let b = try? d.decode(EEPROMBackup.self, from: data), b.start >= 0,
                  b.bytes.allSatisfy({ (0...255).contains($0) }) else {
                throw PrinterError.invalidInput("This file is not an OpenPrinterCom EEPROM backup.")
            }
            guard b.model == modelName else { throw PrinterError.invalidInput("The backup belongs to the model \(b.model), not to \(modelName).") }
            guard b.serial == nil || serial == nil || b.serial == serial else {
                throw PrinterError.invalidInput("The backup belongs to another printer (serial number \(b.serial ?? "")).")
            }
            guard eeprom.count >= b.start + b.bytes.count else { throw PrinterError.invalidInput("Read the EEPROM first.") }
            let writes = b.bytes.enumerated().filter { eeprom[b.start + $0.offset] != $0.element }
                .map { PlannedWrite(address: b.start + $0.offset, value: $0.element) }
            guard !writes.isEmpty else { noticeMessage = "The EEPROM is identical to the backup."; return }
            prepare("Restore EEPROM backup",
                    message: "\(writes.count) byte(s) differ from the backup of \(b.created.formatted(date: .abbreviated, time: .shortened)). Restoring also turns back page and waste counters.",
                    acknowledgement: "I want to overwrite these cells") { _ in writes }
        } catch { errorMessage = error.localizedDescription }
    }

    /// Parses "24: 0, 0x19: 0x5E" into planned writes.
    nonisolated static func parseWrites(_ text: String) throws -> [PlannedWrite] {
        func number(_ s: Substring) -> Int? {
            let t = s.trimmingCharacters(in: .whitespaces).lowercased()
            return t.hasPrefix("0x") ? Int(t.dropFirst(2), radix: 16) : Int(t)
        }
        let items = text.split { $0 == "," || $0.isNewline }.filter { !$0.allSatisfy(\.isWhitespace) }
        guard !items.isEmpty else { throw PrinterError.invalidInput("Enter pairs such as 24: 0, 25: 0.") }
        return try items.map {
            let pair = $0.split(separator: ":")
            guard pair.count == 2, let a = number(pair[0]), let v = number(pair[1]), (0...0xFFFF).contains(a), (0...255).contains(v) else {
                throw PrinterError.invalidInput("\"\($0.trimmingCharacters(in: .whitespaces))\" is not a valid pair of address and value.")
            }
            return PlannedWrite(address: a, value: v)
        }
    }

    // MARK: Key detection

    @discardableResult
    func detectKeys(includeWriteKey: Bool) -> Task<Void, Never>? {
        run("Detecting access keys") { [self] in
            detection = nil
            progress = 0
            let known = database.names.compactMap { database.models[$0]?.readKey }
            let base = try printer()
            add(.info, "Trying \(Set(known).count) known read keys, then all combinations.")
            guard let readKey = try await base.findReadKey(known: known, progress: { done, total in
                await MainActor.run { self.progress = Double(done) / Double(total) }
            }) else { throw PrinterError.invalidInput("No read key was accepted. The firmware probably blocks EEPROM access over this connection.") }
            add(.info, "Read key found: \(readKey).")

            var probe = base
            probe.config = PrinterConfig(readKey: readKey)
            progress = nil
            let cells = try await probe.dump(0..<2048) { value in await MainActor.run { self.progress = value } }
            let matches = EpsonPrinter.findSerials(in: cells)
            for m in matches { add(.info, "Possible serial number \(m.text) at address \(m.address).") }
            let unique = Set(matches.map(\.text)).count == 1
            var result = KeyDetectionResult(readKey: readKey, writeKey: nil, serial: unique ? matches[0].text : nil,
                                            serialAddresses: unique ? matches.map(\.address) : [],
                                            matchingModels: database.names.filter { database.models[$0]?.readKey == readKey })
            detection = result
            guard includeWriteKey else { return }
            guard unique else { throw PrinterError.invalidInput("No unambiguous serial number was found, so the write key was not tested.") }

            progress = nil
            let address = matches[0].address + 9, original = cells[address]
            add(.note, "Testing write keys on address \(address). Its original value is \(original).")
            var keys: [[Int]] = []
            for same in [true, false] {
                for name in database.names {
                    guard let c = database.models[name], let k = c.writeKey, (c.readKey == readKey) == same, !keys.contains(k) else { continue }
                    keys.append(k)
                }
            }
            let tester = probe
            for (n, key) in keys.enumerated() {
                try Task.checkCancellation()
                progress = Double(n) / Double(keys.count)
                // Detached: cancelling must not interrupt the restore of the test byte.
                let valid = try await Task.detached { try await tester.validateWriteKey(key, address: address, original: original) }.value
                if valid {
                    result.writeKey = key
                    result.matchingModels = database.names.filter { database.models[$0]?.readKey == readKey && database.models[$0]?.writeKey == key }
                    detection = result
                    add(.info, "Write key found: \(Self.keyText(key)). The test byte is restored.")
                    return
                }
            }
            throw PrinterError.invalidInput("None of the \(keys.count) known write keys changed the EEPROM.")
        }
    }

    nonisolated static func keyText(_ key: [Int]) -> String {
        String(String.UnicodeScalarView(key.map { Unicode.Scalar(UInt8(truncatingIfNeeded: $0)) }))
    }

    /// Stores a detected printer under its own name, without any guessed addresses.
    func saveDetection(as name: String) {
        guard let d = detection else { return }
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, database.models[clean] == nil else { errorMessage = "Choose a name that is not in the list yet."; return }
        let c = PrinterConfig(readKey: d.readKey, writeKey: d.writeKey,
                              serialNumber: d.serialAddresses.isEmpty ? nil : d.serialAddresses.map { Array($0..<($0 + 10)) })
        do {
            try addModels(PrinterDatabase(models: [clean: c]))
            modelName = clean
        } catch { errorMessage = error.localizedDescription }
    }

    func importModels(_ data: Data) {
        do {
            let new = try PrinterDatabase(json: data)
            try addModels(new)
            noticeMessage = "\(new.models.count) model(s) imported."
        } catch { errorMessage = "The file is not a valid printer table: \(error.localizedDescription)" }
    }

    private func addModels(_ new: PrinterDatabase) throws {
        var own = (try? PrinterDatabase(json: Data(contentsOf: userDatabaseURL))) ?? PrinterDatabase()
        own.merge(new)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try own.json().write(to: userDatabaseURL, options: .atomic)
        database.merge(new)
    }

    // MARK: Report

    func report() -> String {
        var out = ["OpenPrinterCom report, \(Date().formatted(date: .abbreviated, time: .standard))", "Printer: \(deviceName ?? "?") at \(transport?.host ?? "?")", "Model table: \(modelName)"]
        func section(_ title: String, _ fields: [PrinterStatus.Field]) {
            guard !fields.isEmpty else { return }
            out.append("\n\(title)")
            out += fields.map { "  \($0.name): \($0.value)" }
        }
        if let s = status {
            section("Status", [.init(name: "State", value: s.text)] + (s.error.map { [.init(name: "Error", value: $0)] } ?? [])
                + s.warnings.map { .init(name: "Warning", value: $0) } + s.inks.map { .init(name: "Ink, \($0.color)", value: "\($0.level) %") } + s.details)
        }
        section("Waste ink", waste.map { .init(name: $0.name, value: String(format: "%.2f %%", $0.percent)) })
        section("Counters", statistics)
        section("Ink counters", inkCounters)
        section("Network", networkInfo)
        return out.joined(separator: "\n") + "\n"
    }
}
