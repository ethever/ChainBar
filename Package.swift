// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rustReleaseLibDir = packageRoot
    .appendingPathComponent("rust/chainbar-core/target/release")
    .path

let package = Package(
    name: "ChainBar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "ChainBar", targets: ["ChainBar"])
    ],
    targets: [
        .target(
            name: "CChainBarCore",
            path: "Sources/CChainBarCore",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "ChainBar",
            dependencies: ["CChainBarCore"],
            path: "Sources/ChainBar",
            linkerSettings: [
                .unsafeFlags(["-L", rustReleaseLibDir, "-lchainbar_core"]),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreFoundation")
            ]
        )
    ]
)
