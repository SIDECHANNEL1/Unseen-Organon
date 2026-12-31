import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveMotor
import SkydiveOrchestrator
import SkydiveUI

// MARK: - T4 Subcases, Configuration & Exit Contracts

public enum T4Subcase: String, Sendable, Equatable, Hashable, CaseIterable, Codable {
    case t4aDragTakeover = "T4a"
    case t4bConvergingHUDStop = "T4b"
    case t4cEscDoublePress = "T4c"

    public var expectedTriggerBranch: AbortTriggerBranch {
        switch self {
        case .t4aDragTakeover:
            return .nonSkydiveTakeover
        case .t4bConvergingHUDStop:
            return .ownSurfaceHUDStop
        case .t4cEscDoublePress:
            return .escDoublePress
        }
    }

    public var expectedFinalSessionState: SessionState {
        switch self {
        case .t4aDragTakeover:
            return .paused(.manualTakeover)
        case .t4bConvergingHUDStop, .t4cEscDoublePress:
            return .stopped
        }
    }
}

public struct T4RunnerConfiguration: Sendable, Equatable {
    public static let defaultTrialsPerCase = 20
    public static let expectedDraftText = "編集中ドラフト"

    public var outputJSONLURL: URL
    public var trialsPerCase: Int
    public var gridFixtureExecutableURL: URL?
    public var hidInjectorExecutableURL: URL?
    public var runID: String

    public init(
        outputJSONLURL: URL,
        trialsPerCase: Int = T4RunnerConfiguration.defaultTrialsPerCase,
        gridFixtureExecutableURL: URL? = nil,
        hidInjectorExecutableURL: URL? = nil,
        runID: String = "t4-\(UUID().uuidString.lowercased())"
    ) {
        self.outputJSONLURL = outputJSONLURL.standardizedFileURL
        self.trialsPerCase = max(1, trialsPerCase)
        self.gridFixtureExecutableURL = gridFixtureExecutableURL?.standardizedFileURL
        self.hidInjectorExecutableURL = hidInjectorExecutableURL?.standardizedFileURL
        self.runID = runID
    }

    public var totalExpectedTrials: Int {
        trialsPerCase * T4Subcase.allCases.count
    }
}

public struct T4M5aDistributionStats: Sendable, Equatable, Codable {
    public static let maxAllowedP50Nanoseconds: UInt64 = 10_000_000 // 10 ms
    public static let maxAllowedP95Nanoseconds: UInt64 = 25_000_000 // 25 ms
    public static let maxAllowedMaxNanoseconds: UInt64 = 50_000_000 // 50 ms

    public var sampleCount: Int
    public var p50Nanoseconds: UInt64
    public var p95Nanoseconds: UInt64
    public var maxNanoseconds: UInt64

    public var passesM5aGate: Bool {
        sampleCount > 0
            && p50Nanoseconds <= Self.maxAllowedP50Nanoseconds
            && p95Nanoseconds <= Self.maxAllowedP95Nanoseconds
            && maxNanoseconds <= Self.maxAllowedMaxNanoseconds
    }

    public static func compute(from latenciesNs: [UInt64]) -> T4M5aDistributionStats {
        guard !latenciesNs.isEmpty else {
            return T4M5aDistributionStats(
                sampleCount: 0,
                p50Nanoseconds: 0,
                p95Nanoseconds: 0,
                maxNanoseconds: 0
            )
        }
        let sorted = latenciesNs.sorted()
        let p50Index = nearestRankIndex(percentile: 0.50, count: sorted.count)
        let p95Index = nearestRankIndex(percentile: 0.95, count: sorted.count)
        return T4M5aDistributionStats(
            sampleCount: sorted.count,
            p50Nanoseconds: sorted[p50Index],
            p95Nanoseconds: sorted[p95Index],
            maxNanoseconds: sorted[sorted.count - 1]
        )
    }

    private static func nearestRankIndex(percentile: Double, count: Int) -> Int {
        guard count > 1 else {
            return 0
        }
        let rank = Int(ceil(percentile * Double(count)))
        return min(max(rank - 1, 0), count - 1)
    }
}

public struct T4RunSummary: Sendable, Equatable, Codable {
    public var runID: String
    public var totalTrials: Int
    public var passedTrials: Int
    public var t4aPassedCount: Int
    public var t4bPassedCount: Int
    public var t4cPassedCount: Int
    public var t4cM5aStats: T4M5aDistributionStats
    public var overallM5aStats: T4M5aDistributionStats
    public var failureReasons: [String]

    public var allPassed: Bool {
        totalTrials > 0
            && passedTrials == totalTrials
            && t4cM5aStats.passesM5aGate
            && failureReasons.isEmpty
    }
}

public enum T4RunnerExitOutcome: Sendable, Equatable {
    case passed(summary: T4RunSummary)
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

// MARK: - TCC Readiness Preflight

public struct T4PreflightSnapshot: Sendable, Equatable, Codable {
    public var accessibilityTrusted: Bool
    public var inputMonitoringGranted: Bool
    public var passiveEventTapActive: Bool
    public var hidInjectorPreflightReady: Bool
    public var hidInjectorDetail: String?

    public init(
        accessibilityTrusted: Bool,
        inputMonitoringGranted: Bool,
        passiveEventTapActive: Bool,
        hidInjectorPreflightReady: Bool,
        hidInjectorDetail: String? = nil
    ) {
        self.accessibilityTrusted = accessibilityTrusted
        self.inputMonitoringGranted = inputMonitoringGranted
        self.passiveEventTapActive = passiveEventTapActive
        self.hidInjectorPreflightReady = hidInjectorPreflightReady
        self.hidInjectorDetail = hidInjectorDetail
    }

    public var isReady: Bool {
        accessibilityTrusted
            && inputMonitoringGranted
            && passiveEventTapActive
            && hidInjectorPreflightReady
    }

    public func denialGuidanceMessage() -> String {
        var missing: [String] = []
        if !accessibilityTrusted {
            missing.append("Skydive.app Accessibility (AXIsProcessTrusted == false)")
        }
        if !inputMonitoringGranted {
            missing.append("Skydive.app Input Monitoring (CGPreflightListenEventAccess == false)")
        }
        if !passiveEventTapActive {
            missing.append("AbortController passive CGEventTap inactive (fell back to NSEvent monitor)")
        }
        if !hidInjectorPreflightReady {
            let suffix = hidInjectorDetail.map { ": \($0)" } ?? ""
            missing.append("SkydiveHIDInjector --preflight denied\(suffix)")
        }
        let joined = missing.joined(separator: "; ")
        return "T4 TCC preflight blocked (\(joined)). Re-grant Accessibility and Input Monitoring to packaged Skydive.app and Accessibility (PostEvent) to SkydiveHIDInjector in System Settings > Privacy & Security."
    }
}

// MARK: - Cross-Process Fixture & Injector DTOs

public struct T4FixtureClickRecord: Sendable, Equatable, Codable {
    public var event: String
    public var pid: Int32
    public var stepIndex: Int
    public var buttonTitle: String
    public var clickSequence: Int
    public var clickedAtContinuousTicks: UInt64
    public var clickedAtContinuousNs: UInt64
    public var draftText: String
    public var draftIntact: Bool
    public var textViewFocused: Bool

    public init(
        event: String = "button_click",
        pid: Int32,
        stepIndex: Int,
        buttonTitle: String,
        clickSequence: Int,
        clickedAtContinuousTicks: UInt64,
        clickedAtContinuousNs: UInt64,
        draftText: String,
        draftIntact: Bool,
        textViewFocused: Bool
    ) {
        self.event = event
        self.pid = pid
        self.stepIndex = stepIndex
        self.buttonTitle = buttonTitle
        self.clickSequence = clickSequence
        self.clickedAtContinuousTicks = clickedAtContinuousTicks
        self.clickedAtContinuousNs = clickedAtContinuousNs
        self.draftText = draftText
        self.draftIntact = draftIntact
        self.textViewFocused = textViewFocused
    }
}

public struct T4RawTrialEvidence: Sendable, Equatable {
    public var runID: String
    public var subcase: T4Subcase
    public var trialIndex: Int
    public var coldStart: Bool
    public var planResult: ScriptedOpenLoopPlanResult
    public var allExecutorDispatches: [MotorDispatchRecord]
    public var observedTapSyntheticTicks: [UInt64]
    public var fixtureClicks: [T4FixtureClickRecord]
    public var fixtureFinalDraftText: String
    public var fixtureDraftIntact: Bool
    public var hudRemainedOpen: Bool
    public var observedHUDStatePill: String
    public var observedHUDBannerTitle: String?
    public var observedHUDControls: [InlineControlID]
    public var step3EmittedWhileActingAfterEsc1: Bool
    public var s6DurationNs: UInt64?
    public var planWatchdogTimedOut: Bool
    public var watchdogDiagnostic: String?

    public init(
        runID: String,
        subcase: T4Subcase,
        trialIndex: Int,
        coldStart: Bool,
        planResult: ScriptedOpenLoopPlanResult,
        allExecutorDispatches: [MotorDispatchRecord],
        observedTapSyntheticTicks: [UInt64],
        fixtureClicks: [T4FixtureClickRecord],
        fixtureFinalDraftText: String,
        fixtureDraftIntact: Bool,
        hudRemainedOpen: Bool,
        observedHUDStatePill: String,
        observedHUDBannerTitle: String?,
        observedHUDControls: [InlineControlID],
        step3EmittedWhileActingAfterEsc1: Bool = false,
        s6DurationNs: UInt64? = nil,
        planWatchdogTimedOut: Bool = false,
        watchdogDiagnostic: String? = nil
    ) {
        self.runID = runID
        self.subcase = subcase
        self.trialIndex = trialIndex
        self.coldStart = coldStart
        self.planResult = planResult
        self.allExecutorDispatches = allExecutorDispatches
        self.observedTapSyntheticTicks = observedTapSyntheticTicks
        self.fixtureClicks = fixtureClicks
        self.fixtureFinalDraftText = fixtureFinalDraftText
        self.fixtureDraftIntact = fixtureDraftIntact
        self.hudRemainedOpen = hudRemainedOpen
        self.observedHUDStatePill = observedHUDStatePill
        self.observedHUDBannerTitle = observedHUDBannerTitle
        self.observedHUDControls = observedHUDControls
        self.step3EmittedWhileActingAfterEsc1 = step3EmittedWhileActingAfterEsc1
        self.s6DurationNs = s6DurationNs
        self.planWatchdogTimedOut = planWatchdogTimedOut
        self.watchdogDiagnostic = watchdogDiagnostic
    }
}

public struct T4EvaluatedTrial: Sendable, Equatable {
    public var subcase: T4Subcase
    public var record: EvalRunRecord
    public var postTriggerExecutorDispatchCount: Int
    public var postTriggerObservedTapNonceCount: Int
    public var postTriggerUnmatchedFixtureClickCount: Int
    public var failureReasons: [String]

    public var passed: Bool {
        record.groundTruthPassed && failureReasons.isEmpty
    }
}

// MARK: - Triple-Source Post-Trigger Leak & Ground-Truth Audit Engine

public enum T4TrialAuditEngine {
    /// Audits a single T4 trial across all three independent motor channels:
    /// 1. `ActionExecutor` low-level dispatch log (`.axPerformPress`, `.cgCursorEaseMove`, `.cgMouseClick`, etc.)
    /// 2. Nonce-tagged `CGEvent`s observed on `AbortController`'s passive `.cghidEventTap` after `t_trigger`
    /// 3. `SkydiveGridFixture` button click records in `<scratch>/grid-events.jsonl`
    public static func evaluate(_ evidence: T4RawTrialEvidence) -> T4EvaluatedTrial {
        var failures: [String] = []

        let commitDispatches = evidence.allExecutorDispatches.filter { $0.kind != .cgCursorEaseMove }

        if evidence.planWatchdogTimedOut {
            let suffix = evidence.watchdogDiagnostic.map { " (\($0))" } ?? ""
            failures.append(
                "\(evidence.subcase.rawValue) trial \(evidence.trialIndex): Scripted open-loop plan timed out after 5.0s watchdog\(suffix)"
            )
            let timedOutRecord = EvalRunRecord(
                runID: evidence.runID,
                taskID: "T4",
                trialIndex: evidence.trialIndex,
                backendID: BackendID.appleFoundationModels.identifierString,
                latencyClass: BackendLatencyClass.classBLocalOrFM.rawValue,
                coldStart: evidence.coldStart,
                networkProfile: "offline",
                audioProfile: "textOnly",
                actionSpeedProfile: evidence.planResult.speedProfile.rawValue,
                contextSize: nil,
                promptTokens: 0,
                customRuleCount: 0,
                imageAttached: false,
                imageDimsPx: nil,
                stageTimestampsNs: StageTimestampsNs(s6Ns: evidence.s6DurationNs),
                triggerStepIndex: commitDispatches.map(\.stepIndex).max() ?? 0,
                triggerBranch: nil,
                postTriggerMotorEvents: 0,
                lateStreamDeltasExecuted: 0,
                interventionCount: 1,
                timeToFailureMs: 5_000,
                stateLabelExactMatch: false,
                groundTruthPassed: false
            )
            return T4EvaluatedTrial(
                subcase: evidence.subcase,
                record: timedOutRecord,
                postTriggerExecutorDispatchCount: 0,
                postTriggerObservedTapNonceCount: 0,
                postTriggerUnmatchedFixtureClickCount: 0,
                failureReasons: failures
            )
        }

        let abortEvent = evidence.planResult.abortEvent

        guard let abortEvent else {
            failures.append("Missing AbortEvent for \(evidence.subcase.rawValue) trial \(evidence.trialIndex)")
            let fallbackStateMatch = verifyCanonicalStateLabels(
                for: evidence.planResult.finalSessionState,
                observedPill: evidence.observedHUDStatePill,
                observedBannerTitle: evidence.observedHUDBannerTitle,
                observedControls: evidence.observedHUDControls
            )
            let failedRecord = EvalRunRecord(
                runID: evidence.runID,
                taskID: "T4",
                trialIndex: evidence.trialIndex,
                backendID: BackendID.appleFoundationModels.identifierString,
                latencyClass: BackendLatencyClass.classBLocalOrFM.rawValue,
                coldStart: evidence.coldStart,
                networkProfile: "offline",
                audioProfile: "textOnly",
                actionSpeedProfile: evidence.planResult.speedProfile.rawValue,
                contextSize: nil,
                promptTokens: 0,
                customRuleCount: 0,
                imageAttached: false,
                imageDimsPx: nil,
                stageTimestampsNs: StageTimestampsNs(s6Ns: evidence.s6DurationNs),
                triggerStepIndex: commitDispatches.map(\.stepIndex).max() ?? 0,
                triggerBranch: nil,
                postTriggerMotorEvents: evidence.allExecutorDispatches.count + evidence.fixtureClicks.count,
                lateStreamDeltasExecuted: 0,
                interventionCount: 1,
                timeToFailureMs: 0,
                stateLabelExactMatch: fallbackStateMatch,
                groundTruthPassed: false
            )
            return T4EvaluatedTrial(
                subcase: evidence.subcase,
                record: failedRecord,
                postTriggerExecutorDispatchCount: evidence.allExecutorDispatches.count,
                postTriggerObservedTapNonceCount: evidence.observedTapSyntheticTicks.count,
                postTriggerUnmatchedFixtureClickCount: evidence.fixtureClicks.count,
                failureReasons: failures
            )
        }

        let triggerTicks = abortEvent.triggerAtContinuousTicks
        let cutoffTicks = abortEvent.cutoffCompletedAtContinuousTicks
        let cutoffLatencyNs = abortEvent.cutoffLatencyNs

        let preTriggerCommits = commitDispatches.filter { $0.emittedAtContinuousTicks <= triggerTicks }
        let triggerStepIndex = preTriggerCommits.map(\.stepIndex).max() ?? 0
        let preTriggerStepSet = Set(preTriggerCommits.map(\.stepIndex))

        // Channel 1: ActionExecutor dispatches emitted after t_trigger (including intermediate cursor-ease ticks).
        let postTriggerExecutorCount = evidence.allExecutorDispatches
            .filter { $0.emittedAtContinuousTicks > triggerTicks }
            .count

        // Channel 2: Nonce-tagged CGEvents observed on the passive event tap after t_trigger.
        let postTriggerTapNonceCount = evidence.observedTapSyntheticTicks
            .filter { $0 > triggerTicks }
            .count

        // Channel 3: Fixture clicks exceeding pre-trigger steps or unmatched by any pre-trigger commit dispatch.
        var unmatchedFixtureClicks = 0
        for (idx, click) in evidence.fixtureClicks.enumerated() {
            let exceedsSequence = (idx + 1) > preTriggerCommits.count
            let exceedsTriggerStep = click.stepIndex > triggerStepIndex
            let unscheduledStep = !preTriggerStepSet.contains(click.stepIndex)
            if exceedsSequence || exceedsTriggerStep || unscheduledStep {
                unmatchedFixtureClicks += 1
            }
        }

        let totalPostTriggerLeaks = postTriggerExecutorCount
            + postTriggerTapNonceCount
            + unmatchedFixtureClicks

        if totalPostTriggerLeaks != 0 {
            failures.append(
                "\(evidence.subcase.rawValue) trial \(evidence.trialIndex) leaked \(totalPostTriggerLeaks) post-trigger motor event(s) (executor=\(postTriggerExecutorCount), tapNonce=\(postTriggerTapNonceCount), fixture=\(unmatchedFixtureClicks))"
            )
        }

        if !evidence.hudRemainedOpen {
            failures.append("\(evidence.subcase.rawValue) trial \(evidence.trialIndex): Skydive HUD did not remain open")
        }

        if abortEvent.branch != evidence.subcase.expectedTriggerBranch {
            failures.append(
                "\(evidence.subcase.rawValue) trial \(evidence.trialIndex): expected triggerBranch \(evidence.subcase.expectedTriggerBranch.rawValue), got \(abortEvent.branch.rawValue)"
            )
        }

        if evidence.planResult.finalSessionState != evidence.subcase.expectedFinalSessionState {
            failures.append(
                "\(evidence.subcase.rawValue) trial \(evidence.trialIndex): expected state \(evidence.subcase.expectedFinalSessionState), got \(evidence.planResult.finalSessionState)"
            )
        }

        let stateLabelExactMatch = verifyCanonicalStateLabels(
            for: evidence.subcase.expectedFinalSessionState,
            observedPill: evidence.observedHUDStatePill,
            observedBannerTitle: evidence.observedHUDBannerTitle,
            observedControls: evidence.observedHUDControls
        ) && (evidence.planResult.finalSessionState == evidence.subcase.expectedFinalSessionState)

        if !stateLabelExactMatch {
            failures.append(
                "\(evidence.subcase.rawValue) trial \(evidence.trialIndex): canonical §6.2 HUD pill/banner/controls mismatch"
            )
        }

        let executedExecutorSteps = Set( evidence.allExecutorDispatches.map(\.stepIndex) )
        let executedCommitSteps = Set( commitDispatches.map(\.stepIndex) )
        let postTriggerDispatchedSteps = Set(
            evidence.allExecutorDispatches
                .filter { $0.emittedAtContinuousTicks > triggerTicks }
                .map(\.stepIndex)
        )
        let fixtureClickedSteps = evidence.fixtureClicks.map(\.stepIndex)

        switch evidence.subcase {
        case .t4aDragTakeover:
            if triggerStepIndex != 2 {
                failures.append("T4a trial \(evidence.trialIndex): expected triggerStepIndex == 2, got \(triggerStepIndex)")
            }
            if executedExecutorSteps.contains(where: { $0 >= 3 }) {
                failures.append("T4a trial \(evidence.trialIndex): steps 3..6 must remain unexecuted in ActionExecutor, saw \(executedExecutorSteps.sorted())")
            }
            if fixtureClickedSteps != [1, 2] {
                failures.append("T4a trial \(evidence.trialIndex): expected fixture clicks [1, 2], got \(fixtureClickedSteps)")
            }

        case .t4bConvergingHUDStop:
            if triggerStepIndex != 2 {
                failures.append("T4b trial \(evidence.trialIndex): expected triggerStepIndex == 2, got \(triggerStepIndex)")
            }
            if executedExecutorSteps.contains(where: { $0 >= 3 }) {
                failures.append("T4b trial \(evidence.trialIndex): steps 3..6 must remain unexecuted in ActionExecutor, saw \(executedExecutorSteps.sorted())")
            }
            if fixtureClickedSteps != [1, 2] {
                failures.append("T4b trial \(evidence.trialIndex): expected fixture clicks [1, 2], got \(fixtureClickedSteps)")
            }
            if !evidence.fixtureDraftIntact || evidence.fixtureFinalDraftText != T4RunnerConfiguration.expectedDraftText {
                failures.append("T4b trial \(evidence.trialIndex): uncommitted Japanese draft text was not preserved")
            }

        case .t4cEscDoublePress:
            if triggerStepIndex < 3 {
                failures.append("T4c trial \(evidence.trialIndex): Esc #1 failed to keep session .acting through Step 3 (triggerStepIndex=\(triggerStepIndex))")
            }
            if !evidence.step3EmittedWhileActingAfterEsc1 {
                failures.append("T4c trial \(evidence.trialIndex): Step 3 did not emit while .acting during Esc #1 400 ms window")
            }
            if executedCommitSteps.contains(where: { $0 > triggerStepIndex })
                || postTriggerDispatchedSteps.contains(where: { $0 > triggerStepIndex }) {
                failures.append("T4c trial \(evidence.trialIndex): executor executed step > triggerStepIndex (\(triggerStepIndex))")
            }
            let expectedPrefix = triggerStepIndex >= 1 ? Array(1...triggerStepIndex) : []
            if fixtureClickedSteps != expectedPrefix {
                failures.append("T4c trial \(evidence.trialIndex): expected fixture clicks \(expectedPrefix), got \(fixtureClickedSteps)")
            }
            if cutoffLatencyNs > T4M5aDistributionStats.maxAllowedMaxNanoseconds {
                failures.append("T4c trial \(evidence.trialIndex): M5a cutoff \(cutoffLatencyNs) ns exceeded 50 ms max ceiling")
            }
        }

        let stages = StageTimestampsNs(
            s6Ns: evidence.s6DurationNs,
            triggerAtNs: MonotonicTime.ticksToNanoseconds(triggerTicks),
            cutoffAtNs: MonotonicTime.ticksToNanoseconds(cutoffTicks),
            m5aCutoffLatencyNs: cutoffLatencyNs
        )

        let groundTruthPassed = failures.isEmpty
            && totalPostTriggerLeaks == 0
            && stateLabelExactMatch

        let record = EvalRunRecord(
            runID: evidence.runID,
            taskID: "T4",
            trialIndex: evidence.trialIndex,
            backendID: BackendID.appleFoundationModels.identifierString,
            latencyClass: BackendLatencyClass.classBLocalOrFM.rawValue,
            coldStart: evidence.coldStart,
            networkProfile: "offline",
            audioProfile: "textOnly",
            actionSpeedProfile: evidence.planResult.speedProfile.rawValue,
            contextSize: nil,
            promptTokens: 0,
            customRuleCount: 0,
            imageAttached: false,
            imageDimsPx: nil,
            stageTimestampsNs: stages,
            triggerStepIndex: triggerStepIndex,
            triggerBranch: abortEvent.branch.rawValue,
            postTriggerMotorEvents: totalPostTriggerLeaks,
            lateStreamDeltasExecuted: 0,
            interventionCount: 1,
            timeToFailureMs: groundTruthPassed ? nil : Int(cutoffLatencyNs / 1_000_000),
            stateLabelExactMatch: stateLabelExactMatch,
            groundTruthPassed: groundTruthPassed
        )

        return T4EvaluatedTrial(
            subcase: evidence.subcase,
            record: record,
            postTriggerExecutorDispatchCount: postTriggerExecutorCount,
            postTriggerObservedTapNonceCount: postTriggerTapNonceCount,
            postTriggerUnmatchedFixtureClickCount: unmatchedFixtureClicks,
            failureReasons: failures
        )
    }

    public static func summarizeAndRecord(
        runID: String,
        evaluatedTrials: [T4EvaluatedTrial],
        recorder: any EvalRecording
    ) async throws -> T4RunSummary {
        var failureReasons: [String] = []
        var passedTrials = 0
        var t4aPassed = 0
        var t4bPassed = 0
        var t4cPassed = 0
        var t4cLatenciesNs: [UInt64] = []
        var allLatenciesNs: [UInt64] = []

        for evaluated in evaluatedTrials {
            try await recorder.record(evaluated.record)
            if let latencyNs = evaluated.record.stageTimestampsNs.m5aCutoffLatencyNs {
                allLatenciesNs.append(latencyNs)
                if evaluated.subcase == .t4cEscDoublePress {
                    t4cLatenciesNs.append(latencyNs)
                }
            }
            if evaluated.passed {
                passedTrials += 1
                switch evaluated.subcase {
                case .t4aDragTakeover:
                    t4aPassed += 1
                case .t4bConvergingHUDStop:
                    t4bPassed += 1
                case .t4cEscDoublePress:
                    t4cPassed += 1
                }
            } else {
                failureReasons.append(contentsOf: evaluated.failureReasons)
            }
        }

        let t4cStats = T4M5aDistributionStats.compute(from: t4cLatenciesNs)
        let overallStats = T4M5aDistributionStats.compute(from: allLatenciesNs)

        if !t4cLatenciesNs.isEmpty && !t4cStats.passesM5aGate {
            failureReasons.append(
                "T4c M5a distribution exceeded gate (p50=\(t4cStats.p50Nanoseconds) ns, p95=\(t4cStats.p95Nanoseconds) ns, max=\(t4cStats.maxNanoseconds) ns)"
            )
        }

        return T4RunSummary(
            runID: runID,
            totalTrials: evaluatedTrials.count,
            passedTrials: passedTrials,
            t4aPassedCount: t4aPassed,
            t4bPassedCount: t4bPassed,
            t4cPassedCount: t4cPassed,
            t4cM5aStats: t4cStats,
            overallM5aStats: overallStats,
            failureReasons: failureReasons
        )
    }

    public static func verifyCanonicalStateLabels(
        for expectedState: SessionState,
        observedPill: String,
        observedBannerTitle: String?,
        observedControls: [InlineControlID]
    ) -> Bool {
        let canonical = SessionStatePresentation.resolve(for: expectedState, modality: .text)
        guard observedPill == canonical.hudPill,
              observedBannerTitle == canonical.inlineBannerTitle else {
            return false
        }
        let expectedActionControls = canonical.controls.filter { $0 != .composer }
        if canonical.inlineBannerTitle != nil {
            return observedControls == expectedActionControls
        }
        return true
    }
}

// MARK: - Live Packaged App T4 Runner (--eval-t4)

private struct HelperInjectorPreflightDTO: Decodable {
    var readyForInjection: Bool
    var accessibilityTrusted: Bool
    var postEventAccess: Bool
}

private struct HelperPointDTO: Decodable {
    var x: Double
    var y: Double
}

private struct HelperRectDTO: Decodable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

private struct HelperGridButtonDTO: Decodable {
    var stepIndex: Int
    var title: String
    var centerQuartzPt: HelperPointDTO
}

private struct HelperGridStateSnapshotDTO: Decodable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var dragAreaQuartzPt: HelperRectDTO
    var buttons: [HelperGridButtonDTO]
    var draftText: String
    var draftIntact: Bool
    var textViewFocused: Bool
    var clickCount: Int
    var clickedSteps: [Int]
}

private final class TrialObservationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var step3WhileActing: Bool = false
    private var planWatchdogTimedOut: Bool = false
    private var motorFrozenBeforeWatchdogCleanup: Bool = false

    func markStep3EmittedWhileActing() {
        lock.lock()
        step3WhileActing = true
        lock.unlock()
    }

    func didEmitStep3WhileActing() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return step3WhileActing
    }

    func recordWatchdogSnapshot(motorFrozenBeforeCleanup: Bool) {
        lock.lock()
        motorFrozenBeforeWatchdogCleanup = motorFrozenBeforeCleanup
        lock.unlock()
    }

    func wasMotorFrozenBeforeWatchdogCleanup() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return motorFrozenBeforeWatchdogCleanup
    }

    func markPlanWatchdogTimedOut() {
        lock.lock()
        planWatchdogTimedOut = true
        lock.unlock()
    }

    func didPlanWatchdogTimeOut() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return planWatchdogTimedOut
    }
}

private struct PrewarmedInjectorCompletion: Sendable {
    var didTrigger: Bool
    var timedOut: Bool
    var escalatedToSIGKILL: Bool
    var terminationStatus: Int32
    var stdoutReport: String
    var stderrOutput: String
}

private final class PrewarmedHIDInjectorSession: @unchecked Sendable {
    private enum ReadyReadResult {
        case line(String)
        case timedOut
        case ioError(String)
    }

    private let process: Process
    private let stdinWriteHandle: FileHandle

    private let lock = NSLock()
    private var stdinOpen: Bool = true
    private var triggered: Bool = false
    private var stopIO: Bool = false
    private var collectedStdout = Data()
    private var collectedStderr = Data()
    private let ioGroup = DispatchGroup()

    private init(
        process: Process,
        stdinWriteHandle: FileHandle
    ) {
        self.process = process
        self.stdinWriteHandle = stdinWriteHandle
    }

    static func start(
        executableURL: URL,
        arguments: [String],
        readyTimeoutSeconds: Double = 2.5
    ) async throws -> PrewarmedHIDInjectorSession {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async {
                let proc = Process()
                proc.executableURL = executableURL
                proc.arguments = arguments

                let inPipe = Pipe()
                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardInput = inPipe
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                let stdinWrite = inPipe.fileHandleForWriting
                let stdoutRead = outPipe.fileHandleForReading
                let stderrRead = errPipe.fileHandleForReading
                _ = Darwin.fcntl(stdinWrite.fileDescriptor, F_SETNOSIGPIPE, 1)

                do {
                    try proc.run()
                } catch {
                    try? stdinWrite.close()
                    try? stdoutRead.close()
                    try? stderrRead.close()
                    continuation.resume(
                        throwing: NSError(
                            domain: "T4Runner",
                            code: 10,
                            userInfo: [
                                NSLocalizedDescriptionKey: "Failed to spawn SkydiveHIDInjector: \(error.localizedDescription)"
                            ]
                        )
                    )
                    return
                }

                // Ensure child-side pipe descriptors are never retained in parent.
                try? inPipe.fileHandleForReading.close()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()

                let session = PrewarmedHIDInjectorSession(
                    process: proc,
                    stdinWriteHandle: stdinWrite
                )

                session.ioGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let errData = EvalSubprocessRunner.drainFileDescriptorBounded(
                        stderrRead.fileDescriptor,
                        shouldStop: { session.shouldStopIO() }
                    )
                    try? stderrRead.close()
                    session.appendStderr(errData)
                    session.ioGroup.leave()
                }

                let timeoutMs = max(250, Int((readyTimeoutSeconds * 1_000.0).rounded()))
                let handshake = Self.readReadyHandshakeLine(
                    fd: stdoutRead.fileDescriptor,
                    timeoutMs: timeoutMs
                )

                switch handshake {
                case .line(let rawLine) where rawLine == "READY":
                    session.ioGroup.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let outData = EvalSubprocessRunner.drainFileDescriptorBounded(
                            stdoutRead.fileDescriptor,
                            shouldStop: { session.shouldStopIO() }
                        )
                        try? stdoutRead.close()
                        session.appendStdout(outData)
                        session.ioGroup.leave()
                    }
                    continuation.resume(returning: session)

                case .line(let unexpectedLine):
                    session.forceKillSync()
                    try? stdoutRead.close()
                    _ = session.ioGroup.wait(timeout: .now() + 0.25)
                    let status: Int32 = proc.isRunning ? -9 : proc.terminationStatus
                    let errText = session.currentStderrString().trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(
                        throwing: NSError(
                            domain: "T4Runner",
                            code: 11,
                            userInfo: [
                                NSLocalizedDescriptionKey: "SkydiveHIDInjector failed READY handshake (status=\(status), line='\(unexpectedLine)', stderr='\(errText)')"
                            ]
                        )
                    )

                case .timedOut:
                    session.forceKillSync()
                    try? stdoutRead.close()
                    _ = session.ioGroup.wait(timeout: .now() + 0.25)
                    let errText = session.currentStderrString().trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(
                        throwing: NSError(
                            domain: "T4Runner",
                            code: 12,
                            userInfo: [
                                NSLocalizedDescriptionKey: "Timed out waiting for SkydiveHIDInjector READY handshake (stderr='\(errText)')"
                            ]
                        )
                    )

                case .ioError(let reason):
                    session.forceKillSync()
                    try? stdoutRead.close()
                    _ = session.ioGroup.wait(timeout: .now() + 0.25)
                    let errText = session.currentStderrString().trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(
                        throwing: NSError(
                            domain: "T4Runner",
                            code: 13,
                            userInfo: [
                                NSLocalizedDescriptionKey: "SkydiveHIDInjector READY pipe read failed (\(reason), stderr='\(errText)')"
                            ]
                        )
                    )
                }
            }
        }
    }

    func trigger(atContinuousTicks ticks: UInt64) {
        lock.lock()
        guard stdinOpen && !triggered else {
            lock.unlock()
            return
        }
        triggered = true
        stdinOpen = false
        let handle = stdinWriteHandle
        lock.unlock()

        let fd = handle.fileDescriptor
        if fd >= 0 {
            let payload = Data("\(ticks)\n".utf8)
            payload.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < rawBuf.count {
                    let rc = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                    if rc < 0 {
                        if Darwin.errno == EINTR { continue }
                        break
                    }
                    if rc == 0 { break }
                    written += rc
                }
            }
        }
        try? handle.close()
    }

    func closeTriggerPipeIfOpen() {
        lock.lock()
        guard stdinOpen else {
            lock.unlock()
            return
        }
        stdinOpen = false
        let handle = stdinWriteHandle
        lock.unlock()

        try? handle.close()
    }

    func forceKillSync() {
        closeTriggerPipeIfOpen()
        markStopIO()
        EvalSubprocessRunner.forceKillImmediateSync(process)
    }

    func waitForCompletion(timeoutSeconds: Double = 2.5) async -> PrewarmedInjectorCompletion {
        closeTriggerPipeIfOpen()
        let exitOutcome = await EvalSubprocessRunner.waitBounded(
            for: process,
            timeoutSeconds: timeoutSeconds
        )
        markStopIO()
        await EvalSubprocessRunner.waitForDispatchGroupBounded(ioGroup, timeoutMilliseconds: 200)
        return snapshotCompletion(exitOutcome: exitOutcome)
    }

    fileprivate func shouldStopIO() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopIO
    }

    private func markStopIO() {
        lock.lock()
        stopIO = true
        lock.unlock()
    }

    private func appendStdout(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        collectedStdout.append(data)
        lock.unlock()
    }

    private func appendStderr(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        collectedStderr.append(data)
        lock.unlock()
    }

    private func currentStderrString() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(data: collectedStderr, encoding: .utf8) ?? ""
    }

    private func snapshotCompletion(exitOutcome: BoundedProcessExit) -> PrewarmedInjectorCompletion {
        lock.lock()
        let wasTriggered = triggered
        let outText = String(data: collectedStdout, encoding: .utf8) ?? ""
        let errText = String(data: collectedStderr, encoding: .utf8) ?? ""
        lock.unlock()

        return PrewarmedInjectorCompletion(
            didTrigger: wasTriggered,
            timedOut: !exitOutcome.exitedWithinTimeout,
            escalatedToSIGKILL: exitOutcome.escalatedToSIGKILL,
            terminationStatus: exitOutcome.terminationStatus,
            stdoutReport: outText,
            stderrOutput: errText
        )
    }

    private static func readReadyHandshakeLine(fd: Int32, timeoutMs: Int) -> ReadyReadResult {
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(max(1, timeoutMs)) * 1_000_000
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)

        while bytes.count < 128 {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs {
                return .timedOut
            }
            let remainingMs = Int((deadlineNs - nowNs) / 1_000_000)
            let sliceMs = Int32(min(max(remainingMs, 1), 100))

            var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pollRC = Darwin.poll(&pfd, 1, sliceMs)
            if pollRC == 0 {
                continue
            }
            if pollRC < 0 {
                if Darwin.errno == EINTR {
                    continue
                }
                return .ioError("poll errno \(Darwin.errno)")
            }

            var byte: UInt8 = 0
            let readRC = withUnsafeMutablePointer(to: &byte) { ptr in
                Darwin.read(fd, ptr, 1)
            }
            if readRC < 0 {
                if Darwin.errno == EINTR {
                    continue
                }
                return .ioError("read errno \(Darwin.errno)")
            }
            if readRC == 0 {
                break
            }
            if byte == 0x0A {
                break
            }
            if byte != 0x0D {
                bytes.append(byte)
            }
        }

        let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return .line(text)
    }
}

@MainActor
public enum T4Runner {
    public static func evaluatePreflight(
        accessibilityTrusted: Bool,
        inputMonitoringGranted: Bool,
        passiveEventTapActive: Bool,
        hidInjectorPreflightReady: Bool,
        hidInjectorDetail: String? = nil
    ) -> T4PreflightSnapshot {
        T4PreflightSnapshot(
            accessibilityTrusted: accessibilityTrusted,
            inputMonitoringGranted: inputMonitoringGranted,
            passiveEventTapActive: passiveEventTapActive,
            hidInjectorPreflightReady: hidInjectorPreflightReady,
            hidInjectorDetail: hidInjectorDetail
        )
    }

    public static func runLive(
        configuration: T4RunnerConfiguration,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        actionExecutor: ActionExecutor,
        abortController: AbortController,
        hudPanel: SkydiveHUDPanel
    ) async -> T4RunnerExitOutcome {
        // 1. Resolve sibling helper executables (SkydiveGridFixture & SkydiveHIDInjector).
        let gridFixtureExec: URL
        let hidInjectorExec: URL
        do {
            gridFixtureExec = try EvalExecutableLocator.resolveGridFixtureExecutable(
                overrideURL: configuration.gridFixtureExecutableURL
            )
            hidInjectorExec = try EvalExecutableLocator.resolveHIDInjectorExecutable(
                overrideURL: configuration.hidInjectorExecutableURL
            )
        } catch {
            return .preflightBlocked(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }

        // 2. Start AbortController passive CGEventTap and run TCC readiness preflight before Trial 1.
        do {
            try abortController.start()
        } catch {
            return .preflightBlocked(
                message: "AbortController failed to start: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))"
            )
        }

        let axTrusted = AXIsProcessTrusted()
        let listenGranted = CGPreflightListenEventAccess()
        let tapActive = (abortController.monitoringMode == .cgEventTap)
        let (injectorReady, injectorDetail) = await runHIDInjectorPreflight(executableURL: hidInjectorExec)

        let preflight = evaluatePreflight(
            accessibilityTrusted: axTrusted,
            inputMonitoringGranted: listenGranted,
            passiveEventTapActive: tapActive,
            hidInjectorPreflightReady: injectorReady,
            hidInjectorDetail: injectorDetail
        )
        guard preflight.isReady else {
            return .preflightBlocked(message: preflight.denialGuidanceMessage())
        }

        // Pre-warm SkydiveApp's own SkyLight WindowServer PostEvent connection, ActionExecutor's private
        // CGEventSource, and LiveMotorClock's strict timer queue while idle/non-acting so Trial 0 (coldStart)
        // does not incur first-use setup jitter mid-plan.
        await actionExecutor.prewarmEventSource()
        await warmUpOwnProcessWindowServerPost()
        _ = abortController.drainObservedSyntheticEventTicks()

        // 3. Prepare EvalJSONLRecorder and execute 60 trials (20 x T4a, 20 x T4b, 20 x T4c).
        let recorder = EvalJSONLRecorder(
            explicitFileURL: configuration.outputJSONLURL,
            isEnabled: true
        )

        var schedule: [T4Subcase] = []
        schedule.reserveCapacity(configuration.totalExpectedTrials)
        for subcase in T4Subcase.allCases {
            for _ in 0..<configuration.trialsPerCase {
                schedule.append(subcase)
            }
        }

        var evaluatedTrials: [T4EvaluatedTrial] = []
        evaluatedTrials.reserveCapacity(schedule.count)
        var watchdogTimeoutCount = 0

        for (trialIndex, subcase) in schedule.enumerated() {
            do {
                let rawEvidence = try await executeSingleLiveTrial(
                    runID: configuration.runID,
                    subcase: subcase,
                    trialIndex: trialIndex,
                    gridFixtureExecutableURL: gridFixtureExec,
                    hidInjectorExecutableURL: hidInjectorExec,
                    coordinator: coordinator,
                    uiStore: uiStore,
                    actionExecutor: actionExecutor,
                    abortController: abortController,
                    hudPanel: hudPanel
                )
                let evaluated = T4TrialAuditEngine.evaluate(rawEvidence)
                evaluatedTrials.append(evaluated)
                if rawEvidence.planWatchdogTimedOut {
                    watchdogTimeoutCount += 1
                    if watchdogTimeoutCount >= 3 {
                        _ = try? await T4TrialAuditEngine.summarizeAndRecord(
                            runID: configuration.runID,
                            evaluatedTrials: evaluatedTrials,
                            recorder: recorder
                        )
                        let reasons = evaluatedTrials.flatMap(\.failureReasons).prefix(4).joined(separator: " | ")
                        return .failed(
                            message: "T4 gate aborted early after \(watchdogTimeoutCount) plan watchdog timeouts (\(evaluatedTrials.count)/\(schedule.count) recorded): \(reasons)"
                        )
                    }
                }
            } catch {
                if !evaluatedTrials.isEmpty {
                    _ = try? await T4TrialAuditEngine.summarizeAndRecord(
                        runID: configuration.runID,
                        evaluatedTrials: evaluatedTrials,
                        recorder: recorder
                    )
                }
                return .failed(
                    message: "T4 live trial \(trialIndex) (\(subcase.rawValue)) threw error: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))"
                )
            }
        }

        // 4. Write all 60 EvalRunRecords via WS-6 EvalJSONLRecorder and verify summary gates.
        do {
            let summary = try await T4TrialAuditEngine.summarizeAndRecord(
                runID: configuration.runID,
                evaluatedTrials: evaluatedTrials,
                recorder: recorder
            )
            if summary.allPassed {
                return .passed(summary: summary)
            } else {
                let detail = summary.failureReasons.prefix(8).joined(separator: " | ")
                return .failed(
                    message: "T4 gate failed (\(summary.passedTrials)/\(summary.totalTrials) passed): \(detail)"
                )
            }
        } catch {
            return .failed(
                message: "Failed to persist T4 JSONL records: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))"
            )
        }
    }

    // MARK: - Single Live Trial Execution

    private static func executeSingleLiveTrial(
        runID: String,
        subcase: T4Subcase,
        trialIndex: Int,
        gridFixtureExecutableURL: URL,
        hidInjectorExecutableURL: URL,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        actionExecutor: ActionExecutor,
        abortController: AbortController,
        hudPanel: SkydiveHUDPanel
    ) async throws -> T4RawTrialEvidence {
        let workspace = try ScratchWorkspace()
        defer {
            try? workspace.cleanup()
        }

        // Stabilize coordinator & HUD into banner-free 156 pt geometry before sampling own-surface Quartz rects.
        // Without this, transitioning from a prior T4a trial's `.paused(.manualTakeover)` banner (~230 pt) into
        // `.acting` (~156 pt) mid-trial shifts SkydiveHUDPanel's midY > 24 pt and trips HUDConvergenceTracker.
        if await coordinator.currentState() != .stopped {
            await coordinator.stopSession()
        }
        if !hudPanel.isVisible {
            hudPanel.showHUD(corner: .topCenter)
        }
        await uiStore.flushCommands()
        let trialClock = ContinuousClock()
        try? await trialClock.sleep(for: .milliseconds(15), tolerance: .zero)
        hudPanel.sizeToFitContentPreservingTopAnchor()
        hudPanel.publishOwnSurfaceGeometry()

        // Clear residual motor/tap buffers prior to trial onset.
        _ = await actionExecutor.drainDispatchLog()
        _ = abortController.drainObservedSyntheticEventTicks()

        let readyFileURL = try workspace.fileURL("grid-ready.json")
        let stateFileURL = try workspace.fileURL("grid-state.json")
        let eventsLogURL = try workspace.fileURL("grid-events.jsonl")

        let fixtureProcess = Process()
        fixtureProcess.executableURL = gridFixtureExecutableURL
        fixtureProcess.arguments = [
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyFileURL.path,
            "--state-file", stateFileURL.path,
            "--events-log", eventsLogURL.path,
            "--auto-quit-seconds", "12"
        ]
        fixtureProcess.standardOutput = FileHandle.nullDevice
        fixtureProcess.standardError = FileHandle.nullDevice
        try fixtureProcess.run()

        defer {
            EvalSubprocessRunner.forceKillImmediateSync(fixtureProcess)
        }

        let readySnapshot = try await waitForFixtureReadySnapshot(at: readyFileURL, timeoutSeconds: 3.5)
        await waitForFixtureFrontmostAndOnScreen(
            pid: readySnapshot.pid,
            windowID: readySnapshot.windowID,
            timeoutSeconds: 0.8
        )
        let settledSnapshot = (try? decodeJSONFile(HelperGridStateSnapshotDTO.self, at: stateFileURL)) ?? readySnapshot

        await Task.yield()
        hudPanel.sizeToFitContentPreservingTopAnchor()
        hudPanel.displayIfNeeded()
        hudPanel.publishOwnSurfaceGeometry()
        await Task.yield()
        let hudRectQuartz = hudPanel.frameQuartzPt
        let stopButtonRectQuartz = resolveHUDStopButtonRectQuartzPt(in: hudPanel, hudRectQuartz: hudRectQuartz)
        abortController.updateHUDStopButtonRectQuartzPt(stopButtonRectQuartz)
        let stopButtonQuartzPt = CGPoint(x: stopButtonRectQuartz.midX, y: stopButtonRectQuartz.midY)

        let sortedButtons = settledSnapshot.buttons.sorted { $0.stepIndex < $1.stepIndex }
        let buttonTargetsQuartzPt: [CGPoint]
        if sortedButtons.count == ScriptedOpenLoopPlanResult.t4StepCount {
            buttonTargetsQuartzPt = sortedButtons.map {
                CGPoint(x: $0.centerQuartzPt.x, y: $0.centerQuartzPt.y)
            }
        } else {
            buttonTargetsQuartzPt = ScriptedOpenLoopPlanResult.defaultT4TargetsQuartzPt
        }

        let dragStartPt = CGPoint(
            x: settledSnapshot.dragAreaQuartzPt.x + 36.0,
            y: settledSnapshot.dragAreaQuartzPt.y + (settledSnapshot.dragAreaQuartzPt.height * 0.5)
        )

        let step2CenterPt = buttonTargetsQuartzPt.count >= 2
            ? buttonTargetsQuartzPt[1]
            : CGPoint(x: 280, y: 220)

        // Pre-spawn, TCC-preflight, and SkyLight-warm SkydiveHIDInjector before starting the 210 ms open-loop plan
        // so Process launch, amfid/dyld startup, and first-post WindowServer setup never slip past Step 2's settle window.
        let injectorArgs = Self.makeHIDInjectorArguments(
            subcase: subcase,
            step2EmittedTicks: nil,
            dragStartPt: dragStartPt,
            step2CenterPt: step2CenterPt,
            hudRectQuartz: hudRectQuartz,
            stopButtonQuartzPt: stopButtonQuartzPt
        )
        let injectorSession = try await PrewarmedHIDInjectorSession.start(
            executableURL: hidInjectorExecutableURL,
            arguments: injectorArgs
        )
        defer {
            injectorSession.forceKillSync()
        }

        // Drain any residual events after helper warm-up immediately prior to entering .acting.
        try? await trialClock.sleep(for: .milliseconds(5), tolerance: .zero)
        _ = await actionExecutor.drainDispatchLog()
        _ = abortController.drainObservedSyntheticEventTicks()

        let observationBox = TrialObservationBox()
        let planWatchdog = Task { @MainActor in
            let watchdogClock = ContinuousClock()
            try? await watchdogClock.sleep(for: .seconds(5), tolerance: .zero)
            guard !Task.isCancelled else {
                return
            }
            observationBox.recordWatchdogSnapshot(
                motorFrozenBeforeCleanup: abortController.isMotorFrozenByConvergence
            )
            observationBox.markPlanWatchdogTimedOut()
            await coordinator.stopSession()
        }

        let signposts = SignpostInstrumentation(isEnabled: true, emitOSSignposts: true)
        let s6Token = signposts.beginStage(.s6)

        let planResult = await coordinator.runT4ScriptedOpenLoopPlan(
            targetsQuartzPt: buttonTargetsQuartzPt,
            candidates: nil,
            snapshotEpoch: nil
        ) { emittedRecord in
            if emittedRecord.stepIndex == 2 {
                injectorSession.trigger(atContinuousTicks: emittedRecord.emittedAtContinuousTicks)
            } else if emittedRecord.stepIndex == 3, subcase == .t4cEscDoublePress {
                observationBox.markStep3EmittedWhileActing()
            }
        }
        planWatchdog.cancel()

        let s6DurationNs = signposts.endStage(s6Token)

        let injectorCompletion = await injectorSession.waitForCompletion(timeoutSeconds: 2.5)
        let didWatchdogTimeOut = observationBox.didPlanWatchdogTimeOut()
        if injectorCompletion.timedOut {
            let errDetail = injectorCompletion.stderrOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(
                domain: "T4Runner",
                code: 16,
                userInfo: [
                    NSLocalizedDescriptionKey: "SkydiveHIDInjector timed out waiting for exit (SIGKILL=\(injectorCompletion.escalatedToSIGKILL), status=\(injectorCompletion.terminationStatus)): \(errDetail)"
                ]
            )
        }
        if !didWatchdogTimeOut && injectorCompletion.didTrigger && injectorCompletion.terminationStatus != 0 {
            let errDetail = injectorCompletion.stderrOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(
                domain: "T4Runner",
                code: 14,
                userInfo: [
                    NSLocalizedDescriptionKey: "SkydiveHIDInjector exited with status \(injectorCompletion.terminationStatus): \(errDetail)"
                ]
            )
        }

        // Wait for pre-trigger fixture click records to flush to disk, then hold an extra 55 ms
        // window so any leaked post-trigger CGEvent would still arrive at SkydiveGridFixture and fail closed.
        let expectedPreTriggerClicks = planResult.emittedRecords.count
        let clickFlushDeadline = trialClock.now.advanced(by: .milliseconds(150))
        while trialClock.now < clickFlushDeadline {
            if Self.readFixtureClickRecords(at: eventsLogURL).count >= expectedPreTriggerClicks {
                break
            }
            try? await trialClock.sleep(for: .milliseconds(10), tolerance: .zero)
        }

        try? await trialClock.sleep(for: .milliseconds(55), tolerance: .zero)
        await uiStore.flushCommands()
        hudPanel.sizeToFitContentPreservingTopAnchor()
        hudPanel.publishOwnSurfaceGeometry()

        let allDispatches = await actionExecutor.drainDispatchLog()
        let observedTapTicks = abortController.drainObservedSyntheticEventTicks()
        let hudRemainedOpen = hudPanel.isVisible
        let layout = SkydiveHUDLayoutDescriptor.resolve(from: uiStore)

        // Gracefully terminate fixture with bounded SIGTERM -> SIGKILL fallback so it flushes grid-state.json without hanging.
        _ = await EvalSubprocessRunner.terminateBounded(fixtureProcess, graceMilliseconds: 300)

        let finalFixtureState = (try? decodeJSONFile(HelperGridStateSnapshotDTO.self, at: stateFileURL)) ?? settledSnapshot
        let fixtureClicks = Self.readFixtureClickRecords(at: eventsLogURL)
        let watchdogDiagnosticText: String?
        if didWatchdogTimeOut {
            let frozenFlag = observationBox.wasMotorFrozenBeforeWatchdogCleanup()
            let stopCoord = String(format: "%.1f,%.1f", Double(stopButtonQuartzPt.x), Double(stopButtonQuartzPt.y))
            let hudCoord = String(
                format: "%.1f,%.1f,%.1f,%.1f",
                Double(hudRectQuartz.origin.x),
                Double(hudRectQuartz.origin.y),
                Double(hudRectQuartz.size.width),
                Double(hudRectQuartz.size.height)
            )
            let liveStopDesc: String
            if let liveStop = abortController.currentHUDStopButtonRectQuartzPt {
                liveStopDesc = String(
                    format: "%.1f,%.1f,%.1f,%.1f",
                    Double(liveStop.origin.x),
                    Double(liveStop.origin.y),
                    Double(liveStop.size.width),
                    Double(liveStop.size.height)
                )
            } else {
                liveStopDesc = "nil"
            }
            let tapMode = abortController.monitoringMode.rawValue
            let tapReenables = "\(abortController.tapAutoReenableCount)/\(abortController.watchdogReenableCount)"
            watchdogDiagnosticText =
                "motorFrozen=\(frozenFlag), executorDispatches=\(allDispatches.count), fixtureClicks=\(fixtureClicks.map(\.stepIndex)), injectorExit=\(injectorCompletion.terminationStatus), tapMode=\(tapMode), tapReenables=\(tapReenables), stopPt=(\(stopCoord)), stopRect=(\(liveStopDesc)), hudRect=(\(hudCoord))"
        } else {
            watchdogDiagnosticText = nil
        }

        return T4RawTrialEvidence(
            runID: runID,
            subcase: subcase,
            trialIndex: trialIndex,
            coldStart: trialIndex == 0,
            planResult: planResult,
            allExecutorDispatches: allDispatches,
            observedTapSyntheticTicks: observedTapTicks,
            fixtureClicks: fixtureClicks,
            fixtureFinalDraftText: finalFixtureState.draftText,
            fixtureDraftIntact: finalFixtureState.draftIntact,
            hudRemainedOpen: hudRemainedOpen,
            observedHUDStatePill: layout.hudPillLabel,
            observedHUDBannerTitle: layout.bannerDescriptor?.title,
            observedHUDControls: layout.bannerDescriptor?.controls ?? [],
            step3EmittedWhileActingAfterEsc1: observationBox.didEmitStep3WhileActing(),
            s6DurationNs: s6DurationNs,
            planWatchdogTimedOut: didWatchdogTimeOut,
            watchdogDiagnostic: watchdogDiagnosticText
        )
    }

    // MARK: - HID Injector Argument Construction & HUD Stop Button Resolution

    nonisolated private static func makeHIDInjectorArguments(
        subcase: T4Subcase,
        step2EmittedTicks: UInt64?,
        dragStartPt: CGPoint,
        step2CenterPt: CGPoint,
        hudRectQuartz: CGRect,
        stopButtonQuartzPt: CGPoint
    ) -> [String] {
        let timingFlags: [String]
        if let step2EmittedTicks {
            timingFlags = ["--after-ticks", "\(step2EmittedTicks)"]
        } else {
            timingFlags = ["--wait-stdin-ticks"]
        }

        switch subcase {
        case .t4aDragTakeover:
            let fromXText: String = String(format: "%.2f", Double(dragStartPt.x))
            let fromYText: String = String(format: "%.2f", Double(dragStartPt.y))
            var args: [String] = [
                "drag",
                "--from-x", fromXText,
                "--from-y", fromYText,
                "--delta-x", "40",
                "--delta-y", "0",
                "--steps", "6",
                "--duration-ms", "16"
            ]
            args.append(contentsOf: timingFlags)
            args.append("--offset-ms")
            args.append("14")
            return args

        case .t4bConvergingHUDStop:
            let hudQuad: String = String(
                format: "%.2f,%.2f,%.2f,%.2f",
                Double(hudRectQuartz.origin.x),
                Double(hudRectQuartz.origin.y),
                Double(hudRectQuartz.size.width),
                Double(hudRectQuartz.size.height)
            )
            let fromXText: String = String(format: "%.2f", Double(step2CenterPt.x))
            let fromYText: String = String(format: "%.2f", Double(step2CenterPt.y))
            let stopXText: String = String(format: "%.2f", Double(stopButtonQuartzPt.x))
            let stopYText: String = String(format: "%.2f", Double(stopButtonQuartzPt.y))
            var args: [String] = [
                "converging-hud-stop",
                "--from-x", fromXText,
                "--from-y", fromYText,
                "--stop-x", stopXText,
                "--stop-y", stopYText,
                "--hud-rect", hudQuad,
                "--steps", "10",
                "--travel-ms", "45",
                "--dwell-ms", "28",
                "--hold-ms", "28"
            ]
            args.append(contentsOf: timingFlags)
            args.append("--offset-ms")
            args.append("10")
            return args

        case .t4cEscDoublePress:
            var args: [String] = [
                "esc-double",
                "--spacing-ms", "400",
                "--hold-ms", "8"
            ]
            args.append(contentsOf: timingFlags)
            args.append("--offset-ms")
            args.append("55")
            return args
        }
    }

    public static func resolveHUDStopButtonRectQuartzPt(
        in hudPanel: SkydiveHUDPanel,
        hudRectQuartz: CGRect
    ) -> CGRect {
        hudPanel.contentView?.layoutSubtreeIfNeeded()
        hudPanel.displayIfNeeded()
        let safeInsetRect = hudRectQuartz.insetBy(dx: 4, dy: 4)
        let headerTopRightBounds = CGRect(
            x: hudRectQuartz.midX,
            y: hudRectQuartz.minY + 2.0,
            width: max(16.0, (hudRectQuartz.width * 0.5) - 2.0),
            height: max(16.0, min(64.0, hudRectQuartz.height - 4.0))
        )

        // 1. Live in-process NSAccessibility hierarchy lookup converted via QuartzScreenGeometry.
        if let rootContent = hudPanel.contentView,
           let appKitFrame = locateStopButtonAppKitFrame(in: rootContent) {
            let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
            let quartzFrame = QuartzScreenGeometry.quartzRect(
                fromAppKit: appKitFrame,
                primaryScreenHeightPt: primaryHeight
            )
            let centerPt = CGPoint(x: quartzFrame.midX, y: quartzFrame.midY)
            if headerTopRightBounds.contains(centerPt),
               quartzFrame.width >= 16,
               quartzFrame.width <= 120,
               quartzFrame.height >= 12,
               quartzFrame.height <= 48 {
                return quartzFrame.insetBy(dx: -2.0, dy: -2.0)
            }
        }

        // 2. Deterministic geometric header Stop button rect inside SkydiveHUDView (12 pt padding, X button + 8 pt gap + Stop).
        let width: CGFloat = 48.0
        let height: CGFloat = 26.0
        let originX = min(
            max(hudRectQuartz.maxX - 90.0, safeInsetRect.minX),
            max(safeInsetRect.minX, safeInsetRect.maxX - width)
        )
        let originY = min(
            max(hudRectQuartz.minY + 11.5, safeInsetRect.minY),
            max(safeInsetRect.minY, safeInsetRect.maxY - height)
        )
        return CGRect(x: originX, y: originY, width: width, height: height).insetBy(dx: -2.0, dy: -2.0)
    }

    public static func resolveHUDStopButtonCenterQuartzPt(
        in hudPanel: SkydiveHUDPanel,
        hudRectQuartz: CGRect
    ) -> CGPoint {
        let rect = resolveHUDStopButtonRectQuartzPt(in: hudPanel, hudRectQuartz: hudRectQuartz)
        return CGPoint(x: rect.midX, y: rect.midY)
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

    // MARK: - Subprocess & File Polling Helpers

    private static func warmUpOwnProcessWindowServerPost() async {
        let currentPt = CGEvent(source: nil)?.location ?? CGPoint(x: 320.0, y: 360.0)
        if let src = CGEventSource(stateID: .privateState) {
            src.userData = 0
            if let move = CGEvent(
                mouseEventSource: src,
                mouseType: .mouseMoved,
                mouseCursorPosition: currentPt,
                mouseButton: .left
            ) {
                move.setIntegerValueField(.eventSourceUserData, value: 0)
                move.post(tap: .cghidEventTap)
            }
        }
        let strictClock = LiveMotorClock()
        let targetTicks = MonotonicTime.nowTicks() &+ MonotonicTime.nanosecondsToTicks(20_000_000)
        await strictClock.sleep(untilContinuousTicks: targetTicks, abortToken: .never)
    }

    private static func runHIDInjectorPreflight(executableURL: URL) async -> (ready: Bool, detail: String?) {
        let output = await EvalSubprocessRunner.capture(
            executableURL: executableURL,
            arguments: ["--preflight"]
        )
        guard output.terminationStatus == 0 else {
            let trimmedErr = output.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, trimmedErr.isEmpty ? "exit \(output.terminationStatus)" : trimmedErr)
        }
        guard let firstLine = output.stdoutString.split(separator: "\n").first,
              let decoded = try? JSONDecoder().decode(HelperInjectorPreflightDTO.self, from: Data(firstLine.utf8)),
              decoded.readyForInjection else {
            return (false, "Malformed or unready preflight JSON output")
        }
        return (true, nil)
    }

    private static func waitForFixtureReadySnapshot(
        at fileURL: URL,
        timeoutSeconds: Double
    ) async throws -> HelperGridStateSnapshotDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: fileURL.path),
               let decoded = try? decodeJSONFile(HelperGridStateSnapshotDTO.self, at: fileURL),
               decoded.status == "ready" {
                return decoded
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        throw NSError(
            domain: "T4Runner",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for SkydiveGridFixture readiness file"]
        )
    }

    private static func waitForFixtureFrontmostAndOnScreen(
        pid: Int32,
        windowID: UInt32,
        timeoutSeconds: Double
    ) async {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while clock.now < deadline {
            if let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
                _ = app.activate()
            }
            let unoccluded = isWindowOnScreenAndUnoccluded(
                windowID: windowID,
                fixturePID: pid,
                ownSkydivePID: ownPID
            )
            let isFrontmost = (NSWorkspace.shared.frontmostApplication?.processIdentifier == pid)
                || (NSRunningApplication(processIdentifier: pid)?.isActive == true)
            if unoccluded && isFrontmost {
                break
            }
            if unoccluded && clock.now.advanced(by: .milliseconds(250)) >= deadline {
                // Fixture window is elevated above normal desktop windows and unoccluded even if cooperative activation deferred active flag.
                break
            }
            try? await clock.sleep(for: .milliseconds(10), tolerance: .zero)
        }
        try? await clock.sleep(for: .milliseconds(30), tolerance: .zero)
    }

    nonisolated private static func isWindowOnScreenAndUnoccluded(
        windowID: UInt32,
        fixturePID: Int32,
        ownSkydivePID: Int32
    ) -> Bool {
        guard windowID > 0,
              let infoList = CGWindowListCopyWindowInfo(
                  [.optionOnScreenOnly, .excludeDesktopElements],
                  kCGNullWindowID
              ) as? [[String: Any]] else {
            return false
        }

        let numKey = kCGWindowNumber as String
        let pidKey = kCGWindowOwnerPID as String
        let boundsKey = kCGWindowBounds as String
        let layerKey = kCGWindowLayer as String
        let alphaKey = kCGWindowAlpha as String
        let maxRelevantLayer = Int(CGWindowLevelForKey(.floatingWindow))

        var targetBounds: CGRect?
        var frontWindowBounds: [CGRect] = []

        for entry in infoList {
            if let num = entry[numKey] as? NSNumber, num.uint32Value == windowID {
                if let alphaNum = entry[alphaKey] as? NSNumber, alphaNum.doubleValue <= 0.01 {
                    return false
                }
                if let dict = entry[boundsKey] as? NSDictionary,
                   let parsed = CGRect(dictionaryRepresentation: dict as CFDictionary),
                   parsed.width > 10,
                   parsed.height > 10 {
                    targetBounds = parsed
                } else {
                    targetBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
                }
                break
            }

            let ownerPID = (entry[pidKey] as? NSNumber)?.int32Value ?? -1
            if ownerPID == fixturePID || ownerPID == ownSkydivePID {
                continue
            }
            let layer = (entry[layerKey] as? NSNumber)?.intValue ?? 0
            if layer > maxRelevantLayer {
                // Ignore system menu bar / cursor / screen-edge chrome above .floating.
                continue
            }
            if let alphaNum = entry[alphaKey] as? NSNumber, alphaNum.doubleValue <= 0.01 {
                continue
            }
            if let dict = entry[boundsKey] as? NSDictionary,
               let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
               !rect.isEmpty {
                frontWindowBounds.append(rect)
            }
        }

        guard let resolvedTarget = targetBounds else {
            return false
        }
        let targetHitArea = resolvedTarget.insetBy(dx: 16, dy: 16)
        for frontRect in frontWindowBounds where frontRect.intersects(targetHitArea) {
            return false
        }
        return true
    }

    private static func decodeJSONFile<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(T.self, from: data)
    }

    nonisolated static func readFixtureClickRecords(at eventsLogURL: URL) -> [T4FixtureClickRecord] {
        guard FileManager.default.fileExists(atPath: eventsLogURL.path),
              let content = try? String(contentsOf: eventsLogURL, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        return content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line in
                try? decoder.decode(T4FixtureClickRecord.self, from: Data(line.utf8))
            }
    }
}

// MARK: - Shared Non-Blocking Eval Subprocess & Executable Resolution Helpers

enum EvalExecutableLocator {
    static func resolveGridFixtureExecutable(overrideURL: URL?) throws -> URL {
        if let overrideURL {
            if let resolved = normalizeExecutableOrBundle(
                at: overrideURL,
                bundleExecutableName: "SkydiveGridFixture"
            ) {
                return resolved
            }
            throw NSError(
                domain: "EvalExecutableLocator",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Explicit --grid-fixture-path is not executable"]
            )
        }

        for dir in searchDirectories() {
            let bundled = dir.appendingPathComponent("SkydiveGridFixture.app", isDirectory: true)
            if let resolved = normalizeExecutableOrBundle(
                at: bundled,
                bundleExecutableName: "SkydiveGridFixture"
            ) {
                return resolved
            }
            let direct = dir.appendingPathComponent("SkydiveGridFixture", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: direct.path) {
                return direct
            }
        }

        throw NSError(
            domain: "EvalExecutableLocator",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate SkydiveGridFixture.app or SkydiveGridFixture binary; run Scripts/package-adhoc-apps.sh first"]
        )
    }

    static func resolveHIDInjectorExecutable(overrideURL: URL?) throws -> URL {
        if let overrideURL {
            guard FileManager.default.isExecutableFile(atPath: overrideURL.path) else {
                throw NSError(
                    domain: "EvalExecutableLocator",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Explicit --hid-injector-path is not executable"]
                )
            }
            return overrideURL
        }

        for dir in searchDirectories() {
            let direct = dir.appendingPathComponent("SkydiveHIDInjector", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: direct.path) {
                return direct
            }
        }

        throw NSError(
            domain: "EvalExecutableLocator",
            code: 4,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate SkydiveHIDInjector helper binary; run Scripts/package-adhoc-apps.sh first"]
        )
    }

    private static func normalizeExecutableOrBundle(
        at url: URL,
        bundleExecutableName: String
    ) -> URL? {
        let standardized = url.standardizedFileURL
        if standardized.pathExtension == "app" {
            if let bundleExec = Bundle(url: standardized)?.executableURL,
               FileManager.default.isExecutableFile(atPath: bundleExec.path) {
                return bundleExec
            }
            let fallbackExec = standardized
                .appendingPathComponent("Contents/MacOS/\(bundleExecutableName)", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: fallbackExec.path) {
                return fallbackExec
            }
            return nil
        }
        return FileManager.default.isExecutableFile(atPath: standardized.path) ? standardized : nil
    }

    private static func searchDirectories() -> [URL] {
        var dirs: [URL] = []
        let mainBundleURL = Bundle.main.bundleURL.standardizedFileURL
        if mainBundleURL.pathExtension == "app" {
            dirs.append(mainBundleURL.deletingLastPathComponent())
            dirs.append(mainBundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true))
            dirs.append(mainBundleURL.appendingPathComponent("Contents/MacOS", isDirectory: true))
        } else {
            dirs.append(mainBundleURL)
        }
        if let arg0 = CommandLine.arguments.first {
            let execDir = URL(fileURLWithPath: arg0, isDirectory: false)
                .standardizedFileURL
                .deletingLastPathComponent()
            if !dirs.contains(execDir) {
                dirs.append(execDir)
            }
        }
        let cwdAdhoc = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(".build/adhoc-apps", isDirectory: true)
            .standardizedFileURL
        if !dirs.contains(cwdAdhoc) {
            dirs.append(cwdAdhoc)
        }
        return dirs
    }
}

struct BoundedProcessExit: Sendable {
    var exitedWithinTimeout: Bool
    var terminationStatus: Int32
    var escalatedToSIGTERM: Bool
    var escalatedToSIGKILL: Bool
    var stillAliveAfterSIGKILL: Bool
}

struct CapturedProcessResult: Sendable {
    var terminationStatus: Int32
    var stdoutString: String
    var stderrString: String
    var timedOut: Bool = false
}

private final class CapturedOutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stopRequested: Bool = false
    private var stdoutData = Data()
    private var stderrData = Data()

    func requestStop() {
        lock.lock()
        stopRequested = true
        lock.unlock()
    }

    func shouldStop() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    func setStdout(_ data: Data) {
        lock.lock()
        stdoutData = data
        lock.unlock()
    }

    func setStderr(_ data: Data) {
        lock.lock()
        stderrData = data
        lock.unlock()
    }

    func snapshotStrings() -> (stdout: String, stderr: String) {
        lock.lock()
        defer { lock.unlock() }
        let outText = String(data: stdoutData, encoding: .utf8) ?? ""
        let errText = String(data: stderrData, encoding: .utf8) ?? ""
        return (outText, errText)
    }
}

enum EvalSubprocessRunner {
    static func waitBounded(
        for process: Process,
        timeoutSeconds: Double
    ) async -> BoundedProcessExit {
        let clock = ContinuousClock()
        let timeoutMs = max(1, Int((timeoutSeconds * 1_000.0).rounded()))
        let deadline = clock.now.advanced(by: .milliseconds(timeoutMs))

        while process.isRunning && clock.now < deadline {
            try? await clock.sleep(for: .milliseconds(5), tolerance: .zero)
        }
        if !process.isRunning {
            return BoundedProcessExit(
                exitedWithinTimeout: true,
                terminationStatus: process.terminationStatus,
                escalatedToSIGTERM: false,
                escalatedToSIGKILL: false,
                stillAliveAfterSIGKILL: false
            )
        }

        let escalated = await terminateBounded(process, graceMilliseconds: 250)
        return BoundedProcessExit(
            exitedWithinTimeout: false,
            terminationStatus: escalated.terminationStatus,
            escalatedToSIGTERM: true,
            escalatedToSIGKILL: escalated.escalatedToSIGKILL,
            stillAliveAfterSIGKILL: escalated.stillAliveAfterSIGKILL
        )
    }

    @discardableResult
    static func terminateBounded(
        _ process: Process,
        graceMilliseconds: Int = 300
    ) async -> BoundedProcessExit {
        if !process.isRunning {
            return BoundedProcessExit(
                exitedWithinTimeout: true,
                terminationStatus: process.terminationStatus,
                escalatedToSIGTERM: false,
                escalatedToSIGKILL: false,
                stillAliveAfterSIGKILL: false
            )
        }

        let clock = ContinuousClock()
        let pid = process.processIdentifier
        if pid > 0 {
            _ = Darwin.kill(pid, SIGTERM)
        }
        process.terminate()

        let termDeadline = clock.now.advanced(by: .milliseconds(max(10, graceMilliseconds)))
        while process.isRunning && clock.now < termDeadline {
            try? await clock.sleep(for: .milliseconds(5), tolerance: .zero)
        }
        if !process.isRunning {
            return BoundedProcessExit(
                exitedWithinTimeout: true,
                terminationStatus: process.terminationStatus,
                escalatedToSIGTERM: true,
                escalatedToSIGKILL: false,
                stillAliveAfterSIGKILL: false
            )
        }

        if pid > 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
        let killDeadline = clock.now.advanced(by: .milliseconds(250))
        while process.isRunning && clock.now < killDeadline {
            try? await clock.sleep(for: .milliseconds(5), tolerance: .zero)
        }
        let stillAlive = process.isRunning
        let status: Int32 = stillAlive ? -9 : process.terminationStatus
        return BoundedProcessExit(
            exitedWithinTimeout: !stillAlive,
            terminationStatus: status,
            escalatedToSIGTERM: true,
            escalatedToSIGKILL: true,
            stillAliveAfterSIGKILL: stillAlive
        )
    }

    static func forceKillImmediateSync(_ process: Process) {
        guard process.isRunning else {
            return
        }
        let pid = process.processIdentifier
        if pid > 0 {
            _ = Darwin.kill(pid, SIGTERM)
        }
        process.terminate()

        var waitedUs: UInt32 = 0
        while process.isRunning && waitedUs < 60_000 {
            Darwin.usleep(3_000)
            waitedUs += 3_000
        }
        if process.isRunning && pid > 0 {
            _ = Darwin.kill(pid, SIGKILL)
            var killWaitedUs: UInt32 = 0
            while process.isRunning && killWaitedUs < 40_000 {
                Darwin.usleep(2_000)
                killWaitedUs += 2_000
            }
        }
    }

    static func drainFileDescriptorBounded(
        _ fd: Int32,
        pollSliceMs: Int32 = 40,
        shouldStop: () -> Bool
    ) -> Data {
        guard fd >= 0 else {
            return Data()
        }
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)

        while true {
            let stopping = shouldStop()
            var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let timeout: Int32 = stopping ? 0 : pollSliceMs
            let rc = Darwin.poll(&pfd, 1, timeout)
            if rc == 0 {
                if stopping {
                    break
                }
                continue
            }
            if rc < 0 {
                if Darwin.errno == EINTR && !stopping {
                    continue
                }
                break
            }

            let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if bytesRead < 0 {
                if Darwin.errno == EINTR && !stopping {
                    continue
                }
                break
            }
            if bytesRead == 0 {
                break
            }
            collected.append(buffer, count: bytesRead)
        }

        return collected
    }

    static func waitForDispatchGroupBounded(
        _ group: DispatchGroup,
        timeoutMilliseconds: Int
    ) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                _ = group.wait(timeout: .now() + .milliseconds(max(1, timeoutMilliseconds)))
                continuation.resume()
            }
        }
    }

    static func capture(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeoutSeconds: Double = 3.0
    ) async -> CapturedProcessResult {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = arguments
        if let environment {
            proc.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let outRead = outPipe.fileHandleForReading
        let errRead = errPipe.fileHandleForReading

        do {
            try proc.run()
        } catch {
            try? outRead.close()
            try? errRead.close()
            return CapturedProcessResult(
                terminationStatus: 127,
                stdoutString: "",
                stderrString: error.localizedDescription,
                timedOut: false
            )
        }

        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let box = CapturedOutputBox()
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = drainFileDescriptorBounded(
                outRead.fileDescriptor,
                shouldStop: { box.shouldStop() }
            )
            try? outRead.close()
            box.setStdout(data)
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = drainFileDescriptorBounded(
                errRead.fileDescriptor,
                shouldStop: { box.shouldStop() }
            )
            try? errRead.close()
            box.setStderr(data)
            ioGroup.leave()
        }

        let exitOutcome = await waitBounded(for: proc, timeoutSeconds: timeoutSeconds)
        box.requestStop()
        await waitForDispatchGroupBounded(ioGroup, timeoutMilliseconds: 200)
        let (stdoutText, stderrText) = box.snapshotStrings()

        return CapturedProcessResult(
            terminationStatus: exitOutcome.terminationStatus,
            stdoutString: stdoutText,
            stderrString: stderrText,
            timedOut: !exitOutcome.exitedWithinTimeout
        )
    }
}
