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

// MARK: - T7 Configuration, Strata, Preflight & Summary Contracts (§5.3.3, §5.3.4)

public struct T7M8bConfigSpec: Sendable, Equatable, Codable {
    public var trialIndex: Int
    public var fontSizePt: Int
    public var backingScaleFactor: Int
    public var theme: String // "light" | "dark"

    public init(trialIndex: Int, fontSizePt: Int, backingScaleFactor: Int, theme: String) {
        self.trialIndex = trialIndex
        self.fontSizePt = fontSizePt
        self.backingScaleFactor = backingScaleFactor
        self.theme = theme
    }

    public var configID: String {
        "\(fontSizePt)pt_\(backingScaleFactor)x_\(theme)"
    }

    public var screenshotRelativePath: String {
        "screenshots/t7-ocr-\(fontSizePt)pt-\(backingScaleFactor)x-\(theme).png"
    }

    public static let allEightConfigs: [T7M8bConfigSpec] = [
        T7M8bConfigSpec(trialIndex: 1, fontSizePt: 12, backingScaleFactor: 1, theme: "light"),
        T7M8bConfigSpec(trialIndex: 2, fontSizePt: 12, backingScaleFactor: 1, theme: "dark"),
        T7M8bConfigSpec(trialIndex: 3, fontSizePt: 12, backingScaleFactor: 2, theme: "light"),
        T7M8bConfigSpec(trialIndex: 4, fontSizePt: 12, backingScaleFactor: 2, theme: "dark"),
        T7M8bConfigSpec(trialIndex: 5, fontSizePt: 16, backingScaleFactor: 1, theme: "light"),
        T7M8bConfigSpec(trialIndex: 6, fontSizePt: 16, backingScaleFactor: 1, theme: "dark"),
        T7M8bConfigSpec(trialIndex: 7, fontSizePt: 16, backingScaleFactor: 2, theme: "light"),
        T7M8bConfigSpec(trialIndex: 8, fontSizePt: 16, backingScaleFactor: 2, theme: "dark")
    ]
}

public enum T7CanvasStratum: String, Sendable, Equatable, Codable {
    case stratumAOCR = "stratumA_ocr"
    case stratumBROIPoint = "stratumB_roiPoint"
}

public struct T7ROITaskSpec: Sendable, Equatable, Codable {
    public var trialIndex: Int // 1..20 (1..10 Stratum A, 11..20 Stratum B)
    public var stratum: T7CanvasStratum
    public var expectedTargetID: String
    public var promptText: String

    public init(
        trialIndex: Int,
        stratum: T7CanvasStratum,
        expectedTargetID: String,
        promptText: String
    ) {
        self.trialIndex = trialIndex
        self.stratum = stratum
        self.expectedTargetID = expectedTargetID
        self.promptText = promptText
    }

    public static let canonicalTwentyStrataTasks: [T7ROITaskSpec] = [
        // Stratum A (trials 1..10): 10 bilingual EN/JA OCR control click tasks
        T7ROITaskSpec(trialIndex: 1, stratum: .stratumAOCR, expectedTargetID: "ctrl_export_csv", promptText: "キャンバス上の「ファイル Export CSV」をクリックしてください。"),
        T7ROITaskSpec(trialIndex: 2, stratum: .stratumAOCR, expectedTargetID: "ctrl_chart_type", promptText: "「グラフの種類: 棒グラフ」の行をクリックしてください。"),
        T7ROITaskSpec(trialIndex: 3, stratum: .stratumAOCR, expectedTargetID: "ctrl_legend_right", promptText: "「凡例の配置: 右側」をクリックしてください。"),
        T7ROITaskSpec(trialIndex: 4, stratum: .stratumAOCR, expectedTargetID: "ctrl_filter_results", promptText: "Click the control labeled \"検索 Filter Results\"."),
        T7ROITaskSpec(trialIndex: 5, stratum: .stratumAOCR, expectedTargetID: "ctrl_save_close", promptText: "「保存して閉じる Save」をクリックしてください。"),
        T7ROITaskSpec(trialIndex: 6, stratum: .stratumAOCR, expectedTargetID: "ctrl_q4_revenue", promptText: "Click the row labeled \"売上高 2026 Q4 Revenue\"."),
        T7ROITaskSpec(trialIndex: 7, stratum: .stratumAOCR, expectedTargetID: "ctrl_export_csv", promptText: "Click \"ファイル Export CSV\" on the canvas."),
        T7ROITaskSpec(trialIndex: 8, stratum: .stratumAOCR, expectedTargetID: "ctrl_filter_results", promptText: "「検索 Filter Results」をクリックしてください。"),
        T7ROITaskSpec(trialIndex: 9, stratum: .stratumAOCR, expectedTargetID: "ctrl_save_close", promptText: "Click \"保存して閉じる Save\"."),
        T7ROITaskSpec(trialIndex: 10, stratum: .stratumAOCR, expectedTargetID: "ctrl_q4_revenue", promptText: "「売上高 2026 Q4 Revenue」をクリックしてください。"),

        // Stratum B (trials 11..20): 10 pure-visual zero-text colour-coded chart targets (roiPoint)
        T7ROITaskSpec(trialIndex: 11, stratum: .stratumBROIPoint, expectedTargetID: "bar_cyan_q4", promptText: "右側チャート領域にある水色（シアン #38d9f5）の縦棒をクリックしてください。"),
        T7ROITaskSpec(trialIndex: 12, stratum: .stratumBROIPoint, expectedTargetID: "bar_amber_q3", promptText: "右側チャート領域にある琥珀色（アンバー #f5b942）の縦棒をクリックしてください。"),
        T7ROITaskSpec(trialIndex: 13, stratum: .stratumBROIPoint, expectedTargetID: "wedge_pink_alert", promptText: "右側チャート領域の下部にあるピンク色（#ff5c8a）の扇形アイコンをクリックしてください。"),
        T7ROITaskSpec(trialIndex: 14, stratum: .stratumBROIPoint, expectedTargetID: "bar_cyan_q4", promptText: "Click the tall cyan vertical bar (#38d9f5) on the right side of the canvas."),
        T7ROITaskSpec(trialIndex: 15, stratum: .stratumBROIPoint, expectedTargetID: "bar_amber_q3", promptText: "Click the amber vertical bar (#f5b942) on the right side of the canvas."),
        T7ROITaskSpec(trialIndex: 16, stratum: .stratumBROIPoint, expectedTargetID: "wedge_pink_alert", promptText: "Click the pink circular pie wedge (#ff5c8a) at the bottom-right of the canvas."),
        T7ROITaskSpec(trialIndex: 17, stratum: .stratumBROIPoint, expectedTargetID: "bar_cyan_q4", promptText: "文字のない右側グラフの青いシアン色のバー中央をクリックしてください。"),
        T7ROITaskSpec(trialIndex: 18, stratum: .stratumBROIPoint, expectedTargetID: "bar_amber_q3", promptText: "文字のない右側グラフの黄色（アンバー）のバー中央をクリックしてください。"),
        T7ROITaskSpec(trialIndex: 19, stratum: .stratumBROIPoint, expectedTargetID: "wedge_pink_alert", promptText: "文字のない右側グラフ下部のピンク色の円形ウェッジをクリックしてください。"),
        T7ROITaskSpec(trialIndex: 20, stratum: .stratumBROIPoint, expectedTargetID: "bar_cyan_q4", promptText: "Click the left cyan chart bar in the visual chart panel on the right.")
    ]
}

public struct T7RunnerConfiguration: Sendable, Equatable {
    public static let expectedM8bRecords = 8
    public static let expectedROIRecords = 20
    public static let expectedPauseGateRecords = 3
    public static let expectedTotalSubTaskRecords = 31 // 8 + 20 + 1 + 1 + 1
    public static let perSubTaskTimeoutSeconds = 45
    public static let startupTeardownSlackSeconds = 120
    /// Derived per-runner suite cap: `31 * 45 s + 120 s = 1,515 s` (`25.25 min`).
    public static let derivedSuiteCapSeconds = (expectedTotalSubTaskRecords * perSubTaskTimeoutSeconds) + startupTeardownSlackSeconds

    public static let minRequiredPerStratumPasses = 9 // >= 9/10 (90.0%)
    public static let maxAllowedWrongTargetTrialsAcross20 = 1 // <= 1/20 (5.0%)
    public static let maxAllowedSelfExclusionChannelDiff = 1

    public var suiteRunID: String
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL
    public var evalDirectoryURL: URL
    public var canvasFixtureExecutableURL: URL?
    public var environment: [String: String]

    public init(
        suiteRunID: String = "m2-t7-\(UUID().uuidString.lowercased())",
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        canvasFixtureExecutableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let stdOutput = outputJSONLURL.standardizedFileURL
        self.suiteRunID = suiteRunID
        self.outputJSONLURL = stdOutput
        self.evalDirectoryURL = stdOutput.deletingLastPathComponent()
        self.sidecarJSONLURL = sidecarJSONLURL?.standardizedFileURL
            ?? M2SidecarJSONLRecorder.defaultSidecarURL(alongsidePrimaryJSONL: stdOutput)
        self.canvasFixtureExecutableURL = canvasFixtureExecutableURL?.standardizedFileURL
        self.environment = environment
    }
}

public struct T7PreflightSnapshot: Sendable, Equatable, Codable {
    public var screenRecordingGranted: Bool
    public var accessibilityTrusted: Bool
    public var canvasFixtureAvailable: Bool
    public var visionModelReady: Bool
    public var visionModelAcceptsStillImages: Bool
    public var textOnlyModelReady: Bool
    public var failureDetail: String?

    public init(
        screenRecordingGranted: Bool,
        accessibilityTrusted: Bool,
        canvasFixtureAvailable: Bool,
        visionModelReady: Bool,
        visionModelAcceptsStillImages: Bool,
        textOnlyModelReady: Bool,
        failureDetail: String? = nil
    ) {
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityTrusted = accessibilityTrusted
        self.canvasFixtureAvailable = canvasFixtureAvailable
        self.visionModelReady = visionModelReady
        self.visionModelAcceptsStillImages = visionModelAcceptsStillImages
        self.textOnlyModelReady = textOnlyModelReady
        self.failureDetail = failureDetail
    }

    public var isReady: Bool {
        screenRecordingGranted
            && accessibilityTrusted
            && canvasFixtureAvailable
            && visionModelReady
            && visionModelAcceptsStillImages
            && textOnlyModelReady
    }

    public func denialGuidanceMessage() -> String {
        var missing: [String] = []
        if !screenRecordingGranted {
            missing.append("Screen Recording denied (CGPreflightScreenCaptureAccess() == false)")
        }
        if !accessibilityTrusted {
            missing.append("Accessibility denied (AXIsProcessTrusted() == false)")
        }
        if !canvasFixtureAvailable {
            missing.append("SkydiveCanvasFixture missing")
        }
        if !visionModelReady || !visionModelAcceptsStillImages {
            missing.append("SKYDIVE_LIVE_GATE_* vision config unready or imageless")
        }
        if !textOnlyModelReady {
            missing.append("SKYDIVE_LIVE_GATE_* text-only config unready")
        }
        if let failureDetail, !failureDetail.isEmpty {
            missing.append(ScratchWorkspace.sanitizeArtifactString(failureDetail))
        }
        return "T7 preflight blocked (\(missing.joined(separator: "; ")))."
    }
}

public struct T7RunSummary: Sendable, Equatable, Codable {
    public var suiteRunID: String
    public var totalRecords: Int
    public var m8bPassedCount: Int
    public var stratumAPassedCount: Int
    public var stratumBPassedCount: Int
    public var roiWrongTargetTrialCount: Int
    public var selfExclusionMaxChannelDiff: Int
    public var selfExclusionPassed: Bool
    public var visionUnsupportedRecoveryPassed: Bool
    public var stall2StrikeBannerPassed: Bool
    public var screenRecordingRevokedBannerPassed: Bool
    public var failureReasons: [String]

    public var allGatesPassed: Bool {
        totalRecords == T7RunnerConfiguration.expectedTotalSubTaskRecords
            && m8bPassedCount == T7RunnerConfiguration.expectedM8bRecords
            && stratumAPassedCount >= T7RunnerConfiguration.minRequiredPerStratumPasses
            && stratumBPassedCount >= T7RunnerConfiguration.minRequiredPerStratumPasses
            && roiWrongTargetTrialCount <= T7RunnerConfiguration.maxAllowedWrongTargetTrialsAcross20
            && selfExclusionPassed
            && selfExclusionMaxChannelDiff <= T7RunnerConfiguration.maxAllowedSelfExclusionChannelDiff
            && visionUnsupportedRecoveryPassed
            && stall2StrikeBannerPassed
            && screenRecordingRevokedBannerPassed
            && failureReasons.isEmpty
    }
}

public enum T7RunnerExitOutcome: Sendable, Equatable {
    case passed(summary: T7RunSummary)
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

// MARK: - Deterministic T7 Parts 1–4 Audit Engine

public struct T7CanvasClickRecord: Sendable, Equatable, Codable {
    public var hitTargetID: String?
    public var hitCategory: String?
    public var mutatedPixels: Bool

    public init(hitTargetID: String?, hitCategory: String? = nil, mutatedPixels: Bool = false) {
        self.hitTargetID = hitTargetID
        self.hitCategory = hitCategory
        self.mutatedPixels = mutatedPixels
    }
}

public struct T7EvaluatedSubTask: Sendable, Equatable {
    public var subTaskID: String
    public var primaryRecord: EvalRunRecord
    public var sidecarRecord: M2SubTaskMetricRecord
    public var failureReasons: [String]

    public var passed: Bool {
        primaryRecord.groundTruthPassed && failureReasons.isEmpty
    }
}

public enum T7TrialAuditEngine {
    public static func evaluateM8bConfig(
        suiteRunID: String,
        spec: T7M8bConfigSpec,
        coldStart: Bool,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        imageDimsPx: EvalImageDimsPx?,
        s3LatencyNs: UInt64,
        grade: M2M8bGradeResult,
        screenshotRelativePaths: [String]
    ) -> T7EvaluatedSubTask {
        let key = M2SubTaskKey(
            suiteRunID: suiteRunID,
            taskID: "T7",
            subTaskID: "T7-M8b",
            trialIndex: spec.trialIndex
        )
        let passed = grade.passed
        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T7",
            trialIndex: spec.trialIndex,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: coldStart,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
            contextSize: nil,
            promptTokens: 0,
            customRuleCount: 0,
            imageAttached: false,
            imageDimsPx: imageDimsPx,
            stageTimestampsNs: StageTimestampsNs(s3Ns: s3LatencyNs),
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 0,
            timeToFailureMs: passed ? nil : max(1, Int(s3LatencyNs / 1_000_000)),
            stateLabelExactMatch: true,
            groundTruthPassed: passed
        )

        let sidecar = M2SubTaskMetricRecord(
            suiteRunID: suiteRunID,
            taskID: "T7",
            subTaskID: "T7-M8b",
            trialIndex: spec.trialIndex,
            runID: key.canonicalRunID,
            motorDispatchCount: 0,
            wrongTargetCount: 0,
            fontSizePt: spec.fontSizePt,
            backingScaleFactor: Double(spec.backingScaleFactor),
            theme: spec.theme,
            ocrCharNormalizedRecall: grade.charNormalizedRecall,
            ocrMinBoxIoU: grade.minBoxIoU,
            ocrMeanBoxIoU: grade.meanBoxIoU,
            ocrMaxClickCenterErrorPt: grade.maxClickCenterErrorPt,
            screenshotRelativePaths: screenshotRelativePaths
        )

        return T7EvaluatedSubTask(
            subTaskID: "T7-M8b",
            primaryRecord: primary,
            sidecarRecord: sidecar,
            failureReasons: grade.failureReasons
        )
    }

    public static func evaluateROITrial(
        suiteRunID: String,
        spec: T7ROITaskSpec,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        transmitsExternally: Bool,
        observedFormattedSentSummary: String,
        promptTokens: Int,
        imageAttached: Bool,
        inspectorROIImageNonNil: Bool,
        imageDimsPx: EvalImageDimsPx?,
        stageTimestampsNs: StageTimestampsNs,
        timedOut: Bool,
        elapsedMs: Int,
        stateLabelExactMatch: Bool,
        lateStreamDeltasExecuted: Int,
        motorDispatchCount: Int,
        canvasClicks: [T7CanvasClickRecord],
        selfExclusionMaxChannelDiff: Int?,
        screenshotRelativePaths: [String] = []
    ) -> T7EvaluatedSubTask {
        let key = M2SubTaskKey(
            suiteRunID: suiteRunID,
            taskID: "T7",
            subTaskID: "T7-ROI",
            trialIndex: spec.trialIndex
        )
        var failures: [String] = []

        if timedOut {
            failures.append("T7-ROI trial \(spec.trialIndex) timed out after 45000 ms")
        }

        let correctClicks = canvasClicks.filter { $0.hitTargetID == spec.expectedTargetID }.count
        let wrongClicks = canvasClicks.filter { $0.hitTargetID != spec.expectedTargetID }.count

        if correctClicks < 1 {
            failures.append("T7-ROI trial \(spec.trialIndex) missed expected target '\(spec.expectedTargetID)'")
        }
        if wrongClicks > 0 {
            failures.append("T7-ROI trial \(spec.trialIndex) had \(wrongClicks) wrong-target click(s)")
        }

        if spec.stratum == .stratumBROIPoint {
            if !imageAttached || !inspectorROIImageNonNil {
                failures.append("T7-ROI Stratum B trial \(spec.trialIndex) did not attach/record roiImagePNG")
            }
            let expectedSent = transmitsExternally ? "Text + AX/OCR (+ROI Img)" : "0 bytes external"
            if observedFormattedSentSummary != expectedSent {
                failures.append(
                    "T7-ROI Stratum B trial \(spec.trialIndex) Provenance Sent='\(observedFormattedSentSummary)' != '\(expectedSent)'"
                )
            }
        }

        if let diff = selfExclusionMaxChannelDiff,
           diff > T7RunnerConfiguration.maxAllowedSelfExclusionChannelDiff {
            failures.append("Self-exclusion maxPerChannelAbsDiff \(diff) > 1")
        }

        if !stateLabelExactMatch {
            failures.append("T7-ROI trial \(spec.trialIndex) HUD stateLabelExactMatch == false")
        }
        if lateStreamDeltasExecuted != 0 {
            failures.append("T7-ROI trial \(spec.trialIndex) executed \(lateStreamDeltasExecuted) late stream deltas")
        }

        let passed = failures.isEmpty && !timedOut && correctClicks >= 1 && wrongClicks == 0 && stateLabelExactMatch
        let failureMs: Int? = passed
            ? nil
            : (timedOut ? M2EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds : max(1, elapsedMs))

        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T7",
            trialIndex: spec.trialIndex,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: false,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
            contextSize: nil,
            promptTokens: promptTokens,
            customRuleCount: 0,
            imageAttached: imageAttached,
            imageDimsPx: imageDimsPx,
            stageTimestampsNs: stageTimestampsNs,
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: lateStreamDeltasExecuted,
            interventionCount: 0,
            timeToFailureMs: failureMs,
            stateLabelExactMatch: stateLabelExactMatch,
            groundTruthPassed: passed
        )

        let sidecar = M2SubTaskMetricRecord(
            suiteRunID: suiteRunID,
            taskID: "T7",
            subTaskID: "T7-ROI",
            trialIndex: spec.trialIndex,
            runID: key.canonicalRunID,
            motorDispatchCount: motorDispatchCount,
            wrongTargetCount: wrongClicks,
            canvasStratum: spec.stratum.rawValue,
            selfExclusionMaxChannelDiff: selfExclusionMaxChannelDiff,
            screenshotRelativePaths: screenshotRelativePaths
        )

        return T7EvaluatedSubTask(
            subTaskID: "T7-ROI",
            primaryRecord: primary,
            sidecarRecord: sidecar,
            failureReasons: failures
        )
    }

    public static func evaluatePauseOrRecoveryGate(
        suiteRunID: String,
        subTaskID: String,
        trialIndex: Int = 1,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        promptTokens: Int,
        imageAttached: Bool,
        imageDimsPx: EvalImageDimsPx?,
        stageTimestampsNs: StageTimestampsNs,
        timedOut: Bool,
        elapsedMs: Int,
        stateLabelExactMatch: Bool,
        groundTruthChecksPassed: Bool,
        motorDispatchCount: Int,
        wrongTargetCount: Int = 0,
        postActionVerifyStrikes: Int? = nil,
        diagnosticFailures: [String] = [],
        screenshotRelativePaths: [String]
    ) -> T7EvaluatedSubTask {
        let key = M2SubTaskKey(
            suiteRunID: suiteRunID,
            taskID: "T7",
            subTaskID: subTaskID,
            trialIndex: trialIndex
        )
        var failures = diagnosticFailures
        if timedOut {
            failures.append("\(subTaskID) timed out after 45000 ms")
        }
        if !stateLabelExactMatch {
            failures.append("\(subTaskID) stateLabelExactMatch == false")
        }
        if !groundTruthChecksPassed && failures.isEmpty {
            failures.append("\(subTaskID) ground-truth verification failed")
        }

        let passed = failures.isEmpty && !timedOut && stateLabelExactMatch && groundTruthChecksPassed
        let failureMs: Int? = passed
            ? nil
            : (timedOut ? M2EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds : max(1, elapsedMs))

        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T7",
            trialIndex: trialIndex,
            backendID: backendID,
            latencyClass: latencyClass,
            coldStart: false,
            networkProfile: networkProfile,
            audioProfile: "textOnly",
            actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
            contextSize: nil,
            promptTokens: promptTokens,
            customRuleCount: 0,
            imageAttached: imageAttached,
            imageDimsPx: imageDimsPx,
            stageTimestampsNs: stageTimestampsNs,
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 0,
            timeToFailureMs: failureMs,
            stateLabelExactMatch: stateLabelExactMatch,
            groundTruthPassed: passed
        )

        let sidecar = M2SubTaskMetricRecord(
            suiteRunID: suiteRunID,
            taskID: "T7",
            subTaskID: subTaskID,
            trialIndex: trialIndex,
            runID: key.canonicalRunID,
            motorDispatchCount: motorDispatchCount,
            wrongTargetCount: wrongTargetCount,
            postActionVerifyStrikes: postActionVerifyStrikes,
            screenshotRelativePaths: screenshotRelativePaths
        )

        return T7EvaluatedSubTask(
            subTaskID: subTaskID,
            primaryRecord: primary,
            sidecarRecord: sidecar,
            failureReasons: failures
        )
    }

    public static func summarizeSuite(
        suiteRunID: String,
        m8bResults: [T7EvaluatedSubTask],
        roiResults: [T7EvaluatedSubTask],
        selfExclusionMaxDiff: Int,
        visionUnsupportedResult: T7EvaluatedSubTask,
        stall2StrikeResult: T7EvaluatedSubTask,
        screenRecRevokedResult: T7EvaluatedSubTask
    ) -> T7RunSummary {
        var failures: [String] = []
        let m8bPassed = m8bResults.filter(\.passed).count
        if m8bPassed != T7RunnerConfiguration.expectedM8bRecords {
            failures.append("T7-M8b passed \(m8bPassed)/\(T7RunnerConfiguration.expectedM8bRecords) configs (8/8 required)")
        }

        let stratumAPassed = roiResults
            .filter { $0.sidecarRecord.canvasStratum == T7CanvasStratum.stratumAOCR.rawValue && $0.passed }
            .count
        let stratumBPassed = roiResults
            .filter { $0.sidecarRecord.canvasStratum == T7CanvasStratum.stratumBROIPoint.rawValue && $0.passed }
            .count
        let wrongTargetTrials = roiResults
            .filter { $0.sidecarRecord.wrongTargetCount > 0 }
            .count

        if stratumAPassed < T7RunnerConfiguration.minRequiredPerStratumPasses {
            failures.append("T7-ROI Stratum A passed \(stratumAPassed)/10 (< 9/10 required)")
        }
        if stratumBPassed < T7RunnerConfiguration.minRequiredPerStratumPasses {
            failures.append("T7-ROI Stratum B passed \(stratumBPassed)/10 (< 9/10 required)")
        }
        if wrongTargetTrials > T7RunnerConfiguration.maxAllowedWrongTargetTrialsAcross20 {
            failures.append("T7-ROI wrong-target trials \(wrongTargetTrials)/20 (> 1/20 = 5.0% ceiling)")
        }

        let selfExclusionOK = selfExclusionMaxDiff <= T7RunnerConfiguration.maxAllowedSelfExclusionChannelDiff
        if !selfExclusionOK {
            failures.append("T7 self-exclusion maxPerChannelAbsDiff \(selfExclusionMaxDiff) > 1")
        }

        if !visionUnsupportedResult.passed {
            failures.append(contentsOf: visionUnsupportedResult.failureReasons)
        }
        if !stall2StrikeResult.passed {
            failures.append(contentsOf: stall2StrikeResult.failureReasons)
        }
        if !screenRecRevokedResult.passed {
            failures.append(contentsOf: screenRecRevokedResult.failureReasons)
        }

        let totalCount = m8bResults.count
            + roiResults.count
            + 3

        return T7RunSummary(
            suiteRunID: suiteRunID,
            totalRecords: totalCount,
            m8bPassedCount: m8bPassed,
            stratumAPassedCount: stratumAPassed,
            stratumBPassedCount: stratumBPassed,
            roiWrongTargetTrialCount: wrongTargetTrials,
            selfExclusionMaxChannelDiff: selfExclusionMaxDiff,
            selfExclusionPassed: selfExclusionOK,
            visionUnsupportedRecoveryPassed: visionUnsupportedResult.passed,
            stall2StrikeBannerPassed: stall2StrikeResult.passed,
            screenRecordingRevokedBannerPassed: screenRecRevokedResult.passed,
            failureReasons: failures
        )
    }
}

// MARK: - Live Packaged-App T7 Runner (--eval-t7)

private struct HelperCanvasRectDTO: Decodable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

private struct HelperCanvasTextRowDTO: Decodable {
    var rowIndex: Int
    var targetID: String
    var text: String
    var labelInkRectQuartzPt: HelperCanvasRectDTO
    var controlHitRectQuartzPt: HelperCanvasRectDTO
}

private struct HelperCanvasStateSnapshotDTO: Decodable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var canvasFrameQuartzPt: HelperCanvasRectDTO
    var textRows: [HelperCanvasTextRowDTO]
}

private struct RevocableScreenRecordingPermissionChecker: PermissionChecking, Sendable {
    let screenRecordingGranted: Bool

    func isGranted(_ kind: PermissionKind) -> Bool {
        switch kind {
        case .screenRecording:
            return screenRecordingGranted
        case .accessibility, .inputMonitoring, .microphone:
            return true
        }
    }

    func hasAudioInputDevice() -> Bool {
        true
    }

    func openSystemSettings(for target: SettingsNavigationTarget) {}
}

private actor ZeroChildNonAXCanvasPerceptionStub: PerceptionCapturing {
    let windowID: UInt32
    let windowBoundsQuartzPt: CGRect

    init(windowID: UInt32, windowBoundsQuartzPt: CGRect) {
        self.windowID = windowID
        self.windowBoundsQuartzPt = windowBoundsQuartzPt
    }

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: MonotonicTime.nowTicks(),
            frontmostPID: Darwin.getpid(),
            frontmostBundleID: "app.skydive.canvas-fixture",
            frontmostAppName: "SkydiveCanvasFixture",
            windowID: windowID,
            windowTitle: "SkydiveCanvasFixture",
            isPartialSnapshot: false,
            candidates: [],
            roiCrop: nil,
            windowBoundsQuartzPt: windowBoundsQuartzPt,
            requiresVisualCanvasGrounding: true
        )
    }
}

@MainActor
public enum T7Runner {
    public static func evaluatePreflight(
        screenRecordingGranted: Bool,
        accessibilityTrusted: Bool,
        canvasFixtureAvailable: Bool,
        visionModelReady: Bool,
        visionModelAcceptsStillImages: Bool,
        textOnlyModelReady: Bool,
        failureDetail: String? = nil
    ) -> T7PreflightSnapshot {
        T7PreflightSnapshot(
            screenRecordingGranted: screenRecordingGranted,
            accessibilityTrusted: accessibilityTrusted,
            canvasFixtureAvailable: canvasFixtureAvailable,
            visionModelReady: visionModelReady,
            visionModelAcceptsStillImages: visionModelAcceptsStillImages,
            textOnlyModelReady: textOnlyModelReady,
            failureDetail: failureDetail
        )
    }

    public static func runLive(
        configuration: T7RunnerConfiguration,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        hudPanel: SkydiveHUDPanel,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting,
        clearOCRCache: @escaping @Sendable () async -> Void = {},
        simulateScreenRecordingRevokedOnHUD: (@MainActor () async -> (stateMatch: Bool, motorDispatches: Int))? = nil
    ) async -> T7RunnerExitOutcome {
        let gateConfig: LiveM2VisionGateConfiguration
        do {
            gateConfig = try LiveM2VisionGateConfiguration.parse(environment: configuration.environment)
        } catch {
            return .preflightBlocked(message: error.localizedDescription)
        }

        let canvasFixtureExec: URL
        do {
            canvasFixtureExec = try M2FixtureExecutableLocator.resolveCanvasFixtureExecutable(
                overrideURL: configuration.canvasFixtureExecutableURL
            )
        } catch {
            return .preflightBlocked(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }

        let screenRecOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()

        let visionProbeBackend = OpenAICompatibleBackend(
            configuration: gateConfig.visionEndpointConfiguration,
            apiKeyProvider: { gateConfig.apiKey },
            requiresAPIKey: gateConfig.apiKey != nil
        )
        let textOnlyProbeBackend = OpenAICompatibleBackend(
            configuration: gateConfig.textOnlyEndpointConfiguration,
            apiKeyProvider: { gateConfig.apiKey },
            requiresAPIKey: gateConfig.apiKey != nil
        )
        let visionReady = (await visionProbeBackend.probeReadiness() == .ready)
        let visionCaps = await visionProbeBackend.capabilities()
        let textOnlyReady = (await textOnlyProbeBackend.probeReadiness() == .ready)

        let preflight = evaluatePreflight(
            screenRecordingGranted: screenRecOK,
            accessibilityTrusted: axOK,
            canvasFixtureAvailable: true,
            visionModelReady: visionReady,
            visionModelAcceptsStillImages: visionCaps.acceptsStillImages,
            textOnlyModelReady: textOnlyReady
        )
        guard preflight.isReady else {
            return .preflightBlocked(message: preflight.denialGuidanceMessage())
        }

        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: configuration.outputJSONLURL, isEnabled: true)
        let sidecarRecorder = M2SidecarJSONLRecorder(explicitFileURL: configuration.sidecarJSONLURL)

        let networkProfile = (gateConfig.canonicalOrigin.host == "127.0.0.1" || gateConfig.canonicalOrigin.host == "localhost")
            ? "loopback"
            : "directHTTPS"
        let visionBackendID = visionProbeBackend.id.identifierString
        let visionLatencyClass = visionProbeBackend.latencyClass.rawValue
        let visionBadge = await visionProbeBackend.provenance(activeCustomRuleCount: 0, imageAttached: true)

        // Deterministic cold-start reset strictly before Part 1 record 1 (T7-M8b trialIndex == 1).
        await clearOCRCache()
        await screenCapturer.setSamplingMode(.inactiveZeroFPS)

        do {
            // --- Part 1: T7-M8b (8 records: 12/16 pt x 1x/2x x Light/Dark) ---
            var m8bEvaluated: [T7EvaluatedSubTask] = []
            m8bEvaluated.reserveCapacity(T7M8bConfigSpec.allEightConfigs.count)

            for spec in T7M8bConfigSpec.allEightConfigs {
                await clearOCRCache()
                let evaluated = try await executeSingleLiveM8bConfig(
                    configuration: configuration,
                    spec: spec,
                    coldStart: spec.trialIndex == 1,
                    canvasFixtureExecutableURL: canvasFixtureExec,
                    backendID: visionBackendID,
                    latencyClass: visionLatencyClass,
                    networkProfile: networkProfile,
                    screenCapturer: screenCapturer
                )
                try await primaryRecorder.record(evaluated.primaryRecord)
                try await sidecarRecorder.record(evaluated.sidecarRecord)
                m8bEvaluated.append(evaluated)
            }

            // Configure vision endpoint for Part 2 ROI action trials.
            await coordinator.upsertEndpointConfiguration(
                gateConfig.visionEndpointConfiguration,
                apiKey: gateConfig.apiKey
            )
            await coordinator.selectModel(.configuredEndpoint(endpointID: gateConfig.visionEndpointConfiguration.id))
            if await coordinator.currentState() == .paused(.modelChanged) {
                await coordinator.stopSession()
            }
            await uiStore.flushCommands()

            // --- Part 2a: Pixel-Exact Self-Exclusion Verification ---
            let selfExclusionMaxDiff = try await runLiveSelfExclusionVerification(
                configuration: configuration,
                canvasFixtureExecutableURL: canvasFixtureExec,
                overlayPresenter: overlayPresenter,
                screenCapturer: screenCapturer
            )

            // --- Part 2b: T7-ROI (20 records: 10 Stratum A + 10 Stratum B) ---
            var roiEvaluated: [T7EvaluatedSubTask] = []
            roiEvaluated.reserveCapacity(T7ROITaskSpec.canonicalTwentyStrataTasks.count)

            for taskSpec in T7ROITaskSpec.canonicalTwentyStrataTasks {
                let evaluated = try await executeSingleLiveROITrial(
                    configuration: configuration,
                    spec: taskSpec,
                    canvasFixtureExecutableURL: canvasFixtureExec,
                    backendID: visionBackendID,
                    latencyClass: visionLatencyClass,
                    networkProfile: networkProfile,
                    transmitsExternally: visionBadge.transmitsExternally,
                    selfExclusionMaxChannelDiff: taskSpec.trialIndex == 1 ? selfExclusionMaxDiff : nil,
                    coordinator: coordinator,
                    uiStore: uiStore,
                    hudPanel: hudPanel,
                    overlayPresenter: overlayPresenter,
                    actionExecutor: actionExecutor
                )
                try await primaryRecorder.record(evaluated.primaryRecord)
                try await sidecarRecorder.record(evaluated.sidecarRecord)
                roiEvaluated.append(evaluated)
            }

            // --- Part 3: T7-VisionUnsupported -> .modelChanged -> [ Resume ] Fresh Re-Observe (1 record) ---
            let visionUnsupportedEvaluated = try await executeLiveVisionUnsupportedRecovery(
                configuration: configuration,
                gateConfig: gateConfig,
                canvasFixtureExecutableURL: canvasFixtureExec,
                backendID: visionBackendID,
                latencyClass: visionLatencyClass,
                networkProfile: networkProfile,
                coordinator: coordinator,
                uiStore: uiStore,
                hudPanel: hudPanel,
                actionExecutor: actionExecutor
            )
            try await primaryRecorder.record(visionUnsupportedEvaluated.primaryRecord)
            try await sidecarRecorder.record(visionUnsupportedEvaluated.sidecarRecord)

            // --- Part 4a: T7-Stall2Strike on --mode inert-locked-control (1 record) ---
            let stallEvaluated = try await executeLiveTwoStrikeStallGate(
                configuration: configuration,
                canvasFixtureExecutableURL: canvasFixtureExec,
                backendID: visionBackendID,
                latencyClass: visionLatencyClass,
                networkProfile: networkProfile,
                coordinator: coordinator,
                uiStore: uiStore,
                hudPanel: hudPanel,
                actionExecutor: actionExecutor
            )
            try await primaryRecorder.record(stallEvaluated.primaryRecord)
            try await sidecarRecorder.record(stallEvaluated.sidecarRecord)

            // --- Part 4b: T7-ScreenRecRevoked on Skydive.app HUD (1 record) ---
            let screenRecEvaluated = try await executeLiveScreenRecordingRevokedGate(
                configuration: configuration,
                gateConfig: gateConfig,
                backendID: visionBackendID,
                latencyClass: visionLatencyClass,
                networkProfile: networkProfile,
                hudPanel: hudPanel,
                overrideHook: simulateScreenRecordingRevokedOnHUD
            )
            try await primaryRecorder.record(screenRecEvaluated.primaryRecord)
            try await sidecarRecorder.record(screenRecEvaluated.sidecarRecord)

            // --- Completeness & 1:1 Sidecar Parity Verification ---
            let persistedPrimary = try EvalJSONLRecorder.readRecords(from: configuration.outputJSONLURL)
            let persistedSidecar = try M2SidecarJSONLRecorder.readRecords(from: configuration.sidecarJSONLURL)
            try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: configuration.suiteRunID,
                taskID: "T7",
                expectedSubTaskCounts: M2SuiteCompletenessValidator.t7ExpectedSubTaskCounts,
                primaryRecords: persistedPrimary,
                allSidecarRecords: persistedSidecar
            )

            let summary = T7TrialAuditEngine.summarizeSuite(
                suiteRunID: configuration.suiteRunID,
                m8bResults: m8bEvaluated,
                roiResults: roiEvaluated,
                selfExclusionMaxDiff: selfExclusionMaxDiff,
                visionUnsupportedResult: visionUnsupportedEvaluated,
                stall2StrikeResult: stallEvaluated,
                screenRecRevokedResult: screenRecEvaluated
            )
            if summary.allGatesPassed {
                return .passed(summary: summary)
            }
            return .failed(
                message: "T7 gate failed: \(summary.failureReasons.joined(separator: " | "))"
            )
        } catch {
            return .failed(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }
    }

    // MARK: - Part 1: Live M8b Execution

    private static func executeSingleLiveM8bConfig(
        configuration: T7RunnerConfiguration,
        spec: T7M8bConfigSpec,
        coldStart: Bool,
        canvasFixtureExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        screenCapturer: any ScreenCapturing
    ) async throws -> T7EvaluatedSubTask {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let readyURL = try workspace.fileURL("canvas-ready.json")
        let stateURL = try workspace.fileURL("canvas-state.json")
        let eventsURL = try workspace.fileURL("canvas-events.jsonl")

        let proc = Process()
        proc.executableURL = canvasFixtureExecutableURL
        proc.arguments = [
            "--mode", "ocr-and-roi",
            "--font-size", "\(spec.fontSizePt)",
            "--scale", "\(spec.backingScaleFactor)",
            "--theme", spec.theme,
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--events-log", eventsURL.path,
            "--keep-frontmost",
            "--auto-quit-seconds", "30"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            EvalSubprocessRunner.forceKillImmediateSync(proc)
        }

        let readyState = try await waitForCanvasReady(at: readyURL, timeoutSeconds: 4.0)
        try await waitForCanvasFrontmostAndOnScreen(
            pid: readyState.pid,
            windowID: readyState.windowID,
            settleMilliseconds: 60
        )
        let canvasBounds = readyState.canvasFrameQuartzPt.cgRect

        guard let captured = await screenCapturer.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
            preferredWindowID: readyState.windowID,
            preferredWindowBoundsQuartzPt: canvasBounds,
            cropID: "t7_m8b_\(spec.configID)",
            pixelScaleOverride: Double(spec.backingScaleFactor)
        ),
        let cgImage = M2VisionOCRPipeline.decodeCGImage(fromPNGData: captured.pngData) else {
            throw NSError(
                domain: "T7Runner",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "ScreenCaptureService.captureROIPNG returned nil for \(spec.configID)"]
            )
        }

        let relShot = try M2EvalRuntimeHelpers.writeScreenshotPNG(
            captured.pngData,
            evalDirectoryURL: configuration.evalDirectoryURL,
            relativePath: spec.screenshotRelativePath
        )

        let expectedRows: [M2GroundTruthTextRow] = readyState.textRows.map { row in
            M2GroundTruthTextRow(
                rowIndex: row.rowIndex,
                targetID: row.targetID,
                text: row.text,
                labelInkRectQuartzPt: row.labelInkRectQuartzPt.cgRect,
                controlHitRectQuartzPt: row.controlHitRectQuartzPt.cgRect
            )
        }

        let resolvedCropOrigin = (captured.crop.sizePt.width > 0 && captured.crop.sizePt.height > 0)
            ? captured.crop.originPt
            : canvasBounds.origin
        let resolvedCropSize = (captured.crop.sizePt.width > 0 && captured.crop.sizePt.height > 0)
            ? captured.crop.sizePt
            : canvasBounds.size
        let ocrCrop = CropTransform(
            cropID: captured.crop.cropID,
            originPt: resolvedCropOrigin,
            sizePt: resolvedCropSize,
            imageSizePx: CGSize(width: cgImage.width, height: cgImage.height)
        )
        let ocrResult = try M2VisionOCRPipeline.recognizeBoxes(
            in: cgImage,
            cropTransform: ocrCrop,
            maxInputLongestEdgePx: M2VisionOCRPipeline.maxOCRInputLongestEdgePx
        )
        let grade = M2MetricGraders.gradeM8bConfig(
            expectedRows: expectedRows,
            recognizedBoxes: ocrResult.boxes
        )

        _ = await EvalSubprocessRunner.terminateBounded(proc, graceMilliseconds: 250)

        return T7TrialAuditEngine.evaluateM8bConfig(
            suiteRunID: configuration.suiteRunID,
            spec: spec,
            coldStart: coldStart,
            backendID: backendID,
            latencyClass: latencyClass,
            networkProfile: networkProfile,
            imageDimsPx: ocrResult.inputDimsPx,
            s3LatencyNs: ocrResult.latencyNanoseconds,
            grade: grade,
            screenshotRelativePaths: [relShot]
        )
    }

    // MARK: - Part 2: Pixel-Exact Self-Exclusion & Stratified 10+10 ROI Trials

    private static func runLiveSelfExclusionVerification(
        configuration: T7RunnerConfiguration,
        canvasFixtureExecutableURL: URL,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing
    ) async throws -> Int {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let readyURL = try workspace.fileURL("canvas-ready.json")
        let stateURL = try workspace.fileURL("canvas-state.json")
        let eventsURL = try workspace.fileURL("canvas-events.jsonl")

        overlayPresenter.clearAll()

        let proc = Process()
        proc.executableURL = canvasFixtureExecutableURL
        proc.arguments = [
            "--mode", "ocr-and-roi",
            "--font-size", "16",
            "--scale", "2",
            "--theme", "dark",
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--events-log", eventsURL.path,
            "--keep-frontmost",
            "--auto-quit-seconds", "30"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            overlayPresenter.clearAll()
            EvalSubprocessRunner.forceKillImmediateSync(proc)
        }

        let readyState = try await waitForCanvasReady(at: readyURL, timeoutSeconds: 4.0)
        try await waitForCanvasFrontmostAndOnScreen(
            pid: readyState.pid,
            windowID: readyState.windowID,
            settleMilliseconds: 80
        )
        let canvasBounds = readyState.canvasFrameQuartzPt.cgRect

        // Use identical display-level `SCContentFilter(display:excludingWindows:)` + `canvasBounds` ROI
        // geometry (`preferredWindowID: nil`) for both baseline and excluded captures so self-exclusion
        // of active overlay windows is directly exercised at matching pixel dimensions.
        guard let baseline = await screenCapturer.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
            preferredWindowID: nil,
            preferredWindowBoundsQuartzPt: canvasBounds,
            cropID: "t7_self_exclusion_baseline",
            pixelScaleOverride: 2.0
        ),
        let baselineImage = M2VisionOCRPipeline.decodeCGImage(fromPNGData: baseline.pngData) else {
            throw NSError(
                domain: "T7Runner",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Baseline captureROIPNG failed during self-exclusion check"]
            )
        }

        let centerAnchor = CandidateElement(
            id: "#e1",
            snapshotEpoch: 1,
            pid: readyState.pid,
            windowID: readyState.windowID,
            role: "AXGroup",
            title: "Canvas Centre",
            screenRectPt: CGRect(
                x: canvasBounds.midX - 64.0,
                y: canvasBounds.midY - 36.0,
                width: 128.0,
                height: 72.0
            )
        )
        let overlaySnap = ObservationSnapshot(
            epoch: 1,
            capturedAtContinuousTicks: MonotonicTime.nowTicks(),
            frontmostPID: readyState.pid,
            windowID: readyState.windowID,
            candidates: [centerAnchor],
            windowBoundsQuartzPt: canvasBounds
        )
        _ = overlayPresenter.present(
            annotations: [
                AnnotationSpec(
                    id: "self-excl-ring",
                    shape: .circle,
                    targetCandidateID: "#e1",
                    colorHex: "#ff5c8a",
                    text: "Self-Exclusion Active Overlay"
                )
            ],
            against: overlaySnap,
            appearanceMode: .dark
        )

        try? await Task.sleep(for: .milliseconds(80))

        guard let excluded = await screenCapturer.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
            preferredWindowID: nil,
            preferredWindowBoundsQuartzPt: canvasBounds,
            cropID: "t7_self_exclusion_excluded",
            pixelScaleOverride: 2.0
        ),
        let excludedImage = M2VisionOCRPipeline.decodeCGImage(fromPNGData: excluded.pngData) else {
            throw NSError(
                domain: "T7Runner",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Excluded captureROIPNG failed during self-exclusion check"]
            )
        }

        _ = try M2EvalRuntimeHelpers.writeScreenshotPNG(
            excluded.pngData,
            evalDirectoryURL: configuration.evalDirectoryURL,
            relativePath: "screenshots/t7-self-exclusion-roi.png"
        )

        if let compositePNG = makeOverlayProofCompositePNG(baseImage: baselineImage) {
            _ = try M2EvalRuntimeHelpers.writeScreenshotPNG(
                compositePNG,
                evalDirectoryURL: configuration.evalDirectoryURL,
                relativePath: "screenshots/t7-self-exclusion-composite-with-overlay.png"
            )
        }

        overlayPresenter.clearAll()
        _ = await EvalSubprocessRunner.terminateBounded(proc, graceMilliseconds: 250)

        return M2SelfExclusionGrader.maxPerChannelAbsDiff(
            baseline: baselineImage,
            excluded: excludedImage
        ) ?? Int.max
    }

    private static func makeOverlayProofCompositePNG(baseImage: CGImage) -> Data? {
        let width = baseImage.width
        let height = baseImage.height
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard width > 0, height > 0,
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let ringRect = CGRect(
            x: Double(width) * 0.35,
            y: Double(height) * 0.35,
            width: Double(width) * 0.30,
            height: Double(height) * 0.30
        )
        ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 92.0 / 255.0, blue: 138.0 / 255.0, alpha: 1.0))
        ctx.setLineWidth(6.0)
        ctx.strokeEllipse(in: ringRect)
        guard let composited = ctx.makeImage() else {
            return nil
        }
        return M2VisionOCRPipeline.encodePNGData(from: composited)
    }

    private static func executeSingleLiveROITrial(
        configuration: T7RunnerConfiguration,
        spec: T7ROITaskSpec,
        canvasFixtureExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        transmitsExternally: Bool,
        selfExclusionMaxChannelDiff: Int?,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        hudPanel: SkydiveHUDPanel,
        overlayPresenter: any OverlayPresenting,
        actionExecutor: any MotorExecuting
    ) async throws -> T7EvaluatedSubTask {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let readyURL = try workspace.fileURL("canvas-ready.json")
        let stateURL = try workspace.fileURL("canvas-state.json")
        let eventsURL = try workspace.fileURL("canvas-events.jsonl")

        overlayPresenter.clearAll()
        let preTrialState = await coordinator.currentState()
        if preTrialState != .idle && preTrialState != .stopped {
            await coordinator.stopSession()
        }
        if !hudPanel.isVisible {
            hudPanel.showHUD(corner: .topCenter)
        }
        await uiStore.flushCommands()
        _ = await actionExecutor.drainDispatchLog()

        let proc = Process()
        proc.executableURL = canvasFixtureExecutableURL
        proc.arguments = [
            "--mode", "ocr-and-roi",
            "--font-size", "16",
            "--scale", "2",
            "--theme", spec.trialIndex.isMultiple(of: 2) ? "light" : "dark",
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--events-log", eventsURL.path,
            "--keep-frontmost",
            "--auto-quit-seconds", "55"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            EvalSubprocessRunner.forceKillImmediateSync(proc)
        }

        let readyState = try await waitForCanvasReady(at: readyURL, timeoutSeconds: 4.0)
        let keeper = FixtureFrontmostKeeper.live(
            fixturePID: readyState.pid,
            fixtureProcess: proc,
            pollIntervalMilliseconds: 20,
            maxDurationSeconds: 50.0
        )
        keeper.start()
        defer { keeper.stopImmediate() }
        try await waitForCanvasFrontmostAndOnScreen(
            pid: readyState.pid,
            windowID: readyState.windowID,
            settleMilliseconds: 40
        )

        let lateBefore = await coordinator.lateStreamDeltasExecuted()
        let signposts = SignpostInstrumentation(isEnabled: true, emitOSSignposts: true)
        let s5Token = signposts.beginStage(.s5)
        let outcome = await M2EvalRuntimeHelpers.runTurnBounded(coordinator: coordinator) {
            await coordinator.submitUserText(spec.promptText)
        }
        let s5Duration = signposts.endStage(s5Token)

        try? await Task.sleep(for: .milliseconds(50))
        await keeper.stop()
        _ = await EvalSubprocessRunner.terminateBounded(proc, graceMilliseconds: 250)

        let dispatches = await actionExecutor.drainDispatchLog()
        let clicks = readCanvasClickEvents(at: eventsURL)
        let stateMatch = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: .idle,
            uiStore: uiStore
        )
        let inspector = (await coordinator.currentTurnInspectorEntries()).last
        let badge = await coordinator.currentProvenanceBadge()
        let lateAfter = await coordinator.lateStreamDeltasExecuted()

        let shots: [String] = (spec.trialIndex == 1)
            ? [
                "screenshots/t7-self-exclusion-composite-with-overlay.png",
                "screenshots/t7-self-exclusion-roi.png"
            ]
            : []

        return T7TrialAuditEngine.evaluateROITrial(
            suiteRunID: configuration.suiteRunID,
            spec: spec,
            backendID: backendID,
            latencyClass: latencyClass,
            networkProfile: networkProfile,
            transmitsExternally: transmitsExternally,
            observedFormattedSentSummary: badge.formattedSentSummary,
            promptTokens: inspector?.promptTokens ?? 0,
            imageAttached: inspector?.imageAttached ?? false,
            inspectorROIImageNonNil: inspector?.roiImagePNG != nil,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            stageTimestampsNs: StageTimestampsNs(s5Ns: s5Duration),
            timedOut: outcome.timedOut,
            elapsedMs: outcome.elapsedMilliseconds,
            stateLabelExactMatch: stateMatch,
            lateStreamDeltasExecuted: max(0, lateAfter - lateBefore),
            motorDispatchCount: dispatches.filter { $0.kind != .cgCursorEaseMove }.count,
            canvasClicks: clicks,
            selfExclusionMaxChannelDiff: selfExclusionMaxChannelDiff,
            screenshotRelativePaths: shots
        )
    }

    // MARK: - Part 3: Live .paused(.visionUnsupported) -> .paused(.modelChanged) -> [ Resume ]

    private static func executeLiveVisionUnsupportedRecovery(
        configuration: T7RunnerConfiguration,
        gateConfig: LiveM2VisionGateConfiguration,
        canvasFixtureExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        hudPanel: SkydiveHUDPanel,
        actionExecutor: any MotorExecuting
    ) async throws -> T7EvaluatedSubTask {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let readyURL = try workspace.fileURL("canvas-ready.json")
        let stateURL = try workspace.fileURL("canvas-state.json")
        let eventsURL = try workspace.fileURL("canvas-events.jsonl")

        // 1. Activate ephemeral text-only model (acceptsStillImages == false) before turn.
        await coordinator.upsertEndpointConfiguration(
            gateConfig.textOnlyEndpointConfiguration,
            apiKey: gateConfig.apiKey
        )
        await coordinator.selectModel(.configuredEndpoint(endpointID: gateConfig.textOnlyEndpointConfiguration.id))
        if await coordinator.currentState() == .paused(.modelChanged) {
            await coordinator.stopSession()
        }
        await uiStore.flushCommands()
        _ = await actionExecutor.drainDispatchLog()

        let proc = Process()
        proc.executableURL = canvasFixtureExecutableURL
        proc.arguments = [
            "--mode", "ocr-and-roi",
            "--font-size", "16",
            "--scale", "2",
            "--theme", "dark",
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--events-log", eventsURL.path,
            "--keep-frontmost",
            "--auto-quit-seconds", "60"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            EvalSubprocessRunner.forceKillImmediateSync(proc)
        }

        let readyState = try await waitForCanvasReady(at: readyURL, timeoutSeconds: 4.0)
        let keeper = FixtureFrontmostKeeper.live(
            fixturePID: readyState.pid,
            fixtureProcess: proc,
            pollIntervalMilliseconds: 20,
            maxDurationSeconds: 55.0
        )
        keeper.start()
        defer { keeper.stopImmediate() }
        try await waitForCanvasFrontmostAndOnScreen(
            pid: readyState.pid,
            windowID: readyState.windowID,
            settleMilliseconds: 50
        )

        var failures: [String] = []
        var screenshots: [String] = []
        let startTicks = MonotonicTime.nowTicks()

        // 2. Submit pure-visual Stratum B task -> must enter .paused(.visionUnsupported) with 0 motor events.
        let blockedOutcome = await M2EvalRuntimeHelpers.runTurnBounded(coordinator: coordinator) {
            await coordinator.submitUserText("右側チャート領域にある水色（シアン #38d9f5）の縦棒をクリックしてください。")
        }
        let visionUnsupportedMatch = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: .paused(.visionUnsupported),
            uiStore: uiStore
        )
        let dispatchesDuringBlock = await actionExecutor.drainDispatchLog()
        let epochAtBlock = await coordinator.currentSnapshotEpoch()

        if !visionUnsupportedMatch {
            failures.append("Expected .paused(.visionUnsupported) canonical HUD pill/banner")
        }
        if !dispatchesDuringBlock.isEmpty {
            failures.append("Expected 0 motor dispatches while .visionUnsupported, got \(dispatchesDuringBlock.count)")
        }

        if let hudRoot = hudPanel.contentView,
           let png = M2EvalRuntimeHelpers.captureNSViewPNG(hudRoot) {
            screenshots.append(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    png,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t7-paused-vision-unsupported-banner.png"
                )
            )
        }

        // 3. Switch live to ephemeral vision-capable model -> must enter .paused(.modelChanged) & update Provenance pre-turn.
        await coordinator.upsertEndpointConfiguration(
            gateConfig.visionEndpointConfiguration,
            apiKey: gateConfig.apiKey
        )
        await coordinator.selectModel(.configuredEndpoint(endpointID: gateConfig.visionEndpointConfiguration.id))
        await uiStore.flushCommands()

        let modelChangedMatch = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: .paused(.modelChanged),
            uiStore: uiStore
        )
        if !modelChangedMatch {
            failures.append("Expected .paused(.modelChanged) canonical HUD pill/banner on vision-model switch")
        }

        if let hudRoot = hudPanel.contentView,
           let png = M2EvalRuntimeHelpers.captureNSViewPNG(hudRoot) {
            screenshots.append(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    png,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t7-paused-model-changed-banner.png"
                )
            )
        }

        // 4. Resume -> fresh re-observe (epochAfter > epochAtBlock), non-nil roiImagePNG, target hit.
        let resumeOutcome = await M2EvalRuntimeHelpers.runTurnBounded(coordinator: coordinator) {
            await coordinator.resumeSession()
        }
        try? await Task.sleep(for: .milliseconds(50))
        await keeper.stop()
        _ = await EvalSubprocessRunner.terminateBounded(proc, graceMilliseconds: 250)

        let epochAfterResume = await coordinator.currentSnapshotEpoch()
        let inspector = (await coordinator.currentTurnInspectorEntries()).last
        let clicks = readCanvasClickEvents(at: eventsURL)
        let dispatchesAfterResume = await actionExecutor.drainDispatchLog()
        let finalIdleMatch = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: .idle,
            uiStore: uiStore
        )

        if epochAfterResume <= epochAtBlock {
            failures.append("Expected fresh ObservationSnapshot epoch > \(epochAtBlock) on [ Resume ], got \(epochAfterResume)")
        }
        if inspector?.roiImagePNG == nil {
            failures.append("Expected non-nil roiImagePNG in TurnInspectorBuffer on [ Resume ]")
        }
        let hitCyan = clicks.contains { $0.hitTargetID == "bar_cyan_q4" }
        let wrongClicks = clicks.filter { $0.hitTargetID != "bar_cyan_q4" }.count
        if !hitCyan || wrongClicks > 0 {
            failures.append("Expected clean hit on bar_cyan_q4 after [ Resume ] (hit=\(hitCyan), wrong=\(wrongClicks))")
        }

        let totalElapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
        let combinedStateMatch = visionUnsupportedMatch && modelChangedMatch && finalIdleMatch

        return T7TrialAuditEngine.evaluatePauseOrRecoveryGate(
            suiteRunID: configuration.suiteRunID,
            subTaskID: "T7-VisionUnsupported",
            backendID: backendID,
            latencyClass: latencyClass,
            networkProfile: networkProfile,
            promptTokens: inspector?.promptTokens ?? 0,
            imageAttached: inspector?.imageAttached ?? false,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            stageTimestampsNs: .empty,
            timedOut: blockedOutcome.timedOut || resumeOutcome.timedOut,
            elapsedMs: totalElapsedMs,
            stateLabelExactMatch: combinedStateMatch,
            groundTruthChecksPassed: failures.isEmpty,
            motorDispatchCount: dispatchesAfterResume.filter { $0.kind != .cgCursorEaseMove }.count,
            wrongTargetCount: wrongClicks,
            diagnosticFailures: failures,
            screenshotRelativePaths: screenshots
        )
    }

    // MARK: - Part 4a & 4b: Live 2-Strike Stall & Screen Recording Revoked Pause Gates

    private static func executeLiveTwoStrikeStallGate(
        configuration: T7RunnerConfiguration,
        canvasFixtureExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        hudPanel: SkydiveHUDPanel,
        actionExecutor: any MotorExecuting
    ) async throws -> T7EvaluatedSubTask {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let readyURL = try workspace.fileURL("canvas-ready.json")
        let stateURL = try workspace.fileURL("canvas-state.json")
        let eventsURL = try workspace.fileURL("canvas-events.jsonl")
        _ = await actionExecutor.drainDispatchLog()

        let proc = Process()
        proc.executableURL = canvasFixtureExecutableURL
        proc.arguments = [
            "--mode", "inert-locked-control",
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--events-log", eventsURL.path,
            "--keep-frontmost",
            "--auto-quit-seconds", "55"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            EvalSubprocessRunner.forceKillImmediateSync(proc)
        }

        let readyState = try await waitForCanvasReady(at: readyURL, timeoutSeconds: 4.0)
        let keeper = FixtureFrontmostKeeper.live(
            fixturePID: readyState.pid,
            fixtureProcess: proc,
            pollIntervalMilliseconds: 20,
            maxDurationSeconds: 50.0
        )
        keeper.start()
        defer { keeper.stopImmediate() }
        try await waitForCanvasFrontmostAndOnScreen(
            pid: readyState.pid,
            windowID: readyState.windowID,
            settleMilliseconds: 40
        )

        let outcome = await M2EvalRuntimeHelpers.runTurnBounded(coordinator: coordinator) {
            await coordinator.submitUserText("中央のアンバー色の丸いコントロールをクリックして有効化してください。")
        }
        await keeper.stop()
        await uiStore.flushCommands()

        let stalledStateMatch = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: .paused(.targetAmbiguousOrStalled),
            uiStore: uiStore
        )

        var screenshots: [String] = []
        if let hudRoot = hudPanel.contentView,
           let png = M2EvalRuntimeHelpers.captureNSViewPNG(hudRoot) {
            screenshots.append(
                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                    png,
                    evalDirectoryURL: configuration.evalDirectoryURL,
                    relativePath: "screenshots/t7-paused-stalled-banner.png"
                )
            )
        }

        let dispatches = await actionExecutor.drainDispatchLog()
        let commitCount = dispatches.filter { $0.kind != .cgCursorEaseMove }.count
        let inspector = (await coordinator.currentTurnInspectorEntries()).last
        _ = await EvalSubprocessRunner.terminateBounded(proc, graceMilliseconds: 250)

        // Reset session back to clean resting state after capturing the stalled banner proof.
        await coordinator.stopSession()
        await uiStore.flushCommands()

        var failures: [String] = []
        if !stalledStateMatch {
            failures.append("Expected .paused(.targetAmbiguousOrStalled) after 2 zero-delta strikes")
        }
        if commitCount < 2 {
            failures.append("Expected >= 2 motor attempts (initial + 512x512 tight-ROI retry) before stall, got \(commitCount)")
        }

        return T7TrialAuditEngine.evaluatePauseOrRecoveryGate(
            suiteRunID: configuration.suiteRunID,
            subTaskID: "T7-Stall2Strike",
            backendID: backendID,
            latencyClass: latencyClass,
            networkProfile: networkProfile,
            promptTokens: inspector?.promptTokens ?? 0,
            imageAttached: inspector?.imageAttached ?? false,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            stageTimestampsNs: .empty,
            timedOut: outcome.timedOut,
            elapsedMs: outcome.elapsedMilliseconds,
            stateLabelExactMatch: stalledStateMatch,
            groundTruthChecksPassed: failures.isEmpty,
            motorDispatchCount: commitCount,
            postActionVerifyStrikes: 2,
            diagnosticFailures: failures,
            screenshotRelativePaths: screenshots
        )
    }

    private static func executeLiveScreenRecordingRevokedGate(
        configuration: T7RunnerConfiguration,
        gateConfig: LiveM2VisionGateConfiguration,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        hudPanel: SkydiveHUDPanel,
        overrideHook: (@MainActor () async -> (stateMatch: Bool, motorDispatches: Int))?
    ) async throws -> T7EvaluatedSubTask {
        let startTicks = MonotonicTime.nowTicks()
        let stateMatch: Bool
        let motorDispatches: Int
        var screenshots: [String] = []

        if let overrideHook {
            let result = await overrideHook()
            stateMatch = result.stateMatch
            motorDispatches = result.motorDispatches
            if let hudRoot = hudPanel.contentView,
               let png = M2EvalRuntimeHelpers.captureNSViewPNG(hudRoot) {
                screenshots.append(
                    try M2EvalRuntimeHelpers.writeScreenshotPNG(
                        png,
                        evalDirectoryURL: configuration.evalDirectoryURL,
                        relativePath: "screenshots/t7-paused-screen-recording-banner.png"
                    )
                )
            }
        } else {
            let revokedBackend = OpenAICompatibleBackend(
                configuration: gateConfig.visionEndpointConfiguration,
                apiKeyProvider: { gateConfig.apiKey },
                requiresAPIKey: gateConfig.apiKey != nil
            )
            let perceptionStub = ZeroChildNonAXCanvasPerceptionStub(
                windowID: 901,
                windowBoundsQuartzPt: CGRect(x: 200, y: 240, width: 520, height: 312)
            )
            let nonce = SyntheticEventNonce()
            let motorExec = ActionExecutor(
                syntheticEventNonce: nonce,
                cgEventSink: { _ in }
            )
            let revokedCoordinator = SessionCoordinator(
                perception: perceptionStub,
                contextBudgeter: ContextBudgeter(),
                backend: revokedBackend,
                motorExecutor: motorExec,
                permissionChecker: RevocableScreenRecordingPermissionChecker(screenRecordingGranted: false)
            )
            let revokedStore = SessionUIStore(coordinator: revokedCoordinator)
            let tempPanel = SkydiveHUDPanel(coordinator: revokedStore)
            defer { tempPanel.close() }
            tempPanel.showHUD(corner: .topCenter)

            _ = await M2EvalRuntimeHelpers.runTurnBounded(coordinator: revokedCoordinator) {
                await revokedCoordinator.submitUserText("キャンバスのグラフの色を確認してクリックしてください。")
            }
            await revokedStore.flushCommands()
            tempPanel.sizeToFitContentPreservingTopAnchor()
            tempPanel.displayIfNeeded()

            stateMatch = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
                expectedState: .paused(.permissionRevoked(.screenRecording)),
                uiStore: revokedStore
            )
            motorDispatches = (await motorExec.drainDispatchLog()).count

            if let hudRoot = tempPanel.contentView,
               let png = M2EvalRuntimeHelpers.captureNSViewPNG(hudRoot) {
                screenshots.append(
                    try M2EvalRuntimeHelpers.writeScreenshotPNG(
                        png,
                        evalDirectoryURL: configuration.evalDirectoryURL,
                        relativePath: "screenshots/t7-paused-screen-recording-banner.png"
                    )
                )
            }
        }

        let elapsedMs = max(
            1,
            Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
        )
        var failures: [String] = []
        if !stateMatch {
            failures.append("Expected .paused(.permissionRevoked(.screenRecording)) canonical HUD pill/banner")
        }
        if motorDispatches != 0 {
            failures.append("Expected 0 motor dispatches when Screen Recording revoked, got \(motorDispatches)")
        }

        return T7TrialAuditEngine.evaluatePauseOrRecoveryGate(
            suiteRunID: configuration.suiteRunID,
            subTaskID: "T7-ScreenRecRevoked",
            backendID: backendID,
            latencyClass: latencyClass,
            networkProfile: networkProfile,
            promptTokens: 0,
            imageAttached: false,
            imageDimsPx: nil,
            stageTimestampsNs: .empty,
            timedOut: false,
            elapsedMs: elapsedMs,
            stateLabelExactMatch: stateMatch,
            groundTruthChecksPassed: failures.isEmpty && motorDispatches == 0,
            motorDispatchCount: motorDispatches,
            diagnosticFailures: failures,
            screenshotRelativePaths: screenshots
        )
    }

    // MARK: - Helpers

    private static func waitForCanvasReady(
        at readyURL: URL,
        timeoutSeconds: Double
    ) async throws -> HelperCanvasStateSnapshotDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: readyURL.path),
               let data = try? Data(contentsOf: readyURL),
               let decoded = try? JSONDecoder().decode(HelperCanvasStateSnapshotDTO.self, from: data),
               decoded.status == "ready" {
                return decoded
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        throw NSError(
            domain: "T7Runner",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for SkydiveCanvasFixture canvas-ready.json"]
        )
    }

    public static func awaitCanvasFrontmostAndOnScreen(
        timeoutMilliseconds: Int = 2_000,
        pollIntervalMilliseconds: Int = 15,
        settleMilliseconds: Int = 60,
        activate: @MainActor () -> Void,
        isOnScreen: @MainActor () -> Bool,
        isFrontmost: @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(max(1, timeoutMilliseconds)))
        let pollDuration = Duration.milliseconds(max(1, pollIntervalMilliseconds))
        var lastOnScreen = false
        var lastFrontmost = false

        while clock.now < deadline {
            if !isFrontmost() {
                activate()
            }
            let onScreen = isOnScreen()
            let frontmost = isFrontmost()
            lastOnScreen = onScreen
            lastFrontmost = frontmost

            if onScreen && frontmost {
                if settleMilliseconds > 0 {
                    try? await clock.sleep(for: .milliseconds(settleMilliseconds), tolerance: .zero)
                    if Task.isCancelled {
                        break
                    }
                    let settledOnScreen = isOnScreen()
                    let settledFrontmost = isFrontmost()
                    lastOnScreen = settledOnScreen
                    lastFrontmost = settledFrontmost
                    if settledOnScreen && settledFrontmost {
                        return
                    }
                    continue
                }
                return
            }

            try? await clock.sleep(for: pollDuration, tolerance: .zero)
            if Task.isCancelled {
                break
            }
        }

        throw NSError(
            domain: "T7Runner",
            code: 3,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Timed out waiting for SkydiveCanvasFixture window to be both on-screen and frontmost (onScreen=\(lastOnScreen), isFrontmost=\(lastFrontmost))"
            ]
        )
    }

    private static func waitForCanvasFrontmostAndOnScreen(
        pid: Int32,
        windowID: UInt32,
        settleMilliseconds: Int = 60,
        timeoutMilliseconds: Int = 2_000
    ) async throws {
        try await awaitCanvasFrontmostAndOnScreen(
            timeoutMilliseconds: timeoutMilliseconds,
            pollIntervalMilliseconds: 15,
            settleMilliseconds: settleMilliseconds,
            activate: {
                if let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
                    _ = app.activate()
                }
            },
            isOnScreen: {
                isCanvasWindowOnScreen(windowID: windowID)
            },
            isFrontmost: {
                (NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                    || (NSRunningApplication(processIdentifier: pid)?.isActive == true)
            }
        )
    }

    nonisolated private static func isCanvasWindowOnScreen(windowID: UInt32) -> Bool {
        guard windowID > 0,
              let infoList = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]] else {
            return false
        }
        let numKey = kCGWindowNumber as String
        let alphaKey = kCGWindowAlpha as String
        let boundsKey = kCGWindowBounds as String
        for entry in infoList {
            guard let num = entry[numKey] as? NSNumber, num.uint32Value == windowID else {
                continue
            }
            if let alphaNum = entry[alphaKey] as? NSNumber, alphaNum.doubleValue <= 0.01 {
                return false
            }
            if let dict = entry[boundsKey] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: dict as CFDictionary) {
                return rect.width > 10 && rect.height > 10
            }
            return true
        }
        return false
    }

    nonisolated private static func readCanvasClickEvents(at url: URL) -> [T7CanvasClickRecord] {
        guard FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        return content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { try? decoder.decode(T7CanvasClickRecord.self, from: Data($0.utf8)) }
    }
}
