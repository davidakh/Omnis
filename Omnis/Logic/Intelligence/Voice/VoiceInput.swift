import AVFoundation
import Foundation
import Observation
import Speech

/// Dictation for the ask bar: records the microphone and transcribes it on-device with
/// `SpeechAnalyzer`, reporting the words so far (final and still-changing) as they come.
@Observable
final class VoiceInput {
    enum Phase: Equatable {
        case idle
        /// Asking for the microphone, or downloading the speech model for the locale.
        case preparing
        case listening
    }

    private(set) var phase: Phase = .idle
    /// Set when listening couldn't start: no microphone access, or an unsupported locale.
    private(set) var failure: String?

    var isActive: Bool { phase != .idle }

    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?

    /// Starts listening. `onTranscript` gets the whole transcript each time it changes.
    func start(onTranscript: @escaping (String) -> Void) {
        guard phase == .idle else { return }
        failure = nil
        phase = .preparing
        startTask = Task {
            do {
                try await begin(onTranscript: onTranscript)
                if phase == .preparing { phase = .listening }
            } catch is CancellationError {
                teardown()
            } catch {
                failure = error.localizedDescription
                teardown()
            }
        }
    }

    /// Stops listening, waiting for the last words to be finalized before returning.
    func stop() async {
        guard phase != .idle else { return }
        startTask?.cancel()
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        inputContinuation?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await resultsTask?.value
        teardown()
    }

    private func begin(onTranscript: @escaping (String) -> Void) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            throw VoiceInputError.microphoneDenied
        }
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) else {
            throw VoiceInputError.unsupportedLocale
        }

        let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        try Task.checkCancellation()

        let engine = AVAudioEngine()
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: inputFormat
        ) else {
            throw VoiceInputError.unsupportedLocale
        }

        let (inputs, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.engine = engine
        self.analyzer = analyzer
        self.inputContinuation = continuation

        // Finalized text accumulates; the volatile tail is replaced by each new guess.
        resultsTask = Task {
            var finalized = AttributedString()
            do {
                for try await result in transcriber.results {
                    if result.isFinal {
                        finalized += result.text
                        onTranscript(String(finalized.characters))
                    } else {
                        onTranscript(String((finalized + result.text).characters))
                    }
                }
            } catch {}
        }

        try await analyzer.start(inputSequence: inputs)
        // Stopped while preparing: don't open the microphone.
        try Task.checkCancellation()
        try Self.installTap(on: engine, from: inputFormat, to: analyzerFormat, into: continuation)
        engine.prepare()
        try engine.start()
    }

    /// Feeds the microphone, converted to the analyzer's format, into `continuation`. The tap
    /// runs on the audio thread, so it's kept off the main actor.
    nonisolated private static func installTap(
        on engine: AVAudioEngine,
        from inputFormat: AVAudioFormat,
        to analyzerFormat: AVAudioFormat,
        into continuation: AsyncStream<AnalyzerInput>.Continuation
    ) throws {
        guard let converter = AVAudioConverter(from: inputFormat, to: analyzerFormat) else {
            throw VoiceInputError.unsupportedLocale
        }
        let ratio = analyzerFormat.sampleRate / inputFormat.sampleRate
        try engine.inputNode.installAudioTap(onBus: 0, bufferSize: 4096, format: inputFormat) { readOnlyBuffer, _ in
            let buffer = AVAudioPCMBuffer(copying: readOnlyBuffer)
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up))
            guard let converted = AVAudioPCMBuffer(pcmFormat: analyzerFormat, frameCapacity: capacity) else { return }
            nonisolated(unsafe) var consumed = false
            var error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if consumed {
                    status.pointee = .noDataNow
                    return nil
                }
                consumed = true
                status.pointee = .haveData
                return buffer
            }
            guard error == nil, converted.frameLength > 0 else { return }
            continuation.yield(AnalyzerInput(buffer: converted))
        }
    }

    private func teardown() {
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        inputContinuation?.finish()
        resultsTask?.cancel()
        engine = nil
        analyzer = nil
        inputContinuation = nil
        resultsTask = nil
        startTask = nil
        phase = .idle
    }
}

enum VoiceInputError: LocalizedError {
    case microphoneDenied
    case unsupportedLocale

    var errorDescription: String? {
        switch self {
        case .microphoneDenied: "Omnis needs microphone access for voice. Turn it on in System Settings → Privacy & Security → Microphone."
        case .unsupportedLocale: "Voice isn't available for your language yet."
        }
    }
}
