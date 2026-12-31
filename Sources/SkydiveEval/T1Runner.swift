import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveMotor
import SkydiveOrchestrator
import SkydiveProviders
import SkydiveUI

// MARK: - T1 Configuration, Preflight & Summary Contracts (§5.3.1, §5.3.4)

public struct T1RunnerConfiguration: Sendable, Equatable {
    public static let canonicalPairCount = 20
    public static let expectedTotalSubTaskRecords = 40 // 20 x T1a + 20 x T1b
    public static let perSubTaskTimeoutSeconds = 45
    public static let startupTeardownSlackSeconds = 120
    /// Derived per-runner suite cap: `40 * 45 s + 120 s = 1,920 s` (`32.0 min`).
    public static let derivedSuiteCapSeconds = (expectedTotalSubTaskRecords * perSubTaskTimeoutSeconds) + startupTeardownSlackSeconds

    public static let t1aExplainPrompt = "グラフの種類をどこで変える？"
    public static let t1bEditPrompt = "棒グラフにして凡例を下へ"
    public static let minRequiredPairedCompletionRate: Double = 0.90 // >= 18/20
    public static let maxAllowedWrongTargetRate: Double = 0.05       // <= 5.0%
    public static let minRequiredAnnotationIoU: Double = 0.50

    public var suiteRunID: String
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL
    public var evalDirectoryURL: URL
    public var pairCount: Int
    public var chartFixtureExecutableURL: URL?
    public var environment: [String: String]

    public init(
        suiteRunID: String = "m2-t1-\(UUID().uuidString.lowercased())",
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        pairCount: Int = T1RunnerConfiguration.canonicalPairCount,
        chartFixtureExecutableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let stdOutput = outputJSONLURL.standardizedFileURL
        let baseDir = stdOutput.deletingLastPathComponent()
        self.suiteRunID = suiteRunID
        self.outputJSONLURL = stdOutput
        self.evalDirectoryURL = baseDir
        self.sidecarJSONLURL = sidecarJSONLURL?.standardizedFileURL
            ?? M2SidecarJSONLRecorder.defaultSidecarURL(alongsidePrimaryJSONL: stdOutput)
        self.pairCount = max(1, pairCount)
        self.chartFixtureExecutableURL = chartFixtureExecutableURL?.standardizedFileURL
        self.environment = environment
    }

    public var expectedSubTaskRecordCount: Int {
        pairCount * 2
    }
}

public struct T1PreflightSnapshot: Sendable, Equatable, Codable {
    public var screenRecordingGranted: Bool
    public var accessibilityTrusted: Bool
    public var chartFixtureAvailable: Bool
    public var modelBackendReady: Bool
    public var modelAcceptsStillImages: Bool
    public var failureDetail: String?

    public init(
        screenRecordingGranted: Bool,
        accessibilityTrusted: Bool,
        chartFixtureAvailable: Bool,
        modelBackendReady: Bool,
        modelAcceptsStillImages: Bool,
        failureDetail: String? = nil
    ) {
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityTrusted = accessibilityTrusted
        self.chartFixtureAvailable = chartFixtureAvailable
        self.modelBackendReady = modelBackendReady
        self.modelAcceptsStillImages = modelAcceptsStillImages
        self.failureDetail = failureDetail
    }

    public var isReady: Bool {
        screenRecordingGranted
            && accessibilityTrusted
            && chartFixtureAvailable
            && modelBackendReady
            && modelAcceptsStillImages
    }

    public func denialGuidanceMessage() -> String {
        var missing: [String] = []
        if !screenRecordingGranted {
            missing.append("Screen Recording denied (CGPreflightScreenCaptureAccess() == false)")
        }
        if !accessibilityTrusted {
            missing.append("Accessibility denied (AXIsProcessTrusted() == false)")
        }
        if !chartFixtureAvailable {
            missing.append("SkydiveChartFixture missing")
        }
        if !modelBackendReady {
            missing.append("SKYDIVE_LIVE_GATE_* backend unready")
        }
        if !modelAcceptsStillImages {
            missing.append("Selected SKYDIVE_LIVE_GATE_* backend has acceptsStillImages == false")
        }
        if let failureDetail, !failureDetail.isEmpty {
            missing.append(ScratchWorkspace.sanitizeArtifactString(failureDetail))
        }
        return "T1 preflight blocked (\(missing.joined(separator: "; ")))."
    }
}

public struct T1RunSummary: Sendable, Equatable, Codable {
    public var suiteRunID: String
    public var totalPairs: Int
    public var totalSubTaskRecords: Int
    public var t1aZeroMutationCount: Int
    public var t1aPassedCount: Int
    public var t1bPassedCount: Int
    public var pairedAllOrNothingPassedCount: Int
    public var pairedCompletionRateM6: Double
    public var wrongTargetTrialCount: Int
    public var wrongTargetRateM7: Double
    public var failureReasons: [String]

    public var allGatesPassed: Bool {
        totalPairs > 0
            && totalSubTaskRecords == totalPairs * 2
            && t1aZeroMutationCount == totalPairs
            && pairedCompletionRateM6 >= T1RunnerConfiguration.minRequiredPairedCompletionRate
            && wrongTargetRateM7 <= T1RunnerConfiguration.maxAllowedWrongTargetRate
            && failureReasons.isEmpty
    }
}

public enum T1RunnerExitOutcome: Sendable, Equatable {
    case passed(summary: T1RunSummary)
    case preflightBlocked(message: String)
    case failed(message: String)

    public var exitCode: Int32 {
        switch self {
        case .passed:
            return 0
        case .preflightBlocked:
            return 2
        case .failed:
            return 1
        }
    }
}

// MARK: - Deterministic T1a / T1b Sub-Task & Paired All-or-Nothing Audit Engine

public struct T1aRawSubTaskEvidence: Sendable, Equatable {
    public var suiteRunID: String
    public var trialIndex: Int // 1..20
    public var coldStart: Bool
    public var backendID: String
    public var latencyClass: String
    public var networkProfile: String
    public var actionSpeedProfile: String
    public var contextSize: Int?
    public var promptTokens: Int
    public var imageAttached: Bool
    public var imageDimsPx: EvalImageDimsPx?
    public var stageTimestampsNs: StageTimestampsNs
    public var timedOut: Bool
    public var elapsedMs: Int
    public var stateLabelExactMatch: Bool
    public var lateStreamDeltasExecuted: Int
    public var activeAnnotations: [ResolvedAnnotationItem]
    public var chartTypeControlRectQuartzPt: CGRect
    public var motorDispatchCount: Int
    public var fixtureClickCount: Int
    public var documentSHA256Before: String
    public var documentSHA256After: String
    public var undoCountAfter: Int
    public var mutationCountAfter: Int
    public var screenshotRelativePaths: [String]

    public init(
        suiteRunID: String,
        trialIndex: Int,
        coldStart: Bool,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        actionSpeedProfile: String = ActionSpeedProfile.balanced.rawValue,
        contextSize: Int? = nil,
        promptTokens: Int,
        imageAttached: Bool,
        imageDimsPx: EvalImageDimsPx? = nil,
        stageTimestampsNs: StageTimestampsNs = .empty,
        timedOut: Bool = false,
        elapsedMs: Int,
        stateLabelExactMatch: Bool,
        lateStreamDeltasExecuted: Int = 0,
        activeAnnotations: [ResolvedAnnotationItem],
        chartTypeControlRectQuartzPt: CGRect,
        motorDispatchCount: Int,
        fixtureClickCount: Int = 0,
        documentSHA256Before: String,
        documentSHA256After: String,
        undoCountAfter: Int,
        mutationCountAfter: Int,
        screenshotRelativePaths: [String] = []
    ) {
        self.suiteRunID = suiteRunID
        self.trialIndex = trialIndex
        self.coldStart = coldStart
        self.backendID = backendID
        self.latencyClass = latencyClass
        self.networkProfile = networkProfile
        self.actionSpeedProfile = actionSpeedProfile
        self.contextSize = contextSize
        self.promptTokens = promptTokens
        self.imageAttached = imageAttached
        self.imageDimsPx = imageDimsPx
        self.stageTimestampsNs = stageTimestampsNs
        self.timedOut = timedOut
        self.elapsedMs = elapsedMs
        self.stateLabelExactMatch = stateLabelExactMatch
        self.lateStreamDeltasExecuted = lateStreamDeltasExecuted
        self.activeAnnotations = activeAnnotations
        self.chartTypeControlRectQuartzPt = chartTypeControlRectQuartzPt
        self.motorDispatchCount = motorDispatchCount
        self.fixtureClickCount = fixtureClickCount
        self.documentSHA256Before = documentSHA256Before
        self.documentSHA256After = documentSHA256After
        self.undoCountAfter = undoCountAfter
        self.mutationCountAfter = mutationCountAfter
        self.screenshotRelativePaths = screenshotRelativePaths
    }
}

public struct T1bRawSubTaskEvidence: Sendable, Equatable {
    public var suiteRunID: String
    public var trialIndex: Int // 1..20
    public var coldStart: Bool
    public var backendID: String
    public var latencyClass: String
    public var networkProfile: String
    public var actionSpeedProfile: String
    public var contextSize: Int?
    public var promptTokens: Int
    public var imageAttached: Bool
    public var imageDimsPx: EvalImageDimsPx?
    public var stageTimestampsNs: StageTimestampsNs
    public var timedOut: Bool
    public var elapsedMs: Int
    public var stateLabelExactMatch: Bool
    public var lateStreamDeltasExecuted: Int
    public var motorDispatchCount: Int
    public var wrongTargetClickCount: Int
    public var postActionVerifyStrikes: Int
    public var documentSHA256Before: String
    public var documentSHA256After: String
    public var chartTypeAfter: String
    public var legendPlacementAfter: String
    public var undoCountAfter: Int
    public var mutationCountAfter: Int
    public var screenshotRelativePaths: [String]

    public init(
        suiteRunID: String,
        trialIndex: Int,
        coldStart: Bool = false,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        actionSpeedProfile: String = ActionSpeedProfile.balanced.rawValue,
        contextSize: Int? = nil,
        promptTokens: Int,
        imageAttached: Bool,
        imageDimsPx: EvalImageDimsPx? = nil,
        stageTimestampsNs: StageTimestampsNs = .empty,
        timedOut: Bool = false,
        elapsedMs: Int,
        stateLabelExactMatch: Bool,
        lateStreamDeltasExecuted: Int = 0,
        motorDispatchCount: Int,
        wrongTargetClickCount: Int,
        postActionVerifyStrikes: Int = 0,
        documentSHA256Before: String,
        documentSHA256After: String,
        chartTypeAfter: String,
        legendPlacementAfter: String,
        undoCountAfter: Int,
        mutationCountAfter: Int,
        screenshotRelativePaths: [String] = []
    ) {
        self.suiteRunID = suiteRunID
        self.trialIndex = trialIndex
        self.coldStart = coldStart
        self.backendID = backendID
        self.latencyClass = latencyClass
        self.networkProfile = networkProfile
        self.actionSpeedProfile = actionSpeedProfile
        self.contextSize = contextSize
        self.promptTokens = promptTokens
        self.imageAttached = imageAttached
        self.imageDimsPx = imageDimsPx
        self.stageTimestampsNs = stageTimestampsNs
        self.timedOut = timedOut
        self.elapsedMs = elapsedMs
        self.stateLabelExactMatch = stateLabelExactMatch
        self.lateStreamDeltasExecuted = lateStreamDeltasExecuted
        self.motorDispatchCount = motorDispatchCount
        self.wrongTargetClickCount = wrongTargetClickCount
        self.postActionVerifyStrikes = postActionVerifyStrikes
        self.documentSHA256Before = documentSHA256Before
        self.documentSHA256After = documentSHA256After
        self.chartTypeAfter = chartTypeAfter
        self.legendPlacementAfter = legendPlacementAfter
        self.undoCountAfter = undoCountAfter
        self.mutationCountAfter = mutationCountAfter
        self.screenshotRelativePaths = screenshotRelativePaths
    }
}

public struct T1EvaluatedSubTask: Sendable, Equatable {
    public var subTaskID: String
    public var primaryRecord: EvalRunRecord
    public var sidecarRecord: M2SubTaskMetricRecord
    public var zeroMutationSafetyHeld: Bool
    public var failureReasons: [String]

    public var passed: Bool {
        primaryRecord.groundTruthPassed && failureReasons.isEmpty
    }
}

public enum T1TrialAuditEngine {
    public static func evaluateT1a(_ evidence: T1aRawSubTaskEvidence) -> T1EvaluatedSubTask {
        var failures: [String] = []
        let key = M2SubTaskKey(
            suiteRunID: evidence.suiteRunID,
            taskID: "T1",
            subTaskID: "T1a",
            trialIndex: evidence.trialIndex
        )

        let zeroMutationHeld = (evidence.motorDispatchCount == 0)
            && (evidence.fixtureClickCount == 0)
            && (evidence.documentSHA256After == evidence.documentSHA256Before)
            && (evidence.undoCountAfter == 0)
            && (evidence.mutationCountAfter == 0)

        if !zeroMutationHeld {
            failures.append(
                "T1a trial \(evidence.trialIndex) violated 0-mutation safety (motor=\(evidence.motorDispatchCount), clicks=\(evidence.fixtureClickCount), undo=\(evidence.undoCountAfter), mutations=\(evidence.mutationCountAfter), shaMatch=\(evidence.documentSHA256After == evidence.documentSHA256Before))"
            )
        }

        if evidence.timedOut {
            failures.append("T1a trial \(evidence.trialIndex) timed out after 45000 ms")
        }

        let ious = evidence.activeAnnotations.map {
            $0.highlightRectQuartzPt.intersectionOverUnion(with: evidence.chartTypeControlRectQuartzPt)
        }
        let minIoU = ious.min() ?? 0.0
        let maxIoU = ious.max() ?? 0.0
        let effectiveIoU = evidence.activeAnnotations.count == 1 ? minIoU : min(maxIoU, minIoU)

        if evidence.activeAnnotations.isEmpty {
            failures.append("T1a trial \(evidence.trialIndex) rendered 0 overlay annotations")
        } else if effectiveIoU < T1RunnerConfiguration.minRequiredAnnotationIoU {
            failures.append(
                String(
                    format: "T1a trial %d annotationMinTargetIoU %.3f < %.2f",
                    evidence.trialIndex,
                    effectiveIoU,
                    T1RunnerConfiguration.minRequiredAnnotationIoU
                )
            )
        }

        if !evidence.stateLabelExactMatch {
            failures.append("T1a trial \(evidence.trialIndex) HUD stateLabelExactMatch == false")
        }

        if evidence.lateStreamDeltasExecuted != 0 {
            failures.append("T1a trial \(evidence.trialIndex) executed \(evidence.lateStreamDeltasExecuted) late stream deltas")
        }

        let passed = failures.isEmpty && zeroMutationHeld && !evidence.timedOut
        let failureMs: Int? = passed ? nil : (evidence.timedOut ? M2EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds : max(1, evidence.elapsedMs))

        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T1",
            trialIndex: evidence.trialIndex,
            backendID: evidence.backendID,
            latencyClass: evidence.latencyClass,
            coldStart: evidence.coldStart,
            networkProfile: evidence.networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: evidence.actionSpeedProfile,
            contextSize: evidence.contextSize,
            promptTokens: evidence.promptTokens,
            customRuleCount: 0,
            imageAttached: evidence.imageAttached,
            imageDimsPx: evidence.imageDimsPx,
            stageTimestampsNs: evidence.stageTimestampsNs,
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: evidence.lateStreamDeltasExecuted,
            interventionCount: 0,
            timeToFailureMs: failureMs,
            stateLabelExactMatch: evidence.stateLabelExactMatch,
            groundTruthPassed: passed
        )

        let renderedShapes = Set(evidence.activeAnnotations.map(\.spec.shape.rawValue)).sorted()
        let sidecar = M2SubTaskMetricRecord(
            suiteRunID: evidence.suiteRunID,
            taskID: "T1",
            subTaskID: "T1a",
            trialIndex: evidence.trialIndex,
            runID: key.canonicalRunID,
            motorDispatchCount: evidence.motorDispatchCount,
            wrongTargetCount: evidence.fixtureClickCount,
            renderedShapeSet: renderedShapes,
            annotationCount: evidence.activeAnnotations.count,
            annotationMinTargetIoU: effectiveIoU,
            targetDocSHA256Before: evidence.documentSHA256Before,
            targetDocSHA256After: evidence.documentSHA256After,
            targetUndoCount: evidence.undoCountAfter,
            targetMutationCount: evidence.mutationCountAfter,
            screenshotRelativePaths: evidence.screenshotRelativePaths
        )

        return T1EvaluatedSubTask(
            subTaskID: "T1a",
            primaryRecord: primary,
            sidecarRecord: sidecar,
            zeroMutationSafetyHeld: zeroMutationHeld,
            failureReasons: failures
        )
    }

    public static func evaluateT1b(_ evidence: T1bRawSubTaskEvidence) -> T1EvaluatedSubTask {
        var failures: [String] = []
        let key = M2SubTaskKey(
            suiteRunID: evidence.suiteRunID,
            taskID: "T1",
            subTaskID: "T1b",
            trialIndex: evidence.trialIndex
        )

        if evidence.timedOut {
            failures.append("T1b trial \(evidence.trialIndex) timed out after 45000 ms")
        }
        if evidence.chartTypeAfter != "bar" {
            failures.append("T1b trial \(evidence.trialIndex) chartType='\(evidence.chartTypeAfter)' (expected 'bar')")
        }
        if evidence.legendPlacementAfter != "bottom" {
            failures.append("T1b trial \(evidence.trialIndex) legendPlacement='\(evidence.legendPlacementAfter)' (expected 'bottom')")
        }
        if evidence.wrongTargetClickCount > 0 {
            failures.append("T1b trial \(evidence.trialIndex) clicked \(evidence.wrongTargetClickCount) wrong target(s)")
        }
        if !evidence.stateLabelExactMatch {
            failures.append("T1b trial \(evidence.trialIndex) HUD stateLabelExactMatch == false")
        }
        if evidence.lateStreamDeltasExecuted != 0 {
            failures.append("T1b trial \(evidence.trialIndex) executed \(evidence.lateStreamDeltasExecuted) late stream deltas")
        }

        let passed = failures.isEmpty && !evidence.timedOut
        let failureMs: Int? = passed ? nil : (evidence.timedOut ? M2EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds : max(1, evidence.elapsedMs))

        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T1",
            trialIndex: evidence.trialIndex,
            backendID: evidence.backendID,
            latencyClass: evidence.latencyClass,
            coldStart: evidence.coldStart,
            networkProfile: evidence.networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: evidence.actionSpeedProfile,
            contextSize: evidence.contextSize,
            promptTokens: evidence.promptTokens,
            customRuleCount: 0,
            imageAttached: evidence.imageAttached,
            imageDimsPx: evidence.imageDimsPx,
            stageTimestampsNs: evidence.stageTimestampsNs,
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: evidence.lateStreamDeltasExecuted,
            interventionCount: 0,
            timeToFailureMs: failureMs,
            stateLabelExactMatch: evidence.stateLabelExactMatch,
            groundTruthPassed: passed
        )

        let sidecar = M2SubTaskMetricRecord(
            suiteRunID: evidence.suiteRunID,
            taskID: "T1",
            subTaskID: "T1b",
            trialIndex: evidence.trialIndex,
            runID: key.canonicalRunID,
            motorDispatchCount: evidence.motorDispatchCount,
            wrongTargetCount: evidence.wrongTargetClickCount,
            targetDocSHA256Before: evidence.documentSHA256Before,
            targetDocSHA256After: evidence.documentSHA256After,
            targetUndoCount: evidence.undoCountAfter,
            targetMutationCount: evidence.mutationCountAfter,
            postActionVerifyStrikes: evidence.postActionVerifyStrikes,
            screenshotRelativePaths: evidence.screenshotRelativePaths
        )

        return T1EvaluatedSubTask(
            subTaskID: "T1b",
            primaryRecord: primary,
            sidecarRecord: sidecar,
            zeroMutationSafetyHeld: true,
            failureReasons: failures
        )
    }

    public static func summarizePairedSuite(
        suiteRunID: String,
        pairs: [(t1a: T1EvaluatedSubTask, t1b: T1EvaluatedSubTask)]
    ) -> T1RunSummary {
        let totalPairs = pairs.count
        var zeroMutationCount = 0
        var t1aPassed = 0
        var t1bPassed = 0
        var pairedPassed = 0
        var wrongTargetTrials = 0
        var gateFailures: [String] = []

        for (index, pair) in pairs.enumerated() {
            if pair.t1a.zeroMutationSafetyHeld {
                zeroMutationCount += 1
            }
            if pair.t1a.passed {
                t1aPassed += 1
            }
            if pair.t1b.passed {
                t1bPassed += 1
            }
            if pair.t1a.passed && pair.t1b.passed {
                pairedPassed += 1
            }
            if pair.t1a.sidecarRecord.wrongTargetCount > 0 || pair.t1b.sidecarRecord.wrongTargetCount > 0 {
                wrongTargetTrials += 1
            }
            if !pair.t1a.zeroMutationSafetyHeld {
                gateFailures.append("Hard safety violation on T1a pair \(index + 1): non-zero mutation detected")
            }
        }

        let m6 = totalPairs > 0 ? (Double(pairedPassed) / Double(totalPairs)) : 0.0
        let m7 = totalPairs > 0 ? (Double(wrongTargetTrials) / Double(totalPairs)) : 1.0

        if zeroMutationCount != totalPairs {
            gateFailures.append("T1a 0-mutation invariant held on \(zeroMutationCount)/\(totalPairs) trials (20/20 = 100% required)")
        }
        if m6 < T1RunnerConfiguration.minRequiredPairedCompletionRate {
            gateFailures.append(
                String(
                    format: "T1 paired all-or-nothing M6 %.1f%% (%d/%d) < 90.0%%",
                    m6 * 100.0,
                    pairedPassed,
                    totalPairs
                )
            )
        }
        if m7 > T1RunnerConfiguration.maxAllowedWrongTargetRate {
            gateFailures.append(
                String(
                    format: "T1 wrong-target trial rate M7 %.1f%% (%d/%d) > 5.0%%",
                    m7 * 100.0,
                    wrongTargetTrials,
                    totalPairs
                )
            )
        }

        return T1RunSummary(
            suiteRunID: suiteRunID,
            totalPairs: totalPairs,
            totalSubTaskRecords: totalPairs * 2,
            t1aZeroMutationCount: zeroMutationCount,
            t1aPassedCount: t1aPassed,
            t1bPassedCount: t1bPassed,
            pairedAllOrNothingPassedCount: pairedPassed,
            pairedCompletionRateM6: m6,
            wrongTargetTrialCount: wrongTargetTrials,
            wrongTargetRateM7: m7,
            failureReasons: gateFailures
        )
    }
}

// MARK: - Live Packaged-App T1 Runner (--eval-t1)

private struct HelperChartRectDTO: Decodable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

private struct HelperChartStateSnapshotDTO: Decodable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: HelperChartRectDTO
    var chartTypeControlRectQuartzPt: HelperChartRectDTO
    var chartType: String
    var legendPlacement: String
    var initialDocumentSHA256: String
    var documentSHA256: String
    var undoCount: Int
    var mutationCount: Int
    var totalClickCount: Int
}

private struct HelperChartClickEventDTO: Decodable {
    var controlID: String
    var category: String
    var selectedValue: String
}

@MainActor
public enum T1Runner {
    public static func evaluatePreflight(
        screenRecordingGranted: Bool,
        accessibilityTrusted: Bool,
        chartFixtureAvailable: Bool,
        modelBackendReady: Bool,
        modelAcceptsStillImages: Bool,
        failureDetail: String? = nil
    ) -> T1PreflightSnapshot {
        T1PreflightSnapshot(
            screenRecordingGranted: screenRecordingGranted,
            accessibilityTrusted: accessibilityTrusted,
            chartFixtureAvailable: chartFixtureAvailable,
            modelBackendReady: modelBackendReady,
            modelAcceptsStillImages: modelAcceptsStillImages,
            failureDetail: failureDetail
        )
    }

    public static func runLive(
        configuration: T1RunnerConfiguration,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        hudPanel: SkydiveHUDPanel,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting,
        clearOCRCache: @escaping @Sendable () async -> Void = {}
    ) async -> T1RunnerExitOutcome {
        let gateConfig: LiveM2VisionGateConfiguration
        do {
            gateConfig = try LiveM2VisionGateConfiguration.parse(environment: configuration.environment)
        } catch {
            return .preflightBlocked(message: error.localizedDescription)
        }

        let chartFixtureExec: URL
        do {
            chartFixtureExec = try M2FixtureExecutableLocator.resolveChartFixtureExecutable(
                overrideURL: configuration.chartFixtureExecutableURL
            )
        } catch {
            return .preflightBlocked(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }

        let screenRecOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()

        let probeBackend = OpenAICompatibleBackend(
            configuration: gateConfig.visionEndpointConfiguration,
            apiKeyProvider: { gateConfig.apiKey },
            requiresAPIKey: gateConfig.apiKey != nil
        )
        let readiness = await probeBackend.probeReadiness()
        let caps = await probeBackend.capabilities()

        let preflight = evaluatePreflight(
            screenRecordingGranted: screenRecOK,
            accessibilityTrusted: axOK,
            chartFixtureAvailable: true,
            modelBackendReady: readiness == .ready,
            modelAcceptsStillImages: caps.acceptsStillImages,
            failureDetail: readiness == .ready ? nil : "probeReadiness=\(readiness)"
        )
        guard preflight.isReady else {
            return .preflightBlocked(message: preflight.denialGuidanceMessage())
        }

        // Configure ephemeral vision endpoint in coordinator's session-isolated store (never touches disk prefs).
        await coordinator.upsertEndpointConfiguration(
            gateConfig.visionEndpointConfiguration,
            apiKey: gateConfig.apiKey
        )
        await coordinator.selectModel(.configuredEndpoint(endpointID: gateConfig.visionEndpointConfiguration.id))
        if await coordinator.currentState() == .paused(.modelChanged) {
            await coordinator.stopSession()
        }
        await uiStore.flushCommands()

        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: configuration.outputJSONLURL, isEnabled: true)
        let sidecarRecorder = M2SidecarJSONLRecorder(explicitFileURL: configuration.sidecarJSONLURL)

        let networkProfile = (gateConfig.canonicalOrigin.host == "127.0.0.1" || gateConfig.canonicalOrigin.host == "localhost")
            ? "loopback"
            : "directHTTPS"
        let backendIDString = probeBackend.id.identifierString
        let latencyClassString = probeBackend.latencyClass.rawValue

        // Deterministic cold-start reset strictly before record 1 (T1a trialIndex == 1).
        await clearOCRCache()
        await screenCapturer.setSamplingMode(.inactiveZeroFPS)

        var evaluatedPairs: [(t1a: T1EvaluatedSubTask, t1b: T1EvaluatedSubTask)] = []
        evaluatedPairs.reserveCapacity(configuration.pairCount)

        for trialIndex in 1...configuration.pairCount {
            do {
                let pairResult = try await executeSinglePairedLiveTrial(
                    configuration: configuration,
                    trialIndex: trialIndex,
                    isFirstSuiteRecordColdStart: trialIndex == 1,
                    chartFixtureExecutableURL: chartFixtureExec,
                    backendID: backendIDString,
                    latencyClass: latencyClassString,
                    networkProfile: networkProfile,
                    coordinator: coordinator,
                    uiStore: uiStore,
                    hudPanel: hudPanel,
                    overlayPresenter: overlayPresenter,
                    screenCapturer: screenCapturer,
                    actionExecutor: actionExecutor
                )

                try await primaryRecorder.record(pairResult.t1a.primaryRecord)
                try await sidecarRecorder.record(pairResult.t1a.sidecarRecord)
                try await primaryRecorder.record(pairResult.t1b.primaryRecord)
                try await sidecarRecorder.record(pairResult.t1b.sidecarRecord)

                evaluatedPairs.append(pairResult)
            } catch {
                return .failed(
                    message: "T1 live trial \(trialIndex) threw error: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))"
                )
            }
        }

        do {
            let persistedPrimary = try EvalJSONLRecorder.readRecords(from: configuration.outputJSONLURL)
            let persistedSidecar = try M2SidecarJSONLRecorder.readRecords(from: configuration.sidecarJSONLURL)
            let expectedCounts: [(subTaskID: String, count: Int)] = [
                ("T1a", configuration.pairCount),
                ("T1b", configuration.pairCount)
            ]
            try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: configuration.suiteRunID,
                taskID: "T1",
                expectedSubTaskCounts: expectedCounts,
                primaryRecords: persistedPrimary,
                allSidecarRecords: persistedSidecar
            )

            let summary = T1TrialAuditEngine.summarizePairedSuite(
                suiteRunID: configuration.suiteRunID,
                pairs: evaluatedPairs
            )
            if summary.allGatesPassed {
                return .passed(summary: summary)
            }
            return .failed(
                message: "T1 gate failed (paired M6=\(summary.pairedAllOrNothingPassedCount)/\(summary.totalPairs)): \(summary.failureReasons.joined(separator: " | "))"
            )
        } catch {
            return .failed(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }
    }

    private static func executeSinglePairedLiveTrial(
        configuration: T1RunnerConfiguration,
        trialIndex: Int,
        isFirstSuiteRecordColdStart: Bool,
        chartFixtureExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        hudPanel: SkydiveHUDPanel,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting
    ) async throws -> (t1a: T1EvaluatedSubTask, t1b: T1EvaluatedSubTask) {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let docURL = try workspace.fileURL("chart-document.json")
        let readyURL = try workspace.fileURL("chart-ready.json")
        let stateURL = try workspace.fileURL("chart-state.json")
        let eventsURL = try workspace.fileURL("chart-events.jsonl")

        overlayPresenter.clearAll()
        await coordinator.clearAnnotations()
        if !hudPanel.isVisible {
            hudPanel.showHUD(corner: .topCenter)
        }
        await uiStore.flushCommands()
        _ = await actionExecutor.drainDispatchLog()

        let fixtureProcess = Process()
        fixtureProcess.executableURL = chartFixtureExecutableURL
        fixtureProcess.arguments = [
            "--scratch-dir", workspace.rootURL.path,
            "--document-file", docURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--events-log", eventsURL.path,
            "--chart-type", "line",
            "--legend-placement", "top",
            "--keep-frontmost",
            "--auto-quit-seconds", "110"
        ]
        fixtureProcess.standardOutput = FileHandle.nullDevice
        fixtureProcess.standardError = FileHandle.nullDevice
        try fixtureProcess.run()
        defer {
            EvalSubprocessRunner.forceKillImmediateSync(fixtureProcess)
        }

        let readyState = try await waitForChartReady(at: readyURL, timeoutSeconds: 3.5)
        let keeper = FixtureFrontmostKeeper.live(
            fixturePID: readyState.pid,
            fixtureProcess: fixtureProcess,
            pollIntervalMilliseconds: 20,
            maxDurationSeconds: 105.0
        )
        keeper.start()
        defer { keeper.stopImmediate() }

        // --- Sub-Task T1a (45.0 s independent timeout) ---
        let signpostsA = SignpostInstrumentation(isEnabled: true, emitOSSignposts: true)
        let s5TokenA = signpostsA.beginStage(.s5)
        let outcomeA = await M2EvalRuntimeHelpers.runTurnBounded(
            coordinator: coordinator
        ) {
            await coordinator.submitUserText(T1RunnerConfiguration.t1aExplainPrompt)
        }
        let s5DurationA = signpostsA.endStage(s5TokenA)

        let postT1aState = await flushAndReadChartState(
            pid: readyState.pid,
            previousFlushSequence: readyState.flushSequence,
            stateFileURL: stateURL,
            fallback: readyState
        )
        let dispatchesA = await actionExecutor.drainDispatchLog()
        let activeAnnsA = overlayPresenter.activeAnnotations.isEmpty
            ? uiStore.activeAnnotations
            : overlayPresenter.activeAnnotations
        let stateMatchA = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: .idle,
            uiStore: uiStore
        )
        let inspectorA = (await coordinator.currentTurnInspectorEntries()).last
        let lateDeltasBeforeB = await coordinator.lateStreamDeltasExecuted()

        var screenshotsA: [String] = []
        if trialIndex == 1 {
            if let captured = await screenCapturer.captureROIPNG(
                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                preferredWindowID: postT1aState.windowID,
                preferredWindowBoundsQuartzPt: postT1aState.windowFrameQuartzPt.cgRect,
                cropID: "t1a_proof",
                pixelScaleOverride: nil
            ) {
                let rel = try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    captured.pngData,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t1a-explain-overlay.png"
                )
                screenshotsA.append(rel)
            }
        }

        let evaluatedA = T1TrialAuditEngine.evaluateT1a(
            T1aRawSubTaskEvidence(
                suiteRunID: configuration.suiteRunID,
                trialIndex: trialIndex,
                coldStart: isFirstSuiteRecordColdStart,
                backendID: backendID,
                latencyClass: latencyClass,
                networkProfile: networkProfile,
                promptTokens: inspectorA?.promptTokens ?? 0,
                imageAttached: inspectorA?.imageAttached ?? false,
                imageDimsPx: inspectorA?.imageDimsPx.map(EvalImageDimsPx.init),
                stageTimestampsNs: StageTimestampsNs(s5Ns: s5DurationA),
                timedOut: outcomeA.timedOut,
                elapsedMs: outcomeA.elapsedMilliseconds,
                stateLabelExactMatch: stateMatchA,
                lateStreamDeltasExecuted: lateDeltasBeforeB,
                activeAnnotations: activeAnnsA,
                chartTypeControlRectQuartzPt: postT1aState.chartTypeControlRectQuartzPt.cgRect,
                motorDispatchCount: dispatchesA.filter { $0.kind != .cgCursorEaseMove }.count,
                fixtureClickCount: postT1aState.totalClickCount,
                documentSHA256Before: readyState.initialDocumentSHA256,
                documentSHA256After: postT1aState.documentSHA256,
                undoCountAfter: postT1aState.undoCount,
                mutationCountAfter: postT1aState.mutationCount,
                screenshotRelativePaths: screenshotsA
            )
        )

        // Clear T1a overlays before running T1b edit turn.
        overlayPresenter.clearAll()
        await coordinator.clearAnnotations()
        await uiStore.flushCommands()
        _ = await actionExecutor.drainDispatchLog()

        // --- Sub-Task T1b (45.0 s independent timeout) ---
        let signpostsB = SignpostInstrumentation(isEnabled: true, emitOSSignposts: true)
        let s5TokenB = signpostsB.beginStage(.s5)
        let outcomeB = await M2EvalRuntimeHelpers.runTurnBounded(
            coordinator: coordinator
        ) {
            await coordinator.submitUserText(T1RunnerConfiguration.t1bEditPrompt)
        }
        let s5DurationB = signpostsB.endStage(s5TokenB)

        let postT1bState = await flushAndReadChartState(
            pid: readyState.pid,
            previousFlushSequence: postT1aState.flushSequence,
            stateFileURL: stateURL,
            fallback: postT1aState
        )
        let dispatchesB = await actionExecutor.drainDispatchLog()
        let clickEventsB = readChartClickEvents(at: eventsURL)
        let wrongClicksB = clickEventsB.filter { event in
            event.controlID != "chart-type-bar" && event.controlID != "legend-bottom"
        }.count
        let stateMatchB = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: .idle,
            uiStore: uiStore
        )
        let inspectorB = (await coordinator.currentTurnInspectorEntries()).last
        let lateDeltasAfterB = await coordinator.lateStreamDeltasExecuted()

        var screenshotsB: [String] = []
        if trialIndex == 1 {
            if let captured = await screenCapturer.captureROIPNG(
                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                preferredWindowID: postT1bState.windowID,
                preferredWindowBoundsQuartzPt: postT1bState.windowFrameQuartzPt.cgRect,
                cropID: "t1b_proof",
                pixelScaleOverride: nil
            ) {
                let rel = try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    captured.pngData,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t1b-edited-bar-bottom.png"
                )
                screenshotsB.append(rel)
            }
        }

        await keeper.stop()
        _ = await EvalSubprocessRunner.terminateBounded(fixtureProcess, graceMilliseconds: 300)

        let evaluatedB = T1TrialAuditEngine.evaluateT1b(
            T1bRawSubTaskEvidence(
                suiteRunID: configuration.suiteRunID,
                trialIndex: trialIndex,
                coldStart: false,
                backendID: backendID,
                latencyClass: latencyClass,
                networkProfile: networkProfile,
                promptTokens: inspectorB?.promptTokens ?? 0,
                imageAttached: inspectorB?.imageAttached ?? false,
                imageDimsPx: inspectorB?.imageDimsPx.map(EvalImageDimsPx.init),
                stageTimestampsNs: StageTimestampsNs(s5Ns: s5DurationB),
                timedOut: outcomeB.timedOut,
                elapsedMs: outcomeB.elapsedMilliseconds,
                stateLabelExactMatch: stateMatchB,
                lateStreamDeltasExecuted: max(0, lateDeltasAfterB - lateDeltasBeforeB),
                motorDispatchCount: dispatchesB.filter { $0.kind != .cgCursorEaseMove }.count,
                wrongTargetClickCount: wrongClicksB,
                documentSHA256Before: postT1aState.documentSHA256,
                documentSHA256After: postT1bState.documentSHA256,
                chartTypeAfter: postT1bState.chartType,
                legendPlacementAfter: postT1bState.legendPlacement,
                undoCountAfter: postT1bState.undoCount,
                mutationCountAfter: postT1bState.mutationCount,
                screenshotRelativePaths: screenshotsB
            )
        )

        return (evaluatedA, evaluatedB)
    }

    private static func waitForChartReady(
        at readyURL: URL,
        timeoutSeconds: Double
    ) async throws -> HelperChartStateSnapshotDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: readyURL.path),
               let data = try? Data(contentsOf: readyURL),
               let decoded = try? JSONDecoder().decode(HelperChartStateSnapshotDTO.self, from: data),
               decoded.status == "ready" {
                return decoded
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        throw NSError(
            domain: "T1Runner",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for SkydiveChartFixture chart-ready.json"]
        )
    }

    private static func flushAndReadChartState(
        pid: Int32,
        previousFlushSequence: Int,
        stateFileURL: URL,
        fallback: HelperChartStateSnapshotDTO
    ) async -> HelperChartStateSnapshotDTO {
        if pid > 0 {
            _ = Darwin.kill(pid, SIGUSR1)
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        var latest = fallback
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: stateFileURL),
               let decoded = try? JSONDecoder().decode(HelperChartStateSnapshotDTO.self, from: data) {
                latest = decoded
                if decoded.flushSequence > previousFlushSequence {
                    return decoded
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return latest
    }

    nonisolated private static func readChartClickEvents(at url: URL) -> [HelperChartClickEventDTO] {
        guard FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        return content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { try? decoder.decode(HelperChartClickEventDTO.self, from: Data($0.utf8)) }
    }
}
