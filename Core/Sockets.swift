import Foundation
#if canImport(Darwin)
import Darwin
private let datagram = SOCK_DGRAM
private let stream = SOCK_STREAM
#else
import Glibc
private let datagram = Int32(SOCK_DGRAM.rawValue)
private let stream = Int32(SOCK_STREAM.rawValue)
#endif

/// Thin wrappers around the BSD socket calls that are needed here.
enum Net {
    static let queue = DispatchQueue(label: "openprintercom.net", attributes: .concurrent)

    /// Runs blocking socket code away from the Swift concurrency thread pool.
    static func blocking<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    static func resolve(_ host: String) throws -> in_addr {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = datagram
        var result: UnsafeMutablePointer<addrinfo>?
        guard !host.isEmpty, getaddrinfo(host, nil, &hints, &result) == 0, let info = result else {
            throw PrinterError.invalidHost(host)
        }
        defer { freeaddrinfo(result) }
        return info.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
    }

    static func address(_ ip: in_addr, port: UInt16) -> sockaddr_in {
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = port.bigEndian
        a.sin_addr = ip
        return a
    }

    static func withSockaddr<R>(_ a: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    static func currentError() -> PrinterError {
        let code = errno
        switch code {
        case EAGAIN, ETIMEDOUT: return .timeout
        case EHOSTUNREACH, ENETUNREACH, EPERM, EACCES: return .unreachable
        default: return .socket(String(cString: strerror(code)))
        }
    }

    /// Waits until the socket is ready. Returns false on timeout.
    static func wait(_ fd: Int32, for events: Int32, until deadline: Date) -> Bool {
        while true {
            let ms = Int32(max(0, min(deadline.timeIntervalSinceNow * 1000, 1_000_000)))
            var p = pollfd(fd: fd, events: Int16(events), revents: 0)
            let n = poll(&p, 1, ms)
            if n > 0 { return true }
            if n == 0 { return false }
            if errno != EINTR { return false }
        }
    }

    static func udpSocket() throws -> Int32 {
        let fd = socket(AF_INET, datagram, 0)
        guard fd >= 0 else { throw currentError() }
        return fd
    }

    /// TCP connection with a connect timeout.
    static func tcpConnect(_ ip: in_addr, port: UInt16, timeout: TimeInterval) throws -> Int32 {
        let fd = socket(AF_INET, stream, 0)
        guard fd >= 0 else { throw currentError() }
        #if canImport(Darwin)
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var a = address(ip, port: port)
        let rc = withSockaddr(&a) { connect(fd, $0, $1) }
        if rc != 0 {
            guard errno == EINPROGRESS else { let e = currentError(); close(fd); throw e }
            guard wait(fd, for: Int32(POLLOUT), until: Date().addingTimeInterval(timeout)) else {
                close(fd)
                throw PrinterError.timeout
            }
            var code: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size)
            if code != 0 { close(fd); errno = code; throw currentError() }
        }
        return fd
    }

    static func sendAll(_ fd: Int32, _ data: [UInt8], timeout: TimeInterval) throws {
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        var offset = 0
        while offset < data.count {
            guard wait(fd, for: Int32(POLLOUT), until: Date().addingTimeInterval(timeout)) else { throw PrinterError.timeout }
            let n = data[offset...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, flags) }
            if n > 0 { offset += n } else if errno != EAGAIN && errno != EINTR { throw currentError() }
        }
    }

    static func receiveByte(_ fd: Int32, timeout: TimeInterval) throws -> UInt8 {
        guard wait(fd, for: Int32(POLLIN), until: Date().addingTimeInterval(timeout)) else { throw PrinterError.timeout }
        var b: UInt8 = 0
        let n = recv(fd, &b, 1, 0)
        if n == 1 { return b }
        if n == 0 { throw PrinterError.printRejected("connection closed") }
        throw currentError()
    }

    static func localHostName() -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, 255) == 0 else { return "mac" }
        let name = String(cString: buffer).split(separator: ".").first.map(String.init) ?? "mac"
        let clean = name.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
        return clean.isEmpty ? "mac" : String(String.UnicodeScalarView(clean).prefix(31))
    }

    /// IPv4 addresses (host byte order) of the active interfaces, loopback excluded.
    static func localIPv4() -> [UInt32] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var out: [UInt32] = []
        var cursor = list
        while let p = cursor {
            cursor = p.pointee.ifa_next
            let flags = Int32(bitPattern: UInt32(p.pointee.ifa_flags))
            guard let sa = p.pointee.ifa_addr, Int32(sa.pointee.sa_family) == AF_INET,
                  flags & Int32(IFF_UP_FLAG) != 0, flags & Int32(IFF_LOOPBACK_FLAG) == 0 else { continue }
            let ip = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if ip >> 16 != 0xA9FE, !out.contains(ip) { out.append(ip) }
        }
        return out
    }

    static func dotted(_ ip: UInt32) -> String {
        "\(ip >> 24).\(ip >> 16 & 255).\(ip >> 8 & 255).\(ip & 255)"
    }
}

private let IFF_UP_FLAG = 0x1
private let IFF_LOOPBACK_FLAG = 0x8
