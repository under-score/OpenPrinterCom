import Foundation

/// In-memory XP-205 that answers the same commands as a real printer.
/// Used for the demo mode of the app and for the tests.
final class SimulatedPrinter: PrinterTransport, @unchecked Sendable {
    let host = "Demo printer"
    let supportsPrinting = false
    let deviceName: String
    let config: PrinterConfig
    /// Confirms writes without storing them, as some firmware does.
    var discardsWrites = false
    var latency: UInt64
    /// Number of write replies that get lost after the byte was stored.
    var lostWriteReplies = 0

    private let lock = NSLock()
    private var cells: [UInt8]
    private var wasteBypassed = false
    private(set) var writeCount = 0

    init(config: PrinterConfig, deviceName: String = "EPSON XP-205 207 Series", latencyNanoseconds: UInt64 = 0) {
        self.config = config
        self.deviceName = deviceName
        latency = latencyNanoseconds
        cells = (0..<2048).map { UInt8(truncatingIfNeeded: $0 * 7 % 23 == 0 ? $0 : 0) }
        func put(_ a: [Int]?, _ b: [UInt8]) { for (i, v) in zip(a ?? [], b + Array(repeating: 0, count: 64)) { cells[i] = v } }
        func number(_ name: String, _ v: Int) {
            guard let a = config.stat(name) else { return }
            put(a, a.indices.map { UInt8(v >> (8 * (a.count - 1 - $0)) & 0xFF) })
        }
        for counter in config.stats ?? [] { number(counter.name, counter.oids.count > 2 ? 4200 + counter.oids[0] : 12) }
        for r in config.serialNumber ?? [] { put(r, Array("DEMO123456".utf8)) }
        put(config.wifiMAC, [0x64, 0xEB, 0x8C, 0x01, 0x02, 0x03])
        func wide(_ s: String) -> [UInt8] { s.utf8.flatMap { [$0, 0] } }
        put(config.brandName, wide("EPSON"))
        put(config.modelName, wide("XP-205 207 Series"))
        number("Power off timer", 60)
        number("First TI received time", FirstUseDate(year: 2021, month: 3, day: 14).raw!)
        for (n, tank) in (config.waste ?? []).enumerated() {
            let level = Int([88.4, 41.7, 20.0, 10.0, 5.0][min(n, 4)] * tank.divider)
            put(tank.oids, [UInt8(level & 0xFF), UInt8(level >> 8 & 0xFF), 0])
        }
    }

    subscript(address: Int) -> UInt8 {
        get { lock.lock(); defer { lock.unlock() }; return cells[address] }
        set { lock.lock(); cells[address] = newValue; lock.unlock() }
    }

    func get(_ oids: [String], perPacket: Int) async throws -> [SNMPValue?] {
        try Task.checkCancellation()
        if latency > 0 { try await Task.sleep(nanoseconds: latency * UInt64((oids.count + 14) / 15)) }
        return locked { oids.map(answer) }
    }

    func printJob(_ data: [UInt8], title: String) async throws { throw PrinterError.unsupported("Printing") }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func answer(_ oid: String) -> SNMPValue? {
        let prefix = EpsonPrinter.control + "."
        if oid.hasPrefix(prefix) {
            let bytes = oid.dropFirst(prefix.count).split(separator: ".").compactMap { UInt8($0) }
            return control(bytes).map { .octets($0) }
        }
        switch EpsonPrinter.mib.first(where: { $0.1 == oid })?.0 {
        case "Model"?, "Printer name"?: return .octets(Array(deviceName.utf8))
        case "Uptime"?: return .ticks(1_234_500)
        case "MAC address"?, "Printer MAC address"?: return .octets([0x64, 0xEB, 0x8C, 1, 2, 3])
        case "Network name"?: return .octets(Array("EPSON-DEMO".utf8))
        case "Total printed pages"?: return .integer(4338)
        default: return nil
        }
    }

    private func block(_ text: String) -> [UInt8] { [0] + Array("@BDC PS\r\n\(text)".utf8) + [0x0C] }

    private func control(_ b: [UInt8]) -> [UInt8]? {
        guard b.count >= 4, b.count == 4 + Int(b[2]) + Int(b[3]) << 8 else { return nil }
        let payload = Array(b[4...])
        switch String(decoding: b[0..<2], as: UTF8.self) {
        case "||": return eeprom(payload)
        case "st": return status()
        case "vi": return Array("\0@BDC PS\r\nvi:00:RF11I5;".utf8) + [0x0C]
        case "ot":
            let t = (config.stat("Power off timer") ?? []).map { cells[$0] }
            return t.count == 2 ? block("ot:01" + String(format: "%02X%02X;", Int(t[1]), Int(t[0]))) : nil
        case "ia": return Array("\0@BDC PS\r\nIA:00;NAVL,NAVL,NAVL,NAVL;".utf8) + [0x0C]
        case "ii":
            let slot = Int(payload.last ?? 9)
            guard (1...4).contains(slot) else { return block("ii:NA;") }
            return block("II:03;IQT:\(String(format: "%02X", [64, 22, 71, 38][slot - 1]));PDY:18;PDM:05;IC1:0\(String(1810 + slot, radix: 16, uppercase: true));LOG:EPSON;")
        case "rw":
            let serial = (config.serialNumber?.first ?? []).map { cells[$0] }
            guard payload == [1, 0] + SHA1.hash(serial) else { return block("rw:01:NA;") }
            wasteBypassed = true
            return block("rw:01:OK;")
        default: return nil
        }
    }

    private func eeprom(_ p: [UInt8]) -> [UInt8] {
        let opcode = p.count > 2 ? p[2] : 0
        let refused = block("||:\(String(format: "%02X", Int(opcode))):NA;")
        guard p.count >= 7, p[0] == UInt8(config.readKey[0]), p[1] == UInt8(config.readKey[1]) else { return refused }
        let address = Int(p[5]) | Int(p[6]) << 8
        guard address < cells.count else { return refused }
        if p[2] == 0x41, p[3] == 0xBE, p[4] == 0xA0 {
            return block(String(format: "EE:%04X%02X;", address, Int(cells[address])))
        }
        let key = (config.writeKey ?? []).map { UInt8($0 + 1) }
        guard p[2] == 0x42, p[3] == 0xBD, p[4] == 0x21, p.count == 16 else { return refused }
        if discardsWrites { return block("||:42:OK;") }
        guard Array(p[8...]) == key else { return refused }
        cells[address] = p[7]
        writeCount += 1
        if lostWriteReplies > 0 { lostWriteReplies -= 1; return [] }
        return block("||:42:OK;")
    }

    private func status() -> [UInt8] {
        var levels: [Double] = []
        for tank in config.waste ?? [] {
            levels.append(Double(tank.oids.reversed().reduce(0) { $0 << 8 | Int(cells[$1]) }) / tank.divider)
        }
        func box(_ n: Int) -> UInt8 {
            guard n < levels.count, !wasteBypassed else { return 0 }
            return levels[n] >= 100 ? 2 : levels[n] >= 80 ? 1 : 0
        }
        let serial = (config.serialNumber?.first ?? []).map { cells[$0] }
        let body: [UInt8] = [0x01, 1, 4, 0x0F, 13, 3, 1, 0, 64, 3, 1, 22, 4, 2, 71, 5, 3, 38, 0x04, 1, 0x12,
                             0x0D, 2, 0, 0, 0x37, 5, 2, box(0), wasteBypassed ? 1 : 0, box(1), 0,
                             0x40, UInt8(serial.count)] + serial
        return [0] + Array("@BDC ST2\r\n".utf8) + [UInt8(body.count), 0] + body
    }
}
