import Foundation

struct ProbeCLIOptions: Sendable {
    var jsonOutputPath: String?
    var installSpeechAssets: Bool = false
    var enableSpeechBenchmark: Bool = true
    var enableOCRPilot: Bool = true
    var enableModelProbe: Bool = true
    var showHelp: Bool = false
}

enum ProbeCLIError: LocalizedError {
    case missingValue(String)
    case unknownOption(String)

    var errorDescription: String? {
        switch self {
        case .missingValue(let flag):
            return "Missing argument value after \(flag)"
        case .unknownOption(let arg):
            return "Unknown option: \(arg)"
        }
    }
}

enum SkydiveProbeCLI {
    static let usageText = """
    Usage: SkydiveProbe [options]

    Options:
      --json <path>                 Write structured JSON baseline report to <path>
      --install-speech-assets       Opt-in: download/install SpeechTranscriber assets (ja_JP, en_US)
      --no-install-speech-assets    Do not download/install speech assets (default)
      --speech-benchmark            Run ja_JP progressive SpeechAnalyzer benchmark if installed (default)
      --no-speech-benchmark         Skip SpeechAnalyzer progressive benchmark
      --ocr-pilot                   Run local CoreGraphics/Vision EN+JA OCR pilot (default)
      --no-ocr-pilot                Skip Vision OCR pilot
      --model-probe                 Probe Foundation Models when available (default)
      --no-model-probe              Skip active Foundation Models token/generation probe
      -h, --help                    Print this help message
    """

    static func run(arguments: [String] = Array(CommandLine.arguments.dropFirst())) async -> Int32 {
        let options: ProbeCLIOptions
        do {
            options = try parseArguments(arguments)
        } catch {
            writeStderr("Error: \(error.localizedDescription)\n\n\(usageText)\n")
            return 2
        }

        if options.showHelp {
            print(usageText)
            return 0
        }

        let generatedAt = Date().ISO8601Format()

        let hostReport = await HostProbe.collect()
        let fmReport = await FoundationModelsProbe.collect(enableModelProbe: options.enableModelProbe)
        let speechReport = await SpeechProbe.collect(
            installAssets: options.installSpeechAssets,
            enableBenchmark: options.enableSpeechBenchmark
        )
        let visionReport = VisionOCRProbe.collect(enableOCRPilot: options.enableOCRPilot)

        let skippedItems = MarkdownSummary.collectSkippedItems(
            fm: fmReport,
            speech: speechReport,
            vision: visionReport
        )

        let report = ProbeReport(
            schemaVersion: "1.0.0",
            generatedAt: generatedAt,
            host: hostReport,
            foundationModels: fmReport,
            speech: speechReport,
            vision: visionReport,
            skippedItems: skippedItems
        )

        var resolvedJSONPath: String?
        if let rawPath = options.jsonOutputPath {
            let url = resolvePath(rawPath)
            resolvedJSONPath = url.path
            do {
                try writeJSONReport(report, to: url)
            } catch {
                writeStderr("Error writing JSON baseline to \(url.path): \(error.localizedDescription)\n")
                let markdown = MarkdownSummary.render(report: report, jsonOutputPath: nil)
                print(markdown)
                return 1
            }
        }

        let markdown = MarkdownSummary.render(report: report, jsonOutputPath: resolvedJSONPath)
        print(markdown)
        return 0
    }

    static func parseArguments(_ args: [String]) throws -> ProbeCLIOptions {
        var options = ProbeCLIOptions()
        var idx = 0

        while idx < args.count {
            let arg = args[idx]
            switch arg {
            case "-h", "--help":
                options.showHelp = true
            case "--json":
                idx += 1
                guard idx < args.count, !args[idx].isEmpty else {
                    throw ProbeCLIError.missingValue("--json")
                }
                options.jsonOutputPath = args[idx]
            case let prefixed where prefixed.hasPrefix("--json="):
                let value = String(prefixed.dropFirst("--json=".count))
                guard !value.isEmpty else {
                    throw ProbeCLIError.missingValue("--json=")
                }
                options.jsonOutputPath = value
            case "--install-speech-assets":
                options.installSpeechAssets = true
            case "--no-install-speech-assets":
                options.installSpeechAssets = false
            case "--speech-benchmark":
                options.enableSpeechBenchmark = true
            case "--no-speech-benchmark":
                options.enableSpeechBenchmark = false
            case "--ocr-pilot":
                options.enableOCRPilot = true
            case "--no-ocr-pilot":
                options.enableOCRPilot = false
            case "--model-probe":
                options.enableModelProbe = true
            case "--no-model-probe":
                options.enableModelProbe = false
            default:
                throw ProbeCLIError.unknownOption(arg)
            }
            idx += 1
        }

        return options
    }

    private static func resolvePath(_ rawPath: String) -> URL {
        let expanded = NSString(string: rawPath).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        return URL(fileURLWithPath: expanded, relativeTo: cwd).standardizedFileURL
    }

    private static func writeJSONReport(_ report: ProbeReport, to url: URL) throws {
        let parentDir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(report)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }

    private static func writeStderr(_ message: String) {
        if let data = message.data(using: .utf8) {
            try? FileHandle.standardError.write(contentsOf: data)
        }
    }
}
