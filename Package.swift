// swift-tools-version: 6.2
import PackageDescription

/// Module map (dependencies point downwards only):
///
///   AgentDesk (SwiftUI app)
///     ├─ SessionLibrary      grouping, metadata overlay, app settings
///     ├─ TranscriptUI        WKWebView transcript renderer
///     ├─ ToolServer          MCP server on the loopback interface for AgentDesk's own tools
///     └─ *Provider           one module per client, all conforming to AgentCore.AgentProvider
///          └─ ProcessKit     login-shell environment, child processes, JSON-RPC
///               └─ AgentCore shared contracts, no I/O
let package = Package(
    name: "AgentDesk",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "AgentDesk", targets: ["AgentDesk"]),
    ],
    targets: [
        .target(name: "AgentCore"),
        .target(name: "ProcessKit", dependencies: ["AgentCore"]),
        .target(name: "ClaudeProvider", dependencies: ["AgentCore", "ProcessKit"]),
        .target(name: "CodexProvider", dependencies: ["AgentCore", "ProcessKit"]),
        .target(
            name: "AntigravityProvider",
            dependencies: ["AgentCore", "ProcessKit"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .target(name: "APIProvider", dependencies: ["AgentCore", "ProcessKit"]),
        .target(name: "TranscriptUI", dependencies: ["AgentCore"], resources: [.copy("Web")]),
        .target(name: "SessionLibrary", dependencies: ["AgentCore"]),
        .target(name: "ToolServer", dependencies: ["AgentCore"]),
        .executableTarget(
            name: "AgentDesk",
            dependencies: [
                "AgentCore", "ProcessKit", "ClaudeProvider", "CodexProvider",
                "AntigravityProvider", "APIProvider", "TranscriptUI", "SessionLibrary",
                "ToolServer",
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),

        // Scripted transports and event collectors shared by the test targets.
        .target(name: "TestSupport", dependencies: ["AgentCore", "ProcessKit"], path: "Tests/TestSupport"),
        .testTarget(name: "AgentCoreTests", dependencies: ["AgentCore"]),
        .testTarget(name: "ProcessKitTests", dependencies: ["ProcessKit", "TestSupport"]),
        .testTarget(
            name: "ClaudeProviderTests",
            dependencies: ["ClaudeProvider", "TestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "CodexProviderTests",
            dependencies: ["CodexProvider", "TestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "AntigravityProviderTests",
            dependencies: ["AntigravityProvider", "TestSupport"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "APIProviderTests", dependencies: ["APIProvider", "TestSupport"]),
        .testTarget(name: "TranscriptUITests", dependencies: ["AgentCore", "TranscriptUI"]),
        .testTarget(name: "SessionLibraryTests", dependencies: ["SessionLibrary"]),
        .testTarget(name: "ToolServerTests", dependencies: ["ToolServer"]),
        .testTarget(
            name: "AgentDeskTests",
            dependencies: ["AgentDesk", "TranscriptUI"],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
    ]
)
