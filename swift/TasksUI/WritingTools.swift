import GitKanbanKit
import GitKittieKit
import SwiftUI

struct WritingTools: View {
    static let showDictation = "tasks.writingTools.showDictation"
    static let showEnhance = "tasks.writingTools.showEnhance"
    static var settingsStore: UserDefaults? {
        #if os(iOS)
        UserDefaults(suiteName: GitKanbanSharedStorage.appGroup)
        #else
        nil
        #endif
    }

    @Environment(AppModel.self) private var model: AppModel?
    @AppStorage(WritingTools.showDictation, store: WritingTools.settingsStore) private var showsDictation = true
    @AppStorage(WritingTools.showEnhance, store: WritingTools.settingsStore) private var showsEnhance = true
    @State private var dictation = SpeechDictation()
    @State private var enhancementTask: Task<Void, Never>?
    @State private var enhancement: (original: String, revised: String)?
    @State private var error: String?
    @Binding var text: String
    var identifier = "writing"
    var allowsDictation = true
    var context: WritingEnhancementContext = .general
    var onFinish: () -> Void = {}

    var body: some View {
        if (allowsDictation && showsDictation) || (showsEnhance && model != nil) {
            VStack(alignment: .trailing, spacing: 4) {
                HStack(alignment: .top, spacing: 10) {
                    if allowsDictation {
                        DictationButton(text: $text, dictation: dictation, identifier: "\(identifier)Dictate")
                            .disabled(enhancementTask != nil)
                    }
                    if showsEnhance, let model {
                        Button { enhance(using: model) } label: {
                            if enhancementTask == nil {
                                Label("Enhance", systemImage: "wand.and.stars")
                            } else {
                                ProgressView().controlSize(.small).accessibilityLabel("Enhancing text")
                            }
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: 32)
                        .disabled(enhancementTask != nil || dictation.isActive ||
                                  text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("\(identifier)Enhance")
                        .help("Improve this draft with AI")

                        if let enhancement, text == enhancement.revised {
                            Button("Undo", systemImage: "arrow.uturn.backward") {
                                text = enhancement.original
                                self.enhancement = nil
                                onFinish()
                            }
                            .buttonStyle(.borderless)
                            .labelStyle(.iconOnly)
                            .frame(minHeight: 32)
                            .disabled(enhancementTask != nil || dictation.isActive)
                            .accessibilityLabel("Undo enhancement")
                        }
                    }
                }
                if showsEnhance, let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            .onChange(of: dictation.isListening) { wasListening, listening in
                if wasListening, !listening, !dictation.transcript.isEmpty { onFinish() }
            }
            .onDisappear { enhancementTask?.cancel() }
        }
    }

    private func enhance(using model: AppModel) {
        let original = text
        error = nil
        enhancementTask = Task {
            defer { enhancementTask = nil }
            do {
                let revised = try await model.enhanceWriting(original, context: context)
                guard !Task.isCancelled, text == original, !dictation.isActive else { return }
                guard revised != original else { return }
                enhancement = (original, revised)
                text = revised
                onFinish()
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }
}

struct WritingToolsSettings: View {
    @AppStorage(WritingTools.showDictation, store: WritingTools.settingsStore) private var showsDictation = true
    @AppStorage(WritingTools.showEnhance, store: WritingTools.settingsStore) private var showsEnhance = true

    var body: some View {
        Section("Writing Tools") {
            Toggle("Show Dictate buttons", isOn: $showsDictation)
            Toggle("Show Enhance buttons", isOn: $showsEnhance)
        }
    }
}
