import GitKanbanKit
import SwiftUI

/// A mic button for a text field (GITKITTIE-140): tap to speak, tap again to stop. The words
/// are added after what the field already holds as they are recognised, so nothing typed is
/// lost. The system's own dictation (the keyboard's mic, Edit > Start Dictation) works in
/// the field too; this button makes speaking visible and says why it cannot run.
struct DictationButton: View {
    @Binding var text: String
    @State var dictation = SpeechDictation()
    @AppStorage(WritingTools.showDictation, store: WritingTools.settingsStore) private var showDictation = true
    /// What the field held when listening began; the transcript is added to it.
    @State private var base = ""
    var identifier = "dictationButton"

    var body: some View {
        if showDictation { control }
    }

    private var control: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Button {
                if dictation.isActive {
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
                Image(systemName: dictation.isListening ? "mic.fill" : "mic")
                    .symbolEffect(.pulse, isActive: dictation.isListening)
                    .foregroundStyle(dictation.isListening ? Color.red : Color.accentColor)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(dictation.isActive ? "Stop dictating" : "Dictate")
            .accessibilityIdentifier(identifier)
            .help(dictation.isListening ? "Stop dictating" : "Dictate with your voice")
            if case .unavailable(let reason) = dictation.state {
                Text(reason).font(.caption).foregroundStyle(.red).multilineTextAlignment(.trailing)
            }
        }
        .onDisappear { dictation.stop() }
    }
}
