// swift-tools-version:5.9
// Builds the shared CSV code on its own so it can be tested with `swift test`.
// The app itself is built from CSVQuickLook.xcodeproj (generated from project.yml).
import PackageDescription

let package = Package(
    name: "CSVCore",
    platforms: [.macOS(.v12)],
    targets: [
        .target(name: "CSVCore", path: "Shared"),
        .testTarget(name: "CSVCoreTests", dependencies: ["CSVCore"], path: "Tests/CSVCoreTests"),
    ]
)
