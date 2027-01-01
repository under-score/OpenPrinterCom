import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct DiscoveredPrinter: Identifiable, Hashable, Sendable {
    /// IP address, or a usb:// address
    var ip: String
    var name: String
    var usb: USBPrinter?
    var id: String { ip }
    var isEpson: Bool { name.uppercased().contains("EPSON") }
}

enum Discovery {
    static let modelOID = "1.3.6.1.2.1.25.3.2.1.3.1"

    /// Asks every address of the local /24 networks for its printer model.
    static func scan(hosts: [UInt32]? = nil, port: UInt16 = 161, rounds: Int = 3, wait: TimeInterval = 1.2) async throws -> [DiscoveredPrinter] {
        let targets = hosts ?? Set(Net.localIPv4().map { $0 & 0xFFFF_FF00 }).flatMap { base in (1...254).map { base + UInt32($0) } }
        return try await Net.blocking { try sweep(targets, port: port, rounds: rounds, wait: wait) }
    }

    private static func sweep(_ targets: [UInt32], port: UInt16, rounds: Int, wait: TimeInterval) throws -> [DiscoveredPrinter] {
        guard !targets.isEmpty else { throw PrinterError.socket("no active network interface") }
        let fd = try Net.udpSocket()
        defer { close(fd) }
        let id = Int(Int32.random(in: 1...Int32.max))
        let packet = SNMPCodec.encodeGet(oids: [modelOID], requestID: id)
        var found: [UInt32: String] = [:]
        var delivered = false
        for _ in 0..<rounds {
            for ip in targets where found[ip] == nil {
                var a = Net.address(in_addr(s_addr: ip.bigEndian), port: port)
                let n = Net.withSockaddr(&a) { sa, size in
                    packet.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, sa, size) }
                }
                if n == packet.count { delivered = true }
                usleep(1_000)
            }
            let deadline = Date().addingTimeInterval(wait)
            while Net.wait(fd, for: Int32(POLLIN), until: deadline) {
                var buffer = [UInt8](repeating: 0, count: 2048)
                var from = sockaddr_in()
                var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &from) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, 2048, 0, $0, &size) }
                }
                guard n > 0, let r = try? SNMPCodec.decodeResponse(Array(buffer[0..<n])),
                      r.requestID == id, r.errorStatus == 0, let v = r.values.first else { continue }
                let name = v.display.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
                if !name.isEmpty { found[UInt32(bigEndian: from.sin_addr.s_addr)] = name }
            }
        }
        guard delivered else { throw PrinterError.unreachable }
        return found.sorted { $0.key < $1.key }.map { DiscoveredPrinter(ip: Net.dotted($0.key), name: $0.value) }
    }
}
