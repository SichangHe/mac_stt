import FluidAudio
import Foundation
import XCTest

@testable import WSTTCore

final class KeywordOptionTests: XCTestCase {
    private func configDirectory(keywords: String?) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wstt-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let keywords { try keywords.write(to: directory.appendingPathComponent("keywords.txt"), atomically: true, encoding: .utf8) }
        return directory
    }

    func testRecordParsesKeywordFlagsAndOthersRejectThem() throws {
        guard case .record(let options) = try CLIParser.parse(["record", "--keywords", "k.txt", "--kws-threshold", "0.4"]) else {
            return XCTFail("wrong command")
        }
        XCTAssertEqual(options.keywords, KeywordOptions(enabled: true, keywordsPath: "k.txt", threshold: 0.4))
        guard case .record(let off) = try CLIParser.parse(["record", "--no-kws"]) else { return XCTFail("wrong command") }
        XCTAssertFalse(off.keywords.enabled)
        XCTAssertThrowsError(try CLIParser.parse(["transcribe", "a.wav", "--no-kws"]))
        XCTAssertThrowsError(try CLIParser.parse(["record", "--kws-threshold", "2"]))
    }

    func testDefaultIsTheWebAppsKeywordsAndThreshold() throws {
        let settings = try KeywordOptions().resolve(configDirectory: configDirectory(keywords: nil))
        XCTAssertEqual(settings?.threshold, 0.25)
        let lines = settings?.keywords.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines?.compactMap { $0.split(separator: "@").last.map(String.init) }, ["ATTENTION", "POTATO", "TOMATO", "TORNADO"])
        XCTAssertTrue(settings?.keywords.contains("▁PO T AT O #0.15 :2.0 @POTATO") == true)
    }

    func testConfigFileThenFlagOverrideAndOff() throws {
        let directory = try configDirectory(keywords: "▁HE LL O @HELLO\n")
        XCTAssertEqual(try KeywordOptions().resolve(configDirectory: directory)?.keywords, "▁HE LL O @HELLO")
        let other = directory.appendingPathComponent("other.txt")
        try "▁HI @HI".write(to: other, atomically: true, encoding: .utf8)
        XCTAssertEqual(try KeywordOptions(keywordsPath: other.path).resolve(configDirectory: directory)?.keywords, "▁HI @HI")
        XCTAssertNil(try KeywordOptions(enabled: false).resolve(configDirectory: directory))
        try " \n".write(to: other, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try KeywordOptions(keywordsPath: other.path).resolve(configDirectory: directory))
    }

    func testJobRequestFromAnOlderClientHasNoKeywords() throws {
        let json = #"{"kind":"record","paths":[],"speed":1,"diarize":false,"variant":"1.7b","compute":"ane"}"#
        XCTAssertNil(try JSONDecoder().decode(JobRequest.self, from: Data(json.utf8)).keywords)
    }
}

final class KeywordSignalTests: XCTestCase {
    func testQuietAudioIsBoostedAtMostTwelveFold() {
        var gain = KeywordGain()
        let boosted = gain.apply([Float](repeating: 0.01, count: 1_600))
        XCTAssertEqual(boosted[0], 0.12, accuracy: 1e-5)
        var loud = KeywordGain()
        XCTAssertEqual(loud.apply([0.5, -0.5]), [0.5, -0.5])
    }

    func testGainFollowsThePeakOfTheLastSeconds() {
        var gain = KeywordGain()
        _ = gain.apply([Float](repeating: 0.3, count: 1_600))
        XCTAssertEqual(gain.apply([Float](repeating: 0.01, count: 1_600))[0], 0.01, accuracy: 1e-4)
        // the peak falls from 0.3 to 0.025 in about 4.4 s, whatever the chunk size
        for _ in 0..<50 { _ = gain.apply([Float](repeating: 0.01, count: 1_600)) }
        XCTAssertEqual(gain.apply([Float](repeating: 0.01, count: 1_600))[0], 0.12, accuracy: 1e-3)
        var coarse = KeywordGain()
        _ = coarse.apply([Float](repeating: 0.3, count: 1_600))
        for _ in 0..<5 { _ = coarse.apply([Float](repeating: 0.01, count: 16_000)) }
        XCTAssertEqual(coarse.apply([Float](repeating: 0.01, count: 1_600))[0], 0.12, accuracy: 1e-3)
    }

    func testOnsetFiresOncePerStretchOfSpeechAndNotForABlip() {
        var onset = SpeechOnset()
        let quiet = [Float](repeating: 0.001, count: 800)
        let speech = [Float](repeating: 0.1, count: 800)
        for _ in 0..<10 { XCTAssertFalse(onset.detect(quiet)) }
        XCTAssertFalse(onset.detect(Array(speech.prefix(400))), "25 ms is a blip")
        XCTAssertFalse(onset.detect(quiet))
        XCTAssertFalse(onset.detect(Array(speech.prefix(400))))
        XCTAssertTrue(onset.detect(speech), "more than 60 ms of speech")
        XCTAssertFalse(onset.detect(speech), "same stretch")
        XCTAssertFalse(onset.detect(quiet))
        XCTAssertTrue(onset.detect(speech) || onset.detect(speech), "the next stretch fires again")
    }
}

/// Runs the real model (downloaded once into the cache): the model's own test clips, and the cost on real speech.
final class KeywordDetectorTests: XCTestCase {
    private func hits(_ detector: KeywordDetector, path: String, chunk: Int = 1_365) throws -> [KeywordHit] {
        let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: path))
        var hits: [KeywordHit] = []
        var index = 0
        while index < samples.count {
            hits += detector.feed(Array(samples[index..<min(samples.count, index + chunk)]))
            index += chunk
        }
        hits += detector.feed([Float](repeating: 0, count: 8_000))
        return hits
    }

    func testFindsKeywordsInTheModelsTestClipsAtTheRightTime() async throws {
        let model = try await KeywordAssets.ensure()
        let settings = KeywordSettings(keywords: "▁ L IGHT ▁UP @LIGHT_UP\n▁FOR E VER @FOREVER", threshold: 0.25)
        let clips = KeywordAssets.directory.appendingPathComponent("test_wavs")
        let first = try hits(KeywordDetector(model: model, settings: settings), path: clips.appendingPathComponent("0.wav").path)
        XCTAssertEqual(first.map(\.word), ["LIGHT_UP"])
        XCTAssertEqual(first[0].seconds, 3.2, accuracy: 1.0)
        let second = try hits(KeywordDetector(model: model, settings: settings), path: clips.appendingPathComponent("1.wav").path)
        XCTAssertEqual(second.map(\.word), ["FOREVER"])
        XCTAssertEqual(second[0].seconds, 11.1, accuracy: 1.0)
    }

    func testCostsAFewPercentOfOneCoreOnContinuousSpeech() async throws {
        let model = try await KeywordAssets.ensure()
        let detector = try KeywordDetector(model: model, settings: KeywordSettings(keywords: KeywordSettings.builtInKeywords, threshold: 0.25))
        let samples = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: "tests/data/librispeech-dev-clean-240s.wav"))
        var started = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &started)
        var index = 0
        var heard: [KeywordHit] = []
        while index < samples.count {
            heard += detector.feed(Array(samples[index..<min(samples.count, index + 1_365)]))
            index += 1_365
        }
        var ended = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ended)
        let cpu = Double(ended.tv_sec - started.tv_sec) + Double(ended.tv_nsec - started.tv_nsec) / 1e9
        let audio = Double(samples.count) / 16_000
        print("KWS COST: \(String(format: "%.2f", cpu)) CPU s for \(String(format: "%.0f", audio)) s of speech = \(String(format: "%.1f", cpu / audio * 100)) % of one core; hits: \(heard)")
        XCTAssertLessThan(cpu / audio, 0.10)
    }
}
