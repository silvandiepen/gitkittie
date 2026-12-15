#if canImport(Speech)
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
        case preparing
        case listening
        /// Why dictation cannot run (permission refused, language not supported).
        case unavailable(String)
    }

    public private(set) var state: State = .idle
    /// Everything recognised since `start`, revised as the recogniser hears more.
    public private(set) var transcript = ""

    public var isListening: Bool { state == .listening }
    public var isActive: Bool { state == .preparing || isListening }

    private let recognizer: SFSpeechRecognizer?
    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var preparation: UUID?

    public init(locale: Locale = .current) {
        recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer()
    }

    /// Ask for the two permissions if needed and start listening. `onUpdate` gets the
    /// transcript each time it changes.
    public func start(onUpdate: @escaping @MainActor (String) -> Void) async {
        guard !isActive else { return }
        guard let recognizer, recognizer.isAvailable else {
            state = .unavailable("Dictation is not available for this language right now.")
            return
        }
        let preparation = UUID()
        self.preparation = preparation
        state = .preparing
        let speechAllowed = await Self.speechAllowed()
        guard self.preparation == preparation else { return }
        guard speechAllowed else {
            state = .unavailable("Allow Speech Recognition for Tasks in Settings to dictate.")
            return
        }
        let microphoneAllowed = await Self.microphoneAllowed()
        guard self.preparation == preparation else { return }
        self.preparation = nil
        guard microphoneAllowed else {
            state = .unavailable("Allow the Microphone for Tasks in Settings to dictate.")
            return
        }
        do {
            try begin(recognizer: recognizer, onUpdate: onUpdate)
            state = .listening
        } catch {
            teardown()
            state = .unavailable("Dictation could not start: \(error.localizedDescription)")
        }
    }

    public func stop() {
        preparation = nil
        teardown()
        if isActive { state = .idle }
    }

    private func begin(recognizer: SFSpeechRecognizer, onUpdate: @escaping @MainActor (String) -> Void) throws {
        transcript = ""
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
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

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let finished = result?.isFinal == true || error != nil
            Task { @MainActor in
                guard let self, self.request === request else { return }
                if let text { self.transcript = text; onUpdate(text) }
                if finished { self.stop() }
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
#endif
