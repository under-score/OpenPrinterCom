import XCTest
@testable import OpenPrinterComCore
#if canImport(Glibc)
import Glibc
#endif

private let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
private let resources = here.appendingPathComponent("../../Resources")

private func database() throws -> PrinterDatabase {
    try PrinterDatabase(json: Data(contentsOf: resources.appendingPathComponent("printers.json")))
}

private func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", Int($0)) }.joined() }
private func bytes(_ s: String) -> [UInt8] {
    let c = Array(s)
    return stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...($0 + 1)]), radix: 16)! }
}

/// Comparison with values produced by the original Python code.
final class GoldenTests: XCTestCase {
    func golden() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: here.appendingPathComponent("golden.json"))) as! [String: Any]
    }

    func testOIDsOfAllModels() throws {
        let db = try database(), g = try golden()
        XCTAssertEqual(db.names.count, 118)   // 117 of the original and the R3000
        for row in g["read"] as! [[Any]] {
            let c = db.models[row[0] as! String]!
            XCTAssertEqual(EpsonPrinter.readOID(key: c.readKey, address: row[1] as! Int), row[2] as! String)
        }
        for row in g["write"] as! [[Any]] {
            let c = db.models[row[0] as! String]!
            XCTAssertEqual(EpsonPrinter.writeOID(readKey: c.readKey, writeKey: c.writeKey!, address: row[1] as! Int, value: row[2] as! Int), row[3] as! String)
        }
    }

    func testWasteResetOfAllModels() throws {
        let db = try database()
        for (name, any) in try golden()["reset"] as! [String: [String: Any]] {
            let plan = try? EpsonPrinter.wasteReset(db.models[name]!)
            guard any["ok"] as? Bool == true else { XCTAssertNil(plan, name); continue }
            let writes = try XCTUnwrap(plan, name)
            let end = any["end"] as! [String: [Int]]
            for (a, v) in end {
                let w = try XCTUnwrap(writes.last { $0.address == Int(a)! }, name)
                XCTAssertEqual(w.target(current: v[0]), v[1], "\(name) \(a)")
            }
            let touched = Set(any["seq"] as! [Int])
            XCTAssertTrue(touched.isSubset(of: Set(writes.map(\.address))), name)
            XCTAssertEqual(Set(writes.filter { !$0.isMask }.map(\.address)), touched.subtracting(writes.filter(\.isMask).map(\.address)), name)
            XCTAssertEqual(Set(writes.map(\.address)).count, writes.count, "duplicate address in \(name)")
        }
    }

    func testPrintJobs() throws {
        let j = try golden()["jobs"] as! [String: String]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 23, minute: 58, second: 7))!
        XCTAssertEqual(hex(ESCP2.nozzleCheck(alternative: false)), j["nc0"])
        XCTAssertEqual(hex(ESCP2.nozzleCheck(alternative: true)), j["nc1"])
        for g in ESCP2.NozzleGroup.allCases {
            for power in [false, true] {
                XCTAssertEqual(hex(ESCP2.clean(g, power: power, date: date)), j["cl\(g.rawValue)\(power ? 1 : 0)"])
            }
        }
    }

    func testStatusPackets() throws {
        var valid = 0
        for row in try golden()["status"] as! [[Any]] {
            let s = try? StatusParser.parse(bytes(row[0] as! String))
            guard let d = row[1] as? [String: Any] else { XCTAssertNil(s, row[0] as! String); continue }
            let p = try XCTUnwrap(s, row[0] as! String)
            valid += 1
            XCTAssertEqual(p.code, d["code"] as? Int)
            XCTAssertEqual(p.ready, d["ready"] as? Bool)
            XCTAssertEqual(p.error != nil, d["hasError"] as? Bool)
            XCTAssertEqual(p.warnings.count, d["warnings"] as? Int)
            XCTAssertEqual(p.serial, d["serial"] as? String)
            XCTAssertEqual(p.inks.map { "\($0.cartridge),\($0.color),\($0.level)" },
                           (d["inks"] as! [[Any]]).map { "\($0[0]),\($0[1]),\($0[2])" })
            XCTAssertEqual(p.boxes.map { $0.resetCount ?? -1 }, (d["boxes"] as! [[Any]]).map { $0[1] as? Int ?? -1 })
            let detail = Dictionary(uniqueKeysWithValues: p.details.map { ($0.name, $0.value) })
            XCTAssertEqual(detail["Cleaning time"], (d["cleaning"] as? Int).map(String.init))
            XCTAssertEqual(detail["Paper count, page"], (d["page"] as? Int).map(String.init))
        }
        XCTAssertGreaterThan(valid, 400)
    }
}

final class CodecTests: XCTestCase {
    func testIntegers() throws {
        for v in [0, 1, 127, 128, 255, 256, 65535, 2_147_483_647, -1, -128, -129] {
            let packet = SNMPCodec.tlv(0x30, SNMPCodec.tlv(2, [0]) + SNMPCodec.tlv(4, []) + SNMPCodec.tlv(0xA2,
                SNMPCodec.tlv(2, SNMPCodec.encodeInteger(v)) + SNMPCodec.tlv(2, [0]) + SNMPCodec.tlv(2, [0]) + SNMPCodec.tlv(0x30, [])))
            XCTAssertEqual(try SNMPCodec.decodeResponse(packet).requestID, v)
        }
    }

    func testDamagedPacketsDoNotCrash() {
        var good = SNMPCodec.encodeGet(oids: [Discovery.modelOID, EpsonPrinter.command("st", [1])], requestID: 99)
        good[good.firstIndex(of: 0xA0)!] = 0xA2
        XCTAssertNoThrow(try SNMPCodec.decodeResponse(good))
        var g = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            var p = good
            for _ in 0..<3 { p[Int.random(in: 0..<p.count, using: &g)] = UInt8.random(in: 0...255, using: &g) }
            _ = try? SNMPCodec.decodeResponse(Array(p.prefix(Int.random(in: 0...p.count, using: &g))))
            _ = try? StatusParser.parse(Array("\0@BDC ST2\r\n".utf8) + [UInt8(p.count & 255), 0] + p)
        }
    }

    func testSHA1() {
        XCTAssertEqual(hex(SHA1.hash(Array("abc".utf8))), "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(hex(SHA1.hash([])), "da39a3ee5e6b4b0d3255bfef95601890afd80709")
        XCTAssertEqual(hex(SHA1.hash([UInt8](repeating: 0x61, count: 119))), "ee971065aaa017e0632a8ca6c77bb3bf8b1dfc56")
    }

    func testModelMatching() throws {
        let db = try database()
        XCTAssertEqual(db.match("EPSON XP-205 207 Series"), "XP-205")
        XCTAssertEqual(db.match("EPSON ET-2700 Series"), "ET-2700")
        XCTAssertEqual(db.match("Epson Stylus Photo PX720WD"), "Stylus Photo PX720WD")
        XCTAssertEqual(db.match("Epson Stylus Photo R3000"), "R3000")
        XCTAssertNil(db.match("Brother HL-L2340DW series"))
        XCTAssertNil(db.match("EPSON ET-9999 Series"))
    }

    func testParseWrites() throws {
        XCTAssertEqual(try AppModel.parseWrites("24: 0, 0x19:0x5e\n30 : 7,"), [.init(address: 24, value: 0), .init(address: 25, value: 94), .init(address: 30, value: 7)])
        for bad in ["", "24", "24: 256", "70000: 1", "a: 1", "1: 2: 3", "-1: 0"] { XCTAssertThrowsError(try AppModel.parseWrites(bad), bad) }
    }
}

@MainActor
final class AppModelTests: XCTestCase {
    var folder: URL!
    var sim: SimulatedPrinter!
    var app: AppModel!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        app = try AppModel(databaseJSON: Data(contentsOf: resources.appendingPathComponent("printers.json")),
                           defaults: UserDefaults(suiteName: UUID().uuidString)!, folder: folder)
        sim = SimulatedPrinter(config: app.database.models["XP-205"]!)
        await app.open(sim, demo: true)?.value
    }

    func testConnectReadsEverything() async {
        XCTAssertEqual(app.connection, .connected)
        XCTAssertEqual(app.modelName, "XP-205")
        XCTAssertNil(app.eepromProblem)
        XCTAssertEqual(app.waste.count, 2)
        XCTAssertEqual(app.waste[0].percent, 88.4, accuracy: 0.1)
        XCTAssertEqual(app.serial, "DEMO123456")
        XCTAssertEqual(app.statistic("Power off timer"), "60")
        XCTAssertEqual(app.statistic("First TI received time"), "2021-03-14")
        XCTAssertEqual(app.cartridges.count, 4)
        XCTAssertEqual(app.status?.inks.count, 4)
        XCTAssertEqual(app.firmware, "RF11I5 (2018-05-11)")
        XCTAssertNil(app.errorMessage)
    }

    func testResetAndUndo() async throws {
        let before = (0..<2048).map { sim[$0] }
        await app.prepare("Reset", message: "") { try EpsonPrinter.wasteReset($0) }?.value
        let plan = try XCTUnwrap(app.plan)
        XCTAssertEqual(sim.writeCount, 0, "preparing must not write")
        await app.apply(plan)?.value
        XCTAssertNil(app.errorMessage)
        XCTAssertEqual(app.waste.map(\.percent), [0, 0])
        XCTAssertEqual(app.journal.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("journal.json").path))
        app.undo(app.journal[0])
        while app.busy != nil { await Task.yield() }
        await app.apply(try XCTUnwrap(app.plan))?.value
        XCTAssertEqual((0..<2048).map { sim[$0] }, before)
    }

    func testSettings() async throws {
        await app.prepare("", message: "") { try EpsonPrinter.powerOffTimer($0, minutes: 480) }?.value
        await app.apply(app.plan!)?.value
        XCTAssertEqual(app.statistic("Power off timer"), "480")
        await app.prepare("", message: "") { try EpsonPrinter.firstUse($0, date: .init(year: 2024, month: 2, day: 29)) }?.value
        await app.apply(app.plan!)?.value
        XCTAssertEqual(app.statistic("First TI received time"), "2024-02-29")
        await app.prepare("", message: "") { try EpsonPrinter.wifiMAC($0, text: "aa:bb:cc:dd:ee:ff") }?.value
        await app.apply(app.plan!)?.value
        XCTAssertEqual(app.mac, "AA-BB-CC-DD-EE-FF")
        await app.prepare("", message: "") { try EpsonPrinter.serialNumber($0, text: "ABCDE12345") }?.value
        await app.apply(app.plan!)?.value
        XCTAssertEqual(app.serial, "ABCDE12345")
        let count = sim.writeCount
        await app.prepare("", message: "") { try EpsonPrinter.serialNumber($0, text: "abc") }?.value
        XCTAssertNil(app.plan)
        XCTAssertNotNil(app.errorMessage)
        XCTAssertEqual(sim.writeCount, count)
    }

    func testDiscardedWriteIsReported() async throws {
        sim.discardsWrites = true
        await app.prepare("", message: "") { try EpsonPrinter.powerOffTimer($0, minutes: 999) }?.value
        await app.apply(app.plan!)?.value
        XCTAssertNotNil(app.errorMessage)
        XCTAssertNil(app.noticeMessage)
        XCTAssertTrue(app.journal.isEmpty)
    }

    func testLostReplyIsJournaled() async throws {
        sim.lostWriteReplies = 1
        await app.prepare("", message: "") { _ in [.init(address: 359, value: 77), .init(address: 358, value: 78)] }?.value
        let before = app.plan!.rows[0].current
        await app.apply(app.plan!)?.value
        XCTAssertNotNil(app.errorMessage)
        XCTAssertEqual(app.journal.first?.records, [WriteRecord(address: 359, previous: before, value: 77)])
    }

    func testWrongModelAndKeys() async throws {
        app.modelName = "ET-2700"
        while app.busy != nil { await Task.yield() }
        XCTAssertNotNil(app.eepromProblem)
        XCTAssertFalse(app.eepromReady)
        XCTAssertNotNil(app.status)
        await app.prepare("", message: "") { _ in [.init(address: 1, value: 1)] }?.value
        XCTAssertNil(app.plan)
        await app.temporaryWasteReset()?.value   // works without EEPROM access
        XCTAssertEqual(app.status?.boxes.first?.resetCount, 1)
    }

    func testBackupRestore() async throws {
        await app.readEEPROM()?.value
        let data = try app.backup()
        sim[700] = sim[700] &+ 5
        sim[1900] = sim[1900] &+ 9
        await app.readEEPROM()?.value
        app.restore(from: data)
        while app.busy != nil { await Task.yield() }
        XCTAssertEqual(app.plan?.rows.map(\.write.address), [700, 1900])
    }

    func testKeyDetection() async throws {
        var c = app.database.models["XP-205"]!
        c.readKey = [200, 77]                      // not in the table: needs the full scan
        let other = SimulatedPrinter(config: c)
        await app.open(other, demo: true)?.value
        XCTAssertNotNil(app.eepromProblem)
        let before = (0..<2048).map { other[$0] }
        await app.detectKeys(includeWriteKey: true)?.value
        XCTAssertEqual(app.detection?.readKey, [200, 77])
        XCTAssertEqual(app.detection?.writeKey, c.writeKey)
        XCTAssertEqual(app.detection?.serial, "DEMO123456")
        XCTAssertEqual((0..<2048).map { other[$0] }, before, "the test byte must be restored")
        app.saveDetection(as: "XP-MINE")
        while app.busy != nil { await Task.yield() }
        XCTAssertEqual(app.serial, "DEMO123456")
    }

    func testWriteKeyWithLostReplies() async throws {
        let c = app.database.models["XP-205"]!
        sim.lostWriteReplies = 2
        let a = c.serialNumber![0][9], original = Int(sim[a])
        let ok = try await EpsonPrinter(transport: sim, config: c).validateWriteKey(c.writeKey!, address: a, original: original)
        XCTAssertTrue(ok)
        XCTAssertEqual(Int(sim[a]), original)
        let wrong = try await EpsonPrinter(transport: sim, config: c).validateWriteKey([1, 2, 3, 4, 5, 6, 7, 8], address: a, original: original)
        XCTAssertFalse(wrong)
    }

    func testTimeoutMessage() async {
        let t = SNMPTransport(host: "127.0.0.1", port: 9, timeout: 0.1, retries: 0)
        app.disconnect()
        await app.open(t, demo: true)?.value
        guard case .failed = app.connection else { return XCTFail() }
        XCTAssertNotNil(app.errorMessage)
        XCTAssertNil(app.busy)
    }
}

/// Runs only if mock_printer.py is active: MOCK_PORT, MOCK_LPR, MOCK_REF and MOCK_MODEL must be set.
final class NetworkTests: XCTestCase {
    func testAgainstPythonReference() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["MOCK_PORT"].flatMap(UInt16.init), let lpr = env["MOCK_LPR"].flatMap(UInt16.init),
              let refPath = env["MOCK_REF"], let model = env["MOCK_MODEL"] else { throw XCTSkip("no mock printer") }
        let ref = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: refPath))) as! [String: Any]
        let c = try XCTUnwrap(database().models[model])
        let p = EpsonPrinter(transport: SNMPTransport(host: "127.0.0.1", port: port, timeout: 0.5), config: c)

        let found = try await Discovery.scan(hosts: [0x7F00_0001], port: port, wait: 0.3)
        XCTAssertEqual(found.first?.name, "EPSON XP-205 207 Series")
        let serial = try await p.serialNumber()
        XCTAssertEqual(serial, ref["serial"] as? String)
        let stats = try await p.statistics()
        let expected = ref["stats"] as! [String: Any]
        XCTAssertEqual(stats.count, expected.count)
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        func iso(_ s: String) -> String {
            let w = s.split(separator: " ")
            guard w.count == 3, let m = months.firstIndex(of: String(w[1])) else { return s }
            return "\(w[2])-\(String(format: "%02d", m + 1))-\(w[0])"
        }
        for s in stats { XCTAssertEqual(s.value, iso("\(expected[s.name]!)"), s.name) }
        let waste = try await p.wasteLevels()
        let wasteRef = ref["waste"] as? [String: Double] ?? [:]
        XCTAssertEqual(waste.count, wasteRef.count)
        for w in waste { XCTAssertEqual(w.percent, wasteRef[w.name]!, accuracy: 0.0051) }
        if let mac = ref["mac"] as? String { let m = try await p.wifiMAC(); XCTAssertEqual(m, mac) }
        if let head = ref["head"] as? String { let h = try await p.headID(); XCTAssertEqual(h, head) }
        if let fatal = ref["fatal"] as? [String] { let f = try await p.fatalErrors(); XCTAssertEqual(f, fatal) }
        let counters = try await p.inkCounters()
        XCTAssertEqual(counters.map { "\($0.name) \($0.value)" }.sorted(), (ref["counters"] as! [[Any]]).map { "\($0[0]) \($0[1]) \($0[2])" }.sorted())
        let firmware = try await p.firmware()
        XCTAssertEqual(firmware, "RF11I5 (2018-05-11)")
        XCTAssertEqual(ref["firmware"] as? String, "RF11I5 11 May 2018")
        let types = try await p.cartridgeTypes()
        XCTAssertEqual(types, ref["cartridges"] as? [String])
        let inks = try await p.status().inks
        XCTAssertEqual(inks.map { "\($0.cartridge),\($0.color),\($0.level)" }, (ref["inks"] as! [[Any]]).map { "\($0[0]),\($0[1]),\($0[2])" })
        let info = Dictionary(uniqueKeysWithValues: try await p.networkInfo().map { ($0.name, $0.value) })
        XCTAssertEqual(info["Power off timer"], (ref["snmp"] as! [String: Any])["Power Off Timer"] as? String)
        XCTAssertEqual(info["MAC address"], "64-EB-8C-01-02-03")
        XCTAssertEqual(info["Total printed pages"], "3000000000")
        XCTAssertEqual(info["IP address"], "192.168.1.87")
        let cartridges = try await p.cartridges()
        XCTAssertEqual(cartridges.count, (ref["info"] as! [Any]).count)
        let dump = try await p.dump(0..<512)
        XCTAssertEqual(dump, ref["dump"] as? [Int])
        XCTAssertEqual(ref["rw"] as? Bool, true)
        try await p.temporaryWasteReset()
        for w in (try? EpsonPrinter.wasteReset(c)) ?? [] { _ = try await p.write(w) }
        var wrong = p
        wrong.config?.writeKey = [1, 2, 3, 4, 5, 6, 7, 8]
        do { _ = try await wrong.write(.init(address: 3, value: 9)); XCTFail() } catch { XCTAssertEqual(error as? PrinterError, .writeRefused(3)) }

        let pattern = Array(try Data(contentsOf: resources.appendingPathComponent("color_pattern.bin")))
        try await LPRClient(host: "127.0.0.1", port: lpr, timeout: 5).send(pattern, title: "Color pattern")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(Array(try Data(contentsOf: URL(fileURLWithPath: refPath + ".job"))), pattern)
    }
}

/// Byte pipe over TCP to mock_usb.py.
private final class MockPipe: BytePipe {
    let fd: Int32
    init(port: UInt16) throws { fd = try Net.tcpConnect(Net.resolve("127.0.0.1"), port: port, timeout: 2) }

    private func number(_ n: Int) -> [UInt8] { [24, 16, 8, 0].map { UInt8(n >> $0 & 255) } }
    private func answer() throws -> [UInt8] {
        let n = try (0..<4).reduce(0) { a, _ in a << 8 | Int(try Net.receiveByte(fd, timeout: 5)) }
        return try (0..<n).map { _ in try Net.receiveByte(fd, timeout: 5) }
    }

    func command(_ c: Character, _ data: [UInt8] = []) throws -> [UInt8] {
        try Net.sendAll(fd, [c.asciiValue!] + number(data.count) + data, timeout: 5)
        return try answer()
    }
    func write(_ data: [UInt8], timeoutMs: Int) throws { _ = try command("W", data) }
    func read(max: Int, timeoutMs: Int) throws -> [UInt8] { try command("R", number(max)) }
    func close() { _ = shutdown(fd, 2) }
}

private final class MockUSB: USBProvider, @unchecked Sendable {
    let port: UInt16
    var opened = 0
    var closedByOther = false
    init(_ port: UInt16) { self.port = port }
    static let printer = USBPrinter(location: 1, productID: 0, usbName: "USB2.0 Printer", usbSerial: "313233343536373839",
                                    deviceID: "MFG:EPSON;CMD:ESCPL2,BDC,D4;MDL:Epson Stylus Photo R3000;CLS:PRINTER;",
                                    interfaces: [.init(number: 0, kind: 7)])
    func list() -> [USBPrinter] { [Self.printer] }
    func open(_ printer: USBPrinter, interface: UInt8) throws -> any BytePipe {
        if closedByOther { throw PrinterError.usbBusy }
        opened += 1
        return try MockPipe(port: port)
    }
}

final class USBAddressTests: XCTestCase {
    func testAddress() {
        let p = MockUSB.printer
        let address = "usb://EPSON/Epson%20Stylus%20Photo%20R3000?serial=313233343536373839"
        XCTAssertEqual(p.name, "Epson Stylus Photo R3000")
        XCTAssertEqual(p.uri, address)
        XCTAssertEqual(USBPrinter.find(address, in: [p]), p)
        XCTAssertEqual(USBPrinter.find("usb://EPSON/Epson%20Stylus%20Photo%20R3000", in: [p]), p)
        XCTAssertNil(USBPrinter.find("usb://EPSON/XP-205?serial=1", in: [p]))
        XCTAssertNil(USBPrinter.find("usb://", in: [p]))
        var second = p; second.location = 2; second.usbSerial = "X"
        XCTAssertNil(USBPrinter.find("usb://EPSON/Epson%20Stylus%20Photo%20R3000", in: [p, second]), "ambiguous")
    }
}

/// Runs only if mock_usb.py is active and MOCK_USB holds its port.
@MainActor
final class USBTests: XCTestCase {
    func testR3000() async throws {
        guard let port = ProcessInfo.processInfo.environment["MOCK_USB"].flatMap(UInt16.init) else { throw XCTSkip("no USB mock") }
        let control = try MockPipe(port: port)
        _ = try control.command("F")
        let mock = MockUSB(port)
        let app = try AppModel(databaseJSON: Data(contentsOf: resources.appendingPathComponent("printers.json")),
                               colorPattern: Data([1, 2, 3]), defaults: UserDefaults(suiteName: UUID().uuidString)!,
                               folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), usb: mock)
        await app.lookForUSB()
        XCTAssertEqual(app.discovered.map(\.name), ["Epson Stylus Photo R3000"])
        app.host = "usb://EPSON/Epson%20Stylus%20Photo%20R3000?serial=313233343536373839"
        await app.connect()?.value
        XCTAssertNil(app.errorMessage)
        XCTAssertEqual(app.modelName, "R3000")
        XCTAssertNil(app.eepromProblem)
        XCTAssertEqual(app.serial, "X4QK012345")
        XCTAssertEqual(app.waste.map { ($0.percent * 10).rounded() / 10 }, [90.5, 30.0, 10.0])
        XCTAssertEqual(app.statistic("Total print page counter"), "1234")
        XCTAssertEqual(app.status?.serial != nil || app.status?.code != nil, true)
        XCTAssertNil(app.webInterface)

        await app.readEEPROM()?.value
        XCTAssertEqual(app.eeprom.count, 512)
        await app.prepare("Reset", message: "") { try EpsonPrinter.wasteReset($0) }?.value
        await app.apply(try XCTUnwrap(app.plan))?.value
        XCTAssertNil(app.errorMessage)
        XCTAssertEqual(app.waste.map(\.percent), [0, 0, 0])
        await app.temporaryWasteReset()?.value
        XCTAssertNil(app.errorMessage)

        // Released after the idle time, then usable again.
        try await Task.sleep(nanoseconds: 2_800_000_000)
        let before = mock.opened
        mock.closedByOther = true
        await app.refresh()?.value
        XCTAssertEqual(app.errorMessage, PrinterError.usbBusy.localizedDescription)
        mock.closedByOther = false
        app.errorMessage = nil
        await app.refresh()?.value
        XCTAssertNil(app.errorMessage)
        XCTAssertGreaterThan(mock.opened, before)

        _ = try control.command("F")
        app.printNozzleCheck(alternative: false)
        while app.busy != nil { await Task.yield() }
        XCTAssertNil(app.errorMessage)
        let job = ESCP2.nozzleCheck(alternative: false)
        XCTAssertEqual(Array(try control.command("L").suffix(job.count)), job)
    }

    /// The bytes on the wire must equal those of the Python library.
    func testWireMatchesPython() async throws {
        guard let port = ProcessInfo.processInfo.environment["MOCK_USB"].flatMap(UInt16.init) else { throw XCTSkip("no USB mock") }
        let control = try MockPipe(port: port)
        for revision in [0x10, 0x20] as [UInt8] {
            _ = try control.command("V", [revision])
            let expected = try control.command("P")
            XCTAssertGreaterThan(expected.count, 150)
            _ = try control.command("F")
            let s = try D4Session(pipe: try MockPipe(port: port), timing: .init())
            XCTAssertEqual(s.revision, revision)
            for oid in [EpsonPrinter.command("st", [1]), EpsonPrinter.readOID(key: [0, 99], address: 89),
                        EpsonPrinter.writeOID(readKey: [0, 99], writeKey: Array("Moriyuta".utf8).map(Int.init), address: 300, value: 7)] {
                XCTAssertNotNil(try s.request(EpsonPrinter.frame(of: oid)!))
            }
            XCTAssertEqual(try control.command("L"), expected)
        }
        _ = try control.command("V", [0x10])
    }

    func testSilentDevice() async throws {
        guard let port = ProcessInfo.processInfo.environment["MOCK_USB"].flatMap(UInt16.init) else { throw XCTSkip("no USB mock") }
        let control = try MockPipe(port: port)
        _ = try control.command("S", [1])
        let t = USBTransport(printer: MockUSB.printer, provider: MockUSB(port))
        do { _ = try await EpsonPrinter(transport: t).status(); XCTFail() } catch { XCTAssertTrue("\(error)".contains("1284.4")) }
        _ = try control.command("S", [0])
    }
}
