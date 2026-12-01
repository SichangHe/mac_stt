import Foundation

/// A keyword heard on the microphone: its tag and the second of the take (audio clock) at which it was reported.
public struct KeywordHit: Codable, Equatable, Sendable {
    public let word: String
    public let seconds: Double
}

/// Keyword lines and threshold, as the web app's (`zulip-voice/v2/kws.mjs`): ATTENTION starts, POTATO is the command word,
/// TOMATO ends, TORNADO cancels. Pieces are the model's BPE tokens; `:2.0 #0.15` boosts the short command word and lowers its threshold.
public struct KeywordSettings: Codable, Equatable, Sendable {
    public var keywords: String
    public var threshold: Float

    public static let defaultThreshold: Float = 0.25
    public static let builtInKeywords = """
        ▁AT T ENT ION @ATTENTION
        ▁PO T AT O #0.15 :2.0 @POTATO
        ▁TO MA T O @TOMATO
        ▁TO R N AD O @TORNADO
        """
}

/// Keyword spotting flags of `record`.
public struct KeywordOptions: Equatable, Sendable {
    public var enabled = true
    public var keywordsPath: String?
    public var threshold: Float?

    public init(enabled: Bool = true, keywordsPath: String? = nil, threshold: Float? = nil) {
        self.enabled = enabled
        self.keywordsPath = keywordsPath
        self.threshold = threshold
    }

    /// `--keywords FILE`, else `~/.config/wstt/keywords.txt` when it exists, else the built-in lines; `nil` with `--no-kws`.
    public func resolve(configDirectory: URL = ControlSocket.directory) throws -> KeywordSettings? {
        guard enabled else { return nil }
        let configured = configDirectory.appendingPathComponent("keywords.txt")
        let file = keywordsPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? (FileManager.default.fileExists(atPath: configured.path) ? configured : nil)
        var keywords = KeywordSettings.builtInKeywords
        if let file {
            keywords = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keywords.isEmpty else { throw CLIError.invalidValue("--keywords", file.path) }
        }
        return KeywordSettings(keywords: keywords, threshold: threshold ?? KeywordSettings.defaultThreshold)
    }
}

/// Brings a quiet microphone up to a level the model was trained on (a phone at arm's length peaks around 0.03):
/// follows the peak of the last few seconds, at most 12x. The web app's `agc()`.
struct KeywordGain {
    private(set) var peak: Float = 0

    mutating func apply(_ samples: [Float]) -> [Float] {
        let chunkPeak = samples.reduce(0) { max($0, abs($1)) }
        // The web app decays by 0.9985 per 128-sample frame at 48 kHz (375 frames a second): about 4 s of memory
        // whatever the chunk size, so the decay here follows time.
        let decay = Float(pow(0.9985, Double(samples.count) / 16_000 * 375))
        peak = max(chunkPeak, peak * decay)
        let gain = max(1, min(12, 0.3 / max(peak, 0.01)))
        return gain == 1 ? samples : samples.map { max(-1, min(1, $0 * gain)) }
    }
}

/// Finds where speech starts: a level above the adaptive noise floor for `minMs`. The web app's `earlyOnset`.
struct SpeechOnset {
    static let minLevel: Float = 0.008
    static let noiseMargin: Float = 2.5
    static let minMs = 60.0
    private var noise: Float = 0
    private var speakingMs = 0.0
    private var fired = false

    /// Whether `samples` (16 kHz, raw level) are the chunk in which speech has lasted `minMs`; true once per stretch of speech.
    mutating func detect(_ samples: [Float]) -> Bool {
        guard !samples.isEmpty else { return false }
        let level = (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
        let ms = Double(samples.count) / 16
        if level > max(Self.minLevel, noise * Self.noiseMargin) {
            speakingMs += ms
        } else {
            noise = noise * 0.98 + level * 0.02
            speakingMs = 0
            fired = false
        }
        guard speakingMs >= Self.minMs, !fired else { return false }
        fired = true
        return true
    }
}

/// Keyword spotting over a take's 16 kHz audio, tuned as the web app's: gain control, one continuous stream, and a second
/// stream primed with the last 0.6 s at each speech onset (an isolated word after a pause is heard far more reliably when
/// a stream starts just before it). One thread calls `feed`. Costs about 2% of a core (the model decodes at 50x real time).
public final class KeywordDetector: @unchecked Sendable {
    static let ringSamples = 16_000
    static let prerollSamples = 9_600
    static let primedStreamSamples = 4 * 16_000
    static let repeatSamples = 24_000
    private let spotter: SherpaKeywordSpotter
    private let continuous: SherpaKeywordSpotter.AudioStream
    private var primed: SherpaKeywordSpotter.AudioStream?
    private var primedUntil = 0
    private var gain = KeywordGain()
    private var onset = SpeechOnset()
    private var ring: [Float] = []
    private var samplesSeen = 0
    private var lastHit: [String: Int] = [:]

    public init(model: KeywordModelFiles, settings: KeywordSettings) throws {
        spotter = try SherpaKeywordSpotter(model: model, keywords: settings.keywords, threshold: settings.threshold)
        continuous = spotter.makeStream()
    }

    /// The keywords completed by `samples` (16 kHz mono floats in [-1, 1]).
    /// The same word again within 1.5 s (the continuous and primed streams both hear it) counts once.
    public func feed(_ samples: [Float]) -> [KeywordHit] {
        guard !samples.isEmpty else { return [] }
        samplesSeen += samples.count
        let boosted = gain.apply(samples)
        ring.append(contentsOf: boosted)
        if ring.count > Self.ringSamples { ring.removeFirst(ring.count - Self.ringSamples) }
        var tags = continuous.feed(boosted[...])
        if let stream = primed {
            if samplesSeen > primedUntil { primed = nil } else { tags += stream.feed(boosted[...]) }
        }
        if onset.detect(samples) {
            let stream = spotter.makeStream()
            primed = stream
            primedUntil = samplesSeen + Self.primedStreamSamples
            tags += stream.feed(ring.suffix(Self.prerollSamples))
        }
        return tags.compactMap { tag in
            if let last = lastHit[tag], samplesSeen - last < Self.repeatSamples { return nil }
            lastHit[tag] = samplesSeen
            return KeywordHit(word: tag, seconds: Double(samplesSeen) / 16_000)
        }
    }
}
