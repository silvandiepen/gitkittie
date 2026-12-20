# GitKittie Build architecture

The standalone SwiftUI app owns its workspace, Codex state and build output. Its in-process ios_system bridge runs the bundled Codex CLI. SwiftTerm renders interactive sessions. The compiler runner invokes Swift, Clang, and Mach-O LLD entry points in the signed compiler framework. The app serializes compilation and Codex invocations because both can use process-wide I/O.

The starter preview renders supported layout and appearance in GitKittie Build. The project compiler writes a native app bundle with the chosen icon, packages an unsigned IPA, and publishes compiler and linker progress. The full development variant uses the embedded BariStore runtime, on-device Apple Account session, personal signing key, provisioning profile and paired device route to sign and install the generated app. The generated app returns actual runtime tests over its registered project URL scheme. The build/export variant excludes the personal signing runtime and device tunnel. GitHub account and repository operations go through GitPont.

Each project has its own persistent plan, board, Codex usage totals, and workspace. Onboarding installs the SwiftUI starter, shared agent instructions, and workspace skills. Codex planning runs in a disposable workspace and returns structured ideas and tickets for the app to save. The planning UI writes project documents into the working folder so coding sessions can read them.

Automatic app backup uses a dedicated branch with generated project files and Markdown docs. A shared board uses a separate destination and tracks its managed files so card moves are committed together. App source and docs remain on the app repository path.

The persistent setup and new-project drafts use separate local storage. Codex planning and design usage accumulates with the draft and is transferred to project statistics when it is created. Source implementation validates the complete structured file response and applies it to the project atomically. Build phases and receipts record actual implementation, compilation, link, package, sign, install and test activity.
