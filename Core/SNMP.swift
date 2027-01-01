import Foundation

/// One value of an SNMP variable binding.
enum SNMPValue: Equatable, Sendable {
    case octets([UInt8])
    case integer(Int)
    case ticks(Int)
    case text(String)
    case null

    var bytes: [UInt8]? {
        if case .octets(let b) = self { return b }
        return nil
    }

    /// Human readable form.
    var display: String {
        switch self {
        case .octets(let b): return String(decoding: b, as: UTF8.self)
        case .integer(let i): return String(i)
        case .ticks(let t): return String(t)
        case .text(let s): return s
        case .null: return ""
        }
    }
}

/// Minimal BER codec for SNMPv1 GET requests and responses.
enum SNMPCodec {
    struct Response: Equatable {
        var requestID: Int
        var errorStatus: Int
        var errorIndex: Int
        var values: [SNMPValue]
    }

    struct MalformedPacket: Error {}

    // MARK: Encoding

    static func encodeGet(oids: [String], requestID: Int, community: String = "public") -> [UInt8] {
        var bindings: [UInt8] = []
        for oid in oids {
            bindings += tlv(0x30, tlv(0x06, encodeOID(oid)) + [0x05, 0x00])
        }
        let pdu = tlv(0x02, encodeInteger(requestID)) + tlv(0x02, [0]) + tlv(0x02, [0]) + tlv(0x30, bindings)
        return tlv(0x30, tlv(0x02, [0]) + tlv(0x04, Array(community.utf8)) + tlv(0xA0, pdu))
    }

    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        let n = content.count
        if n < 0x80 { return [tag, UInt8(n)] + content }
        var length: [UInt8] = []
        var rest = n
        while rest > 0 {
            length.insert(UInt8(rest & 0xFF), at: 0)
            rest >>= 8
        }
        return [tag, 0x80 | UInt8(length.count)] + length + content
    }

    static func encodeInteger(_ value: Int) -> [UInt8] {
        var out: [UInt8] = []
        var v = value
        repeat {
            out.insert(UInt8(truncatingIfNeeded: v), at: 0)
            v >>= 8
        } while !((v == 0 && out[0] & 0x80 == 0) || (v == -1 && out[0] & 0x80 != 0))
        return out
    }

    static func encodeOID(_ oid: String) -> [UInt8] {
        let arcs = oid.split(separator: ".").compactMap { UInt32($0) }
        guard arcs.count >= 2 else { return [] }
        var out = base128(arcs[0] * 40 + arcs[1])
        for arc in arcs.dropFirst(2) { out += base128(arc) }
        return out
    }

    private static func base128(_ value: UInt32) -> [UInt8] {
        var out = [UInt8(value & 0x7F)]
        var v = value >> 7
        while v > 0 {
            out.insert(UInt8(v & 0x7F) | 0x80, at: 0)
            v >>= 7
        }
        return out
    }

    // MARK: Decoding

    private struct Reader {
        let data: [UInt8]
        var pos: Int
        let end: Int

        init(_ data: [UInt8]) { self.data = data; pos = 0; end = data.count }
        init(_ data: [UInt8], _ range: Range<Int>) { self.data = data; pos = range.lowerBound; end = range.upperBound }

        var atEnd: Bool { pos >= end }

        mutating func byte() throws -> UInt8 {
            guard pos < end else { throw MalformedPacket() }
            defer { pos += 1 }
            return data[pos]
        }

        mutating func element() throws -> (tag: UInt8, body: Range<Int>) {
            let tag = try byte()
            var length = Int(try byte())
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard (1...4).contains(count) else { throw MalformedPacket() }
                length = 0
                for _ in 0..<count { length = length << 8 | Int(try byte()) }
            }
            guard length <= end - pos else { throw MalformedPacket() }
            let body = pos..<(pos + length)
            pos += length
            return (tag, body)
        }

        mutating func expect(_ tag: UInt8) throws -> Range<Int> {
            let e = try element()
            guard e.tag == tag else { throw MalformedPacket() }
            return e.body
        }

        mutating func integer() throws -> Int {
            let body = try expect(0x02)
            return try SNMPCodec.signed(data, body)
        }
    }

    static func decodeResponse(_ data: [UInt8]) throws -> Response {
        var top = Reader(data)
        var message = Reader(data, try top.expect(0x30))
        _ = try message.integer()
        _ = try message.expect(0x04)
        var pdu = Reader(data, try message.expect(0xA2))
        let id = try pdu.integer()
        let status = try pdu.integer()
        let index = try pdu.integer()
        var list = Reader(data, try pdu.expect(0x30))
        var values: [SNMPValue] = []
        while !list.atEnd {
            var binding = Reader(data, try list.expect(0x30))
            _ = try binding.expect(0x06)
            let e = try binding.element()
            let raw = Array(data[e.body])
            switch e.tag {
            case 0x04: values.append(.octets(raw))
            case 0x02: values.append(.integer(try signed(data, e.body)))
            case 0x41, 0x42: values.append(.integer(try unsigned(raw)))
            case 0x43: values.append(.ticks(try unsigned(raw)))
            case 0x40: values.append(.text(raw.map(String.init).joined(separator: ".")))
            case 0x06: values.append(.text(decodeOID(raw)))
            default: values.append(.null)
            }
        }
        return Response(requestID: id, errorStatus: status, errorIndex: index, values: values)
    }

    private static func signed(_ data: [UInt8], _ range: Range<Int>) throws -> Int {
        guard (1...8).contains(range.count) else { throw MalformedPacket() }
        var v = data[range.lowerBound] & 0x80 != 0 ? -1 : 0
        for i in range { v = v << 8 | Int(data[i]) }
        return v
    }

    private static func unsigned(_ raw: [UInt8]) throws -> Int {
        guard (1...5).contains(raw.count) else { throw MalformedPacket() }
        return raw.reduce(0) { $0 << 8 | Int($1) }
    }

    private static func decodeOID(_ raw: [UInt8]) -> String {
        var arcs: [UInt64] = []
        var v: UInt64 = 0
        for b in raw {
            v = (v & 0x01FF_FFFF_FFFF_FFFF) << 7 | UInt64(b & 0x7F)
            if b & 0x80 == 0 { arcs.append(v); v = 0 }
        }
        guard let first = arcs.first else { return "" }
        let head = min(first / 40, 2)
        return ([head, first - head * 40] + arcs.dropFirst()).map(String.init).joined(separator: ".")
    }
}
