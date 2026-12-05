import Foundation

public struct SpeechSegment: Sendable, Equatable {
    public let startSample: Int
    public let endSample: Int
    public let text: String
    /// The segment's place in the take (0, 1, 2, ...): stable once the segment is committed, so a client can track what it consumed by position.
    public var index: Int = 0
    public var startSeconds: Double { Double(startSample) / 16_000 }
    public var endSeconds: Double { Double(endSample) / 16_000 }
}

/// Streaming front end. `append` never waits on inference: it only copies samples and starts
/// background work. Audio is committed as a segment at a pause (after 8 s) or by 30 s (12 s when live), so the
/// work left when recording stops is bounded by one segment regardless of total length.
/// Live takes never fall behind real time: a segment or partial that waited in the engine's queue longer than
/// `liveLagBudget` is dropped (its text is empty), so after a backlog (e.g. music decoding slowly) the newest audio
/// is transcribed next. Without this, the queue grew without bound and the stream went deaf until `wstt quit`.
public final class Qwen3Session: @unchecked Sendable {
    private static let rate = 16_000
    private let maxSegment: Int
    private static let pauseMinimum = 8 * rate
    /// How long live work may wait in the engine queue before it is dropped.
    static let liveLagBudget: TimeInterval = 4
    private static let partialInterval: TimeInterval = 1.5

    private let engine: Task<any Qwen3Engine, Error>
    private let language: String?
    private let keepAudio: Bool
    private let live: Bool
    private let onPartial: (@Sendable (String) -> Void)?
    private let onTail: (@Sendable (String) -> Void)?
    private let onSegment: (@Sendable (SpeechSegment) -> Void)?

    private let lock = NSLock()
    private var pending: [Float] = []
    private var pendingStart = 0
    private var all: [Float] = []
    private var tasks: [Task<SpeechSegment, Error>] = []
    private var finished: [Int: String] = [:]
    private var noiseFloor: Float = 0.05
    private var partialTask: Task<Void, Never>?
    private var lastPartial = Date.distantPast
    private var total = 0

    public init(
        engine: Task<any Qwen3Engine, Error>, language: String?, keepAudio: Bool, live: Bool = false,
        onPartial: (@Sendable (String) -> Void)? = nil,
        onTail: (@Sendable (String) -> Void)? = nil,
        onSegment: (@Sendable (SpeechSegment) -> Void)? = nil
    ) {
        self.engine = engine
        self.language = language
        self.keepAudio = keepAudio
        self.live = live
        self.maxSegment = (live ? 12 : 30) * Self.rate
        self.onPartial = onPartial
        self.onTail = onTail
        self.onSegment = onSegment
    }

    public var samplesReceived: Int {
        lock.lock()
        defer { lock.unlock() }
        return total
    }

    public func append(_ samples: [Float]) {
        lock.lock()
        pending.append(contentsOf: samples)
        total += samples.count
        if keepAudio { all.append(contentsOf: samples) }
        updateNoiseFloor(samples)
        while let cut = nextCut() { commit(upTo: cut) }
        let wantsPartial =
            (onPartial != nil || onTail != nil) && partialTask == nil && pending.count >= Self.rate
            && Date().timeIntervalSince(lastPartial) >= Self.partialInterval
        if wantsPartial { startPartial() }
        lock.unlock()
    }

    /// Flushes the tail, waits for every segment, and returns them in order.
    public func finish() async throws -> [SpeechSegment] {
        let work = drain()
        var segments: [SpeechSegment] = []
        for task in work {
            let segment = try await task.value
            if !segment.text.isEmpty { segments.append(segment) }
        }
        return segments
    }

    private func drain() -> [Task<SpeechSegment, Error>] {
        lock.lock()
        defer { lock.unlock() }
        partialTask?.cancel()
        partialTask = nil
        if pending.count >= Self.rate / 4 { commit(upTo: pending.count, final: true) }
        return tasks
    }

    public func recordedAudio() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        return all
    }

    // MARK: locked helpers

    private func updateNoiseFloor(_ samples: [Float]) {
        let frame = Self.rate / 10
        var index = 0
        while index + frame <= samples.count {
            let rms = Self.rms(samples[index..<(index + frame)])
            noiseFloor = min(noiseFloor, max(rms, 1e-4))
            index += frame
        }
    }

    private static func rms(_ slice: ArraySlice<Float>) -> Float {
        guard !slice.isEmpty else { return 0 }
        var sum: Float = 0
        for value in slice { sum += value * value }
        return (sum / Float(slice.count)).squareRoot()
    }

    private func nextCut() -> Int? {
        if pending.count >= maxSegment {
            // Quietest 50 ms frame in the last 8 s of a 30 s window.
            let frame = Self.rate / 20
            var best = Float.infinity
            var cut = maxSegment
            var start = maxSegment - 8 * Self.rate
            while start + frame <= maxSegment {
                let value = Self.rms(pending[start..<(start + frame)])
                if value < best {
                    best = value
                    cut = start + frame / 2
                }
                start += frame
            }
            return cut
        }
        if pending.count >= Self.pauseMinimum {
            let tail = Self.rate / 2
            let threshold = max(0.006, noiseFloor * 3)
            if Self.rms(pending[(pending.count - tail)...]) < threshold { return pending.count }
        }
        return nil
    }

    private func commit(upTo cut: Int, final: Bool = false) {
        let audio = Array(pending[0..<cut])
        pending.removeFirst(cut)
        let start = pendingStart
        pendingStart += cut
        partialTask?.cancel()
        partialTask = nil
        let index = tasks.count
        let engine = self.engine
        let language = self.language
        let onSegment = self.onSegment
        let deadline = live && !final ? Date().addingTimeInterval(Self.liveLagBudget) : nil   // the take's last segment is the newest audio: always kept
        tasks.append(
            Task.detached(priority: .userInitiated) { [weak self] in
                let decoded = try await engine.value.transcribe(audio, language: language, unlessStaleAt: deadline)
                if decoded == nil {
                    FileHandle.standardError.write(Data(String(format: "live: dropped a %.1f s segment that waited over %.0f s for the engine\n", Double(audio.count) / 16_000, Self.liveLagBudget).utf8))
                }
                let text = decoded ?? ""
                self?.recordFinished(index, text)
                let segment = SpeechSegment(startSample: start, endSample: start + audio.count, text: text, index: index)
                onSegment?(segment)
                return segment
            })
    }

    private func recordFinished(_ index: Int, _ text: String) {
        lock.lock()
        finished[index] = text
        lock.unlock()
    }

    private func startPartial() {
        lastPartial = Date()
        let snapshot = pending
        let done = finished.keys.sorted().compactMap { finished[$0] }.filter { !$0.isEmpty }
        let engine = self.engine
        let language = self.language
        let callback = onPartial
        let tailCallback = onTail
        partialTask = Task.detached(priority: .utility) { [weak self] in
            let deadline = Date().addingTimeInterval(Self.partialInterval)   // a partial that waited longer is stale
            if !Task.isCancelled, let text = try? await engine.value.transcribe(snapshot, language: language, unlessStaleAt: deadline),
                !Task.isCancelled {
                callback?((done + [text]).joined(separator: " "))
                tailCallback?(text)
            }
            self?.clearPartial()
        }
    }

    private func clearPartial() {
        lock.lock()
        partialTask = nil
        lock.unlock()
    }
}
