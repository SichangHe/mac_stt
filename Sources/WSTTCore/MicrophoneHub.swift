import AVFoundation
import FluidAudio
import Foundation

/// One microphone capture shared by every live take in `serve`, as the models are shared: a take that starts while
/// another is recording (a hotkey take during the editor's long-running `record`) joins the running capture
/// instead of opening a second voice-processing engine, so it starts at once. The capture starts with the first
/// subscriber and stops with the last. Each subscriber gets the same 16 kHz mono samples on its own bounded queue.
final class MicrophoneHub: @unchecked Sendable {
    static let shared = MicrophoneHub()
    private static let queuedChunks = 64

    private let lock = NSLock()
    private var capture: MicrophoneCapture?
    private var subscribers: [UUID: BoundedAsyncStream<[Float]>] = [:]

    /// A take joining a running capture gets that capture's echo-cancellation setting.
    func subscribe(echoCancellation: Bool) throws -> (id: UUID, samples: AsyncThrowingStream<[Float], Error>) {
        lock.lock()
        defer { lock.unlock() }
        let id = UUID()
        let queue = BoundedAsyncStream<[Float]>(capacity: Self.queuedChunks, overflowError: RecorderError.captureOverrun)
        if capture == nil {
            let fresh = MicrophoneCapture(echoCancellation: echoCancellation)
            let buffers = try fresh.start()
            capture = fresh
            Task.detached(priority: .userInitiated) { [self] in
                let converter = AudioConverter()
                do {
                    for try await buffer in buffers { broadcast(try converter.resampleBuffer(buffer)) }
                    end(fresh, error: nil)
                } catch {
                    end(fresh, error: error)
                }
            }
        } else {
            MicrophoneCapture.log("joining the running capture")
        }
        subscribers[id] = queue
        return (id, queue.stream)
    }

    func unsubscribe(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        subscribers.removeValue(forKey: id)?.finish()
        if subscribers.isEmpty {
            capture?.stop()
            capture = nil
        }
    }

    private func broadcast(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        // A subscriber that fell behind is finished with captureOverrun by its queue; drop it.
        for (id, queue) in subscribers where queue.yield(samples) != .enqueued { subscribers.removeValue(forKey: id) }
    }

    /// The capture ended by itself (the device went away for good) or failed: end every take on it.
    private func end(_ ended: MicrophoneCapture, error: (any Error)?) {
        lock.lock()
        defer { lock.unlock() }
        guard capture === ended else { return }
        if let error { MicrophoneCapture.log("capture failed: \(error.localizedDescription)") }
        for queue in subscribers.values { queue.finish() }
        subscribers.removeAll()
        capture?.stop()
        capture = nil
    }
}
