#if os(macOS)
import AppKit
import Foundation
import Observation
import SwiftUI

@MainActor
final class TerminalMacAppDelegate: NSObject, NSApplicationDelegate {
    let serverMode = MacServerMode()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await serverMode.restore() }
    }

    func applicationWillTerminate(_ notification: Notification) { serverMode.stopOnQuit() }
}

struct MacServerProfile: Decodable, Equatable {
    let name: String
    let address: String
    let token: String
    let lan_name: String?
    let lan_url: URL?
    let certificate_sha256: String?
}

struct MacPairingRequest: Decodable, Equatable {
    let receipt: String
    let device: String
    let verification: String
}

struct MacPairedDevice: Decodable, Identifiable {
    let id: String
    let name: String
    let control: Bool
    let sessionAccess: MacPairedSessionAccess
}

enum MacPairedSessionAccess: String, Decodable, CaseIterable {
    case input, close, restart

    var title: String {
        switch self {
        case .input: "Standard"
        case .close: "Can Close"
        case .restart: "Can Close and Restart"
        }
    }
}

@MainActor
@Observable final class MacServerMode: NSObject, NetServiceDelegate {
    private(set) var enabled = false
    private(set) var busy = false
    private(set) var problem: String?
    private(set) var profile: MacServerProfile?
    private(set) var advertisedName: String?
    private(set) var discoveryProblem: String?
    private(set) var remoteAddress: URL?
    private(set) var pairedDevices: [MacPairedDevice] = []
    private(set) var devicesBusy = false
    private(set) var devicesProblem: String?
    private(set) var incomingRequest: MacPairingRequest?
    private var advertisement: NetService?
    private var process: Process?
    private var pairingMonitor: Task<Void, Never>?

    private static let enabledKey = "terminal.serverModeEnabled"
    private static let storage = URL.applicationSupportDirectory
        .appending(path: "GitKittieTerminal/Server", directoryHint: .isDirectory)

    var available: Bool { Self.executable != nil }

    private static var executable: URL? {
        guard let url = Bundle.main.url(forResource: "terminal-host", withExtension: nil, subdirectory: "HostRuntime"),
              FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    func restore() async {
        guard available else { return }
        await change(enabled: UserDefaults.standard.bool(forKey: Self.enabledKey))
    }

    func change(enabled requested: Bool) async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }

        do {
            let data = try await Self.run("prepare", network: requested)
            let updated = try JSONDecoder().decode(MacServerProfile.self, from: data)
            try await stop()
            let service = try Self.command("serve", network: requested)
            let log = Self.storage.appending(path: "host.log")
            _ = FileManager.default.createFile(atPath: log.path, contents: nil,
                                               attributes: [.posixPermissions: 0o600])
            let writer = try FileHandle(forWritingTo: log)
            defer { try? writer.close() }
            service.standardError = writer
            service.standardOutput = writer
            try service.run()
            process = service
            service.terminationHandler = { [weak self] stopped in
                Task { @MainActor [weak self] in
                    guard let self, self.process === stopped else { return }
                    self.stopAdvertising()
                    self.stopPairingMonitor()
                    self.process = nil
                    self.enabled = false
                    self.problem = self.startFailure()
                }
            }
            try await waitForLocalHost(updated, service: service)
            profile = updated
            enabled = requested
            UserDefaults.standard.set(requested, forKey: Self.enabledKey)
            if let name = updated.lan_name, let url = updated.lan_url, let port = url.port {
                advertise(name: name, url: url, port: port, fingerprint: updated.certificate_sha256)
                startPairingMonitor(updated)
            }
            await refreshRemoteAddress()
        } catch {
            problem = error.localizedDescription
        }
    }

    func refreshRemoteAddress() async {
        remoteAddress = enabled ? await Self.tailscaleAddress() : nil
    }

    private static func tailscaleAddress() async -> URL? {
        await Task.detached(priority: .utility) {
            let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale",
                              "/usr/local/bin/tailscale"]
            guard let executable = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
            let command = Process()
            let output = Pipe()
            command.executableURL = URL(fileURLWithPath: executable)
            command.arguments = ["serve", "status", "--json"]
            command.standardOutput = output
            command.standardError = FileHandle.nullDevice
            do { try command.run() } catch { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            command.waitUntilExit()
            struct ServeStatus: Decodable {
                struct Site: Decodable {
                    struct Handler: Decodable {
                        let Proxy: String?
                    }
                    let Handlers: [String: Handler]
                }
                let Web: [String: Site]?
            }
            guard command.terminationStatus == 0,
                  let status = try? JSONDecoder().decode(ServeStatus.self, from: data),
                  let host = status.Web?.first(where: { $0.value.Handlers["/"]?.Proxy == "http://127.0.0.1:47845" })?.key
            else { return nil }
            return URL(string: "https://\(host)")
        }.value
    }

    func createInvite(for device: String, remote: Bool = false) async -> String? {
        guard enabled, !busy else { return nil }
        busy = true
        problem = nil
        defer { busy = false }

        do {
            let name = device.trimmingCharacters(in: .whitespacesAndNewlines)
            var arguments = name.isEmpty ? [] : ["--device", name]
            if remote, let remoteAddress { arguments += ["--invite-url", remoteAddress.absoluteString] }
            let data = try await Self.run("invite", arguments: arguments)
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    func decide(_ approval: MacPairingRequest, accept: Bool) async {
        guard !busy, let profile, let local = try? TerminalHost(name: profile.name, address: profile.address) else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do {
            var request = authorizedRequest(local.endpoint("pair-approval").appendingPathComponent(approval.receipt),
                                            profile: profile)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["accept": accept])
            let _: TerminalHTTP.PairingStatus = try await TerminalHTTP.fetch(request, on: local)
            if incomingRequest == approval { incomingRequest = nil }
            if accept { await updatePairedDevices() }
        } catch { problem = error.localizedDescription }
    }

    private func authorizedRequest(_ url: URL, profile: MacServerProfile) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(profile.token)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func startPairingMonitor(_ profile: MacServerProfile) {
        struct Reply: Decodable { let approval: MacPairingRequest? }
        guard let local = try? TerminalHost(name: profile.name, address: profile.address) else { return }
        let request = authorizedRequest(local.endpoint("pair-approval"), profile: profile)
        pairingMonitor = Task { [weak self] in
            while !Task.isCancelled {
                if let reply: Reply = try? await TerminalHTTP.fetch(request, on: local),
                   let self, !Task.isCancelled, !self.busy, reply.approval != self.incomingRequest {
                    self.incomingRequest = reply.approval
                    if reply.approval != nil { NSApp.requestUserAttention(.informationalRequest) }
                }
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
            }
        }
    }

    private func stopPairingMonitor() {
        pairingMonitor?.cancel()
        pairingMonitor = nil
        incomingRequest = nil
    }

    func updatePairedDevices(revoking device: MacPairedDevice? = nil) async {
        await managePairedDevices(device == nil ? "devices" : "revoke", device: device)
    }

    func setSessionAccess(_ access: MacPairedSessionAccess, for device: MacPairedDevice) async {
        await managePairedDevices("session-access", device: device, arguments: ["--access", access.rawValue])
    }

    private func managePairedDevices(_ operation: String, device: MacPairedDevice?, arguments: [String] = []) async {
        guard available, !devicesBusy else { return }
        devicesBusy = true
        devicesProblem = nil
        defer { devicesBusy = false }

        do {
            let deviceArguments = device.map { ["--device-id", $0.id] } ?? []
            let data = try await Self.run(operation, arguments: deviceArguments + arguments)
            pairedDevices = try JSONDecoder().decode([MacPairedDevice].self, from: data)
        } catch {
            devicesProblem = error.localizedDescription
        }
    }

    func stopOnQuit() {
        stopAdvertising()
        stopPairingMonitor()
        if let process, process.isRunning { process.terminate() }
    }

    private func stop() async throws {
        stopAdvertising()
        stopPairingMonitor()
        guard let previous = process else { return }
        process = nil
        enabled = false
        if previous.isRunning { previous.terminate() }
        for _ in 0..<60 {
            if !previous.isRunning { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        process = previous
        throw TerminalHostError.detail("The previous Terminal service is still stopping.")
    }

    private func advertise(name: String, url: URL, port: Int, fingerprint: String?) {
        let service = NetService(domain: "local.", type: NearbyTerminalHost.serviceType + ".",
                                 name: name, port: Int32(port))
        var fields = [
            "protocol": Data("1".utf8), "url": Data(url.absoluteString.utf8)
        ]
        if let fingerprint { fields["pairing"] = Data(fingerprint.utf8) }
        let record = NetService.data(fromTXTRecord: fields)
        service.delegate = self
        advertisement = service
        service.publish()
        if !service.setTXTRecord(record) {
            stopAdvertising()
            discoveryProblem = "Couldn’t publish the Terminal address to Nearby."
        }
    }

    private func stopAdvertising() {
        advertisement?.stop()
        advertisement = nil
        advertisedName = nil
        discoveryProblem = nil
    }

    nonisolated func netServiceDidPublish(_ sender: NetService) {
        MainActor.assumeIsolated {
            guard sender === advertisement else { return }
            advertisedName = sender.name
        }
    }

    nonisolated func netService(_ sender: NetService, didNotPublish error: [String: NSNumber]) {
        MainActor.assumeIsolated {
            guard sender === advertisement else { return }
            stopAdvertising()
            discoveryProblem = "Nearby discovery is unavailable. Check Local Network access in System Settings."
        }
    }

    private func waitForLocalHost(_ profile: MacServerProfile, service: Process) async throws {
        let host = try TerminalHost(name: profile.name, address: profile.address)
        var request = URLRequest(url: host.endpoint("sessions"))
        request.timeoutInterval = 1
        request.setValue("Bearer \(profile.token)", forHTTPHeaderField: "Authorization")
        let deadline = ContinuousClock.now + .seconds(25)
        while ContinuousClock.now < deadline {
            guard service.isRunning else { throw TerminalHostError.detail(startFailure()) }
            if let _: TerminalInventory = try? await TerminalHTTP.fetch(request, on: host) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await stop()
        throw TerminalHostError.detail("The local Terminal service didn’t respond.")
    }

    private func startFailure() -> String {
        let log = Self.storage.appending(path: "host.log")
        let lastLine = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").last
        return lastLine.map { "Terminal service stopped. \($0)" } ?? "The Terminal service stopped."
    }

    private static func command(_ operation: String, network: Bool, arguments: [String] = []) throws -> Process {
        guard let executable else { throw TerminalHostError.detail("This build is missing the Mac Terminal host helper.") }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--state", storage.path] + (network ? ["--network"] : []) +
            arguments + [operation]
        return process
    }

    private static func run(_ operation: String, network: Bool = false, arguments: [String] = []) async throws -> Data {
        let process = try command(operation, network: network, arguments: arguments)
        return try await Task.detached {
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let details = errors.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: details, as: UTF8.self).split(separator: "\n").last.map(String.init)
                throw TerminalHostError.detail(message ?? "Could not run the Terminal host helper.")
            }
            return data
        }.value
    }
}

struct MacServerModeView: View {
    var server: MacServerMode
    @Environment(\.dismiss) private var dismiss
    @State private var device = ""
    @State private var copied = false
    @State private var invite: String?
    @State private var revoking: MacPairedDevice?

    var body: some View {
        TerminalSheet(title: "Server Mode") {
            Form {
                Toggle("Server Mode", isOn: Binding(get: { server.enabled }, set: { requested in
                    copied = false
                    invite = nil
                    Task { await server.change(enabled: requested) }
                }))
                .accessibilityIdentifier("terminal-server-mode-toggle")
                .disabled(server.busy || !server.available)
                if server.enabled {
                    if let name = server.advertisedName {
                        LabeledContent("Visible on your network as", value: name)
                    }
                    if let request = server.incomingRequest {
                        Section("Pairing Request") {
                            Label("\(request.device) wants access to this Mac", systemImage: "iphone.and.arrow.right.inward")
                            Text("Confirm this ID matches the one on the requesting device.")
                                .font(.callout).foregroundStyle(.secondary)
                            Text(request.verification).font(.body.monospaced().weight(.semibold))
                            HStack {
                                Button("Decline") { Task { await server.decide(request, accept: false) } }
                                Button("Accept") { Task { await server.decide(request, accept: true) } }
                                    .buttonStyle(.borderedProminent)
                            }
                            .disabled(server.busy)
                        }
                    }
                    TextField("Device name (optional)", text: $device)
                    Button(invite == nil ? "Show Pairing Code" : "Generate New Code", systemImage: "qrcode") {
                        makeInvite(remote: server.incomingRequest == nil && server.remoteAddress != nil)
                    }
                    .accessibilityIdentifier("terminal-server-show-code")
                    .disabled(server.busy)
                    if server.remoteAddress != nil {
                        Label("Remote access over Tailscale", systemImage: "globe")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let invite {
                        VStack(spacing: 10) {
                            TerminalPairingQR(payload: invite)
                            Text("Scan in GitKittie Terminal. The code expires in 10 minutes.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button(copied ? "Copied" : "Copy Pairing Invite") {
                                NSPasteboard.general.clearContents()
                                copied = NSPasteboard.general.setString(invite, forType: .string)
                            }
                            .accessibilityIdentifier("terminal-server-copy-invite")
                        }
                        .frame(maxWidth: .infinity)
                        .task(id: invite) {
                            do { try await Task.sleep(for: .seconds(600)) }
                            catch { return }
                            self.invite = nil
                        }
                    }
                }
                if server.busy { ProgressView() }
                if let problem = server.problem { Text(problem).foregroundStyle(.orange) }
                if let problem = server.discoveryProblem { Text(problem).foregroundStyle(.orange) }
                if !server.available { Text("This build is missing the Mac Terminal host helper.").foregroundStyle(.secondary) }
                if server.available {
                    pairedDevices
                }
            }
            .formStyle(.grouped)
        } secondary: {
        } primary: {
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .task {
            await server.refreshRemoteAddress()
            await server.updatePairedDevices()
        }
        .confirmationDialog("Remove access?", isPresented: Binding(
            get: { revoking != nil },
            set: { if !$0 { revoking = nil } }
        ), presenting: revoking) { device in
            Button("Remove Access", role: .destructive) {
                revoking = nil
                Task { await server.updatePairedDevices(revoking: device) }
            }
        } message: { device in
            Text("\(device.name) will disconnect and need a new invite to connect again.")
        }
        .frame(width: 460, height: invite == nil ? 400 : 600)
    }

    private func makeInvite(remote: Bool) {
        Task {
            invite = await server.createInvite(for: device, remote: remote)
            copied = false
        }
    }

    private var pairedDevices: some View {
        Section {
            ForEach(server.pairedDevices) { device in
                LabeledContent {
                    HStack(spacing: 12) {
                        if device.control {
                            Picker("Session Access", selection: Binding(
                                get: { device.sessionAccess },
                                set: { access in
                                    Task { await server.setSessionAccess(access, for: device) }
                                }
                            )) {
                                ForEach(MacPairedSessionAccess.allCases, id: \.self) { access in
                                    Text(access.title).tag(access)
                                }
                            }
                            .labelsHidden()
                            .accessibilityLabel("Session access for \(device.name)")
                        }
                        Button("Remove Access", systemImage: "trash", role: .destructive) { revoking = device }
                            .labelStyle(.iconOnly)
                            .accessibilityLabel("Remove access for \(device.name)")
                            .help("Remove Access")
                    }
                    .disabled(server.devicesBusy)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                        Text(device.control ? "Can control and start sessions" : "View only")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let problem = server.devicesProblem {
                Text(problem).foregroundStyle(.orange)
            } else if server.pairedDevices.isEmpty {
                if server.devicesBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Text("No paired devices").foregroundStyle(.secondary)
                }
            }
        } header: {
            HStack {
                Text("Paired Devices")
                Spacer()
                Button("Refresh Paired Devices", systemImage: "arrow.clockwise") {
                    Task { await server.updatePairedDevices() }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Refresh after pairing a device")
                .disabled(server.devicesBusy)
            }
        }
    }
}
#endif
