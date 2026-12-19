// swift-tools-version: 5.9
import PackageDescription

// GitKittieKit — the shared Swift package for GitKittie's native apps
// (GitFolder, GitKanban, GitBud).
//
// Owns the git engine, history/rewrite primitives and app services, plus the
// GitKanban board model that mirrors @gitkittie/gitkanban-core.
// See project-assets/GitKittie/GitKanban/plan and the Tasks/GitKit board.
let package = Package(
    name: "GitKittieKit",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "GitKittieKit", targets: ["GitKittieKit"]),
        // "Update available": the App Store lookup, the version rules and the once-a-day
        // throttle. Its own product with no dependencies, so an app that does not use the
        // git engine (Mail) can link it alone.
        .library(name: "AppStoreUpdates", targets: ["AppStoreUpdates"]),
        // The one AI key store every GitKittie app shares (iCloud Keychain, GITKITTIE-226). Its own product
        // with no dependencies, so Terminal links it without the git engine.
        .library(name: "GitKittieNetworkKeys", targets: ["GitKittieNetworkKeys"])
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        .package(url: "https://github.com/silvandiepen/git-pont.git", branch: "master"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0")
    ],
    targets: [
        .target(name: "GitKittieKit", dependencies: [
            "Yams",
            .product(name: "GitPontCore", package: "git-pont"),
            .product(name: "GitPontGitHub", package: "git-pont"),
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))
        ]),
        .testTarget(name: "GitKittieKitTests", dependencies: [
            "GitKittieKit", "Yams", .product(name: "GitPontCore", package: "git-pont")
        ]),
        .target(name: "AppStoreUpdates",
                swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]),
        .testTarget(name: "AppStoreUpdatesTests", dependencies: ["AppStoreUpdates"],
                    resources: [.copy("Fixtures")]),
        .target(name: "GitKittieNetworkKeys"),
        .testTarget(name: "GitKittieNetworkKeysTests", dependencies: ["GitKittieNetworkKeys"])
    ]
)
