// swift-tools-version: 5.9
import PackageDescription

// Exercise the preference engine without launching the SwiftUI app.
let package = Package(
    name: "MacfeelEngine",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "MacfeelEngine", path: "Sources",
                exclude: ["App.swift", "main.swift", "Theme.swift", "Views.swift"]),
        .testTarget(name: "MacfeelEngineTests", dependencies: ["MacfeelEngine"], path: "Tests")
    ]
)
