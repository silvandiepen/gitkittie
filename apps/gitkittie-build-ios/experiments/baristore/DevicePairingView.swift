import SwiftUI
import UIKit
import UserNotifications

struct DevicePairingView: View {
    private struct PairingEvent: Decodable {
        let kind: String
    }

    private struct CodeEvent: Decodable {
        let value: [StringOrNumber]

        enum StringOrNumber: Decodable {
            case text(String), number(Int)

            init(from decoder: Decoder) throws {
                let value = try decoder.singleValueContainer()
                if let string = try? value.decode(String.self) {
                    self = .text(string)
                } else {
                    self = .number(try value.decode(Int.self))
                }
            }
        }
    }

    let onActivity: (Bool) -> Void
    var onPaired: (() -> Void)? = nil
    private enum Stage: Int { case permissions, discovery, code, paired }
    @State private var stage = Stage.permissions
    @State private var waiting = false
    @State private var paired = false
    @State private var code: String?
    @State private var message: String?
    @State private var showsAppSettings = false
    @State private var cancellation: PairingCancellation?

    var body: some View {
        Form {
            Group {
                Section("Before You Start") {
                    Label("Connect this iPhone to Wi-Fi.", systemImage: "wifi")
                    Label("Allow Local Network and Notifications when iOS asks.", systemImage: "checkmark.shield")
                    if showsAppSettings, let settings = URL(string: UIApplication.openSettingsURLString) {
                        Link("Open GitKittie Build Settings", destination: settings)
                    }
                }
                Section("Pairing Checklist") {
                    pairingStep("Start pairing in GitKittie Build", stage: .permissions)
                    pairingStep("Open the Settings app", stage: .discovery)
                    pairingStep("Tap Privacy & Security, then Developer Mode", stage: .discovery)
                    pairingStep("Under Other Devices, tap Pair with GitKittie Build", stage: .discovery)
                    pairingStep("Enter the code from the GitKittie Build notification", stage: .code)
                    pairingStep("Return to GitKittie Build", stage: .paired)
                    if waiting && stage == .discovery {
                        Text("Open Settings now. Keep this pairing attempt running while you switch apps.")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.accentText)
                    }
                    if let code {
                        LabeledContent("Pairing code", value: code).monospacedDigit()
                        Button("Copy Pairing Code", systemImage: "doc.on.doc") {
                            UIPasteboard.general.setItems([["public.utf8-plain-text": code]],
                                                          options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)])
                        }
                    }
                }
                Section {
                    if let message { Text(message).foregroundStyle(.secondary) }
                    if waiting {
                        ProgressView("Pairing in progress")
                        Button("Cancel Pairing", role: .cancel) { cancellation?.cancel() }
                    } else {
                        Button(paired ? "Check Pairing" : "Start Pairing", systemImage: "iphone") { start() }
                    }
                }
            }.themedRows()
        }
        .themedList()
        .navigationTitle("Pair This iPhone")
        .onDisappear { cancellation?.cancel() }
    }

    private func pairingStep(_ title: String, stage step: Stage) -> some View {
        HStack(spacing: 10) {
            let complete = stage.rawValue > step.rawValue || paired
            let active = waiting && stage == step
            Image(systemName: complete ? "checkmark.circle.fill" : active ? "circle.inset.filled" : "circle")
                .foregroundStyle(complete || active ? Theme.accentText : Color.secondary)
                .accessibilityHidden(true)
            Text(title).fontWeight(active ? .semibold : .regular)
        }.accessibilityLabel(title + (paired || stage.rawValue > step.rawValue ? ", complete" : waiting && stage == step ? ", current step" : ", pending"))
    }

    private func start() {
        guard !waiting else { return }
        paired = false
        stage = .permissions
        showsAppSettings = false
        let cancellation = PairingCancellation()
        self.cancellation = cancellation
        waiting = true
        onActivity(true)
        message = "Checking the local device connection…"
        Task {
            defer {
                waiting = false
                onActivity(false)
                self.cancellation = nil
                code = nil
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [cancellation.id])
                if paired { onPaired?() }
            }
            do {
                let folder = try signingDirectory()
                let pairedNow = await Task.detached {
                    SigningRuntimeProbe.pairingStatus(stateDirectory: folder) == "paired"
                }.value
                if pairedNow {
                    paired = true
                    stage = .paired
                    message = "This iPhone has a saved development pairing."
                    return
                }
                message = "Stay in GitKittie Build and allow Local Network access if asked."
                try await PairingLocalNetwork().waitForAccess { cancellation.isCancelled }
                if cancellation.isCancelled { throw CancellationError() }
                let notificationCenter = UNUserNotificationCenter.current()
                let allowed = try await notificationCenter.requestAuthorization(options: [.alert])
                if cancellation.isCancelled { throw CancellationError() }
                guard allowed else {
                    showsAppSettings = true
                    message = "Enable GitKittie Build notifications in Settings to see the pairing code while Settings is open."
                    return
                }
                let background = UIApplication.shared.beginBackgroundTask(withName: "Pair this iPhone") {
                    cancellation.expireBackgroundTime()
                }
                let discoveryDeadline = Task {
                    do {
                        try await Task.sleep(for: .seconds(60))
                        cancellation.expireDiscovery()
                    } catch is CancellationError {
                        return
                    } catch {
                        cancellation.cancel()
                    }
                }
                defer {
                    discoveryDeadline.cancel()
                    if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
                }
                let result = await Task.detached { [weak cancellation] in
                    SigningRuntimeProbe.pairDevice(stateDirectory: folder) { json in
                        guard let cancellation else { return "cancel" }
                        let data = Data(json.utf8)
                        guard let event = try? JSONDecoder().decode(PairingEvent.self, from: data) else { return nil }
                        if event.kind == "cancellation" { return cancellation.isCancelled ? "cancel" : nil }
                        if event.kind == "waiting" {
                            DispatchQueue.main.async { self.stage = .discovery; self.message = "Open Developer Mode in Settings now and look under Other Devices." }
                        }
                        if event.kind == "code", let code = (try? JSONDecoder().decode(CodeEvent.self, from: data))?.value.first,
                           case .text(let value) = code {
                            cancellation.foundDevice()
                            let content = UNMutableNotificationContent()
                            content.title = "Developer pairing"
                            content.body = "Enter \(value) in Settings."
                            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: cancellation.id,
                                                                                       content: content, trigger: nil))
                            DispatchQueue.main.async { self.stage = .code; self.code = value; self.message = "Enter the pairing code in Settings." }
                        }
                        if event.kind == "wrong" {
                            DispatchQueue.main.async { self.message = "Settings did not accept the code. Try pairing again." }
                        }
                        return nil
                    }
                }.value
                paired = result == "paired"
                if paired { stage = .paired }
                message = paired ? "This iPhone has a saved development pairing." : cancellation.expirationMessage ?? result
            } catch is CancellationError {
                message = "Pairing cancelled."
            } catch {
                showsAppSettings = error is PairingLocalNetwork.AccessError
                message = error.localizedDescription
            }
        }
    }
}

private final class PairingCancellation: @unchecked Sendable {
    let id = UUID().uuidString
    private let lock = NSLock()
    private var cancelled = false
    private var receivedCode = false
    private var reason: String?

    var isCancelled: Bool { lock.withLock { cancelled } }
    var expirationMessage: String? { lock.withLock { reason } }

    func foundDevice() { lock.withLock { receivedCode = true } }

    func expireDiscovery() {
        lock.withLock {
            guard !receivedCode, !cancelled else { return }
            cancelled = true
            reason = "Settings didn’t find GitKittie Build. Check that Wi-Fi and Local Network access for GitKittie Build are on, then try pairing again."
        }
    }

    func expireBackgroundTime() {
        lock.withLock {
            guard !cancelled else { return }
            cancelled = true
            reason = "iOS paused the pairing attempt while Settings was open. Return here and start pairing again."
        }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }
}
