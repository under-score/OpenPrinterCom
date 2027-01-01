import SwiftUI

@main
struct OpenPrinterComApp: App {
    @State private var app = OpenPrinterComApp.makeModel()

    private static func resource(_ name: String, _ type: String) -> Data {
        guard let url = Bundle.main.url(forResource: name, withExtension: type) else { return Data() }
        return (try? Data(contentsOf: url)) ?? Data()
    }

    @MainActor private static func makeModel() -> AppModel {
        AppModel(databaseJSON: resource("printers", "json"), colorPattern: resource("color_pattern", "bin"), usb: MacUSB())
    }

    var body: some Scene {
        Window("OpenPrinterCom", id: "main") {
            ContentView()
                .environment(app)
                .frame(minWidth: 860, minHeight: 560)
        }
        .defaultSize(width: 1040, height: 700)
        .commands {
            CommandMenu("Printer") {
                Button("Refresh") { app.refresh() }
                    .keyboardShortcut("r")
                    .disabled(!app.isConnected || app.busy != nil)
                Button("Search Printers") { app.discover() }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(app.busy != nil)
                Button("Disconnect") { app.disconnect() }
                    .disabled(!app.isConnected || app.busy != nil)
                Divider()
                Button("Open Web Interface") { if let url = app.webInterface { NSWorkspace.shared.open(url) } }
                    .disabled(app.webInterface == nil)
                Button("Save Report…") { Files.save(app.report(), name: "printer-report.txt", model: app) }
                    .disabled(!app.isConnected)
                Divider()
                Button("Import Printer Table…") { if let data = Files.open(model: app) { app.importModels(data) } }
                    .disabled(app.busy != nil)
            }
        }
    }
}
