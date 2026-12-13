// swift-tools-version: 6.2
// Orchard: one package for the app, the daemon and the tools.
// Build with SwiftPM under Command Line Tools. Run the tests with ./scripts/test.sh, never with plain `swift test`.
import PackageDescription

/// Each target uses the Swift 6 language mode. The package default says the same, so no target can miss it.
/// Each compiler warning of a project target is an error (SE-0480), so the rule "zero warnings" holds in each build.
let swift6: [SwiftSetting] = [.swiftLanguageMode(.v6), .treatAllWarnings(as: .error)]

let package = Package(
    name: "Orchard",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "OrchCore", targets: ["OrchCore"]),
        .library(name: "OrchTransport", targets: ["OrchTransport"]),
        .library(name: "OrchardDaemonCore", targets: ["OrchardDaemonCore"]),
        .library(name: "OrchUI", targets: ["OrchUI"]),
        .executable(name: "orchard", targets: ["orchard"]),
        .executable(name: "orchctl", targets: ["orchctl"]),
        .executable(name: "orch-hook", targets: ["orch-hook"]),
        .executable(name: "OrchardApp", targets: ["OrchardApp"]),
        .executable(name: "OrchSnapshot", targets: ["OrchSnapshot"]),
        .executable(name: "OrchProto", targets: ["OrchProto"]),
    ],
    dependencies: [
        // Apache-2.0. Only OrchTransport imports it. Package.resolved pins the exact version.
        .package(url: "https://github.com/apple/swift-nio.git", .upToNextMinor(from: "2.106.0")),
        // MIT. Only OrchUI imports it, for the terminal view. Pin this version to keep terminal rendering reproducible.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.21.0"),
    ],
    targets: [
        // The shared model, the wire types and the protocol as pure state machines. Foundation only.
        .target(name: "OrchCore", swiftSettings: swift6),
        // The byte link: Link, NIOLink (TCP and unix socket), SimLink, DaemonClient, DaemonServer.
        .target(
            name: "OrchTransport",
            dependencies: [
                "OrchCore",
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            swiftSettings: swift6),
        // The daemon logic: adapters, reducer, attention engine.
        .target(name: "OrchardDaemonCore", dependencies: ["OrchCore", "OrchTransport"], swiftSettings: swift6),
        .executableTarget(name: "orchard", dependencies: ["OrchardDaemonCore"], swiftSettings: swift6),
        .executableTarget(name: "orchctl", dependencies: ["OrchCore", "OrchTransport"], swiftSettings: swift6),
        // The hook client that Claude Code runs for each hook event. Darwin only, so it starts fast.
        .executableTarget(name: "orch-hook", swiftSettings: swift6),
        // The app library. SE-0466: each declaration is main-actor isolated by default.
        .target(
            name: "OrchUI",
            dependencies: ["OrchCore", "OrchTransport", .product(name: "SwiftTerm", package: "SwiftTerm")],
            swiftSettings: swift6 + [.defaultIsolation(MainActor.self)]),
        .executableTarget(name: "OrchardApp", dependencies: ["OrchUI"], swiftSettings: swift6),
        .executableTarget(name: "OrchSnapshot", dependencies: ["OrchUI"], swiftSettings: swift6),
        // The performance harness: the stress fixture, the probe of the real fleet window,
        // and the mockup views. No product code depends on it.
        .target(
            name: "OrchUIPrototype",
            dependencies: ["OrchUI", "OrchCore", "OrchTransport"],
            path: "Sources/OrchUIPrototype/Kit",
            swiftSettings: swift6 + [.defaultIsolation(MainActor.self)]),
        .executableTarget(
            name: "OrchProto", dependencies: ["OrchUIPrototype", "OrchUI", "OrchCore", "OrchTransport"],
            path: "Sources/OrchUIPrototype/Tool", exclude: ["measure.sh"], swiftSettings: swift6),
        // One Swift Testing target for each library target.
        .testTarget(name: "OrchCoreTests", dependencies: ["OrchCore"], swiftSettings: swift6),
        .testTarget(name: "OrchTransportTests", dependencies: ["OrchTransport", "OrchCore"], swiftSettings: swift6),
        // `orch-hook` and `orchctl` are dependencies so that `swift test` builds the binaries that the hook tests run.
        .testTarget(name: "OrchardDaemonCoreTests", dependencies: ["OrchardDaemonCore", "orch-hook", "orchctl"], swiftSettings: swift6),
        .testTarget(name: "OrchUITests", dependencies: ["OrchUI"], swiftSettings: swift6),
        .testTarget(name: "OrchUIPrototypeTests", dependencies: ["OrchUIPrototype", "OrchCore"], swiftSettings: swift6),
    ],
    swiftLanguageModes: [.v6]
)
