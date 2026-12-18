import AVFoundation
import Foundation
import Speech
import SwiftUI

/// Speech to text for the message fields: one microphone, one recognizer, words appended live to the text it was
/// started on. Chat and the iOS compose sheet each own one. Recognition stays on the device when the recognizer can do
/// that; otherwise Apple's server ends a task after about a minute, so a segment is restarted before that and the words
/// so far are kept.
@MainActor
final class TerminalDictation: ObservableObject {
    /// True from the tap on the microphone until the user stops it (or something fails).
    @Published private(set) var isListening = false
    /// Why dictation could not start or had to stop, in words for the person.
    @Published private(set) var issue: String?

    /// A server-side task is cut off after about a minute; restart a little before that.
    private static let serverSegment: Duration = .seconds(50)
    /// An error sooner than this after a segment began is a real failure, not the recognizer ending a quiet segment.
    private static let quickFailure: TimeInterval = 2

    private let engine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var restartTimer: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var finishTimer: Task<Void, Never>?

    private var target: Binding<String>?
    /// The field's text before the first word, plus the space that separates it from the dictation.
    private var prefix = ""
    private var original = ""
    /// Words of finished segments, and of the segment in progress.
    private var accumulated = ""
    private var partial = ""
    private var segmentStarted = Date()
    /// Bumped whenever a task is replaced or cancelled, so late callbacks from the old one are ignored.
    private var generation = 0
    /// Stopped by the person, waiting for the recognizer's last words.
    private var finishing = false

    /// Tap on the microphone: start listening into `text`, or stop if already listening.
    func toggle(into text: Binding<String>) {
        if isListening { stop() } else { start(into: text) }
    }

    /// Stop listening and let the recognizer deliver its last words into the field.
    func stop() {
        guard isListening else { return }
        startTask?.cancel()
        startTask = nil
        isListening = false
        guard task != nil else { cancel(); return }
        finishing = true
        restartTimer?.cancel()
        stopEngine()
        request?.endAudio()
        finishTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
    }

    /// Stop at once and release the microphone and the audio session: when sending, or when the view goes away.
    func cancel() {
        startTask?.cancel()
        startTask = nil
        generation += 1
        restartTimer?.cancel()
        restartTimer = nil
        finishTimer?.cancel()
        finishTimer = nil
        stopEngine()
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        recognizer = nil
        target = nil
        finishing = false
        isListening = false
        accumulated = ""
        partial = ""
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    // MARK: Starting

    private func start(into text: Binding<String>) {
        cancel()
        issue = nil
        isListening = true
        target = text
        original = text.wrappedValue
        prefix = original.isEmpty || original.last?.isWhitespace == true ? original : original + " "
        startTask = Task { [weak self] in
            guard let self else { return }
            if let problem = await Self.authorize() {
                guard !Task.isCancelled else { return }
                self.fail(problem)
                return
            }
            guard !Task.isCancelled else { return }
            do {
                try self.begin()
            } catch {
                self.fail("Dictation couldn’t start: \(error.localizedDescription)")
            }
        }
    }

    /// Ask for speech and microphone access. Nil when both are granted, otherwise what to tell the person.
    private static func authorize() async -> String? {
        let speech = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        switch speech {
        case .authorized: break
        case .denied, .restricted:
            return "Speech recognition is off for Terminal. Allow it in Settings to dictate."
        default:
            return "Speech recognition isn’t available."
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            return "The microphone is off for Terminal. Allow it in Settings to dictate."
        }
        return nil
    }

    private func begin() throws {
        guard let recognizer = SFSpeechRecognizer(locale: .current), recognizer.isAvailable else {
            throw DictationError.recognizerUnavailable
        }
        self.recognizer = recognizer
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        #endif
        try startSegment()
        engine.prepare()
        try engine.start()
    }

    /// Open a recognition task and feed it from the microphone.
    private func startSegment() throws {
        guard let recognizer else { throw DictationError.recognizerUnavailable }
        let onDevice = recognizer.supportsOnDeviceRecognition
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = onDevice

        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationError.noMicrophone }
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(feeding: request))

        self.request = request
        partial = ""
        segmentStarted = Date()
        task = recognizer.recognitionTask(with: request, resultHandler: Self.handler(for: self, generation: generation))

        restartTimer?.cancel()
        restartTimer = nil
        if !onDevice {
            restartTimer = Task { [weak self] in
                try? await Task.sleep(for: Self.serverSegment)
                guard !Task.isCancelled else { return }
                self?.restartSegment()
            }
        }
    }

    /// Keep what was heard and carry on in a fresh task, without closing the microphone.
    private func restartSegment() {
        guard isListening, !finishing else { return }
        commitPartial()
        generation += 1
        request?.endAudio()
        task?.cancel()
        do {
            try startSegment()
        } catch {
            fail("Dictation stopped: \(error.localizedDescription)")
        }
    }

    // MARK: Results

    private func receive(text: String?, isFinal: Bool, failure: String?, generation: Int) {
        guard generation == self.generation, target != nil else { return }
        if let text {
            // After a pause the recognizer starts its transcription over with only the new sentence, without
            // ending the task. Keep what was said before instead of letting the new sentence replace it.
            if Self.isRestart(from: partial, to: text) { commitPartial() }
            partial = text
            compose()
        }
        guard isFinal || failure != nil else { return }
        if finishing {
            cancel()
        } else if let failure, Date().timeIntervalSince(segmentStarted) < Self.quickFailure {
            fail("Dictation stopped: \(failure)")
        } else {
            restartSegment()
        }
    }

    /// Whether `next` begins a new transcription rather than revising `previous`. A revision keeps roughly the
    /// same length and opening; a restart is much shorter, or shorter with a different first word.
    nonisolated static func isRestart(from previous: String, to next: String) -> Bool {
        let old = previous.trimmingCharacters(in: .whitespaces).lowercased()
        let new = next.trimmingCharacters(in: .whitespaces).lowercased()
        guard !old.isEmpty, !new.isEmpty, new.count < old.count else { return false }
        if new.count * 2 < old.count { return true }
        let firstWord = { (text: String) in text.split(separator: " ").first.map(String.init) ?? "" }
        return firstWord(old) != firstWord(new)
    }

    private func commitPartial() {
        guard !partial.isEmpty else { return }
        accumulated = [accumulated, partial].filter { !$0.isEmpty }.joined(separator: " ")
        partial = ""
    }

    private func compose() {
        let spoken = [accumulated, partial].filter { !$0.isEmpty }.joined(separator: " ")
        target?.wrappedValue = spoken.isEmpty ? original : prefix + spoken
    }

    private func fail(_ message: String) {
        cancel()
        issue = message
    }

    private func stopEngine() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }

    // MARK: Callbacks off the main actor

    // Built outside the actor-isolated methods: both closures run on a system queue, and a closure made inside a
    // main-actor method would be bound to the main actor.

    private nonisolated static func tap(feeding request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { buffer, _ in request.append(buffer) }
    }

    private nonisolated static func handler(
        for model: TerminalDictation, generation: Int
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error?.localizedDescription
            Task { @MainActor in
                model.receive(text: text, isFinal: isFinal, failure: failure, generation: generation)
            }
        }
    }

    private enum DictationError: LocalizedError {
        case recognizerUnavailable
        case noMicrophone

        var errorDescription: String? {
            switch self {
            case .recognizerUnavailable: "Speech recognition isn’t available for this language right now."
            case .noMicrophone: "No microphone is available."
            }
        }
    }
}

/// The microphone control. `round` matches the chat send button; otherwise a bordered button with a label.
struct DictationButton: View {
    @ObservedObject var dictation: TerminalDictation
    @Binding var text: String
    var round = true

    @State private var pulse = false

    var body: some View {
        Button { dictation.toggle(into: $text) } label: {
            if round {
                Image(systemName: dictation.isListening ? "stop.fill" : "mic.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(dictation.isListening ? Color.white : Color.white.opacity(0.75))
                    .frame(width: 30, height: 30)
                    .background(dictation.isListening ? Color.red : Color.white.opacity(0.12), in: Circle())
                    .opacity(dictation.isListening && pulse ? 0.55 : 1)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            } else {
                Label(dictation.isListening ? "Stop" : "Dictate",
                      systemImage: dictation.isListening ? "stop.fill" : "mic.fill")
                    .foregroundStyle(dictation.isListening ? Color.red : Color.accentColor)
                    .opacity(dictation.isListening && pulse ? 0.55 : 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(dictation.isListening ? "Stop dictation" : "Dictate")
        .accessibilityIdentifier("terminal-dictation")
        .onChange(of: dictation.isListening) { _, listening in
            if listening {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { pulse = true }
            } else {
                withAnimation(.default) { pulse = false }
            }
        }
    }
}
