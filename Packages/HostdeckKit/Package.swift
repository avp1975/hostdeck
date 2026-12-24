// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HostdeckKit",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "HostdeckCore", targets: ["HostdeckCore"]),
        .library(name: "HostdeckSSH", targets: ["HostdeckSSH"]),
        .library(name: "HostdeckTerminal", targets: ["HostdeckTerminal"]),
        .library(name: "HostdeckEditor", targets: ["HostdeckEditor"]),
        .library(name: "HostdeckFTP", targets: ["HostdeckFTP"]),
    ],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/Citadel", exact: "0.12.1"),
        // A copy with keyboard-interactive sign-in; see HOSTDECK_CHANGES.md there.
        .package(path: "../swift-nio-ssh"),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm", exact: "1.99.6"),
        .package(url: "https://github.com/apple/swift-crypto", exact: "3.15.1"),
        .package(url: "https://github.com/apple/swift-nio", exact: "2.105.0"),
    ],
    targets: [
        .target(name: "HostdeckCore", resources: [.process("Resources")]),
        .target(name: "HostdeckSSH", dependencies: [
            "HostdeckCore",
            .product(name: "Citadel", package: "Citadel"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "_CryptoExtras", package: "swift-crypto"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
        ], resources: [.process("Resources")]),
        .target(name: "HostdeckTerminal", dependencies: [
            "HostdeckCore",
            .product(name: "SwiftTerm", package: "SwiftTerm"),
        ], resources: [.process("Resources")]),
        .target(name: "HostdeckEditor", dependencies: ["HostdeckCore"]),
        .target(name: "CSecureTransport", linkerSettings: [.linkedFramework("Security")]),
        .target(name: "HostdeckFTP", dependencies: ["HostdeckCore", "CSecureTransport"],
                resources: [.process("Resources")]),
        // Test servers shared by the integration test targets.
        .target(name: "HostdeckTestSupport", dependencies: [
            "HostdeckCore",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
        ], path: "Tests/HostdeckTestSupport"),
        .testTarget(name: "HostdeckCoreTests", dependencies: ["HostdeckCore"]),
        .testTarget(name: "HostdeckTerminalTests", dependencies: [
            "HostdeckTerminal", "HostdeckCore", .product(name: "SwiftTerm", package: "SwiftTerm"),
        ]),
        .testTarget(name: "HostdeckEditorTests", dependencies: ["HostdeckEditor"]),
        .testTarget(name: "HostdeckFTPTests", dependencies: ["HostdeckFTP", "HostdeckCore"]),
        .testTarget(name: "HostdeckFTPIntegrationTests", dependencies: ["HostdeckFTP", "HostdeckCore", "HostdeckTestSupport"]),
        .testTarget(name: "HostdeckSSHIntegrationTests", dependencies: [
            "HostdeckSSH", "HostdeckCore", "HostdeckTestSupport",
            .product(name: "Citadel", package: "Citadel"),
            .product(name: "NIOSSH", package: "swift-nio-ssh"),
            .product(name: "Crypto", package: "swift-crypto"),
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOEmbedded", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "SwiftTerm", package: "SwiftTerm"),
        ]),
    ]
)
