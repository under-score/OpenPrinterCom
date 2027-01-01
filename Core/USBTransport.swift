import Foundation

/// Raw byte connection to one USB interface.
protocol BytePipe: AnyObject {
    func write(_ data: [UInt8], timeoutMs: Int) throws
    /// Returns an empty array on timeout.
    func read(max: Int, timeoutMs: Int) throws -> [UInt8]
    func close()
}

protocol USBProvider: Sendable {
    func list() -> [USBPrinter]
    func open(_ printer: USBPrinter, interface: UInt8) throws -> any BytePipe
}

struct USBPrinter: Hashable, Sendable {
    struct Interface: Hashable, Sendable {
        var number: UInt8
        /// 7 = printer class, 255 = vendor specific
        var kind: UInt8
    }

    var location: UInt32
    var productID: UInt16
    var usbName: String
    var usbSerial: String
    /// IEEE 1284 device ID such as "MFG:EPSON;CMD:ESCPL2;MDL:Epson Stylus Photo R3000;SN:..."
    var deviceID: String
    var interfaces: [Interface]
    var busy = false

    static func field(_ names: [String], of deviceID: String) -> String? {
        for part in deviceID.split(whereSeparator: { $0 == ";" || $0.isNewline }) {
            let pair = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if pair.count == 2, names.contains(pair[0].uppercased()), !pair[1].isEmpty { return pair[1] }
        }
        return nil
    }

    var name: String { Self.field(["MDL", "MODEL"], of: deviceID) ?? (usbName.isEmpty ? "Epson USB printer" : usbName) }
    var serial: String { Self.field(["SN", "SERN", "SERIALNUMBER"], of: deviceID) ?? usbSerial }

    /// Same form as the device address of the macOS print system.
    var uri: String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.")
        let model = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        let number = serial.addingPercentEncoding(withAllowedCharacters: allowed) ?? serial
        return "usb://EPSON/\(model)" + (number.isEmpty ? "" : "?serial=\(number)")
    }

    /// Finds the printer for an address such as "usb://EPSON/Epson%20Stylus%20Photo%20R3000?serial=...".
    static func find(_ address: String, in printers: [USBPrinter]) -> USBPrinter? {
        let rest = address.dropFirst("usb://".count)
        let parts = rest.split(separator: "?", maxSplits: 1).map(String.init)
        let model = (parts.first?.split(separator: "/").last.map(String.init) ?? "").removingPercentEncoding?.lowercased() ?? ""
        let serial = parts.count > 1 ? parts[1].split(separator: "&").first { $0.hasPrefix("serial=") }
            .map { String($0.dropFirst(7)).removingPercentEncoding ?? "" } : nil
        if let serial, !serial.isEmpty, let hit = printers.first(where: { $0.serial == serial || $0.usbSerial == serial }) { return hit }
        let sameModel = printers.filter { $0.name.lowercased() == model }
        return sameModel.count == 1 ? sameModel[0] : nil
    }
}

/// IEEE 1284.4 ("D4") session with the EPSON-CTRL service.
/// Port of epson-usb by Onur Kesim and Ircama (MIT license).
final class D4Session {
    struct Timing {
        var drain = 300, enter = 2500, handshake = 2500, credit = 1500, creditReply = 1200, write = 3000
        /// Pause after entering D4, in microseconds.
        var pause: UInt32 = 200_000
        var reply: TimeInterval = 6
        /// The waste reset service command answers slowly.
        var service: TimeInterval = 40
    }

    struct Packet: Equatable {
        var psid: UInt8
        var ssid: UInt8
        var payload: [UInt8]
    }

    struct HandshakeFailed: Error {}

    static let enterSequence: [UInt8] = [0, 0, 0, 0x1B, 1] + Array("@EJL 1284.4\n@EJL\n@EJL\n".utf8)
    private static let control: UInt8 = 2

    private let pipe: any BytePipe
    private let timing: Timing
    private var buffer: [UInt8] = []
    private(set) var revision: UInt8 = 0x20

    init(pipe: any BytePipe, timing: Timing = Timing()) throws {
        self.pipe = pipe
        self.timing = timing
        try connect()
    }

    private func send(_ psid: UInt8, _ ssid: UInt8, _ payload: [UInt8], credit: UInt8) throws {
        let length = payload.count + 6
        try pipe.write([psid, ssid, UInt8(length >> 8), UInt8(length & 0xFF), credit, 0] + payload, timeoutMs: timing.write)
    }

    private func receive(_ timeoutMs: Int) throws -> Packet? {
        while true {
            if buffer.count >= 6 {
                let length = Int(buffer[2]) << 8 | Int(buffer[3])
                if length < 6 || buffer.count >= length {
                    let end = max(6, length)
                    let packet = Packet(psid: buffer[0], ssid: buffer[1], payload: length < 6 ? [] : Array(buffer[6..<end]))
                    buffer.removeFirst(end)
                    return packet
                }
            }
            let chunk = try pipe.read(max: 1024, timeoutMs: timeoutMs)
            if chunk.isEmpty {
                buffer.removeFirst(min(6, buffer.count))
                return nil
            }
            buffer += chunk
        }
    }

    private func connect() throws {
        // Discard what an earlier session left behind. Bounded, in case the printer keeps sending.
        for _ in 0..<64 where try pipe.read(max: 1024, timeoutMs: timing.drain).isEmpty { break }
        try pipe.write(Self.enterSequence, timeoutMs: timing.write)
        usleep(timing.pause)
        _ = try receive(timing.enter)

        var accepted = false
        for _ in 0..<3 {
            try send(0, 0, [0x00, revision], credit: 1)
            guard let p = try receive(timing.handshake)?.payload, p.count >= 3, p[0] == 0x80 else { break }
            if p[1] == 0 { accepted = true; break }
            guard p[2] != 0, p[2] != revision else { break }
            revision = p[2]
        }
        guard accepted else { throw HandshakeFailed() }

        // OpenChannel: packet sizes 0x0100, credit 0. Revision 0x10 has one more field.
        try send(0, 0, [0x01, 2, 2, 1, 0, 1, 0, 0, 0] + (revision == 0x10 ? [0, 0] : []), credit: 1)
        guard let open = try receive(timing.handshake)?.payload, open.count >= 2, open[0] == 0x81, open[1] == 0 else {
            throw HandshakeFailed()
        }
    }

    /// Sends one EPSON-CTRL frame. `nil` means that the printer did not answer.
    func request(_ frame: [UInt8]) throws -> [UInt8]? {
        try send(0, 0, [0x04, 2, 2] + (revision == 0x10 ? [0x00, 0x80, 0xFF, 0xFF] : [0x00, 0x08]), credit: 1)
        for _ in 0..<4 {
            guard let reply = try receive(timing.credit) else { break }
            if reply.payload.first == 0x84 { break }
        }
        try send(0, 0, [0x03, 2, 2, 0x00, 0x08], credit: 1)
        _ = try receive(timing.creditReply)
        try send(Self.control, Self.control, frame, credit: 8)

        let deadline = Date().addingTimeInterval(frame.starts(with: Array("rw".utf8)) ? timing.service : timing.reply)
        var answer: [UInt8] = []
        while Date() < deadline {
            guard let packet = try receive(2000) else { continue }
            guard packet.psid == Self.control, !packet.payload.isEmpty else { continue }
            answer += packet.payload
            if Self.isComplete(answer) { return answer }
        }
        return answer.isEmpty ? nil : answer
    }

    /// Only the status block announces its length, all other replies fit in one packet.
    private static func isComplete(_ answer: [UInt8]) -> Bool {
        let header = Array("BDC ST2\r\n".utf8)
        guard let start = answer.firstRange(of: header) else { return true }
        let body = start + header.count
        guard answer.count >= body + 2 else { return false }
        return answer.count >= body + 2 + (Int(answer[body]) | Int(answer[body + 1]) << 8)
    }

    /// Leaves D4, so that the next print job finds the printer in its normal mode.
    func close() {
        if (try? send(0, 0, [0x08], credit: 1)) != nil { _ = try? receive(500) }
        pipe.close()
    }
}

/// EPSON-CTRL commands over USB. The interface is opened on demand and released
/// shortly after the last command, so that macOS can still print.
final class USBTransport: PrinterTransport, @unchecked Sendable {
    let host: String
    let supportsPrinting = true
    private let printer: USBPrinter
    private let provider: any USBProvider
    private let timing: D4Session.Timing
    private let idle: TimeInterval
    private let queue = DispatchQueue(label: "openprintercom.usb")

    // Used only on `queue`.
    private var session: D4Session?
    private var workingInterface: UInt8?
    private var activity = 0

    init(printer: USBPrinter, provider: any USBProvider, timing: D4Session.Timing = .init(), idle: TimeInterval = 2) {
        self.printer = printer
        self.provider = provider
        self.timing = timing
        self.idle = idle
        host = printer.uri
    }

    private func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.activity += 1
                continuation.resume(with: Result { try work() })
                let mark = self.activity
                self.queue.asyncAfter(deadline: .now() + self.idle) {
                    // Holds the transport until the session is closed, also after a disconnect.
                    if self.activity == mark { self.closeSession() }
                }
            }
        }
    }

    private func closeSession() {
        session?.close()
        session = nil
    }

    private func openSession() throws -> D4Session {
        if let session { return session }
        var numbers = printer.interfaces.sorted { ($0.kind == 255 ? 0 : 1, $0.number) < ($1.kind == 255 ? 0 : 1, $1.number) }.map(\.number)
        if let workingInterface { numbers = [workingInterface] }
        var failure = PrinterError.usb("the printer has no usable interface")
        for number in numbers {
            do {
                let pipe = try provider.open(printer, interface: number)
                do {
                    let s = try D4Session(pipe: pipe, timing: timing)
                    session = s
                    workingInterface = number
                    return s
                } catch {
                    pipe.close()
                    throw error
                }
            } catch is D4Session.HandshakeFailed {
                failure = .usb("the printer does not answer the IEEE 1284.4 handshake")
            } catch let e as PrinterError { failure = e }
        }
        throw failure
    }

    private func exchange(_ frame: [UInt8]) throws -> [UInt8]? {
        let reused = session != nil
        do {
            let answer = try openSession().request(frame)
            // Start over after silence, so that a late answer cannot be taken for the next one.
            if answer == nil { closeSession() }
            return answer
        } catch {
            closeSession()
            guard reused else { throw error }
            return try openSession().request(frame)
        }
    }

    func get(_ oids: [String], perPacket: Int) async throws -> [SNMPValue?] {
        var out: [SNMPValue?] = []
        for oid in oids {
            try Task.checkCancellation()
            if let frame = EpsonPrinter.frame(of: oid) {
                out.append(try await perform { try self.exchange(frame) }.map { .octets($0) })
            } else if oid == Discovery.modelOID {
                out.append(.octets(Array(printer.name.utf8)))
            } else if oid == EpsonPrinter.deviceIDOID, !printer.deviceID.isEmpty {
                out.append(.octets(Array(printer.deviceID.utf8)))
            } else {
                out.append(nil)   // no SNMP agent on a USB cable
            }
        }
        return out
    }

    func printJob(_ data: [UInt8], title: String) async throws {
        try await perform {
            self.closeSession()
            guard let number = self.printer.interfaces.first(where: { $0.kind == 7 })?.number else {
                throw PrinterError.unsupported("Printing over USB")
            }
            let pipe = try self.provider.open(self.printer, interface: number)
            defer { pipe.close() }
            let job = data.starts(with: ESCP2.exitPacketMode) ? data : ESCP2.exitPacketMode + data
            for start in stride(from: 0, to: job.count, by: 4096) {
                try pipe.write(Array(job[start..<min(start + 4096, job.count)]), timeoutMs: 60_000)
            }
        }
    }
}
