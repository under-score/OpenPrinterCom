import Foundation

enum PrinterError: LocalizedError, Equatable {
    case invalidHost(String)
    case timeout
    case unreachable
    case noSNMP
    case socket(String)
    case noModel
    case unsupported(String)
    case eepromLocked(Int)
    case readMismatch(Int)
    case writeRefused(Int)
    case writeNotCommitted(address: Int, expected: Int, found: Int?)
    case serialUnknown
    case notConfirmed(String)
    case printRejected(String)
    case invalidInput(String)
    case invalidStatus(String)
    case usb(String)
    case usbBusy
    case usbNotFound

    var errorDescription: String? {
        switch self {
        case .invalidHost(let h):
            return "Cannot resolve the address \"\(h)\"."
        case .timeout:
            return "The printer did not answer in time. Check that it is switched on and that SNMP is enabled."
        case .unreachable:
            return "The network refused the connection. Check System Settings > Privacy & Security > Local Network and allow OpenPrinterCom, then try again."
        case .noSNMP:
            return "The device is reachable but refuses SNMP on port 161."
        case .socket(let m):
            return "Network error: \(m)."
        case .noModel:
            return "Select a printer model first."
        case .unsupported(let what):
            return "\(what) is not defined for this printer model."
        case .eepromLocked(let a):
            return "The printer refused access to EEPROM address \(a). Either the selected model is wrong, or the firmware blocks EEPROM access over this connection."
        case .readMismatch(let a):
            return "The printer answered with a different address than the requested \(a)."
        case .writeRefused(let a):
            return "The printer refused the write to EEPROM address \(a)."
        case .writeNotCommitted(let a, let e, let f):
            let found = f.map(String.init) ?? "unreadable"
            return "The write to EEPROM address \(a) was not committed: expected \(e), found \(found). The printer may have confirmed it without storing it."
        case .serialUnknown:
            return "The serial number could not be determined."
        case .notConfirmed(let what):
            return "\(what) was not confirmed by the printer."
        case .printRejected(let m):
            return "The print job was rejected: \(m)."
        case .invalidInput(let m):
            return m
        case .usb(let m):
            return "USB error: \(m)."
        case .usbBusy:
            return "Another program is using the USB connection, for example a running print job or the Epson status monitor. Wait until it has finished or quit it, then try again."
        case .usbNotFound:
            return "The USB printer was not found. Check that it is switched on and connected, then search again."
        case .invalidStatus(let m):
            return "The status reply could not be decoded: \(m)."
        }
    }
}
