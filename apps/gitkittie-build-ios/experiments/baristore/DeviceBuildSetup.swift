import SwiftUI
import UniformTypeIdentifiers

enum DeviceBuildAction: Identifiable {
    case buildAndRun
    case test
    case install(URL)

    var id: String {
        switch self {
        case .buildAndRun: "build-and-run"
        case .test: "run-tests"
        case .install(let ipa): ipa.path
        }
    }

    var needsSDK: Bool {
        switch self {
        case .buildAndRun, .test: return true
        case .install: return false
        }
    }
}

struct DeviceBuildSetup: View {
    private enum Step {
        case checking, sdk, appleAccount, pairing, finished
    }

    @Environment(\.dismiss) private var dismiss
    let needsSDK: Bool
    let sdkInstalled: Bool
    let busy: Bool
    let importSDK: (Result<URL, Error>) -> Void
    let onActivity: (Bool) -> Void
    let onReady: () -> Void
    let status: String

    @State private var step = Step.checking
    @State private var showsSDKImporter = false
    @State private var requestedImport = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if step == .pairing {
                    DevicePairingView(onActivity: onActivity, onPaired: finish)
                } else {
                    Form {
                        Group {
                            switch step {
                            case .checking, .finished:
                                if let error {
                                    Section {
                                        Text(error)
                                        Button("Check Again") { Task { await check() } }
                                    }
                                } else {
                                    ProgressView("Checking this iPhone…")
                                }
                            case .sdk:
                                Section {
                                    Button("Import Development SDK", systemImage: "square.and.arrow.down") {
                                        showsSDKImporter = true
                                    }
                                    .disabled(busy)
                                    if requestedImport {
                                        if busy { ProgressView("Importing development SDK…") }
                                        else { Text(status).foregroundStyle(.secondary) }
                                    }
                                } footer: {
                                    Text("Choose a compatible DevelopmentToolchain.zip from Files. The archive must contain iPhoneOS.sdk and SwiftResources. This SDK is required for local SwiftUI compilation.")
                                }
                            case .appleAccount:
                                AppleSigningSection(busy: busy, onActivity: onActivity) {
                                    Task { await check() }
                                }
                            case .pairing:
                                EmptyView()
                            }
                        }.themedRows()
                    }
                    .themedList()
                    .navigationTitle("Build & Run Setup")
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .fileImporter(isPresented: $showsSDKImporter, allowedContentTypes: [.zip]) { result in
            requestedImport = true
            importSDK(result)
        }
        .task { await check() }
        .onChange(of: busy) { _, working in
            if !working && step == .sdk && sdkInstalled {
                Task { await check() }
            }
        }
    }

    private func check() async {
        step = .checking
        error = nil
        if needsSDK && !sdkInstalled {
            step = .sdk
            return
        }
        do {
            guard let authorization = try signingAccountKeychain.load(),
                  let summary = try? JSONDecoder().decode(SigningAccountSummary.self, from: Data(authorization.utf8)) else {
                step = .appleAccount
                return
            }
            let directory = try signingDirectory()
            onActivity(true)
            defer { onActivity(false) }
            if summary.needsRefresh {
                let refreshed = await Task.detached {
                    SigningRuntimeProbe.refreshAuthorization(authorization, stateDirectory: directory)
                }.value
                guard (try? JSONDecoder().decode(SigningAccountSummary.self, from: Data(refreshed.utf8))) != nil else {
                    step = .appleAccount
                    return
                }
                try signingAccountKeychain.save(refreshed)
            }
            let result = await Task.detached {
                SigningRuntimeProbe.pairingStatus(stateDirectory: directory)
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case "paired": finish()
            case "unpaired": step = .pairing
            default: error = result
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func finish() {
        step = .finished
        onReady()
    }
}
