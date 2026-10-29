// swift-tools-version:6.1
import PackageDescription

// RecapCore and recap-mcp are plain SwiftPM so they build and test on any
// platform (CI, Linux). The macOS app lives in App/ and is generated with
// XcodeGen (see project.yml); it depends on this package.
let package = Package(
    name: "Recap",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "RecapCore", targets: ["RecapCore"]),
        .executable(name: "recap-mcp", targets: ["recap-mcp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.1"),
    ],
    targets: [
        .target(name: "RecapCore"),
        .executableTarget(
            name: "recap-mcp",
            dependencies: [
                "RecapCore",
                .product(name: "MCP", package: "swift-sdk"),
            ]
        ),
        .testTarget(name: "RecapCoreTests", dependencies: ["RecapCore"]),
    ]
)
