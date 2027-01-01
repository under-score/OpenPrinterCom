import SwiftUI

struct ConnectView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        Page {
            VStack(spacing: 8) {
                Image(systemName: "printer.fill").font(.system(size: 44)).foregroundStyle(.tint)
                Text("Connect to your printer").font(.title.bold())
                Text("Connect it by USB, or put the Mac and the printer in the same network.").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)

            if case .failed(let reason) = app.connection { Note(text: reason) }

            Card("Found printers", symbol: "magnifyingglass") {
                ForEach(app.discovered) { printer in
                    HStack(spacing: 12) {
                        Image(systemName: printer.usb == nil ? "wifi" : "cable.connector").font(.title2)
                        VStack(alignment: .leading) {
                            Text(printer.name).fontWeight(.medium)
                            Text(subtitle(printer)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Connect") { app.connect(to: printer) }
                            .buttonStyle(.borderedProminent)
                            .disabled(app.busy != nil)
                    }
                    Divider()
                }
                if app.scanFinished && app.discovered.isEmpty {
                    Text(app.otherDevices.isEmpty ? "No printer answered." : "No Epson printer answered. Other devices: "
                        + app.otherDevices.map { "\($0.name) (\($0.ip))" }.joined(separator: ", "))
                        .foregroundStyle(.secondary)
                }
                Button { app.discover() } label: { Label("Search USB and Network", systemImage: "magnifyingglass") }
                    .disabled(app.busy != nil)
            }

            Card("Manual connection", symbol: "network") {
                HStack {
                    TextField("IP address, host name or usb:// address", text: $app.host)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 280)
                        .onSubmit { app.connect() }
                    ModelPicker()
                    Button("Connect") { app.connect() }.disabled(app.busy != nil || app.host.isEmpty)
                }
                Text("The model is detected automatically if it is left open.").font(.callout).foregroundStyle(.secondary)
            }

            HStack {
                Text("No printer at hand?").foregroundStyle(.secondary)
                Button("Try the Demo Printer") { app.connectDemo() }.disabled(app.busy != nil)
            }
            .frame(maxWidth: .infinity)
        }
        .task { await app.lookForUSB() }
    }

    private func subtitle(_ p: DiscoveredPrinter) -> String {
        let place = p.usb.map { $0.busy ? "USB, in use by another program" : "USB" } ?? p.ip
        return place + (app.database.match(p.name).map { ", model table \($0)" } ?? ", model not in the table: status only")
    }
}
