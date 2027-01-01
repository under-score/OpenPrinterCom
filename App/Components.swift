import AppKit
import SwiftUI

/// Rounded panel with a title, used on all pages.
struct Card<Content: View>: View {
    var title: String
    var symbol: String
    var content: Content

    init(_ title: String, symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: symbol)
                .font(.headline)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
    }
}

/// Scrolling page with a uniform margin.
struct Page<Content: View>: View {
    var content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) { content }
                .padding(20)
                .frame(maxWidth: 980, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
    }
}

/// Coloured note, for warnings and hints.
struct Note: View {
    var text: String
    var symbol = "exclamationmark.triangle.fill"
    var color = Color.orange

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct FieldList: View {
    var fields: [PrinterStatus.Field]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 20, verticalSpacing: 6) {
            ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                GridRow {
                    Text(field.name).foregroundStyle(.secondary)
                    Text(field.value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// Vertical ink tank.
struct InkTank: View {
    var ink: InkLevel

    private var fraction: Double { min(max(Double(ink.level) / 100, 0), 1) }

    var body: some View {
        VStack(spacing: 8) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 10).fill(.quaternary)
                Rectangle()
                    .fill(InkColor.color(ink.color).gradient)
                    .frame(height: 130 * fraction)
            }
            .frame(width: 54, height: 130)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
            Text(ink.level <= 100 ? "\(ink.level) %" : "Unknown")
                .font(.callout.monospacedDigit().weight(.semibold))
                .foregroundStyle(ink.level < 15 ? Color.red : Color.primary)
            Text(ink.color).font(.caption).foregroundStyle(.secondary)
        }
        .frame(minWidth: 70)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(ink.color) ink, \(ink.level) percent")
    }
}

enum InkColor {
    static func color(_ name: String) -> Color {
        switch name {
        case "Black": return Color(white: 0.2)
        case "Light Black", "Grey": return Color(white: 0.5)
        case "Light Grey": return Color(white: 0.7)
        case "Cyan": return Color(red: 0.0, green: 0.65, blue: 0.87)
        case "Light Cyan": return Color(red: 0.5, green: 0.82, blue: 0.93)
        case "Magenta": return Color(red: 0.87, green: 0.1, blue: 0.5)
        case "Light Magenta": return Color(red: 0.95, green: 0.6, blue: 0.78)
        case "Yellow": return Color(red: 0.98, green: 0.82, blue: 0.1)
        case "Dark Yellow": return Color(red: 0.8, green: 0.62, blue: 0.1)
        case "Red": return .red
        case "Blue": return .blue
        case "Orange": return .orange
        default: return .gray
        }
    }
}

struct WasteBar: View {
    var level: WasteLevel

    static func title(_ name: String) -> String {
        switch name {
        case "main_waste": return "Main waste pad"
        case "borderless_waste": return "Borderless waste pad"
        case "first_waste": return "First waste pad"
        case "second_waste": return "Second waste pad"
        case "third_waste": return "Third waste pad"
        default: return name
        }
    }

    private var color: Color { level.percent >= 95 ? .red : level.percent >= 80 ? .orange : .green }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(Self.title(level.name))
                Spacer()
                Text(String(format: "%.1f %%", level.percent)).monospacedDigit().foregroundStyle(.secondary)
            }
            ProgressView(value: min(max(level.percent, 0), 100), total: 100).tint(color)
        }
    }
}

/// Searchable list of printer models.
struct ModelPicker: View {
    @Environment(AppModel.self) private var app
    @State private var open = false
    @State private var filter = ""

    private var names: [String] {
        filter.isEmpty ? app.database.names : app.database.names.filter { $0.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        Button { open = true } label: {
            Label(app.modelName.isEmpty ? "Select model" : app.modelName, systemImage: "printer")
                .labelStyle(.titleAndIcon)
        }
        .disabled(app.busy != nil)
        .help("Printer model")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(spacing: 0) {
                TextField("Search models", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .padding(10)
                List(names, id: \.self) { name in
                    Button {
                        app.modelName = name
                        open = false
                    } label: {
                        HStack {
                            Text(name)
                            Spacer()
                            if name == app.modelName { Image(systemName: "checkmark") }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 260, height: 360)
        }
    }
}

/// Open and save panels.
@MainActor
enum Files {
    static func save(_ text: String, name: String, model: AppModel) { save(Data(text.utf8), name: name, model: model) }

    static func save(_ data: Data, name: String, model: AppModel) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data.write(to: url, options: .atomic) } catch { model.errorMessage = error.localizedDescription }
    }

    static func open(model: AppModel) -> Data? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do { return try Data(contentsOf: url) } catch {
            model.errorMessage = error.localizedDescription
            return nil
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
