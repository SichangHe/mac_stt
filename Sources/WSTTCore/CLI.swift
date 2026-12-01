import Foundation

public enum ComputePolicy: String, CaseIterable, Sendable {
    case ane
    case gpu
    case cpu
    case all

    public var explanation: String {
        switch self {
        case .ane: "CPU and Neural Engine are eligible; GPU is excluded"
        case .gpu: "CPU and GPU are eligible; Neural Engine is excluded"
        case .cpu: "only CPU is eligible"
        case .all: "Core ML may choose CPU, GPU, or Neural Engine"
        }
    }
}

public struct OutputOptions: Equatable, Sendable {
    // 🧑 “Results should be placed into the clipboard by default”
    public var copyToClipboard = true
    public var outputPath: String?

    public init(copyToClipboard: Bool = true, outputPath: String? = nil) {
        self.copyToClipboard = copyToClipboard
        self.outputPath = outputPath
    }
}

public struct ModelOptions: Equatable, Sendable {
    public var variant = Qwen3Variant.large
    public var language: String?
    public var compute = ComputePolicy.ane
    // 🧑 "dilation should only be. Turned on when. Explicitly said so."
    public var diarize = false
}

public struct TranscribeOptions: Equatable, Sendable {
    public let paths: [String]
    public let model: ModelOptions
    public let output: OutputOptions
    public var diarize: Bool { model.diarize }
    public var compute: ComputePolicy { model.compute }
}

public struct RecordOptions: Equatable, Sendable {
    public let inputPath: String?
    public let inputSpeed: Double
    public let model: ModelOptions
    public let output: OutputOptions
    public let keywords: KeywordOptions
    public var diarize: Bool { model.diarize }
    public var compute: ComputePolicy { model.compute }
}

public struct ServeOptions: Equatable, Sendable {
    public let model: ModelOptions
    public let output: OutputOptions

    public init(model: ModelOptions, output: OutputOptions) {
        self.model = model
        self.output = output
    }
}

public enum ControlVerb: String, CaseIterable, Sendable {
    case toggle, start, stop, status, quit

}

public enum Command: Equatable, Sendable {
    case help
    case doctor
    case setup(ModelOptions)
    case serve(ServeOptions)
    case control(ControlVerb)
    case transcribe(TranscribeOptions)
    case record(RecordOptions)
    case live(ModelOptions)
    case profileModels(paths: [String], compute: ComputePolicy)
}

public enum CLIError: Error, LocalizedError, Equatable {
    case missingCommand
    case missingValue(String)
    case missingInput(String)
    case unknownCommand(String)
    case unknownOption(String)
    case invalidCompute(String)
    case invalidValue(String, String)

    public var errorDescription: String? {
        switch self {
        case .missingCommand: "missing command"
        case .missingValue(let option): "missing value for \(option)"
        case .missingInput(let command): "\(command) needs at least one input path"
        case .unknownCommand(let command): "unknown command: \(command)"
        case .unknownOption(let option): "unknown option: \(option)"
        case .invalidCompute(let value): "invalid compute policy \(value); use ane, gpu, cpu, or all"
        case .invalidValue(let option, let value): "invalid value \(value) for \(option)"
        }
    }
}

public enum CLIParser {
    public static func parse(_ arguments: [String]) throws -> Command {
        guard let name = arguments.first else { throw CLIError.missingCommand }
        let rest = Array(arguments.dropFirst())
        switch name {
        case "help", "--help", "-h": return .help
        case "doctor":
            guard rest.isEmpty else { throw CLIError.unknownOption(rest[0]) }
            return .doctor
        case "setup":
            let parsed = try parseShared(rest, allowsDiarization: true, allowsInput: false)
            guard parsed.paths.isEmpty else { throw CLIError.unknownOption(parsed.paths[0]) }
            return .setup(parsed.model)
        case "serve":
            let parsed = try parseShared(rest, allowsDiarization: true, allowsInput: false)
            guard parsed.paths.isEmpty else { throw CLIError.unknownOption(parsed.paths[0]) }
            return .serve(ServeOptions(model: parsed.model, output: parsed.output))
        case "toggle", "start", "stop", "status", "quit":
            guard rest.isEmpty else { throw CLIError.unknownOption(rest[0]) }
            return .control(ControlVerb(rawValue: name)!)
        case "transcribe":
            let parsed = try parseShared(rest, allowsDiarization: true, allowsInput: false)
            // No files: live transcript of the microphone in this terminal.
            if parsed.paths.isEmpty { return .live(parsed.model) }
            return .transcribe(
                TranscribeOptions(
                    paths: parsed.paths,
                    model: parsed.model,
                    output: parsed.output
                ))
        case "record":
            let parsed = try parseShared(rest, allowsDiarization: true, allowsInput: true)
            guard parsed.paths.isEmpty else { throw CLIError.unknownOption(parsed.paths[0]) }
            return .record(
                RecordOptions(
                    inputPath: parsed.inputPath,
                    inputSpeed: parsed.speed,
                    model: parsed.model,
                    output: parsed.output,
                    keywords: parsed.keywords
                ))
        case "profile-model":
            let parsed = try parseShared(rest, allowsDiarization: false, allowsInput: false)
            guard !parsed.paths.isEmpty else { throw CLIError.missingInput(name) }
            guard parsed.output == OutputOptions() else {
                throw CLIError.unknownOption("output option")
            }
            return .profileModels(paths: parsed.paths, compute: parsed.model.compute)
        default: throw CLIError.unknownCommand(name)
        }
    }

    private static func parseShared(
        _ arguments: [String],
        allowsDiarization: Bool,
        allowsInput: Bool
    ) throws -> (
        paths: [String], inputPath: String?, speed: Double,
        model: ModelOptions, output: OutputOptions, keywords: KeywordOptions
    ) {
        var paths: [String] = []
        var inputPath: String?
        var speed = 1.0
        var model = ModelOptions()
        var output = OutputOptions()
        var keywords = KeywordOptions()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--diarize" where allowsDiarization:
                model.diarize = true
            case "--model":
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                guard let value = Qwen3Variant(rawValue: arguments[index]) else {
                    throw CLIError.invalidValue(argument, arguments[index])
                }
                model.variant = value
            case "--language":
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                model.language = arguments[index]
            case "--input-speed" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                guard let value = Double(arguments[index]), value > 0 else {
                    throw CLIError.invalidValue(argument, arguments[index])
                }
                speed = value
            case "--input" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                inputPath = arguments[index]
            case "--no-kws" where allowsInput:
                keywords.enabled = false
            case "--keywords" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                keywords.keywordsPath = arguments[index]
            case "--kws-threshold" where allowsInput:
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                guard let value = Float(arguments[index]), value > 0, value < 1 else {
                    throw CLIError.invalidValue(argument, arguments[index])
                }
                keywords.threshold = value
            case "--no-clipboard":
                output.copyToClipboard = false
            case "--output", "-o":
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                output.outputPath = arguments[index]
            case "--compute":
                index += 1
                guard index < arguments.count else { throw CLIError.missingValue(argument) }
                guard let value = ComputePolicy(rawValue: arguments[index]) else {
                    throw CLIError.invalidCompute(arguments[index])
                }
                model.compute = value
            case let value where value.hasPrefix("-"):
                throw CLIError.unknownOption(value)
            default:
                paths.append(argument)
            }
            index += 1
        }
        return (paths, inputPath, speed, model, output, keywords)
    }
}

public let usage = """
wstt — on-device Qwen3-ASR speech-to-text for Apple Silicon

usage:
  wstt setup [--model 1.7b|0.6b]      download and verify models, warm the Neural Engine cache
  wstt serve [--diarize] [--no-clipboard]   keep models warm and wait for toggle commands
  wstt toggle                        start recording; run again to stop, transcribe, and copy
  wstt start | stop                  start or stop recording explicitly
  wstt status                        report whether `serve` is idle or recording
  wstt quit                          exit the background `serve` (it also exits after 10 min idle)
  wstt transcribe                    live transcript in this terminal (--diarize: per speaker):
                                        space pauses, c copies text since the last copy, a copies all, q quits
  wstt record [--input FILE] [--diarize]    one take in this terminal; Control-C finishes
         while recording, an on-device spotter prints `kws: WORD t=SECONDS` lines on stderr for the words
         ATTENTION, POTATO, TOMATO, TORNADO: --no-kws, --keywords FILE (default ~/.config/wstt/keywords.txt),
         --kws-threshold 0.25. FILE lines are `▁AT T ENT ION [:boost] [#threshold] @TAG` (BPE pieces)
  wstt transcribe FILE... [--diarize]
  wstt profile-model MODEL.mlmodelc... [--compute ane|gpu|cpu|all]
  wstt doctor

options: --model 1.7b|0.6b  --language CODE (default: detect)  --compute ane|gpu|cpu|all
         --no-clipboard  -o PATH  --input-speed N (record --input pacing, default 1)

Bind `wstt toggle` to a key with any hotkey tool (Shortcuts, skhd, Raycast, Hammerspoon,
BetterTouchTool). The first `toggle` starts `serve` in the background if it is not running.
Compute `ane` means the audio encoder may use CPU and Neural Engine and the decoder CPU and GPU.
That is a configuration, not proof of placement: use `profile-model` and `powermetrics`.
"""
