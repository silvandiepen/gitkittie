import AVFoundation
import Foundation
import Observation
import Speech

/// How dictated words join the text already in a field.
public enum DictationText {
    /// `base` with `transcript` after it: a space between them on the same line, nothing
    /// added when either is empty. The base is what the field held when dictation began,
    /// so the transcript (which the recogniser keeps revising) always replaces itself.
    public static func merged(base: String, transcript: String) -> String {
        let spoken = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return base }
        if base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return spoken }
        let separator = base.last?.isWhitespace == true ? "" : " "
        return base + separator + spoken
    }
}

/// Dictation by the Speech framework (GITKITTIE-140), for the mic button next to a text
/// field. The system's own dictation (the keyboard's mic on iPhone, Edit > Start
/// Dictation on the Mac) works in every field without this; the button is there so
/// speaking is visible where tasks are made. Recognition is on the device when the
/// language supports it, so what is said does not leave the phone.
@MainActor @Observable
public final class SpeechDictation {
    public enum State: Equatable, Sendable {
        case idle
        case listening
        /// A temporary recognition interruption during a hands-free conversation.
        case retryable(String)
        /// Why dictation cannot run (permission refused, language not supported).
        case unavailable(String)
    }

    public private(set) var state: State = .idle
    /// Everything recognised since `start`, revised as the recogniser hears more.
    public private(set) var transcript = ""

    public var isListening: Bool { state == .listening }

    private let recognizer: SFSpeechRecognizer?
    private let appName: String
    private let conversational: Bool
    private var generation = UUID()
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    public init(locale: Locale = .current, appName: String = "Tasks", conversational: Bool = false) {
        recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer()
        self.appName = appName
        self.conversational = conversational
    }

    /// Ask for the two permissions if needed and start listening. `onUpdate` gets the
    /// transcript each time it changes.
    public func start(onUpdate: @escaping @MainActor (String) -> Void) async {
        guard !isListening, !Task.isCancelled else { return }
        let id = UUID()
        generation = id
        guard let recognizer, recognizer.isAvailable else {
            state = .unavailable("Dictation is not available for this language right now.")
            return
        }
        guard await Self.speechAllowed() else {
            state = .unavailable("Allow Speech Recognition for \(appName) in Settings to dictate.")
            return
        }
        guard await Self.microphoneAllowed() else {
            state = .unavailable("Allow the Microphone for \(appName) in Settings to dictate.")
            return
        }
        guard generation == id, !Task.isCancelled else { return }
        do {
            try begin(recognizer: recognizer, onUpdate: onUpdate)
            state = .listening
        } catch {
            teardown()
            state = .unavailable("Dictation could not start: \(error.localizedDescription)")
        }
    }

    public func stop() {
        generation = UUID()
        teardown()
        if isListening { state = .idle }
    }

    private func begin(recognizer: SFSpeechRecognizer, onUpdate: @escaping @MainActor (String) -> Void) throws {
        transcript = ""
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if conversational {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker])
        } else {
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        }
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        #endif
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        self.request = request

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine

        let id = generation
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let finished = result?.isFinal == true || error != nil
            let recognitionError = error as NSError?
            // The Speech framework documents 1110 as no recognized speech. On iOS 27.3,
            // the device also reports the same condition as error 203 with this specific message.
            let noSpeech = recognitionError?.domain == "kAFAssistantErrorDomain" &&
                (recognitionError?.code == 1110 ||
                 (recognitionError?.code == 203 && recognitionError?.localizedDescription.hasSuffix("Message=Empty recognition") == true))
            let retryable = recognitionError?.domain == "kAFAssistantErrorDomain" &&
                (recognitionError?.code == 203 && recognitionError?.localizedDescription == "Retry" ||
                 [1100, 1101, 1107].contains(recognitionError?.code ?? 0))
            let failure = noSpeech ? nil : recognitionError.map { "\($0.domain) \($0.code): \($0.localizedDescription)" }
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                if let text { self.transcript = text; onUpdate(text) }
                if let failure {
                    self.stop()
                    let reason = "Speech recognition stopped: \(failure)"
                    self.state = self.conversational && retryable ? .retryable(reason) : .unavailable(reason)
                } else if finished {
                    self.stop()
                }
            }
        }
    }

    private func teardown() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        request?.endAudio()
        request = nil
        task?.cancel()
        task = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private static func speechAllowed() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
        default: return false
        }
    }

    private static func microphoneAllowed() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .undetermined: return await AVAudioApplication.requestRecordPermission()
        default: return false
        }
    }
}
