import SwiftUI

enum TerminalHostColor: String, CaseIterable, Identifiable {
    case cyan, blue, violet, pink, orange, green, slate

    var id: String { rawValue }
    var color: Color {
        switch self {
        case .cyan: Color(red: 0.30, green: 0.82, blue: 0.96)
        case .blue: Color(red: 0.43, green: 0.66, blue: 1)
        case .violet: Color(red: 0.72, green: 0.56, blue: 1)
        case .pink: Color(red: 0.96, green: 0.52, blue: 0.78)
        case .orange: Color(red: 1, green: 0.69, blue: 0.35)
        case .green: Color(red: 0.50, green: 0.86, blue: 0.53)
        case .slate: Color(red: 0.70, green: 0.75, blue: 0.85)
        }
    }
}

enum TerminalHostIcon: String, CaseIterable, Identifiable {
    case desktop = "desktopcomputer"
    case laptop = "laptopcomputer"
    case server = "server.rack"
    case mini = "macmini"
    case storage = "externaldrive"
    case terminal = "terminal"

    var id: String { rawValue }
}

extension TerminalHost {
    var displayIcon: String { appearance?.icon ?? TerminalHostIcon.desktop.rawValue }
    var displayColor: Color {
        TerminalHostColor(rawValue: appearance?.color ?? "")?.color ?? TerminalHostColor.cyan.color
    }
}

struct TerminalHostAppearanceView: View {
    @Environment(\.dismiss) private var dismiss
    let host: TerminalHost
    let save: (TerminalHostAppearance) async throws -> Void
    @State private var title: String
    @State private var saving = false
    @State private var issue: String?
    @State private var color: TerminalHostColor
    @State private var icon: TerminalHostIcon

    init(host: TerminalHost, save: @escaping (TerminalHostAppearance) async throws -> Void) {
        self.host = host
        self.save = save
        _title = State(initialValue: host.appearance?.title ?? "")
        _color = State(initialValue: TerminalHostColor(rawValue: host.appearance?.color ?? "") ?? .cyan)
        _icon = State(initialValue: TerminalHostIcon(rawValue: host.appearance?.icon ?? "") ?? .desktop)
    }

    var body: some View {
        #if os(macOS)
        TerminalPanel(title: "Host Appearance") {
            form.scrollContentBackground(.hidden)
        } actions: {
            Button("Cancel") { dismiss() }.disabled(saving).keyboardShortcut(.cancelAction)
            Button("Save", action: finish).disabled(saving).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .frame(width: 460, height: 420)
        #else
        NavigationStack {
            form.mobileTerminalForm().navigationTitle("Host Appearance").toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: finish).disabled(saving) }
            }
        }
        #endif
    }

    private var form: some View {
        Form {
            Section {
                TextField("Display name", text: $title, prompt: Text(host.name))
                    .accessibilityIdentifier("terminal-host-display-name")
            }
            if let issue { Text(issue).foregroundStyle(.orange) }
            Section("Color") {
                HStack(spacing: 8) {
                    ForEach(TerminalHostColor.allCases) { choice in
                        Button {
                            color = choice
                        } label: {
                            Image(systemName: color == choice ? "checkmark.circle.fill" : "circle.fill")
                                .font(.title2)
                                .foregroundStyle(choice.color)
                                .frame(minWidth: 31, minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(choice.rawValue.capitalized)
                        .accessibilityAddTraits(color == choice ? .isSelected : [])
                    }
                }
            }
            Section("Icon") {
                HStack(spacing: 8) {
                    ForEach(TerminalHostIcon.allCases) { choice in
                        Button {
                            icon = choice
                        } label: {
                            Image(systemName: choice.rawValue)
                                .font(.title3)
                                .foregroundStyle(icon == choice ? color.color : .secondary)
                                .frame(minWidth: 36, minHeight: 38)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(choice.id == TerminalHostIcon.mini.id ? "Mac mini" : String(describing: choice).capitalized)
                        .accessibilityAddTraits(icon == choice ? .isSelected : [])
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func finish() {
        guard !saving else { return }
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let appearance = TerminalHostAppearance(title: value.isEmpty ? nil : value, color: color.rawValue, icon: icon.rawValue)
        saving = true
        issue = nil
        Task {
            defer { saving = false }
            do {
                try await save(appearance)
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}

struct DeviceStatsView: View {
    @Environment(\.dismiss) private var dismiss
    let host: TerminalHost
    let stats: TerminalDeviceStats?
    let lastSeen: Date?
    let edit: (() -> Void)?

    var body: some View {
        #if os(macOS)
        TerminalPanel(title: "Device Stats") {
            summary
        } actions: {
            if let edit { Button("Edit Appearance", systemImage: "paintpalette", action: edit) }
            Button("Done") { dismiss() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .frame(width: 430, height: 440)
        #else
        NavigationStack {
            summary.mobileTerminalForm().navigationTitle("Device Stats").toolbar {
                if let edit { ToolbarItem { Button("Edit Appearance", systemImage: "paintpalette", action: edit) } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .background(MobileTerminalTheme.background)
        }
        #endif
    }

    private var summary: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: host.displayIcon)
                        .font(.title2)
                        .foregroundStyle(host.displayColor)
                        .frame(width: 42, height: 42)
                        .background(host.displayColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(host.name).font(.headline)
                        if let stats {
                            let uptime = Duration.seconds(stats.uptime_seconds).formatted(
                                .units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
                            Text("\(stats.platform) · Up \(uptime)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let stats {
                    versions(stats)
                    HStack(spacing: 12) {
                        Text("CPU load").foregroundStyle(.secondary)
                        Text(stats.load_one_minute, format: .number.precision(.fractionLength(2))).monospacedDigit()
                        if let count = stats.logical_cpus {
                            Text("\(count) logical CPUs").foregroundStyle(.secondary)
                        }
                    }
                    .font(.callout)
                    capacity("Memory", total: stats.memory_bytes, available: stats.memory_available_bytes)
                    if let total = stats.disk_bytes, let free = stats.disk_available_bytes {
                        capacity("Disk", total: total, available: free)
                    } else {
                        LabeledContent("Disk", value: "Unavailable").font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Label("Device stats are unavailable.", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
                if let lastSeen {
                    Text("Updated \(lastSeen.formatted(.relative(presentation: .named)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 460, alignment: .leading)
            .padding(22)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private func versions(_ stats: TerminalDeviceStats) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let reported = stats.terminal_host {
                LabeledContent("Terminal host", value: reported.description)
            } else {
                LabeledContent("Terminal host", value: "No version reported")
                Text(TerminalHostVersion.olderHostHint).font(.caption).foregroundStyle(.orange)
            }
            LabeledContent("This app", value: TerminalHostVersion.thisApp)
        }
        .font(.callout)
        .textSelection(.enabled)
    }

    private func capacity(_ label: String, total: Int64, available: Int64) -> some View {
        let used = max(0, total - available)
        let usedFraction = total > 0 ? min(1, Double(used) / Double(total)) : 0
        let free = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
        let size = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
        return ProgressView(value: usedFraction) {
            LabeledContent(label, value: "\(free) free of \(size)")
                .font(.callout)
                .monospacedDigit()
        }
        .tint(usedFraction > 0.9 ? .orange : host.displayColor)
        .accessibilityValue("\(free) free of \(size)")
    }
}
