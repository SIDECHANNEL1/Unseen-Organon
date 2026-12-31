import CoreGraphics
import Foundation
import SkydiveAudio
import SkydiveCore
import SkydiveOrchestrator
import XCTest
import os

// MARK: - Deterministic Offline Test Doubles

private actor FakePerceptionCapturer: PerceptionCapturing {
    private var candidatesToReturn: [CandidateElement]
    private(set) var capturedEpochs: [UInt64] = []

    init(candidates: [CandidateElement] = []) {
        self.candidatesToReturn = candidates
    }

    func setCandidates(_ candidates: [CandidateElement]) {
        self.candidatesToReturn = candidates
    }

    func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
        capturedEpochs.append(epoch)
        let stamped = candidatesToReturn.map { item -> CandidateElement in
            var copy = item
            copy.snapshotEpoch = epoch
            return copy
        }
        return ObservationSnapshot(
            epoch: epoch,
            capturedAtContinuousTicks: MonotonicTime.nowTicks(),
            frontmostPID: 9001,
            frontmostBundleID: "app.skydive.grid-fixture",
            frontmostAppName: "SkydiveGridFixture",
            windowID: 77,
            windowTitle: "T4 Grid",
            isPartialSnapshot: false,
            candidates: stamped,
            roiCrop: nil
        )
    }
}

private actor FakeContextBudgeter: ContextBudgeting {
    private(set) var callCount: Int = 0
    private(set) var lastObservedEpoch: UInt64?

    func buildTurnPrompt(
        snapshot: ObservationSnapshot,
        userUtterance: String,
        activeCustomRules: [String],
        stepHistorySummary: [String],
        capabilities: CapabilityDescriptor,
        isAppleFM: Bool,
        tokenCounter: @Sendable (PromptPayload) async -> Int
    ) async -> BudgetedTurnPrompt {
        callCount += 1
        lastObservedEpoch = snapshot.epoch
        let payload = PromptPayload(
            systemContract: "Test System Contract",
            activeCustomRules: activeCustomRules,
            stepHistorySummary: stepHistorySummary,
            userUtterance: userUtterance,
            candidates: Array(snapshot.candidates.prefix(60))
        )
        let estimated = await tokenCounter(payload)
        return BudgetedTurnPrompt(
            payload: payload,
            estimatedInputTokens: estimated,
            maxResponseTokens: 320,
            includedCandidateCount: payload.candidates.count
        )
    }
}

private enum BackendTurnBehavior: Sendable {
    case scripted(events: [DecisionStreamEvent])
    case failing(ProviderError)
    case manualStream
}

private struct BackendStateBox: Sendable {
    var readiness: BackendReadiness
    var behavior: BackendTurnBehavior
    var badge: ProvenanceBadge
    var estimatedTokens: Int
    var receivedRequests: [DecisionRequest] = []
    var cancelCallCount: Int = 0
    var activeManualContinuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation?
    var manualStreamStartedWaiters: [CheckedContinuation<Void, Never>] = []
}

private final class ControllableModelBackend: ModelBackend, Sendable {
    let id: BackendID
    let latencyClass: BackendLatencyClass
    private let lock: OSAllocatedUnfairLock<BackendStateBox>

    init(
        id: BackendID = .openAICompatible(endpointID: UUID()),
        latencyClass: BackendLatencyClass = .classADirectAPI,
        readiness: BackendReadiness = .ready,
        behavior: BackendTurnBehavior,
        badge: ProvenanceBadge = ProvenanceBadge(
            brainLabel: "OpenAI-Compatible -> api.example.test",
            payerLabel: "User API Key",
            transmittedModalities: [.systemPrompt, .userTranscript, .axOcrCandidates],
            transmitsExternally: true,
            activeCustomRuleCount: 0
        ),
        estimatedTokens: Int = 180
    ) {
        self.id = id
        self.latencyClass = latencyClass
        self.lock = OSAllocatedUnfairLock(
            initialState: BackendStateBox(
                readiness: readiness,
                behavior: behavior,
                badge: badge,
                estimatedTokens: estimatedTokens
            )
        )
    }

    func setReadiness(_ readiness: BackendReadiness) {
        lock.withLock { $0.readiness = readiness }
    }

    func setBehavior(_ behavior: BackendTurnBehavior) {
        lock.withLock { $0.behavior = behavior }
    }

    func cancelCallCount() -> Int {
        lock.withLock { $0.cancelCallCount }
    }

    func receivedRequests() -> [DecisionRequest] {
        lock.withLock { $0.receivedRequests }
    }

    func waitForManualStreamStart() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let alreadyStarted = lock.withLock { state -> Bool in
                if state.activeManualContinuation != nil {
                    return true
                }
                state.manualStreamStartedWaiters.append(continuation)
                return false
            }
            if alreadyStarted {
                continuation.resume()
            }
        }
    }

    func yieldManualEvent(_ event: DecisionStreamEvent) {
        let cont = lock.withLock { $0.activeManualContinuation }
        cont?.yield(event)
    }

    func finishManualStream(throwing error: Error? = nil) {
        let cont = lock.withLock { state -> AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation? in
            let current = state.activeManualContinuation
            state.activeManualContinuation = nil
            return current
        }
        if let error {
            cont?.finish(throwing: error)
        } else {
            cont?.finish()
        }
    }

    func probeReadiness() async -> BackendReadiness {
        lock.withLock { $0.readiness }
    }

    func capabilities() async -> CapabilityDescriptor {
        CapabilityDescriptor(
            acceptsText: true,
            acceptsStillImages: true,
            structuredOutput: .jsonSchema,
            supportsStreaming: true,
            contextWindowTokens: 8_192,
            tokenCounter: .calibratedHeuristic,
            allowsConcurrentTurns: true
        )
    }

    func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
        var badge = lock.withLock { $0.badge }
        badge.activeCustomRuleCount = activeCustomRuleCount
        if imageAttached {
            badge.transmittedModalities.insert(.stillImageROI)
        }
        badge.formattedSentSummary = ProvenanceBadge.formatSentSummary(
            transmitsExternally: badge.transmitsExternally,
            transmittedModalities: badge.transmittedModalities,
            activeCustomRuleCount: activeCustomRuleCount
        )
        return badge
    }

    func countTokens(for payload: PromptPayload) async -> Int {
        lock.withLock { $0.estimatedTokens }
    }

    func decide(
        request: DecisionRequest,
        abortToken: AbortToken
    ) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
        let behavior = lock.withLock { state -> BackendTurnBehavior in
            state.receivedRequests.append(request)
            return state.behavior
        }

        switch behavior {
        case .scripted(let events):
            return AsyncThrowingStream { continuation in
                for event in events {
                    continuation.yield(event)
                }
                continuation.finish()
            }

        case .failing(let providerError):
            return AsyncThrowingStream { continuation in
                continuation.finish(throwing: providerError)
            }

        case .manualStream:
            return AsyncThrowingStream { continuation in
                let waiters = self.lock.withLock { state -> [CheckedContinuation<Void, Never>] in
                    state.activeManualContinuation = continuation
                    let drained = state.manualStreamStartedWaiters
                    state.manualStreamStartedWaiters.removeAll()
                    return drained
                }
                for waiter in waiters {
                    waiter.resume()
                }
            }
        }
    }

    func cancelActiveTurn() async {
        lock.withLock { state in
            state.cancelCallCount += 1
        }
    }
}

private struct ExecutedMotorCall: Sendable, Equatable {
    var action: ActionSpec
    var candidateID: String?
    var snapshotEpoch: UInt64
    var stepIndex: Int
    var speedProfile: ActionSpeedProfile
}

private actor FakeMotorExecutor: MotorExecuting {
    private(set) var executedCalls: [ExecutedMotorCall] = []
    private(set) var isComposerHeld: Bool = false
    private(set) var holdHistory: [Bool] = []
    private var dispatchLog: [MotorDispatchRecord] = []
    private var scriptedStepHook: (@Sendable (Int) -> Void)?

    func setScriptedStepHook(_ hook: (@Sendable (Int) -> Void)?) {
        self.scriptedStepHook = hook
    }

    func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        if abortToken.isAborted {
            return .aborted(nil)
        }
        executedCalls.append(
            ExecutedMotorCall(
                action: action,
                candidateID: candidate?.id,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile
            )
        )
        let record = MotorDispatchRecord(
            stepIndex: stepIndex,
            kind: .axPerformPress,
            emittedAtContinuousTicks: MonotonicTime.nowTicks()
        )
        dispatchLog.append(record)
        return .executed(record)
    }

    func setComposerMotorHold(_ isHeld: Bool) async {
        isComposerHeld = isHeld
        holdHistory.append(isHeld)
    }

    func runScriptedOpenLoopPlan(
        targetsQuartzPt: [CGPoint],
        candidates: [CandidateElement?],
        snapshotEpoch: UInt64,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken,
        onStepEmitted: @Sendable (MotorDispatchRecord) -> Void
    ) async -> [MotorDispatchRecord] {
        var emitted: [MotorDispatchRecord] = []
        for index in targetsQuartzPt.indices {
            if abortToken.isAborted {
                break
            }
            let stepNumber = index + 1
            let record = MotorDispatchRecord(
                stepIndex: stepNumber,
                kind: .cgMouseClick,
                emittedAtContinuousTicks: MonotonicTime.nowTicks()
            )
            emitted.append(record)
            dispatchLog.append(record)
            onStepEmitted(record)
            scriptedStepHook?(stepNumber)
            if abortToken.isAborted {
                break
            }
        }
        return emitted
    }

    func drainDispatchLog() async -> [MotorDispatchRecord] {
        let copy = dispatchLog
        dispatchLog.removeAll()
        return copy
    }
}

private final class MutablePermissionChecker: PermissionChecking, Sendable {
    private let lock: OSAllocatedUnfairLock<[PermissionKind: Bool]>

    init(
        grants: [PermissionKind: Bool] = [
            .screenRecording: true,
            .accessibility: true,
            .inputMonitoring: true,
            .microphone: true
        ]
    ) {
        self.lock = OSAllocatedUnfairLock(initialState: grants)
    }

    func setGranted(_ granted: Bool, for kind: PermissionKind) {
        lock.withLock { $0[kind] = granted }
    }

    func isGranted(_ kind: PermissionKind) -> Bool {
        lock.withLock { $0[kind] ?? false }
    }

    func hasAudioInputDevice() -> Bool {
        true
    }

    func openSystemSettings(for target: SettingsNavigationTarget) {}
}

private actor FakeSpeechAssetManager: SpeechAssetManaging {
    private var supported: Set<String>
    private var installed: Set<String>
    private var shouldFailInstall: Bool

    init(
        supported: Set<String> = ["ja_JP", "en_US"],
        installed: Set<String> = ["ja_JP", "en_US"],
        shouldFailInstall: Bool = true
    ) {
        self.supported = supported
        self.installed = installed
        self.shouldFailInstall = shouldFailInstall
    }

    func supportedLocales() async -> Set<String> {
        supported
    }

    func installedLocales() async -> Set<String> {
        installed
    }

    func requestInstall(locale: String) async throws {
        if shouldFailInstall {
            throw SpeechAssetInstallError.installerUnavailableInM1(localeIdentifier: locale)
        }
        installed.insert(locale)
    }
}

private actor SpyAudioSessionController: AudioSessionControlling {
    private(set) var startListeningLocales: [String] = []
    private(set) var stopListeningCallCount: Int = 0
    private(set) var muteStates: [Bool] = []
    private(set) var stopSpeakingCallCount: Int = 0

    func startListening(localeIdentifier: String) async {
        startListeningLocales.append(localeIdentifier)
    }

    func stopListening() async {
        stopListeningCallCount += 1
    }

    func setMicrophoneMuted(_ isMuted: Bool) async {
        muteStates.append(isMuted)
    }

    func stopSpeakingImmediately() async {
        stopSpeakingCallCount += 1
    }
}

// MARK: - SessionCoordinatorTurnTests

final class SessionCoordinatorTurnTests: XCTestCase {
    private func makeStep1Candidate(epoch: UInt64 = 1) -> CandidateElement {
        CandidateElement(
            id: "#e1",
            snapshotEpoch: epoch,
            pid: 9001,
            bundleID: "app.skydive.grid-fixture",
            windowID: 77,
            role: "AXButton",
            title: "Step 1",
            enabled: true,
            focused: false,
            screenRectPt: CGRect(x: 160, y: 220, width: 96, height: 36)
        )
    }

    func testEndToEndStreamingTextTurnExecutesClickAndEmitsProvenanceTranscriptAndInspector() async {
        let perception = FakePerceptionCapturer(candidates: [makeStep1Candidate()])
        let budgeter = FakeContextBudgeter()
        let clickDecision = StepDecision(
            mode: .act,
            replyText: "Step 1 をクリックします。完了しました。この3文目は切り詰められます。",
            action: ActionSpec(
                target: .candidateID("#e1"),
                kind: .click
            )
        )
        let backend = ControllableModelBackend(
            behavior: .scripted(
                events: [
                    .replyPreviewDelta("Step 1 を"),
                    .replyPreviewDelta("クリックします。"),
                    .completed(clickDecision, promptTokens: 247)
                ]
            )
        )
        let motor = FakeMotorExecutor()
        let permissions = MutablePermissionChecker()

        let coordinator = SessionCoordinator(
            perception: perception,
            contextBudgeter: budgeter,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: permissions
        )

        await coordinator.submitUserText("Step 1 をクリックして")

        let finalState = await coordinator.currentState()
        XCTAssertEqual(finalState, .idle)

        let capturedEpochs = await perception.capturedEpochs
        XCTAssertEqual(capturedEpochs, [1])
        let budgetCallCount = await budgeter.callCount
        XCTAssertEqual(budgetCallCount, 1)

        let motorCalls = await motor.executedCalls
        XCTAssertEqual(motorCalls.count, 1)
        XCTAssertEqual(motorCalls.first?.candidateID, "#e1")
        XCTAssertEqual(motorCalls.first?.snapshotEpoch, 1)
        XCTAssertEqual(motorCalls.first?.action.kind, .click)

        let badge = await coordinator.currentProvenanceBadge()
        XCTAssertEqual(badge.brainLabel, "OpenAI-Compatible -> api.example.test")
        XCTAssertEqual(badge.formattedSentSummary, "Text + AX/OCR")

        let inspectorEntries = await coordinator.currentTurnInspectorEntries()
        XCTAssertEqual(inspectorEntries.count, 1)
        XCTAssertEqual(inspectorEntries.first?.userTranscript, "Step 1 をクリックして")
        XCTAssertEqual(inspectorEntries.first?.promptTokens, 247)
        XCTAssertEqual(inspectorEntries.first?.candidateRowsSent.count, 1)
        XCTAssertTrue(inspectorEntries.first?.candidateRowsSent.first?.contains("#e1 AXButton 'Step 1'") == true)

        let transcript = await coordinator.currentTranscriptEntries()
        XCTAssertEqual(transcript.count, 2)
        XCTAssertEqual(transcript[0].role, .user)
        XCTAssertTrue(transcript[0].isFinal)
        XCTAssertEqual(transcript[0].text, "Step 1 をクリックして")
        XCTAssertEqual(transcript[1].role, .assistant)
        XCTAssertTrue(transcript[1].isFinal)
        XCTAssertEqual(transcript[1].text, "Step 1 をクリックします。完了しました。")
    }

    func testVolatileTranscriptPromotesToFinalAndConciseReplyPreservesDottedLiterals() async {
        var store = TranscriptStore()
        let volatile = store.upsertVolatileUserText("Step 1 を…", modality: .voice)
        XCTAssertNotNil(volatile)
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertFalse(store.entries[0].isFinal)

        let turnID = UUID()
        let promoted = store.recordFinalUserText("Step 1 を開いて", turnID: turnID, modality: .voice)
        XCTAssertEqual(store.entries.count, 1)
        XCTAssertEqual(promoted?.id, volatile?.id)
        XCTAssertTrue(store.entries[0].isFinal)
        XCTAssertEqual(store.entries[0].turnID, turnID)

        let englishClamped = TranscriptStore.conciseReplyText(
            from: "Connected to 127.0.0.1 on macOS 27.3. Clicking Step 1 now. Third sentence dropped."
        )
        XCTAssertEqual(
            englishClamped,
            "Connected to 127.0.0.1 on macOS 27.3. Clicking Step 1 now."
        )
    }

    func testPreCaptureAndPreActionPermissionRevocationBlocksMotorAndResumesFresh() async {
        let perception = FakePerceptionCapturer(candidates: [makeStep1Candidate()])
        let clickDecision = StepDecision(
            mode: .act,
            replyText: "Step 1 をクリックします。",
            action: ActionSpec(target: .candidateID("#e1"), kind: .click)
        )
        let backend = ControllableModelBackend(behavior: .manualStream)
        let motor = FakeMotorExecutor()
        let permissions = MutablePermissionChecker(
            grants: [
                .screenRecording: true,
                .accessibility: false,
                .inputMonitoring: true,
                .microphone: true
            ]
        )

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: permissions
        )

        // 1. Denied pre-capture blocks snapshot, backend, and motor.
        await coordinator.submitUserText("Step 1 をクリック")
        let preCaptureState = await coordinator.currentState()
        XCTAssertEqual(preCaptureState, .paused(.permissionRevoked(.accessibility)))
        let preCaptureSnapshots = await perception.capturedEpochs
        XCTAssertTrue(preCaptureSnapshots.isEmpty)
        XCTAssertTrue(backend.receivedRequests().isEmpty)
        let preCaptureMotorCount = await motor.executedCalls.count
        XCTAssertEqual(preCaptureMotorCount, 0)

        // 2. Grant accessibility for capture, then revoke mid-stream before motor execution.
        permissions.setGranted(true, for: .accessibility)
        let turnTask = Task {
            await coordinator.submitUserText("Step 1 をクリック")
        }
        await backend.waitForManualStreamStart()

        // Revoke Accessibility while `.thinking` before `.completed(.act)` arrives.
        permissions.setGranted(false, for: .accessibility)
        backend.yieldManualEvent(.completed(clickDecision, promptTokens: 150))
        backend.finishManualStream()
        await turnTask.value

        let midTurnRevokedState = await coordinator.currentState()
        XCTAssertEqual(midTurnRevokedState, .paused(.permissionRevoked(.accessibility)))
        let blockedMotorCount = await motor.executedCalls.count
        XCTAssertEqual(blockedMotorCount, 0)

        // 3. Re-grant Accessibility and resume -> captures fresh snapshot (epoch 2) and executes motor.
        permissions.setGranted(true, for: .accessibility)
        backend.setBehavior(.scripted(events: [.completed(clickDecision, promptTokens: 152)]))
        await coordinator.resumeSession()

        let postResumeState = await coordinator.currentState()
        XCTAssertEqual(postResumeState, .idle)
        let allEpochs = await perception.capturedEpochs
        XCTAssertEqual(allEpochs, [1, 2])
        let executedCalls = await motor.executedCalls
        XCTAssertEqual(executedCalls.count, 1)
        XCTAssertEqual(executedCalls.first?.snapshotEpoch, 2)
    }

    func testStepDecisionValidationBlocksUnknownCandidateAndAllowsNonMotorModes() async {
        let perception = FakePerceptionCapturer(candidates: [makeStep1Candidate()])
        let invalidAct = StepDecision(
            mode: .act,
            replyText: "不明なボタンを押します。",
            action: ActionSpec(target: .candidateID("#e999"), kind: .click)
        )
        let backend = ControllableModelBackend(
            behavior: .scripted(events: [.completed(invalidAct, promptTokens: 110)])
        )
        let motor = FakeMotorExecutor()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: MutablePermissionChecker()
        )

        await coordinator.submitUserText("存在しないボタンをクリック")
        let stalledState = await coordinator.currentState()
        XCTAssertEqual(stalledState, .paused(.targetAmbiguousOrStalled))
        let motorCountAfterInvalid = await motor.executedCalls.count
        XCTAssertEqual(motorCountAfterInvalid, 0)

        // Valid `.annotate` decision performs 0 motor calls and returns to `.idle`.
        let annotateDecision = StepDecision(
            mode: .annotate,
            replyText: "Step 1 は左上です。",
            annotations: [
                AnnotationSpec(id: "a1", shape: .circle, targetCandidateID: "#e1")
            ]
        )
        backend.setBehavior(.scripted(events: [.completed(annotateDecision, promptTokens: 115)]))
        await coordinator.submitUserText("Step 1 はどこ？")
        let postAnnotateState = await coordinator.currentState()
        XCTAssertEqual(postAnnotateState, .idle)
        let motorCountAfterAnnotate = await motor.executedCalls.count
        XCTAssertEqual(motorCountAfterAnnotate, 0)
    }

    func testZeroSilentFallbackAcrossUnavailableAuthAndRedirectErrors() async {
        let perception = FakePerceptionCapturer(candidates: [makeStep1Candidate()])
        let backend = ControllableModelBackend(
            id: .appleFoundationModels,
            latencyClass: .classBLocalOrFM,
            readiness: .unavailable(.modelNotReady),
            behavior: .failing(.modelUnavailable(.modelNotReady)),
            badge: .appleFoundationModelsDefault
        )
        let motor = FakeMotorExecutor()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: MutablePermissionChecker()
        )

        await coordinator.submitUserText("Step 1 をクリック")
        let unavailableState = await coordinator.currentState()
        XCTAssertEqual(unavailableState, .paused(.modelUnavailable(.modelNotReady)))

        backend.setReadiness(.ready)
        backend.setBehavior(.failing(.authRequired))
        await coordinator.submitUserText("Step 1 をクリック")
        let authState = await coordinator.currentState()
        XCTAssertEqual(authState, .paused(.authRequired))

        backend.setBehavior(
            .failing(
                .crossOriginRedirectRefused(
                    fromOrigin: "http://127.0.0.1:11434",
                    toOrigin: "https://remote.example.test:443",
                    statusCode: 303
                )
            )
        )
        await coordinator.submitUserText("Step 1 をクリック")
        let redirectState = await coordinator.currentState()
        XCTAssertEqual(redirectState, .paused(.networkError))
        let motorCalls = await motor.executedCalls.count
        XCTAssertEqual(motorCalls, 0)
    }

    func testQuotaOrRateLimitExitsListeningAndResumeTaskOnlyMutedKeepsMicMuted() async {
        let perception = FakePerceptionCapturer(candidates: [makeStep1Candidate()])
        let backend = ControllableModelBackend(
            behavior: .failing(.quotaOrRateLimited(retryAfterSeconds: 12))
        )
        let motor = FakeMotorExecutor()
        let speechAssets = FakeSpeechAssetManager(
            supported: ["ja_JP", "en_US"],
            installed: ["ja_JP", "en_US"]
        )
        let audioSpy = SpyAudioSessionController()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: MutablePermissionChecker(),
            speechAssets: speechAssets,
            audioController: audioSpy
        )

        // Enter Voice Mode `.listening`.
        await coordinator.toggleInputModality()
        let listeningState = await coordinator.currentState()
        let modality = await coordinator.currentInputModality()
        XCTAssertEqual(modality, .voice)
        XCTAssertEqual(listeningState, .listening)
        let startedBeforeQuota = await audioSpy.startListeningLocales
        XCTAssertEqual(startedBeforeQuota, ["ja_JP"])

        // Turn encounters quota/rate limit -> exits `.listening`, stops mic + TTS, halts task.
        await coordinator.submitUserText("Step 1 をクリック")
        let quotaPausedState = await coordinator.currentState()
        XCTAssertEqual(quotaPausedState, .paused(.quotaOrRateLimited))
        let stopListeningAfterQuota = await audioSpy.stopListeningCallCount
        let stopSpeakingAfterQuota = await audioSpy.stopSpeakingCallCount
        XCTAssertGreaterThanOrEqual(stopListeningAfterQuota, 1)
        XCTAssertGreaterThanOrEqual(stopSpeakingAfterQuota, 1)

        // Resume task only (muted): executes the pending task fresh, never restarts listening, lands in `.muted`.
        let clickDecision = StepDecision(
            mode: .act,
            replyText: "Step 1 をクリックします。",
            action: ActionSpec(target: .candidateID("#e1"), kind: .click)
        )
        backend.setBehavior(.scripted(events: [.completed(clickDecision, promptTokens: 160)]))
        await coordinator.resumeTaskOnlyMuted()

        let postResumeMutedState = await coordinator.currentState()
        let isMutedAfterResume = await coordinator.isMicrophoneMuted()
        let executedCount = await motor.executedCalls.count
        let startedAfterResumeMuted = await audioSpy.startListeningLocales
        XCTAssertEqual(executedCount, 1)
        XCTAssertTrue(isMutedAfterResume)
        XCTAssertEqual(postResumeMutedState, .muted)
        XCTAssertEqual(startedAfterResumeMuted, ["ja_JP"])

        // Re-unmute into `.listening`, hit out-of-turn quota event, and verify `resumeTaskOnlyMuted` with no pending turn lands in `.muted`.
        await coordinator.setMicMuted(false)
        let relisteningState = await coordinator.currentState()
        XCTAssertEqual(relisteningState, .listening)

        await coordinator.handleQuotaOrRateLimited(retryAfterSeconds: nil)
        let secondQuotaState = await coordinator.currentState()
        XCTAssertEqual(secondQuotaState, .paused(.quotaOrRateLimited))

        await coordinator.resumeTaskOnlyMuted()
        let idleMutedState = await coordinator.currentState()
        XCTAssertEqual(idleMutedState, .muted)
    }

    func testComposerTypingMotorHoldFreezesMotorWithoutLatchingManualTakeover() async {
        let perception = FakePerceptionCapturer(candidates: [makeStep1Candidate()])
        let backend = ControllableModelBackend(behavior: .manualStream)
        let motor = FakeMotorExecutor()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            permissionChecker: MutablePermissionChecker()
        )

        let turnTask = Task {
            await coordinator.submitUserText("Step 1 をクリック")
        }
        await backend.waitForManualStreamStart()

        // User clicks into composer and begins typing while turn is active.
        await coordinator.setComposerFocusAndTypingHold(isFocused: true, hasActiveTyping: true)
        let heldFlag = await motor.isComposerHeld
        XCTAssertTrue(heldFlag)

        let clickDecision = StepDecision(
            mode: .act,
            replyText: "Step 1 をクリックします。",
            action: ActionSpec(target: .candidateID("#e1"), kind: .click)
        )
        backend.yieldManualEvent(.completed(clickDecision, promptTokens: 140))
        backend.finishManualStream()

        // Wait deterministically (with generous cooperative scheduler budget) until coordinator enters `.acting` motor-hold gate.
        let actingDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await coordinator.currentState() != .acting && ContinuousClock.now < actingDeadline {
            await Task.yield()
        }

        let stateWhileHeld = await coordinator.currentState()
        let typingState = await coordinator.currentComposerTypingState()
        let presentation = SessionStatePresentation.resolve(
            for: stateWhileHeld,
            modality: .text,
            composerTyping: typingState
        )
        XCTAssertEqual(stateWhileHeld, .acting)
        XCTAssertNotEqual(stateWhileHeld, .paused(.manualTakeover))
        XCTAssertTrue(presentation.isMotorHeld)
        let motorCallsWhileHeld = await motor.executedCalls.count
        XCTAssertEqual(motorCallsWhileHeld, 0)

        // Releasing composer hold allows queued motor execution to finish cleanly.
        await coordinator.setComposerFocusAndTypingHold(isFocused: false, hasActiveTyping: false)
        await turnTask.value

        let finalState = await coordinator.currentState()
        let motorCallsAfterRelease = await motor.executedCalls.count
        let holdHistory = await motor.holdHistory
        XCTAssertEqual(finalState, .idle)
        XCTAssertEqual(motorCallsAfterRelease, 1)
        XCTAssertEqual(holdHistory, [true, false])
    }

    func testM5bStopCancelsBackendAndRejectsLateStaleEpochDeltasWithZeroExecutions() async {
        let perception = FakePerceptionCapturer(candidates: [makeStep1Candidate()])
        let backend = ControllableModelBackend(behavior: .manualStream)
        let motor = FakeMotorExecutor()
        let abortController = LocalAbortEpochController()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            abortController: abortController,
            permissionChecker: MutablePermissionChecker()
        )

        let turnTask = Task {
            await coordinator.submitUserText("Step 1 をクリック")
        }
        await backend.waitForManualStreamStart()

        backend.yieldManualEvent(.replyPreviewDelta("準備中…"))
        let previewDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await coordinator.currentTranscriptEntries().count < 2 && ContinuousClock.now < previewDeadline {
            await Task.yield()
        }

        // Trigger explicit stop while stream is still open.
        await coordinator.stopSession()
        await coordinator.flushPendingCancellations()

        let stateAfterStop = await coordinator.currentState()
        XCTAssertEqual(stateAfterStop, .stopped)
        XCTAssertEqual(backend.cancelCallCount(), 1)

        // Inject late post-abort delta + `.completed(.act)` from the stale stream.
        let staleDecision = StepDecision(
            mode: .act,
            replyText: "遅延アクション",
            action: ActionSpec(target: .candidateID("#e1"), kind: .click)
        )
        backend.yieldManualEvent(.replyPreviewDelta("遅延プレビュー"))
        backend.yieldManualEvent(.completed(staleDecision, promptTokens: 210))
        backend.finishManualStream()
        await turnTask.value

        let finalState = await coordinator.currentState()
        let rejectedCount = await coordinator.lateStreamDeltasRejected()
        let executedLateCount = await coordinator.lateStreamDeltasExecuted()
        let motorCalls = await motor.executedCalls.count
        let transcript = await coordinator.currentTranscriptEntries()

        XCTAssertEqual(finalState, .stopped)
        XCTAssertEqual(rejectedCount, 2)
        XCTAssertEqual(executedLateCount, 0)
        XCTAssertEqual(motorCalls, 0)
        XCTAssertEqual(transcript.count, 1)
        XCTAssertEqual(transcript.first?.role, .user)
    }

    func testT4ScriptedOpenLoopSixStep210msPlanAndTakeoverStopEscDoublePressCutoffs() async {
        XCTAssertEqual(ActionSpeedProfile.balanced.totalStepDurationMs, 210)

        let perception = FakePerceptionCapturer()
        let backend = ControllableModelBackend(behavior: .scripted(events: []))
        let motor = FakeMotorExecutor()
        let abortController = LocalAbortEpochController()

        let coordinator = SessionCoordinator(
            perception: perception,
            backend: backend,
            motorExecutor: motor,
            abortController: abortController,
            permissionChecker: MutablePermissionChecker()
        )

        // 1. Uninterrupted 6-step open-loop plan completes all 6 steps at 210 ms Balanced profile.
        let fullRun = await coordinator.runT4ScriptedOpenLoopPlan()
        XCTAssertEqual(fullRun.stepPeriodMs, 210)
        XCTAssertEqual(fullRun.emittedRecords.count, 6)
        XCTAssertEqual(fullRun.triggerStepIndex, 6)
        XCTAssertEqual(fullRun.postTriggerMotorEvents, 0)
        XCTAssertNil(fullRun.abortEvent)
        XCTAssertEqual(fullRun.finalSessionState, .idle)

        // 2. T4a physical takeover during Step 2 settle -> triggerStepIndex == 2, steps 3..6 unexecuted, `.paused(.manualTakeover)`.
        await motor.setScriptedStepHook { stepIndex in
            if stepIndex == 2 {
                _ = abortController.emitAbort(branch: .nonSkydiveTakeover)
            }
        }
        let t4aResult = await coordinator.runT4ScriptedOpenLoopPlan()
        XCTAssertEqual(t4aResult.stepPeriodMs, 210)
        XCTAssertEqual(t4aResult.emittedRecords.count, 2)
        XCTAssertEqual(t4aResult.triggerStepIndex, 2)
        XCTAssertEqual(t4aResult.postTriggerMotorEvents, 0)
        XCTAssertEqual(t4aResult.abortEvent?.branch, .nonSkydiveTakeover)
        XCTAssertEqual(t4aResult.finalSessionState, .paused(.manualTakeover))

        // 3. T4b converging HUD Stop after Step 2 -> triggerStepIndex == 2, 0 leaks, `.stopped`.
        await motor.setScriptedStepHook { stepIndex in
            if stepIndex == 2 {
                _ = abortController.emitAbort(branch: .ownSurfaceHUDStop)
            }
        }
        let t4bResult = await coordinator.runT4ScriptedOpenLoopPlan()
        XCTAssertEqual(t4bResult.emittedRecords.count, 2)
        XCTAssertEqual(t4bResult.triggerStepIndex, 2)
        XCTAssertEqual(t4bResult.postTriggerMotorEvents, 0)
        XCTAssertEqual(t4bResult.abortEvent?.branch, .ownSurfaceHUDStop)
        XCTAssertEqual(t4bResult.finalSessionState, .stopped)

        // 4. T4c Escx2 after Step 3 -> triggerStepIndex == 3, 0 leaks, `.stopped`.
        await motor.setScriptedStepHook { stepIndex in
            if stepIndex == 3 {
                _ = abortController.emitAbort(branch: .escDoublePress)
            }
        }
        let t4cResult = await coordinator.runT4ScriptedOpenLoopPlan()
        XCTAssertEqual(t4cResult.emittedRecords.count, 3)
        XCTAssertEqual(t4cResult.triggerStepIndex, 3)
        XCTAssertEqual(t4cResult.postTriggerMotorEvents, 0)
        XCTAssertEqual(t4cResult.abortEvent?.branch, .escDoublePress)
        XCTAssertEqual(t4cResult.finalSessionState, .stopped)
    }

    @MainActor
    func testSpeechReadinessProbeFailClosedInstallAndSessionUIStoreBridge() async {
        let probe = SpeechReadinessProbe(
            supportedLocalesReader: { ["ja_JP", "en_US"] },
            installedLocalesReader: { ["en_US"] }
        )
        let supported = await probe.supportedLocales()
        let installed = await probe.installedLocales()
        XCTAssertEqual(supported, ["ja_JP", "en_US"])
        XCTAssertEqual(installed, ["en_US"])

        do {
            try await probe.requestInstall(locale: "ja_JP")
            XCTFail("Expected Milestone 1 SpeechReadinessProbe.requestInstall to fail closed.")
        } catch let error as SpeechAssetInstallError {
            XCTAssertEqual(error, .installerUnavailableInM1(localeIdentifier: "ja_JP"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        let clickDecision = StepDecision(
            mode: .done,
            replyText: "確認しました。"
        )
        let coordinator = SessionCoordinator(
            perception: FakePerceptionCapturer(candidates: [makeStep1Candidate()]),
            backend: ControllableModelBackend(
                behavior: .scripted(events: [.completed(clickDecision, promptTokens: 95)])
            ),
            motorExecutor: FakeMotorExecutor(),
            permissionChecker: MutablePermissionChecker(),
            speechAssets: probe,
            selectedSpeechLocale: "ja_JP"
        )

        let store = SessionUIStore(coordinator: coordinator)
        var openedTab: SettingsTabID?
        store.onOpenSettingsTab = { tab in
            openedTab = tab
        }

        // Toggling to Voice Mode with uninstalled `ja_JP` enters `.paused(.speechAssetMissing("ja_JP"))`.
        store.toggleInputModality()
        await store.flushCommands()
        XCTAssertEqual(store.sessionState, .paused(.speechAssetMissing(localeIdentifier: "ja_JP")))
        XCTAssertEqual(store.statePresentation.hudPill, "Paused: Speech Pack Needed")
        XCTAssertEqual(
            store.statePresentation.inlineBannerTitle,
            "On-Device Speech Pack Required (ja_JP)"
        )

        // Clicking `[ Install Speech Pack ]` fails closed in M1 and remains in `.paused(.speechAssetMissing("ja_JP"))`.
        store.handleInlineControl(.installSpeechPack)
        await store.flushCommands()
        XCTAssertEqual(store.sessionState, .paused(.speechAssetMissing(localeIdentifier: "ja_JP")))

        // Clicking `[ Switch to Text (⌘D) ]` recovers cleanly to `.idle` Text Mode.
        store.handleInlineControl(.switchToTextCmdD)
        await store.flushCommands()
        XCTAssertEqual(store.inputModality, .text)
        XCTAssertEqual(store.sessionState, .idle)

        // Submit a turn via `SessionUIStore`, verify inspector populates, then clear inspector.
        store.submitUserText("状態を確認")
        await store.flushCommands()
        XCTAssertEqual(store.sessionState, .idle)
        XCTAssertEqual(store.turnInspectorEntries.count, 1)
        XCTAssertEqual(store.transcriptEntries.count, 2)

        store.clearTurnInspector()
        await store.flushCommands()
        XCTAssertTrue(store.turnInspectorEntries.isEmpty)

        store.handleInlineControl(.selectModel)
        XCTAssertEqual(openedTab, .modelsAndAccounts)
    }
}
