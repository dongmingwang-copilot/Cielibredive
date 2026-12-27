// swift-tools-version: 6.0
import PackageDescription

let settings: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "Cielibredive",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(name: "Cielibredive", swiftSettings: settings),
        .testTarget(name: "CielibrediveTests", dependencies: ["Cielibredive"], swiftSettings: settings),
    ]
)
