// swift-tools-version: 6.4
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// Add-ons for the official MCP Swift SDK (modelcontextprotocol/swift-sdk).
//
// Rules: every product depends on the official `MCP` product within its major
// version; each heavy dependency lives in exactly one product; no product
// re-exports official types.
let package = Package(
    name: "swift-mcp-extensions",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "MCPTaskStoreSQLite", targets: ["MCPTaskStoreSQLite"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", .upToNextMajor(from: "1.0.0")),
        .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", .upToNextMajor(from: "1.6.0")),
    ],
    targets: [
        .target(
            name: "MCPTaskStoreSQLite",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "SQLiteSwift", package: "Swift-SQLite"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MCPTaskStoreSQLiteTests",
            dependencies: [
                "MCPTaskStoreSQLite",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "SQLiteSwift", package: "Swift-SQLite"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "ValueFidelityTests",
            dependencies: [.product(name: "MCP", package: "swift-sdk")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
