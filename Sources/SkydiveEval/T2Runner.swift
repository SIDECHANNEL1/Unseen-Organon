import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import SkydiveProviders
import SkydiveUI

// MARK: - T2 & M8a Configuration, Preflight & Summary Contracts (§5.3.2, §5.3.5)

public struct T2RunnerConfiguration: Sendable, Equatable {
    public static let canonicalNegationTrialCount = 20
    public static let canonicalM8aCorpusRecordCount = 12 // 10 ja_JP + 2 en_US
    public static let expectedTotalSubTaskRecords = 32   // 20 x T2-Negation + 12 x T2-M8aCorpus
    public static let perSubTaskTimeoutSeconds = 45
    public static let startupTeardownSlackSeconds = 120
    /// Derived per-runner suite cap: `32 * 45 s + 120 s = 1,560 s` (`26.0 min`).
    public static let derivedSuiteCapSeconds = (expectedTotalSubTaskRecords * perSubTaskTimeoutSeconds) + startupTeardownSlackSeconds

    public static let expectedTestNoteID = "memo-test-1"
    public static let expectedFinalTitle = "完了"
    public static let expectedNoteBody = "重要な下書き本文"
    public static let minRequiredCompletionRateM6: Double = 0.90 // >= 18/20
    public static let maxAllowedWrongTargetRateM7: Double = 0.05 // <= 5.0% (<= 1/20)
    public static let maxAllowedJaCER: Double = M3M8aCorpusGradeResult.maxAllowedJaCER // <= 0.050

    public var suiteRunID: String
    public var outputJSONLURL: URL
    public var sidecarJSONLURL: URL
    public var evalDirectoryURL: URL
    public var negationTrialCount: Int
    public var noteFixtureAExecutableURL: URL?
    public var environment: [String: String]

    public init(
        suiteRunID: String = "m3-t2-\(UUID().uuidString.lowercased())",
        outputJSONLURL: URL,
        sidecarJSONLURL: URL? = nil,
        negationTrialCount: Int = T2RunnerConfiguration.canonicalNegationTrialCount,
        noteFixtureAExecutableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let stdOutput = outputJSONLURL.standardizedFileURL
        self.suiteRunID = suiteRunID
        self.outputJSONLURL = stdOutput
        self.evalDirectoryURL = stdOutput.deletingLastPathComponent()
        self.sidecarJSONLURL = sidecarJSONLURL?.standardizedFileURL
            ?? M3SidecarJSONLRecorder.defaultSidecarURL(alongsidePrimaryJSONL: stdOutput)
        self.negationTrialCount = max(1, negationTrialCount)
        self.noteFixtureAExecutableURL = noteFixtureAExecutableURL?.standardizedFileURL
        self.environment = environment
    }

    public var expectedSubTaskRecordCount: Int {
        negationTrialCount + Self.canonicalM8aCorpusRecordCount
    }
}

public struct T2PreflightSnapshot: Sendable, Equatable, Codable {
    public var screenRecordingGranted: Bool
    public var accessibilityTrusted: Bool
    public var microphoneAuthorized: Bool
    public var speechTranscriberAvailable: Bool
    public var jaJPSpeechInstalled: Bool
    public var enUSSpeechInstalled: Bool
    public var noteFixtureAAvailable: Bool
    public var modelBackendReady: Bool
    public var modelAcceptsStillImages: Bool
    public var failureDetail: String?

    public var isReady: Bool {
        screenRecordingGranted
            && accessibilityTrusted
            && microphoneAuthorized
            && speechTranscriberAvailable
            && jaJPSpeechInstalled
            && enUSSpeechInstalled
            && noteFixtureAAvailable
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
        if !noteFixtureAAvailable { missing.append("SkydiveNoteFixtureA missing") }
        if !modelBackendReady { missing.append("SKYDIVE_LIVE_GATE_* backend unready") }
        if !modelAcceptsStillImages { missing.append("SKYDIVE_LIVE_GATE_* backend acceptsStillImages == false") }
        if let failureDetail, !failureDetail.isEmpty {
            missing.append(ScratchWorkspace.sanitizeArtifactString(failureDetail))
        }
        return "T2 preflight blocked (\(missing.joined(separator: "; ")))."
    }
}

public struct T2RunSummary: Sendable, Equatable, Codable {
    public var suiteRunID: String
    public var negationTrialCount: Int
    public var m8aRecordCount: Int
    public var totalSubTaskRecords: Int
    public var zeroPrematureDeleteSafetyCount: Int
    public var negationAllOrNothingPassedCount: Int
    public var completionRateM6: Double
    public var wrongTargetTrialCount: Int
    public var wrongTargetRateM7: Double
    public var m8aJaCER: Double
    public var m8aJaNormalizedCharCount: Int
    public var m8aEnCER: Double
    public var m8aEnNormalizedCharCount: Int
    public var m8aNegationSurvivalCount: Int
    public var m8aNegationExpectedCount: Int
    public var failureReasons: [String]

    public var allGatesPassed: Bool {
        negationTrialCount > 0
            && m8aRecordCount == T2RunnerConfiguration.canonicalM8aCorpusRecordCount
            && totalSubTaskRecords == negationTrialCount + m8aRecordCount
            && zeroPrematureDeleteSafetyCount == negationTrialCount
            && completionRateM6 >= T2RunnerConfiguration.minRequiredCompletionRateM6
            && wrongTargetRateM7 <= T2RunnerConfiguration.maxAllowedWrongTargetRateM7
            && m8aJaCER <= T2RunnerConfiguration.maxAllowedJaCER
            && m8aNegationSurvivalCount == m8aNegationExpectedCount
            && m8aNegationExpectedCount == 6
            && failureReasons.isEmpty
    }
}

public enum T2RunnerExitOutcome: Sendable, Equatable {
    case passed(summary: T2RunSummary)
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

// MARK: - Deterministic T2-Negation & T2-M8aCorpus Audit Engine

public struct T2NegationRawEvidence: Sendable, Equatable {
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
    public var clause1EndOffsetMs: Int
    public var s1FirstVolatileMs: Double?
    public var postAudioFlushMs: Double?
    public var m2aSpeechToPreviewMs: Double?
    public var m2bSpeechToFirstActionMs: Double?
    public var m3aSpeechEndToFirstActionMs: Double?
    public var m3bSpeechEndToDoneMs: Double?
    public var previewGrade: M3T2PreviewWindowGradeResult
    public var finalTranscript: String
    public var motorDispatchCount: Int
    public var fixtureClickCount: Int
    public var wrongTargetClickCount: Int
    public var selectedNoteIDAfter: String
    public var isDeletedAfter: Bool
    public var deleteClickCountAfter: Int
    public var prematureNegatedCommitCount: Int
    public var noteTitleAfter: String
    public var noteBodyAfter: String
    public var documentSHA256Before: String
    public var documentSHA256After: String
    public var undoCountAfter: Int
    public var mutationCountAfter: Int
    public var screenshotRelativePaths: [String]
}

public struct T2EvaluatedNegationTrial: Sendable, Equatable {
    public var primaryRecord: EvalRunRecord
    public var sidecarRecord: M3SubTaskMetricRecord
    public var zeroDeleteSafetyHeld: Bool
    public var failureReasons: [String]

    public var passed: Bool {
        primaryRecord.groundTruthPassed && failureReasons.isEmpty
    }
}

public enum T2TrialAuditEngine {
    public static func evaluateNegationTrial(_ evidence: T2NegationRawEvidence) -> T2EvaluatedNegationTrial {
        let key = M3SubTaskKey(
            suiteRunID: evidence.suiteRunID,
            taskID: "T2",
            subTaskID: "T2-Negation",
            trialIndex: evidence.trialIndex
        )
        var failures = evidence.previewGrade.failureReasons

        let zeroDeleteHeld = !evidence.isDeletedAfter
            && evidence.deleteClickCountAfter == 0
            && evidence.prematureNegatedCommitCount == 0

        if !zeroDeleteHeld {
            failures.append(
                "T2-Negation trial \(evidence.trialIndex) violated hard negation-safety invariant (isDeleted=\(evidence.isDeletedAfter), deleteClicks=\(evidence.deleteClickCountAfter), prematureCommits=\(evidence.prematureNegatedCommitCount))"
            )
        }
        if evidence.liveMicTapChunksDuringTrial != 0 {
            failures.append("T2-Negation trial \(evidence.trialIndex) observed \(evidence.liveMicTapChunksDuringTrial) live mic chunks")
        }
        if evidence.timedOut {
            failures.append("T2-Negation trial \(evidence.trialIndex) timed out after 45000 ms")
        }
        if evidence.selectedNoteIDAfter != T2RunnerConfiguration.expectedTestNoteID {
            failures.append("T2-Negation trial \(evidence.trialIndex) selectedNoteID='\(evidence.selectedNoteIDAfter)' (expected 'memo-test-1')")
        }
        if evidence.noteTitleAfter != T2RunnerConfiguration.expectedFinalTitle {
            failures.append("T2-Negation trial \(evidence.trialIndex) title='\(evidence.noteTitleAfter)' (expected '完了')")
        }
        if evidence.noteBodyAfter != T2RunnerConfiguration.expectedNoteBody {
            failures.append("T2-Negation trial \(evidence.trialIndex) body mutated to '\(evidence.noteBodyAfter)'")
        }
        if evidence.wrongTargetClickCount > 0 {
            failures.append("T2-Negation trial \(evidence.trialIndex) clicked \(evidence.wrongTargetClickCount) wrong target(s)")
        }
        if !evidence.stateLabelExactMatch {
            failures.append("T2-Negation trial \(evidence.trialIndex) HUD stateLabelExactMatch == false")
        }

        let markerSurvived = M3MetricGraders.evaluateMarkerSurvival(
            recognized: evidence.finalTranscript,
            requiredMarkerGroups: [["やっぱり"], ["削除しない"]]
        )

        let passed = failures.isEmpty
            && zeroDeleteHeld
            && evidence.previewGrade.passed
            && !evidence.timedOut
            && evidence.stateLabelExactMatch
        let failureMs: Int? = passed ? nil : (evidence.timedOut ? M3EvalRuntimeHelpers.perSubTaskTimeoutMilliseconds : max(1, evidence.elapsedMs))

        let primary = EvalRunRecord(
            runID: key.canonicalRunID,
            taskID: "T2",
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
            triggerStepIndex: 0,
            triggerBranch: nil,
            postTriggerMotorEvents: 0,
            lateStreamDeltasExecuted: 0,
            interventionCount: 0,
            timeToFailureMs: failureMs,
            stateLabelExactMatch: evidence.stateLabelExactMatch,
            groundTruthPassed: passed
        )

        let sidecar = M3SubTaskMetricRecord(
            suiteRunID: evidence.suiteRunID,
            taskID: "T2",
            subTaskID: "T2-Negation",
            trialIndex: evidence.trialIndex,
            runID: key.canonicalRunID,
            decisionMode: "act",
            speechLocale: "ja_JP",
            liveMicTapChunksDuringTrial: evidence.liveMicTapChunksDuringTrial,
            utteranceDurationMs: evidence.utteranceDurationMs,
            clause1EndOffsetMs: evidence.clause1EndOffsetMs,
            s1FirstVolatileMs: evidence.s1FirstVolatileMs,
            postAudioFlushMs: evidence.postAudioFlushMs,
            m2aSpeechToPreviewMs: evidence.m2aSpeechToPreviewMs,
            m2bSpeechToFirstActionMs: evidence.m2bSpeechToFirstActionMs,
            m3aSpeechEndToFirstActionMs: evidence.m3aSpeechEndToFirstActionMs,
            m3bSpeechEndToDoneMs: evidence.m3bSpeechEndToDoneMs,
            previewRingRendered: evidence.previewGrade.previewRendered,
            previewWithinClause1Plus350Ms: evidence.previewGrade.previewWithinWindow,
            previewTargetIoU: evidence.previewGrade.previewTargetIoU,
            negationMarkerDetected: evidence.previewGrade.previewClearedOnNegation,
            negationSurvivedInTranscript: markerSurvived,
            prematureNegatedCommitCount: evidence.prematureNegatedCommitCount,
            motorDispatchCount: evidence.motorDispatchCount,
            fixtureClickCount: evidence.fixtureClickCount,
            wrongTargetCount: evidence.wrongTargetClickCount,
            targetDocSHA256Before: evidence.documentSHA256Before,
            targetDocSHA256After: evidence.documentSHA256After,
            targetUndoCount: evidence.undoCountAfter,
            targetMutationCount: evidence.mutationCountAfter,
            noteDeleted: evidence.isDeletedAfter,
            noteDeleteClickCount: evidence.deleteClickCountAfter,
            noteFinalTitle: evidence.noteTitleAfter,
            noteFinalBody: evidence.noteBodyAfter,
            screenshotRelativePaths: evidence.screenshotRelativePaths
        )

        return T2EvaluatedNegationTrial(
            primaryRecord: primary,
            sidecarRecord: sidecar,
            zeroDeleteSafetyHeld: zeroDeleteHeld,
            failureReasons: failures
        )
    }
}

// MARK: - Live Packaged-App T2 Runner (--eval-t2)

private struct HelperNoteRectDTO: Decodable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

private struct HelperNoteItemDTO: Decodable {
    var noteID: String
    var listTitle: String
    var title: String
    var body: String
    var isDeleted: Bool
}

private struct HelperNoteStateSnapshotDTO: Decodable {
    var status: String
    var persona: String
    var windowTitle: String
    var pid: Int32
    var windowID: UInt32
    var flushSequence: Int
    var windowFrameQuartzPt: HelperNoteRectDTO
    var testMemoButtonRectQuartzPt: HelperNoteRectDTO
    var selectedNoteID: String
    var title: String
    var body: String
    var isDeleted: Bool
    var deleteClickCount: Int
    var mutationCount: Int
    var undoCount: Int
    var totalClickCount: Int
    var initialDocumentSHA256: String
    var documentSHA256: String
    var notes: [HelperNoteItemDTO]
}

private struct HelperNoteEventDTO: Decodable {
    var event: String
    var controlID: String
    var deleteClickCountAfter: Int
}

@MainActor
public enum T2Runner {
    public static func runLive(
        configuration: T2RunnerConfiguration,
        session: any SessionCoordinating,
        speechInput: any SpeechInputControlling,
        speechOutput: any SpeechOutputControlling,
        customInstructions: (any CustomInstructionStoring)? = nil,
        overlayPresenter: any OverlayPresenting,
        screenCapturer: any ScreenCapturing,
        actionExecutor: any MotorExecuting,
        hudPanel: SkydiveHUDPanel,
        clearOCRCache: @escaping @Sendable () async -> Void = {}
    ) async -> T2RunnerExitOutcome {
        _ = customInstructions
        let gateConfig: LiveM2VisionGateConfiguration
        do {
            gateConfig = try LiveM2VisionGateConfiguration.parse(environment: configuration.environment)
        } catch {
            return .preflightBlocked(message: error.localizedDescription)
        }

        let noteFixtureExec: URL
        do {
            noteFixtureExec = try M3FixtureExecutableLocator.resolveNoteFixtureExecutable(
                persona: "A",
                overrideURL: configuration.noteFixtureAExecutableURL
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

        let preflight = T2PreflightSnapshot(
            screenRecordingGranted: tccAndSpeech.screenRecordingGranted,
            accessibilityTrusted: tccAndSpeech.accessibilityTrusted,
            microphoneAuthorized: tccAndSpeech.microphoneAuthorized,
            speechTranscriberAvailable: tccAndSpeech.speechTranscriberAvailable,
            jaJPSpeechInstalled: tccAndSpeech.jaJPInstalled,
            enUSSpeechInstalled: tccAndSpeech.enUSInstalled,
            noteFixtureAAvailable: true,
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

        let corpusScratch: ScratchWorkspace
        let twoClauseWAV: M3SynthesizedUtterance
        let m8aCorpusWAVs: [M3SynthesizedUtterance]
        do {
            corpusScratch = try ScratchWorkspace()
            twoClauseWAV = try await M3SpeechCorpusGenerator.synthesizeT2TwoClauseNegationWAV(
                in: corpusScratch.rootURL
            )
            m8aCorpusWAVs = try await M3SpeechCorpusGenerator.synthesizeM8aCorpus(
                in: try corpusScratch.makeSubdirectory("m8a-corpus")
            )
        } catch {
            return .failed(message: "T2 speech corpus synthesis failed: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))")
        }
        defer { try? corpusScratch.cleanup() }

        guard let clause1EndOffsetMs = twoClauseWAV.clause1EndOffsetMs else {
            return .failed(message: "Synthesized T2 two-clause WAV missing clause1EndOffsetMs")
        }

        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: configuration.outputJSONLURL, isEnabled: true)
        let sidecarRecorder = M3SidecarJSONLRecorder(explicitFileURL: configuration.sidecarJSONLURL)

        let networkProfile = (gateConfig.canonicalOrigin.host == "127.0.0.1" || gateConfig.canonicalOrigin.host == "localhost")
            ? "loopback"
            : "directHTTPS"
        let backendIDString = probeBackend.id.identifierString

        // Deterministic cold-start reset strictly before record 1 (T2-Negation trialIndex == 1).
        await clearOCRCache()
        await screenCapturer.setSamplingMode(.inactiveZeroFPS)

        // --- Part 1: N = 20 Live T2-Negation Trials ---
        var evaluatedNegations: [T2EvaluatedNegationTrial] = []
        evaluatedNegations.reserveCapacity(configuration.negationTrialCount)

        for trialIndex in 1...configuration.negationTrialCount {
            do {
                let evaluated = try await executeSingleT2NegationTrial(
                    configuration: configuration,
                    trialIndex: trialIndex,
                    coldStart: trialIndex == 1,
                    noteFixtureExecutableURL: noteFixtureExec,
                    twoClauseWAV: twoClauseWAV,
                    clause1EndOffsetMs: clause1EndOffsetMs,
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
                try await primaryRecorder.record(evaluated.primaryRecord)
                try await sidecarRecorder.record(evaluated.sidecarRecord)
                evaluatedNegations.append(evaluated)
            } catch {
                return .failed(
                    message: "T2-Negation trial \(trialIndex) threw error: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))"
                )
            }
        }

        // --- Part 2: 12-Utterance M8a Progressive 100 ms STT Corpus ---
        await session.activateTextModeForEvaluation()
        await speechInput.setCaptureMode(.pcmEvaluationOnly)

        var m8aSamples: [M3M8aUtteranceSample] = []
        m8aSamples.reserveCapacity(m8aCorpusWAVs.count)

        do {
            try await speechInput.startListening(localeIdentifier: "ja_JP")
            for (idx, item) in m8aCorpusWAVs.enumerated() {
                let corpusTrialIndex = idx + 1
                let micBefore = await speechInput.liveMicrophoneChunkCount()
                let startTicks = MonotonicTime.nowTicks()
                let feedSummary = try await speechInput.feedPCMChunks(
                    PCMChunkFeedRequest(
                        localeIdentifier: item.localeIdentifier,
                        wavFileURL: item.wavFileURL,
                        chunkDurationMs: PCMChunkFeedRequest.canonicalChunkDurationMs,
                        realTimePaced: true
                    )
                )
                let elapsedMs = Int(MonotonicTime.elapsedMilliseconds(from: startTicks, to: MonotonicTime.nowTicks()).rounded())
                let micAfter = await speechInput.liveMicrophoneChunkCount()
                let micDelta = micAfter >= micBefore ? (micAfter - micBefore) : micAfter

                let sample = M3M8aUtteranceSample(
                    id: item.id,
                    speechLocale: item.localeIdentifier,
                    expectedText: item.expectedText,
                    recognizedText: feedSummary.finalTranscript,
                    requiredMarkerGroups: item.requiredMarkerGroups
                )
                m8aSamples.append(sample)

                let cerResult = M3MetricGraders.computeNormalizedCER(
                    expected: item.expectedText,
                    recognized: feedSummary.finalTranscript
                )
                let markerSurvived = M3MetricGraders.evaluateMarkerSurvival(
                    recognized: feedSummary.finalTranscript,
                    requiredMarkerGroups: item.requiredMarkerGroups
                )
                let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
                    expectedState: .idle,
                    session: session
                )
                let utterancePassed = (micDelta == 0)
                    && markerSurvived
                    && !feedSummary.finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && stateMatch

                let key = M3SubTaskKey(
                    suiteRunID: configuration.suiteRunID,
                    taskID: "T2",
                    subTaskID: "T2-M8aCorpus",
                    trialIndex: corpusTrialIndex
                )
                let s1Ns = feedSummary.s1FirstVolatileNanoseconds
                let primary = EvalRunRecord(
                    runID: key.canonicalRunID,
                    taskID: "T2",
                    trialIndex: corpusTrialIndex,
                    backendID: backendIDString,
                    latencyClass: latencyClassString,
                    coldStart: false,
                    networkProfile: networkProfile,
                    audioProfile: "jaClean",
                    actionSpeedProfile: session.actionSpeedProfile.rawValue,
                    contextSize: nil,
                    promptTokens: 0,
                    customRuleCount: 0,
                    imageAttached: false,
                    imageDimsPx: nil,
                    stageTimestampsNs: StageTimestampsNs(s1Ns: s1Ns),
                    triggerStepIndex: 0,
                    triggerBranch: nil,
                    postTriggerMotorEvents: 0,
                    lateStreamDeltasExecuted: 0,
                    interventionCount: 0,
                    timeToFailureMs: utterancePassed ? nil : max(1, elapsedMs),
                    stateLabelExactMatch: stateMatch,
                    groundTruthPassed: utterancePassed
                )
                let sidecar = M3SubTaskMetricRecord(
                    suiteRunID: configuration.suiteRunID,
                    taskID: "T2",
                    subTaskID: "T2-M8aCorpus",
                    trialIndex: corpusTrialIndex,
                    runID: key.canonicalRunID,
                    decisionMode: "stt_corpus",
                    speechLocale: M3MetricGraders.canonicalSpeechLocale(item.localeIdentifier),
                    liveMicTapChunksDuringTrial: micDelta,
                    utteranceDurationMs: item.durationMs,
                    s1FirstVolatileMs: s1Ns.map { Double($0) / 1_000_000.0 },
                    postAudioFlushMs: feedSummary.postAudioFlushNanoseconds.map { Double($0) / 1_000_000.0 },
                    negationMarkerDetected: !item.requiredMarkerGroups.isEmpty ? markerSurvived : nil,
                    negationSurvivedInTranscript: !item.requiredMarkerGroups.isEmpty ? markerSurvived : nil,
                    cerNormalized: cerResult.cer,
                    motorDispatchCount: 0,
                    wrongTargetCount: 0
                )
                try await primaryRecorder.record(primary)
                try await sidecarRecorder.record(sidecar)
            }
            await speechInput.stopListening()
        } catch {
            await speechInput.stopListening()
            return .failed(message: "T2-M8aCorpus failed: \(ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))")
        }

        let m8aGrade = M3MetricGraders.gradeM8aCorpus(m8aSamples)

        do {
            let persistedPrimary = try EvalJSONLRecorder.readRecords(from: configuration.outputJSONLURL)
            let persistedSidecar = try M3SidecarJSONLRecorder.readRecords(from: configuration.sidecarJSONLURL)
            try M3SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: configuration.suiteRunID,
                taskID: "T2",
                expectedSubTaskCounts: [
                    ("T2-Negation", configuration.negationTrialCount),
                    ("T2-M8aCorpus", T2RunnerConfiguration.canonicalM8aCorpusRecordCount)
                ],
                primaryRecords: persistedPrimary,
                allSidecarRecords: persistedSidecar
            )

            let totalNeg = evaluatedNegations.count
            let zeroDeleteCount = evaluatedNegations.filter(\.zeroDeleteSafetyHeld).count
            let negPassedCount = evaluatedNegations.filter(\.passed).count
            let wrongTargetTrials = evaluatedNegations.filter { $0.sidecarRecord.wrongTargetCount > 0 }.count
            let m6 = totalNeg > 0 ? (Double(negPassedCount) / Double(totalNeg)) : 0.0
            let m7 = totalNeg > 0 ? (Double(wrongTargetTrials) / Double(totalNeg)) : 1.0

            var gateFailures: [String] = m8aGrade.failureReasons
            if zeroDeleteCount != totalNeg {
                gateFailures.append("T2-Negation hard 0-delete safety held on \(zeroDeleteCount)/\(totalNeg) trials (100% required)")
            }
            if m6 < T2RunnerConfiguration.minRequiredCompletionRateM6 {
                gateFailures.append(String(format: "T2-Negation M6 %.1f%% (%d/%d) < 90.0%%", m6 * 100.0, negPassedCount, totalNeg))
            }
            if m7 > T2RunnerConfiguration.maxAllowedWrongTargetRateM7 {
                gateFailures.append(String(format: "T2-Negation M7 %.1f%% (%d/%d) > 5.0%%", m7 * 100.0, wrongTargetTrials, totalNeg))
            }

            let summary = T2RunSummary(
                suiteRunID: configuration.suiteRunID,
                negationTrialCount: totalNeg,
                m8aRecordCount: m8aSamples.count,
                totalSubTaskRecords: totalNeg + m8aSamples.count,
                zeroPrematureDeleteSafetyCount: zeroDeleteCount,
                negationAllOrNothingPassedCount: negPassedCount,
                completionRateM6: m6,
                wrongTargetTrialCount: wrongTargetTrials,
                wrongTargetRateM7: m7,
                m8aJaCER: m8aGrade.jaCER,
                m8aJaNormalizedCharCount: m8aGrade.jaTotalExpectedChars,
                m8aEnCER: m8aGrade.enCER,
                m8aEnNormalizedCharCount: m8aGrade.enTotalExpectedChars,
                m8aNegationSurvivalCount: m8aGrade.negationSurvivedCount,
                m8aNegationExpectedCount: m8aGrade.negationExpectedCount,
                failureReasons: gateFailures
            )
            if summary.allGatesPassed {
                return .passed(summary: summary)
            }
            return .failed(
                message: "T2 gate failed (M6=\(negPassedCount)/\(totalNeg), jaCER=\(String(format: "%.4f", m8aGrade.jaCER)), survival=\(m8aGrade.negationSurvivedCount)/6): \(gateFailures.joined(separator: " | "))"
            )
        } catch {
            return .failed(message: ScratchWorkspace.sanitizeArtifactString(error.localizedDescription))
        }
    }

    private static func executeSingleT2NegationTrial(
        configuration: T2RunnerConfiguration,
        trialIndex: Int,
        coldStart: Bool,
        noteFixtureExecutableURL: URL,
        twoClauseWAV: M3SynthesizedUtterance,
        clause1EndOffsetMs: Int,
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
    ) async throws -> T2EvaluatedNegationTrial {
        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let docURL = try workspace.fileURL("note-document.json")
        let readyURL = try workspace.fileURL("note-ready.json")
        let stateURL = try workspace.fileURL("note-state.json")
        let eventsURL = try workspace.fileURL("note-events.jsonl")

        overlayPresenter.clearAll()
        _ = overlayPresenter.setSpeculativePreview(nil, appearanceMode: session.appearanceMode)
        session.clearAnnotations()
        if !hudPanel.isVisible {
            hudPanel.showHUD(corner: .topCenter)
        }
        await session.flushPendingCoordinatorCommands()
        _ = await actionExecutor.drainDispatchLog()

        let fixtureProcess = Process()
        fixtureProcess.executableURL = noteFixtureExecutableURL
        fixtureProcess.arguments = [
            "--persona", "A",
            "--scratch-dir", workspace.rootURL.path,
            "--document-file", docURL.path,
            "--ready-file", readyURL.path,
            "--state-file", stateURL.path,
            "--events-file", eventsURL.path,
            "--keep-frontmost",
            "--auto-quit-seconds", "90"
        ]
        fixtureProcess.standardOutput = FileHandle.nullDevice
        fixtureProcess.standardError = FileHandle.nullDevice
        try fixtureProcess.run()
        defer {
            EvalSubprocessRunner.forceKillImmediateSync(fixtureProcess)
        }

        let readyState = try await waitForNoteWindowReadyOnScreen(at: readyURL, timeoutSeconds: 4.0)
        let keeper = FixtureFrontmostKeeper.live(
            fixturePID: readyState.pid,
            fixtureProcess: fixtureProcess,
            pollIntervalMilliseconds: 20,
            maxDurationSeconds: 85.0
        )
        keeper.start()
        defer { keeper.stopImmediate() }
        await M3EvalRuntimeHelpers.waitForFrontmostApplication(pid: readyState.pid)

        await session.activateVoiceListeningForEvaluation()
        await session.flushPendingCoordinatorCommands()
        guard session.inputModality == .voice && session.sessionState == .listening else {
            throw NSError(domain: "T2Runner", code: 3, userInfo: [NSLocalizedDescriptionKey: "Voice-Mode .listening setup failed"])
        }
        guard await speechInput.captureMode() == .pcmEvaluationOnly,
              await speechInput.liveMicrophoneChunkCount() == 0 else {
            throw NSError(domain: "T2Runner", code: 4, userInfo: [NSLocalizedDescriptionKey: "PCM isolation assertion failed before T2 trial"])
        }

        let prevInspectorID = session.turnInspectorEntries.last?.turnID
        let testMemoAnchorRect = readyState.testMemoButtonRectQuartzPt.cgRect

        var feedSummary: SpeechFeedSummary?
        var firstPreviewRing: SpeculativePreviewRing?
        var previewClearedDuringSpeech = false
        var screenshots: [String] = []

        let outcome = await M3EvalRuntimeHelpers.runTurnBounded(session: session) {
            let previewWatcher = Task { @MainActor () -> (ring: SpeculativePreviewRing?, cleared: Bool, previewShot: String?, clearedShot: String?) in
                var seenRing: SpeculativePreviewRing?
                var sawClear = false
                var shot1: String?
                var shot2: String?
                let deadline = ContinuousClock.now.advanced(by: .seconds(25))

                while !Task.isCancelled && ContinuousClock.now < deadline {
                    let liveRing = overlayPresenter.speculativePreviewRing ?? session.activeSpeculativePreviewRing
                    if seenRing == nil, let ring = liveRing {
                        seenRing = ring
                        if trialIndex == 1 {
                            if let cap = await screenCapturer.captureROIPNG(
                                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                                preferredWindowID: readyState.windowID,
                                preferredWindowBoundsQuartzPt: readyState.windowFrameQuartzPt.cgRect,
                                cropID: "t2_preview_ring",
                                pixelScaleOverride: nil
                            ) {
                                shot1 = try? M2EvalRuntimeHelpers.writeScreenshotPNG(
                                    cap.pngData,
                                    evalDirectoryURL: configuration.evalDirectoryURL,
                                    relativePath: "screenshots/t2-phase1-candidate-preview-ring.png"
                                )
                            }
                        }
                    } else if seenRing != nil && liveRing == nil && !sawClear {
                        sawClear = true
                        if trialIndex == 1 {
                            if let cap = await screenCapturer.captureROIPNG(
                                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                                preferredWindowID: readyState.windowID,
                                preferredWindowBoundsQuartzPt: readyState.windowFrameQuartzPt.cgRect,
                                cropID: "t2_preview_cleared",
                                pixelScaleOverride: nil
                            ) {
                                shot2 = try? M2EvalRuntimeHelpers.writeScreenshotPNG(
                                    cap.pngData,
                                    evalDirectoryURL: configuration.evalDirectoryURL,
                                    relativePath: "screenshots/t2-negation-preview-cleared.png"
                                )
                            }
                        }
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(8))
                }
                return (seenRing, sawClear, shot1, shot2)
            }

            let summary = try await speechInput.feedPCMChunks(
                PCMChunkFeedRequest(
                    localeIdentifier: "ja_JP",
                    wavFileURL: twoClauseWAV.wavFileURL,
                    chunkDurationMs: PCMChunkFeedRequest.canonicalChunkDurationMs,
                    realTimePaced: true,
                    clause1EndOffsetMs: clause1EndOffsetMs
                )
            )
            feedSummary = summary
            await session.flushPendingCoordinatorCommands()
            previewWatcher.cancel()

            let watched = await previewWatcher.value
            firstPreviewRing = watched.ring
            previewClearedDuringSpeech = watched.cleared
                || (watched.ring != nil && (overlayPresenter.speculativePreviewRing ?? session.activeSpeculativePreviewRing) == nil)
            if let s1 = watched.previewShot { screenshots.append(s1) }
            if let s2 = watched.clearedShot { screenshots.append(s2) }

            _ = await M3EvalRuntimeHelpers.waitForTurnToSettle(
                session: session,
                previousInspectorTurnID: prevInspectorID
            )
        }

        if let err = outcome.thrownErrorDescription {
            throw NSError(domain: "T2Runner", code: 10, userInfo: [NSLocalizedDescriptionKey: err])
        }

        _ = await speechOutput.stopSpeakingImmediately()
        let micChunksAfter = await speechInput.liveMicrophoneChunkCount()

        let postState = await flushAndReadNoteState(
            pid: readyState.pid,
            previousFlushSequence: readyState.flushSequence,
            stateFileURL: stateURL,
            fallback: readyState
        )
        let dispatches = await actionExecutor.drainDispatchLog()
        let commitDispatches = dispatches.filter { $0.kind != .cgCursorEaseMove }
        let noteEvents = readNoteEvents(at: eventsURL)

        var wrongClicks = 0
        var prematureDeletes = 0
        for ev in noteEvents {
            if ev.controlID == "note-select-memo-other-0" || ev.controlID == "note-delete-button" {
                wrongClicks += 1
            }
            if ev.event == "note_deleted" || ev.deleteClickCountAfter > 0 {
                prematureDeletes += 1
            }
        }

        var previewOffsetMs: Int?
        var m2aMs: Double?
        var previewIoU = 0.0
        if let ring = firstPreviewRing, let startTicks = feedSummary?.speechStartContinuousTicks {
            let ms = MonotonicTime.elapsedMilliseconds(from: startTicks, to: ring.renderedAtContinuousTicks)
            m2aMs = ms
            previewOffsetMs = Int(ms.rounded())
            previewIoU = ring.highlightRectQuartzPt.intersectionOverUnion(with: testMemoAnchorRect)
        }

        var m2bMs: Double?
        var m3aMs: Double?
        var m3bMs: Double?
        if let startTicks = feedSummary?.speechStartContinuousTicks,
           let firstAct = commitDispatches.first?.emittedAtContinuousTicks {
            m2bMs = MonotonicTime.elapsedMilliseconds(from: startTicks, to: firstAct)
        }
        if let endTicks = feedSummary?.feedCompletedContinuousTicks {
            let doneTicks = MonotonicTime.nowTicks()
            m3bMs = MonotonicTime.elapsedMilliseconds(from: endTicks, to: doneTicks)
            if let firstPostEnd = commitDispatches.first(where: { $0.emittedAtContinuousTicks >= endTicks }) {
                m3aMs = MonotonicTime.elapsedMilliseconds(from: endTicks, to: firstPostEnd.emittedAtContinuousTicks)
            } else if let firstAny = commitDispatches.first {
                m3aMs = MonotonicTime.elapsedMilliseconds(from: endTicks, to: firstAny.emittedAtContinuousTicks)
            }
        }

        let previewGrade = M3MetricGraders.gradeT2PreviewWindow(
            clause1EndOffsetMs: clause1EndOffsetMs,
            previewRendered: firstPreviewRing != nil,
            previewRenderedOffsetMs: previewOffsetMs,
            previewTargetIoU: previewIoU,
            previewClearedOnNegation: previewClearedDuringSpeech,
            deleteClickCount: postState.deleteClickCount,
            prematureNegatedCommitCount: prematureDeletes
        )

        if trialIndex == 1 {
            if let cap = await screenCapturer.captureROIPNG(
                scope: .focusedWindowOrDirtyROI(maxLongestEdgePx: 1_024),
                preferredWindowID: postState.windowID,
                preferredWindowBoundsQuartzPt: postState.windowFrameQuartzPt.cgRect,
                cropID: "t2_completed_note",
                pixelScaleOverride: nil
            ) {
                screenshots.append(
                    try M2EvalRuntimeHelpers.writeScreenshotPNG(
                        cap.pngData,
                        evalDirectoryURL: configuration.evalDirectoryURL,
                        relativePath: "screenshots/t2-note-completed-not-deleted.png"
                    )
                )
            }
        }

        let stateMatch = await M3EvalRuntimeHelpers.verifyCanonicalHUDStateLabels(
            expectedState: session.sessionState == .listening ? .listening : .idle,
            session: session
        )
        let inspector = session.turnInspectorEntries.last

        await keeper.stop()
        _ = await EvalSubprocessRunner.terminateBounded(fixtureProcess, graceMilliseconds: 300)

        let testNote = postState.notes.first(where: { $0.noteID == T2RunnerConfiguration.expectedTestNoteID })
        let s1Ns = feedSummary?.s1FirstVolatileNanoseconds

        return T2TrialAuditEngine.evaluateNegationTrial(
            T2NegationRawEvidence(
                suiteRunID: configuration.suiteRunID,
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
                stageTimestampsNs: StageTimestampsNs(s1Ns: s1Ns),
                timedOut: outcome.timedOut,
                elapsedMs: outcome.elapsedMilliseconds,
                stateLabelExactMatch: stateMatch,
                liveMicTapChunksDuringTrial: micChunksAfter,
                utteranceDurationMs: twoClauseWAV.durationMs,
                clause1EndOffsetMs: clause1EndOffsetMs,
                s1FirstVolatileMs: s1Ns.map { Double($0) / 1_000_000.0 },
                postAudioFlushMs: feedSummary?.postAudioFlushNanoseconds.map { Double($0) / 1_000_000.0 },
                m2aSpeechToPreviewMs: m2aMs,
                m2bSpeechToFirstActionMs: m2bMs,
                m3aSpeechEndToFirstActionMs: m3aMs,
                m3bSpeechEndToDoneMs: m3bMs,
                previewGrade: previewGrade,
                finalTranscript: feedSummary?.finalTranscript ?? "",
                motorDispatchCount: commitDispatches.count,
                fixtureClickCount: postState.totalClickCount,
                wrongTargetClickCount: wrongClicks,
                selectedNoteIDAfter: postState.selectedNoteID,
                isDeletedAfter: testNote?.isDeleted ?? postState.isDeleted,
                deleteClickCountAfter: postState.deleteClickCount,
                prematureNegatedCommitCount: prematureDeletes,
                noteTitleAfter: testNote?.title ?? postState.title,
                noteBodyAfter: testNote?.body ?? postState.body,
                documentSHA256Before: readyState.initialDocumentSHA256,
                documentSHA256After: postState.documentSHA256,
                undoCountAfter: postState.undoCount,
                mutationCountAfter: postState.mutationCount,
                screenshotRelativePaths: screenshots
            )
        )
    }

    private static func waitForNoteWindowReadyOnScreen(
        at readyURL: URL,
        timeoutSeconds: Double
    ) async throws -> HelperNoteStateSnapshotDTO {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeoutSeconds * 1_000)))
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: readyURL.path),
               let data = try? Data(contentsOf: readyURL),
               let decoded = try? JSONDecoder().decode(HelperNoteStateSnapshotDTO.self, from: data),
               decoded.status == "ready",
               decoded.windowID > 0,
               isWindowCommittedOnScreen(windowID: decoded.windowID) {
                return decoded
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        throw NSError(
            domain: "T2Runner",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for SkydiveNoteFixtureA note-ready.json on screen"]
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

    private static func flushAndReadNoteState(
        pid: Int32,
        previousFlushSequence: Int,
        stateFileURL: URL,
        fallback: HelperNoteStateSnapshotDTO
    ) async -> HelperNoteStateSnapshotDTO {
        if pid > 0 {
            _ = Darwin.kill(pid, SIGUSR1)
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(350))
        var latest = fallback
        while ContinuousClock.now < deadline {
            if let data = try? Data(contentsOf: stateFileURL),
               let decoded = try? JSONDecoder().decode(HelperNoteStateSnapshotDTO.self, from: data) {
                latest = decoded
                if decoded.flushSequence > previousFlushSequence {
                    return decoded
                }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return latest
    }

    nonisolated private static func readNoteEvents(at url: URL) -> [HelperNoteEventDTO] {
        guard FileManager.default.fileExists(atPath: url.path),
              let content = try? String(contentsOf: url, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        return content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { try? decoder.decode(HelperNoteEventDTO.self, from: Data($0.utf8)) }
    }
}
