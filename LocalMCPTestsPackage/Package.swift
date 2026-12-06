// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LocalMCPTestsPackage",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "LocalMCPCore", targets: ["LocalMCPCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1"),
    ],
    targets: [
        .target(
            name: "LocalMCPCore",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Sources/LocalMCPCore"
        ),
        .testTarget(
            name: "LocalMCPCoreTests",
            dependencies: [
                "LocalMCPCore",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Tests/LocalMCPCoreTests"
        ),
    ]
)
