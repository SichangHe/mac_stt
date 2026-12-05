@preconcurrency import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation

public enum AudioInput: Sendable {
    /// `echoCancellation`: Apple's voice processing, which subtracts what the Mac plays. Turning it on costs about
    /// 2 s per start (measured on a MacBook Pro, Dec 2026), so only the long-running `record` used by hands-free
    /// control asks for it; hotkey takes start in well under 0.2 s without it.
    case microphone(echoCancellation: Bool)
    case file(path: String, speed: Double)
}

public struct DictationResult: Sendable {
    public let document: TranscriptDocument
    /// The document before merging lines: one piece per segment or speaker turn.
    public let pieces: [TranscriptLine]
    public let speechSeconds: Double
    /// Time from the last captured sample to the final text.
    public let finalizeSeconds: Double
}

/// One dictation take: capture, 16 kHz conversion, streaming transcription, optional diarization.
/// The capture consumer only copies audio (and feeds the keyword spotter, about 2% of a core), so recording is never blocked by inference.
public final class DictationTake: @unchecked Sendable {
    private let engine: Task<any Qwen3Engine, Error>
    private let session: Qwen3Session
    /// Subscription to the shared microphone capture; nil for a file input.
    private let microphone: UUID?
    private let consumer: Task<Void, Error>
    private let diarization: BackgroundStreamWorker<[Float], [SpeakerSpan]>?
    private let language: String?

    public init(
        input: AudioInput,
        engine: Task<any Qwen3Engine, Error>,
        diarizer: Task<DiarizerModels, Error>?,
        language: String?,
        onPartial: (@Sendable (String) -> Void)?,
        onTail: (@Sendable (String) -> Void)? = nil,
        onPieces: (@Sendable ([TranscriptLine]) -> Void)? = nil,
        keywords: KeywordDetector? = nil,
        onKeyword: (@Sendable (KeywordHit) -> Void)? = nil,
        onCommit: (@Sendable (SpeechSegment) -> Void)? = nil
    ) throws {
        self.engine = engine
        self.language = language
        let live: LiveLabels? = onPieces == nil ? nil : LiveLabels(diarized: diarizer != nil, publish: onPieces!)
        var onSegment: (@Sendable (SpeechSegment) -> Void)? = nil
        if let labels = live { onSegment = { segment in labels.add(segment) } }
        if let commit = onCommit {
            let labelled = onSegment
            onSegment = { segment in labelled?(segment); commit(segment) }
        }
        session = Qwen3Session(
            engine: engine, language: language, keepAudio: diarizer != nil, live: true, onPartial: onPartial,
            onTail: onTail, onSegment: onSegment)
        var micSamples: AsyncThrowingStream<[Float], Error>?
        var fileBuffers: AsyncThrowingStream<AVAudioPCMBuffer, Error>?
        switch input {
        case .microphone(let echoCancellation):
            let subscription = try MicrophoneHub.shared.subscribe(echoCancellation: echoCancellation)
            microphone = subscription.id
            micSamples = subscription.samples
        case .file(let path, let speed):
            microphone = nil
            fileBuffers = try AudioFileBufferReader.stream(path: path, speed: speed)
        }
        let worker = diarizer.map { models in
            BackgroundStreamWorker<[Float], [SpeakerSpan]>(
                capacity: 360, overflowError: RecorderError.diarizationOverrun
            ) { chunks in
                let incremental = IncrementalDiarizer(models: try await models.value)
                for try await chunk in chunks {
                    try incremental.process(chunk)
                    live?.setSpans(incremental.spans, coveredSeconds: Double(incremental.processedSamples) / 16_000)
                }
                return incremental.spans
            }
        }
        diarization = worker
        let session = self.session
        consumer = Task { [micSamples, fileBuffers] in
            var chunker = DiarizationChunker()
            func take(_ samples: [Float]) {
                session.append(samples)
                if let keywords, let onKeyword { keywords.feed(samples).forEach(onKeyword) }
                if let worker {
                    for chunk in chunker.append(samples) { _ = worker.send(chunk) }
                }
            }
            if let micSamples {
                for try await samples in micSamples { take(samples) }
            } else if let fileBuffers {
                let converter = AudioConverter()
                for try await buffer in fileBuffers { take(try converter.resampleBuffer(buffer)) }
            }
            if let worker, let tail = chunker.finish() { _ = worker.send(tail) }
        }
    }

    /// Completes when a file input has been fully consumed (never for a live microphone).
    public func waitForInputEnd() async throws { try await consumer.value }

    public func stop() async throws -> DictationResult {
        if let microphone { MicrophoneHub.shared.unsubscribe(microphone) }
        try await consumer.value
        let ended = Date()
        let speech = Double(session.samplesReceived) / 16_000
        let segments = try await session.finish()
        let document: TranscriptDocument
        let pieces: [TranscriptLine]
        if let diarization {
            let spans = try await diarization.finish()
            pieces = try await SpeakerLabeler.pieces(
                segments: segments, spans: spans, audio: session.recordedAudio(),
                engine: try await engine.value, language: language)
            document = SpeakerLabeler.document(pieces: pieces)
        } else {
            pieces = segments.map { TranscriptLine(segment: $0, speaker: "") }
            document = TranscriptDocument(text: segments.map(\.text).joined(separator: " "))
        }
        return DictationResult(
            document: document, pieces: pieces, speechSeconds: speech, finalizeSeconds: Date().timeIntervalSince(ended))
    }
}

/// Labels each finished segment while recording, from the diarizer spans seen so far, and publishes
/// the whole list on every change.
final class LiveLabels: @unchecked Sendable {
    private let lock = NSLock()
    private let diarized: Bool
    private let publish: @Sendable ([TranscriptLine]) -> Void
    private var segments: [SpeechSegment] = []
    private var spans: [SpeakerSpan] = []
    private var covered = 0.0

    init(diarized: Bool, publish: @escaping @Sendable ([TranscriptLine]) -> Void) {
        self.diarized = diarized
        self.publish = publish
    }

    func add(_ segment: SpeechSegment) {
        lock.lock()
        segments.append(segment)
        segments.sort { $0.startSample < $1.startSample }
        // Published under the lock so updates arrive in order.
        publish(labeled())
        lock.unlock()
    }

    func setSpans(_ spans: [SpeakerSpan], coveredSeconds: Double) {
        lock.lock()
        self.spans = spans
        covered = coveredSeconds
        // Published under the lock so updates arrive in order.
        publish(labeled())
        lock.unlock()
    }

    private func labeled() -> [TranscriptLine] {
        segments.filter { !$0.text.isEmpty }.map { segment in
            let speaker = diarized
                ? SpeakerLabeler.liveSpeaker(for: segment, spans: spans, coveredSeconds: covered) : ""
            return TranscriptLine(segment: segment, speaker: speaker)
        }
    }
}

public enum Qwen3Runtime {
    public static func engineTask(variant: Qwen3Variant, compute: ComputePolicy) -> Task<any Qwen3Engine, Error> {
        Task.detached(priority: .userInitiated) {
            if Qwen3Backend.current == .coreml, #available(macOS 15.0, *) {
                return try await CoreMLEngine.load(variant: variant, compute: compute)
            }
            return try await MLXEngine.load(variant: variant)
        }
    }

    public static func diarizerTask(compute: ComputePolicy) -> Task<DiarizerModels, Error> {
        Task.detached(priority: .userInitiated) {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = compute.mlComputeUnits
            return try await DiarizerModels.downloadIfNeeded(configuration: configuration)
        }
    }

    /// Offline path for files: the same segmenter, run as fast as the model allows.
    public static func transcribeFile(
        path: String, engineTask: Task<any Qwen3Engine, Error>,
        diarizer: DiarizerModels?, language: String?
    ) async throws -> TranscriptDocument {
        let engine = try await engineTask.value
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw TranscriberError.fileMissing(path)
        }
        let started = Date()
        let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: expanded))
        let session = Qwen3Session(engine: engineTask, language: language, keepAudio: false)
        var index = 0
        while index < samples.count {
            let end = min(samples.count, index + 16_000)
            session.append(Array(samples[index..<end]))
            index = end
        }
        let segments = try await session.finish()
        var document: TranscriptDocument
        if let diarizer {
            let manager = DiarizerManager()
            manager.initialize(models: diarizer)
            let result = try manager.performCompleteDiarization(samples)
            let spans = result.segments.map {
                SpeakerSpan(
                    speaker: $0.speakerId, startSeconds: Double($0.startTimeSeconds),
                    endSeconds: Double($0.endTimeSeconds), quality: $0.qualityScore)
            }
            document = try await SpeakerLabeler.document(
                segments: segments, spans: spans, audio: samples, engine: engine, language: language)
        } else {
            document = TranscriptDocument(text: segments.map(\.text).joined(separator: " "))
        }
        document = TranscriptDocument(
            text: document.text, lines: document.lines, processingSeconds: Date().timeIntervalSince(started))
        return document
    }
}
