// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

// Add-ons for the official MCP Swift SDK (modelcontextprotocol/swift-sdk).
//
// Rules: every product depends on the official `MCP` product within its major
// version; each heavy dependency lives in exactly one product; no product
// re-exports official types.
//
// Swift 6.2 is the floor, as for the official SDK. Swift-SQLite needs Swift 6.4,
// so `MCPTaskStoreSQLite` sits behind the opt-in `SQLite` trait: without it,
// SwiftPM never loads Swift-SQLite and 6.2 toolchains build the other products.
// Swift-JSON needs Swift 6.4 too: the `JSONSchema` trait adds its validator to
// `MCPSchemaValidation`, whose validation API builds on 6.2 without it.
let package = Package(
    name: "swift-mcp-extensions",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "MCPTaskStoreSQLite", targets: ["MCPTaskStoreSQLite"]),
        .library(name: "MCPHTTPEndpoint", targets: ["MCPHTTPEndpoint"]),
        .library(name: "MCPHummingbird", targets: ["MCPHummingbird"]),
        .library(name: "MCPAsyncHTTPClientTransport", targets: ["MCPAsyncHTTPClientTransport"]),
        .library(name: "MCPSchemaValidation", targets: ["MCPSchemaValidation"]),
        .library(name: "MCPObservability", targets: ["MCPObservability"]),
        .library(name: "MCPServiceLifecycle", targets: ["MCPServiceLifecycle"]),
    ],
    traits: [
        .trait(
            name: "SQLite",
            description: "MCPTaskStoreSQLite, a durable TaskStore on Swift-SQLite (needs Swift 6.4)."),
        .trait(
            name: "JSONSchema",
            description: "SwiftJSONSchemaValidator in MCPSchemaValidation, on Swift-JSON (needs Swift 6.4)."),
        .default(enabledTraits: []),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", .upToNextMajor(from: "1.0.0")),
        .package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", .upToNextMajor(from: "1.6.0")),
        .package(url: "https://github.com/ThorFuchs/Swift-JSON.git", .upToNextMajor(from: "1.13.0")),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", .upToNextMajor(from: "2.29.0")),
        .package(url: "https://github.com/apple/swift-nio.git", .upToNextMajor(from: "2.105.2")),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", .upToNextMajor(from: "2.39.1")),
        .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", .upToNextMajor(from: "2.6.0")),
        .package(url: "https://github.com/apple/swift-log.git", .upToNextMajor(from: "1.6.0")),
        .package(url: "https://github.com/apple/swift-http-types.git", .upToNextMajor(from: "1.3.0")),
        .package(url: "https://github.com/swift-server/async-http-client.git", .upToNextMajor(from: "1.37.1")),
        .package(url: "https://github.com/apple/swift-metrics.git", .upToNextMajor(from: "2.7.0")),
        .package(url: "https://github.com/apple/swift-distributed-tracing.git", .upToNextMajor(from: "1.3.0")),
    ],
    targets: [
        .target(
            name: "MCPTaskStoreSQLite",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "SQLiteSwift", package: "Swift-SQLite", condition: .when(traits: ["SQLite"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MCPHTTPEndpoint",
            dependencies: [.product(name: "MCP", package: "swift-sdk")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MCPHummingbird",
            dependencies: [
                "MCPHTTPEndpoint",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdCore", package: "hummingbird"),
                .product(name: "HummingbirdTLS", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MCPAsyncHTTPClientTransport",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "Logging", package: "swift-log"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MCPAsyncHTTPClientTransportTests",
            dependencies: [
                "MCPAsyncHTTPClientTransport",
                "MCPHummingbird",
                "MCPHTTPEndpoint",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdCore", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MCPObservability",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "CoreMetrics", package: "swift-metrics"),
                .product(name: "Tracing", package: "swift-distributed-tracing"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MCPServiceLifecycle",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                .product(name: "Logging", package: "swift-log"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MCPServiceLifecycleTests",
            dependencies: [
                "MCPServiceLifecycle",
                "MCPHummingbird",
                "MCPHTTPEndpoint",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                .product(name: "Logging", package: "swift-log"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MCPHummingbirdTests",
            dependencies: [
                "MCPHummingbird",
                "MCPHTTPEndpoint",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "HummingbirdCore", package: "hummingbird"),
                .product(name: "HummingbirdTLS", package: "hummingbird"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
                .product(name: "Logging", package: "swift-log"),
            ],
            resources: [.copy("Resources")],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MCPTaskStoreSQLiteTests",
            dependencies: [
                "MCPTaskStoreSQLite",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "SQLiteSwift", package: "Swift-SQLite", condition: .when(traits: ["SQLite"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "MCPSchemaValidation",
            dependencies: [
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "JSON", package: "Swift-JSON", condition: .when(traits: ["JSONSchema"])),
                .product(name: "JSONSchema", package: "Swift-JSON", condition: .when(traits: ["JSONSchema"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MCPSchemaValidationTests",
            dependencies: [
                "MCPSchemaValidation",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "JSON", package: "Swift-JSON", condition: .when(traits: ["JSONSchema"])),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "MCPObservabilityTests",
            dependencies: [
                "MCPObservability",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "CoreMetrics", package: "swift-metrics"),
                .product(name: "MetricsTestKit", package: "swift-metrics"),
                .product(name: "Tracing", package: "swift-distributed-tracing"),
                .product(name: "InMemoryTracing", package: "swift-distributed-tracing"),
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
