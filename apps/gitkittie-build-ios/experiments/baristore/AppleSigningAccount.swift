import GitKittieKit
import SwiftUI

private struct AppleSigningChallenge: Decodable, Sendable {
    struct Choice: Decodable, Identifiable, Sendable {
        let id: String
        let name: String
    }

    let message: String
    let options: [Choice]
    let code: Bool
}

private final class SigningReply: @unchecked Sendable {
    private let condition = NSCondition()
    private var answer: String?
    private var finished = false

    func send(_ value: String?) {
        condition.lock()
        defer { condition.unlock() }
        guard !finished else { return }
        finished = true
        answer = value
        condition.signal()
    }

    func wait() -> String? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(180)
        while !finished {
            guard condition.wait(until: deadline) else {
                finished = true
                return nil
            }
        }
        return answer
    }
}

struct SigningAccountSummary: Decodable {
    let team: String
    let teamID: String?
    let personal: Bool
    let hasNonPersonalTeam: Bool?
    let session: Session?
    struct Session: Decodable {
        let expiryMilliseconds: Double
    }

    var needsRefresh: Bool {
        guard let session else { return true }
        return session.expiryMilliseconds <= Date().timeIntervalSince1970 * 1000 + 60_000
    }
}

let signingAccountKeychain = KeychainService(
    service: "app.hakobs.gitkittie.build", account: "apple-development-session"
)

struct AppleSigningSection: View {
    @State private var showsSignIn = false
    @State private var account: SigningAccountSummary?
    @State private var connectionStatus: String?
    @State private var asksDisconnect = false
    let busy: Bool
    let onActivity: (Bool) -> Void
    var onSignedIn: (() -> Void)? = nil

    var body: some View {
        Section("Apple Account for Signing") {
            if let account {
                LabeledContent("Development team", value: account.team)
                Label(account.personal ? "Personal Team connected" : "Developer team connected", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Theme.accentText)
                if account.personal {
                    Text("Apple personal development profiles expire after 7 days and allow up to three installed apps per device. Use Renew Development Profile in your project before it expires.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Continue with Connected Apple Account", systemImage: "apple.logo") {
                    Task { await refresh() }
                }.disabled(busy)
                if onSignedIn == nil {
                    Button("Disconnect Apple Account", role: .destructive) { asksDisconnect = true }
                        .disabled(busy)
                        .alert("Disconnect Apple Account?", isPresented: $asksDisconnect) {
                            Button("Disconnect", role: .destructive) { disconnect() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("The saved developer session will be removed. Your local projects, signing keys and installed test apps will remain available. Connect your account again before signing a new build or renewing a profile.")
                        }
                }
            }
            Button(account == nil ? "Connect Apple Account" : "Reconnect or Change Account",
                   systemImage: "person.crop.circle.badge.checkmark") { showsSignIn = true }
                .disabled(busy)
            if let connectionStatus { Text(connectionStatus).font(.footnote).foregroundStyle(.secondary) }
            if onSignedIn == nil {
                NavigationLink("Pair This iPhone") {
                    DevicePairingView(onActivity: onActivity)
                }
                .disabled(busy)
            }
        }
        .sheet(isPresented: $showsSignIn, onDismiss: {
            if account != nil { onSignedIn?() }
        }) {
            SigningAccountSheet(account: $account, onActivity: onActivity)
        }
        .onAppear {
            if let stored = try? signingAccountKeychain.load(),
               let summary = try? JSONDecoder().decode(SigningAccountSummary.self, from: Data(stored.utf8)) {
                account = summary
            }
        }
        if onSignedIn == nil {
            AppleReleaseAccess(personalTeam: account.map { summary in
                summary.personal && summary.hasNonPersonalTeam != true
            })
        }
    }

    private func disconnect() {
        guard !busy else { return }
        do {
            try signingAccountKeychain.delete()
            account = nil
            connectionStatus = "Apple Account disconnected."
        } catch { connectionStatus = error.localizedDescription }
    }

    private func refresh() async {
        connectionStatus = nil
        onActivity(true)
        defer { onActivity(false) }
        do {
            guard let authorization = try signingAccountKeychain.load() else { showsSignIn = true; return }
            let directory = try signingDirectory()
            let result = await Task.detached {
                SigningRuntimeProbe.refreshAuthorization(authorization, stateDirectory: directory)
            }.value
            guard let summary = try? JSONDecoder().decode(SigningAccountSummary.self, from: Data(result.utf8)) else {
                connectionStatus = result.hasPrefix("{") ? "Apple returned an invalid developer session." : result
                showsSignIn = true
                return
            }
            try signingAccountKeychain.save(result)
            account = summary
            connectionStatus = "Apple developer connection verified."
            onSignedIn?()
        } catch { connectionStatus = error.localizedDescription }
    }
}

func signingDirectory() throws -> URL {
    let files = FileManager.default
    let base = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                             appropriateFor: nil, create: true)
    var directory = base.appending(path: "PersonalSigning", directoryHint: .isDirectory)
    try files.createDirectory(at: directory, withIntermediateDirectories: true,
                              attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    var resources = URLResourceValues()
    resources.isExcludedFromBackup = true
    try directory.setResourceValues(resources)
    return directory
}

private struct SigningAccountSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var account: SigningAccountSummary?
    let onActivity: (Bool) -> Void
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var working = false
    @State private var challenge: AppleSigningChallenge?
    @State private var reply: SigningReply?
    @State private var status: String?

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    if let challenge {
                        Section {
                            Text(challenge.message)
                            if challenge.code {
                                TextField("Six-digit code", text: $code)
                                    .keyboardType(.numberPad)
                                    .textContentType(.oneTimeCode)
                                Button("Verify Code") { respond(code) }
                                    .disabled(code.count != 6 || !code.utf8.allSatisfy { (48...57).contains($0) })
                            }
                            ForEach(challenge.options) { option in
                                Button(option.name) { respond(option.id) }
                            }
                        }
                    } else if working {
                        ProgressView("Contacting Apple")
                    } else {
                        Text("Connect your Apple Account once for development signing. GitKittie Build keeps the developer session on this iPhone, and iOS can autofill saved credentials.")
                            .font(.footnote).foregroundStyle(.secondary)
                        TextField("Apple Account email", text: $email)
                            .keyboardType(.emailAddress).textContentType(.username)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("Apple Account password", text: $password).textContentType(.password)
                        Button("Sign In for Development") { signIn() }
                            .disabled(email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)
                    }
                    if let status { Text(status).foregroundStyle(.secondary) }
                }.themedRows()
            }
            .themedList()
            .navigationTitle("Apple Account")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(working ? "Cancel" : "Done") {
                        if !working { dismiss() }
                        else if reply != nil { respond(nil) }
                    }
                    .disabled(working && reply == nil)
                }
            }
        }
        .interactiveDismissDisabled(working)
    }

    private func respond(_ answer: String?) {
        reply?.send(answer)
        reply = nil
        challenge = nil
        code = ""
    }

    private func signIn() {
        let directory: URL
        do {
            directory = try signingDirectory()
        } catch {
            status = error.localizedDescription
            return
        }
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = password
        password = ""
        status = nil
        working = true
        onActivity(true)
        Task {
            let result = await Task.detached {
                SigningRuntimeProbe.signIn(email: address, password: secret, stateDirectory: directory) { value in
                    guard let request = try? JSONDecoder().decode(AppleSigningChallenge.self, from: Data(value.utf8)) else {
                        return nil
                    }
                    let pending = SigningReply()
                    DispatchQueue.main.async {
                        challenge = request
                        reply = pending
                    }
                    return pending.wait()
                }
            }.value
            working = false
            onActivity(false)
            reply = nil
            challenge = nil
            code = ""
            guard let summary = try? JSONDecoder().decode(SigningAccountSummary.self, from: Data(result.utf8)) else {
                status = result.isEmpty ? "Apple sign-in was cancelled." : result.hasPrefix("{") ? "Apple returned an invalid developer session." : result
                return
            }
            do {
                try signingAccountKeychain.save(result)
                account = summary
                status = summary.personal ? "Connected to your Personal Team." : "Connected to \(summary.team)."
                dismiss()
            } catch {
                status = error.localizedDescription
            }
        }
    }
}
