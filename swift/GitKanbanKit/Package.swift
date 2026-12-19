// swift-tools-version: 5.9
import PackageDescription

// GitKanbanKit — the shared GitKanban app layer (view model + provider transport),
// consumed by both GitKanban iOS and GitKanban macOS so there is one tested copy.
//
// It sits above GitKittieKit (board schema/parse, provider-agnostic) and git-pont (the
// hosted-provider REST transport). It contains no SwiftUI/UIKit/AppKit — only the
// Observable `AppModel`, the board file sources, and the persisted repo/board model.
//
// `TasksAgentTools` is the list of tools the app's agent server offers, in a target without
// dependencies so the `tasks` command-line tool (`TasksCLIKit` + the `tasks` executable)
// shares it with the server instead of keeping a copy, together with the CLI's command table and
// the agent guide (`tasks guide`, `get_agent_guide`).
let package = Package(
    name: "GitKanbanKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "GitKanbanKit", targets: ["GitKanbanKit"]),
        .library(name: "TasksAgentTools", targets: ["TasksAgentTools"]),
        .library(name: "TasksCLIKit", targets: ["TasksCLIKit"]),
        .executable(name: "tasks", targets: ["TasksCLI"])
    ],
    dependencies: [
        .package(path: "../GitKittieKit"),
        .package(url: "https://github.com/silvandiepen/git-pont.git", branch: "master"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0")
    ],
    targets: [
        // The agent guide's prose is compiled into the binary (`PackageResources.AgentGuide_md`):
        // the `tasks` tool ships alone in Contents/Helpers, with no resource bundle beside it.
        .target(name: "TasksAgentTools", resources: [.embedInCode("AgentGuide.md")]),
        // SQLite on Linux, where there is no SQLite3 module (the `tasks` tool on a server).
        .systemLibrary(name: "CSQLite", path: "Sources/CSQLite", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "TasksCLIKit", dependencies: ["TasksAgentTools"]),
        // On Linux there is no app to talk to: the tool links the app layer and runs the tools itself.
        .executableTarget(name: "TasksCLI", dependencies: [
            "TasksCLIKit",
            .target(name: "GitKanbanKit", condition: .when(platforms: [.linux]))
        ]),
        .target(
            name: "GitKanbanKit",
            dependencies: [
                "GitKittieKit",
                .product(name: "GitKittieNetworkKeys", package: "GitKittieKit"),
                "TasksAgentTools",
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
                .product(name: "GitPontCore", package: "git-pont"),
                .product(name: "GitPontKeychain", package: "git-pont"),
                .product(name: "GitPontGitHub", package: "git-pont"),
                .product(name: "GitPontGitLab", package: "git-pont"),
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))
            ]
        ),
        .testTarget(
            name: "GitKanbanKitTests",
            dependencies: [
                "GitKanbanKit",
                "GitKittieKit",
                "TasksAgentTools",
                "TasksCLIKit",
                .product(name: "GitPontCore", package: "git-pont"),
                .product(name: "GitPontGitHub", package: "git-pont"),
                .product(name: "GitPontGitLab", package: "git-pont")
            ]
        )
    ]
)
