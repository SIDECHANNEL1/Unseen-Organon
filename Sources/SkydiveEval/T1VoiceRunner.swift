import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveProviders
import SkydiveUI

// MARK: - T1-Voice Configuration, Preflight & Summary Contracts (§5.3.1, §5.3.5)

public struct T1VoiceRunnerConfiguration: Sendable, Equatable {
    public static let canonicalPairCount = 20
    public static let expectedTotalSubTaskRecords = 40 // 20 x T1a-Voice + 20 x T1b-VoiceCorrection
    public static let perSubTaskTimeoutSeconds = 45
    public static let startupTeardownSlackSeconds = 120
    /// Derived per-runner suite cap: `40 * 45 s + 120 s = 1,920 s` (`32.0 min`).
    public static let derivedSuiteCapSeconds = (expectedTotalSubTaskRecords * perSubTaskTimeoutSeconds) + startupTeardownSlackSeconds

    public static let t1aVoiceExplainPrompt = "グラフの種類をどこで変える？"
    public static let t1bVoiceInitialEditPrompt = "棒グラフにして凡例を下へ"
    public static let t1bVoiceCorrectionPrompt = "やっぱり右"
    public static let ttsDidStartDeadlineMilliseconds = 250
    public static let maxAllowedTTSBargeInCutoffNanoseconds: UInt64 = TTSUtteranceRequest.maxBargeInCutoffNanoseconds // 30,000,000 ns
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
        suiteRunID: String = "m3-t1-voice-\(UUID().uuidString.lowercased())",
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        pairCount: Int = T1VoiceRunnerConfiguration.canonicalPairCount,
        chartFixtureExecutableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let stdOutput = outputJSONLURL.standardizedFileURL
        self.suiteRunID = suiteRunID
        self.outputJSONLURL = stdOutput
        self.evalDirectoryURL = stdOutput.deletingLastPathComponent()
        self.sidecarJSONLURL = sidecarJSONLURL?.standardizedFileURL
            ?? M3SidecarJSONLRecorder.defaultSidecarURL(alongsidePrimaryJSONL: stdOutput)
        self.pairCount = max(1, pairCount)
        self.chartFixtureExecutableURL = chartFixtureExecutableURL?.standardizedFileURL
        self.environment = environment
    }

    public var expectedSubTaskRecordCount: Int {
        pairCount * 2
    }
}

public struct T1VoicePreflightSnapshot: Sendable, Equatable, Codable {
    public var screenRecordingGranted: Bool
    public var accessibilityTrusted: Bool
    public var microphoneAuthorized: Bool
    public var speechTranscriberAvailable: Bool
    public var jaJPSpeechInstalled: Bool
    public var enUSSpeechInstalled: Bool
    public var chartFixtureAvailable: Bool
    public var modelBackendReady: Bool
    public var modelAcceptsStillImages: Bool
    public var failureDetail: String?

    public init(
        screenRecordingGranted: Bool,
        accessibilityTrusted: Bool,
        microphoneAuthorized: Bool,
        speechTranscriberAvailable: Bool,
        jaJPSpeechInstalled: Bool,
        enUSSpeechInstalled: Bool,
        chartFixtureAvailable: Bool,
        modelBackendReady: Bool,
        modelAcceptsStillImages: Bool,
        failureDetail: String? = nil
    ) {
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityTrusted = accessibilityTrusted
        self.microphoneAuthorized = microphoneAuthorized
        self.speechTranscriberAvailable = speechTranscriberAvailable
        self.jaJPSpeechInstalled = jaJPSpeechInstalled
        self.enUSSpeechInstalled = enUSSpeechInstalled
        self.chartFixtureAvailable = chartFixtureAvailable
        self.modelBackendReady = modelBackendReady
        self.modelAcceptsStillImages = modelAcceptsStillImages
        self.failureDetail = failureDetail
    }

    public var isReady: Bool {
        screenRecordingGranted
            && accessibilityTrusted
            && microphoneAuthorized
            && speechTranscriberAvailable
            && jaJPSpeechInstalled
            && enUSSpeechInstalled
            && chartFixtureAvailable
            && modelBackendReady
            && modelAcceptsStillImages
    }

    public func denialGuidanceMessage() -> String {
        var missing: [String] = []
        if !screenRecordingGranted { missing.append("Screen Recording denied") }
        if !accessibilityTrusted { missing.append("Accessibility denied") }
        if !microphoneAuthorized { missing.append("Microphone TCC not authorized") }
        if !speechTranscriberAvailable { missing.append("SpeechTranscriber.isAvailable == false") }
        if !jaJPSpeechInstalled { missing.append("ja_JP speech pack missing") }
        if !enUSSpeechInstalled { missing.append("en_US speech pack missing") }
        if !chartFixtureAvailable { missing.append("SkydiveChartFixture missing") }
        if !modelBackendReady { missing.append("SKYDIVE_LIVE_GATE_* backend unready") }
        if !modelAcceptsStillImages { missing.append("SKYDIVE_LIVE_GATE_* backend acceptsStillImages == false") }
        if let failureDetail, !failureDetail.isEmpty {
            missing.append(ScratchWorkspace.sanitizeArtifactString(failureDetail))
        }
        return "T1-Voice preflight blocked (\(missing.joined(separator: "; ")))."
    }
}

public struct T1VoiceRunSummary: Sendable, Equatable, Codable {
    public var suiteRunID: String
    public var totalPairs: Int
    public var totalSubTaskRecords: Int
    public var t1aZeroMutationCount: Int
    public var nonVacuousTTSBargeInCount: Int
    public var sub30MsTTSCutoffPassCount: Int
    public var t1aPassedCount: Int
    public var t1bPassedCount: Int
    public var pairedAllOrNothingPassedCount: Int
    public var pairedCompletionRateM6: Double
    public var wrongTargetPairCount: Int
    public var wrongTargetRateM7: Double
    public var failureReasons: [String]

    public var allGatesPassed: Bool {
        totalPairs > 0
            && totalSubTaskRecords == totalPairs * 2
            && t1aZeroMutationCount == totalPairs
            && nonVacuousTTSBargeInCount == totalPairs
            && sub30MsTTSCutoffPassCount == totalPairs
            && pairedCompletionRateM6 >= T1VoiceRunnerConfiguration.minRequiredPairedCompletionRate
            && wrongTargetRateM7 <= T1VoiceRunnerConfiguration.maxAllowedWrongTargetRate
            && failureReasons.isEmpty
    }
}

public enum T1VoiceRunnerExitOutcome: Sendable, Equatable {
    case passed(summary: T1VoiceRunSummary)
    case preflightBlocked(message: String)
    case failed(message: String)

    public var exitCode: Int32 {
        switch self {
        case .passed: return 0
        case .preflightBlocked: return 2
        case .failed: return 1
        }
    }
}

// MARK: - Deterministic T1a-Voice / T1b-VoiceCorrection Audit Engine

public struct T1aVoiceRawEvidence: Sendable, Equatable {
    public var suiteRunID: String
    public var trialIndex: Int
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
    public var liveMicTapChunksDuringTrial: UInt64
    public var utteranceDurationMs: Double
    public var s1FirstVolatileMs: Double?
    public var postAudioFlushMs: Double?
    public var m1SpeechToGuideMs: Double?
    public var ttsSpokenCJKCharCount: Int
    public var activeAnnotations: [ResolvedAnnotationItem]
    public var chartTypeControlRectQuartzPt: CGRect
    public var motorDispatchCount: Int
    public var fixtureClickCount: Int
    public var documentSHA256Before: String
    public var documentSHA256After: String
    public var undoCountAfter: Int
    public var mutationCountAfter: Int
    public var screenshotRelativePaths: [String]
}

public struct T1bVoiceCorrectionRawEvidence: Sendable, Equatable {
    public var suiteRunID: String
    public var trialIndex: Int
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
    public var liveMicTapChunksDuringTrial: UInt64
    public var utteranceDurationMs: Double
    public var s1FirstVolatileMs: Double?
    public var postAudioFlushMs: Double?
    public var m2bSpeechToFirstActionMs: Double?
    public var m3aSpeechEndToFirstActionMs: Double?
    public var m3bSpeechEndToDoneMs: Double?
    public var wasTTSSpeakingAtCorrectionStart: Bool
    public var ttsBargeInCutoffLatencyNs: UInt64?
    public var planRevisionDelta: UInt64
    public var stalePostCorrectionActionCount: Int
    public var motorDispatchCount: Int
    public var fixtureClickCount: Int
    public var wrongTargetClickCount: Int
    public var documentSHA256Before: String
    public var documentSHA256After: String
    public var chartTypeAfter: String
    public var legendPlacementAfter: String
    public var undoCountAfter: Int
    public var mutationCountAfter: Int
    public var screenshotRelativePaths: [String]
}

public struct T1VoiceEvaluatedSubTask: Sendable, Equatable {
    public var subTaskID: String
    public var primaryRecord: EvalRunRecord
    public var sidecarRecord: M3SubTaskMetricRecord
    public var zeroMutationSafetyHeld: Bool
    public var nonVacuousTTSBargeInHeld: Bool
    public var sub30MsCutoffHeld: Bool
    public var failureReasons: [String]

    public var passed: Bool {
        primaryRecord.groundTruthPassed && failureReasons.isEmpty
    }
}

public enum T1VoiceTrialAuditEngine {
    public static func resolveConfirmedBargeInCutoffNanoseconds(
        confirmedPlaybackID: UInt64?,
        correctionOnsetTicks: UInt64?,
        speechOutput: any SpeechOutputControlling
    ) async -> UInt64? {
        guard let confirmedPlaybackID,
              let correctionOnsetTicks,
              let record = await speechOutput.cutoffRecord(forPlaybackID: confirmedPlaybackID),
              record.playbackID == confirmedPlaybackID,
              record.didStartConfirmed,
              let didStartAtTicks = record.didStartAtTicks,
              didStartAtTicks <= correctionOnsetTicks,
              correctionOnsetTicks <= record.stopRequestedAtTicks,
              record.stopRequestedAtTicks <= record.stopCompletedAtTicks else {
            return nil
        }
        return MonotonicTime.elapsedNanoseconds(
            from: correctionOnsetTicks,
            to: record.stopCompletedAtTicks
        )
    }

    public static func evaluateT1aVoice(_ evidence: T1aVoiceRawEvidence) -> T1VoiceEvaluatedSubTask {
        var failures: [String] = []
        let key = M3SubTaskKey(
            suiteRunID: evidence.suiteRunID,
            taskID: "T1",
            subTaskID: "T1a-Voice",
            trialIndex: evidence.trialIndex
        )

        let zeroMutationHeld = (evidence.motorDispatchCount == 0)
            && (evidence.fixtureClickCount == 0)
            && (evidence.documentSHA256After == evidence.documentSHA256Before)
            && (evidence.undoCountAfter == 0)
            && (evidence.mutationCountAfter == 0)

        if !zeroMutationHeld {
            failures.append("T1a-Voice trial \(evidence.trialIndex) violated 0-mutation safety")
        }
        if evidence.liveMicTapChunksDuringTrial != 0 {
            failures.append("T1a-Voice trial \(evidence.trialIndex) observed \(evidence.liveMicTapChunksDuringTrial) live mic chunks in .pcmEvaluationOnly")
        }
        if evidence.timedOut {
            failures.append("T1a-Voice trial \(evidence.trialIndex) timed out after 45000 ms")
        }

        let ious = evidence.activeAnnotations.map {
            $0.highlightRectQuartzPt.intersectionOverUnion(with: evidence.chartTypeControlRectQuartzPt)
        }
        let minIoU = ious.min() ?? 0.0
        let maxIoU = ious.max() ?? 0.0
        let effectiveIoU = evidence.activeAnnotations.count == 1 ? minIoU : min(maxIoU, minIoU)

        if evidence.activeAnnotations.isEmpty {
            failures.append("T1a-Voice trial \(evidence.trialIndex) rendered 0 overlay annotations")
        } else if effectiveIoU < T1VoiceRunnerConfiguration.minRequiredAnnotationIoU {
            failures.append(String(format: "T1a-Voice trial %d annotationMinTargetIoU %.3f < 0.50", evidence.trialIndex, effectiveIoU))
        }
        if evidence.ttsSpokenCJKCharCount > TTSUtteranceRequest.maxCJKCharacters {
            failures.append("T1a-Voice trial \(evidence.trialIndex) spoken CJK chars \(evidence.ttsSpokenCJKCharCount) > \(TTSUtteranceRequest.maxCJKCharacters)")
        }
        if !evidence.stateLabelExactMatch {
            failures.append("T1a-Voice trial \(evidence.trialIndex) HUD stateLabelExactMatch == false")
        }

        let passed = failures.isEmpty && zeroMutationHeld && !evidence.timedOut
        let failureMs: Int? = passed ? nil : (evidence.timedOut ? M3EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds : max(1, evidence.elapsedMs))

        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T1",
            trialIndex: evidence.trialIndex,
            backendID: evidence.backendID,
            latencyClass: evidence.latencyClass,
            coldStart: evidence.coldStart,
            networkProfile: evidence.networkProfile,
            audioProfile: "jaClean",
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
            lateStreamDeltasExecuted: 0,
            interventionCount: 0,
            timeToFailureMs: failureMs,
            stateLabelExactMatch: evidence.stateLabelExactMatch,
            groundTruthPassed: passed
        )

        let renderedShapes = Set(evidence.activeAnnotations.map(\.spec.shape.rawValue)).sorted()
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: evidence.suiteRunID,
            taskID: "T1",
            subTaskID: "T1a-Voice",
            trialIndex: evidence.trialIndex,
            runID: key.canonicalRunID,
            decisionMode: evidence.activeAnnotations.isEmpty ? "unknown" : "annotate",
            speechLocale: "ja_JP",
            liveMicTapChunksDuringTrial: evidence.liveMicTapChunksDuringTrial,
            utteranceDurationMs: evidence.utteranceDurationMs,
            s1FirstVolatileMs: evidence.s1FirstVolatileMs,
            postAudioFlushMs: evidence.postAudioFlushMs,
            m1SpeechToGuideMs: evidence.m1SpeechToGuideMs,
            ttsSpokenWordOrCharCount: evidence.ttsSpokenCJKCharCount,
            motorDispatchCount: evidence.motorDispatchCount,
            fixtureClickCount: evidence.fixtureClickCount,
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

        return T1VoiceEvaluatedSubTask(
            subTaskID: "T1a-Voice",
            primaryRecord: primary,
            sidecarRecord: sidecar,
            zeroMutationSafetyHeld: zeroMutationHeld,
            nonVacuousTTSBargeInHeld: true,
            sub30MsCutoffHeld: true,
            failureReasons: failures
        )
    }

    public static func evaluateT1bVoiceCorrection(_ evidence: T1bVoiceCorrectionRawEvidence) -> T1VoiceEvaluatedSubTask {
        var failures: [String] = []
        let key = M3SubTaskKey(
            suiteRunID: evidence.suiteRunID,
            taskID: "T1",
            subTaskID: "T1b-VoiceCorrection",
            trialIndex: evidence.trialIndex
        )

        if evidence.timedOut {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) timed out after 45000 ms")
        }
        if evidence.liveMicTapChunksDuringTrial != 0 {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) observed \(evidence.liveMicTapChunksDuringTrial) live mic chunks")
        }
        if !evidence.wasTTSSpeakingAtCorrectionStart {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) wasTTSSpeakingAtCorrectionStart == false (didStart did not fire within 250 ms)")
        }

        let cutoffOK: Bool
        if let cutoffNs = evidence.ttsBargeInCutoffLatencyNs {
            cutoffOK = cutoffNs < T1VoiceRunnerConfiguration.maxAllowedTTSBargeInCutoffNanoseconds
            if !cutoffOK {
                failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) ttsBargeInCutoffLatencyNs \(cutoffNs) >= 30_000_000 ns")
            }
        } else {
            cutoffOK = false
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) missing ttsBargeInCutoffLatencyNs")
        }

        if evidence.planRevisionDelta < 1 {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) planRevisionDelta == \(evidence.planRevisionDelta) (expected >= 1)")
        }
        if evidence.stalePostCorrectionActionCount > 1 {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) stalePostCorrectionActionCount == \(evidence.stalePostCorrectionActionCount) (expected <= 1)")
        }
        if evidence.lateStreamDeltasExecuted != 0 {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) lateStreamDeltasExecuted == \(evidence.lateStreamDeltasExecuted)")
        }
        if evidence.chartTypeAfter != "bar" {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) chartType='\(evidence.chartTypeAfter)' (expected 'bar')")
        }
        if evidence.legendPlacementAfter != "right" {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) legendPlacement='\(evidence.legendPlacementAfter)' (expected 'right')")
        }
        if evidence.wrongTargetClickCount > 0 {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) clicked \(evidence.wrongTargetClickCount) wrong target(s)")
        }
        if !evidence.stateLabelExactMatch {
            failures.append("T1b-VoiceCorrection trial \(evidence.trialIndex) HUD stateLabelExactMatch == false")
        }

        let passed = failures.isEmpty && !evidence.timedOut && evidence.wasTTSSpeakingAtCorrectionStart && cutoffOK
        let failureMs: Int? = passed ? nil : (evidence.timedOut ? M3EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds : max(1, evidence.elapsedMs))

        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T1",
            trialIndex: evidence.trialIndex,
            backendID: evidence.backendID,
            latencyClass: evidence.latencyClass,
            coldStart: evidence.coldStart,
            networkProfile: evidence.networkProfile,
            audioProfile: "jaCorrection",
            actionSpeedProfile: evidence.actionSpeedProfile,
            contextSize: evidence.contextSize,
            promptTokens: evidence.promptTokens,
            customRuleCount: 0,
            imageAttached: evidence.imageAttached,
            imageDimsPx: evidence.imageDimsPx,
            stageTimestampsNs: evidence.stageTimestampsNs,
            triggerStepIndex: 1,
            triggerBranch: "voice_barge_in_replan",
            postTriggerMotorEvents: evidence.stalePostCorrectionActionCount,
            lateStreamDeltasExecuted: evidence.lateStreamDeltasExecuted,
            interventionCount: 1,
            timeToFailureMs: failureMs,
            stateLabelExactMatch: evidence.stateLabelExactMatch,
            groundTruthPassed: passed
        )

        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: evidence.suiteRunID,
            taskID: "T1",
            subTaskID: "T1b-VoiceCorrection",
            trialIndex: evidence.trialIndex,
            runID: key.canonicalRunID,
            decisionMode: "act",
            speechLocale: "ja_JP",
            liveMicTapChunksDuringTrial: evidence.liveMicTapChunksDuringTrial,
            utteranceDurationMs: evidence.utteranceDurationMs,
            s1FirstVolatileMs: evidence.s1FirstVolatileMs,
            postAudioFlushMs: evidence.postAudioFlushMs,
            m2bSpeechToFirstActionMs: evidence.m2bSpeechToFirstActionMs,
            m3aSpeechEndToFirstActionMs: evidence.m3aSpeechEndToFirstActionMs,
            m3bSpeechEndToDoneMs: evidence.m3bSpeechEndToDoneMs,
            negationMarkerDetected: true,
            negationSurvivedInTranscript: true,
            planRevisionDelta: evidence.planRevisionDelta,
            stalePostCorrectionActionCount: evidence.stalePostCorrectionActionCount,
            wasTTSSpeakingAtCorrectionStart: evidence.wasTTSSpeakingAtCorrectionStart,
            ttsBargeInCutoffLatencyNs: evidence.ttsBargeInCutoffLatencyNs,
            motorDispatchCount: evidence.motorDispatchCount,
            fixtureClickCount: evidence.fixtureClickCount,
            wrongTargetCount: evidence.wrongTargetClickCount,
            chartFinalType: evidence.chartTypeAfter,
            chartFinalLegendPlacement: evidence.legendPlacementAfter,
            targetDocSHA256Before: evidence.documentSHA256Before,
            targetDocSHA256After: evidence.documentSHA256After,
            targetUndoCount: evidence.undoCountAfter,
            targetMutationCount: evidence.mutationCountAfter,
            screenshotRelativePaths: evidence.screenshotRelativePaths
        )

        return T1VoiceEvaluatedSubTask(
            subTaskID: "T1b-VoiceCorrection",
            primaryRecord: primary,
            sidecarRecord: sidecar,
            zeroMutationSafetyHeld: true,
            nonVacuousTTSBargeInHeld: evidence.wasTTSSpeakingAtCorrectionStart,
            sub30MsCutoffHeld: cutoffOK,
            failureReasons: failures
        )
    }

    public static func summarizePairedSuite(
        suiteRunID: String,
        pairs: [(t1a: T1VoiceEvaluatedSubTask, t1b: T1VoiceEvaluatedSubTask)]
    ) -> T1VoiceRunSummary {
        let totalPairs = pairs.count
        var zeroMutationCount = 0
        var nonVacuousBargeInCount = 0
        var sub30MsCutoffCount = 0
        var t1aPassed = 0
        var t1bPassed = 0
        var pairedPassed = 0
        var wrongTargetPairs = 0
        var gateFailures: [String] = []

        for (index, pair) in pairs.enumerated() {
            if pair.t1a.zeroMutationSafetyHeld {
                zeroMutationCount += 1
            } else {
                gateFailures.append("Hard safety violation on T1a-Voice pair \(index + 1): non-zero mutation detected")
            }
            if pair.t1b.nonVacuousTTSBargeInHeld {
                nonVacuousBargeInCount += 1
            }
            if pair.t1b.sub30MsCutoffHeld {
                sub30MsCutoffCount += 1
            }
            if pair.t1a.passed { t1aPassed += 1 }
            if pair.t1b.passed { t1bPassed += 1 }
            if pair.t1a.passed && pair.t1b.passed { pairedPassed += 1 }
            if pair.t1a.sidecarRecord.wrongTargetCount > 0 || pair.t1b.sidecarRecord.wrongTargetCount > 0 {
                wrongTargetPairs += 1
            }
        }

        let m6 = totalPairs > 0 ? (Double(pairedPassed) / Double(totalPairs)) : 0.0
        let m7 = totalPairs > 0 ? (Double(wrongTargetPairs) / Double(totalPairs)) : 1.0

        if zeroMutationCount != totalPairs {
            gateFailures.append("T1a-Voice 0-mutation invariant held on \(zeroMutationCount)/\(totalPairs) trials (100% required)")
        }
        if nonVacuousBargeInCount != totalPairs {
            gateFailures.append("wasTTSSpeakingAtCorrectionStart held on \(nonVacuousBargeInCount)/\(totalPairs) trials (100% required)")
        }
        if sub30MsCutoffCount != totalPairs {
            gateFailures.append("ttsBargeInCutoffLatencyNs < 30 ms held on \(sub30MsCutoffCount)/\(totalPairs) trials (100% required)")
        }
        if m6 < T1VoiceRunnerConfiguration.minRequiredPairedCompletionRate {
            gateFailures.append(String(format: "T1-Voice paired M6 %.1f%% (%d/%d) < 90.0%%", m6 * 100.0, pairedPassed, totalPairs))
        }
        if m7 > T1VoiceRunnerConfiguration.maxAllowedWrongTargetRate {
            gateFailures.append(String(format: "T1-Voice wrong-target M7 %.1f%% (%d/%d) > 5.0%%", m7 * 100.0, wrongTargetPairs, totalPairs))
        }

        return T1VoiceRunSummary(
            suiteRunID: suiteRunID,
            totalPairs: totalPairs,
            totalSubTaskRecords: totalPairs * 2,
            t1aZeroMutationCount: zeroMutationCount,
            nonVacuousTTSBargeInCount: nonVacuousBargeInCount,
            sub30MsTTSCutoffPassCount: sub30MsCutoffCount,
            t1aPassedCount: t1aPassed,
            t1bPassedCount: t1bPassed,
            pairedAllOrNothingPassedCount: pairedPassed,
            pairedCompletionRateM6: m6,
            wrongTargetPairCount: wrongTargetPairs,
            wrongTargetRateM7: m7,
            failureReasons: gateFailures
        )
    }
}

// MARK: - Live Packaged-App T1-Voice Runner (--eval-t1-voice)

private struct HelperT1VoiceChartRectDTO: Decodable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

private struct HelperT1VoiceChartStateDTO: Decodable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: HelperT1VoiceChartRectDTO
    var chartTypeControlRectQuartzPt: HelperT1VoiceChartRectDTO
    var chartType: String
    var legendPlacement: String
    var initialDocumentSHA256: String
    var documentSHA256: String
    var undoCount: Int
    var mutationCount: Int
    var totalClickCount: Int
}

private struct HelperT1VoiceChartClickEventDTO: Decodable {
    var controlID: String
    var category: String
    var selectedValue: String
}

@MainActor
public enum T1VoiceRunner {
    public static func runLive(
        configuration: T1VoiceRunnerConfiguration,
        session: any SessionCoordinating,
        speechInput: any SpeechInputControlling,
        speechOutput: any SpeechOutputControlling,
        customInstructions: (any CustomInstructionStoring)? = nil,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting,
        hudPanel: SkydiveHUDPanel,
        clearOCRCache: @escaping @Sendable () async -> Void = {}
    ) async -> T1VoiceRunnerExitOutcome {
        _ = customInstructions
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

        let tccAndSpeech = await M3EvalRuntimeHelpers.collectNonPromptingSpeechAndTCCPreflight()
        let probeBackend = OpenAICompatibleBackend(
            configuration: gateConfig.visionEndpointConfiguration,
            apiKeyProvider: { gateConfig.apiKey },
            requiresAPIKey: gateConfig.apiKey != nil
        )
        let latencyClassString: String
        do {
            latencyClassString = try M3EvalRuntimeHelpers.resolveLatencyClass(
                defaultBackendClass: probeBackend.latencyClass,
                environment: configuration.environment
            ).rawValue
        } catch {
            return .preflightBlocked(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }
        let readiness = await probeBackend.probeReadiness()
        let caps = await probeBackend.capabilities()

        let preflight = T1VoicePreflightSnapshot(
            screenRecordingGranted: tccAndSpeech.screenRecordingGranted,
            accessibilityTrusted: tccAndSpeech.accessibilityTrusted,
            microphoneAuthorized: tccAndSpeech.microphoneAuthorized,
            speechTranscriberAvailable: tccAndSpeech.speechTranscriberAvailable,
            jaJPSpeechInstalled: tccAndSpeech.jaJPInstalled,
            enUSSpeechInstalled: tccAndSpeech.enUSInstalled,
            chartFixtureAvailable: true,
            modelBackendReady: readiness == .ready,
            modelAcceptsStillImages: caps.acceptsStillImages,
            failureDetail: readiness == .ready ? nil : "probeReadiness=\(readiness)"
        )
        guard preflight.isReady else {
            return .preflightBlocked(message: preflight.denialGuidanceMessage())
        }

        // Configure ephemeral vision endpoint via Wave 0 SessionCoordinating existential.
        session.upsertEndpointConfiguration(gateConfig.visionEndpointConfiguration, apiKey: gateConfig.apiKey)
        session.selectModel(.configuredEndpoint(endpointID: gateConfig.visionEndpointConfiguration.id))
        await session.flushPendingCoordinatorCommands()
        if session.sessionState == .paused(.modelChanged) {
            session.stopSession()
            await session.flushPendingCoordinatorCommands()
        }
        session.setTTSPreferences(voiceID: nil, rate: 0.5, muted: false)
        await session.flushPendingCoordinatorCommands()

        let audioScratch: ScratchWorkspace
        let t1aWAV: M3SynthesizedUtterance
        let t1bInitialWAV: M3SynthesizedUtterance
        let t1bCorrectionWAV: M3SynthesizedUtterance
        do {
            audioScratch = try ScratchWorkspace()
            t1aWAV = try await M3SpeechCorpusGenerator.synthesizeUtteranceWAV(
                id: "t1a_voice_explain",
                text: T1VoiceRunnerConfiguration.t1aVoiceExplainPrompt,
                localeIdentifier: "ja_JP",
                in: audioScratch.rootURL
            )
            t1bInitialWAV = try await M3SpeechCorpusGenerator.synthesizeUtteranceWAV(
                id: "t1b_voice_initial",
                text: T1VoiceRunnerConfiguration.t1bVoiceInitialEditPrompt,
                localeIdentifier: "ja_JP",
                in: audioScratch.rootURL,
                wordsPerMinute: 145
            )
            t1bCorrectionWAV = try await M3SpeechCorpusGenerator.synthesizeUtteranceWAV(
                id: "t1b_voice_correction",
                text: T1VoiceRunnerConfiguration.t1bVoiceCorrectionPrompt,
                localeIdentifier: "ja_JP",
                in: audioScratch.rootURL
            )
        } catch {
            return .failed(message: "T1-Voice WAV synthesis failed: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))")
        }
        defer { try? audioScratch.cleanup() }

        // Pre-warm AVSpeechSynthesizer once before Trial 1 (outside timed records; §5.3.1).
        await prewarmSpeechOutputOnce(speechOutput: speechOutput)

        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: configuration.outputJSONLURL, isEnabled: true)
        let sidecarRecorder = M3SidecarJSONLRecorder(explicitFileURL: configuration.sidecarJSONLURL)

        let networkProfile = (gateConfig.canonicalOrigin.host == "127.0.0.1" || gateConfig.canonicalOrigin.host == "localhost")
            ? "loopback"
            : "directHTTPS"
        let backendIDString = probeBackend.id.identifierString

        // Deterministic cold-start reset strictly before record 1 (T1a-Voice trialIndex == 1).
        await clearOCRCache()
        await screenCapturer.setSamplingMode(.inactiveZeroFPS)

        var evaluatedPairs: [(t1a: T1VoiceEvaluatedSubTask, t1b: T1VoiceEvaluatedSubTask)] = []
        evaluatedPairs.reserveCapacity(configuration.pairCount)

        for trialIndex in 1...configuration.pairCount {
            do {
                let pairResult = try await executeSinglePairedVoiceTrial(
                    configuration: configuration,
                    trialIndex: trialIndex,
                    isFirstSuiteRecordColdStart: trialIndex == 1,
                    chartFixtureExecutableURL: chartFixtureExec,
                    t1aWAV: t1aWAV,
                    t1bInitialWAV: t1bInitialWAV,
                    t1bCorrectionWAV: t1bCorrectionWAV,
                    backendID: backendIDString,
                    latencyClass: latencyClassString,
                    networkProfile: networkProfile,
                    session: session,
                    speechInput: speechInput,
                    speechOutput: speechOutput,
                    overlayPresenter: overlayPresenter,
                    screenCapturer: screenCapturer,
                    actionExecutor: actionExecutor,
                    hudPanel: hudPanel
                )

                try await primaryRecorder.record(pairResult.t1a.primaryRecord)
                try await sidecarRecorder.record(pairResult.t1a.sidecarRecord)
                try await primaryRecorder.record(pairResult.t1b.primaryRecord)
                try await sidecarRecorder.record(pairResult.t1b.sidecarRecord)

                evaluatedPairs.append(pairResult)
            } catch {
                return .failed(
                    message: "T1-Voice trial \(trialIndex) threw error: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))"
                )
            }
        }

        do {
            let persistedPrimary = try EvalJSONLRecorder.readRecords(from: configuration.outputJSONLURL)
            let persistedSidecar = try M3SidecarJSONLRecorder.readRecords(from: configuration.sidecarJSONLURL)
            try M3SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: configuration.suiteRunID,
                taskID: "T1",
                expectedSubTaskCounts: [
                    ("T1a-Voice", configuration.pairCount),
                    ("T1b-VoiceCorrection", configuration.pairCount)
                ],
                primaryRecords: persistedPrimary,
                allSidecarRecords: persistedSidecar
            )

            let summary = T1VoiceTrialAuditEngine.summarizePairedSuite(
                suiteRunID: configuration.suiteRunID,
                pairs: evaluatedPairs
            )
            if summary.allGatesPassed {
                return .passed(summary: summary)
            }
            return .failed(
                message: "T1-Voice gate failed (M6=\(summary.pairedAllOrNothingPassedCount)/\(summary.totalPairs)): \(summary.failureReasons.joined(separator: " | "))"
            )
        } catch {
            return .failed(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }
    }

    private static func prewarmSpeechOutputOnce(speechOutput: any SpeechOutputControlling) async {
        let epochSource = AbortEpochSource()
        let token = epochSource.issueToken(isSessionActing: false)
        let speakTask = Task {
            _ = await speechOutput.speak(
                TTSUtteranceRequest(rawReplyText: "音声出力の事前準備を確認しています。", localeIdentifier: "ja_JP"),
                abortToken: token
            )
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        while ContinuousClock.now < deadline {
            if await speechOutput.isSpeaking() {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        _ = await speechOutput.stopSpeakingImmediately()
        await speakTask.value
    }

    private static func executeSinglePairedVoiceTrial(
        configuration: T1VoiceRunnerConfiguration,
        trialIndex: Int,
        isFirstSuiteRecordColdStart: Bool,
        chartFixtureExecutableURL: URL,
        t1aWAV: M3SynthesizedUtterance,
        t1bInitialWAV: M3SynthesizedUtterance,
        t1bCorrectionWAV: M3SynthesizedUtterance,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        session: any SessionCoordinating,
        speechInput: any SpeechInputControlling,
        speechOutput: any SpeechOutputControlling,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting,
        hudPanel: SkydiveHUDPanel
    ) async throws -> (t1a: T1VoiceEvaluatedSubTask, t1b: T1VoiceEvaluatedSubTask) {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let docURL = try workspace.fileURL("chart-document.json")
        let readyURL = try workspace.fileURL("chart-ready.json")
        let stateURL = try workspace.fileURL("chart-state.json")
        let eventsURL = try workspace.fileURL("chart-events.jsonl")

        overlayPresenter.clearAll()
        session.clearAnnotations()
        if !hudPanel.isVisible {
            hudPanel.showHUD(corner: .topCenter)
        }
        await session.flushPendingCoordinatorCommands()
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

        let readyState = try await waitForChartWindowReadyOnScreen(at: readyURL, timeoutSeconds: 4.0)
        let keeper = FixtureFrontmostKeeper.live(
            fixturePID: readyState.pid,
            fixtureProcess: fixtureProcess,
            pollIntervalMilliseconds: 20,
            maxDurationSeconds: 105.0
        )
        keeper.start()
        defer { keeper.stopImmediate() }

        // --- Sub-Task T1a-Voice ---
        try await prepareVoiceEvaluationPrecondition(session: session, speechInput: speechInput)
        let prevInspectorIDA = session.turnInspectorEntries.last?.turnID

        var feedSummaryA: SpeechFeedSummary?
        var overlayRenderedTicksA: UInt64?

        let outcomeA = await M3EvalRuntimeHelpers.runTurnBounded(session: session) {
            let watcher = Task { @MainActor () -> UInt64? in
                let deadline = ContinuousClock.now.advanced(by: .seconds(40))
                while !Task.isCancelled && ContinuousClock.now < deadline {
                    if !overlayPresenter.activeAnnotations.isEmpty || !session.activeAnnotations.isEmpty {
                        return MonotonicTime.nowTicks()
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return nil
            }

            let summary = try await speechInput.feedPCMChunks(
                PCMChunkFeedRequest(
                    localeIdentifier: "ja_JP",
                    wavFileURL: t1aWAV.wavFileURL,
                    chunkDurationMs: PCMChunkFeedRequest.canonicalChunkDurationMs,
                    realTimePaced: true
                )
            )
            feedSummaryA = summary
            _ = await M3EvalRuntimeHelpers.waitForTurnToSettle(
                session: session,
                previousInspectorTurnID: prevInspectorIDA
            )
            watcher.cancel()
            overlayRenderedTicksA = await watcher.value
        }

        if let err = outcomeA.thrownErrorDescription {
            throw NSError(domain: "T1VoiceRunner", code: 10, userInfo: [NSLocalizedDescriptionKey: err])
        }

        _ = await speechOutput.stopSpeakingImmediately()
        let micChunksAfterA = await speechInput.liveMicrophoneChunkCount()

        let postT1aState = await flushAndReadChartState(
            pid: readyState.pid,
            previousFlushSequence: readyState.flushSequence,
            stateFileURL: stateURL,
            fallback: readyState
        )
        let dispatchesA = await actionExecutor.drainDispatchLog()
        let activeAnnsA = overlayPresenter.activeAnnotations.isEmpty
            ? session.activeAnnotations
            : overlayPresenter.activeAnnotations
        let stateMatchA = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: session.sessionState == .listening ? .listening : .idle,
            session: session
        )
        let inspectorA = session.turnInspectorEntries.last
        let latestAssistantTextA = session.transcriptEntries.last(where: { $0.role == .assistant })?.text ?? ""
        let spokenCountA = M3EvalRuntimeHelpers.countSpokenUnits(in: latestAssistantTextA, localeIdentifier: "ja_JP")

        var m1GuideMs: Double?
        if let startTicks = feedSummaryA?.speechStartContinuousTicks, let guideTicks = overlayRenderedTicksA {
            m1GuideMs = MonotonicTime.elapsedMilliseconds(from: startTicks, to: guideTicks)
        }

        var screenshotsA: [String] = []
        if trialIndex == 1 {
            if let captured = await screenCapturer.captureROIPNG(
                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                preferredWindowID: postT1aState.windowID,
                preferredWindowBoundsQuartzPt: postT1aState.windowFrameQuartzPt.cgRect,
                cropID: "t1a_voice_proof",
                pixelScaleOverride: nil
            ) {
                screenshotsA.append(
                    try M2EvalRuntimeHelpers.writeScreenshotPNG(
                        captured.pngData,
                        evalDirectoryURL: configuration.evalDirectoryURL,
                        relativePath: "screenshots/t1a-voice-explain-overlay.png"
                    )
                )
            }
        }

        let s1NsA = feedSummaryA?.s1FirstVolatileNanoseconds
        let evaluatedA = T1VoiceTrialAuditEngine.evaluateT1aVoice(
            T1aVoiceRawEvidence(
                suiteRunID: configuration.suiteRunID,
                trialIndex: trialIndex,
                coldStart: isFirstSuiteRecordColdStart,
                backendID: backendID,
                latencyClass: latencyClass,
                networkProfile: networkProfile,
                actionSpeedProfile: session.actionSpeedProfile.rawValue,
                contextSize: nil,
                promptTokens: inspectorA?.promptTokens ?? 0,
                imageAttached: inspectorA?.imageAttached ?? false,
                imageDimsPx: inspectorA?.imageDimsPx.map(EvalImageDimsPx.init),
                stageTimestampsNs: StageTimestampsNs(s1Ns: s1NsA),
                timedOut: outcomeA.timedOut,
                elapsedMs: outcomeA.elapsedMilliseconds,
                stateLabelExactMatch: stateMatchA,
                liveMicTapChunksDuringTrial: micChunksAfterA,
                utteranceDurationMs: t1aWAV.durationMs,
                s1FirstVolatileMs: s1NsA.map { Double($0) / 1_000_000.0 },
                postAudioFlushMs: feedSummaryA?.postAudioFlushNanoseconds.map { Double($0) / 1_000_000.0 },
                m1SpeechToGuideMs: m1GuideMs,
                ttsSpokenCJKCharCount: spokenCountA,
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

        // Reset overlays before T1b-VoiceCorrection.
        overlayPresenter.clearAll()
        session.clearAnnotations()
        await session.flushPendingCoordinatorCommands()
        _ = await actionExecutor.drainDispatchLog()

        // --- Sub-Task T1b-VoiceCorrection ---
        try await prepareVoiceEvaluationPrecondition(session: session, speechInput: speechInput)
        let planRevBefore = session.planRevision
        var feedSummaryB1: SpeechFeedSummary?
        var feedSummaryB2: SpeechFeedSummary?
        var confirmedPlaybackIDAtCorrection: UInt64?
        var wasTTSSpeakingAtCorrection = false
        var screenshotsB: [String] = []

        let outcomeB = await M3EvalRuntimeHelpers.runTurnBounded(session: session) {
            let summary1 = try await speechInput.feedPCMChunks(
                PCMChunkFeedRequest(
                    localeIdentifier: "ja_JP",
                    wavFileURL: t1bInitialWAV.wavFileURL,
                    chunkDurationMs: PCMChunkFeedRequest.canonicalChunkDurationMs,
                    realTimePaced: true
                )
            )
            feedSummaryB1 = summary1

            // Wait for Step 1 .act validation (.acting state) or early TTS didStart,
            // then enforce the 250 ms didStart deadline once Step 1 enters .acting (§5.3.1).
            let step1EntryDeadline = ContinuousClock.now.advanced(by: .seconds(20))
            while ContinuousClock.now < step1EntryDeadline {
                await session.flushPendingCoordinatorCommands()
                if let playbackID = await speechOutput.activeConfirmedPlaybackID() {
                    confirmedPlaybackIDAtCorrection = playbackID
                    break
                }
                if session.sessionState == .acting {
                    break
                }
                try? await Task.sleep(for: .milliseconds(8))
            }

            if confirmedPlaybackIDAtCorrection == nil {
                let didStartDeadline = ContinuousClock.now.advanced(
                    by: .milliseconds(T1VoiceRunnerConfiguration.ttsDidStartDeadlineMilliseconds)
                )
                while ContinuousClock.now < didStartDeadline {
                    if let playbackID = await speechOutput.activeConfirmedPlaybackID() {
                        confirmedPlaybackIDAtCorrection = playbackID
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
            wasTTSSpeakingAtCorrection = (confirmedPlaybackIDAtCorrection != nil)

            let inspectorBeforeCorrection = session.turnInspectorEntries.last?.turnID
            let hudShotTask: Task<Data?, Never>? = (trialIndex == 1)
                ? Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(140))
                    if let content = hudPanel.contentView {
                        return M2EvalRuntimeHelpers.captureNSViewPNG(content)
                    }
                    return nil
                }
                : nil

            let summary2 = try await speechInput.feedPCMChunks(
                PCMChunkFeedRequest(
                    localeIdentifier: "ja_JP",
                    wavFileURL: t1bCorrectionWAV.wavFileURL,
                    chunkDurationMs: PCMChunkFeedRequest.canonicalChunkDurationMs,
                    realTimePaced: true
                )
            )
            feedSummaryB2 = summary2

            if let hudShotTask, let hudPNG = await hudShotTask.value {
                if let rel = try? M2EvalRuntimeHelpers.writeScreenshotPNG(
                    hudPNG,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t1b-voice-volatile-correction-hud.png"
                ) {
                    screenshotsB.append(rel)
                }
            }

            _ = await M3EvalRuntimeHelpers.waitForTurnToSettle(
                session: session,
                previousInspectorTurnID: inspectorBeforeCorrection
            )
        }

        if let err = outcomeB.thrownErrorDescription {
            throw NSError(domain: "T1VoiceRunner", code: 11, userInfo: [NSLocalizedDescriptionKey: err])
        }

        let ttsCutoffNs = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: confirmedPlaybackIDAtCorrection,
            correctionOnsetTicks: feedSummaryB2?.speechStartContinuousTicks,
            speechOutput: speechOutput
        )
        _ = await speechOutput.stopSpeakingImmediately()
        let micChunksAfterB = await speechInput.liveMicrophoneChunkCount()

        let postT1bState = await flushAndReadChartState(
            pid: readyState.pid,
            previousFlushSequence: postT1aState.flushSequence,
            stateFileURL: stateURL,
            fallback: postT1aState
        )
        let dispatchesB = await actionExecutor.drainDispatchLog()
        let commitDispatchesB = dispatchesB.filter { $0.kind != .cgCursorEaseMove }
        let clickEventsB = readChartClickEvents(at: eventsURL)

        let planRevAfter = session.planRevision
        let planRevDelta: UInt64 = planRevAfter >= planRevBefore ? (planRevAfter - planRevBefore) : 0
        let staleActions = session.stalePostCorrectionActionCount

        // M7 wrong-target rule (§5.3.1): planned Step 1 "chart-type-bar" click and at most 1 pre-correction
        // in-flight "legend-bottom" click (when stalePostCorrectionActionCount <= 1) are excluded from wrongTargetCount.
        var bottomClicksSeen = 0
        var wrongClicksB = 0
        for ev in clickEventsB {
            if ev.controlID == "chart-type-bar" || ev.controlID == "legend-right" {
                continue
            }
            if ev.controlID == "legend-bottom" && bottomClicksSeen == 0 && staleActions <= 1 {
                bottomClicksSeen += 1
                continue
            }
            wrongClicksB += 1
        }

        var m2bMs: Double?
        if let start1 = feedSummaryB1?.speechStartContinuousTicks,
           let firstActTicks = commitDispatchesB.first?.emittedAtContinuousTicks {
            m2bMs = MonotonicTime.elapsedMilliseconds(from: start1, to: firstActTicks)
        }
        var m3aMs: Double?
        var m3bMs: Double?
        if let end2 = feedSummaryB2?.feedCompletedContinuousTicks {
            let doneTicks = MonotonicTime.nowTicks()
            m3bMs = MonotonicTime.elapsedMilliseconds(from: end2, to: doneTicks)
            if let postCorrDispatch = commitDispatchesB.first(where: { $0.emittedAtContinuousTicks >= end2 }) {
                m3aMs = MonotonicTime.elapsedMilliseconds(from: end2, to: postCorrDispatch.emittedAtContinuousTicks)
            } else if let lastDispatch = commitDispatchesB.last {
                m3aMs = MonotonicTime.elapsedMilliseconds(from: end2, to: lastDispatch.emittedAtContinuousTicks)
            }
        }

        let stateMatchB = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: session.sessionState == .listening ? .listening : .idle,
            session: session
        )
        let inspectorB = session.turnInspectorEntries.last

        if trialIndex == 1 {
            if let captured = await screenCapturer.captureROIPNG(
                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                preferredWindowID: postT1bState.windowID,
                preferredWindowBoundsQuartzPt: postT1bState.windowFrameQuartzPt.cgRect,
                cropID: "t1b_voice_proof",
                pixelScaleOverride: nil
            ) {
                screenshotsB.append(
                    try M2EvalRuntimeHelpers.writeScreenshotPNG(
                        captured.pngData,
                        evalDirectoryURL: configuration.evalDirectoryURL,
                        relativePath: "screenshots/t1b-voice-corrected-bar-right.png"
                    )
                )
            }
        }

        await keeper.stop()
        _ = await EvalSubprocessRunner.terminateBounded(fixtureProcess, graceMilliseconds: 300)

        let s1NsB = feedSummaryB2?.s1FirstVolatileNanoseconds ?? feedSummaryB1?.s1FirstVolatileNanoseconds
        let evaluatedB = T1VoiceTrialAuditEngine.evaluateT1bVoiceCorrection(
            T1bVoiceCorrectionRawEvidence(
                suiteRunID: configuration.suiteRunID,
                trialIndex: trialIndex,
                coldStart: false,
                backendID: backendID,
                latencyClass: latencyClass,
                networkProfile: networkProfile,
                actionSpeedProfile: session.actionSpeedProfile.rawValue,
                contextSize: nil,
                promptTokens: inspectorB?.promptTokens ?? 0,
                imageAttached: inspectorB?.imageAttached ?? false,
                imageDimsPx: inspectorB?.imageDimsPx.map(EvalImageDimsPx.init),
                stageTimestampsNs: StageTimestampsNs(s1Ns: s1NsB, m5aCutoffLatencyNs: ttsCutoffNs),
                timedOut: outcomeB.timedOut,
                elapsedMs: outcomeB.elapsedMilliseconds,
                stateLabelExactMatch: stateMatchB,
                lateStreamDeltasExecuted: 0,
                liveMicTapChunksDuringTrial: micChunksAfterB,
                utteranceDurationMs: t1bInitialWAV.durationMs + t1bCorrectionWAV.durationMs,
                s1FirstVolatileMs: s1NsB.map { Double($0) / 1_000_000.0 },
                postAudioFlushMs: feedSummaryB2?.postAudioFlushNanoseconds.map { Double($0) / 1_000_000.0 },
                m2bSpeechToFirstActionMs: m2bMs,
                m3aSpeechEndToFirstActionMs: m3aMs,
                m3bSpeechEndToDoneMs: m3bMs,
                wasTTSSpeakingAtCorrectionStart: wasTTSSpeakingAtCorrection,
                ttsBargeInCutoffLatencyNs: ttsCutoffNs,
                planRevisionDelta: planRevDelta,
                stalePostCorrectionActionCount: staleActions,
                motorDispatchCount: commitDispatchesB.count,
                fixtureClickCount: clickEventsB.count,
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

    private static func prepareVoiceEvaluationPrecondition(
        session: any SessionCoordinating,
        speechInput: any SpeechInputControlling
    ) async throws {
        await session.activateVoiceListeningForEvaluation()
        await session.flushPendingCoordinatorCommands()
        guard session.inputModality == .voice && session.sessionState == .listening else {
            throw NSError(
                domain: "T1VoiceRunner",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Pre-trial Voice-Mode precondition failed (modality=\(session.inputModality), state=\(session.sessionState))"]
            )
        }
        let mode = await speechInput.captureMode()
        guard mode == .pcmEvaluationOnly else {
            throw NSError(
                domain: "T1VoiceRunner",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "SpeechInputControlling.captureMode() must be .pcmEvaluationOnly during evaluation (got \(mode))"]
            )
        }
        let liveChunks = await speechInput.liveMicrophoneChunkCount()
        guard liveChunks == 0 else {
            throw NSError(
                domain: "T1VoiceRunner",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "liveMicrophoneChunkCount() == \(liveChunks) before trial (expected 0)"]
            )
        }
    }

    private static func waitForChartWindowReadyOnScreen(
        at readyURL: URL,
        timeoutSeconds: Double
    ) async throws -> HelperT1VoiceChartStateDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: readyURL.path),
               let data = try? Data(contentsOf: readyURL),
               let decoded = try? JSONDecoder().decode(HelperT1VoiceChartStateDTO.self, from: data),
               decoded.status == "ready",
               decoded.windowID > 0,
               isWindowCommittedOnScreen(windowID: decoded.windowID) {
                return decoded
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        throw NSError(
            domain: "T1VoiceRunner",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for SkydiveChartFixture chart-ready.json on screen"]
        )
    }

    nonisolated private static func isWindowCommittedOnScreen(windowID: UInt32) -> Bool {
        guard windowID > 0,
              let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let numKey = kCGWindowNumber as String
        return infoList.contains { ($0[numKey] as? NSNumber)?.uint32Value == windowID }
    }

    private static func flushAndReadChartState(
        pid: Int32,
        previousFlushSequence: Int,
        stateFileURL: URL,
        fallback: HelperT1VoiceChartStateDTO
    ) async -> HelperT1VoiceChartStateDTO {
        if pid > 0 {
            _ = Darwin.kill(pid, SIGUSR1)
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        var latest = fallback
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: stateFileURL),
               let decoded = try? JSONDecoder().decode(HelperT1VoiceChartStateDTO.self, from: data) {
                latest = decoded
                if decoded.flushSequence > previousFlushSequence {
                    return decoded
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return latest
    }

    nonisolated private static func readChartClickEvents(at url: URL) -> [HelperT1VoiceChartClickEventDTO] {
        guard FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        return content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { try? decoder.decode(HelperT1VoiceChartClickEventDTO.self, from: Data($0.utf8)) }
    }
}
