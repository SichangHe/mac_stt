import CryptoKit
import Foundation

public enum KeywordAssetError: Error, LocalizedError {
    case download(Int)
    case checksum
    case extract(Int32)

    public var errorDescription: String? {
        switch self {
        case .download(let code): "could not download the keyword model (HTTP \(code))"
        case .checksum: "checksum mismatch for the keyword model download"
        case .extract(let status): "could not unpack the keyword model (tar exit \(status))"
        }
    }
}

/// The keyword spotter's model: sherpa-onnx's streaming Zipformer (3.3M parameters, int8, English, Apache-2.0),
/// the one the web app runs in WebAssembly. Cached in `$XDG_CACHE_HOME/wstt/kws` (default `~/.cache/wstt/kws`).
public enum KeywordAssets {
    static let name = "sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01"
    static let sha256 = "f170013b4716e41b62b9bfd809687c207cef798ef9bc6534d524e17af9b6561a"
    static let url = URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/\(name).tar.bz2")!
    static let suffix = "epoch-12-avg-2-chunk-16-left-64.int8.onnx"

    public static var directory: URL {
        let env = ProcessInfo.processInfo.environment
        let base = env["XDG_CACHE_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache")
        return base.appendingPathComponent("wstt/kws/\(name)")
    }

    public static var isInstalled: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("tokens.txt").path)
    }

    static func files(in directory: URL) -> KeywordModelFiles {
        KeywordModelFiles(
            encoder: directory.appendingPathComponent("encoder-\(suffix)").path,
            decoder: directory.appendingPathComponent("decoder-\(suffix)").path,
            joiner: directory.appendingPathComponent("joiner-\(suffix)").path,
            tokens: directory.appendingPathComponent("tokens.txt").path)
    }

    /// The cached model, downloaded and verified first when it is missing. The directory appears only once complete.
    public static func ensure() async throws -> KeywordModelFiles {
        let final = directory
        if isInstalled { return files(in: final) }
        let fm = FileManager.default
        let parent = final.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        log("downloading the keyword model (18 MB) to \(final.path)")
        let (download, response) = try await URLSession.shared.download(from: url)
        defer { try? fm.removeItem(at: download) }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw KeywordAssetError.download(http.statusCode) }
        let digest = SHA256.hash(data: try Data(contentsOf: download, options: .mappedIfSafe))
        guard digest.map({ String(format: "%02x", $0) }).joined() == sha256 else { throw KeywordAssetError.checksum }
        let staging = parent.appendingPathComponent(".unpack-\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.arguments = ["-xjf", download.path, "-C", staging.path]
        try tar.run()
        tar.waitUntilExit()
        guard tar.terminationStatus == 0 else { throw KeywordAssetError.extract(tar.terminationStatus) }
        try? fm.removeItem(at: final)
        try fm.moveItem(at: staging.appendingPathComponent(name), to: final)
        return files(in: final)
    }

    /// The model if it is already cached; never downloads.
    public static func cached() -> KeywordModelFiles? { isInstalled ? files(in: directory) : nil }

    private static func log(_ message: String) {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
    }
}
