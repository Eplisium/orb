// swift-tools-version: 6.2
import PackageDescription

/// Swift 6 data-race diagnostics at the `targeted` level, reported as warnings
/// while the package stays in the Swift 5 language mode (`swiftLanguageModes`). None are errors. The
/// current unique-warning counts (clean build, Swift 6.4) are the ceiling in
/// `scripts/warnings-baseline.txt`, which CI enforces. Move toward `complete`
/// and then the Swift 6 language mode by fixing these, not by silencing them.
let strictConcurrency: [SwiftSetting] = [
    .enableExperimentalFeature("StrictConcurrency=targeted")
]

let package = Package(
    name: "ORB",
    platforms: [.macOS(.v15)],
    targets: [
        // UI-free core: models, OpenRouter client and streaming, persistence,
        // MCP, agent tool plumbing, credentials, jobs, logging. Must not
        // import SwiftUI/AppKit or depend on ORBDesign/ORB.
        .target(
            name: "ORBCore",
            path: "Sources/ORBCore",
            swiftSettings: strictConcurrency
        ),
        // SwiftUI/AppKit design system: tokens, typography, motion and the
        // shared ORB components. Depends on nothing else in the package.
        .target(
            name: "ORBDesign",
            path: "Sources/ORBDesign",
            swiftSettings: strictConcurrency
        ),
        .executableTarget(
            name: "ORB",
            dependencies: ["ORBCore", "ORBDesign"],
            path: "Sources/ORB",
            swiftSettings: strictConcurrency
        ),
        .testTarget(
            name: "ORBTests",
            dependencies: ["ORB", "ORBCore", "ORBDesign"],
            path: "Tests/ORBTests",
            resources: [
                .copy("Fixtures")
            ],
            swiftSettings: strictConcurrency
        )
    ],
    swiftLanguageModes: [.v5]
)
