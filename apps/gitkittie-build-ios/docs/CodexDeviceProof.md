# Native Codex device proof

GKTERM-059 uses this development-only app to verify that the Codex CLI, terminal UI and commands run inside an iPhone process. It uses a different bundle ID and container from Terminal. The sample resides in `Library/Application Support/Sample`. The only account used in a real conversation should be a disposable test account that the operator authorizes through OpenAI's device flow.

## Build and install

This page records the original Native Codex Proof. See [GitKittie Build](../README.md) for the standalone app setup.

Use Xcode with the iOS 26.2 SDK or newer, XcodeGen, Rustup, `devssd`, and the repository build queue (`build-slot`, or `~/Projects/Agents/tools/build-slot`). Choose a scratch directory on DevSSD for the upstream checkout and build products. The device must be running iOS 26.2 or newer and have Developer Mode enabled and a provisioning profile for the proof bundle ID.

```sh
ASHELL_CHECKOUT=/path/to/scratch/ashell
PROOF_DIR="$PWD"  # Run from NativeCodexProof.
git init "$ASHELL_CHECKOUT"
git -C "$ASHELL_CHECKOUT" remote add origin https://github.com/holzschu/a-shell.git
git -C "$ASHELL_CHECKOUT" fetch --depth 1 origin deb8ab856bed3a4d26fc7461de40718b631582cb
git -C "$ASHELL_CHECKOUT" checkout --detach FETCH_HEAD
rustup toolchain install 1.96.1 --profile minimal --target aarch64-apple-ios
(cd "$ASHELL_CHECKOUT" && build-slot run --label 'GKTERM-059 Codex device framework' -- \
  devssd scratch bash ci/native-frameworks.sh codex device)
"$PROOF_DIR/prepare-frameworks.sh" "$ASHELL_CHECKOUT"
xcodegen generate
build-slot run --pool test --label 'GKTERM-059 single-core proof fixture' -- devssd xcodebuild \
  -project NativeCodexProof.xcodeproj -scheme NativeCodexProof \
  -configuration Debug -destination 'generic/platform=iOS' -jobs 1 \
  -derivedDataPath /path/to/scratch/ProofBuild \
  CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=YOUR_TEAM_ID build
```

For a faster smoke build, `./prepare-frameworks.sh "$ASHELL_CHECKOUT" ci /path/to/scratch/downloads` stages immutable upstream CI artifacts. The Codex slice is from a-Shell CI commit `48c9c400a0924e1fb67d5b8cef19cf91cb921d2f`, with the same Codex subtree `a8e8ebe1f93f4608b3df145dd23cecf53f5fd8f3` and link dependency pin as the source build above. The tested CI path pairs it with the `2c560334ecca` ios_system runtime pinned by a-Shell for its own app. The source path builds the pinned `f187d27373865977db4705b38d3a35eec13415ec` ios_system link dependency and uses that runtime directly. [Codex CI build](https://github.com/holzschu/a-shell/actions/runs/47842142521)

The producer builds a device framework from pinned archives and patches. SwiftTerm is pinned to 1.20.0 in XcodeGen. The staging script verifies the Dash artifact pinned by a-Shell and prints SHA-256 values for the three device binaries. The proof bundles and signs these arm64 device slices at build time. An XCFramework's Simulator slices are unnecessary for this physical-device target. The app downloads no executable code during the proof. [a-Shell Codex port](https://github.com/holzschu/a-shell/tree/deb8ab856bed3a4d26fc7461de40718b631582cb/codex) · [Dash build provenance](https://github.com/demrom/dash_iOS/actions/runs/39978088018/attempts/1)

The project implementation flow uses six distinct Dash frameworks, because ios_system rotates among them on successive shell launches. It also embeds the pinned files, shell, text, awk, and ripgrep frameworks and registers their available commands. The generated bundle `bin` index lets Dash discover those commands on PATH before ios_system dispatches them to the signed native frameworks. Use `scripts/device-smoke.py --only=--check-shell-runtime` to verify eight successive shell calls. Use `--only=--verify-codex-workspace` with an existing on-device Codex sign-in to verify the authenticated tool call and workspace edit.

On December 18, 2026, both checks passed on the iPhone 14 Pro with the complete command index. The test read, searched, listed, and copied real files through eight successive Dash calls. The authenticated Codex turn completed a workspace edit and shell command in 14.87 seconds.

On the iPhone 18 Pro, a longer project shell write left the Swift source empty. Build with Codex now reads the project documents directly and applies structured Codex source output using an atomic directory replacement. The `--check-source-generation` smoke check passed on December 18, 2026: the phone recovered a deliberately empty starter, generated SwiftUI source from a disposable two-screen note-app brief, and compiled it into an IPA. This check covered source generation and compilation.

```sh
PROOF_APP=/path/to/scratch/ProofBuild/Build/Products/Debug-iphoneos/NativeCodexProof.app
PROOF_ID=app.hakobs.gitkittie.native-codex-proof
DEVICE_ID=YOUR_DEVICE_ID
codesign --verify --deep --strict "$PROOF_APP"
shasum -a 256 "$PROOF_APP/NativeCodexProof" "$PROOF_APP"/Frameworks/{codex.framework/codex,dash.framework/dash,ios_system.framework/ios_system}
build-slot run --pool "device-$DEVICE_ID" --label 'GKTERM-059 install proof' -- \
  xcrun devicectl device install app --device "$DEVICE_ID" "$PROOF_APP"
build-slot run --pool "device-$DEVICE_ID" --label 'GKTERM-059 run signed smoke test' -- \
  xcrun devicectl device process launch --terminate-existing --device "$DEVICE_ID" "$PROOF_ID" --smoke
```

The smoke test checks that `codex --version` exits successfully, then verifies a new marker written by bundled Dash in the sample directory. Read **Run CLI Smoke Test** from the app's Actions menu to repeat it. The automated receipt lives at `Documents/smoke-result.txt` in the proof app container and can be retrieved with `xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier "$PROOF_ID" --device "$DEVICE_ID" --source Documents/smoke-result.txt --destination /path/to/scratch/smoke-result.txt`.

## Interactive acceptance

1. In **Actions**, choose **Sign In With Device Code** and authorize the displayed code with the test account. If the flow is disabled, enable device code login in the account security settings or ask the test workspace admin. Use **Copy Code** and **Open ChatGPT Sign-In** in the panel. The copied code stays on this device and expires after 15 minutes. [OpenAI device-code authentication](https://learn.chatgpt.com/docs/auth#preferred-device-code-authentication-beta) Keep the one-time code and any credentials out of screenshots and logs. A missing, unreadable or invalid CA bundle produces a sign-in error above the terminal.
2. Choose **Start Codex**, accept trust for the disposable workspace, and focus the terminal. Ask Codex to read `sample.txt`, change `before` to `after` while preserving the newline, and run `printf 'NATIVE-CODEX-TOOL\n'` as a command. Review tool approvals and confirm that the terminal displays command output and a model response.
3. Rotate the device or show and hide the keyboard while the TUI is active. Check that the input and viewport remain usable. Send Ctrl-C during a turn, exit via `/exit`, and use **Verify Sample Edit**. Repeat the smoke test after exit.
4. Return to Actions and choose **Sign Out** when the test ends. Record version, hardware, OS, signed app size, memory, elapsed time, actions, and redacted results in the task.

## Boundaries

Codex performs inference via OpenAI. The prompt, relevant file snippets and tool results used as context may leave the device. CLI execution and the sample filesystem are local. The upstream iOS port only supports the iOS app sandbox, so the proof explicitly selects that mode with separate on-request approvals. The disposable container is the isolation boundary for this proof. A shipping integration requires a verified workspace tool boundary, credential storage, and explicit handling of suspension, recovery and cancellation.

The bridge uses the port's virtual TTY and ios_system command threads, with one active invocation and real bundled Dash. A second native session, background operation, Linux process semantics, iOS document grants and Git provider operations are outside the proof. [Port runtime contract](https://github.com/holzschu/a-shell/blob/deb8ab856bed3a4d26fc7461de40718b631582cb/codex/README.md)

## Device evidence — 2026-12-16

The CI-slice build installed and ran on an **iPhone 14 Pro with iOS 27.3** using Xcode 26.2 (17C52) and a development profile. `codesign --verify --deep --strict` passed. The signed Debug `.app` occupied 78,188 KiB. The device wrote the following receipt to its own app container:

```text
Bundled Codex version and Dash write passed. Duration 0.056385208 seconds. Peak RSS 59932672 bytes.
```

The elapsed time covers the version command, Dash launch, and the marker check. Peak RSS covers the whole app process through the smoke test. These are smoke-test measurements, with interactive and model-turn measurements still pending.

| Capability | Result |
| --- | --- |
| Signed app installs and launches on arm64 | Passed on the iPhone 14 Pro. The bundle contains the signed Codex, Dash and ios_system device frameworks. |
| Native Codex command entry | `codex --version` completed with status 0. The signed framework identifies Codex 0.160.0. |
| Bundled shell command and local filesystem | Dash ran `printf`, redirected its output to the sample workspace and exited with status 0. Swift read the file and verified the fresh per-run marker. After copying the sample folder from the phone, `git rev-parse --is-inside-work-tree` returned `true` and `git symbolic-ref --short HEAD` returned `main`. |
| Real authenticated prompt, tool call and agent edit | Pending authorization of a disposable account on the phone. |
| Interactive viewport resize, keyboard input and cancellation | Pending device verification. |
| Source rebuild | The pinned script verified both source archives and applied the port patches. Rust 1.96.1 resolved `codex-ios-embedded` 0.160.0 as a static library. The source build completed through `build-slot` and produced a checksum-verified device archive. The signed smoke test used the checksum-verified upstream CI slice. |

Signed binary SHA-256 values for the tested build:

| Binary | SHA-256 |
| --- | --- |
| App executable | `e0b34debd711faeb9cf6d494d03005d7ebccec42631ab56d9b30b8171fe0a501` |
| App Debug dylib | `6809a85ef1e4084879d39f748d784a89b2f0aa82b5c24976da686c09567b13db` |
| Codex | `f4d8dc094f2b8bfe105215b6416a0d477753990191a4d3146dd98e8722ae8cdf` |
| Dash | `d44438397b1552e9c29f92554ff5a53aa33ff691e2046c387a265f4b6e0b6e87` |
| ios_system | `c2abccd20170e8a7406f3c354ad332893b6b290fe5722b80cf594a91c30a01ca` |

**Integration decision pending the authenticated proof.** Start any backend design with a single in-process invocation. The measured app starts the Rust CLI and a shell without a network host, and the port owns file descriptors and working-directory state at process scope. A tmux port would bring a different process and terminal model to qualify, while iOS would still govern suspension and termination. Production requires independent verification of workspace confinement, approvals and recovery before enabling local sessions.

### Device-code connection retest

The first interactive sign-in attempt reported that the CA certificate file could not be read. The proof had set `SSL_CERT_FILE` in the ios_system command environment. Codex's HTTP client reads the process environment, where ios_system had set a default path in Documents. The proof now checks the bundled PEM and sets the process path before starting Codex. TLS verification remains enabled.

A rebuilt and development-signed proof on the same iPhone ran with `--check-device-code`. It received a code from OpenAI, cancelled the test login, and wrote the result to `Documents/device-code-result.txt`. The check records only the outcome. The app executable SHA-256 is `5b837e4170c7ed3015230338865925e20c7d0d81fbffae3f928f5517231d4552` and the Debug dylib SHA-256 is `73b6e9402bd803ea32a76be94b2cf4505e656cf8245b3b14cf017fe7050504bb`. Completing sign-in and the authenticated workspace test remains pending.

The sign-in panel retest used the same `--check-device-code` launch argument. The device receipt confirmed that Codex returned a code and the trusted sign-in URL. The parser also passed local checks for one-byte output chunks, a lookalike sign-in host, and a CA error split across reads. The unattended check cancels sign-in before presenting a live code. Copy and browser handoff are exercised during the manual account test.

### Authenticated workspace check

After signing in, use **Actions → Verify Signed-In Codex**, or launch the installed proof with `--verify-codex-workspace`. The check gives the signed-in Codex CLI a fresh disposable text file in the sample Git workspace and requires a real shell command to return a unique marker. It separately verifies a completed model turn, the changed file and a successful command event containing that marker. A response that only repeats the marker fails the command check. The original `sample.txt` is preserved, and Codex is run in ephemeral mode. The summary appears above the terminal and in `Documents/codex-workspace-result.txt`. The receipt contains outcomes and elapsed time, with account data and command output kept out of the receipt.
