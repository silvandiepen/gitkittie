import AVFoundation
import GitKanbanKit
import NaturalLanguage
import SwiftUI
import UIKit

@MainActor enum BuildAwake {
    enum Reason: Hashable { case operation, conversation }
    private static var reasons: Set<Reason> = []
    static func set(_ reason: Reason, active: Bool) {
        if active { reasons.insert(reason) } else { reasons.remove(reason) }
        UIApplication.shared.isIdleTimerDisabled = !reasons.isEmpty
    }
}

struct IdeaConversationReply: Decodable {
    let reply: String
    let question: String
    let summary: String

    static let schema = """
        {"type":"object","properties":{"reply":{"type":"string"},"question":{"type":"string"},
        "summary":{"type":"string"}},"required":["reply","question","summary"],"additionalProperties":false}
        """
}

@MainActor @Observable
final class IdeaConversation: NSObject, AVSpeechSynthesizerDelegate {
    struct Message: Identifiable {
        let id = UUID()
        let text: String
        let isUser: Bool
    }

    var messages: [Message] = []
    var input = ""
    var summary = ""
    var voiceIdentifier = UserDefaults.standard.string(forKey: "build.idea.speakingVoice") ?? "" {
        didSet { UserDefaults.standard.set(voiceIdentifier, forKey: "build.idea.speakingVoice") }
    }
    var autoSend = UserDefaults.standard.object(forKey: "build.idea.autoSendSpeech") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoSend, forKey: "build.idea.autoSendSpeech")
            if autoSend { scheduleSpokenSend() }
            else { silence?.cancel(); silence = nil }
        }
    }
    var availableVoices: [AVSpeechSynthesisVoice] {
        let language = Locale.current.language.languageCode?.identifier
        return AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice) &&
                Locale(identifier: $0.language).language.languageCode?.identifier == language
        }.sorted {
            if $0.quality != $1.quality { return $0.quality.rawValue > $1.quality.rawValue }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    private(set) var listening = false
    private(set) var preparingMicrophone = false
    private(set) var finishingMicrophone = false
    var preparingSpeechModel: Bool { dictation.preparingModel }
    var advancedSpeech: Bool { dictation.supportsSpeechActivity }
    var microphoneName: String? { dictation.inputRouteName }
    private(set) var thinking = false
    private(set) var speaking = false
    private(set) var handsFree = false
    private(set) var error: String?
    private(set) var acceptedSummary: String?
    private let dictation = ConversationSpeechCapture()
    private let speaker = AVSpeechSynthesizer()
    private var silence: Task<Void, Never>?
    private var capture: Task<Void, Never>?
    private var activeCapture: UUID?
    private var recognitionRetries = 0
    private var speechActive = false
    private var pendingSpeech = false
    private var generation = UUID()
    private var activeUtterance: AVSpeechUtterance?
    private let request: (String, @escaping (IdeaConversationReply?) -> Void) -> Void
    private let requestError: () -> String?
    private let cancelRequest: () -> Void

    init(request: @escaping (String, @escaping (IdeaConversationReply?) -> Void) -> Void,
         requestError: @escaping () -> String?, cancelRequest: @escaping () -> Void) {
        self.request = request
        self.requestError = requestError
        self.cancelRequest = cancelRequest
        super.init()
        speaker.delegate = self
    }

    func start(initialIdea: String) {
        guard messages.isEmpty else { return }
        input = initialIdea
        if !initialIdea.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { send() }
    }

    func toggleHandsFree() {
        if handsFree { stopVoice(); return }
        handsFree = true
        recognitionRetries = 0
        BuildAwake.set(.conversation, active: true)
        error = nil
        if thinking { return }
        if let message = messages.last, !message.isUser { speak(message.text) }
        else { listen() }
    }

    func pauseForTyping() {
        if listening || preparingMicrophone || finishingMicrophone { stopCapture() }
        if speaking && handsFree {
            activeUtterance = nil
            speaker.stopSpeaking(at: .immediate)
            speaking = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func toggleMicrophone() {
        if speaking && handsFree { interruptAndListen(); return }
        if listening || preparingMicrophone {
            if handsFree { stopVoice() }
            else { stopCapture() }
        } else { listen() }
    }

    private func listen() {
        guard !thinking, !speaking, !listening else { return }
        error = nil
        listening = true
        preparingMicrophone = true
        let id = UUID()
        activeCapture = id
        let base = input
        capture = Task { [weak self] in
            guard let self else { return }
            await dictation.start(onUpdate: { [weak self] text in
                guard let self, self.listening, self.activeCapture == id else { return }
                let updated = DictationText.merged(base: base, transcript: text)
                let changed = updated != self.input
                self.input = updated
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.recognitionRetries = 0
                    self.pendingSpeech = true
                }
                if changed && !self.speechActive && !self.finishingMicrophone { self.scheduleSpokenSend() }
            }, onSpeechActivity: { [weak self] active in
                guard let self, self.activeCapture == id, self.speechActive != active else { return }
                self.speechActive = active
                if active { self.silence?.cancel(); self.silence = nil }
                else if !self.finishingMicrophone { self.scheduleSpokenSend() }
            })
            guard !Task.isCancelled, self.activeCapture == id, self.listening else { return }
            preparingMicrophone = false
            if pendingSpeech && !speechActive { scheduleSpokenSend() }
            if case .unavailable(let reason) = dictation.state {
                error = reason
                stopVoice()
                return
            }
            while dictation.isListening && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled, activeCapture == id, !finishingMicrophone else { return }
            listening = false
            speechActive = false
            if handsFree {
                if case .unavailable(let reason) = dictation.state {
                    error = reason
                    stopVoice()
                } else {
                    let delay: Duration
                    if case .retryable(let reason) = dictation.state {
                        recognitionRetries += 1
                        guard recognitionRetries <= 3 else {
                            error = reason
                            stopVoice()
                            return
                        }
                        delay = .seconds(recognitionRetries)
                    } else {
                        // Silent sessions complete normally and should reopen while hands-free is active.
                        recognitionRetries = 0
                        delay = .milliseconds(500)
                    }
                    silence?.cancel()
                    silence = nil
                    preparingMicrophone = true
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard !Task.isCancelled, handsFree, activeCapture == id else { return }
                    listen()
                }
            } else if case .retryable(let reason) = dictation.state {
                error = reason
            }
        }
    }

    private func scheduleSpokenSend() {
        guard handsFree, autoSend, pendingSpeech, !speechActive, !finishingMicrophone,
              !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let id = activeCapture else { return }
        silence?.cancel()
        silence = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, self.activeCapture == id, self.handsFree, !self.speechActive else { return }
            self.finishingMicrophone = true
            let finalized = await self.dictation.finish()
            guard !Task.isCancelled, self.activeCapture == id, self.handsFree else { return }
            self.finishingMicrophone = false
            if finalized { self.send() }
            else {
                self.error = "Could not finish the transcription. Review your words and tap Send."
                self.stopVoice()
            }
        }
    }

    func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !thinking, !speaking else { return }
        let command = text.lowercased().trimmingCharacters(in: .punctuationCharacters)
        if handsFree && ["finish idea", "use this idea"].contains(command) && !summary.isEmpty {
            acceptedSummary = summary
            stopVoice()
            return
        }
        if handsFree && ["stop listening", "stop conversation"].contains(command) {
            input = ""
            stopVoice()
            return
        }
        stopCapture()
        input = ""
        error = nil
        thinking = true
        messages.append(.init(text: text, isUser: true))
        let id = generation
        let context = messages.map { ($0.isUser ? "User: " : "Codex: ") + $0.text }.joined(separator: "\n\n")
        request(context) { [weak self] draft in
            guard let self, self.generation == id else { return }
            self.thinking = false
            guard let draft else {
                self.error = (self.requestError() ?? "Codex could not respond.") + " Your message is ready to retry."
                self.input = text
                self.messages.removeLast()
                self.stopVoice()
                return
            }
            self.summary = draft.summary
            let reply = [draft.reply, draft.question].filter { !$0.isEmpty }.joined(separator: "\n\n")
            self.messages.append(.init(text: reply, isUser: false))
            if self.handsFree { self.speak(reply) }
        }
    }

    func previewVoice() {
        guard !thinking, !speaking else { return }
        speak("Hi. Tell me about the app you want to make. We can work through the details together.")
    }

    func interruptAndListen() {
        guard handsFree, speaking else { return }
        activeUtterance = nil
        speaker.stopSpeaking(at: .immediate)
        speaking = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        listen()
    }

    private func speak(_ text: String) {
        stopCapture()
        do {
            let audio = AVAudioSession.sharedInstance()
            try audio.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            try audio.setActive(true)
            speaking = true
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(identifier: voiceIdentifier) ?? Self.naturalVoice(for: text)
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.93
            utterance.preUtteranceDelay = 0.15
            utterance.postUtteranceDelay = 0.15
            activeUtterance = utterance
            speaker.speak(utterance)
        } catch {
            self.error = "Could not play Codex’s reply. \(error.localizedDescription)"
            stopVoice()
        }
    }

    static func naturalVoice(for text: String) -> AVSpeechSynthesisVoice? {
        let language = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue ?? Locale.current.language.languageCode?.identifier
        let preferred = Locale.preferredLanguages.first ?? Locale.current.identifier
        let voices = AVSpeechSynthesisVoice.speechVoices().filter {
            !$0.voiceTraits.contains(.isNoveltyVoice) && !$0.voiceTraits.contains(.isPersonalVoice) &&
                Locale(identifier: $0.language).language.languageCode?.identifier == language
        }
        return voices.max { lhs, rhs in
            if lhs.quality != rhs.quality { return lhs.quality.rawValue < rhs.quality.rawValue }
            return lhs.language != preferred && rhs.language == preferred
        } ?? AVSpeechSynthesisVoice(language: language)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let identifier = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard activeUtterance.map(ObjectIdentifier.init) == identifier else { return }
            activeUtterance = nil
            speaking = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            if handsFree { listen() }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let identifier = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard activeUtterance.map(ObjectIdentifier.init) == identifier else { return }
            error = "The spoken reply was interrupted. Start hands-free conversation again to resume."
            stopVoice()
        }
    }

    private func stopCapture() {
        activeCapture = nil
        preparingMicrophone = false
        finishingMicrophone = false
        speechActive = false
        pendingSpeech = false
        listening = false
        capture?.cancel()
        capture = nil
        silence?.cancel()
        silence = nil
        dictation.stop()
    }

    func stopVoice() {
        handsFree = false
        BuildAwake.set(.conversation, active: false)
        stopCapture()
        activeUtterance = nil
        speaker.stopSpeaking(at: .immediate)
        speaking = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    var draftText: String {
        let pending = thinking ? messages.last(where: \.isUser)?.text ?? "" : input
        let trimmed = pending.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return summary }
        if summary.isEmpty { return trimmed }
        return summary + "\n\nPending idea details: " + trimmed
    }

    func close() {
        stopVoice()
        generation = UUID()
        if thinking { cancelRequest() }
        thinking = false
    }
}

struct IdeaConversationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var conversation: IdeaConversation
    @State private var accepted = false
    @State private var showVoiceSettings = false
    @FocusState private var inputFocused: Bool
    let initialIdea: String
    let requestError: () -> String?
    let saveDraft: (String) -> Void
    let accept: (String) -> Void

    init(initialIdea: String, request: @escaping (String, @escaping (IdeaConversationReply?) -> Void) -> Void,
         requestError: @escaping () -> String? = { nil }, cancelRequest: @escaping () -> Void = {},
         saveDraft: @escaping (String) -> Void = { _ in }, accept: @escaping (String) -> Void) {
        self.initialIdea = initialIdea
        self.requestError = requestError
        self.saveDraft = saveDraft
        self.accept = accept
        _conversation = State(initialValue: IdeaConversation(request: request, requestError: requestError, cancelRequest: cancelRequest))
    }

    private var voiceControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(conversation.handsFree ? "Stop Hands-Free Conversation" : "Start Hands-Free Conversation",
                       systemImage: conversation.handsFree ? "stop.circle.fill" : "waveform") {
                    inputFocused = false
                    conversation.toggleHandsFree()
                }
                .buttonStyle(.borderedProminent)
                Spacer(minLength: 0)
                if conversation.speaking && conversation.handsFree {
                    Button("Interrupt and Listen", systemImage: "mic.fill") { conversation.interruptAndListen() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                }
            }
            if conversation.thinking {
                ProgressView(requestError() ?? "Codex is thinking…")
                    .accessibilityIdentifier("build.idea.thinking")
            } else if conversation.speaking {
                Label("Codex is speaking", systemImage: "speaker.wave.2.fill")
                    .accessibilityIdentifier("build.idea.speaking")
            } else if conversation.preparingSpeechModel {
                ProgressView("Preparing on-device speech model…")
            } else if conversation.finishingMicrophone {
                ProgressView("Finishing your thought…")
            } else if conversation.preparingMicrophone {
                ProgressView("Preparing microphone…")
            } else if conversation.listening {
                HStack(spacing: 8) {
                    Label("Listening…", systemImage: "mic.fill").symbolEffect(.pulse)
                        .accessibilityIdentifier("build.idea.listening")
                        .accessibilityValue(conversation.advancedSpeech ? "On-device speech transcription" : "System dictation")
                    Spacer(minLength: 0)
                    if let name = conversation.microphoneName {
                        Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            } else if conversation.handsFree {
                Text("Microphone paused. Send your draft or tap Dictate.").font(.caption).foregroundStyle(.secondary)
            }
            if let error = conversation.error { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bar)
    }

    private var voiceSettings: some View {
        @Bindable var conversation = conversation
        return NavigationStack {
            Form {
                Section {
                    Toggle("Send after a pause", isOn: $conversation.autoSend)
                } footer: {
                    Text("Turn off automatic sending if you prefer to review your words first.")
                }
                Section {
                    Picker("Speaking voice", selection: $conversation.voiceIdentifier) {
                        Text("Automatic").tag("")
                        ForEach(conversation.availableVoices, id: \.identifier) { voice in
                            Text(voice.name + (voice.quality == .premium ? " (Premium)" : voice.quality == .enhanced ? " (Enhanced)" : ""))
                                .tag(voice.identifier)
                        }
                    }
                    Button(conversation.speaking ? "Stop Preview" : "Preview Voice", systemImage: "speaker.wave.2") {
                        if conversation.speaking { conversation.stopVoice() }
                        else { conversation.previewVoice() }
                    }
                    .disabled(conversation.thinking)
                } footer: {
                    if !conversation.availableVoices.contains(where: { $0.quality != .default }) {
                        Text("Download an enhanced or premium voice in Settings → Accessibility → Read & Speak → Voices.")
                    }
                }
            }
            .navigationTitle("Voice Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showVoiceSettings = false } } }
        }
    }

    var body: some View {
        @Bindable var conversation = conversation
        NavigationStack {
            ScrollViewReader { scroll in
                List {
                    Group {
                        Section("Conversation") {
                            ForEach(conversation.messages) { message in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(message.isUser ? "You" : "Codex").font(.caption.weight(.semibold)).foregroundStyle(Theme.accentText)
                                    Text(message.text).textSelection(.enabled)
                                }
                                .id(message.id)
                            }
                        }
                        if !conversation.summary.isEmpty {
                            Section("Your App Idea") {
                                Text(conversation.summary)
                                Button("Use This Idea", systemImage: "checkmark.circle.fill") {
                                    accepted = true
                                    conversation.stopVoice()
                                    accept(conversation.summary)
                                    dismiss()
                                }.disabled(conversation.thinking)
                            }
                        }
                    }.themedRows()
                }
                .themedList()
                .onChange(of: conversation.messages.count) { _, _ in
                    if let latest = conversation.messages.last {
                        scroll.scrollTo(latest.id, anchor: .bottom)
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) { voiceControls }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    TextField("Describe your idea", text: $conversation.input, axis: .vertical).lineLimit(1...4)
                        .accessibilityIdentifier("build.idea.conversation.input")
                        .focused($inputFocused)
                    Button { conversation.toggleMicrophone() } label: {
                        Image(systemName: conversation.listening ? "mic.fill" : "mic")
                    }.disabled(conversation.thinking || (conversation.speaking && !conversation.handsFree))
                        .accessibilityLabel(conversation.speaking ? "Interrupt and listen" : conversation.listening ? "Stop dictating" : "Dictate")
                    Button {
                        inputFocused = false
                        conversation.send()
                    } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                        .disabled(conversation.thinking || conversation.speaking || conversation.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel("Send")
                }.padding().background(Theme.bar)
            }
            .navigationTitle("Talk Through Your Idea")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Voice Settings", systemImage: "slider.horizontal.3") { showVoiceSettings = true }
                }
            }
            .sheet(isPresented: $showVoiceSettings) { voiceSettings }

        }
        .task { conversation.start(initialIdea: initialIdea) }
        .onChange(of: inputFocused) { _, focused in if focused { conversation.pauseForTyping() } }
        .onChange(of: scenePhase) { _, phase in if phase == .background { conversation.stopVoice() } }
        .onChange(of: conversation.draftText) { _, draft in
            if !accepted && !draft.isEmpty { saveDraft(draft) }
        }
        .onChange(of: conversation.acceptedSummary) { _, summary in
            if let summary { accepted = true; accept(summary); dismiss() }
        }
        .interactiveDismissDisabled(conversation.handsFree || conversation.thinking)
        .onDisappear {
            if !accepted && !conversation.draftText.isEmpty { saveDraft(conversation.draftText) }
            conversation.close()
        }
    }
}
