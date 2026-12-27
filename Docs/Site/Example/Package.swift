// swift-tools-version: 6.2
// The program on the website. The site build runs it against the documented release.
import PackageDescription

let package = Package(
    name: "Example",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "Swift-MCP-Extensions", path: "../../.."),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "1.0.0"),
    ],
    targets: [
        .executableTarget(name: "Weather", dependencies: [
            .product(name: "MCP", package: "swift-sdk"),
            .product(name: "MCPSchemaValidation", package: "Swift-MCP-Extensions"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
