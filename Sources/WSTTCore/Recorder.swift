@preconcurrency import AVFoundation
import Darwin
import FluidAudio
import Foundation

public final class MicrophoneCapture: @unchecked Sendable {
    private static let bufferedFrames = 64
    // Released on stop: macOS keeps the microphone indicator on while an engine that used the input node exists.
    private var engine: AVAudioEngine? = AVAudioEngine()
    private let buffers = BoundedAsyncStream<AVAudioPCMBuffer>(
        capacity: bufferedFrames,
        overflowError: RecorderError.captureOverrun
    )
    private let lock = NSLock()
    private var observer: NSObjectProtocol?
    /// Off after voice processing failed once on this device setup (it does not work with every Bluetooth headset).
    private var useVoiceProcessing: Bool

    /// `WSTT_NO_AEC=1` turns echo cancellation off even where it is asked for.
    public static var echoCancellationAllowed: Bool { ProcessInfo.processInfo.environment["WSTT_NO_AEC"] == nil }

    public init(echoCancellation: Bool) {
        useVoiceProcessing = echoCancellation && Self.echoCancellationAllowed
    }

    static func log(_ message: String) {
        FileHandle.standardError.write(Data("[\(ISO8601DateFormatter().string(from: Date()))] microphone: \(message)\n".utf8))
    }

    /// With echo cancellation, the input node is Apple's voice-processing I/O, which subtracts what the Mac plays.
    /// It may deliver several channels; channel 0 is the processed microphone.
    ///
    /// Connecting or removing a headset (AirPods switch to their low-rate headset mode when their microphone is
    /// used) changes the input format and stops the engine; macOS then posts a configuration-change notice, and
    /// capture restarts with the new format instead of silently receiving nothing.
    public func start() throws -> AsyncThrowingStream<AVAudioPCMBuffer, Error> {
        guard let engine else { preconditionFailure("MicrophoneCapture is single-use") }
        lock.lock()
        defer { lock.unlock() }
        do {
            try run(engine)
        } catch {
            buffers.finish()
            throw error
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in self?.restart() }
        return buffers.stream
    }

    public func stop() {
        lock.lock()
        defer { lock.unlock() }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let engine {
            if engine.isRunning { engine.stop() }
            engine.inputNode.removeTap(onBus: 0)
            engine.reset()
        }
        engine = nil
        buffers.finish()
    }

    /// Installs the tap for the current input format and starts the engine. With voice processing, a failure
    /// retries once without it.
    private func run(_ engine: AVAudioEngine) throws {
        do {
            try attempt(engine)
        } catch where useVoiceProcessing {
            Self.log("voice processing failed (\(error.localizedDescription)); retrying without echo cancellation")
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            try? engine.inputNode.setVoiceProcessingEnabled(false)
            useVoiceProcessing = false
            try attempt(engine)
        }
    }

    private func attempt(_ engine: AVAudioEngine) throws {
        let t0 = Date()
        func ms(_ since: Date) -> String { String(format: "%.0f ms", Date().timeIntervalSince(since) * 1000) }
        let input = engine.inputNode
        let tVP = Date()
        if useVoiceProcessing, !input.isVoiceProcessingEnabled {
            try input.setVoiceProcessingEnabled(true)
            // Default ducking would quiet the playback the user is listening to.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                enableAdvancedDucking: false, duckingLevel: .min)
        }
        let vpTime = ms(tVP)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw RecorderError.noInput("the input device reports no usable audio format")
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let copy = buffer.detachedFirstChannel() else { return }
            guard let result = self?.buffers.yield(copy) else { return }
            guard result != .terminated else { return }
            guard result == .enqueued else {
                FileHandle.standardError.write(
                    Data("\naudio overrun: inference could not keep up; stopping\n".utf8)
                )
                raise(SIGINT)
                return
            }
        }
        let tStart = Date()
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        // Timing of each step, so a slow start can be traced in serve.log. The device name is looked up after
        // capture runs: AVCaptureDevice discovery can take a noticeable time.
        let startTime = ms(tStart), total = ms(t0), echo = input.isVoiceProcessingEnabled
        DispatchQueue.global(qos: .utility).async {
            let device = AVCaptureDevice.default(for: .audio)?.localizedName ?? "unknown device"
            Self.log(
                "\(device), \(Int(format.sampleRate)) Hz, \(format.channelCount) channel(s), echo cancellation "
                    + "\(echo ? "on" : "off"); setup \(total) (voice processing \(vpTime), engine start \(startTime))")
        }
    }

    /// The device or its format changed: macOS stopped the engine. The new format can take a moment to settle,
    /// so retry for about 3 s; give up by ending the stream, which finishes the take with the audio so far.
    private func restart() {
        Thread.detachNewThread { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let engine else { return }
            Self.log("audio device changed; restarting capture")
            for _ in 0..<15 {
                if engine.isRunning { engine.stop() }
                engine.inputNode.removeTap(onBus: 0)
                do {
                    try run(engine)
                    return
                } catch {
                    Self.log("restart failed: \(error.localizedDescription)")
                    usleep(200_000)
                }
            }
            Self.log("giving up; the take ends with the audio captured so far")
            buffers.finish()
        }
    }
}

public enum MicrophonePermission {
    public static func require() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw RecorderError.microphonePermissionDenied("the permission request was refused")
            }
        case .denied:
            throw RecorderError.microphonePermissionDenied("macOS reports access denied")
        case .restricted:
            throw RecorderError.microphonePermissionDenied("macOS reports access restricted (device policy)")
        @unknown default:
            throw RecorderError.microphonePermissionDenied("macOS reports an unknown permission state")
        }
    }
}

public enum TranscriberError: Error, LocalizedError {
    case fileMissing(String)

    public var errorDescription: String? {
        switch self {
        case .fileMissing(let path): "input file does not exist: \(path)"
        }
    }
}

public enum RecorderError: Error, LocalizedError {
    case fileMissing(String)
    case invalidAudioFile
    case microphonePermissionDenied(String)
    case captureOverrun
    case diarizationOverrun
    case diarizationStopped
    case noInput(String)

    public var errorDescription: String? {
        switch self {
        case .fileMissing(let path):
            "input file does not exist: \(path)"
        case .invalidAudioFile:
            "could not allocate an audio-file input buffer"
        case .microphonePermissionDenied(let state):
            "microphone access is required (\(state)). macOS asks the app that started wstt; "
                + "allow it in System Settings > Privacy & Security > Microphone, or reset with "
                + "`tccutil reset Microphone BUNDLE_ID` and retry"
        case .captureOverrun:
            "audio inference fell behind the bounded capture queue; use a faster compute policy or close competing workloads"
        case .diarizationOverrun:
            "live diarization fell more than 20 seconds behind; retry without --diarize or close competing workloads"
        case .diarizationStopped:
            "live diarization stopped before all audio was accepted"
        case .noInput(let detail):
            "no microphone input: \(detail)"
        }
    }
}

public final class InterruptWaiter: @unchecked Sendable {
    private let events: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let source: DispatchSourceSignal

    public init() {
        signal(SIGINT, SIG_IGN)
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        events = pair.stream
        continuation = pair.continuation
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler {
            pair.continuation.yield(())
            pair.continuation.finish()
            source.cancel()
        }
        self.source = source
        source.resume()
    }

    public func wait() async {
        for await _ in events { return }
    }

    public func trigger() {
        continuation.yield(())
        continuation.finish()
        source.cancel()
    }
}

final class AudioFileBufferReader: @unchecked Sendable {
    private static let bufferFrames: AVAudioFrameCount = 4096
    private let file: AVAudioFile
    private let speed: Double

    private init(path: String, speed: Double) throws {
        self.speed = max(speed, 0.1)
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw RecorderError.fileMissing(path)
        }
        file = try AVAudioFile(forReading: URL(fileURLWithPath: expanded))
    }

    static func stream(path: String, speed: Double = 1) throws -> AsyncThrowingStream<AVAudioPCMBuffer, Error> {
        let reader = try AudioFileBufferReader(path: path, speed: speed)
        return AsyncThrowingStream(unfolding: { try await reader.next() })
    }

    private func next() async throws -> AVAudioPCMBuffer? {
        guard file.framePosition < file.length else { return nil }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: Self.bufferFrames
        ) else {
            throw RecorderError.invalidAudioFile
        }
        try file.read(into: buffer)
        let seconds = Double(buffer.frameLength) / file.processingFormat.sampleRate
        try await Task.sleep(for: .seconds(seconds / speed))
        return buffer.frameLength == 0 ? nil : buffer
    }
}

private final class LiveDiarizationWorker: @unchecked Sendable {
    private let worker: BackgroundStreamWorker<[Float], [SpeakerSpan]>

    init(models: DiarizerModels) {
        worker = BackgroundStreamWorker(
            capacity: 2,
            overflowError: RecorderError.diarizationOverrun
        ) { stream in
            let diarizer = IncrementalDiarizer(models: models)
            for try await chunk in stream { try diarizer.process(chunk) }
            return diarizer.spans
        }
    }

    func send(_ chunk: [Float]) throws {
        switch worker.send(chunk) {
        case .enqueued:
            return
        case .dropped:
            throw RecorderError.diarizationOverrun
        case .terminated:
            throw RecorderError.diarizationStopped
        }
    }

    func finish() async throws -> [SpeakerSpan] {
        try await worker.finish()
    }
}

struct DiarizationChunker {
    private static let sampleRate = 16_000
    private static let chunkSamples = sampleRate * 10
    private var pending: [Float] = []

    mutating func append(_ samples: [Float]) -> [[Float]] {
        pending.append(contentsOf: samples)
        var chunks: [[Float]] = []
        while pending.count >= Self.chunkSamples {
            chunks.append(Array(pending.prefix(Self.chunkSamples)))
            pending.removeFirst(Self.chunkSamples)
        }
        return chunks
    }

    mutating func finish() -> [Float]? {
        guard !pending.isEmpty else { return nil }
        let tail = pending
        pending.removeAll()
        return tail
    }
}

final class IncrementalDiarizer {
    private static let sampleRate = 16_000
    private let manager: DiarizerManager
    private(set) var processedSamples = 0
    private(set) var spans: [SpeakerSpan] = []

    init(models: DiarizerModels) {
        manager = DiarizerManager()
        manager.initialize(models: models)
    }

    func process(_ samples: [Float]) throws {
        let offset = Double(processedSamples) / Double(Self.sampleRate)
        let result = try manager.performCompleteDiarization(samples, atTime: offset)
        spans.append(contentsOf: result.segments.map {
            SpeakerSpan(
                speaker: $0.speakerId,
                startSeconds: Double($0.startTimeSeconds),
                endSeconds: Double($0.endTimeSeconds),
                quality: $0.qualityScore
            )
        })
        processedSamples += samples.count
    }
}

private extension AVAudioPCMBuffer {
    /// Mono copy of channel 0 (or a plain copy when already mono).
    func detachedFirstChannel() -> AVAudioPCMBuffer? {
        guard format.channelCount > 1 else { return detachedCopy() }
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
            let copy = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: frameLength),
            let source = floatChannelData?[0], let target = copy.floatChannelData?[0]
        else { return nil }
        copy.frameLength = frameLength
        memcpy(target, source, Int(frameLength) * MemoryLayout<Float>.size)
        return copy
    }

    func detachedCopy() -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else {
            return nil
        }
        copy.frameLength = frameLength
        let source = UnsafeMutableAudioBufferListPointer(mutableAudioBufferList)
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in 0..<min(source.count, target.count) {
            guard let sourceData = source[index].mData, let targetData = target[index].mData else {
                continue
            }
            memcpy(targetData, sourceData, Int(source[index].mDataByteSize))
            target[index].mDataByteSize = source[index].mDataByteSize
        }
        return copy
    }
}
