import Foundation

struct InkLevel: Hashable, Sendable {
    var cartridge: String
    var color: String
    var level: Int
}

struct MaintenanceBox: Hashable, Sendable {
    var state: String
    var resetCount: Int?
}

/// Decoded "@BDC ST2" status block.
struct PrinterStatus: Hashable, Sendable {
    var code: Int?
    var text = "Unknown"
    var ready = false
    var error: String?
    var warnings: [String] = []
    var inks: [InkLevel] = []
    var boxes: [MaintenanceBox] = []
    var serial: String?
    /// Everything else, in the order sent by the printer.
    var details: [Field] = []

    struct Field: Hashable, Sendable {
        var name: String
        var value: String
    }
}

enum StatusParser {
    static func parse(_ raw: [UInt8]) throws -> PrinterStatus {
        guard raw.count >= 16 else { throw PrinterError.invalidStatus("packet too short") }
        let header = Array("BDC ST2\r\n".utf8)
        guard let start = raw.firstRange(of: header) else { throw PrinterError.invalidStatus("missing ST2 header") }
        let data = Array(raw[(start + header.count)...])
        guard data.count >= 2, data.count - 2 == Int(data[0]) | Int(data[1]) << 8 else {
            throw PrinterError.invalidStatus("invalid length")
        }
        var s = PrinterStatus()
        var i = 2
        while i < data.count {
            guard data.count - i >= 3 else { throw PrinterError.invalidStatus("truncated element") }
            let type = data[i], length = Int(data[i + 1])
            i += 2
            guard data.count - i >= length else { throw PrinterError.invalidStatus("truncated element") }
            apply(type, Array(data[i..<(i + length)]), to: &s)
            i += length
        }
        return s
    }

    private static func apply(_ type: UInt8, _ item: [UInt8], to s: inout PrinterStatus) {
        func add(_ name: String, _ value: String) { s.details.append(.init(name: name, value: value)) }
        func known(_ name: String, _ table: [[UInt8]: String]) { add(name, table[item] ?? hex(item)) }
        guard let first = item.first else { return }
        switch type {
        case 0x01:
            s.code = Int(first)
            s.text = states[first] ?? "Unknown state \(first)"
            s.ready = first == 3 || first == 4
        case 0x02:
            s.error = errors[first] ?? "Unknown error \(first)"
        case 0x03:
            add("Self print", first == 0 ? "Nozzle test printing" : hex(item))
        case 0x04:
            s.warnings = item.map { warnings[$0] ?? "Unknown warning \($0)" }
        case 0x06:
            known("Paper path", [[1, 0xFF]: "Cut sheet (rear)", [3, 1]: "Roll paper", [3, 2]: "Photo album",
                                 [2, 1, 0]: "Cut sheet (auto select)", [2, 1]: "CD-R, cardboard"])
        case 0x07: add("Paper mismatch", hex(item))
        case 0x0C: add("Cleaning time", String(signed(item)))
        case 0x0D: add("Maintenance tanks", item.map(String.init).joined(separator: ", "))
        case 0x0E: add("Replace cartridge", binary(first))
        case 0x0F:
            let step = Int(first)
            guard step >= 3 else { return }
            s.inks = []
            var k = 1
            while k + 2 < item.count {
                s.inks.append(InkLevel(cartridge: cartridges[item[k]] ?? String(format: "0x%X", Int(item[k])),
                                       color: inkColors[item[k + 1]] ?? String(format: "0x%X", Int(item[k + 1])),
                                       level: Int(item[k + 2])))
                k += step
            }
        case 0x10:
            let path = item.map { String(format: "%02X", Int($0)) }.joined()
            add("Loading path", ["01094E", "01084E0E4E4E014E4E", "010C4E0E4E4E084E4E"].contains(path) ? "Fixed" : path)
        case 0x13: known("Cancel code", [[0x01]: "No request", [0xA1]: "Cancel received, printer initialising", [0x81]: "Request"])
        case 0x14: add("Cutter", item == [1] ? "Set cutter" : text(item))
        case 0x18: known("Tray", [[2]: "Closed", [3]: "Open"])
        case 0x19: add("Job name", item == [0, 0, 0, 0, 0] + Array("unknown".utf8) ? "Not defined" : text(item))
        case 0x1C: known("Temperature", [[1]: "Above 40 °C", [0]: "Below 40 °C"])
        case 0x1F: add("Serial", text(item))
        case 0x35:
            known("Paper jam", [[0]: "No jams", [1]: "Jammed at ejecting", [2]: "Jam in rear feeder or no feed", [0x80]: "No paper in rear feeder"])
        case 0x36:
            guard item.count == 20 else { return }
            for (n, label) in ["normal", "page", "color", "monochrome", "blank"].enumerated() {
                add("Paper count, \(label)", String(signed(Array(item[(n * 4)..<(n * 4 + 4)]))))
            }
        case 0x37:
            let step = Int(first)
            guard step == 1 || step == 2 else { return }
            s.boxes = []
            for k in stride(from: 1, to: item.count, by: step) {
                let state = [0: "Not full", 1: "Nearly full", 2: "Full"][Int(item[k])] ?? "Unknown (\(item[k]))"
                s.boxes.append(MaintenanceBox(state: state, resetCount: step == 2 && k + 1 < item.count ? Int(item[k + 1]) : nil))
            }
        case 0x3D: known("Interface", [[0]: "Accepts data and replies", [1]: "Does not accept data"])
        case 0x40: s.serial = text(item)
        case 0x45 where item.count == 4:
            for (n, c) in ["black", "cyan", "magenta", "yellow"].enumerated() { add("Ink replacements, \(c)", String(item[n])) }
        case 0x46 where item.count == 1:
            add("Maintenance box replacements", String(first))
        default:
            add(String(format: "Field 0x%02X", Int(type)), hex(item))
        }
    }

    private static func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02X", Int($0)) }.joined(separator: " ") }
    private static func text(_ b: [UInt8]) -> String { String(bytes: b, encoding: .utf8) ?? hex(b) }
    private static func binary(_ b: UInt8) -> String {
        let s = String(b, radix: 2)
        return String(repeating: "0", count: 8 - s.count) + s
    }
    private static func signed(_ b: [UInt8]) -> Int {
        guard let last = b.last, b.count <= 8 else { return 0 }
        return b.reversed().reduce(last & 0x80 != 0 ? -1 : 0) { $0 << 8 | Int($1) }
    }

    static let cartridges: [UInt8: String] = [
        0x01: "Black", 0x03: "Cyan", 0x04: "Magenta", 0x05: "Yellow", 0x06: "Light Cyan", 0x07: "Light Magenta",
        0x0A: "Light Black", 0x0B: "Matte Black", 0x0F: "Light Light Black", 0x10: "Orange", 0x11: "Green",
    ]
    static let inkColors: [UInt8: String] = [
        0x00: "Black", 0x01: "Cyan", 0x02: "Magenta", 0x03: "Yellow", 0x04: "Light Cyan", 0x05: "Light Magenta",
        0x06: "Dark Yellow", 0x07: "Grey", 0x08: "Light Black", 0x09: "Red", 0x0A: "Blue", 0x0B: "Gloss Optimizer",
        0x0C: "Light Grey", 0x0D: "Orange",
    ]
    static let states: [UInt8: String] = [
        0x00: "Error", 0x01: "Self printing", 0x02: "Busy", 0x03: "Waiting", 0x04: "Ready", 0x05: "Paused",
        0x07: "Cleaning", 0x08: "Factory shipment (not initialised)", 0x0A: "Shutdown", 0x0F: "Nozzle check", 0x11: "Charging",
    ]
    static let errors: [UInt8: String] = [
        0x00: "Fatal error", 0x01: "Other interface selected", 0x02: "Cover open", 0x04: "Paper jam", 0x05: "Ink out",
        0x06: "Paper out", 0x0C: "Paper size, type or path error", 0x10: "Waste ink pad counter overflow",
        0x11: "Waiting for return from tear-off position", 0x12: "Double feed", 0x1A: "Cartridge cover open",
        0x1C: "Cutter error (fatal)", 0x1D: "Cutter jam (recoverable)", 0x22: "Maintenance cartridge missing",
        0x25: "Rear cover open", 0x29: "CD-R tray out", 0x2A: "Memory card loading error", 0x2B: "Tray cover open",
        0x2C: "Ink cartridge overflow", 0x2F: "Battery voltage abnormal", 0x30: "Battery temperature abnormal",
        0x31: "Battery empty", 0x33: "Initial filling impossible", 0x36: "Maintenance cartridge cover open",
        0x37: "Scanner or front cover open", 0x41: "Maintenance request", 0x47: "Printing disabled",
        0x4A: "Maintenance box near end", 0x4B: "Driver mismatch",
    ]
    static let warnings: [UInt8: String] = [
        0x10: "Ink low (black or yellow)", 0x11: "Ink low (magenta)", 0x12: "Ink low (yellow or cyan)",
        0x13: "Ink low (cyan or matte black)", 0x14: "Ink low (photo black)", 0x15: "Ink low (red)", 0x16: "Ink low (blue)",
        0x17: "Ink low (gloss optimizer)", 0x44: "Black print mode", 0x51: "Cleaning disabled (cyan)",
        0x52: "Cleaning disabled (magenta)", 0x53: "Cleaning disabled (yellow)", 0x54: "Cleaning disabled (black)",
    ]
}

extension Array where Element == UInt8 {
    /// Index of the first occurrence of `pattern`.
    func firstRange(of pattern: [UInt8]) -> Int? {
        guard !pattern.isEmpty, count >= pattern.count else { return nil }
        return (0...(count - pattern.count)).first { self[$0] == pattern[0] && Array(self[$0..<($0 + pattern.count)]) == pattern }
    }
}
