import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Anything that can answer SNMP GET requests: a real printer or the simulator.
protocol PrinterTransport: Sendable {
    var host: String { get }
    var supportsPrinting: Bool { get }
    /// One entry per OID. `nil` means the printer reported an SNMP error for it.
    func get(_ oids: [String], perPacket: Int) async throws -> [SNMPValue?]
    func printJob(_ data: [UInt8], title: String) async throws
}

final class SNMPTransport: PrinterTransport, @unchecked Sendable {
    let host: String
    let port: UInt16
    let timeout: TimeInterval
    let retries: Int
    let maxParallel = 5
    let supportsPrinting = true

    private let lock = NSLock()
    private var resolved: in_addr?

    init(host: String, port: UInt16 = 161, timeout: TimeInterval = 2, retries: Int = 3) {
        self.host = host
        self.port = port
        self.timeout = timeout
        self.retries = retries
    }

    func get(_ oids: [String], perPacket: Int = 1) async throws -> [SNMPValue?] {
        let size = max(1, perPacket)
        let groups = stride(from: 0, to: oids.count, by: size).map { Array(oids[$0..<min($0 + size, oids.count)]) }
        var results = [[SNMPValue?]](repeating: [], count: groups.count)
        try await withThrowingTaskGroup(of: (Int, [SNMPValue?]).self) { tasks in
            var next = 0
            func add() {
                guard next < groups.count else { return }
                let index = next
                next += 1
                tasks.addTask { (index, try await self.fetch(groups[index])) }
            }
            for _ in 0..<maxParallel { add() }
            while let (index, values) = try await tasks.next() {
                results[index] = values
                try Task.checkCancellation()
                add()
            }
        }
        return results.flatMap { $0 }
    }

    func printJob(_ data: [UInt8], title: String) async throws { try await LPRClient(host: host).send(data, title: title) }

    /// SNMPv1 fails a whole packet when one OID is unknown, so a failed group is repeated one by one.
    private func fetch(_ group: [String]) async throws -> [SNMPValue?] {
        try Task.checkCancellation()
        let reply = try await Net.blocking { try self.exchange(group) }
        if reply.errorStatus == 0, reply.values.count == group.count { return reply.values }
        if group.count == 1 { return [nil] }
        var out: [SNMPValue?] = []
        for oid in group { out += try await fetch([oid]) }
        return out
    }

    private func targetAddress() throws -> in_addr {
        lock.lock()
        defer { lock.unlock() }
        if let r = resolved { return r }
        let r = try Net.resolve(host)
        resolved = r
        return r
    }

    private func exchange(_ oids: [String]) throws -> SNMPCodec.Response {
        let fd = try Net.udpSocket()
        defer { close(fd) }
        var target = Net.address(try targetAddress(), port: port)
        guard Net.withSockaddr(&target, { connect(fd, $0, $1) }) == 0 else { throw Net.currentError() }

        let id = Int(Int32.random(in: 1...Int32.max))
        let packet = SNMPCodec.encodeGet(oids: oids, requestID: id)
        var lastError = PrinterError.timeout
        for attempt in 0...retries {
            if attempt > 0 { usleep(UInt32(150_000 * attempt)) }
            let sent = packet.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            if sent != packet.count {
                lastError = errno == ECONNREFUSED ? .noSNMP : Net.currentError()
                continue
            }
            let deadline = Date().addingTimeInterval(timeout)
            while Net.wait(fd, for: Int32(POLLIN), until: deadline) {
                var buffer = [UInt8](repeating: 0, count: 65_535)
                let n = recv(fd, &buffer, buffer.count, 0)
                if n < 0 {
                    lastError = errno == ECONNREFUSED ? .noSNMP : Net.currentError()
                    break
                }
                if let r = try? SNMPCodec.decodeResponse(Array(buffer[0..<n])), r.requestID == id { return r }
            }
        }
        throw lastError
    }
}
