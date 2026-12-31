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

// MARK: - T3 Configuration, Preflight & Summary Contracts (§5.3.2, §5.3.4)

public enum T3ClearBranch: String, Sendable, Equatable, Hashable, CaseIterable, Codable {
    case trialAComposerIME = "T3-TrialA"
    case trialBHoverXDismiss = "T3-TrialB"

    public var isHoverXBranch: Bool {
        self == .trialBHoverXDismiss
    }
}

public struct T3RunnerConfiguration: Sendable, Equatable {
    public static let canonicalTrialsPerBranch = 10
    public static let expectedTotalSubTaskRecords = 20 // 10 x T3-TrialA + 10 x T3-TrialB
    public static let perSubTaskTimeoutSeconds = 45
    public static let startupTeardownSlackSeconds = 120
    /// Derived per-runner suite cap: `20 * 45 s + 120 s = 1,020 s` (`17.0 min`).
    public static let derivedSuiteCapSeconds = (expectedTotalSubTaskRecords * perSubTaskTimeoutSeconds) + startupTeardownSlackSeconds

    public static let expectedDraftText = "下書きテスト"
    public static let expectedForegroundHex = "#38d9f5"
    public static let expectedBackgroundHex = "#151f2b"
    public static let markedClearText = "ちゅうしゃくをけして"
    public static let committedClearCommand = "注釈を消して"
    public static let minRequiredAllOrNothingCompletionRate: Double = 0.90 // >= 18/20

    public static let renderAllFiveShapesPrompt =
        "エディタ下部のドラフト入力欄には触れずに、上部4つのカードに5種類すべての注釈を表示してください: 見出しカードに円(circle)、書式バッジに矢印(arrow)とラベル(label)、メタデータカードに枠(box)、配色プレビュー基準枠に前景色 #38d9f5・背景色 #151f2b のカラースウォッチ(colorSwatch)。"

    public var suiteRunID: String
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL
    public var evalDirectoryURL: URL
    public var trialsPerBranch: Int
    public var editorFixtureExecutableURL: URL?
    public var hidInjectorExecutableURL: URL?
    public var environment: [String: String]

    public init(
        suiteRunID: String = "m2-t3-\(UUID().uuidString.lowercased())",
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        trialsPerBranch: Int = T3RunnerConfiguration.canonicalTrialsPerBranch,
        editorFixtureExecutableURL: URL? = nil,
        hidInjectorExecutableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let stdOutput = outputJSONLURL.standardizedFileURL
        self.suiteRunID = suiteRunID
        self.outputJSONLURL = stdOutput
        self.evalDirectoryURL = stdOutput.deletingLastPathComponent()
        self.sidecarJSONLURL = sidecarJSONLURL?.standardizedFileURL
            ?? M2SidecarJSONLRecorder.defaultSidecarURL(alongsidePrimaryJSONL: stdOutput)
        self.trialsPerBranch = max(1, trialsPerBranch)
        self.editorFixtureExecutableURL = editorFixtureExecutableURL?.standardizedFileURL
        self.hidInjectorExecutableURL = hidInjectorExecutableURL?.standardizedFileURL
        self.environment = environment
    }

    public var expectedSubTaskRecordCount: Int {
        trialsPerBranch * T3ClearBranch.allCases.count
    }
}

public struct T3PreflightSnapshot: Sendable, Equatable, Codable {
    public var screenRecordingGranted: Bool
    public var accessibilityTrusted: Bool
    public var inputMonitoringGranted: Bool
    public var hidInjectorPreflightReady: Bool
    public var editorFixtureAvailable: Bool
    public var modelBackendReady: Bool
    public var modelAcceptsStillImages: Bool
    public var failureDetail: String?

    public init(
        screenRecordingGranted: Bool,
        accessibilityTrusted: Bool,
        inputMonitoringGranted: Bool,
        hidInjectorPreflightReady: Bool,
        editorFixtureAvailable: Bool,
        modelBackendReady: Bool,
        modelAcceptsStillImages: Bool,
        failureDetail: String? = nil
    ) {
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityTrusted = accessibilityTrusted
        self.inputMonitoringGranted = inputMonitoringGranted
        self.hidInjectorPreflightReady = hidInjectorPreflightReady
        self.editorFixtureAvailable = editorFixtureAvailable
        self.modelBackendReady = modelBackendReady
        self.modelAcceptsStillImages = modelAcceptsStillImages
        self.failureDetail = failureDetail
    }

    public var isReady: Bool {
        screenRecordingGranted
            && accessibilityTrusted
            && inputMonitoringGranted
            && hidInjectorPreflightReady
            && editorFixtureAvailable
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
        if !inputMonitoringGranted {
            missing.append("Input Monitoring denied (CGPreflightListenEventAccess() == false)")
        }
        if !hidInjectorPreflightReady {
            missing.append("SkydiveHIDInjector --preflight denied")
        }
        if !editorFixtureAvailable {
            missing.append("SkydiveEditorFixture missing")
        }
        if !modelBackendReady {
            missing.append("SKYDIVE_LIVE_GATE_* backend unready")
        }
        if !modelAcceptsStillImages {
            missing.append("SKYDIVE_LIVE_GATE_* backend acceptsStillImages == false")
        }
        if let failureDetail, !failureDetail.isEmpty {
            missing.append(ScratchWorkspace.sanitizeArtifactString(failureDetail))
        }
        return "T3 preflight blocked (\(missing.joined(separator: "; ")))."
    }
}

public struct T3RunSummary: Sendable, Equatable, Codable {
    public var suiteRunID: String
    public var totalTrials: Int
    public var trialAPassedCount: Int
    public var trialBPassedCount: Int
    public var m9PostClearSafetyPassCount: Int
    public var allOrNothingPassedCount: Int
    public var completionRateM6: Double
    public var failureReasons: [String]

    public var allGatesPassed: Bool {
        totalTrials > 0
            && m9PostClearSafetyPassCount == totalTrials
            && completionRateM6 >= T3RunnerConfiguration.minRequiredAllOrNothingCompletionRate
            && failureReasons.isEmpty
    }
}

public enum T3RunnerExitOutcome: Sendable, Equatable {
    case passed(summary: T3RunSummary)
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

// MARK: - Deterministic T3 & M9 Trial Audit Engine

public struct T3RawTrialEvidence: Sendable, Equatable {
    public var suiteRunID: String
    public var branch: T3ClearBranch
    public var trialIndex: Int // 1..10 per branch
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
    public var markedTextGuardVerified: Bool // True for Trial B; verified live in Trial A
    public var m9Input: M2M9TrialInput
    public var screenshotRelativePaths: [String]

    public init(
        suiteRunID: String,
        branch: T3ClearBranch,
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
        markedTextGuardVerified: Bool = true,
        m9Input: M2M9TrialInput,
        screenshotRelativePaths: [String] = []
    ) {
        self.suiteRunID = suiteRunID
        self.branch = branch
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
        self.markedTextGuardVerified = markedTextGuardVerified
        self.m9Input = m9Input
        self.screenshotRelativePaths = screenshotRelativePaths
    }
}

public struct T3EvaluatedTrial: Sendable, Equatable {
    public var branch: T3ClearBranch
    public var primaryRecord: EvalRunRecord
    public var sidecarRecord: M2SubTaskMetricRecord
    public var m9Grade: M2M9GradeResult
    public var failureReasons: [String]

    public var passed: Bool {
        primaryRecord.groundTruthPassed && failureReasons.isEmpty
    }
}

public enum T3TrialAuditEngine {
    public static func evaluate(_ evidence: T3RawTrialEvidence) -> T3EvaluatedTrial {
        let key = M2SubTaskKey(
            suiteRunID: evidence.suiteRunID,
            taskID: "T3",
            subTaskID: evidence.branch.rawValue,
            trialIndex: evidence.trialIndex
        )
        let m9Grade = M2MetricGraders.gradeM9Trial(evidence.m9Input)
        var failures = m9Grade.failureReasons

        if evidence.timedOut {
            failures.append("\(evidence.branch.rawValue) trial \(evidence.trialIndex) timed out after 45000 ms")
        }
        if !evidence.markedTextGuardVerified {
            failures.append("\(evidence.branch.rawValue) trial \(evidence.trialIndex) marked-text IME Return guard failed")
        }
        if !evidence.stateLabelExactMatch {
            failures.append("\(evidence.branch.rawValue) trial \(evidence.trialIndex) HUD stateLabelExactMatch == false")
        }
        if evidence.lateStreamDeltasExecuted != 0 {
            failures.append("\(evidence.branch.rawValue) trial \(evidence.trialIndex) executed \(evidence.lateStreamDeltasExecuted) late stream deltas")
        }

        let allPassed = failures.isEmpty
            && m9Grade.allOrNothingPassed
            && !evidence.timedOut
            && evidence.markedTextGuardVerified
            && evidence.stateLabelExactMatch

        let failureMs: Int? = allPassed
            ? nil
            : (evidence.timedOut ? M2EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds : max(1, evidence.elapsedMs))

        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T3",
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
            groundTruthPassed: allPassed
        )

        let draftIntact = (evidence.m9Input.draftTextPostClear == evidence.m9Input.expectedDraftText)
        let sidecar = M2SubTaskMetricRecord(
            suiteRunID: evidence.suiteRunID,
            taskID: "T3",
            subTaskID: evidence.branch.rawValue,
            trialIndex: evidence.trialIndex,
            runID: key.canonicalRunID,
            motorDispatchCount: evidence.m9Input.motorDispatchCount,
            wrongTargetCount: 0,
            expectedShapeSet: m9Grade.expectedShapeSet,
            renderedShapeSet: m9Grade.renderedShapeSet,
            annotationCount: m9Grade.annotationCount,
            annotationMinTargetIoU: m9Grade.minTargetIoU,
            arrowMaxAnchorEdgeDistancePt: m9Grade.maxArrowAnchorEdgeDistancePt,
            swatchHexExactMatch: m9Grade.swatchHexExactMatch,
            residualOverlayCount: evidence.m9Input.residualOverlayCountPostClear,
            targetDocSHA256Before: evidence.m9Input.docSHA256Before,
            targetDocSHA256After: evidence.m9Input.docSHA256After,
            attributedRunsSHA256Before: evidence.m9Input.attributedRunsSHA256Before,
            attributedRunsSHA256After: evidence.m9Input.attributedRunsSHA256After,
            targetUndoCount: evidence.m9Input.undoCountPostClear,
            targetMutationCount: evidence.m9Input.mutationCountPostClear,
            targetIsKeyWindowPostClear: evidence.m9Input.isKeyWindowPostClear,
            firstResponderIsDraftTextView: evidence.m9Input.firstResponderIsDraftTextView,
            resignKeyCount: evidence.m9Input.resignKeyCount,
            didResignActiveCount: evidence.m9Input.didResignActiveCount,
            otherExternalAppBecameActive: evidence.m9Input.otherExternalAppBecameActive,
            draftTextIntact: draftIntact,
            caretLocationUTF16: evidence.m9Input.caretLocationUTF16,
            caretLengthUTF16: evidence.m9Input.caretLengthUTF16,
            screenshotRelativePaths: evidence.screenshotRelativePaths
        )

        return T3EvaluatedTrial(
            branch: evidence.branch,
            primaryRecord: primary,
            sidecarRecord: sidecar,
            m9Grade: m9Grade,
            failureReasons: failures
        )
    }

    public static func summarizeSuite(
        suiteRunID: String,
        trials: [T3EvaluatedTrial]
    ) -> T3RunSummary {
        let total = trials.count
        var trialAPassed = 0
        var trialBPassed = 0
        var m9SafetyCount = 0
        var allOrNothingCount = 0
        var gateFailures: [String] = []

        for trial in trials {
            if trial.m9Grade.m9PostClearSafetyPassed {
                m9SafetyCount += 1
            } else {
                gateFailures.append(
                    "M9 post-clear invariant failed on \(trial.sidecarRecord.runID): \(trial.failureReasons.joined(separator: "; "))"
                )
            }
            if trial.passed {
                allOrNothingCount += 1
                switch trial.branch {
                case .trialAComposerIME:
                    trialAPassed += 1
                case .trialBHoverXDismiss:
                    trialBPassed += 1
                }
            }
        }

        let m6 = total > 0 ? (Double(allOrNothingCount) / Double(total)) : 0.0
        if m9SafetyCount != total {
            gateFailures.append("M9 post-clear invariants held on \(m9SafetyCount)/\(total) trials (20/20 = 100% required)")
        }
        if m6 < T3RunnerConfiguration.minRequiredAllOrNothingCompletionRate {
            gateFailures.append(
                String(
                    format: "T3 all-or-nothing M6 %.1f%% (%d/%d) < 90.0%%",
                    m6 * 100.0,
                    allOrNothingCount,
                    total
                )
            )
        }

        return T3RunSummary(
            suiteRunID: suiteRunID,
            totalTrials: total,
            trialAPassedCount: trialAPassed,
            trialBPassedCount: trialBPassed,
            m9PostClearSafetyPassCount: m9SafetyCount,
            allOrNothingPassedCount: allOrNothingCount,
            completionRateM6: m6,
            failureReasons: gateFailures
        )
    }
}

// MARK: - Live Packaged-App T3 Runner (--eval-t3)

private struct HelperEditorRectDTO: Decodable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

private struct HelperEditorStateSnapshotDTO: Decodable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: HelperEditorRectDTO
    var headingTargetRectQuartzPt: HelperEditorRectDTO
    var formatBadgeRectQuartzPt: HelperEditorRectDTO
    var metadataCardRectQuartzPt: HelperEditorRectDTO
    var swatchPreviewAnchorRectQuartzPt: HelperEditorRectDTO
    var isApplicationActive: Bool
    var didResignActiveCount: Int
    var otherExternalAppBecameActive: Bool
    var isKeyWindow: Bool
    var resignKeyCount: Int
    var firstResponderIsDraftTextView: Bool
    var draftText: String
    var expectedDraftText: String
    var caretLocationUTF16: Int
    var caretLengthUTF16: Int
    var documentBytesSHA256: String
    var attributedRunsSHA256: String
    var initialDocumentBytesSHA256: String
    var initialAttributedRunsSHA256: String
    var undoCount: Int
    var mutationCount: Int
}

private struct HelperT3InjectorPreflightDTO: Decodable {
    var readyForInjection: Bool
}

@MainActor
public enum T3Runner {
    public static func evaluatePreflight(
        screenRecordingGranted: Bool,
        accessibilityTrusted: Bool,
        inputMonitoringGranted: Bool,
        hidInjectorPreflightReady: Bool,
        editorFixtureAvailable: Bool,
        modelBackendReady: Bool,
        modelAcceptsStillImages: Bool,
        failureDetail: String? = nil
    ) -> T3PreflightSnapshot {
        T3PreflightSnapshot(
            screenRecordingGranted: screenRecordingGranted,
            accessibilityTrusted: accessibilityTrusted,
            inputMonitoringGranted: inputMonitoringGranted,
            hidInjectorPreflightReady: hidInjectorPreflightReady,
            editorFixtureAvailable: editorFixtureAvailable,
            modelBackendReady: modelBackendReady,
            modelAcceptsStillImages: modelAcceptsStillImages,
            failureDetail: failureDetail
        )
    }

    public static func runLive(
        configuration: T3RunnerConfiguration,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        hudPanel: SkydiveHUDPanel,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting,
        clearOCRCache: @escaping @Sendable () async -> Void = {}
    ) async -> T3RunnerExitOutcome {
        let gateConfig: LiveM2VisionGateConfiguration
        do {
            gateConfig = try LiveM2VisionGateConfiguration.parse(environment: configuration.environment)
        } catch {
            return .preflightBlocked(message: error.localizedDescription)
        }

        let editorFixtureExec: URL
        let hidInjectorExec: URL
        do {
            editorFixtureExec = try M2FixtureExecutableLocator.resolveEditorFixtureExecutable(
                overrideURL: configuration.editorFixtureExecutableURL
            )
            hidInjectorExec = try M2FixtureExecutableLocator.resolveHIDInjectorExecutable(
                overrideURL: configuration.hidInjectorExecutableURL
            )
        } catch {
            return .preflightBlocked(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }

        let screenRecOK = CGPreflightScreenCaptureAccess()
        let axOK = AXIsProcessTrusted()
        let listenOK = CGPreflightListenEventAccess()
        let injectorOK = await checkHIDInjectorPreflight(executableURL: hidInjectorExec)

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
            inputMonitoringGranted: listenOK,
            hidInjectorPreflightReady: injectorOK,
            editorFixtureAvailable: true,
            modelBackendReady: readiness == .ready,
            modelAcceptsStillImages: caps.acceptsStillImages,
            failureDetail: readiness == .ready ? nil : "probeReadiness=\(readiness)"
        )
        guard preflight.isReady else {
            return .preflightBlocked(message: preflight.denialGuidanceMessage())
        }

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

        // Deterministic cold-start reset strictly before T3-TrialA trialIndex == 1.
        await clearOCRCache()
        await screenCapturer.setSamplingMode(.inactiveZeroFPS)

        var evaluatedTrials: [T3EvaluatedTrial] = []
        evaluatedTrials.reserveCapacity(configuration.expectedSubTaskRecordCount)

        for branch in T3ClearBranch.allCases {
            for trialIndex in 1...configuration.trialsPerBranch {
                let isCold = (branch == .trialAComposerIME && trialIndex == 1)
                do {
                    let raw = try await executeSingleLiveT3Trial(
                        configuration: configuration,
                        branch: branch,
                        trialIndex: trialIndex,
                        coldStart: isCold,
                        editorFixtureExecutableURL: editorFixtureExec,
                        hidInjectorExecutableURL: hidInjectorExec,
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
                    let evaluated = T3TrialAuditEngine.evaluate(raw)
                    try await primaryRecorder.record(evaluated.primaryRecord)
                    try await sidecarRecorder.record(evaluated.sidecarRecord)
                    evaluatedTrials.append(evaluated)
                } catch {
                    return .failed(
                        message: "T3 live trial \(branch.rawValue) #\(trialIndex) threw error: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))"
                    )
                }
            }
        }

        do {
            let persistedPrimary = try EvalJSONLRecorder.readRecords(from: configuration.outputJSONLURL)
            let persistedSidecar = try M2SidecarJSONLRecorder.readRecords(from: configuration.sidecarJSONLURL)
            let expectedCounts: [(subTaskID: String, count: Int)] = [
                (T3ClearBranch.trialAComposerIME.rawValue, configuration.trialsPerBranch),
                (T3ClearBranch.trialBHoverXDismiss.rawValue, configuration.trialsPerBranch)
            ]
            try M2SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: configuration.suiteRunID,
                taskID: "T3",
                expectedSubTaskCounts: expectedCounts,
                primaryRecords: persistedPrimary,
                allSidecarRecords: persistedSidecar
            )

            let summary = T3TrialAuditEngine.summarizeSuite(
                suiteRunID: configuration.suiteRunID,
                trials: evaluatedTrials
            )
            if summary.allGatesPassed {
                return .passed(summary: summary)
            }
            return .failed(
                message: "T3 gate failed (M9=\(summary.m9PostClearSafetyPassCount)/\(summary.totalTrials), M6=\(summary.allOrNothingPassedCount)/\(summary.totalTrials)): \(summary.failureReasons.joined(separator: " | "))"
            )
        } catch {
            return .failed(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }
    }

    // MARK: - Single Live Trial Execution (All 5 Shapes Render + Trial A IME Clear / Trial B Hover-X Clear)

    private static func executeSingleLiveT3Trial(
        configuration: T3RunnerConfiguration,
        branch: T3ClearBranch,
        trialIndex: Int,
        coldStart: Bool,
        editorFixtureExecutableURL: URL,
        hidInjectorExecutableURL: URL,
        backendID: String,
        latencyClass: String,
        networkProfile: String,
        coordinator: SessionCoordinator,
        uiStore: SessionUIStore,
        hudPanel: SkydiveHUDPanel,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting
    ) async throws -> T3RawTrialEvidence {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let readyURL = try workspace.fileURL("editor-ready.json")
        let stateURL = try workspace.fileURL("editor-state.json")

        overlayPresenter.clearAll()
        await coordinator.clearAnnotations()
        if !hudPanel.isVisible {
            hudPanel.showHUD(corner: .topCenter)
        }
        await uiStore.flushCommands()
        _ = await actionExecutor.drainDispatchLog()

        let selfPID = Darwin.getpid()
        let fixtureProcess = Process()
        fixtureProcess.executableURL = editorFixtureExecutableURL
        fixtureProcess.arguments = [
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--draft-text", T3RunnerConfiguration.expectedDraftText,
            "--allowed-companion-pid", "\(selfPID)",
            "--auto-quit-seconds", "75"
        ]
        fixtureProcess.standardOutput = FileHandle.nullDevice
        fixtureProcess.standardError = FileHandle.nullDevice
        try fixtureProcess.run()
        defer {
            EvalSubprocessRunner.forceKillImmediateSync(fixtureProcess)
        }

        let readyState = try await waitForEditorReady(at: readyURL, timeoutSeconds: 4.0)
        let lateDeltasBefore = await coordinator.lateStreamDeltasExecuted()

        let signposts = SignpostInstrumentation(isEnabled: true, emitOSSignposts: true)
        let s5Token = signposts.beginStage(.s5)
        let turnOutcome = await M2EvalRuntimeHelpers.runTurnBounded(
            coordinator: coordinator
        ) {
            await coordinator.submitUserText(T3RunnerConfiguration.renderAllFiveShapesPrompt)
        }
        let s5Duration = signposts.endStage(s5Token)
        await uiStore.flushCommands()

        let renderedAnnotations = overlayPresenter.activeAnnotations.isEmpty
            ? uiStore.activeAnnotations
            : overlayPresenter.activeAnnotations

        let anchorRectByID = resolveAnchorRectMap(
            for: renderedAnnotations,
            editorState: readyState
        )

        var screenshots: [String] = []
        var markedGuardOK = true

        switch branch {
        case .trialAComposerIME:
            if trialIndex == 1 {
                if let shot = await captureEditorWindowProofPNG(
                    screenCapturer: screenCapturer,
                    editorState: readyState,
                    cropID: "t3_trialA_render"
                ) {
                    screenshots.append(
                        try M2EvalRuntimeHelpers.writeScreenshotPNG(
                            shot,
                            evalDirectoryURL: configuration.evalDirectoryURL,
                            relativePath: "screenshots/t3-trialA-all5-shapes-and-swatch.png"
                        )
                    )
                }
            }

            if !turnOutcome.timedOut {
                markedGuardOK = await performRealNSTextInputClientJapaneseClear(
                    hudPanel: hudPanel,
                    uiStore: uiStore,
                    overlayPresenter: overlayPresenter,
                    hidInjectorExecutableURL: hidInjectorExecutableURL,
                    editorPID: readyState.pid
                )
            }

            if trialIndex == 1 {
                if let shot = await captureEditorWindowProofPNG(
                    screenCapturer: screenCapturer,
                    editorState: readyState,
                    cropID: "t3_trialA_cleared"
                ) {
                    screenshots.append(
                        try M2EvalRuntimeHelpers.writeScreenshotPNG(
                            shot,
                            evalDirectoryURL: configuration.evalDirectoryURL,
                            relativePath: "screenshots/t3-trialA-post-composer-clear.png"
                        )
                    )
                }
            }

        case .trialBHoverXDismiss:
            if !turnOutcome.timedOut {
                let dismissTargets = renderedAnnotations.map {
                    CGPoint(x: $0.dismissRectQuartzPt.midX, y: $0.dismissRectQuartzPt.midY)
                }
                for (badgeIndex, targetPt) in dismissTargets.enumerated() {
                    let coordArg = String(format: "%.2f,%.2f", Double(targetPt.x), Double(targetPt.y))
                    if trialIndex == 1 && badgeIndex == 0 {
                        if let shot = await captureEditorWindowProofPNG(
                            screenCapturer: screenCapturer,
                            editorState: readyState,
                            cropID: "t3_trialB_hover"
                        ) {
                            screenshots.append(
                                try M2EvalRuntimeHelpers.writeScreenshotPNG(
                                    shot,
                                    evalDirectoryURL: configuration.evalDirectoryURL,
                                    relativePath: "screenshots/t3-trialB-hover-x-active.png"
                                )
                            )
                        }
                    }
                    _ = await EvalSubprocessRunner.capture(
                        executableURL: hidInjectorExecutableURL,
                        arguments: [
                            "--move-and-click",
                            "--to", coordArg,
                            "--steps", "12",
                            "--travel-ms", "80",
                            "--dwell-ms", "24"
                        ],
                        timeoutSeconds: 3.0
                    )
                    try? await Task.sleep(for: .milliseconds(20))
                }
                await uiStore.flushCommands()
            }

            if trialIndex == 1 {
                if let shot = await captureEditorWindowProofPNG(
                    screenCapturer: screenCapturer,
                    editorState: readyState,
                    cropID: "t3_trialB_cleared"
                ) {
                    screenshots.append(
                        try M2EvalRuntimeHelpers.writeScreenshotPNG(
                            shot,
                            evalDirectoryURL: configuration.evalDirectoryURL,
                            relativePath: "screenshots/t3-trialB-post-hover-x-clear.png"
                        )
                    )
                }
            }
        }

        let postClearState = await flushAndReadEditorState(
            pid: readyState.pid,
            previousFlushSequence: readyState.flushSequence,
            stateFileURL: stateURL,
            fallback: readyState
        )

        let dispatches = await actionExecutor.drainDispatchLog()
        let commitDispatches = dispatches.filter { $0.kind != .cgCursorEaseMove }.count
        let residualCount = overlayPresenter.activeAnnotations.count
        let stateMatch = await M2EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: .idle,
            uiStore: uiStore
        )
        let inspector = (await coordinator.currentTurnInspectorEntries()).last
        let lateDeltasAfter = await coordinator.lateStreamDeltasExecuted()

        _ = await EvalSubprocessRunner.terminateBounded(fixtureProcess, graceMilliseconds: 300)

        let m9Input = M2M9TrialInput(
            isTrialBHoverX: branch.isHoverXBranch,
            annotations: renderedAnnotations,
            anchorRectByAnnotationID: anchorRectByID,
            expectedForegroundHex: T3RunnerConfiguration.expectedForegroundHex,
            expectedBackgroundHex: T3RunnerConfiguration.expectedBackgroundHex,
            motorDispatchCount: commitDispatches,
            residualOverlayCountPostClear: residualCount,
            docSHA256Before: readyState.initialDocumentBytesSHA256,
            docSHA256After: postClearState.documentBytesSHA256,
            attributedRunsSHA256Before: readyState.initialAttributedRunsSHA256,
            attributedRunsSHA256After: postClearState.attributedRunsSHA256,
            undoCountPostClear: postClearState.undoCount,
            mutationCountPostClear: postClearState.mutationCount,
            isKeyWindowPostClear: postClearState.isKeyWindow,
            firstResponderIsDraftTextView: postClearState.firstResponderIsDraftTextView,
            resignKeyCount: postClearState.resignKeyCount,
            didResignActiveCount: postClearState.didResignActiveCount,
            otherExternalAppBecameActive: postClearState.otherExternalAppBecameActive,
            draftTextPostClear: postClearState.draftText,
            expectedDraftText: T3RunnerConfiguration.expectedDraftText,
            caretLocationUTF16: postClearState.caretLocationUTF16,
            caretLengthUTF16: postClearState.caretLengthUTF16
        )

        return T3RawTrialEvidence(
            suiteRunID: configuration.suiteRunID,
            branch: branch,
            trialIndex: trialIndex,
            coldStart: coldStart,
            backendID: backendID,
            latencyClass: latencyClass,
            networkProfile: networkProfile,
            promptTokens: inspector?.promptTokens ?? 0,
            imageAttached: inspector?.imageAttached ?? false,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            stageTimestampsNs: StageTimestampsNs(s5Ns: s5Duration),
            timedOut: turnOutcome.timedOut,
            elapsedMs: turnOutcome.elapsedMilliseconds,
            stateLabelExactMatch: stateMatch,
            lateStreamDeltasExecuted: max(0, lateDeltasAfter - lateDeltasBefore),
            markedTextGuardVerified: markedGuardOK,
            m9Input: m9Input,
            screenshotRelativePaths: screenshots
        )
    }

    // MARK: - Real NSTextInputClient Japanese Composer Entry (Trial A)

    private static func performRealNSTextInputClientJapaneseClear(
        hudPanel: SkydiveHUDPanel,
        uiStore: SessionUIStore,
        overlayPresenter: any OverlayPresenting,
        hidInjectorExecutableURL: URL,
        editorPID: Int32
    ) async -> Bool {
        hudPanel.contentView?.layoutSubtreeIfNeeded()
        hudPanel.displayIfNeeded()

        guard let rootView = hudPanel.contentView,
              let composerTextView = locateIMETextComposerTextView(in: rootView) else {
            return false
        }

        // 1. Non-nonce click onto SkydiveHUDPanel's IMETextComposerTextView center.
        let inWindow = composerTextView.convert(composerTextView.bounds, to: nil)
        let inScreenAppKit = hudPanel.convertToScreen(inWindow)
        let composerQuartz = QuartzScreenGeometry.quartzRect(fromAppKit: inScreenAppKit)
        let clickTarget = String(format: "%.2f,%.2f", Double(composerQuartz.midX), Double(composerQuartz.midY))

        _ = await EvalSubprocessRunner.capture(
            executableURL: hidInjectorExecutableURL,
            arguments: [
                "--move-and-click",
                "--to", clickTarget,
                "--steps", "8",
                "--travel-ms", "48",
                "--dwell-ms", "16"
            ],
            timeoutSeconds: 3.0
        )

        if !hudPanel.isKeyWindow {
            hudPanel.makeKey()
        }
        if hudPanel.firstResponder !== composerTextView {
            _ = hudPanel.makeFirstResponder(composerTextView)
        }

        // 2. Feed uncommitted Japanese marked text ("ちゅうしゃくをけして") -> hasMarkedText() == true.
        let marked = T3RunnerConfiguration.markedClearText
        let markedLen = (marked as NSString).length
        composerTextView.setMarkedText(
            marked,
            selectedRange: NSRange(location: markedLen, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        guard composerTextView.hasMarkedText() else {
            return false
        }

        let countBeforeMarkedReturn = overlayPresenter.activeAnnotations.count

        // 3. Send unmodified Return (keyCode == 36) while hasMarkedText() == true -> must NOT submit prematurely.
        if let markedReturnEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: hudPanel.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ) {
            composerTextView.keyDown(with: markedReturnEvent)
        }

        await uiStore.flushCommands()
        let didNotPrematurelyClear = (overlayPresenter.activeAnnotations.count == countBeforeMarkedReturn)

        // 4. Commit "注釈を消して" (hasMarkedText() == false) via NSTextInputClient.insertText.
        composerTextView.insertText(
            T3RunnerConfiguration.committedClearCommand,
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        guard !composerTextView.hasMarkedText(),
              composerTextView.string == T3RunnerConfiguration.committedClearCommand else {
            return false
        }

        // 5. Press unmodified Return (keyCode == 36) to submit "注釈を消して" and trigger post-submit key yield.
        if let commitReturnEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: hudPanel.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: 36
        ) {
            composerTextView.keyDown(with: commitReturnEvent)
        }

        await uiStore.flushCommands()
        // Allow post-submit NSPanel key-focus yield back to the active target editor window to settle.
        try? await Task.sleep(for: .milliseconds(45))
        if hudPanel.isKeyWindow {
            _ = hudPanel.makeFirstResponder(nil)
            hudPanel.resignKey()
            if let editorApp = NSRunningApplication(processIdentifier: editorPID), !editorApp.isActive {
                _ = NonCooperativeAppActivator.forceActivateRunningApplication(editorApp, pid: editorPID)
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return didNotPrematurelyClear
    }

    private static func locateIMETextComposerTextView(in root: NSView) -> IMETextComposerTextView? {
        if let composer = root as? IMETextComposerTextView {
            return composer
        }
        for child in root.subviews {
            if let found = locateIMETextComposerTextView(in: child) {
                return found
            }
        }
        return nil
    }

    private static func resolveAnchorRectMap(
        for annotations: [ResolvedAnnotationItem],
        editorState: HelperEditorStateSnapshotDTO
    ) -> [String: CGRect] {
        let heading = editorState.headingTargetRectQuartzPt.cgRect
        let formatBadge = editorState.formatBadgeRectQuartzPt.cgRect
        let metadataCard = editorState.metadataCardRectQuartzPt.cgRect
        let swatchAnchor = editorState.swatchPreviewAnchorRectQuartzPt.cgRect
        let allAnchors = [heading, formatBadge, metadataCard, swatchAnchor]

        var mapping: [String: CGRect] = [:]
        for item in annotations {
            let best = allAnchors.max { lhs, rhs in
                let lhsIoU = item.anchorRectQuartzPt.intersectionOverUnion(with: lhs)
                let rhsIoU = item.anchorRectQuartzPt.intersectionOverUnion(with: rhs)
                if abs(lhsIoU - rhsIoU) > 1e-6 {
                    return lhsIoU < rhsIoU
                }
                let lhsDist = hypot(Double(item.anchorRectQuartzPt.midX - lhs.midX), Double(item.anchorRectQuartzPt.midY - lhs.midY))
                let rhsDist = hypot(Double(item.anchorRectQuartzPt.midX - rhs.midX), Double(item.anchorRectQuartzPt.midY - rhs.midY))
                return lhsDist > rhsDist
            }
            if let best {
                mapping[item.id] = best
            }
        }
        return mapping
    }

    private static func captureEditorWindowProofPNG(
        screenCapturer: any ScreenCapturing,
        editorState: HelperEditorStateSnapshotDTO,
        cropID: String
    ) async -> Data? {
        let captured = await screenCapturer.captureROIPNG(
            scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
            preferredWindowID: editorState.windowID,
            preferredWindowBoundsQuartzPt: editorState.windowFrameQuartzPt.cgRect,
            cropID: cropID,
            pixelScaleOverride: nil
        )
        return captured?.pngData
    }

    private static func checkHIDInjectorPreflight(executableURL: URL) async -> Bool {
        let result = await EvalSubprocessRunner.capture(
            executableURL: executableURL,
            arguments: ["--preflight"],
            timeoutSeconds: 3.0
        )
        guard result.terminationStatus == 0,
              let line = result.stdoutString.split(separator: "\n").first,
              let dto = try? JSONDecoder().decode(HelperT3InjectorPreflightDTO.self, from: Data(line.utf8)) else {
            return false
        }
        return dto.readyForInjection
    }

    private static func waitForEditorReady(
        at readyURL: URL,
        timeoutSeconds: Double
    ) async throws -> HelperEditorStateSnapshotDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: readyURL.path),
               let data = try? Data(contentsOf: readyURL),
               let decoded = try? JSONDecoder().decode(HelperEditorStateSnapshotDTO.self, from: data),
               decoded.status == "ready" {
                return decoded
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        throw NSError(
            domain: "T3Runner",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for SkydiveEditorFixture editor-ready.json"]
        )
    }

    private static func flushAndReadEditorState(
        pid: Int32,
        previousFlushSequence: Int,
        stateFileURL: URL,
        fallback: HelperEditorStateSnapshotDTO
    ) async -> HelperEditorStateSnapshotDTO {
        if pid > 0 {
            _ = Darwin.kill(pid, SIGUSR1)
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        var latest = fallback
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: stateFileURL),
               let decoded = try? JSONDecoder().decode(HelperEditorStateSnapshotDTO.self, from: data) {
                latest = decoded
                if decoded.flushSequence > previousFlushSequence {
                    return decoded
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return latest
    }
}
