import CSherpaOnnx
import Foundation

public struct KeywordModelFiles: Sendable {
    let encoder: String
    let decoder: String
    let joiner: String
    let tokens: String
}

public enum KeywordSpotterError: Error, LocalizedError {
    case create

    public var errorDescription: String? { "sherpa-onnx could not create the keyword spotter (bad model files or keyword lines)" }
}

/// sherpa-onnx's streaming keyword spotter over its C API: one model, any number of audio streams.
/// Not thread-safe; one thread feeds it.
final class SherpaKeywordSpotter: @unchecked Sendable {
    /// One audio stream with its own decoding state.
    final class AudioStream {
        fileprivate let handle: OpaquePointer
        private let spotter: SherpaKeywordSpotter

        fileprivate init(_ handle: OpaquePointer, spotter: SherpaKeywordSpotter) {
            self.handle = handle
            self.spotter = spotter
        }

        deinit { SherpaOnnxDestroyOnlineStream(handle) }

        /// Feeds 16 kHz mono samples in [-1, 1] and returns the keyword tags (`@TAG` of the keyword line) that completed.
        func feed(_ samples: ArraySlice<Float>) -> [String] {
            samples.withUnsafeBufferPointer { SherpaOnnxOnlineStreamAcceptWaveform(handle, 16_000, $0.baseAddress, Int32($0.count)) }
            var tags: [String] = []
            while SherpaOnnxIsKeywordStreamReady(spotter.handle, handle) == 1 {
                SherpaOnnxDecodeKeywordStream(spotter.handle, handle)
                guard let result = SherpaOnnxGetKeywordResult(spotter.handle, handle) else { continue }
                defer { SherpaOnnxDestroyKeywordResult(result) }
                if let keyword = result.pointee.keyword, keyword.pointee != 0 {
                    tags.append(String(cString: keyword))
                    SherpaOnnxResetKeywordStream(spotter.handle, handle)
                }
            }
            return tags
        }
    }

    private let handle: OpaquePointer

    /// `keywords` has one `PIECES [:boost] [#threshold] @TAG` line per keyword, pieces spelled as the model's BPE tokens.
    init(model: KeywordModelFiles, keywords: String, threshold: Float) throws {
        var owned: [UnsafeMutablePointer<CChar>] = []
        defer { owned.forEach { free($0) } }
        func c(_ text: String) -> UnsafePointer<CChar> {
            let copy = strdup(text)!
            owned.append(copy)
            return UnsafePointer(copy)
        }
        var config = SherpaOnnxKeywordSpotterConfig()
        config.feat_config.sample_rate = 16_000
        config.feat_config.feature_dim = 80
        config.model_config.transducer.encoder = c(model.encoder)
        config.model_config.transducer.decoder = c(model.decoder)
        config.model_config.transducer.joiner = c(model.joiner)
        config.model_config.tokens = c(model.tokens)
        config.model_config.provider = c("cpu")
        config.model_config.model_type = c("zipformer2")
        config.model_config.modeling_unit = c("bpe")
        config.model_config.bpe_vocab = c("")
        config.model_config.num_threads = 1
        config.max_active_paths = 4
        config.num_trailing_blanks = 1
        config.keywords_score = 1.0
        config.keywords_threshold = threshold
        config.keywords_buf = c(keywords)
        config.keywords_buf_size = Int32(keywords.utf8.count)
        guard let handle = SherpaOnnxCreateKeywordSpotter(&config) else { throw KeywordSpotterError.create }
        self.handle = handle
    }

    deinit { SherpaOnnxDestroyKeywordSpotter(handle) }

    func makeStream() -> AudioStream {
        AudioStream(SherpaOnnxCreateKeywordStream(handle)!, spotter: self)
    }
}
