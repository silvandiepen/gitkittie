# GitKittie Build

GitKittie Build is a standalone SwiftUI iPhone and iPad development app with an on-device Codex CLI, local Swift compiler, project workspaces, and optional personal Apple Account signing. The current development build targets iOS 26.2 and later. Its application identifier is `app.hakobs.gitkittie.build`.

Create a project with the guided idea, features, architecture, appearance, icon, and repository steps. Pick an experimental native notebook, checklist, or form using the bundled compiler, or an SDK-backed SwiftUI starter. The independent starters use editable Embedded Swift source and our native SwiftUI runtime, with no SDK import required. Connect ChatGPT to use Codex for planning and source implementation. GitHub is optional and project backups require opt-in. The full development variant can compile, provision, sign, and install a generated SwiftUI app on the same iPhone. On first launch, iOS may require explicit developer trust in Settings. The build/export variant supports project creation, editing and local compilation with source and IPA export.

The [release goal](docs/Goal.md) defines the customer workflow and device acceptance criteria. The [device smoke harness](scripts/device-smoke.py) verifies signed development fixtures on a registered iPhone. See [release decisions](docs/Decisions.md) for SDK licensing and App Store review requirements.

## Build the development app

Use Xcode, XcodeGen, Rustup, `devssd`, and the repository `build-slot` helper. Stage the compiler from the XTool Mobile archive at commit `a75d464e0d5e80d47c9086bc243d527d5e0c2b9c`. Extract the dylib and save the license from the same commit. Prepare a-Shell at commit `deb8ab856bed3a4d26fc7461de40718b631582cb` and build its device slice or stage the checksum-pinned published artifacts. The framework preparation script rebuilds the pinned files, text and shell utilities from verified source archives, applies the local runtime fixes, and generates their bundled notices. Pass a download cache on the development drive to keep the build scratch files there. [XTool Mobile sources](https://github.com/hazerbvisor/xtool-ipadOS-port/tree/a75d464e0d5e80d47c9086bc243d527d5e0c2b9c) · [Pinned a-Shell port](https://github.com/holzschu/a-shell/tree/deb8ab856bed3a4d26fc7461de40718b631582cb/codex)

```sh
./prepare-engine.sh /path/to/libXToolCompilerEngine.dylib /path/to/LICENSE.md
(cd /path/to/a-shell && build-slot run --label 'GitKittie Build Codex device framework' -- \
  devssd scratch bash ci/native-frameworks.sh codex device)
./prepare-frameworks.sh /path/to/a-shell source /path/to/download-cache
./experiments/independent-sdk/prepare-bundled-resources.sh /path/to/extracted-swift-6.3.2-toolchain/usr
xcodegen generate --spec project.yml
build-slot run --pool test --label 'GitKittie Build device fixture' -- devssd xcodebuild \
  -project GitKittieBuild.xcodeproj -scheme GitKittieBuild \
  -configuration Debug -destination 'generic/platform=iOS' -jobs 1 \
  -derivedDataPath /path/to/build-output \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=YOUR_TEAM_ID build
```

Prepare the bundled compiler resources from the signed [Swift.org 6.3.2 toolchain](https://www.swift.org/install/macos/). The preparation scripts validate the Embedded Swift module checksum and compile our native runtime using the development Mac's Xcode. The generated resource directory contains the open Swift module, shims and license.

Install and start `GitKittieBuild.app` on a registered device. To launch the fixed sample build unattended, use `--build-sample`. Use `--check-device-code` for a redacted account-endpoint check that requests and discards a device code. The new bundle has its own account container and requires its own login.

The baseline project builds the local compiler and Codex runtime. Generate `project.signing.yml` after preparing the BariStore signing runtime and device tunnel to exercise personal provisioning. Generate `project.store.yml` for a separate build/export review candidate. The builder itself is signed and installed with Xcode development tools during internal testing.

The historical UIKit sample writes `Documents/Sample.app`, `Documents/Sample.ipa`, and diagnostics. The current SwiftUI project flow stores source files, notes, build history and install receipts per project. **Export Project Source** creates a ZIP of the sources and project documentation. [Codex proof evidence](docs/CodexDeviceProof.md) · [Compiler proof evidence](docs/CompilerDeviceProof.md)

## iPhone 14 Pro verification

On December 19, 2026, the iPhone 14 Pro completed the two-screen Acceptance Notebook workflow. Real Codex source changes were compiled, signed and installed on the phone using a Personal Team. After the owner-authorized iOS developer trust step, the installed app passed five runtime tests; a second build, profile renewal from the saved unsigned IPA, and a follow-up build from actual screenshot feedback all preserved the saved note. GitPont also saved two opted-in checkpoints and restored the earlier revision. On December 20, the bundled compiler and native runtime removed the SDK archive requirement for the independent notebook and checklist. Public distribution and clean customer setup remain outstanding. See [CompilerDeviceProof.md](docs/CompilerDeviceProof.md) for receipts.

Development build 4 also passed live conversational ideation, an appearance proposal, icon generation, image-feedback ticket generation, project isolation, review ZIP export and authenticated GitPont repository listing. A private-repository write test requires explicit opt-in. See the [device receipts](docs/CompilerDeviceProof.md) for details.
