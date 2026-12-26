// swift-tools-version: 6.0
import PackageDescription

// Callboard: product-free plumbing for Mac apps driven by AI agents over MCP.
//
//   CallboardJSON       a JSON value, parser and writer, keys kept in order
//   CallboardTransport  local sockets, line framing, session descriptors and
//                       the directory they are published in, support paths,
//                       and a project lock held by the kernel
//   CallboardTools      the tool contract: schemas, hints, typed arguments,
//                       path confinement and the reply envelope
//   CallboardMCP        MCP over stdio, a relay to a server over a socket,
//                       and installation into hosts' configuration
//
//   CallboardBridge     the helper a host launches for a product whose engine
//                       lives in an app: who may connect, the handshake, the
//                       relay, and starting the app
//
// No product logic: every name, path and environment variable a product
// needs comes from the `Product` value it passes in.

let swift6: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "callboard",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "CallboardJSON", targets: ["CallboardJSON"]),
        .library(name: "CallboardTransport", targets: ["CallboardTransport"]),
        .library(name: "CallboardTools", targets: ["CallboardTools"]),
        .library(name: "CallboardMCP", targets: ["CallboardMCP"]),
        .library(name: "CallboardBridge", targets: ["CallboardBridge"]),
    ],
    targets: [
        .target(name: "CallboardJSON", swiftSettings: swift6),
        .target(name: "CallboardTransport", dependencies: ["CallboardJSON"], swiftSettings: swift6),
        .target(name: "CallboardTools", dependencies: ["CallboardJSON"], swiftSettings: swift6),
        .target(name: "CallboardMCP", dependencies: ["CallboardTransport", "CallboardTools", "CallboardJSON"],
                swiftSettings: swift6),

        .testTarget(name: "CallboardJSONTests", dependencies: ["CallboardJSON"], swiftSettings: swift6),
        .testTarget(name: "CallboardTransportTests",
                    dependencies: ["CallboardTransport", "CallboardMCP", "CallboardJSON"], swiftSettings: swift6),
        .target(name: "CallboardBridge", dependencies: ["CallboardTransport", "CallboardJSON"], swiftSettings: swift6),
        .testTarget(name: "CallboardBridgeTests",
                    dependencies: ["CallboardBridge", "CallboardTransport", "CallboardJSON"], swiftSettings: swift6),
        .testTarget(name: "CallboardToolsTests",
                    dependencies: ["CallboardTools", "CallboardMCP", "CallboardJSON"], swiftSettings: swift6),
        .testTarget(name: "CallboardMCPTests",
                    dependencies: ["CallboardMCP", "CallboardTransport", "CallboardJSON"], swiftSettings: swift6),

        // Not a product: a server on the kit alone, for the Checker to start.
        .executableTarget(name: "callboard-example-server",
                          dependencies: ["CallboardMCP", "CallboardTools", "CallboardJSON"],
                          path: "Tests/ExampleServer", swiftSettings: swift6),
    ]
)
