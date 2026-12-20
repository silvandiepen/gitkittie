import AVFoundation
import CoreMedia
import GitKanbanKit
import Observation
import Speech

/// Live on-device speech for idea conversations. The original recognizer remains
/// available on devices or in languages that do not support SpeechTranscriber.
@MainActor @Observable
final class ConversationSpeechCapture {
    private let legacy = SpeechDictation(appName: "GitKittie Build", conversational: true)
    private var analyzer: SpeechAnalyzer?
    private var engine: AVAudioEngine?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<Void, Never>?
    private var detection: Task<Void, Never>?
    private var generation = UUID()
    private var usingModern = false
    private var modernState: SpeechDictation.State = .idle
    private var latest = ""
    private struct Segment {
        let range: CMTimeRange
        let text: String
        let final: Bool
    }
    private var segments: [Segment] = []

    private(set) var preparingModel = false
    var inputRouteName: String? { AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName }
    var state: SpeechDictation.State { usingModern ? modernState : legacy.state }
    var isListening: Bool { state == .listening }
    var supportsSpeechActivity: Bool { usingModern }

    func start(onUpdate: @escaping @MainActor (String) -> Void,
               onSpeechActivity: @escaping @MainActor (Bool) -> Void) async {
        let id = UUID()
        generation = id
        latest = ""
        segments.removeAll()
        usingModern = false
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current),
              generation == id, !Task.isCancelled else {
            if generation == id && !Task.isCancelled { await legacy.start(onUpdate: onUpdate) }
            return
        }
        // Both recognizers require the user's microphone permission. The new
        // transcriber analyzes audio locally using system-managed model assets.
        guard await AVAudioApplication.requestRecordPermission(), generation == id, !Task.isCancelled else {
            if generation == id && !Task.isCancelled { await legacy.start(onUpdate: onUpdate) }
            return
        }
        let transcriber = Self.transcriber(locale: locale)
        let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: .medium), reportResults: true)
        let modules: [any SpeechModule] = [transcriber, detector]
        do {
            preparingModel = true
            if let installation = try await AssetInventory.assetInstallationRequest(supporting: modules) {
                try await installation.downloadAndInstall()
            }
            guard generation == id, !Task.isCancelled else { return }
            preparingModel = false
            try await begin(modules: modules, transcriber: transcriber, detector: detector,
                            id: id, onUpdate: onUpdate, onSpeechActivity: onSpeechActivity)
        } catch {
            guard generation == id, !Task.isCancelled else { return }
            preparingModel = false
            stopModern()
            usingModern = false
            await legacy.start(onUpdate: onUpdate)
        }
    }

    private static func transcriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
    }

    #if DEBUG
    static func verifyAudioFile(_ url: URL) async throws -> String {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) else {
            throw CocoaError(.featureUnsupported)
        }
        let transcriber = transcriber(locale: locale)
        let modules: [any SpeechModule] = [transcriber]
        if let installation = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            try await installation.downloadAndInstall()
        }
        let file = try AVAudioFile(forReading: url)
        let natural = file.processingFormat
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: natural),
              let converter = AVAudioConverter(from: natural, to: format) else { throw CocoaError(.featureUnsupported) }
        let analyzer = SpeechAnalyzer(modules: modules)
        try await analyzer.prepareToAnalyze(in: format)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let capture = ConversationSpeechCapture()
        let readResults = Task {
            for try await result in transcriber.results {
                capture.updateTranscript(range: result.range, text: String(result.text.characters), final: result.isFinal)
            }
            return capture.latest
        }
        try await analyzer.start(inputSequence: stream)
        let sink = ConversationAudioSink(converter: converter, target: format, continuation: continuation)
        while file.framePosition < file.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: natural, frameCapacity: 2048) else {
                throw CocoaError(.fileReadUnknown)
            }
            try file.read(into: buffer)
            if buffer.frameLength == 0 { break }
            sink.append(buffer)
        }
        continuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await readResults.value
    }
    #endif

    private func begin(modules: [any SpeechModule], transcriber: SpeechTranscriber,
                       detector: SpeechDetector, id: UUID,
                       onUpdate: @escaping @MainActor (String) -> Void,
                       onSpeechActivity: @escaping @MainActor (Bool) -> Void) async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker])
        try session.setActive(true)
        let engine = AVAudioEngine()
        let audioInput = engine.inputNode
        let natural = audioInput.outputFormat(forBus: 0)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules, considering: natural),
              let converter = AVAudioConverter(from: natural, to: format) else {
            throw CocoaError(.featureUnsupported)
        }
        let analyzer = SpeechAnalyzer(modules: modules)
        self.analyzer = analyzer
        try await analyzer.prepareToAnalyze(in: format)
        guard generation == id, !Task.isCancelled else { throw CancellationError() }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        input = continuation
        usingModern = true
        results = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self, self.generation == id else { return }
                    self.updateTranscript(range: result.range, text: String(result.text.characters), final: result.isFinal)
                    onUpdate(self.latest)
                }
            } catch {
                guard let self, self.generation == id else { return }
                self.modernState = .retryable("Speech recognition paused. Listening will resume.")
            }
        }
        detection = Task { [weak self] in
            do {
                for try await result in detector.results {
                    guard let self, self.generation == id else { return }
                    onSpeechActivity(result.speechDetected)
                }
            } catch {
                guard let self, self.generation == id else { return }
                onSpeechActivity(false)
            }
        }
        let sink = ConversationAudioSink(converter: converter, target: format, continuation: continuation)
        audioInput.installTap(onBus: 0, bufferSize: 2048, format: natural) { buffer, _ in sink.append(buffer) }
        self.engine = engine
        engine.prepare()
        try engine.start()
        try await analyzer.start(inputSequence: stream)
        guard generation == id, !Task.isCancelled else { throw CancellationError() }
        modernState = .listening
    }

    private func updateTranscript(range: CMTimeRange, text: String, final: Bool) {
        // Volatile results revise an audio range, so replace that segment rather
        // than appending provisional words a second time when they finalize.
        func overlaps(_ other: CMTimeRange) -> Bool {
            CMTimeCompare(range.start, other.end) < 0 && CMTimeCompare(other.start, range.end) < 0
        }
        if !final && segments.contains(where: { $0.final && overlaps($0.range) }) { return }
        segments.removeAll { overlaps($0.range) || CMTimeCompare($0.range.start, range.start) == 0 }
        segments.append(Segment(range: range, text: text, final: final))
        segments.sort { CMTimeCompare($0.range.start, $1.range.start) < 0 }
        latest = segments.reduce("") { DictationText.merged(base: $0, transcript: $1.text) }
    }

    /// Finalize the last audio rather than sending the recognizer's provisional guess.
    func finish() async -> Bool {
        guard usingModern, let analyzer else { legacy.stop(); return true }
        let id = generation
        stopAudio()
        input?.finish()
        input = nil
        do { try await analyzer.finalizeAndFinishThroughEndOfInput() }
        catch {
            guard generation == id else { return false }
            stopModern()
            modernState = .retryable("Could not finish the transcription. Review your words and tap Send.")
            return false
        }
        await results?.value
        guard generation == id else { return false }
        detection?.cancel()
        detection = nil
        results = nil
        self.analyzer = nil
        modernState = .idle
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return true
    }

    func stop() {
        generation = UUID()
        preparingModel = false
        legacy.stop()
        stopModern()
    }

    private func stopAudio() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    private func stopModern() {
        stopAudio()
        input?.finish()
        input = nil
        results?.cancel()
        detection?.cancel()
        results = nil
        detection = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
        modernState = .idle
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// AVAudioEngine supplies a serial audio callback; its buffers are converted to
/// independently owned buffers before handing them to the analyzer's async stream.
private final class ConversationAudioSink: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let target: AVAudioFormat
    private let continuation: AsyncStream<AnalyzerInput>.Continuation

    init(converter: AVAudioConverter, target: AVAudioFormat, continuation: AsyncStream<AnalyzerInput>.Continuation) {
        self.converter = converter
        self.target = target
        self.continuation = continuation
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate)) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, status in
            guard !supplied else { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, status != .error, converted.frameLength > 0 {
            continuation.yield(AnalyzerInput(buffer: converted))
        }
    }
}
