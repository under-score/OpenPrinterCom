// swift-tools-version:5.9
// Builds the platform independent part for command line tests.
// The app itself is built with OpenPrinterCom.xcodeproj.
import PackageDescription

let package = Package(
    name: "OpenPrinterComCore",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "OpenPrinterComCore", path: ".",
                exclude: ["App", "USB", "Resources", "Tests", "Tools", "OpenPrinterCom.xcodeproj", "README.md", "LICENSE", "NOTICE", "Info.plist", ".gitignore"],
                sources: ["Core", "Model"]),
        .testTarget(name: "CoreTests", dependencies: ["OpenPrinterComCore"], path: "Tests/CoreTests",
                    exclude: ["golden.json", "mock_printer.py", "mock_usb.py"]),
    ]
)
