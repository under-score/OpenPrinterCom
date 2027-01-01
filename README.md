# OpenPrinterCom

Native macOS app for monitoring and maintaining Epson inkjet printers over USB or the network. Written in Swift and SwiftUI, runs on Apple silicon.

> **Test status:** Tested on one real printer only, an **Epson Stylus Photo R3000** connected by USB. All other models are untested. Use at your own risk.

## Why

The usual tool for this job on the Mac, WICReset (iWIC), is an Intel app and depends on Rosetta 2. Apple ends general Rosetta 2 support after macOS 27, so Intel apps will no longer start under macOS 28. OpenPrinterCom is a native, open source replacement. If offers similar functions as Epson's own utility program (available at https://ftp.epson.com/drivers/SPR2000_R3000_1326_NA.dmg); keep that in place as I am not including a printer head calibration.

## Origin

OpenPrinterCom is a rewrite of **[epson_print_conf](https://github.com/Ircama/epson_print_conf)** by Ircama, a Python/Tk program that is released as a ready-made Windows executable. Protocol logic, printer table and color test page derive from mostly from that project and from [epson_escp2](https://github.com/Ircama/epson_escp2). The USB protocol is a port of [epson-usb](https://pypi.org/project/epson-usb/) by Onur Kesim and Ircama. The R3000 entry comes from `devices.xml` of [ez-reset](https://github.com/CiRIP/ez-reset); keys and waste counter addresses agree with the table of [reinkpy](https://codeberg.org/atufi/reinkpy).

## Functions

| Area           | Function                                                     | Needs model table |
| -------------- | ------------------------------------------------------------ | ----------------- |
| Connection     | USB and network search, manual IP address, automatic model detection, demo printer | no                |
| Overview       | Printer status, errors, warnings, ink levels, firmware       | no                |
| Overview       | Waste ink levels                                             | yes               |
| Maintenance    | Nozzle check (two variants), color pattern, head cleaning, power cleaning, paper feed | no                |
| Waste ink      | Temporary reset, until the printer is switched off           | no                |
| Waste ink      | Permanent counter reset                                      | yes               |
| Settings       | Power off timer, date of first use, WiFi MAC address, serial number | yes               |
| EEPROM         | Read, edit, backup, compare and restore                      | keys only         |
| Access keys    | Detection of read key and write key                          | no                |
| Details        | Counters, cartridges, network data, report as text file      | partly            |
| Change history | Record of all written bytes, with undo                       |                   |

Before each EEPROM change the app shows the old and new values. Each byte is read back after writing.

"Model table" means that the printer is one of the 118 models in `Resources/printers.json`: 117 of the original and the R3000. For other printers only the functions marked "no" are available until the access keys are detected or a table entry is imported. Settings depend on the addresses known for each model.

## Build

Requirements: macOS 14 or later, Xcode 15 or later. A paid developer account is not needed.

1. Open `OpenPrinterCom.xcodeproj` and press Run (Cmd+R).
2. Allow access to the local network when macOS asks. Otherwise network printers cannot be found. USB does not need it. The setting is in System Settings > Privacy & Security > Local Network.
3. If signing fails, open Signing & Capabilities and choose Team "None" with "Sign to Run Locally".

## USB

The app talks to the printer directly through IOKit, without the Epson driver. It opens the connection only while commands are running and releases it about two seconds later. If a print job or the Epson status monitor is using the printer, the app reports that and does not interrupt it. Do not print while changing the EEPROM.

Over USB there are no network details (SNMP), and printing functions send their data directly to the printer.

## Limits

* Recent firmware often blocks EEPROM access over the network, for example on ET-2800, ET-2850, L3250 and L3260. Counters, settings and the permanent reset then do not work.
* Not ported from the original: command line, Python console, import of XML, TOML and pickle files, "Detect Configuration".

## Warning

Resetting the waste ink counter does not empty the waste ink pads. Replace or check the pads first, otherwise ink can leak. Wrong EEPROM values can make a printer unusable, so save a backup before any change.

## Tests

`swift test` runs the protocol tests against an internal simulator and against reference data from the original Python code. They do not replace tests on real printers. `mock_printer.py` and `mock_usb.py` in `Tests/CoreTests` add a comparison over the network and over the USB protocol.

Reports about other models are welcome as issues. Please state model, firmware and the functions tried, and remove the serial number and MAC address from reports.

## License

[EUPL-1.2](LICENSE), as the original. Original work Copyright (c) 2024-2025 Ircama. `Core/USBTransport.swift` is derived from epson-usb (MIT), see [NOTICE](NOTICE).

Not affiliated with Epson. Epson is a trademark of Seiko Epson Corporation.
