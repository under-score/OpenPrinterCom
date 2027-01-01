import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// ESC/P2 remote mode sequences for maintenance jobs.
enum ESCP2 {
    static let formFeed: [UInt8] = [0x0C]
    static let initialize: [UInt8] = [0x1B, 0x40]
    static let exitPacketMode: [UInt8] = [0, 0, 0, 0x1B, 1] + Array("@EJL 1284.4\n@EJL     \n".utf8)
    static let exitRemote: [UInt8] = [0x1B, 0, 0, 0]
    static let enterRemote = initialize + initialize + [0x1B] + remote("(R", [0] + Array("REMOTE1".utf8))
    static let jobEnd = remote("JE", [0])

    static func remote(_ command: String, _ arguments: [UInt8]) -> [UInt8] {
        Array(command.utf8) + [UInt8(arguments.count & 0xFF), UInt8(arguments.count >> 8)] + arguments
    }

    static func setTimer(_ date: Date, calendar: Calendar = Calendar(identifier: .gregorian)) -> [UInt8] {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = c.year ?? 2000
        return remote("TI", [0, UInt8(year >> 8), UInt8(year & 0xFF), UInt8(c.month ?? 1), UInt8(c.day ?? 1),
                             UInt8(c.hour ?? 0), UInt8(c.minute ?? 0), UInt8(c.second ?? 0)])
    }

    static func nozzleCheck(alternative: Bool) -> [UInt8] {
        exitPacketMode + enterRemote + remote("NC", [0, alternative ? 0x10 : 0]) + exitRemote + jobEnd
    }

    enum NozzleGroup: Int, CaseIterable, Identifiable, Sendable {
        case all = 0, black, color, alternative
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .all: return "All nozzles"
            case .black: return "Black only"
            case .color: return "Color only"
            case .alternative: return "Alternative command"
            }
        }
    }

    /// With `power` the alternative command performs an initial ink charge, which uses a lot of ink.
    static func clean(_ group: NozzleGroup, power: Bool, date: Date = Date()) -> [UInt8] {
        if group == .alternative {
            return initialize + [0x1B, 0x7C, 0x00, 0x06, 0x00, 0x19, 0x07, 0x84, 0x7B, 0x42, power ? 0x0A : 0x02]
        }
        return exitPacketMode + enterRemote + setTimer(date)
            + remote("CH", [0, UInt8(group.rawValue) | (power ? 0x10 : 0)])
            + exitRemote + enterRemote + jobEnd + exitRemote
    }

    static func advancePaper(lines: Int) -> [UInt8] { Array(repeating: [0x0D, 0x0A], count: lines).flatMap { $0 } }

    static func feedSheets(_ count: Int) -> [UInt8] {
        Array(repeating: initialize + [0x0D, 0x0A] + formFeed + initialize, count: count).flatMap { $0 }
    }
}

/// Line printer daemon client (RFC 1179).
struct LPRClient: Sendable {
    var host: String
    var port: UInt16 = 515
    var queue = "PASSTHRU"
    /// Printers acknowledge late while they warm up or clean.
    var timeout: TimeInterval = 240

    func send(_ data: [UInt8], title: String) async throws {
        try await Net.blocking { try self.transmit(data, title: title) }
    }

    private func transmit(_ data: [UInt8], title: String) throws {
        let fd = try Net.tcpConnect(try Net.resolve(host), port: port, timeout: 8)
        defer { close(fd) }
        let machine = Net.localHostName()
        let job = String(format: "%03d", Int.random(in: 0...999))
        let dataName = "dfA\(job)\(machine)"
        let control = ["H\(machine)", "Popenprintercom", "JOpenPrinterCom", "C\(machine)", "N\(title)", "l\(dataName)", "U\(dataName)"]
            .joined(separator: "\n") + "\n"

        func exchange(_ bytes: [UInt8], _ step: String) throws {
            try Net.sendAll(fd, bytes, timeout: timeout)
            let answer = try Net.receiveByte(fd, timeout: timeout)
            if answer != 0 { throw PrinterError.printRejected("\(step), code \(answer)") }
        }
        try exchange([2] + Array("\(queue)\n".utf8), "queue")
        try exchange([2] + Array("\(control.utf8.count) cfA\(job)\(machine)\n".utf8), "control file header")
        try exchange(Array(control.utf8) + [0], "control file")
        try exchange([3] + Array("\(data.count) \(dataName)\n".utf8), "data file header")
        try exchange(data + [0], "data file")
    }
}
