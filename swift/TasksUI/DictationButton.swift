import GitKanbanKit
import SwiftUI

/// A mic button for a text field (GITKITTIE-140): tap to speak, tap again to stop. The words
/// are added after what the field already holds as they are recognised, so nothing typed is
/// lost. The system's own dictation (the keyboard's mic, Edit > Start Dictation) works in
/// the field too; this button makes speaking visible and says why it cannot run.
struct DictationButton: View {
    @Binding var text: String
    @State private var dictation: SpeechDictation
    /// What the field held when listening began; the transcript is added to it.
    @State private var base = ""
    var identifier = "dictationButton"
    let title: String?

    init(text: Binding<String>, identifier: String = "dictationButton", appName: String = "Tasks", title: String? = nil) {
        _text = text
        self.identifier = identifier
        self.title = title
        _dictation = State(initialValue: SpeechDictation(appName: appName))
    }

    private var microphone: some View {
        Image(systemName: dictation.isListening ? "mic.fill" : "mic")
            .symbolEffect(.pulse, isActive: dictation.isListening)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button {
                if dictation.isListening {
                    dictation.stop()
                } else {
                    base = text
                    Task {
                        await dictation.start { spoken in
                            text = DictationText.merged(base: base, transcript: spoken)
                        }
                    }
                }
            } label: {
                Group {
                    if let title {
                        Label { Text(dictation.isListening ? "Stop Dictating" : title) } icon: { microphone }
                    } else { microphone }
                }
                .foregroundStyle(dictation.isListening ? Color.red : Color.accentColor)
                .frame(minWidth: 32, minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dictation.isListening ? "Stop dictating" : (title ?? "Dictate"))
            .accessibilityIdentifier(identifier)
            .help(dictation.isListening ? "Stop dictating" : "Dictate with your voice")
            if case .unavailable(let reason) = dictation.state {
                Text(reason).font(.caption).foregroundStyle(.red).multilineTextAlignment(.trailing)
            }
        }
        .onDisappear { dictation.stop() }
    }
}
