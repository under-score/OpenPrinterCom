import Foundation

struct WriteRecord: Codable, Hashable, Sendable {
    var address: Int
    var previous: Int
    var value: Int
    var changed: Bool { previous != value }
}

/// One byte to be written. With `isMask` the value is ANDed with the byte found at that moment.
struct PlannedWrite: Hashable, Sendable {
    var address: Int
    var value: Int
    var isMask = false

    func target(current: Int) -> Int { isMask ? current & value : value }
}

struct WasteLevel: Hashable, Sendable {
    var name: String
    var percent: Double
}

struct Cartridge: Hashable, Sendable {
    var slot: Int
    var fields: [PrinterStatus.Field]
}

/// EPSON-CTRL commands tunnelled through SNMP, as in epson_print_conf.
struct EpsonPrinter: Sendable {
    static let control = "1.3.6.1.4.1.1248.1.2.2.44.1.1.2.1"

    let transport: any PrinterTransport
    var config: PrinterConfig?

    // MARK: Command encoding

    static func command(_ name: String, _ payload: [UInt8]) -> String {
        let bytes = Array(name.utf8) + [UInt8(payload.count & 0xFF), UInt8(payload.count >> 8)] + payload
        return control + "." + bytes.map(String.init).joined(separator: ".")
    }

    static func readOID(key: [Int], address: Int) -> String {
        command("||", [UInt8(key[0]), UInt8(key[1]), 0x41, 0xBE, 0xA0, UInt8(address & 0xFF), UInt8(address >> 8)])
    }

    static func writeOID(readKey: [Int], writeKey: [Int], address: Int, value: Int) -> String {
        let shifted = writeKey.map { $0 == 0 ? UInt8(0) : UInt8(truncatingIfNeeded: $0 + 1) }
        return command("||", [UInt8(readKey[0]), UInt8(readKey[1]), 0x42, 0xBD, 0x21,
                              UInt8(address & 0xFF), UInt8(address >> 8), UInt8(value)] + shifted)
    }

    /// Inverse of `command`: the raw frame inside an EPSON-CTRL OID, or nil for other OIDs.
    static func frame(of oid: String) -> [UInt8]? {
        guard oid.hasPrefix(control + ".") else { return nil }
        return oid.dropFirst(control.count + 1).split(separator: ".").compactMap { UInt8($0) }
    }

    private func ask(_ oid: String) async throws -> [UInt8]? {
        try await transport.get([oid], perPacket: 1).first??.bytes
    }

    private func requireConfig() throws -> PrinterConfig {
        guard let c = config, c.readKey.count == 2 else { throw PrinterError.noModel }
        return c
    }

    // MARK: EEPROM

    enum CellReply: Equatable { case value(Int), refused, silent, wrongAddress }

    static func decodeCell(_ reply: [UInt8]?, address: Int) -> CellReply {
        guard let reply, !reply.isEmpty else { return .silent }
        guard let p = reply.firstRange(of: Array("EE:".utf8)), reply.count >= p + 9,
              let hex = Int(String(decoding: reply[(p + 3)..<(p + 9)], as: UTF8.self), radix: 16) else { return .refused }
        return hex >> 8 == address ? .value(hex & 0xFF) : .wrongAddress
    }

    func read(_ addresses: [Int]) async throws -> [Int] {
        let key = try requireConfig().readKey
        guard addresses.allSatisfy({ (0...0xFFFF).contains($0) }) else { throw PrinterError.invalidInput("EEPROM address out of range.") }
        let replies = try await transport.get(addresses.map { Self.readOID(key: key, address: $0) }, perPacket: 3)
        return try zip(addresses, replies).map { address, reply in
            switch Self.decodeCell(reply?.bytes, address: address) {
            case .value(let v): return v
            case .wrongAddress: throw PrinterError.readMismatch(address)
            case .refused, .silent: throw PrinterError.eepromLocked(address)
            }
        }
    }

    func read(_ address: Int) async throws -> Int { try await read([address])[0] }

    /// Reads a range in blocks so that progress can be shown and the work can be cancelled.
    func dump(_ range: Range<Int>, progress: @Sendable (Double) async -> Void = { _ in }) async throws -> [Int] {
        var out: [Int] = []
        for start in stride(from: range.lowerBound, to: range.upperBound, by: 96) {
            do {
                out += try await read(Array(start..<min(start + 96, range.upperBound)))
            } catch PrinterError.eepromLocked(let address) where address > range.lowerBound {
                // Smaller memory than expected: keep what lies before the first refused address.
                if address > start { out += try await read(Array(start..<address)) }
                break
            }
            await progress(Double(out.count) / Double(range.count))
        }
        return out
    }

    /// Writes one byte, then reads it back. The printer's OK alone is not trusted.
    func write(_ item: PlannedWrite) async throws -> WriteRecord {
        let c = try requireConfig()
        guard let writeKey = c.writeKey else { throw PrinterError.unsupported("Write key") }
        let previous = try await read(item.address)
        let value = item.target(current: previous)
        guard (0...255).contains(value) else { throw PrinterError.invalidInput("A byte must be between 0 and 255.") }
        let record = WriteRecord(address: item.address, previous: previous, value: value)
        if item.isMask && value == previous { return record }
        let reply = try await ask(Self.writeOID(readKey: c.readKey, writeKey: writeKey, address: item.address, value: value))
        guard let reply, reply.firstRange(of: Array(":OK;".utf8)) != nil else { throw PrinterError.writeRefused(item.address) }
        let found = try? await read(item.address)
        guard found == value else {
            throw PrinterError.writeNotCommitted(address: item.address, expected: value, found: found)
        }
        return record
    }

    // MARK: Parameters

    func serialNumber() async throws -> String {
        guard let ranges = try requireConfig().serialNumber, !ranges.isEmpty else { throw PrinterError.unsupported("Serial number") }
        var texts: [String] = []
        for r in ranges { texts.append(Self.ascii(try await read(r))) }
        guard Set(texts).count == 1 else { throw PrinterError.serialUnknown }
        return texts[0]
    }

    func wifiMAC() async throws -> String {
        guard let a = try requireConfig().wifiMAC else { throw PrinterError.unsupported("WiFi MAC address") }
        return try await read(a).map { String(format: "%02X", $0) }.joined(separator: "-")
    }

    private static func ascii(_ v: [Int]) -> String {
        String(String.UnicodeScalarView(v.filter { $0 != 0 }.map { Unicode.Scalar(UInt8($0)) }))
    }

    func storedText(_ addresses: [Int]) async throws -> String { Self.ascii(try await read(addresses)) }

    func headID() async throws -> String {
        let c = try requireConfig()
        guard let h = c.headIDHigh, let l = c.headIDLow else { throw PrinterError.unsupported("Print head ID") }
        let a = try await read(h), b = try await read(l)
        return [a, b].map { $0.map { String(format: "%02X", $0) }.joined() }.joined(separator: " - ")
    }

    func fatalErrors() async throws -> [String] {
        guard let a = try requireConfig().fatalErrors else { throw PrinterError.unsupported("Error history") }
        return try await read(a).map { String(format: "%02X", $0) }
    }

    func statistics() async throws -> [PrinterStatus.Field] {
        let counters = try requireConfig().stats ?? []
        let values = try await read(counters.flatMap(\.oids))
        var offset = 0
        return counters.map { counter in
            let bytes = values[offset..<(offset + counter.oids.count)]
            offset += counter.oids.count
            let number = bytes.reduce(0) { $0 << 8 | $1 }
            switch counter.name {
            case "First TI received time":
                return .init(name: counter.name, value: FirstUseDate(raw: number)?.text ?? "?")
            case "MAC Address":
                return .init(name: counter.name, value: bytes.map { String(format: "%02X", $0) }.joined(separator: "-"))
            default:
                return .init(name: counter.name, value: String(number))
            }
        }
    }

    func inkCounters() async throws -> [PrinterStatus.Field] {
        guard let c = try requireConfig().inkCounters else { return [] }
        let values = try await read(c.map(\.oid))
        return zip(c, values).map { .init(name: "\($0.color) \($0.counter)", value: String($1)) }
    }

    func wasteLevels() async throws -> [WasteLevel] {
        let tanks = try requireConfig().waste ?? []
        let values = try await read(tanks.flatMap(\.oids))
        var offset = 0
        return tanks.map { tank in
            let bytes = values[offset..<(offset + tank.oids.count)]
            offset += tank.oids.count
            let level = bytes.reversed().reduce(0) { $0 << 8 | $1 }
            return WasteLevel(name: tank.name, percent: Double(level) / tank.divider)
        }
    }

    // MARK: Planned changes

    static func wasteReset(_ c: PrinterConfig) throws -> [PlannedWrite] {
        var out: [PlannedWrite]
        if let raw = c.rawWasteReset, !raw.isEmpty {
            out = raw.map { PlannedWrite(address: $0[0], value: $0[1]) }
        } else {
            let tanks = (c.waste ?? []).filter { $0.name == "main_waste" || $0.name == "borderless_waste" }
            guard tanks.contains(where: { $0.name == "main_waste" }) else { throw PrinterError.unsupported("Waste ink reset") }
            out = tanks.flatMap(\.oids).map { PlannedWrite(address: $0, value: 0) }
        }
        return out + (c.wasteCommit ?? []).map { PlannedWrite(address: $0[0], value: $0[1], isMask: true) }
    }

    static func powerOffTimer(_ c: PrinterConfig, minutes: Int) throws -> [PlannedWrite] {
        guard let a = c.stat("Power off timer"), a.count == 2 else { throw PrinterError.unsupported("Power off timer") }
        guard (0...0xFFFF).contains(minutes) else { throw PrinterError.invalidInput("Enter 0 to 65535 minutes.") }
        return [.init(address: a[0], value: minutes >> 8), .init(address: a[1], value: minutes & 0xFF)]
    }

    static func firstUse(_ c: PrinterConfig, date: FirstUseDate) throws -> [PlannedWrite] {
        guard let a = c.stat("First TI received time"), a.count == 2 else { throw PrinterError.unsupported("First use date") }
        guard let raw = date.raw else { throw PrinterError.invalidInput("The year must be between 2000 and 2127.") }
        return [.init(address: a[0], value: raw >> 8), .init(address: a[1], value: raw & 0xFF)]
    }

    static func serialNumber(_ c: PrinterConfig, text: String) throws -> [PlannedWrite] {
        guard let ranges = c.serialNumber else { throw PrinterError.unsupported("Serial number") }
        let bytes = Array(text.utf8).map(Int.init)
        guard bytes.count == 10, bytes.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }),
              ranges.allSatisfy({ $0.count == 10 }) else {
            throw PrinterError.invalidInput("A serial number consists of 10 capital letters or digits.")
        }
        return ranges.flatMap { zip($0, bytes).map { PlannedWrite(address: $0, value: $1) } }
    }

    static func wifiMAC(_ c: PrinterConfig, text: String) throws -> [PlannedWrite] {
        guard let a = c.wifiMAC, a.count == 6 else { throw PrinterError.unsupported("WiFi MAC address") }
        let hex = text.filter { $0 != "-" && $0 != ":" }
        guard hex.count == 12, let n = UInt64(hex, radix: 16) else {
            throw PrinterError.invalidInput("A MAC address consists of six pairs of hexadecimal digits.")
        }
        return a.enumerated().map { PlannedWrite(address: $1, value: Int(n >> (8 * UInt64(5 - $0)) & 0xFF)) }
    }

    // MARK: Status and identification (no keys needed)

    func status() async throws -> PrinterStatus {
        guard let raw = try await ask(Self.command("st", [1])) else { throw PrinterError.notConfirmed("The status request") }
        return try StatusParser.parse(raw)
    }

    func firmware() async throws -> String? {
        guard let raw = try await ask(Self.command("vi", [0])), let p = raw.firstRange(of: Array("vi:00:".utf8)),
              raw.count >= p + 12 else { return nil }
        let code = Array(raw[(p + 6)..<(p + 12)])
        let text = String(decoding: code, as: UTF8.self)
        guard let day = Int(String(decoding: code[2...3], as: UTF8.self)),
              let month = Int(String(decoding: [code[5]], as: UTF8.self), radix: 16),
              let date = FirstUseDate.format(year: Int(code[4]) + 1945, month: month, day: day) else { return text }
        return "\(text) (\(date))"
    }

    func cartridgeTypes() async throws -> [String] {
        guard let raw = try await ask(Self.command("ia", [0])) else { return [] }
        let text = String(decoding: raw, as: UTF8.self)
        guard let start = text.range(of: "IA:00;"), let end = text.range(of: ";", options: .backwards),
              end.lowerBound >= start.upperBound else { return [] }
        return text[start.upperBound..<end.lowerBound].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    func cartridges() async throws -> [Cartridge] {
        var out: [Cartridge] = []
        for slot in 1...8 {
            guard let raw = try await ask(Self.command("ii", [1, UInt8(slot)])) else { continue }
            let header = Array("@BDC PS\r\n".utf8)
            guard raw.firstRange(of: Array("ii:NA;".utf8)) == nil, let p = raw.firstRange(of: header) else { break }
            let body = String(decoding: raw[(p + header.count)...], as: UTF8.self)
            var map: [String: String] = [:]
            for part in body.split(separator: ";") {
                let kv = part.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                if kv.count == 2 { map[kv[0]] = kv[1].trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            var fields: [PrinterStatus.Field] = []
            func add(_ name: String, _ value: String?) { if let value, !value.isEmpty { fields.append(.init(name: name, value: value)) } }
            func number(_ key: String) -> Int? { map[key].flatMap { Int($0, radix: 16) } }
            if map["II"] == "03" {
                if let id = number("IC1") { add("Type", "\(id)" + (Self.cartridgeNames[id].map { " (\($0))" } ?? "")) }
                add("Ink quantity", number("IQT").map { "\($0) %" })
                if let y = number("PDY") {
                    let year = y + (y > 80 ? 1900 : 2000)
                    add("Produced", number("PDM").map { String(format: "%04d-%02d", year, $0) } ?? String(year))
                }
                add("Data", map["SID"])
                add("Manufacturer", map["LOG"])
            } else {
                add("Ink information", map["II"] == nil || map["II"] == "00" ? "Not available" : "Unknown \(map["II"]!)")
            }
            out.append(Cartridge(slot: slot, fields: fields))
        }
        return out
    }

    static let cartridgeNames = [
        1811: "Black", 1812: "Cyan", 1813: "Magenta", 1814: "Yellow", 711: "Black", 712: "Cyan", 713: "Magenta", 714: "Yellow",
        10332: "Black", 10360: "Cyan", 10361: "Magenta", 10362: "Yellow",
    ]

    func networkInfo() async throws -> [PrinterStatus.Field] {
        let items = Self.mib
        let values = try await transport.get(items.map(\.1), perPacket: 1)
        var out: [PrinterStatus.Field] = []
        for ((name, _), value) in zip(items, values) {
            guard let value, value != .null else { continue }
            let text: String
            switch name {
            case "Power off timer":
                guard let b = value.bytes, let p = b.firstRange(of: Array("ot:01".utf8)), b.count >= p + 9,
                      let n = Int(String(decoding: b[(p + 5)..<(p + 9)], as: UTF8.self), radix: 16) else { continue }
                text = "\((n & 0xFF) << 8 | n >> 8) minutes"
            case "Uptime":
                guard let t = Int(value.display) else { continue }
                let s = t / 100
                text = s >= 86_400 ? "\(s / 86_400) d \(s % 86_400 / 3600) h" : String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            case "MAC address", "Printer MAC address":
                text = value.bytes?.map { String(format: "%02X", Int($0)) }.joined(separator: "-") ?? value.display
            default:
                text = value.display.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            }
            if !text.isEmpty { out.append(.init(name: name, value: text)) }
        }
        return out
    }

    static let deviceIDOID = "1.3.6.1.4.1.11.2.3.9.1.1.7.0"
    private static let mgmt = "1.3.6.1.2", epson = "1.3.6.1.4.1.1248"
    static let mib: [(String, String)] = [
        ("Model", mgmt + ".1.25.3.2.1.3.1"),
        ("Model (short)", epson + ".1.1.3.1.3.8.0"),
        ("Printer name", epson + ".1.2.2.1.1.1.2.1"),
        ("Personal name", epson + ".1.2.2.1.1.1.3.1"),
        ("Network firmware", mgmt + ".1.2.2.1.2.1"),
        ("Epson version number", epson + ".1.2.2.2.1.1.2.1.4"),
        ("Description", mgmt + ".1.1.1.0"),
        ("Uptime", mgmt + ".1.1.3.0"),
        ("Network name", mgmt + ".1.1.5.0"),
        ("MAC address", mgmt + ".1.2.2.1.6.1"),
        ("Printer MAC address", epson + ".1.1.3.1.1.5.0"),
        ("IP address", epson + ".1.1.3.1.4.19.1.3.1"),
        ("WiFi", epson + ".1.1.3.1.29.2.1.9.0"),
        ("Paper input", mgmt + ".1.43.8.2.1.13.1.1"),
        ("Total printed pages", mgmt + ".1.43.10.2.1.4.1.1"),
        ("Language 1", mgmt + ".1.43.15.1.1.3.1.1"), ("Language 2", mgmt + ".1.43.15.1.1.3.1.2"),
        ("Language 3", mgmt + ".1.43.15.1.1.3.1.3"), ("Language 4", mgmt + ".1.43.15.1.1.3.1.4"),
        ("Language 5", mgmt + ".1.43.15.1.1.3.1.5"),
        ("Emulation 1", mgmt + ".1.43.15.1.1.5.1.1"), ("Emulation 2", mgmt + ".1.43.15.1.1.5.1.2"),
        ("Emulation 3", mgmt + ".1.43.15.1.1.5.1.3"), ("Emulation 4", mgmt + ".1.43.15.1.1.5.1.4"),
        ("Emulation 5", mgmt + ".1.43.15.1.1.5.1.5"),
        ("IPP path", epson + ".1.1.3.1.4.19.1.4.1"),
        ("IPP URL", epson + ".1.1.3.1.4.46.1.2.1"),
        ("LPR URL", "1.3.6.1.4.1.2699.1.2.1.3.1.1.4.1.1"),
        ("Driver", epson + ".1.1.3.1.29.3.1.27.0"),
        ("Device ID", deviceIDOID),
        ("Epson device ID", epson + ".1.2.2.1.1.1.1.1"),
        ("Power off timer", command("ot", [1, 1])),
    ]

    // MARK: Temporary waste reset

    /// Lifts the "waste pad full" lock until the next power cycle. Needs the serial number, not the EEPROM keys.
    func temporaryWasteReset() async throws {
        var serial = try? await serialNumber()
        if serial?.count != 10 { serial = try await status().serial ?? serial }
        guard let serial, !serial.isEmpty, !serial.contains("?") else { throw PrinterError.serialUnknown }
        let reply = try await ask(Self.command("rw", [1, 0] + SHA1.hash(Array(serial.utf8))))
        guard let reply, reply.firstRange(of: Array("rw:".utf8)) != nil, reply.firstRange(of: Array(":OK;".utf8)) != nil else {
            throw PrinterError.notConfirmed("The temporary waste reset")
        }
    }

    // MARK: Key detection

    /// Tries the keys of the database first, then all 65536 combinations.
    func findReadKey(known: [[Int]], progress: @Sendable (Int, Int) async -> Void) async throws -> [Int]? {
        var seen = Set<[Int]>()
        var candidates = known.filter { seen.insert($0).inserted }
        for x in 0...255 { for y in 0...255 where !seen.contains([x, y]) { candidates.append([x, y]) } }
        var silent = 0
        var index = 0
        while index < candidates.count {
            try Task.checkCancellation()
            if index % 64 == 0 { await progress(index, candidates.count) }
            let key = candidates[index]
            var answer = CellReply.silent
            do {
                answer = Self.decodeCell(try await ask(Self.readOID(key: key, address: 0)), address: 0)
            } catch PrinterError.timeout {}
            switch answer {
            case .value: return key
            case .refused, .wrongAddress:
                silent = 0
                index += 1
            case .silent:
                // The SNMP agent of some printers pauses after many requests: wait, then repeat the same key.
                silent += 1
                if silent > 4 { throw PrinterError.timeout }
                try await Task.sleep(nanoseconds: UInt64(silent) * 3_000_000_000)
            }
        }
        return nil
    }

    struct SerialMatch: Hashable, Sendable {
        var text: String
        var address: Int
    }

    static func findSerials(in eeprom: [Int]) -> [SerialMatch] {
        var out: [SerialMatch] = []
        var start = 0
        while start + 10 <= eeprom.count {
            let slice = eeprom[start..<(start + 10)]
            if slice.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) {
                out.append(SerialMatch(text: ascii(Array(slice)), address: start))
                start += 10
            } else {
                start += 1
            }
        }
        return out
    }

    /// Proves a write key by changing one byte, reading it back and restoring it.
    /// Throws if the original byte could not be restored.
    func validateWriteKey(_ key: [Int], address: Int, original: Int) async throws -> Bool {
        var probe = self
        probe.config?.writeKey = key
        let test = original < 255 ? original + 1 : original - 1
        var changed = false
        do {
            _ = try await probe.write(.init(address: address, value: test))
            changed = true
        } catch {
            // The reply may have been lost after the byte was changed, so look at the cell before moving on.
            let found = try? await probe.read(address)
            if found == original { return false }
            changed = found == test
        }
        for attempt in 1...5 {
            try? await Task.sleep(nanoseconds: 200_000_000 * UInt64(attempt))
            if (try? await probe.read(address)) == original { return changed }
            _ = try? await probe.write(.init(address: address, value: original))
            if (try? await probe.read(address)) == original { return changed }
        }
        throw PrinterError.writeNotCommitted(address: address, expected: original, found: try? await probe.read(address))
    }
}

/// Date format of the "First TI received time" cells: 7 bit year, 4 bit month, 5 bit day.
struct FirstUseDate: Hashable, Sendable {
    var year: Int
    var month: Int
    var day: Int

    init(year: Int, month: Int, day: Int) { self.year = year; self.month = month; self.day = day }

    init?(raw: Int) {
        self.init(year: 2000 + raw / 512, month: raw % 512 / 32, day: raw % 32)
        if text == nil { return nil }
    }

    var raw: Int? { (2000...2127).contains(year) ? (year - 2000) * 512 + month * 32 + day : nil }
    var text: String? { Self.format(year: year, month: month, day: day) }

    static func format(year: Int, month: Int, day: Int) -> String? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = DateComponents(calendar: calendar, year: year, month: month, day: day)
        guard (1...12).contains(month), parts.isValidDate else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}

/// SHA-1 is part of the printer protocol. Written out here to keep the core free of platform frameworks.
enum SHA1 {
    static func hash(_ message: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        var m = message + [0x80]
        while m.count % 64 != 56 { m.append(0) }
        let bits = UInt64(message.count) * 8
        m += (0..<8).map { UInt8(truncatingIfNeeded: bits >> (56 - 8 * UInt64($0))) }
        func rotate(_ x: UInt32, _ n: UInt32) -> UInt32 { x << n | x >> (32 - n) }
        for block in stride(from: 0, to: m.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 80)
            for t in 0..<16 { for b in 0..<4 { w[t] = w[t] << 8 | UInt32(m[block + t * 4 + b]) } }
            for t in 16..<80 { w[t] = rotate(w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16], 1) }
            var (a, b, c, d, e) = (h[0], h[1], h[2], h[3], h[4])
            for t in 0..<80 {
                let f: UInt32, k: UInt32
                switch t {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5A827999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
                default: f = b ^ c ^ d; k = 0xCA62C1D6
                }
                let next = rotate(a, 5) &+ f &+ e &+ k &+ w[t]
                (e, d, c, b, a) = (d, c, rotate(b, 30), a, next)
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e
        }
        return h.flatMap { x in (0..<4).map { UInt8(truncatingIfNeeded: x >> (24 - 8 * UInt32($0))) } }
    }
}
