import AppKit
import CoreGraphics
import Foundation
import SkydiveAudio
import SkydiveCore
import SkydiveEval
import SkydiveMotor
import SkydiveOrchestrator
import SkydivePerception
import SkydiveProviders
import SkydiveUI
import os

// MARK: - CLI Launch Mode Parsing (Zero SkydiveEval Execution on Normal Launch)

public struct T4CLILaunchOptions: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var trialsPerCase: Int
    public var gridFixtureExecutableURL: URL?
    public var hidInjectorExecutableURL: URL?
    public var suiteRunID: String?

    public init(
        outputJSONLURL: URL,
        trialsPerCase: Int = 20,
        gridFixtureExecutableURL: URL? = nil,
        hidInjectorExecutableURL: URL? = nil,
        suiteRunID: String? = nil
    ) {
        self.outputJSONLURL = outputJSONLURL
        self.trialsPerCase = max(1, trialsPerCase)
        self.gridFixtureExecutableURL = gridFixtureExecutableURL
        self.hidInjectorExecutableURL = hidInjectorExecutableURL
        self.suiteRunID = suiteRunID
    }
}

public struct LiveClickCLILaunchOptions: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var gridFixtureExecutableURL: URL?

    public init(
        outputJSONLURL: URL,
        gridFixtureExecutableURL: URL? = nil
    ) {
        self.outputJSONLURL = outputJSONLURL
        self.gridFixtureExecutableURL = gridFixtureExecutableURL
    }
}

public struct T1CLILaunchOptions: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL?
    public var pairCount: Int
    public var chartFixtureExecutableURL: URL?
    public var suiteRunID: String?

    public init(
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        pairCount: Int = 20,
        chartFixtureExecutableURL: URL? = nil,
        suiteRunID: String? = nil
    ) {
        self.outputJSONLURL = outputJSONLURL
        self.sidecarJSONLURL = sidecarJSONLURL
        self.pairCount = max(1, pairCount)
        self.chartFixtureExecutableURL = chartFixtureExecutableURL
        self.suiteRunID = suiteRunID
    }
}

public struct T3CLILaunchOptions: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL?
    public var trialsPerBranch: Int
    public var editorFixtureExecutableURL: URL?
    public var hidInjectorExecutableURL: URL?
    public var suiteRunID: String?

    public init(
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        trialsPerBranch: Int = 10,
        editorFixtureExecutableURL: URL? = nil,
        hidInjectorExecutableURL: URL? = nil,
        suiteRunID: String? = nil
    ) {
        self.outputJSONLURL = outputJSONLURL
        self.sidecarJSONLURL = sidecarJSONLURL
        self.trialsPerBranch = max(1, trialsPerBranch)
        self.editorFixtureExecutableURL = editorFixtureExecutableURL
        self.hidInjectorExecutableURL = hidInjectorExecutableURL
        self.suiteRunID = suiteRunID
    }
}

public struct T7CLILaunchOptions: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL?
    public var canvasFixtureExecutableURL: URL?
    public var suiteRunID: String?

    public init(
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        canvasFixtureExecutableURL: URL? = nil,
        suiteRunID: String? = nil
    ) {
        self.outputJSONLURL = outputJSONLURL
        self.sidecarJSONLURL = sidecarJSONLURL
        self.canvasFixtureExecutableURL = canvasFixtureExecutableURL
        self.suiteRunID = suiteRunID
    }
}

public struct SimulateScreenRecordingRevokedCLIOptions: Sendable, Equatable {
    public var screenshotOutputURL: URL?

    public init(screenshotOutputURL: URL? = nil) {
        self.screenshotOutputURL = screenshotOutputURL
    }
}

public struct SealM2ManifestCLILaunchOptions: Sendable, Equatable {
    public var evalDirectoryURL: URL
    public var suiteRunID: String?

    public init(
        evalDirectoryURL: URL,
        suiteRunID: String? = nil
    ) {
        self.evalDirectoryURL = evalDirectoryURL
        self.suiteRunID = suiteRunID
    }
}

public struct T1VoiceCLILaunchOptions: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL?
    public var pairCount: Int
    public var chartFixtureExecutableURL: URL?
    public var suiteRunID: String?

    public init(
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        pairCount: Int = T1VoiceRunnerConfiguration.canonicalPairCount,
        chartFixtureExecutableURL: URL? = nil,
        suiteRunID: String? = nil
    ) {
        self.outputJSONLURL = outputJSONLURL
        self.sidecarJSONLURL = sidecarJSONLURL
        self.pairCount = max(1, pairCount)
        self.chartFixtureExecutableURL = chartFixtureExecutableURL
        self.suiteRunID = suiteRunID
    }
}

public struct T2CLILaunchOptions: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL?
    public var negationTrialCount: Int
    public var noteFixtureAExecutableURL: URL?
    public var suiteRunID: String?

    public init(
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        negationTrialCount: Int = T2RunnerConfiguration.canonicalNegationTrialCount,
        noteFixtureAExecutableURL: URL? = nil,
        suiteRunID: String? = nil
    ) {
        self.outputJSONLURL = outputJSONLURL
        self.sidecarJSONLURL = sidecarJSONLURL
        self.negationTrialCount = max(1, negationTrialCount)
        self.noteFixtureAExecutableURL = noteFixtureAExecutableURL
        self.suiteRunID = suiteRunID
    }
}

public struct T3VoiceCLILaunchOptions: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL?
    public var trialsPerBranch: Int
    public var editorFixtureExecutableURL: URL?
    public var hidInjectorExecutableURL: URL?
    public var suiteRunID: String?

    public init(
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        trialsPerBranch: Int = T3VoiceRunnerConfiguration.canonicalTrialsPerBranch,
        editorFixtureExecutableURL: URL? = nil,
        hidInjectorExecutableURL: URL? = nil,
        suiteRunID: String? = nil
    ) {
        self.outputJSONLURL = outputJSONLURL
        self.sidecarJSONLURL = sidecarJSONLURL
        self.trialsPerBranch = max(1, trialsPerBranch)
        self.editorFixtureExecutableURL = editorFixtureExecutableURL
        self.hidInjectorExecutableURL = hidInjectorExecutableURL
        self.suiteRunID = suiteRunID
    }
}

public struct T9CLILaunchOptions: Sendable, Equatable {
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL?
    public var trialsPerSteeringSubTask: Int
    public var chartFixtureExecutableURL: URL?
    public var noteFixtureAExecutableURL: URL?
    public var noteFixtureBExecutableURL: URL?
    public var suiteRunID: String?

    public init(
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        trialsPerSteeringSubTask: Int = T9RunnerConfiguration.canonicalTrialsPerSteeringSubTask,
        chartFixtureExecutableURL: URL? = nil,
        noteFixtureAExecutableURL: URL? = nil,
        noteFixtureBExecutableURL: URL? = nil,
        suiteRunID: String? = nil
    ) {
        self.outputJSONLURL = outputJSONLURL
        self.sidecarJSONLURL = sidecarJSONLURL
        self.trialsPerSteeringSubTask = max(1, trialsPerSteeringSubTask)
        self.chartFixtureExecutableURL = chartFixtureExecutableURL
        self.noteFixtureAExecutableURL = noteFixtureAExecutableURL
        self.noteFixtureBExecutableURL = noteFixtureBExecutableURL
        self.suiteRunID = suiteRunID
    }
}

public struct SealM3ManifestCLILaunchOptions: Sendable, Equatable {
    public var evalDirectoryURL: URL
    public var manifestOutputURL: URL
    public var suiteRunID: String?
    public var allowDirtyDevRun: Bool

    public init(
        targetPathURL: URL,
        suiteRunID: String? = nil,
        allowDirtyDevRun: Bool = false
    ) {
        let std = targetPathURL.standardizedFileURL
        if std.pathExtension.lowercased() == "json" {
            self.evalDirectoryURL = std.deletingLastPathComponent().standardizedFileURL
            self.manifestOutputURL = std
        } else {
            self.evalDirectoryURL = std
            self.manifestOutputURL = std.appendingPathComponent("m3-suite-manifest.json", isDirectory: false)
        }
        self.suiteRunID = suiteRunID
        self.allowDirtyDevRun = allowDirtyDevRun
    }
}

public enum SkydiveLaunchMode: Sendable, Equatable {
    case normalApp
    case help
    case evalT4(T4CLILaunchOptions)
    case evalLiveClick(LiveClickCLILaunchOptions)
    case evalT1(T1CLILaunchOptions)
    case evalT3(T3CLILaunchOptions)
    case evalT7(T7CLILaunchOptions)
    case evalT1Voice(T1VoiceCLILaunchOptions)
    case evalT2(T2CLILaunchOptions)
    case evalT3Voice(T3VoiceCLILaunchOptions)
    case evalT9(T9CLILaunchOptions)
    case simulateScreenRecordingRevoked(SimulateScreenRecordingRevokedCLIOptions)
    case sealM2Manifest(SealM2ManifestCLILaunchOptions)
    case sealM3Manifest(SealM3ManifestCLILaunchOptions)
}

public enum SkydiveLaunchArgumentError: Error, LocalizedError, Sendable, Equatable {
    case missingValue(flag: String)
    case invalidPositiveInteger(flag: String, rawValue: String)
    case conflictingEvalModes
    case unknownArgument(String)

    public var errorDescription: String? {
        switch self {
        case .missingValue(let flag):
            return "Missing required value after \(flag)."
        case .invalidPositiveInteger(let flag, let rawValue):
            return "Expected a positive integer after \(flag), got '\(rawValue)'."
        case .conflictingEvalModes:
            return "Cannot combine multiple --eval-*, --simulate-screen-recording-revoked, --seal-m2-manifest, or --seal-m3-manifest modes in the same invocation."
        case .unknownArgument(let arg):
            return "Unrecognised command-line argument '\(arg)'."
        }
    }
}

public enum SkydiveLaunchParser {
    public static let usageText = """
    Usage:
      SkydiveApp
      SkydiveApp --eval-t1-voice <output.jsonl> [--pair-count 20] [--sidecar-jsonl <path>] [--chart-fixture-path <path>] [--suite-run-id <id>]
      SkydiveApp --eval-t2 <output.jsonl> [--negation-trials 20] [--sidecar-jsonl <path>] [--note-fixture-a-path <path>] [--suite-run-id <id>]
      SkydiveApp --eval-t3-voice <output.jsonl> [--trials-per-branch 10] [--sidecar-jsonl <path>] [--editor-fixture-path <path>] [--hid-injector-path <path>] [--suite-run-id <id>]
      SkydiveApp --eval-t9 <output.jsonl> [--trials-per-subtask 5] [--sidecar-jsonl <path>] [--chart-fixture-path <path>] [--note-fixture-a-path <path>] [--note-fixture-b-path <path>] [--suite-run-id <id>]
      SkydiveApp --seal-m3-manifest <eval-dir|m3-suite-manifest.json> [--suite-run-id <id>] [--allow-dirty-dev-run]
      SkydiveApp --eval-t1 <output.jsonl> [--pair-count 20] [--sidecar-jsonl <path>] [--chart-fixture-path <path>] [--suite-run-id <id>]
      SkydiveApp --eval-t3 <output.jsonl> [--trials-per-branch 10] [--sidecar-jsonl <path>] [--editor-fixture-path <path>] [--hid-injector-path <path>] [--suite-run-id <id>]
      SkydiveApp --eval-t7 <output.jsonl> [--sidecar-jsonl <path>] [--canvas-fixture-path <path>] [--suite-run-id <id>]
      SkydiveApp --eval-t4 <output.jsonl> [--trials-per-case 20] [--grid-fixture-path <path>] [--hid-injector-path <path>] [--suite-run-id <id>]
      SkydiveApp --eval-live-click <output.jsonl> [--grid-fixture-path <path>]
      SkydiveApp --simulate-screen-recording-revoked [<screenshot.png>]
      SkydiveApp --seal-m2-manifest <eval-dir> [--suite-run-id <id>]
    """

    public static func parse(arguments: [String]) throws -> SkydiveLaunchMode {
        if arguments.contains("--help") || arguments.contains("-h") {
            return .help
        }

        var t4OutputURL: URL?
        var liveClickOutputURL: URL?
        var t1OutputURL: URL?
        var t3OutputURL: URL?
        var t7OutputURL: URL?
        var t1VoiceOutputURL: URL?
        var t2OutputURL: URL?
        var t3VoiceOutputURL: URL?
        var t9OutputURL: URL?
        var simulateScreenRecRequested = false
        var simulateScreenRecScreenshotURL: URL?
        var sealM2ManifestEvalDirURL: URL?
        var sealM3ManifestTargetURL: URL?
        var allowDirtyDevRun = false

        var trialsPerCase: Int = 20
        var pairCount: Int = 20
        var trialsPerBranch: Int = 10
        var negationTrials: Int?
        var trialsPerSubTask: Int = 5
        var sidecarJSONLURL: URL?
        var suiteRunID: String?

        var gridFixtureURL: URL?
        var chartFixtureURL: URL?
        var editorFixtureURL: URL?
        var canvasFixtureURL: URL?
        var noteFixtureAURL: URL?
        var noteFixtureBURL: URL?
        var hidInjectorURL: URL?

        var index = 0
        func nextValue(after flag: String) throws -> String {
            index += 1
            guard index < arguments.count else {
                throw SkydiveLaunchArgumentError.missingValue(flag: flag)
            }
            let raw = arguments[index].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else {
                throw SkydiveLaunchArgumentError.missingValue(flag: flag)
            }
            return raw
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--eval-t4":
                let rawPath = try nextValue(after: arg)
                t4OutputURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--eval-live-click":
                let rawPath = try nextValue(after: arg)
                liveClickOutputURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--eval-t1":
                let rawPath = try nextValue(after: arg)
                t1OutputURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--eval-t3":
                let rawPath = try nextValue(after: arg)
                t3OutputURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--eval-t7":
                let rawPath = try nextValue(after: arg)
                t7OutputURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--eval-t1-voice":
                let rawPath = try nextValue(after: arg)
                t1VoiceOutputURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--eval-t2":
                let rawPath = try nextValue(after: arg)
                t2OutputURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--eval-t3-voice":
                let rawPath = try nextValue(after: arg)
                t3VoiceOutputURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--eval-t9":
                let rawPath = try nextValue(after: arg)
                t9OutputURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--simulate-screen-recording-revoked":
                simulateScreenRecRequested = true
                if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") {
                    index += 1
                    let rawPath = arguments[index].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rawPath.isEmpty {
                        simulateScreenRecScreenshotURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL
                    }
                }

            case "--seal-m2-manifest":
                let rawPath = try nextValue(after: arg)
                sealM2ManifestEvalDirURL = URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL

            case "--seal-m3-manifest":
                let rawPath = try nextValue(after: arg)
                let isJSONFile = rawPath.lowercased().hasSuffix(".json")
                sealM3ManifestTargetURL = URL(fileURLWithPath: rawPath, isDirectory: !isJSONFile).standardizedFileURL

            case "--allow-dirty-dev-run":
                allowDirtyDevRun = true

            case "--trials-per-case":
                let raw = try nextValue(after: arg)
                guard let parsed = Int(raw), parsed > 0 else {
                    throw SkydiveLaunchArgumentError.invalidPositiveInteger(flag: arg, rawValue: raw)
                }
                trialsPerCase = parsed

            case "--pair-count":
                let raw = try nextValue(after: arg)
                guard let parsed = Int(raw), parsed > 0 else {
                    throw SkydiveLaunchArgumentError.invalidPositiveInteger(flag: arg, rawValue: raw)
                }
                pairCount = parsed

            case "--trials-per-branch":
                let raw = try nextValue(after: arg)
                guard let parsed = Int(raw), parsed > 0 else {
                    throw SkydiveLaunchArgumentError.invalidPositiveInteger(flag: arg, rawValue: raw)
                }
                trialsPerBranch = parsed

            case "--negation-trials":
                let raw = try nextValue(after: arg)
                guard let parsed = Int(raw), parsed > 0 else {
                    throw SkydiveLaunchArgumentError.invalidPositiveInteger(flag: arg, rawValue: raw)
                }
                negationTrials = parsed

            case "--trials-per-subtask":
                let raw = try nextValue(after: arg)
                guard let parsed = Int(raw), parsed > 0 else {
                    throw SkydiveLaunchArgumentError.invalidPositiveInteger(flag: arg, rawValue: raw)
                }
                trialsPerSubTask = parsed

            case "--sidecar-jsonl":
                let rawPath = try nextValue(after: arg)
                sidecarJSONLURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--suite-run-id":
                suiteRunID = try nextValue(after: arg)

            case "--grid-fixture-path":
                let rawPath = try nextValue(after: arg)
                gridFixtureURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--chart-fixture-path":
                let rawPath = try nextValue(after: arg)
                chartFixtureURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--editor-fixture-path":
                let rawPath = try nextValue(after: arg)
                editorFixtureURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--canvas-fixture-path":
                let rawPath = try nextValue(after: arg)
                canvasFixtureURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--note-fixture-a-path", "--note-fixture-path":
                let rawPath = try nextValue(after: arg)
                noteFixtureAURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--note-fixture-b-path":
                let rawPath = try nextValue(after: arg)
                noteFixtureBURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            case "--hid-injector-path":
                let rawPath = try nextValue(after: arg)
                hidInjectorURL = URL(fileURLWithPath: rawPath, isDirectory: false).standardizedFileURL

            default:
                // Ignore macOS LaunchServices / AppKit arguments such as -psn_*, -NS*, -Apple*
                if arg.hasPrefix("-psn_") || arg == "-NSDocumentRevisionsDebugMode" {
                    if arg == "-NSDocumentRevisionsDebugMode",
                       index + 1 < arguments.count,
                       !arguments[index + 1].hasPrefix("-") {
                        index += 1
                    }
                    break
                }
                if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") {
                    if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-") {
                        index += 1
                    }
                    break
                }
                throw SkydiveLaunchArgumentError.unknownArgument(arg)
            }
            index += 1
        }

        let requestedModeCount = [
            t4OutputURL != nil,
            liveClickOutputURL != nil,
            t1OutputURL != nil,
            t3OutputURL != nil,
            t7OutputURL != nil,
            t1VoiceOutputURL != nil,
            t2OutputURL != nil,
            t3VoiceOutputURL != nil,
            t9OutputURL != nil,
            simulateScreenRecRequested,
            sealM2ManifestEvalDirURL != nil,
            sealM3ManifestTargetURL != nil
        ].filter { $0 }.count

        if requestedModeCount > 1 {
            throw SkydiveLaunchArgumentError.conflictingEvalModes
        }

        if let t4OutputURL {
            return .evalT4(
                T4CLILaunchOptions(
                    outputJSONLURL: t4OutputURL,
                    trialsPerCase: trialsPerCase,
                    gridFixtureExecutableURL: gridFixtureURL,
                    hidInjectorExecutableURL: hidInjectorURL,
                    suiteRunID: suiteRunID
                )
            )
        }

        if let liveClickOutputURL {
            return .evalLiveClick(
                LiveClickCLILaunchOptions(
                    outputJSONLURL: liveClickOutputURL,
                    gridFixtureExecutableURL: gridFixtureURL
                )
            )
        }

        if let t1OutputURL {
            return .evalT1(
                T1CLILaunchOptions(
                    outputJSONLURL: t1OutputURL,
                    sidecarJSONLURL: sidecarJSONLURL,
                    pairCount: pairCount,
                    chartFixtureExecutableURL: chartFixtureURL,
                    suiteRunID: suiteRunID
                )
            )
        }

        if let t3OutputURL {
            return .evalT3(
                T3CLILaunchOptions(
                    outputJSONLURL: t3OutputURL,
                    sidecarJSONLURL: sidecarJSONLURL,
                    trialsPerBranch: trialsPerBranch,
                    editorFixtureExecutableURL: editorFixtureURL,
                    hidInjectorExecutableURL: hidInjectorURL,
                    suiteRunID: suiteRunID
                )
            )
        }

        if let t7OutputURL {
            return .evalT7(
                T7CLILaunchOptions(
                    outputJSONLURL: t7OutputURL,
                    sidecarJSONLURL: sidecarJSONLURL,
                    canvasFixtureExecutableURL: canvasFixtureURL,
                    suiteRunID: suiteRunID
                )
            )
        }

        if let t1VoiceOutputURL {
            return .evalT1Voice(
                T1VoiceCLILaunchOptions(
                    outputJSONLURL: t1VoiceOutputURL,
                    sidecarJSONLURL: sidecarJSONLURL,
                    pairCount: pairCount,
                    chartFixtureExecutableURL: chartFixtureURL,
                    suiteRunID: suiteRunID
                )
            )
        }

        if let t2OutputURL {
            return .evalT2(
                T2CLILaunchOptions(
                    outputJSONLURL: t2OutputURL,
                    sidecarJSONLURL: sidecarJSONLURL,
                    negationTrialCount: negationTrials ?? trialsPerCase,
                    noteFixtureAExecutableURL: noteFixtureAURL,
                    suiteRunID: suiteRunID
                )
            )
        }

        if let t3VoiceOutputURL {
            return .evalT3Voice(
                T3VoiceCLILaunchOptions(
                    outputJSONLURL: t3VoiceOutputURL,
                    sidecarJSONLURL: sidecarJSONLURL,
                    trialsPerBranch: trialsPerBranch,
                    editorFixtureExecutableURL: editorFixtureURL,
                    hidInjectorExecutableURL: hidInjectorURL,
                    suiteRunID: suiteRunID
                )
            )
        }

        if let t9OutputURL {
            return .evalT9(
                T9CLILaunchOptions(
                    outputJSONLURL: t9OutputURL,
                    sidecarJSONLURL: sidecarJSONLURL,
                    trialsPerSteeringSubTask: trialsPerSubTask,
                    chartFixtureExecutableURL: chartFixtureURL,
                    noteFixtureAExecutableURL: noteFixtureAURL,
                    noteFixtureBExecutableURL: noteFixtureBURL,
                    suiteRunID: suiteRunID
                )
            )
        }

        if simulateScreenRecRequested {
            return .simulateScreenRecordingRevoked(
                SimulateScreenRecordingRevokedCLIOptions(
                    screenshotOutputURL: simulateScreenRecScreenshotURL
                )
            )
        }

        if let sealM2ManifestEvalDirURL {
            return .sealM2Manifest(
                SealM2ManifestCLILaunchOptions(
                    evalDirectoryURL: sealM2ManifestEvalDirURL,
                    suiteRunID: suiteRunID
                )
            )
        }

        if let sealM3ManifestTargetURL {
            return .sealM3Manifest(
                SealM3ManifestCLILaunchOptions(
                    targetPathURL: sealM3ManifestTargetURL,
                    suiteRunID: suiteRunID,
                    allowDirtyDevRun: allowDirtyDevRun
                )
            )
        }

        return .normalApp
    }
}

// MARK: - Quartz Own-Surface & Self-Exclusion Aggregator

/// Aggregates all Skydive-owned AppKit windows into a single `OwnSurfaceSnapshot` in global top-left
/// Quartz points via `QuartzScreenGeometry` (`CGDisplayBounds(CGMainDisplayID()).height`) and synchronizes
/// non-overlay window `CGWindowID`s (`SkydiveHUDPanel`, `SkydiveSettingsWindow`, `OnboardingWindow`)
/// into `ExcludedWindowBox` without clobbering `OverlayWindowCoordinator`'s overlay/dismiss window IDs.
@MainActor
public final class OwnSurfaceAggregator {
    public let ownSurfaceBox: OwnSurfaceBox
    public let excludedWindowBox: ExcludedWindowBox?

    private let primaryDisplayHeightProvider: @Sendable () -> CGFloat
    private let onSnapshotPublished: (OwnSurfaceSnapshot) -> Void
    private let onHUDStopButtonRectPublished: ((CGRect?) -> Void)?
    public var onExcludedWindowIDsChanged: ((Set<UInt32>) -> Void)?

    private weak var hudPanel: SkydiveHUDPanel?
    private weak var settingsWindow: NSWindow?
    private weak var onboardingWindow: NSWindow?
    private var hudWindowObservers: [NSObjectProtocol] = []
    private var settingsWindowObservers: [NSObjectProtocol] = []
    private var onboardingWindowObservers: [NSObjectProtocol] = []
    private var overlayDismissRectsQuartzPt: [CGRect] = []
    private var managedNonOverlayWindowIDs: Set<UInt32> = []

    public init(
        ownSurfaceBox: OwnSurfaceBox = OwnSurfaceBox(initialSnapshot: .empty),
        excludedWindowBox: ExcludedWindowBox? = nil,
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat = {
            CGDisplayBounds(CGMainDisplayID()).height
        },
        onSnapshotPublished: @escaping (OwnSurfaceSnapshot) -> Void,
        onHUDStopButtonRectPublished: ((CGRect?) -> Void)? = nil,
        onExcludedWindowIDsChanged: ((Set<UInt32>) -> Void)? = nil
    ) {
        self.ownSurfaceBox = ownSurfaceBox
        self.excludedWindowBox = excludedWindowBox
        self.primaryDisplayHeightProvider = primaryDisplayHeightProvider
        self.onSnapshotPublished = onSnapshotPublished
        self.onHUDStopButtonRectPublished = onHUDStopButtonRectPublished
        self.onExcludedWindowIDsChanged = onExcludedWindowIDsChanged
    }

    public func attachHUDPanel(_ panel: SkydiveHUDPanel) {
        removeObservers(&hudWindowObservers)
        self.hudPanel = panel
        panel.ownSurfaceBox = ownSurfaceBox
        panel.onOwnSurfaceChanged = { [weak self] _ in
            self?.republish()
        }
        hudWindowObservers = installGeometryObservers(for: panel)
        republish()
    }

    public func attachSettingsWindowController(_ controller: SkydiveSettingsWindowController) {
        controller.ownSurfaceBox = ownSurfaceBox
        controller.onOwnSurfaceChanged = { [weak self] _ in
            self?.republish()
        }
        attachSettingsWindow(controller.settingsWindow)
    }

    public func attachSettingsWindow(_ window: NSWindow?) {
        removeObservers(&settingsWindowObservers)
        self.settingsWindow = window
        if let window {
            settingsWindowObservers = installGeometryObservers(for: window)
        }
        republish()
    }

    public func attachOnboardingWindowController(_ controller: OnboardingWindowController) {
        controller.ownSurfaceBox = ownSurfaceBox
        controller.onOwnSurfaceChanged = { [weak self] _ in
            self?.republish()
        }
        attachOnboardingWindow(controller.onboardingWindow)
    }

    public func attachOnboardingWindow(_ window: NSWindow?) {
        removeObservers(&onboardingWindowObservers)
        self.onboardingWindow = window
        if let window {
            onboardingWindowObservers = installGeometryObservers(for: window)
        }
        republish()
    }

    public func detachAllWindowObservers() {
        removeObservers(&hudWindowObservers)
        removeObservers(&settingsWindowObservers)
        removeObservers(&onboardingWindowObservers)
        if let excludedWindowBox, !managedNonOverlayWindowIDs.isEmpty {
            excludedWindowBox.remove(managedNonOverlayWindowIDs)
            managedNonOverlayWindowIDs.removeAll()
            onExcludedWindowIDsChanged?(excludedWindowBox.read())
        }
    }

    private func installGeometryObservers(for window: NSWindow) -> [NSObjectProtocol] {
        let notificationNames: [Notification.Name] = [
            NSWindow.didMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification
        ]
        return notificationNames.map { name in
            NotificationCenter.default.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.republish()
                }
            }
        }
    }

    private func removeObservers(_ list: inout [NSObjectProtocol]) {
        for observer in list {
            NotificationCenter.default.removeObserver(observer)
        }
        list.removeAll()
    }

    public func updateOverlayDismissRectsQuartzPt(_ rectsQuartzPt: [CGRect]) {
        self.overlayDismissRectsQuartzPt = rectsQuartzPt
        republish()
    }

    private func synchronizeNonOverlayExcludedWindowIDs() {
        guard let excludedWindowBox else {
            return
        }
        var currentIDs = Set<UInt32>()
        if let hudID = hudPanel?.cgWindowID {
            currentIDs.insert(hudID)
        }
        if let settingsWindow, settingsWindow.windowNumber > 0 {
            currentIDs.insert(UInt32(settingsWindow.windowNumber))
        }
        if let onboardingWindow, onboardingWindow.windowNumber > 0 {
            currentIDs.insert(UInt32(onboardingWindow.windowNumber))
        }
        guard currentIDs != managedNonOverlayWindowIDs else {
            return
        }
        let staleIDs = managedNonOverlayWindowIDs.subtracting(currentIDs)
        if !staleIDs.isEmpty {
            excludedWindowBox.remove(staleIDs)
        }
        if !currentIDs.isEmpty {
            excludedWindowBox.insert(currentIDs)
        }
        managedNonOverlayWindowIDs = currentIDs
        onExcludedWindowIDsChanged?(excludedWindowBox.read())
    }

    @discardableResult
    public func republish() -> OwnSurfaceSnapshot {
        synchronizeNonOverlayExcludedWindowIDs()

        let primaryHeightPt = primaryDisplayHeightProvider()

        let hudQuartz: CGRect?
        let hudStopQuartz: CGRect?
        let composerFocused: Bool
        if let hudPanel {
            if hudPanel.isVisible {
                let panelQuartz = hudPanel.frameQuartzPt(primaryScreenHeightPt: primaryHeightPt)
                hudQuartz = panelQuartz
                hudStopQuartz = Self.resolveHUDStopButtonRectQuartzPt(
                    in: hudPanel,
                    hudRectQuartzPt: panelQuartz,
                    primaryScreenHeightPt: primaryHeightPt
                )
            } else {
                hudQuartz = nil
                hudStopQuartz = nil
            }
            composerFocused = hudPanel.isVisible && hudPanel.isComposerFocused
        } else {
            hudQuartz = nil
            hudStopQuartz = nil
            composerFocused = false
        }

        let settingsQuartz: CGRect?
        if let settingsWindow, settingsWindow.isVisible, !settingsWindow.isMiniaturized {
            settingsQuartz = QuartzScreenGeometry.quartzRect(
                fromAppKit: settingsWindow.frame,
                primaryScreenHeightPt: primaryHeightPt
            )
        } else {
            settingsQuartz = nil
        }

        let onboardingQuartz: CGRect?
        if let onboardingWindow, onboardingWindow.isVisible, !onboardingWindow.isMiniaturized {
            onboardingQuartz = QuartzScreenGeometry.quartzRect(
                fromAppKit: onboardingWindow.frame,
                primaryScreenHeightPt: primaryHeightPt
            )
        } else {
            onboardingQuartz = nil
        }

        let snapshot = OwnSurfaceSnapshot(
            hudRectQuartzPt: hudQuartz,
            settingsRectQuartzPt: settingsQuartz,
            onboardingRectQuartzPt: onboardingQuartz,
            overlayDismissRectsQuartzPt: overlayDismissRectsQuartzPt,
            isComposerFocused: composerFocused
        )
        ownSurfaceBox.write(snapshot)
        onHUDStopButtonRectPublished?(hudStopQuartz)
        onSnapshotPublished(snapshot)
        return snapshot
    }

    public static func resolveHUDStopButtonRectQuartzPt(
        in panel: SkydiveHUDPanel,
        hudRectQuartzPt: CGRect,
        primaryScreenHeightPt: CGFloat
    ) -> CGRect {
        panel.contentView?.layoutSubtreeIfNeeded()
        let safeInset = hudRectQuartzPt.insetBy(dx: 4, dy: 4)
        let headerTopRightBounds = CGRect(
            x: hudRectQuartzPt.midX,
            y: hudRectQuartzPt.minY + 2.0,
            width: max(16.0, (hudRectQuartzPt.width * 0.5) - 2.0),
            height: max(16.0, min(64.0, hudRectQuartzPt.height - 4.0))
        )
        if let rootContent = panel.contentView,
           let appKitFrame = locateStopButtonAppKitFrame(in: rootContent) {
            let quartzRect = QuartzScreenGeometry.quartzRect(
                fromAppKit: appKitFrame,
                primaryScreenHeightPt: primaryScreenHeightPt
            )
            let centerPt = CGPoint(x: quartzRect.midX, y: quartzRect.midY)
            if headerTopRightBounds.contains(centerPt),
               quartzRect.width >= 16,
               quartzRect.width <= 120,
               quartzRect.height >= 12,
               quartzRect.height <= 48 {
                return quartzRect.insetBy(dx: -2.0, dy: -2.0)
            }
        }
        let width: CGFloat = 48.0
        let height: CGFloat = 26.0
        let originX = min(max(hudRectQuartzPt.maxX - 90.0, safeInset.minX), max(safeInset.minX, safeInset.maxX - width))
        let originY = min(max(hudRectQuartzPt.minY + 11.5, safeInset.minY), max(safeInset.minY, safeInset.maxY - height))
        return CGRect(x: originX, y: originY, width: width, height: height).insetBy(dx: -2.0, dy: -2.0)
    }

    private static func locateStopButtonAppKitFrame(in root: Any) -> NSRect? {
        guard let proto = root as? (any NSAccessibilityProtocol) else {
            return nil
        }
        let ident = proto.accessibilityIdentifier()
        let label = proto.accessibilityLabel()
        let title = proto.accessibilityTitle()
        let role = proto.accessibilityRole()
        if ident == "hud.header.stopButton" || (role == .button && (title == "Stop" || label == "Stop")) {
            let frame = proto.accessibilityFrame()
            if frame.width > 1 && frame.height > 1 {
                return frame
            }
        }
        if let children = proto.accessibilityChildren() {
            for child in children {
                if let found = locateStopButtonAppKitFrame(in: child) {
                    return found
                }
            }
        }
        return nil
    }
}

// MARK: - Live AppEnvironment Composition Root (M1a + M1b + M2 + M3)

/// Explicit Milestone 1a + 1b + 2 + 3 live dependency composition root (`M3_PLAN.md` §1.1, §2.2, §2.4, §5.3;
/// `M2_PLAN.md` §1.1, §2.2, §2.4; `DESIGN.md` §2.2, §4.1–§4.10, §6.3–§6.5).
///
/// - Composes `MultimodalPerceptionService`, `OverlayWindowCoordinator`, `PostActionVerifier`,
///   `LiveSpeechAssetManager`, `SpeechInputService` (`.liveMicrophone` on normal launch vs `.pcmEvaluationOnly`
///   with `DisabledEvalMicrophoneDriver` across CLI eval modes so `0` live mic taps occur), `SpeechOutputService`,
///   and `CustomInstructionStore` (`~/Library/Application Support/Skydive/custom-instructions.json` on normal launch
///   vs isolated per-suite scratch files for `--eval-t1-voice`, `--eval-t2`, `--eval-t3-voice`, and `--eval-t9`).
/// - First launch defaults exclusively to on-device `AppleFMBackend` with zero silent cloud or local-server
///   substitution (`modelNotReady` fails closed into `.paused(.modelUnavailable(.modelNotReady))`).
@MainActor
public final class AppEnvironment {
    public let launchMode: SkydiveLaunchMode
    public let syntheticEventNonce: SyntheticEventNonce
    public let motorFreezeGate: MotorFreezeGate
    public let ownSurfaceBox: OwnSurfaceBox
    public let excludedWindowBox: ExcludedWindowBox
    public let axRegistry: AXElementRegistry
    public let snapshotter: AXSnapshotter
    public let frameDiffTracker: FrameDiffTracker
    public let roiCropper: ROICropper
    public let screenCaptureService: ScreenCaptureService
    public let visionSupplementer: VisionSupplementer
    public let multimodalPerception: MultimodalPerceptionService
    public let abortController: AbortController
    public let actionExecutor: ActionExecutor
    public let postActionVerifier: PostActionVerifier
    public let contextBudgeter: ContextBudgeter
    public let keychainSecretStore: KeychainSecretStore
    public let configurationStore: any ProviderConfigurationStoring
    public let ollamaClassifier: any OllamaLocalityClassifying
    public let capabilityProber: any ConnectionCapabilityProbing
    public let backendBuilder: any ModelBackendBuilding
    public let cliAuthController: any CLIRuntimeAuthControlling
    public let defaultBackend: AppleFMBackend
    public let simulatablePermissionChecker: SimulatableSystemPermissionChecker
    public let permissionChecker: any PermissionChecking
    public let permissionMonitor: PermissionMonitor
    public let speechAssetManager: any SpeechAssetManaging
    public var speechReadinessProbe: any SpeechAssetManaging { speechAssetManager }
    public let audioController: any AudioSessionControlling
    public let speechInputService: any SpeechInputControlling
    public let speechOutputService: any SpeechOutputControlling
    public let customInstructionStore: (any CustomInstructionStoring)?
    public let scratchCustomInstructionsFileURL: URL?
    public let overlayCoordinator: OverlayWindowCoordinator
    public let overlayBridge: MainActorOverlayBridge
    public let coordinator: SessionCoordinator
    public let uiStore: SessionUIStore
    public let ownSurfaceAggregator: OwnSurfaceAggregator
    public let settingsWindowController: SkydiveSettingsWindowController
    public let onboardingWindowController: OnboardingWindowController
    public let hotkeyRegistrar: GlobalHotkeyRegistrar
    private var latencyCriticalActivity: NSObjectProtocol?
    private var didTearDownWindowResources: Bool = false

    public static func scratchCustomInstructionsFileURL(for launchMode: SkydiveLaunchMode) -> URL? {
        switch launchMode {
        case .evalT1Voice(let options):
            return options.outputJSONLURL
                .standardizedFileURL
                .deletingLastPathComponent()
                .appendingPathComponent("t1-voice-scratch-custom-instructions.json", isDirectory: false)
        case .evalT2(let options):
            return options.outputJSONLURL
                .standardizedFileURL
                .deletingLastPathComponent()
                .appendingPathComponent("t2-scratch-custom-instructions.json", isDirectory: false)
        case .evalT3Voice(let options):
            return options.outputJSONLURL
                .standardizedFileURL
                .deletingLastPathComponent()
                .appendingPathComponent("t3-voice-scratch-custom-instructions.json", isDirectory: false)
        case .evalT9(let options):
            return T9RunnerConfiguration(outputJSONLURL: options.outputJSONLURL).scratchCustomInstructionsFileURL
        case .normalApp,
             .help,
             .evalT4,
             .evalLiveClick,
             .evalT1,
             .evalT3,
             .evalT7,
             .simulateScreenRecordingRevoked,
             .sealM2Manifest,
             .sealM3Manifest:
            return nil
        }
    }

    public init(
        launchMode: SkydiveLaunchMode = .normalApp,
        availabilityOverride: (any AvailabilityProviding)? = nil,
        hotkeyBackend: (any GlobalHotkeyBackend)? = nil,
        configurationStore: (any ProviderConfigurationStoring)? = nil,
        configurationFileURL: URL? = nil,
        keychainClient: (any KeychainClient)? = nil,
        httpTransport: (any HTTPTransport)? = nil,
        ollamaClassifier: (any OllamaLocalityClassifying)? = nil,
        capabilityProber: (any ConnectionCapabilityProbing)? = nil,
        backendBuilder: (any ModelBackendBuilding)? = nil,
        cliAuthController: (any CLIRuntimeAuthControlling)? = nil,
        permissionChecker: (any PermissionChecking)? = nil,
        speechAssets: (any SpeechAssetManaging)? = nil,
        audioController: (any AudioSessionControlling)? = nil,
        speechInput: (any SpeechInputControlling)? = nil,
        speechOutput: (any SpeechOutputControlling)? = nil,
        customInstructionStore: (any CustomInstructionStoring)? = nil,
        customInstructionsFileURL: URL? = nil,
        evalRecorder: (any EvalRecording)? = nil,
        excludedWindowBox: ExcludedWindowBox? = nil,
        screenCaptureDriver: (any ScreenCaptureBackendDriving)? = nil,
        textRecognizer: (any TextRecognizing)? = nil,
        axNotificationObserver: (any AXNotificationObserving)? = nil,
        orderOverlayWindowsFront: Bool = true,
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat = {
            CGDisplayBounds(CGMainDisplayID()).height
        }
    ) {
        self.launchMode = launchMode

        let nonce = SyntheticEventNonce()
        let freezeGate = MotorFreezeGate()
        let surfaceBox = OwnSurfaceBox(initialSnapshot: .empty)
        let excludedBox = excludedWindowBox ?? ExcludedWindowBox()

        let registry = AXElementRegistry()
        let axSnapshotter = AXSnapshotter(registry: registry)
        let diffTracker = FrameDiffTracker()
        let cropper = ROICropper()
        let captureService = ScreenCaptureService(
            queueDepth: ScreenCaptureService.defaultQueueDepth,
            excludedWindowBox: excludedBox,
            frameDiffTracker: diffTracker,
            driver: screenCaptureDriver,
            roiCropper: cropper
        )
        let supplementer: VisionSupplementer
        if let textRecognizer {
            supplementer = VisionSupplementer(recognizer: textRecognizer)
        } else {
            supplementer = VisionSupplementer()
        }
        let perceptionService = MultimodalPerceptionService(
            axSnapshotter: axSnapshotter,
            screenCaptureService: captureService,
            frameDiffTracker: diffTracker,
            visionSupplementer: supplementer,
            roiCropper: cropper
        )

        let abortCtrl = AbortController(
            syntheticEventNonce: nonce,
            ownSurfaceSnapshot: .empty,
            motorFreezeGate: freezeGate,
            primaryDisplayHeightProvider: primaryDisplayHeightProvider
        )

        let motorExec = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: registry,
            motorFreezeGate: freezeGate
        )

        let verifier: PostActionVerifier
        if let axNotificationObserver {
            verifier = PostActionVerifier(axNotificationObserver: axNotificationObserver)
        } else {
            verifier = PostActionVerifier()
        }

        let budgeter = ContextBudgeter()
        let secretStore: KeychainSecretStore
        if let keychainClient {
            secretStore = KeychainSecretStore(client: keychainClient)
        } else {
            secretStore = KeychainSecretStore()
        }

        // Normal startup ALWAYS defaults to AppleFMBackend on first launch and restores only explicit persisted
        // user choices via ProviderConfigurationStore (never LM Studio auto-substitution, never SKYDIVE_LIVE_GATE_*).
        // All opt-in CLI submodes stay isolated in memory unless overridden.
        let resolvedConfigStore: any ProviderConfigurationStoring
        if let configurationStore {
            resolvedConfigStore = configurationStore
        } else if configurationFileURL != nil || launchMode == .normalApp {
            resolvedConfigStore = ProviderConfigurationStore(fileURL: configurationFileURL)
        } else {
            resolvedConfigStore = InMemoryProviderConfigurationStore()
        }

        let resolvedOllamaClassifier: any OllamaLocalityClassifying = ollamaClassifier
            ?? OllamaLocalityClassifier(transport: httpTransport)

        let resolvedCapabilityProber: any ConnectionCapabilityProbing = capabilityProber
            ?? ConnectionCapabilityProber(
                transport: httpTransport,
                secretStore: secretStore,
                ollamaClassifier: resolvedOllamaClassifier,
                requestTimeoutSeconds: 15.0
            )

        let resolvedBackendBuilder: any ModelBackendBuilding = backendBuilder
            ?? LiveModelBackendBuilder(
                secretStore: secretStore,
                transport: httpTransport,
                ollamaClassifier: resolvedOllamaClassifier,
                availabilityProvider: availabilityOverride
            )

        let appleFM: AppleFMBackend
        if let availabilityOverride {
            appleFM = AppleFMBackend(availabilityProvider: availabilityOverride)
        } else {
            appleFM = AppleFMBackend()
        }

        let simulatablePerm = SimulatableSystemPermissionChecker(
            underlying: permissionChecker ?? SystemPermissionChecker()
        )
        let permMonitor = PermissionMonitor(checker: simulatablePerm)
        let resolvedSpeechAssets: any SpeechAssetManaging = speechAssets ?? LiveSpeechAssetManager()
        let resolvedAudio: any AudioSessionControlling = audioController ?? NoOpAudioSessionController()

        let resolvedSpeechInput: any SpeechInputControlling
        if let speechInput {
            resolvedSpeechInput = speechInput
        } else {
            switch launchMode {
            case .normalApp:
                resolvedSpeechInput = SpeechInputService(
                    assetManager: resolvedSpeechAssets,
                    initialCaptureMode: .liveMicrophone
                )
            case .evalT1Voice,
                 .evalT2,
                 .evalT3Voice,
                 .evalT9,
                 .evalT4,
                 .evalLiveClick,
                 .evalT1,
                 .evalT3,
                 .evalT7,
                 .simulateScreenRecordingRevoked,
                 .sealM2Manifest,
                 .sealM3Manifest,
                 .help:
                resolvedSpeechInput = SpeechInputService(
                    assetManager: resolvedSpeechAssets,
                    microphoneDriver: DisabledEvalMicrophoneDriver(),
                    initialCaptureMode: .pcmEvaluationOnly
                )
            }
        }

        let resolvedSpeechOutput: any SpeechOutputControlling = speechOutput ?? SpeechOutputService()

        let derivedScratchInstructionsURL = Self.scratchCustomInstructionsFileURL(for: launchMode)
        let resolvedCustomInstructions: (any CustomInstructionStoring)?
        if let customInstructionStore {
            resolvedCustomInstructions = customInstructionStore
        } else if let customInstructionsFileURL {
            resolvedCustomInstructions = CustomInstructionStore(fileURL: customInstructionsFileURL)
        } else if let derivedScratchInstructionsURL {
            if FileManager.default.fileExists(atPath: derivedScratchInstructionsURL.path) {
                try? FileManager.default.removeItem(at: derivedScratchInstructionsURL)
            }
            resolvedCustomInstructions = CustomInstructionStore(fileURL: derivedScratchInstructionsURL)
        } else if launchMode == .normalApp {
            resolvedCustomInstructions = CustomInstructionStore()
        } else {
            resolvedCustomInstructions = nil
        }

        let eagerOverlays: Bool
        switch launchMode {
        case .help, .sealM2Manifest, .sealM3Manifest:
            eagerOverlays = false
        case .normalApp,
             .evalT4,
             .evalLiveClick,
             .evalT1,
             .evalT3,
             .evalT7,
             .evalT1Voice,
             .evalT2,
             .evalT3Voice,
             .evalT9,
             .simulateScreenRecordingRevoked:
            eagerOverlays = true
        }

        let overlayCtrl = OverlayWindowCoordinator(
            ownSurfaceBox: surfaceBox,
            excludedWindowBox: excludedBox,
            appearanceMode: .dark,
            orderWindowsFront: orderOverlayWindowsFront && eagerOverlays,
            eagerlyCreateParentPanels: eagerOverlays,
            observeScreenParameterChanges: eagerOverlays,
            primaryDisplayHeightProvider: primaryDisplayHeightProvider
        )
        let bridge = MainActorOverlayBridge(presenter: overlayCtrl)

        let sessionCoordinator = SessionCoordinator(
            perception: perceptionService,
            contextBudgeter: budgeter,
            backend: appleFM,
            motorExecutor: motorExec,
            abortController: abortCtrl,
            permissionMonitor: permMonitor,
            speechAssets: resolvedSpeechAssets,
            audioController: resolvedAudio,
            configurationStore: resolvedConfigStore,
            backendBuilder: resolvedBackendBuilder,
            ollamaClassifier: resolvedOllamaClassifier,
            capabilityProber: resolvedCapabilityProber,
            evalRecorder: evalRecorder,
            availabilityProvider: availabilityOverride,
            screenCapturer: captureService,
            postActionVerifier: verifier,
            overlayBridge: bridge,
            speechInput: resolvedSpeechInput,
            speechOutput: resolvedSpeechOutput,
            customInstructionStore: resolvedCustomInstructions
        )

        let store = SessionUIStore(coordinator: sessionCoordinator)

        let lastSyncedExcludedIDsLock = OSAllocatedUnfairLock<Set<UInt32>>(
            initialState: excludedBox.read()
        )
        let syncStreamExclusionsIfChanged: @Sendable () -> Void = {
            let latestIDs = excludedBox.read()
            let didChange = lastSyncedExcludedIDsLock.withLock { previous -> Bool in
                guard previous != latestIDs else {
                    return false
                }
                previous = latestIDs
                return true
            }
            guard didChange else {
                return
            }
            Task {
                await captureService.syncExcludedWindows()
            }
        }

        let aggregator = OwnSurfaceAggregator(
            ownSurfaceBox: surfaceBox,
            excludedWindowBox: excludedBox,
            primaryDisplayHeightProvider: primaryDisplayHeightProvider,
            onSnapshotPublished: { snapshot in
                abortCtrl.updateOwnSurfaces(snapshot)
            },
            onHUDStopButtonRectPublished: { stopRectQuartz in
                abortCtrl.updateHUDStopButtonRectQuartzPt(stopRectQuartz)
            },
            onExcludedWindowIDsChanged: { _ in
                syncStreamExclusionsIfChanged()
            }
        )

        overlayCtrl.onDismissRectsChanged = { [weak aggregator] rects in
            aggregator?.updateOverlayDismissRectsQuartzPt(rects)
        }
        overlayCtrl.onExcludedWindowIDsChanged = { _ in
            syncStreamExclusionsIfChanged()
        }

        let resolvedCLIAuthController: any CLIRuntimeAuthControlling = cliAuthController
            ?? CLIRuntimeAuthController()

        let settingsCtrl = SkydiveSettingsWindowController(
            coordinator: store,
            ownSurfaceBox: surfaceBox,
            cliAuthController: resolvedCLIAuthController,
            installOpenSettingsHandler: true,
            primaryDisplayHeightProvider: primaryDisplayHeightProvider
        )
        aggregator.attachSettingsWindowController(settingsCtrl)

        let onboardingCtrl = OnboardingWindowController(
            coordinator: store,
            ownSurfaceBox: surfaceBox,
            primaryDisplayHeightProvider: primaryDisplayHeightProvider
        )
        aggregator.attachOnboardingWindowController(onboardingCtrl)

        self.syntheticEventNonce = nonce
        self.motorFreezeGate = freezeGate
        self.ownSurfaceBox = surfaceBox
        self.excludedWindowBox = excludedBox
        self.axRegistry = registry
        self.snapshotter = axSnapshotter
        self.frameDiffTracker = diffTracker
        self.roiCropper = cropper
        self.screenCaptureService = captureService
        self.visionSupplementer = supplementer
        self.multimodalPerception = perceptionService
        self.abortController = abortCtrl
        self.actionExecutor = motorExec
        self.postActionVerifier = verifier
        self.contextBudgeter = budgeter
        self.keychainSecretStore = secretStore
        self.configurationStore = resolvedConfigStore
        self.ollamaClassifier = resolvedOllamaClassifier
        self.capabilityProber = resolvedCapabilityProber
        self.backendBuilder = resolvedBackendBuilder
        self.cliAuthController = resolvedCLIAuthController
        self.defaultBackend = appleFM
        self.simulatablePermissionChecker = simulatablePerm
        self.permissionChecker = simulatablePerm
        self.permissionMonitor = permMonitor
        self.speechAssetManager = resolvedSpeechAssets
        self.audioController = resolvedAudio
        self.speechInputService = resolvedSpeechInput
        self.speechOutputService = resolvedSpeechOutput
        self.customInstructionStore = resolvedCustomInstructions
        self.scratchCustomInstructionsFileURL = derivedScratchInstructionsURL
        self.overlayCoordinator = overlayCtrl
        self.overlayBridge = bridge
        self.coordinator = sessionCoordinator
        self.uiStore = store
        self.ownSurfaceAggregator = aggregator
        self.settingsWindowController = settingsCtrl
        self.onboardingWindowController = onboardingCtrl
        self.hotkeyRegistrar = GlobalHotkeyRegistrar(backend: hotkeyBackend)
        self.latencyCriticalActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Skydive non-activating computer-use assistant real-time abort and <5ms pre-fire guard"
        )
    }

    public func setSimulatedScreenRecordingRevoked(_ isRevoked: Bool) {
        simulatablePermissionChecker.setSimulatedScreenRecordingRevoked(isRevoked)
    }

    public func setSimulatedAccessibilityGrantedOverride(_ overrideValue: Bool?) {
        simulatablePermissionChecker.setSimulatedAccessibilityGrantedOverride(overrideValue)
    }

    /// Performs normal startup readiness probing (`DESIGN.md` §6.3):
    /// restores any explicit persisted model selection (defaulting to on-device `AppleFMBackend` on first launch),
    /// populates TCC/speech/Ollama readiness with zero silent fallback, and transitions immediately into
    /// `.paused(.modelUnavailable(.modelNotReady))` when Apple FM is selected and not ready.
    public func bootstrapNormalStartupReadiness() async {
        await actionExecutor.prewarmLivePreFirePath()
        await coordinator.handleInlineControl(.recheckReadiness)
        await uiStore.syncFromCoordinator()
        ownSurfaceAggregator.republish()
    }

    /// Presents the non-modal System Readiness Onboarding Checklist when launching on first run or with
    /// ungranted required desktop permissions (`Screen Recording` / `Accessibility`), registering its
    /// global top-left Quartz rect in `OwnSurfaceSnapshot` without stealing target-app focus.
    @discardableResult
    public func presentInitialOnboardingIfNeeded(makeKey: Bool = false) async -> Bool {
        guard launchMode == .normalApp, !uiStore.hasCompletedInitialOnboarding else {
            return false
        }
        let isFirstLaunchDefault = await coordinator.isUsingFirstLaunchModelDefault()
        let missingRequiredPermission = (uiStore.permissionStatuses[.screenRecording] != true)
            || (uiStore.permissionStatuses[.accessibility] != true)
        guard isFirstLaunchDefault || missingRequiredPermission else {
            return false
        }
        onboardingWindowController.showOnboarding(makeKey: makeKey)
        ownSurfaceAggregator.republish()
        return true
    }

    public func openSettings(
        tab: SettingsTabID = .permissionsAndReadiness,
        makeKey: Bool = true
    ) {
        settingsWindowController.showSettings(tab: tab, makeKey: makeKey)
        ownSurfaceAggregator.republish()
    }

    public func openSignInOrUpdateKeySettings(makeKey: Bool = true) {
        settingsWindowController.openSignInOrUpdateKeyDrawer(makeKey: makeKey)
        ownSurfaceAggregator.republish()
    }

    public func openOnboardingChecklist(
        makeKey: Bool = true,
        refreshReadiness: Bool = true
    ) {
        onboardingWindowController.showOnboarding(
            makeKey: makeKey,
            refreshReadiness: refreshReadiness
        )
        ownSurfaceAggregator.republish()
    }

    private func tearDownSynchronousWindowAndActivityResources() {
        guard !didTearDownWindowResources else {
            return
        }
        didTearDownWindowResources = true
        overlayCoordinator.teardown()
        settingsWindowController.closeSettings()
        onboardingWindowController.dismissOnboarding()
        ownSurfaceAggregator.detachAllWindowObservers()
        hotkeyRegistrar.unregister()
        abortController.stop()
        if let activity = latencyCriticalActivity {
            ProcessInfo.processInfo.endActivity(activity)
            latencyCriticalActivity = nil
        }
    }

    public func shutdownAsync() async {
        tearDownSynchronousWindowAndActivityResources()
        _ = await speechOutputService.stopSpeakingImmediately()
        await speechInputService.stopListening()
        await audioController.stopListening()
        await coordinator.stopSession()
        await screenCaptureService.setSamplingMode(.inactiveZeroFPS)
    }

    public func shutdown() {
        tearDownSynchronousWindowAndActivityResources()
        let speechOut = speechOutputService
        let speechIn = speechInputService
        let audioCtrl = audioController
        let captureService = screenCaptureService
        Task {
            _ = await speechOut.stopSpeakingImmediately()
            await speechIn.stopListening()
            await audioCtrl.stopListening()
            await captureService.setSamplingMode(.inactiveZeroFPS)
        }
    }
}
