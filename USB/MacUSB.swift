import Foundation

/// USB access through IOKit. The protocol itself is in Core/USBTransport.swift.
struct MacUSB: USBProvider {
    private final class Pipe: BytePipe {
        private var handle: OpaquePointer?

        init(_ handle: OpaquePointer) { self.handle = handle }
        deinit { close() }

        func write(_ data: [UInt8], timeoutMs: Int) throws {
            guard let handle else { throw PrinterError.usb("connection closed") }
            try MacUSB.check(opc_usb_write(handle, data, UInt32(data.count), UInt32(timeoutMs)))
        }

        func read(max: Int, timeoutMs: Int) throws -> [UInt8] {
            guard let handle else { throw PrinterError.usb("connection closed") }
            var buffer = [UInt8](repeating: 0, count: max)
            var length = UInt32(max)
            try MacUSB.check(opc_usb_read(handle, &buffer, &length, UInt32(timeoutMs)))
            return Array(buffer.prefix(Int(length)))
        }

        func close() {
            if let handle { opc_usb_close(handle) }
            handle = nil
        }
    }

    private static func check(_ code: Int32) throws {
        if code == 0 { return }
        if opc_usb_is_busy(code) != 0 { throw PrinterError.usbBusy }
        throw PrinterError.usb(String(format: "IOKit error 0x%08X", UInt32(bitPattern: code)))
    }

    private static func text<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    func list() -> [USBPrinter] {
        var raw = [OPCUSBInterface](repeating: OPCUSBInterface(), count: 32)
        let count = Int(opc_usb_list(&raw, 32))
        var out: [USBPrinter] = []
        for entry in raw.prefix(count) {
            let interface = USBPrinter.Interface(number: entry.number, kind: entry.interfaceClass)
            let id = Self.text(entry.deviceID)
            if let i = out.firstIndex(where: { $0.location == entry.location }) {
                out[i].interfaces.append(interface)
                if out[i].deviceID.isEmpty { out[i].deviceID = id }
                if entry.busy != 0 { out[i].busy = true }
            } else {
                out.append(USBPrinter(location: entry.location, productID: entry.product, usbName: Self.text(entry.name),
                                      usbSerial: Self.text(entry.serial), deviceID: id, interfaces: [interface], busy: entry.busy != 0))
            }
        }
        // Devices without a printer interface are scanners or card readers.
        return out.filter { $0.interfaces.contains { $0.kind == 7 } }
    }

    func open(_ printer: USBPrinter, interface: UInt8) throws -> any BytePipe {
        var handle: OpaquePointer?
        try Self.check(opc_usb_open(printer.location, interface, &handle))
        guard let handle else { throw PrinterError.usb("no handle") }
        return Pipe(handle)
    }
}
