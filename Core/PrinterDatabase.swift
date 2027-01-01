import Foundation

struct WasteTank: Codable, Hashable, Sendable {
    var name: String
    var oids: [Int]
    var divider: Double
}

struct Counter: Codable, Hashable, Sendable {
    var name: String
    var oids: [Int]
}

struct InkCounter: Codable, Hashable, Sendable {
    var color: String
    var counter: String
    var oid: Int
}

/// EEPROM layout and access keys of one printer model.
struct PrinterConfig: Codable, Hashable, Sendable {
    var readKey: [Int]
    var writeKey: [Int]?
    var serialNumber: [[Int]]?
    var wifiMAC: [Int]?
    var brandName: [Int]?
    var modelName: [Int]?
    var headIDHigh: [Int]?
    var headIDLow: [Int]?
    var waste: [WasteTank]?
    /// Pairs of address and value, in write order.
    var rawWasteReset: [[Int]]?
    /// Pairs of address and AND mask, applied after the counters.
    var wasteCommit: [[Int]]?
    var stats: [Counter]?
    var fatalErrors: [Int]?
    var inkCounters: [InkCounter]?
    /// Number of EEPROM bytes, if known.
    var memorySize: Int?

    func stat(_ name: String) -> [Int]? { stats?.first { $0.name == name }?.oids }
}

struct PrinterDatabase: Sendable {
    private(set) var models: [String: PrinterConfig]

    private struct File: Codable { var models: [String: PrinterConfig] }

    init(models: [String: PrinterConfig] = [:]) { self.models = models }

    init(json: Data) throws { models = try JSONDecoder().decode(File.self, from: json).models }

    mutating func merge(_ other: PrinterDatabase) { models.merge(other.models) { _, new in new } }

    mutating func set(_ name: String, _ config: PrinterConfig) { models[name] = config }

    func json() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try e.encode(File(models: models))
    }

    var names: [String] { models.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }

    /// Maps an SNMP device name such as "EPSON XP-205 207 Series" to a model of the database.
    func match(_ deviceName: String) -> String? {
        func lookup(_ candidate: String) -> String? {
            models.keys.first { $0.caseInsensitiveCompare(candidate) == .orderedSame }
        }
        var name = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["EPSON ", "Epson ", "Stylus Photo ", "Stylus "] where lookup(name) == nil && name.hasPrefix(prefix) { name = String(name.dropFirst(prefix.count)) }
        if name.lowercased().hasSuffix(" series") { name = String(name.dropLast(7)) }
        if let exact = lookup(name) { return exact }
        let words = name.split(separator: " ").map(String.init)
        for word in words { if let hit = lookup(word) { return hit } }
        // "XP-205 207": the second number shares the prefix of the first.
        if let first = words.first, let dash = first.firstIndex(of: "-") {
            let prefix = first[...dash]
            for word in words.dropFirst() where word.allSatisfy(\.isNumber) {
                if let hit = lookup(prefix + word) { return hit }
            }
        }
        return nil
    }
}
