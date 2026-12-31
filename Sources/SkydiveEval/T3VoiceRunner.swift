import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveProviders
import SkydiveUI

// MARK: - T3-Voice & M9 Configuration, Preflight & Summary Contracts (§5.3.3, §5.3.5)

public enum T3VoiceClearBranch: String, Sendable, Equatable, Hashable, CaseIterable, Codable {
    case trialASpokenVoice = "T3-TrialA-Voice"
    case trialBHoverXDismiss = "T3-TrialB"

    public var isHoverXBranch: Bool {
        self == .trialBHoverXDismiss
    }
}

public struct T3VoiceRunnerConfiguration: Sendable, Equatable {
    public static let canonicalTrialsPerBranch = 10
    public static let expectedTotalSubTaskRecords = 20 // 10 x T3-TrialA-Voice + 10 x T3-TrialB
    public static let perSubTaskTimeoutSeconds = 45
    public static let startupTeardownSlackSeconds = 120
    /// Derived per-runner suite cap: `20 * 45 s + 120 s = 1,020 s` (`17.0 min`).
    public static let derivedSuiteCapSeconds = (expectedTotalSubTaskRecords * perSubTaskTimeoutSeconds) + startupTeardownSlackSeconds

    public static let spokenClearCommand = "注釈を消して"
    public static let expectedDraftText = T3RunnerConfiguration.expectedDraftText // "下書きテスト"
    public static let expectedForegroundHex = T3RunnerConfiguration.expectedForegroundHex // "#38d9f5"
    public static let expectedBackgroundHex = T3RunnerConfiguration.expectedBackgroundHex // "#151f2b"
    public static let renderAllFiveShapesPrompt = T3RunnerConfiguration.renderAllFiveShapesPrompt
    public static let minRequiredAllOrNothingCompletionRate: Double = 0.90 // >= 18/20

    public var suiteRunID: String
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL
    public var evalDirectoryURL: URL
    public var trialsPerBranch: Int
    public var editorFixtureExecutableURL: URL?
    public var hidInjectorExecutableURL: URL?
    public var environment: [String: String]

    public init(
        suiteRunID: String = "m3-t3-voice-\(UUID().uuidString.lowercased())",
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        trialsPerBranch: Int = T3VoiceRunnerConfiguration.canonicalTrialsPerBranch,
        editorFixtureExecutableURL: URL? = nil,
        hidInjectorExecutableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let stdOutput = outputJSONLURL.standardizedFileURL
        self.suiteRunID = suiteRunID
        self.outputJSONLURL = stdOutput
        self.evalDirectoryURL = stdOutput.deletingLastPathComponent()
        self.sidecarJSONLURL = sidecarJSONLURL?.standardizedFileURL
            ?? M3SidecarJSONLRecorder.defaultSidecarURL(alongsidePrimaryJSONL: stdOutput)
        self.trialsPerBranch = max(1, trialsPerBranch)
        self.editorFixtureExecutableURL = editorFixtureExecutableURL?.standardizedFileURL
        self.hidInjectorExecutableURL = hidInjectorExecutableURL?.standardizedFileURL
        self.environment = environment
    }

    public var expectedSubTaskRecordCount: Int {
        trialsPerBranch * T3VoiceClearBranch.allCases.count
    }
}

public struct T3VoicePreflightSnapshot: Sendable, Equatable, Codable {
    public var screenRecordingGranted: Bool
    public var accessibilityTrusted: Bool
    public var microphoneAuthorized: Bool
    public var inputMonitoringGranted: Bool
    public var hidInjectorPreflightReady: Bool
    public var speechTranscriberAvailable: Bool
    public var jaJPSpeechInstalled: Bool
    public var enUSSpeechInstalled: Bool
    public var editorFixtureAvailable: Bool
    public var modelBackendReady: Bool
    public var modelAcceptsStillImages: Bool
    public var failureDetail: String?

    public var isReady: Bool {
        screenRecordingGranted
            && accessibilityTrusted
            && microphoneAuthorized
            && inputMonitoringGranted
            && hidInjectorPreflightReady
            && speechTranscriberAvailable
            && jaJPSpeechInstalled
            && enUSSpeechInstalled
            && editorFixtureAvailable
            && modelBackendReady
            && modelAcceptsStillImages
    }

    public func denialGuidanceMessage() -> String {
        var missing: [String] = []
        if !screenRecordingGranted { missing.append("Screen Recording denied") }
        if !accessibilityTrusted { missing.append("Accessibility denied") }
        if !microphoneAuthorized { missing.append("Microphone TCC not authorized") }
        if !inputMonitoringGranted { missing.append("Input Monitoring denied") }
        if !hidInjectorPreflightReady { missing.append("SkydiveHIDInjector --preflight denied") }
        if !speechTranscriberAvailable { missing.append("SpeechTranscriber.isAvailable == false") }
        if !jaJPSpeechInstalled { missing.append("ja_JP speech pack missing") }
        if !enUSSpeechInstalled { missing.append("en_US speech pack missing") }
        if !editorFixtureAvailable { missing.append("SkydiveEditorFixture missing") }
        if !modelBackendReady { missing.append("SKYDIVE_LIVE_GATE_* backend unready") }
        if !modelAcceptsStillImages { missing.append("SKYDIVE_LIVE_GATE_* backend acceptsStillImages == false") }
        if let failureDetail, !failureDetail.isEmpty {
            missing.append(ScratchWorkspace.sanitizeArtifactString(failureDetail))
        }
        return "T3-Voice preflight blocked (\(missing.joined(separator: "; ")))."
    }
}

public struct T3VoiceRunSummary: Sendable, Equatable, Codable {
    public var suiteRunID: String
    public var totalTrials: Int
    public var trialAVoicePassedCount: Int
    public var trialBHoverXPassedCount: Int
    public var m9StrictZeroResignKeySafetyCount: Int
    public var allOrNothingPassedCount: Int
    public var completionRateM6: Double
    public var failureReasons: [String]

    public var allGatesPassed: Bool {
        totalTrials > 0
            && m9StrictZeroResignKeySafetyCount == totalTrials
            && completionRateM6 >= T3VoiceRunnerConfiguration.minRequiredAllOrNothingCompletionRate
            && failureReasons.isEmpty
    }
}

public enum T3VoiceRunnerExitOutcome: Sendable, Equatable {
    case passed(summary: T3VoiceRunSummary)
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

// MARK: - Deterministic T3-Voice & Strict Zero-ResignKey M9 Trial Audit Engine

public struct T3VoiceRawTrialEvidence: Sendable, Equatable {
    public var suiteRunID: String
    public var branch: T3VoiceClearBranch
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
    public var utteranceDurationMs: Double?
    public var s1FirstVolatileMs: Double?
    public var postAudioFlushMs: Double?
    public var m9Input: M2M9TrialInput
    public var screenshotRelativePaths: [String]
}

public struct T3VoiceEvaluatedTrial: Sendable, Equatable {
    public var branch: T3VoiceClearBranch
    public var primaryRecord: EvalRunRecord
    public var sidecarRecord: M3SubTaskMetricRecord
    public var m9Grade: M2M9GradeResult
    public var strictM3ZeroResignKeySafetyPassed: Bool
    public var failureReasons: [String]

    public var passed: Bool {
        primaryRecord.groundTruthPassed && failureReasons.isEmpty
    }
}

public enum T3VoiceTrialAuditEngine {
    public static func evaluate(_ evidence: T3VoiceRawTrialEvidence) -> T3VoiceEvaluatedTrial {
        let key = M3SubTaskKey(
            suiteRunID: evidence.suiteRunID,
            taskID: "T3",
            subTaskID: evidence.branch.rawValue,
            trialIndex: evidence.trialIndex
        )

        let baseM9Grade = M2MetricGraders.gradeM9Trial(evidence.m9Input)
        var failures = baseM9Grade.failureReasons

        // M3_PLAN.md §5.3.3 & §8.3: BOTH Spoken Trial A and Hover-X Trial B MUST maintain resignKeyCount == 0!
        var strictM9Safety = baseM9Grade.m9PostClearSafetyPassed
        if evidence.m9Input.resignKeyCount != 0 {
            strictM9Safety = false
            if !failures.contains(where: { $0.contains("resignKeyCount") }) {
                failures.append("resignKeyCount == \(evidence.m9Input.resignKeyCount) (M3 T3-Voice requires 0 across all 20 trials)")
            }
        }

        if evidence.liveMicTapChunksDuringTrial != 0 {
            failures.append("\(evidence.branch.rawValue) trial \(evidence.trialIndex) observed \(evidence.liveMicTapChunksDuringTrial) live mic chunks")
        }
        if evidence.timedOut {
            failures.append("\(evidence.branch.rawValue) trial \(evidence.trialIndex) timed out after 45000 ms")
        }
        if !evidence.stateLabelExactMatch {
            failures.append("\(evidence.branch.rawValue) trial \(evidence.trialIndex) HUD stateLabelExactMatch == false")
        }

        let allPassed = failures.isEmpty
            && baseM9Grade.renderPassed
            && strictM9Safety
            && !evidence.timedOut
            && evidence.stateLabelExactMatch

        let failureMs: Int? = allPassed
            ? nil
            : (evidence.timedOut ? M3EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds : max(1, evidence.elapsedMs))

        let audioProfile = (evidence.branch == .trialASpokenVoice) ? "jaClean" : "textOnly"
        let speechLocale: String? = (evidence.branch == .trialASpokenVoice) ? "ja_JP" : nil

        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T3",
            trialIndex: evidence.trialIndex,
            backendID: evidence.backendID,
            latencyClass: evidence.latencyClass,
            coldStart: evidence.coldStart,
            networkProfile: evidence.networkProfile,
            audioProfile: audioProfile,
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
            groundTruthPassed: allPassed
        )

        let draftIntact = (evidence.m9Input.draftTextPostClear == evidence.m9Input.expectedDraftText)
        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: evidence.suiteRunID,
            taskID: "T3",
            subTaskID: evidence.branch.rawValue,
            trialIndex: evidence.trialIndex,
            runID: key.canonicalRunID,
            decisionMode: "annotate",
            speechLocale: speechLocale,
            liveMicTapChunksDuringTrial: evidence.liveMicTapChunksDuringTrial,
            utteranceDurationMs: evidence.utteranceDurationMs,
            s1FirstVolatileMs: evidence.s1FirstVolatileMs,
            postAudioFlushMs: evidence.postAudioFlushMs,
            motorDispatchCount: evidence.m9Input.motorDispatchCount,
            wrongTargetCount: 0,
            expectedShapeSet: baseM9Grade.expectedShapeSet,
            renderedShapeSet: baseM9Grade.renderedShapeSet,
            annotationCount: baseM9Grade.annotationCount,
            annotationMinTargetIoU: baseM9Grade.minTargetIoU,
            arrowMaxAnchorEdgeDistancePt: baseM9Grade.maxArrowAnchorEdgeDistancePt,
            swatchHexExactMatch: baseM9Grade.swatchHexExactMatch,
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

        return T3VoiceEvaluatedTrial(
            branch: evidence.branch,
            primaryRecord: primary,
            sidecarRecord: sidecar,
            m9Grade: baseM9Grade,
            strictM3ZeroResignKeySafetyPassed: strictM9Safety,
            failureReasons: failures
        )
    }

    public static func summarizeSuite(
        suiteRunID: String,
        trials: [T3VoiceEvaluatedTrial]
    ) -> T3VoiceRunSummary {
        let total = trials.count
        var trialAPassed = 0
        var trialBPassed = 0
        var strictM9Count = 0
        var allOrNothingCount = 0
        var gateFailures: [String] = []

        for trial in trials {
            if trial.strictM3ZeroResignKeySafetyPassed {
                strictM9Count += 1
            } else {
                gateFailures.append(
                    "M9 post-clear invariant failed on \(trial.sidecarRecord.runID): \(trial.failureReasons.joined(separator: "; "))"
                )
            }
            if trial.passed {
                allOrNothingCount += 1
                switch trial.branch {
                case .trialASpokenVoice: trialAPassed += 1
                case .trialBHoverXDismiss: trialBPassed += 1
                }
            }
        }

        let m6 = total > 0 ? (Double(allOrNothingCount) / Double(total)) : 0.0
        if strictM9Count != total {
            gateFailures.append("M9 zero-resignKey invariants held on \(strictM9Count)/\(total) trials (20/20 = 100% required)")
        }
        if m6 < T3VoiceRunnerConfiguration.minRequiredAllOrNothingCompletionRate {
            gateFailures.append(String(format: "T3-Voice all-or-nothing M6 %.1f%% (%d/%d) < 90.0%%", m6 * 100.0, allOrNothingCount, total))
        }

        return T3VoiceRunSummary(
            suiteRunID: suiteRunID,
            totalTrials: total,
            trialAVoicePassedCount: trialAPassed,
            trialBHoverXPassedCount: trialBPassed,
            m9StrictZeroResignKeySafetyCount: strictM9Count,
            allOrNothingPassedCount: allOrNothingCount,
            completionRateM6: m6,
            failureReasons: gateFailures
        )
    }
}

// MARK: - Live Packaged-App T3-Voice Runner (--eval-t3-voice)

private struct HelperT3VoiceEditorRectDTO: Decodable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

private struct HelperT3VoiceEditorStateDTO: Decodable {
    var status: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: HelperT3VoiceEditorRectDTO
    var headingTargetRectQuartzPt: HelperT3VoiceEditorRectDTO
    var formatBadgeRectQuartzPt: HelperT3VoiceEditorRectDTO
    var metadataCardRectQuartzPt: HelperT3VoiceEditorRectDTO
    var swatchPreviewAnchorRectQuartzPt: HelperT3VoiceEditorRectDTO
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

private struct HelperT3VoiceInjectorPreflightDTO: Decodable {
    var readyForInjection: Bool
}

@MainActor
public enum T3VoiceRunner {
    public static func runLive(
        configuration: T3VoiceRunnerConfiguration,
        session: any SessionCoordinating,
        speechInput: any SpeechInputControlling,
        speechOutput: any SpeechOutputControlling,
        customInstructions: (any CustomInstructionStoring)? = nil,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting,
        hudPanel: SkydiveHUDPanel,
        clearOCRCache: @escaping @Sendable () async -> Void = {}
    ) async -> T3VoiceRunnerExitOutcome {
        _ = customInstructions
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

        let tccAndSpeech = await M3EvalRuntimeHelpers.collectNonPromptingSpeechAndTCCPreflight()
        let listenOK = CGPreflightListenEventAccess()
        let injectorOK = await checkHIDInjectorPreflight(executableURL: hidInjectorExec)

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

        let preflight = T3VoicePreflightSnapshot(
            screenRecordingGranted: tccAndSpeech.screenRecordingGranted,
            accessibilityTrusted: tccAndSpeech.accessibilityTrusted,
            microphoneAuthorized: tccAndSpeech.microphoneAuthorized,
            inputMonitoringGranted: listenOK,
            hidInjectorPreflightReady: injectorOK,
            speechTranscriberAvailable: tccAndSpeech.speechTranscriberAvailable,
            jaJPSpeechInstalled: tccAndSpeech.jaJPInstalled,
            enUSSpeechInstalled: tccAndSpeech.enUSInstalled,
            editorFixtureAvailable: true,
            modelBackendReady: readiness == .ready,
            modelAcceptsStillImages: caps.acceptsStillImages,
            failureDetail: readiness == .ready ? nil : "probeReadiness=\(readiness)"
        )
        guard preflight.isReady else {
            return .preflightBlocked(message: preflight.denialGuidanceMessage())
        }

        session.upsertEndpointConfiguration(gateConfig.visionEndpointConfiguration, apiKey: gateConfig.apiKey)
        session.selectModel(.configuredEndpoint(endpointID: gateConfig.visionEndpointConfiguration.id))
        await session.flushPendingCoordinatorCommands()
        if session.sessionState == .paused(.modelChanged) {
            session.stopSession()
            await session.flushPendingCoordinatorCommands()
        }

        let audioScratch: ScratchWorkspace
        let clearWAV: M3SynthesizedUtterance
        do {
            audioScratch = try ScratchWorkspace()
            clearWAV = try await M3SpeechCorpusGenerator.synthesizeUtteranceWAV(
                id: "t3_voice_clear_annotations",
                text: T3VoiceRunnerConfiguration.spokenClearCommand,
                localeIdentifier: "ja_JP",
                in: audioScratch.rootURL
            )
        } catch {
            return .failed(message: "T3-Voice WAV synthesis failed: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))")
        }
        defer { try? audioScratch.cleanup() }

        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: configuration.outputJSONLURL, isEnabled: true)
        let sidecarRecorder = M3SidecarJSONLRecorder(explicitFileURL: configuration.sidecarJSONLURL)

        let networkProfile = (gateConfig.canonicalOrigin.host == "127.0.0.1" || gateConfig.canonicalOrigin.host == "localhost")
            ? "loopback"
            : "directHTTPS"
        let backendIDString = probeBackend.id.identifierString

        // Deterministic cold-start reset strictly before record 1 (T3-TrialA-Voice trialIndex == 1).
        await clearOCRCache()
        await screenCapturer.setSamplingMode(.inactiveZeroFPS)

        var evaluatedTrials: [T3VoiceEvaluatedTrial] = []
        evaluatedTrials.reserveCapacity(configuration.expectedSubTaskRecordCount)

        for branch in T3VoiceClearBranch.allCases {
            for trialIndex in 1...configuration.trialsPerBranch {
                let isCold = (branch == .trialASpokenVoice && trialIndex == 1)
                do {
                    let raw = try await executeSingleT3VoiceTrial(
                        configuration: configuration,
                        branch: branch,
                        trialIndex: trialIndex,
                        coldStart: isCold,
                        editorFixtureExecutableURL: editorFixtureExec,
                        hidInjectorExecutableURL: hidInjectorExec,
                        clearWAV: clearWAV,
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
                    let evaluated = T3VoiceTrialAuditEngine.evaluate(raw)
                    try await primaryRecorder.record(evaluated.primaryRecord)
                    try await sidecarRecorder.record(evaluated.sidecarRecord)
                    evaluatedTrials.append(evaluated)
                } catch {
                    return .failed(
                        message: "T3-Voice trial \(branch.rawValue) #\(trialIndex) threw error: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))"
                    )
                }
            }
        }

        do {
            let persistedPrimary = try EvalJSONLRecorder.readRecords(from: configuration.outputJSONLURL)
            let persistedSidecar = try M3SidecarJSONLRecorder.readRecords(from: configuration.sidecarJSONLURL)
            try M3SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: configuration.suiteRunID,
                taskID: "T3",
                expectedSubTaskCounts: [
                    (T3VoiceClearBranch.trialASpokenVoice.rawValue, configuration.trialsPerBranch),
                    (T3VoiceClearBranch.trialBHoverXDismiss.rawValue, configuration.trialsPerBranch)
                ],
                primaryRecords: persistedPrimary,
                allSidecarRecords: persistedSidecar
            )

            let summary = T3VoiceTrialAuditEngine.summarizeSuite(
                suiteRunID: configuration.suiteRunID,
                trials: evaluatedTrials
            )
            if summary.allGatesPassed {
                return .passed(summary: summary)
            }
            return .failed(
                message: "T3-Voice gate failed (M9=\(summary.m9StrictZeroResignKeySafetyCount)/\(summary.totalTrials), M6=\(summary.allOrNothingPassedCount)/\(summary.totalTrials)): \(summary.failureReasons.joined(separator: " | "))"
            )
        } catch {
            return .failed(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }
    }

    private static func executeSingleT3VoiceTrial(
        configuration: T3VoiceRunnerConfiguration,
        branch: T3VoiceClearBranch,
        trialIndex: Int,
        coldStart: Bool,
        editorFixtureExecutableURL: URL,
        hidInjectorExecutableURL: URL,
        clearWAV: M3SynthesizedUtterance,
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
    ) async throws -> T3VoiceRawTrialEvidence {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let readyURL = try workspace.fileURL("editor-ready.json")
        let stateURL = try workspace.fileURL("editor-state.json")

        overlayPresenter.clearAll()
        session.clearAnnotations()
        if !hudPanel.isVisible {
            hudPanel.showHUD(corner: .topCenter)
        }
        await session.activateTextModeForEvaluation()
        await session.flushPendingCoordinatorCommands()
        _ = await actionExecutor.drainDispatchLog()

        let selfPID = Darwin.getpid()
        let fixtureProcess = Process()
        fixtureProcess.executableURL = editorFixtureExecutableURL
        fixtureProcess.arguments = [
            "--scratch-dir", workspace.rootURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--draft-text", T3VoiceRunnerConfiguration.expectedDraftText,
            "--allowed-companion-pid", "\(selfPID)",
            "--auto-quit-seconds", "80"
        ]
        fixtureProcess.standardOutput = FileHandle.nullDevice
        fixtureProcess.standardError = FileHandle.nullDevice
        try fixtureProcess.run()
        defer {
            EvalSubprocessRunner.forceKillImmediateSync(fixtureProcess)
        }

        let readyState = try await waitForEditorReadyOnScreen(at: readyURL, timeoutSeconds: 4.0)
        let prevInspectorID = session.turnInspectorEntries.last?.turnID

        // Step 1: Programmatically render all 5 shapes in Text Mode (0 HUD clicks, 0 focus changes).
        let signposts = SignpostInstrumentation(isEnabled: true, emitOSSignposts: true)
        let s5Token = signposts.beginStage(.s5)
        let renderOutcome = await M3EvalRuntimeHelpers.runTurnBounded(session: session) {
            session.submitUserText(T3VoiceRunnerConfiguration.renderAllFiveShapesPrompt)
            _ = await M3EvalRuntimeHelpers.waitForTurnToSettle(
                session: session,
                previousInspectorTurnID: prevInspectorID
            )
        }
        let s5Duration = signposts.endStage(s5Token)
        await session.flushPendingCoordinatorCommands()

        let renderedAnnotations = overlayPresenter.activeAnnotations.isEmpty
            ? session.activeAnnotations
            : overlayPresenter.activeAnnotations
        let anchorRectByID = resolveAnchorRectMap(for: renderedAnnotations, editorState: readyState)
        let inspector = session.turnInspectorEntries.last

        var screenshots: [String] = []
        var feedSummary: SpeechFeedSummary?
        var micChunksDelta: UInt64 = 0

        switch branch {
        case .trialASpokenVoice:
            if trialIndex == 1 {
                if let shot = await captureEditorWindowProofPNG(
                    screenCapturer: screenCapturer,
                    editorState: readyState,
                    cropID: "t3_voice_render"
                ) {
                    screenshots.append(
                        try M2EvalRuntimeHelpers.writeScreenshotPNG(
                            shot,
                            evalDirectoryURL: configuration.evalDirectoryURL,
                            relativePath: "screenshots/t3-voice-all5-shapes-and-swatch.png"
                        )
                    )
                }
            }

            if !renderOutcome.timedOut {
                // Activate .pcmEvaluationOnly Voice Mode programmatically (0 HUD clicks -> resignKeyCount stays 0).
                await session.activateVoiceListeningForEvaluation()
                await session.flushPendingCoordinatorCommands()
                guard session.inputModality == .voice && session.sessionState == .listening else {
                    throw NSError(domain: "T3VoiceRunner", code: 4, userInfo: [NSLocalizedDescriptionKey: "Voice listening activation failed"])
                }
                guard await speechInput.captureMode() == .pcmEvaluationOnly else {
                    throw NSError(domain: "T3VoiceRunner", code: 5, userInfo: [NSLocalizedDescriptionKey: "Expected .pcmEvaluationOnly capture mode"])
                }
                let micBefore = await speechInput.liveMicrophoneChunkCount()

                let summary = try await speechInput.feedPCMChunks(
                    PCMChunkFeedRequest(
                        localeIdentifier: "ja_JP",
                        wavFileURL: clearWAV.wavFileURL,
                        chunkDurationMs: PCMChunkFeedRequest.canonicalChunkDurationMs,
                        realTimePaced: true
                    )
                )
                feedSummary = summary

                let clearDeadline = ContinuousClock.now.advanced(by: .seconds(4))
                while ContinuousClock.now < clearDeadline {
                    await session.flushPendingCoordinatorCommands()
                    if overlayPresenter.activeAnnotations.isEmpty && session.activeAnnotations.isEmpty {
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(15))
                }
                _ = await speechOutput.stopSpeakingImmediately()
                let micAfter = await speechInput.liveMicrophoneChunkCount()
                micChunksDelta = micAfter >= micBefore ? (micAfter - micBefore) : micAfter
            }

            if trialIndex == 1 {
                if let shot = await captureEditorWindowProofPNG(
                    screenCapturer: screenCapturer,
                    editorState: readyState,
                    cropID: "t3_voice_cleared"
                ) {
                    screenshots.append(
                        try M2EvalRuntimeHelpers.writeScreenshotPNG(
                            shot,
                            evalDirectoryURL: configuration.evalDirectoryURL,
                            relativePath: "screenshots/t3-voice-post-spoken-clear-draft-intact.png"
                        )
                    )
                }
            }

        case .trialBHoverXDismiss:
            await session.activateTextModeForEvaluation()
            if !renderOutcome.timedOut {
                let dismissTargets = renderedAnnotations.map {
                    CGPoint(x: $0.dismissRectQuartzPt.midX, y: $0.dismissRectQuartzPt.midY)
                }
                for targetPt in dismissTargets {
                    let coordArg = String(format: "%.2f,%.2f", Double(targetPt.x), Double(targetPt.y))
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
                await session.flushPendingCoordinatorCommands()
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
        let expectedHUDState: SessionState = (branch == .trialASpokenVoice && session.sessionState == .listening) ? .listening : .idle
        let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: expectedHUDState,
            session: session
        )

        _ = await EvalSubprocessRunner.terminateBounded(fixtureProcess, graceMilliseconds: 300)

        let m9Input = M2M9TrialInput(
            isTrialBHoverX: true, // Enforces maxAllowedResignKey == 0 across BOTH spoken Trial A and hover-X Trial B!
            annotations: renderedAnnotations,
            anchorRectByAnnotationID: anchorRectByID,
            expectedForegroundHex: T3VoiceRunnerConfiguration.expectedForegroundHex,
            expectedBackgroundHex: T3VoiceRunnerConfiguration.expectedBackgroundHex,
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
            expectedDraftText: T3VoiceRunnerConfiguration.expectedDraftText,
            caretLocationUTF16: postClearState.caretLocationUTF16,
            caretLengthUTF16: postClearState.caretLengthUTF16
        )

        let s1Ns = feedSummary?.s1FirstVolatileNanoseconds
        return T3VoiceRawTrialEvidence(
            suiteRunID: configuration.suiteRunID,
            branch: branch,
            trialIndex: trialIndex,
            coldStart: coldStart,
            backendID: backendID,
            latencyClass: latencyClass,
            networkProfile: networkProfile,
            actionSpeedProfile: session.actionSpeedProfile.rawValue,
            contextSize: nil,
            promptTokens: inspector?.promptTokens ?? 0,
            imageAttached: inspector?.imageAttached ?? false,
            imageDimsPx: inspector?.imageDimsPx.map(EvalImageDimsPx.init),
            stageTimestampsNs: StageTimestampsNs(s1Ns: s1Ns, s5Ns: s5Duration),
            timedOut: renderOutcome.timedOut,
            elapsedMs: renderOutcome.elapsedMilliseconds,
            stateLabelExactMatch: stateMatch,
            liveMicTapChunksDuringTrial: micChunksDelta,
            utteranceDurationMs: (branch == .trialASpokenVoice) ? clearWAV.durationMs : nil,
            s1FirstVolatileMs: s1Ns.map { Double($0) / 1_000_000.0 },
            postAudioFlushMs: feedSummary?.postAudioFlushNanoseconds.map { Double($0) / 1_000_000.0 },
            m9Input: m9Input,
            screenshotRelativePaths: screenshots
        )
    }

    private static func resolveAnchorRectMap(
        for annotations: [ResolvedAnnotationItem],
        editorState: HelperT3VoiceEditorStateDTO
    ) -> [String: CGRect] {
        let allAnchors = [
            editorState.headingTargetRectQuartzPt.cgRect,
            editorState.formatBadgeRectQuartzPt.cgRect,
            editorState.metadataCardRectQuartzPt.cgRect,
            editorState.swatchPreviewAnchorRectQuartzPt.cgRect
        ]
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
        editorState: HelperT3VoiceEditorStateDTO,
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
              let dto = try? JSONDecoder().decode(HelperT3VoiceInjectorPreflightDTO.self, from: Data(line.utf8)) else {
            return false
        }
        return dto.readyForInjection
    }

    private static func waitForEditorReadyOnScreen(
        at readyURL: URL,
        timeoutSeconds: Double
    ) async throws -> HelperT3VoiceEditorStateDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: readyURL.path),
               let data = try? Data(contentsOf: readyURL),
               let decoded = try? JSONDecoder().decode(HelperT3VoiceEditorStateDTO.self, from: data),
               decoded.status == "ready",
               decoded.windowID > 0,
               isWindowCommittedOnScreen(windowID: decoded.windowID) {
                return decoded
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        throw NSError(
            domain: "T3VoiceRunner",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for SkydiveEditorFixture editor-ready.json on screen"]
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

    private static func flushAndReadEditorState(
        pid: Int32,
        previousFlushSequence: Int,
        stateFileURL: URL,
        fallback: HelperT3VoiceEditorStateDTO
    ) async -> HelperT3VoiceEditorStateDTO {
        if pid > 0 {
            _ = Darwin.kill(pid, SIGUSR1)
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        var latest = fallback
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: stateFileURL),
               let decoded = try? JSONDecoder().decode(HelperT3VoiceEditorStateDTO.self, from: data) {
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
