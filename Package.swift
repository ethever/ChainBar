// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ChainBar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "ChainBar", targets: ["ChainBar"])
    ],
    targets: [
        .executableTarget(
            name: "ChainBar",
            path: "Sources/ChainBar",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
