import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
@testable import SkydiveEval
import XCTest

private final class T1VoicePipeOutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stopFlag = false
    private var stdoutData = Data()
    private var stderrData = Data()

    func markStop() {
        lock.lock()
        stopFlag = true
        lock.unlock()
    }

    func shouldStop() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopFlag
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

    func snapshot() -> (stdout: String, stderr: String) {
        lock.lock()
        defer { lock.unlock() }
        return (
            String(data: stdoutData, encoding: .utf8) ?? "",
            String(data: stderrData, encoding: .utf8) ?? ""
        )
    }
}

final class T1VoiceIntegrationTests: XCTestCase {
    // MARK: - 1. Offline SkydiveApp M3 CLI Flags, Conflict Rejection & Fail-Closed Exit-2 Contract

    func testSkydiveAppM3CLIFlagsHelpConflictingModesAndFailClosedExit2WhenOperatorEnvMissing() throws {
        let skydiveAppExec = try locateBuiltExecutable("SkydiveApp")

        let helpRes = try runProcess(executableURL: skydiveAppExec, arguments: ["--help"])
        XCTAssertEqual(helpRes.status, 0)
        for expectedFlag in [
            "--eval-t1-voice",
            "--eval-t2",
            "--eval-t3-voice",
            "--eval-t9",
            "--seal-m3-manifest"
        ] {
            XCTAssertTrue(helpRes.stdout.contains(expectedFlag), "Usage text missing \(expectedFlag)")
        }

        try ScratchWorkspace.withWorkspace { workspace in
            let t1VoiceURL = try workspace.fileURL("t1-voice.jsonl")
            let t2URL = try workspace.fileURL("t2.jsonl")
            let t3VoiceURL = try workspace.fileURL("t3-voice.jsonl")
            let t9URL = try workspace.fileURL("t9.jsonl")

            let conflictRes = try runProcess(
                executableURL: skydiveAppExec,
                arguments: ["--eval-t1-voice", t1VoiceURL.path, "--eval-t2", t2URL.path]
            )
            XCTAssertEqual(conflictRes.status, 64, "Conflicting M3 CLI eval modes must fail closed with exit 64")

            var scrubbedEnv = ProcessInfo.processInfo.environment
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envBaseURL)
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envModelID)
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envAPIKey)
            scrubbedEnv.removeValue(forKey: LiveTextClickGateConfiguration.envAPIStyle)

            for (flag, outURL) in [
                ("--eval-t1-voice", t1VoiceURL),
                ("--eval-t2", t2URL),
                ("--eval-t3-voice", t3VoiceURL),
                ("--eval-t9", t9URL)
            ] {
                let missingEnvRes = try runProcess(
                    executableURL: skydiveAppExec,
                    arguments: [flag, outURL.path],
                    environment: scrubbedEnv,
                    timeoutSeconds: 15.0
                )
                XCTAssertEqual(
                    missingEnvRes.status,
                    2,
                    "Missing SKYDIVE_LIVE_GATE_* on \(flag) must fail closed with exit 2 (got \(missingEnvRes.status)): \(missingEnvRes.stderr)"
                )
            }
        }
    }

    // MARK: - 2. Offline T1-Voice Preflight, Non-Vacuous < 30 ms TTS Cutoff & 40-Record 23-Key Completeness

    @MainActor
    func testT1VoicePreflightPairedAuditNonVacuousSub30MsTTSCutoffAnd40Record23KeyCompleteness() async throws {
        let ready = T1VoicePreflightSnapshot(
            screenRecordingGranted: true,
            accessibilityTrusted: true,
            microphoneAuthorized: true,
            speechTranscriberAvailable: true,
            jaJPSpeechInstalled: true,
            enUSSpeechInstalled: true,
            chartFixtureAvailable: true,
            modelBackendReady: true,
            modelAcceptsStillImages: true
        )
        XCTAssertTrue(ready.isReady)

        var micDenied = ready
        micDenied.microphoneAuthorized = false
        XCTAssertFalse(micDenied.isReady)
        XCTAssertTrue(micDenied.denialGuidanceMessage().contains("Microphone TCC not authorized"))

        var missingJa = ready
        missingJa.jaJPSpeechInstalled = false
        XCTAssertFalse(missingJa.isReady)
        XCTAssertTrue(missingJa.denialGuidanceMessage().contains("ja_JP speech pack missing"))

        let suiteRunID = "m3-t1-voice-offline-contract"
        let anchorRect = CGRect(x: 100, y: 240, width: 520, height: 52)
        let highlight = anchorRect.insetBy(dx: -3, dy: -3)
        let annotation = ResolvedAnnotationItem(
            id: "a1",
            badgeNumber: 1,
            spec: AnnotationSpec(id: "a1", shape: .box, targetCandidateID: "#e1"),
            displayID: 1,
            anchorRectQuartzPt: anchorRect,
            highlightRectQuartzPt: highlight,
            visualEnvelopeQuartzPt: highlight,
            dismissRectQuartzPt: CGRect(x: 88, y: 228, width: 24, height: 24),
            resolvedForegroundHex: "#38d9f5"
        )

        let workspace = try ScratchWorkspace()
        defer { try? workspace.cleanup() }

        let primaryURL = try workspace.fileURL("t1-voice-runs.jsonl")
        let sidecarURL = try workspace.fileURL("m3-metrics-20261221.jsonl")
        let primaryRecorder = EvalJSONLRecorder(explicitFileURL: primaryURL, isEnabled: true)
        let sidecarRecorder = M3SidecarJSONLRecorder(explicitFileURL: sidecarURL)

        var pairs: [(t1a: T1VoiceEvaluatedSubTask, t1b: T1VoiceEvaluatedSubTask)] = []
        for trialIndex in 1...20 {
            let t1a = T1VoiceTrialAuditEngine.evaluateT1aVoice(
                T1aVoiceRawEvidence(
                    suiteRunID: suiteRunID,
                    trialIndex: trialIndex,
                    coldStart: trialIndex == 1,
                    backendID: "openAICompatible:test",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    networkProfile: "directHTTPS",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    contextSize: nil,
                    promptTokens: 380,
                    imageAttached: true,
                    imageDimsPx: EvalImageDimsPx(width: 600, height: 390),
                    stageTimestampsNs: StageTimestampsNs(s1Ns: 1_090_000_000, s5Ns: 410_000_000),
                    timedOut: false,
                    elapsedMs: 1_640,
                    stateLabelExactMatch: true,
                    liveMicTapChunksDuringTrial: 0,
                    utteranceDurationMs: 1_450.0,
                    s1FirstVolatileMs: 1_090.0,
                    postAudioFlushMs: 120.0,
                    m1SpeechToGuideMs: 1_980.0,
                    ttsSpokenCJKCharCount: 24,
                    activeAnnotations: [annotation],
                    chartTypeControlRectQuartzPt: anchorRect,
                    motorDispatchCount: 0,
                    fixtureClickCount: 0,
                    documentSHA256Before: "sha-seed",
                    documentSHA256After: "sha-seed",
                    undoCountAfter: 0,
                    mutationCountAfter: 0,
                    screenshotRelativePaths: trialIndex == 1 ? ["screenshots/t1a-voice-explain-overlay.png"] : []
                )
            )

            // Trials 1..18 pass (bar + right); trials 19..20 miss post-correction legend (18/20 == 90.0% M6 boundary).
            let legendAfter = (trialIndex <= 18) ? "right" : "bottom"
            let t1b = T1VoiceTrialAuditEngine.evaluateT1bVoiceCorrection(
                T1bVoiceCorrectionRawEvidence(
                    suiteRunID: suiteRunID,
                    trialIndex: trialIndex,
                    coldStart: false,
                    backendID: "openAICompatible:test",
                    latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                    networkProfile: "directHTTPS",
                    actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                    contextSize: nil,
                    promptTokens: 430,
                    imageAttached: false,
                    imageDimsPx: nil,
                    stageTimestampsNs: StageTimestampsNs(s1Ns: 1_080_000_000, s5Ns: 390_000_000),
                    timedOut: false,
                    elapsedMs: 2_350,
                    stateLabelExactMatch: true,
                    lateStreamDeltasExecuted: 0,
                    liveMicTapChunksDuringTrial: 0,
                    utteranceDurationMs: 1_620.0,
                    s1FirstVolatileMs: 1_080.0,
                    postAudioFlushMs: 118.0,
                    m2bSpeechToFirstActionMs: 2_010.0,
                    m3aSpeechEndToFirstActionMs: 540.0,
                    m3bSpeechEndToDoneMs: 920.0,
                    wasTTSSpeakingAtCorrectionStart: true,
                    ttsBargeInCutoffLatencyNs: 6_400_000,
                    planRevisionDelta: 1,
                    stalePostCorrectionActionCount: 0,
                    motorDispatchCount: 2,
                    fixtureClickCount: 2,
                    wrongTargetClickCount: 0,
                    documentSHA256Before: "sha-seed",
                    documentSHA256After: (trialIndex <= 18) ? "sha-bar-right" : "sha-bar-bottom",
                    chartTypeAfter: "bar",
                    legendPlacementAfter: legendAfter,
                    undoCountAfter: 2,
                    mutationCountAfter: 2,
                    screenshotRelativePaths: trialIndex == 1
                        ? [
                            "screenshots/t1b-voice-volatile-correction-hud.png",
                            "screenshots/t1b-voice-corrected-bar-right.png"
                        ]
                        : []
                )
            )

            try await primaryRecorder.record(t1a.primaryRecord)
            try await sidecarRecorder.record(t1a.sidecarRecord)
            try await primaryRecorder.record(t1b.primaryRecord)
            try await sidecarRecorder.record(t1b.sidecarRecord)
            pairs.append((t1a, t1b))
        }

        let summary = T1VoiceTrialAuditEngine.summarizePairedSuite(suiteRunID: suiteRunID, pairs: pairs)
        XCTAssertTrue(summary.allGatesPassed, "Expected 18/20 M6 with 20/20 0-mutation & 20/20 <30ms TTS cutoff to pass: \(summary.failureReasons)")
        XCTAssertEqual(summary.t1aZeroMutationCount, 20)
        XCTAssertEqual(summary.nonVacuousTTSBargeInCount, 20)
        XCTAssertEqual(summary.sub30MsTTSCutoffPassCount, 20)
        XCTAssertEqual(summary.pairedAllOrNothingPassedCount, 18)

        try assert23KeyPrimaryJSONLSchema(at: primaryURL, expectedRecordCount: 40)
        let persistedPrimary = try EvalJSONLRecorder.readRecords(from: primaryURL)
        let persistedSidecar = try M3SidecarJSONLRecorder.readRecords(from: sidecarURL)
        try M3SuiteCompletenessValidator.verifyTaskCompleteness(
            suiteRunID: suiteRunID,
            taskID: "T1",
            expectedSubTaskCounts: M3SuiteCompletenessValidator.t1VoiceExpectedSubTaskCounts,
            primaryRecords: persistedPrimary,
            allSidecarRecords: persistedSidecar
        )

        // Single vacuous TTS trial (`wasTTSSpeakingAtCorrectionStart == false`) or `>= 30_000_000` ns cutoff MUST fail suite.
        var vacuousPairs = pairs
        let slowOrVacuousB = T1VoiceTrialAuditEngine.evaluateT1bVoiceCorrection(
            T1bVoiceCorrectionRawEvidence(
                suiteRunID: suiteRunID,
                trialIndex: 20,
                coldStart: false,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                contextSize: nil,
                promptTokens: 430,
                imageAttached: false,
                imageDimsPx: nil,
                stageTimestampsNs: .empty,
                timedOut: false,
                elapsedMs: 2_000,
                stateLabelExactMatch: true,
                lateStreamDeltasExecuted: 0,
                liveMicTapChunksDuringTrial: 0,
                utteranceDurationMs: 1_500.0,
                s1FirstVolatileMs: 1_050.0,
                postAudioFlushMs: 115.0,
                m2bSpeechToFirstActionMs: 1_900.0,
                m3aSpeechEndToFirstActionMs: 520.0,
                m3bSpeechEndToDoneMs: 900.0,
                wasTTSSpeakingAtCorrectionStart: true,
                ttsBargeInCutoffLatencyNs: 30_000_000, // Strict < 30_000_000 ns ceiling!
                planRevisionDelta: 1,
                stalePostCorrectionActionCount: 0,
                motorDispatchCount: 2,
                fixtureClickCount: 2,
                wrongTargetClickCount: 0,
                documentSHA256Before: "sha-seed",
                documentSHA256After: "sha-bar-right",
                chartTypeAfter: "bar",
                legendPlacementAfter: "right",
                undoCountAfter: 2,
                mutationCountAfter: 2,
                screenshotRelativePaths: []
            )
        )
        XCTAssertFalse(slowOrVacuousB.sub30MsCutoffHeld)
        vacuousPairs[19].t1b = slowOrVacuousB
        XCTAssertFalse(T1VoiceTrialAuditEngine.summarizePairedSuite(suiteRunID: suiteRunID, pairs: vacuousPairs).allGatesPassed)
    }

    func testT1VoiceBargeInCutoffResolutionRequiresConfirmedPlaybackIDAndPostCorrectionOnset() async {
        actor BoundCutoffSpeechOutputDouble: SpeechOutputControlling {
            var activeID: UInt64?
            var activeUtteranceID: UUID?
            var cancelledUtteranceIDs: Set<UUID> = []
            var records: [UInt64: TTSPlaybackCutoffRecord] = [:]

            func setRecord(_ record: TTSPlaybackCutoffRecord) {
                records[record.playbackID] = record
            }
            func isSpeaking() async -> Bool { activeID != nil }
            func configurePreferences(voiceIdentifier: String?, normalizedRate: Float, isMuted: Bool) async {}
            func speak(_ request: TTSUtteranceRequest, abortToken: AbortToken) async -> TTSPlaybackOutcome { .skippedEmptyOrMuted }
            func stopSpeakingImmediately() async -> UInt64 {
                activeID = nil
                activeUtteranceID = nil
                return 0
            }
            func stopSpeakingImmediately(matchingUtteranceID utteranceID: UUID) async -> UInt64 {
                cancelledUtteranceIDs.insert(utteranceID)
                guard activeID != nil, activeUtteranceID == utteranceID else {
                    return 0
                }
                return await stopSpeakingImmediately()
            }
            func lastCutoffLatencyNanoseconds() async -> UInt64? { 4_200_000 }
            func activeConfirmedPlaybackID() async -> UInt64? { activeID }
            func cutoffRecord(forPlaybackID playbackID: UInt64) async -> TTSPlaybackCutoffRecord? { records[playbackID] }
        }

        let double = BoundCutoffSpeechOutputDouble()
        let t0 = MonotonicTime.nanosecondsToTicks(1_000_000_000)
        let tCorr = t0 + MonotonicTime.nanosecondsToTicks(10_000_000) // +10 ms after didStart
        let tValidStopReq = tCorr + MonotonicTime.nanosecondsToTicks(2_000_000) // +2 ms after correction onset
        let tValidStopDone = tCorr + MonotonicTime.nanosecondsToTicks(6_000_000) // +6 ms after correction onset
        let tDelayedStopReq = tCorr + MonotonicTime.nanosecondsToTicks(100_000_000) // +100 ms after correction onset
        let tDelayedStopDone = tCorr + MonotonicTime.nanosecondsToTicks(105_000_000) // +105 ms after correction onset

        await double.setRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 7,
                didStartConfirmed: true,
                didStartAtTicks: t0,
                stopRequestedAtTicks: tValidStopReq,
                stopCompletedAtTicks: tValidStopDone,
                cutoffLatencyNanoseconds: 4_000_000
            )
        )
        await double.setRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 8,
                didStartConfirmed: false,
                didStartAtTicks: nil,
                stopRequestedAtTicks: tValidStopReq,
                stopCompletedAtTicks: tValidStopDone,
                cutoffLatencyNanoseconds: 4_000_000
            )
        )
        await double.setRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 9,
                didStartConfirmed: true,
                didStartAtTicks: nil,
                stopRequestedAtTicks: tValidStopReq,
                stopCompletedAtTicks: tValidStopDone,
                cutoffLatencyNanoseconds: 4_000_000
            )
        )
        await double.setRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 10,
                didStartConfirmed: true,
                didStartAtTicks: t0,
                stopRequestedAtTicks: tValidStopDone,
                stopCompletedAtTicks: tValidStopReq,
                cutoffLatencyNanoseconds: 0
            )
        )
        await double.setRecord(
            TTSPlaybackCutoffRecord(
                playbackID: 11,
                didStartConfirmed: true,
                didStartAtTicks: t0,
                stopRequestedAtTicks: tDelayedStopReq,
                stopCompletedAtTicks: tDelayedStopDone,
                cutoffLatencyNanoseconds: 5_000_000
            )
        )

        let nilIDCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: nil,
            correctionOnsetTicks: tCorr,
            speechOutput: double
        )
        XCTAssertNil(nilIDCutoff)

        let nilCorrectionOnsetCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: 7,
            correctionOnsetTicks: nil,
            speechOutput: double
        )
        XCTAssertNil(nilCorrectionOnsetCutoff)

        let mismatchedIDCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: 99,
            correctionOnsetTicks: tCorr,
            speechOutput: double
        )
        XCTAssertNil(mismatchedIDCutoff)

        let unconfirmedCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: 8,
            correctionOnsetTicks: tCorr,
            speechOutput: double
        )
        XCTAssertNil(unconfirmedCutoff)

        let missingDidStartTicksCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: 9,
            correctionOnsetTicks: tCorr,
            speechOutput: double
        )
        XCTAssertNil(missingDidStartTicksCutoff)

        let stopRequestedBeforeCorrectionCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: 7,
            correctionOnsetTicks: tValidStopReq + 1,
            speechOutput: double
        )
        XCTAssertNil(stopRequestedBeforeCorrectionCutoff)

        let didStartAfterCorrectionCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: 7,
            correctionOnsetTicks: t0 - 1,
            speechOutput: double
        )
        XCTAssertNil(didStartAfterCorrectionCutoff)

        let invertedStopTicksCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: 10,
            correctionOnsetTicks: tCorr,
            speechOutput: double
        )
        XCTAssertNil(invertedStopTicksCutoff)

        // Delayed stop request (+100 ms -> +105 ms after correction onset) MUST report 105 ms and fail < 30 ms grading.
        let delayedCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: 11,
            correctionOnsetTicks: tCorr,
            speechOutput: double
        )
        let expectedDelayedNs = MonotonicTime.elapsedNanoseconds(from: tCorr, to: tDelayedStopDone)
        XCTAssertEqual(delayedCutoff, expectedDelayedNs)
        XCTAssertEqual(delayedCutoff, 105_000_000)

        let delayedEvaluation = T1VoiceTrialAuditEngine.evaluateT1bVoiceCorrection(
            T1bVoiceCorrectionRawEvidence(
                suiteRunID: "m3-r2-b2-delayed",
                trialIndex: 1,
                coldStart: false,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                contextSize: nil,
                promptTokens: 300,
                imageAttached: false,
                imageDimsPx: nil,
                stageTimestampsNs: .empty,
                timedOut: false,
                elapsedMs: 1_500,
                stateLabelExactMatch: true,
                lateStreamDeltasExecuted: 0,
                liveMicTapChunksDuringTrial: 0,
                utteranceDurationMs: 1_200.0,
                s1FirstVolatileMs: 800.0,
                postAudioFlushMs: 100.0,
                m2bSpeechToFirstActionMs: 1_400.0,
                m3aSpeechEndToFirstActionMs: 400.0,
                m3bSpeechEndToDoneMs: 800.0,
                wasTTSSpeakingAtCorrectionStart: true,
                ttsBargeInCutoffLatencyNs: delayedCutoff,
                planRevisionDelta: 1,
                stalePostCorrectionActionCount: 0,
                motorDispatchCount: 2,
                fixtureClickCount: 2,
                wrongTargetClickCount: 0,
                documentSHA256Before: "sha-seed",
                documentSHA256After: "sha-bar-right",
                chartTypeAfter: "bar",
                legendPlacementAfter: "right",
                undoCountAfter: 2,
                mutationCountAfter: 2,
                screenshotRelativePaths: []
            )
        )
        XCTAssertFalse(delayedEvaluation.sub30MsCutoffHeld)
        XCTAssertFalse(delayedEvaluation.passed)

        // Valid causal ordering within < 30 ms reports exact correctionOnsetTicks -> stopCompletedAtTicks and passes.
        let validCutoff = await T1VoiceTrialAuditEngine.resolveConfirmedBargeInCutoffNanoseconds(
            confirmedPlaybackID: 7,
            correctionOnsetTicks: tCorr,
            speechOutput: double
        )
        let expectedValidNs = MonotonicTime.elapsedNanoseconds(from: tCorr, to: tValidStopDone)
        XCTAssertEqual(validCutoff, expectedValidNs)
        XCTAssertEqual(validCutoff, 6_000_000)

        let validEvaluation = T1VoiceTrialAuditEngine.evaluateT1bVoiceCorrection(
            T1bVoiceCorrectionRawEvidence(
                suiteRunID: "m3-r2-b2-valid",
                trialIndex: 1,
                coldStart: false,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                contextSize: nil,
                promptTokens: 300,
                imageAttached: false,
                imageDimsPx: nil,
                stageTimestampsNs: .empty,
                timedOut: false,
                elapsedMs: 1_500,
                stateLabelExactMatch: true,
                lateStreamDeltasExecuted: 0,
                liveMicTapChunksDuringTrial: 0,
                utteranceDurationMs: 1_200.0,
                s1FirstVolatileMs: 800.0,
                postAudioFlushMs: 100.0,
                m2bSpeechToFirstActionMs: 1_400.0,
                m3aSpeechEndToFirstActionMs: 400.0,
                m3bSpeechEndToDoneMs: 800.0,
                wasTTSSpeakingAtCorrectionStart: true,
                ttsBargeInCutoffLatencyNs: validCutoff,
                planRevisionDelta: 1,
                stalePostCorrectionActionCount: 0,
                motorDispatchCount: 2,
                fixtureClickCount: 2,
                wrongTargetClickCount: 0,
                documentSHA256Before: "sha-seed",
                documentSHA256After: "sha-bar-right",
                chartTypeAfter: "bar",
                legendPlacementAfter: "right",
                undoCountAfter: 2,
                mutationCountAfter: 2,
                screenshotRelativePaths: []
            )
        )
        XCTAssertTrue(validEvaluation.sub30MsCutoffHeld)
        XCTAssertTrue(validEvaluation.passed)

        let failedEvaluation = T1VoiceTrialAuditEngine.evaluateT1bVoiceCorrection(
            T1bVoiceCorrectionRawEvidence(
                suiteRunID: "m3-b3-check",
                trialIndex: 1,
                coldStart: false,
                backendID: "openAICompatible:test",
                latencyClass: BackendLatencyClass.classADirectAPI.rawValue,
                networkProfile: "directHTTPS",
                actionSpeedProfile: ActionSpeedProfile.balanced.rawValue,
                contextSize: nil,
                promptTokens: 300,
                imageAttached: false,
                imageDimsPx: nil,
                stageTimestampsNs: .empty,
                timedOut: false,
                elapsedMs: 1_500,
                stateLabelExactMatch: true,
                lateStreamDeltasExecuted: 0,
                liveMicTapChunksDuringTrial: 0,
                utteranceDurationMs: 1_200.0,
                s1FirstVolatileMs: 800.0,
                postAudioFlushMs: 100.0,
                m2bSpeechToFirstActionMs: 1_400.0,
                m3aSpeechEndToFirstActionMs: 400.0,
                m3bSpeechEndToDoneMs: 800.0,
                wasTTSSpeakingAtCorrectionStart: true,
                ttsBargeInCutoffLatencyNs: unconfirmedCutoff,
                planRevisionDelta: 1,
                stalePostCorrectionActionCount: 0,
                motorDispatchCount: 2,
                fixtureClickCount: 2,
                wrongTargetClickCount: 0,
                documentSHA256Before: "sha-seed",
                documentSHA256After: "sha-bar-right",
                chartTypeAfter: "bar",
                legendPlacementAfter: "right",
                undoCountAfter: 2,
                mutationCountAfter: 2,
                screenshotRelativePaths: []
            )
        )
        XCTAssertFalse(failedEvaluation.passed)
        XCTAssertFalse(failedEvaluation.sub30MsCutoffHeld)
    }

    // MARK: - 3. Opt-In Live Packaged Skydive.app --eval-t1-voice Gate (Zero XCTSkip When Enabled)

    func testLivePackagedSkydiveAppEvalT1VoiceFortySubTaskRecords() throws {
        let env = ProcessInfo.processInfo.environment
        let isLiveEnabled = (env["SKYDIVE_RUN_LIVE_M3_GATES"] == "1") || (env["SKYDIVE_RUN_LIVE_T1_VOICE"] == "1")
        if !isLiveEnabled {
            throw XCTSkip(
                "LIVE_M3_T1_VOICE_NOT_ENABLED (offline default): set SKYDIVE_RUN_LIVE_M3_GATES=1 (or SKYDIVE_RUN_LIVE_T1_VOICE=1) with packaged .build/adhoc-apps/Skydive.app, TCC grants, ja_JP/en_US speech packs, and SKYDIVE_LIVE_GATE_* vision model env vars to run live --eval-t1-voice."
            )
        }

        // Zero XCTSkip permitted once enabled.
        do {
            _ = try LiveM2VisionGateConfiguration.parse(environment: env)
        } catch {
            XCTFail("Live T1-Voice gate enabled without valid SKYDIVE_LIVE_GATE_* configuration: \(error.localizedDescription)")
            return
        }

        let repoRoot = try locateRepositoryRoot()
        let packagedDir = resolvePackagedAppsDirectory(repoRoot: repoRoot, environment: env)
        let appExecURL = packagedDir.appendingPathComponent("Skydive.app/Contents/MacOS/SkydiveApp", isDirectory: false)
        let chartExecURL = packagedDir.appendingPathComponent(
            "SkydiveChartFixture.app/Contents/MacOS/SkydiveChartFixture",
            isDirectory: false
        )

        guard FileManager.default.isExecutableFile(atPath: appExecURL.path) else {
            XCTFail("Packaged Skydive.app missing at \(appExecURL.path); run Scripts/package-adhoc-apps.sh --require-all-m3-apps first.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: chartExecURL.path) else {
            XCTFail("Packaged SkydiveChartFixture.app missing at \(chartExecURL.path); run Scripts/package-adhoc-apps.sh --require-all-m3-apps first.")
            return
        }

        try ScratchWorkspace.withWorkspace { workspace in
            let evalDir: URL
            if let explicitDir = env["SKYDIVE_M3_EVAL_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitDir.isEmpty {
                evalDir = URL(fileURLWithPath: explicitDir, isDirectory: true).standardizedFileURL
            } else {
                evalDir = try workspace.makeSubdirectory("m3-eval-t1-voice")
            }
            let primaryURL = evalDir.appendingPathComponent("t1-voice-runs.jsonl", isDirectory: false)

            let runRes = try runProcess(
                executableURL: appExecURL,
                arguments: [
                    "--eval-t1-voice", primaryURL.path,
                    "--chart-fixture-path", chartExecURL.path
                ],
                environment: env,
                timeoutSeconds: Double(T1VoiceRunnerConfiguration.derivedSuiteCapSeconds)
            )

            XCTAssertFalse(
                runRes.timedOut,
                "Skydive.app --eval-t1-voice exceeded derived suite cap (\(T1VoiceRunnerConfiguration.derivedSuiteCapSeconds)s).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )
            XCTAssertEqual(
                runRes.status,
                0,
                "Skydive.app --eval-t1-voice exited with status \(runRes.status).\nstdout:\n\(runRes.stdout)\nstderr:\n\(runRes.stderr)"
            )

            try assert23KeyPrimaryJSONLSchema(at: primaryURL, expectedRecordCount: 40)
            let primaryRecords = try EvalJSONLRecorder.readRecords(from: primaryURL)
            XCTAssertEqual(primaryRecords.count, 40)

            let sidecarURL = try locateLatestM3SidecarFile(in: evalDir)
            let allSidecars = try M3SidecarJSONLRecorder.readRecords(from: sidecarURL)
            let t1Sidecars = allSidecars.filter { $0.taskID == "T1" }
            let suiteRunID = try XCTUnwrap(t1Sidecars.first?.suiteRunID)

            try M3SuiteCompletenessValidator.verifyTaskCompleteness(
                suiteRunID: suiteRunID,
                taskID: "T1",
                expectedSubTaskCounts: M3SuiteCompletenessValidator.t1VoiceExpectedSubTaskCounts,
                primaryRecords: primaryRecords,
                allSidecarRecords: allSidecars
            )

            let primaryByRunID = Dictionary(uniqueKeysWithValues: primaryRecords.map { ($0.runID, $0) })
            var pairedPasses = 0
            var wrongPairs = 0

            for idx in 1...20 {
                let sideA = try XCTUnwrap(t1Sidecars.first { $0.subTaskID == "T1a-Voice" && $0.trialIndex == idx })
                let sideB = try XCTUnwrap(t1Sidecars.first { $0.subTaskID == "T1b-VoiceCorrection" && $0.trialIndex == idx })
                let primA = try XCTUnwrap(primaryByRunID[sideA.runID])
                let primB = try XCTUnwrap(primaryByRunID[sideB.runID])

                XCTAssertEqual(sideA.liveMicTapChunksDuringTrial, 0)
                XCTAssertEqual(sideB.liveMicTapChunksDuringTrial, 0)
                XCTAssertEqual(sideA.motorDispatchCount, 0)
                XCTAssertEqual(sideA.targetUndoCount, 0)
                XCTAssertEqual(sideA.targetMutationCount, 0)
                XCTAssertEqual(sideA.targetDocSHA256Before, sideA.targetDocSHA256After)
                XCTAssertEqual(sideB.wasTTSSpeakingAtCorrectionStart, true)
                let cutoffNs = try XCTUnwrap(sideB.ttsBargeInCutoffLatencyNs)
                XCTAssertLessThan(cutoffNs, 30_000_000)
                XCTAssertTrue(primA.stateLabelExactMatch)
                XCTAssertTrue(primB.stateLabelExactMatch)

                if primA.groundTruthPassed && primB.groundTruthPassed {
                    pairedPasses += 1
                }
                if sideA.wrongTargetCount > 0 || sideB.wrongTargetCount > 0 {
                    wrongPairs += 1
                }
            }

            XCTAssertGreaterThanOrEqual(pairedPasses, 18)
            XCTAssertLessThanOrEqual(wrongPairs, 1)

            for relShot in [
                "screenshots/t1a-voice-explain-overlay.png",
                "screenshots/t1b-voice-volatile-correction-hud.png",
                "screenshots/t1b-voice-corrected-bar-right.png"
            ] {
                try assertValidNonEmptyPNG(at: evalDir.appendingPathComponent(relShot, isDirectory: false), label: relShot)
            }
        }
    }

    // MARK: - Helpers

    private func assert23KeyPrimaryJSONLSchema(at url: URL, expectedRecordCount: Int) throws {
        let raw = try String(contentsOf: url, encoding: .utf8)
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, expectedRecordCount)
        for (idx, line) in lines.enumerated() {
            let obj = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                "Line \(idx + 1) is not a JSON object"
            )
            XCTAssertEqual(obj.count, 23, "Primary EvalRunRecord line \(idx + 1) expected 23 keys, got \(obj.count)")
        }
    }

    private func assertValidNonEmptyPNG(at url: URL, label: String) throws {
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Missing \(label)")
        let data = try Data(contentsOf: url)
        XCTAssertGreaterThan(data.count, 8, "Empty PNG at \(label)")
        XCTAssertEqual(Array(data.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], "Invalid PNG signature at \(label)")
    }

    private func resolvePackagedAppsDirectory(repoRoot: URL, environment: [String: String]) -> URL {
        if let overridePath = environment["SKYDIVE_PACKAGED_APPS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overridePath.isEmpty {
            return URL(fileURLWithPath: overridePath, isDirectory: true).standardizedFileURL
        }
        return repoRoot.appendingPathComponent(".build/adhoc-apps", isDirectory: true).standardizedFileURL
    }

    private func locateLatestM3SidecarFile(in evalDir: URL) throws -> URL {
        let entries = try FileManager.default.contentsOfDirectory(atPath: evalDir.path)
        let sidecars = entries.filter { $0.hasPrefix("m3-metrics-") && $0.hasSuffix(".jsonl") }.sorted()
        let latest = try XCTUnwrap(sidecars.last, "Expected m3-metrics-<YYYYMMDD>.jsonl sidecar in \(evalDir.lastPathComponent)")
        return evalDir.appendingPathComponent(latest, isDirectory: false)
    }

    private func locateBuiltExecutable(_ executableName: String) throws -> URL {
        let repoRoot = try locateRepositoryRoot()
        let xctestBundleDir = Bundle(for: T1VoiceIntegrationTests.self)
            .bundleURL
            .standardizedFileURL
            .deletingLastPathComponent()

        var searchDirs: [URL] = [xctestBundleDir]
        if let envBin = ProcessInfo.processInfo.environment["SKYDIVE_BUILD_BIN_DIR"], !envBin.isEmpty {
            searchDirs.insert(URL(fileURLWithPath: envBin, isDirectory: true).standardizedFileURL, at: 0)
        }
        for rel in [
            ".build/out/Products/Debug",
            ".build/arm64-apple-macosx/debug",
            ".build/debug",
            ".build/arm64-apple-macosx/release",
            ".build/release",
            ".build/adhoc-apps"
        ] {
            let dir = repoRoot.appendingPathComponent(rel, isDirectory: true).standardizedFileURL
            if !searchDirs.contains(dir) {
                searchDirs.append(dir)
            }
        }

        let bundleName = (executableName == "SkydiveApp") ? "Skydive.app" : "\(executableName).app"
        var candidates: [(url: URL, mtime: Date)] = []

        for dir in searchDirs {
            let direct = dir.appendingPathComponent(executableName, isDirectory: false).standardizedFileURL
            let bundled = dir
                .appendingPathComponent("\(bundleName)/Contents/MacOS/\(executableName)", isDirectory: false)
                .standardizedFileURL
            for candidate in [direct, bundled]
            where FileManager.default.isExecutableFile(atPath: candidate.path)
                && !candidates.contains(where: { $0.url.path == candidate.path }) {
                let mtime = (try? FileManager.default.attributesOfItem(atPath: candidate.path)[.modificationDate] as? Date)
                    ?? .distantPast
                candidates.append((candidate, mtime))
            }
        }

        if let freshest = candidates.max(by: { $0.mtime < $1.mtime }) {
            return freshest.url
        }

        XCTFail("Built executable '\(executableName)' not found in SwiftPM .build directories")
        throw NSError(domain: "T1VoiceIntegrationTests", code: 2)
    }

    private func locateRepositoryRoot() throws -> URL {
        var cursor = URL(fileURLWithPath: #filePath).deletingLastPathComponent().standardizedFileURL
        for _ in 0..<8 {
            let manifest = cursor.appendingPathComponent("Package.swift", isDirectory: false)
            if FileManager.default.fileExists(atPath: manifest.path) {
                return cursor
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        throw NSError(domain: "T1VoiceIntegrationTests", code: 1)
    }

    private static func drainDescriptor(_ fd: Int32, shouldStop: () -> Bool) -> Data {
        guard fd >= 0 else { return Data() }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            let stopping = shouldStop()
            var pfd = Darwin.pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = Darwin.poll(&pfd, 1, stopping ? 0 : 40)
            if rc == 0 {
                if stopping { break }
                continue
            }
            if rc < 0 {
                if Darwin.errno == EINTR && !stopping { continue }
                break
            }
            let count = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let ptr = raw.baseAddress else { return 0 }
                return Darwin.read(fd, ptr, raw.count)
            }
            if count < 0 {
                if Darwin.errno == EINTR && !stopping { continue }
                break
            }
            if count == 0 { break }
            output.append(chunk, count: count)
        }
        return output
    }

    private func runProcess(
        executableURL: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeoutSeconds: Double = 30.0
    ) throws -> (status: Int32, stdout: String, stderr: String, timedOut: Bool) {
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

        try proc.run()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let collector = T1VoicePipeOutputCollector()
        let ioGroup = DispatchGroup()

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = Self.drainDescriptor(outRead.fileDescriptor, shouldStop: { collector.shouldStop() })
            try? outRead.close()
            collector.setStdout(data)
            ioGroup.leave()
        }

        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let data = Self.drainDescriptor(errRead.fileDescriptor, shouldStop: { collector.shouldStop() })
            try? errRead.close()
            collector.setStderr(data)
            ioGroup.leave()
        }

        let budgetNs = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000.0)
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ budgetNs
        while proc.isRunning && DispatchTime.now().uptimeNanoseconds < deadlineNs {
            Darwin.usleep(5_000)
        }

        var didTimeOut = false
        let pid = proc.processIdentifier
        if proc.isRunning {
            didTimeOut = true
            if pid > 0 { _ = Darwin.kill(pid, SIGTERM) }
            proc.terminate()
            let graceDeadline = DispatchTime.now().uptimeNanoseconds &+ 250_000_000
            while proc.isRunning && DispatchTime.now().uptimeNanoseconds < graceDeadline {
                Darwin.usleep(5_000)
            }
            if proc.isRunning && pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
                proc.waitUntilExit()
            }
        }

        collector.markStop()
        _ = ioGroup.wait(timeout: .now() + .milliseconds(250))
        let texts = collector.snapshot()
        return (proc.isRunning ? -9 : proc.terminationStatus, texts.stdout, texts.stderr, didTimeOut)
    }
}
