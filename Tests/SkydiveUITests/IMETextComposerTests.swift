import AppKit
import SkydiveCore
import SkydiveOrchestrator
import SkydiveUI
import XCTest
import os

@MainActor
private final class FocusableControlView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

final class IMETextComposerTests: XCTestCase {
    private static let returnKeyCode: UInt16 = 36

    @MainActor
    func testReturnDuringActiveMarkedTextDoesNotSubmitUntilCommitted() throws {
        let textView = IMETextComposerTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 36))
        var submissions: [String] = []
        textView.onSubmit = { submissions.append($0) }

        // Start Japanese IME pre-commit composition ("へんかん").
        textView.setMarkedText(
            "へんかん",
            selectedRange: NSRange(location: 4, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())

        // Pressing Return while hasMarkedText() == true MUST NOT submit via any keyDown / command path.
        let returnEvent = try makeKeyEvent(characters: "\r", keyCode: Self.returnKeyCode, modifiers: [])
        textView.keyDown(with: returnEvent)
        XCTAssertTrue(submissions.isEmpty)

        textView.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertTrue(submissions.isEmpty)

        textView.insertNewline(nil)
        XCTAssertTrue(submissions.isEmpty)

        // Simulate IME candidate confirmation ("変換"): clears marked text without submitting the turn.
        textView.insertText(
            "変換",
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertEqual(textView.string, "変換")
        XCTAssertTrue(submissions.isEmpty)

        // Subsequent Return with hasMarkedText() == false submits and clears the buffer.
        textView.keyDown(with: returnEvent)
        XCTAssertEqual(submissions, ["変換"])
        XCTAssertEqual(textView.string, "")
    }

    @MainActor
    func testShiftReturnInsertsNewlineWithoutSubmittingAndPreservesMultilineText() throws {
        let textView = IMETextComposerTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 48))
        var submissions: [String] = []
        textView.onSubmit = { submissions.append($0) }

        textView.insertText("棒グラフにして", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(textView.hasMarkedText())

        let shiftReturnEvent = try makeKeyEvent(
            characters: "\r",
            keyCode: Self.returnKeyCode,
            modifiers: [.shift]
        )
        textView.keyDown(with: shiftReturnEvent)
        XCTAssertTrue(submissions.isEmpty)
        XCTAssertEqual(textView.string, "棒グラフにして\n")

        textView.insertText("凡例を右へ", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(textView.string, "棒グラフにして\n凡例を右へ")
        XCTAssertTrue(submissions.isEmpty)

        let plainReturnEvent = try makeKeyEvent(
            characters: "\r",
            keyCode: Self.returnKeyCode,
            modifiers: []
        )
        textView.keyDown(with: plainReturnEvent)
        XCTAssertEqual(submissions, ["棒グラフにして\n凡例を右へ"])
        XCTAssertEqual(textView.string, "")
    }

    @MainActor
    func testWhitespaceOnlyPromptDoesNotSubmitOnReturn() throws {
        let textView = IMETextComposerTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 36))
        var submissions: [String] = []
        textView.onSubmit = { submissions.append($0) }

        textView.insertText("   \n  ", replacementRange: NSRange(location: NSNotFound, length: 0))
        let plainReturnEvent = try makeKeyEvent(
            characters: "\r",
            keyCode: Self.returnKeyCode,
            modifiers: []
        )
        textView.keyDown(with: plainReturnEvent)
        XCTAssertTrue(submissions.isEmpty)
    }

    @MainActor
    func testFocusTypingMotorHoldLifecycleAndTwoPointFocusRing() throws {
        let panel = SkydiveHUDPanel(contentRect: NSRect(x: 100, y: 600, width: 520, height: 140))
        defer { panel.close() }

        let container = IMETextComposerContainerView(
            frame: NSRect(x: 12, y: 12, width: 360, height: 36),
            theme: .dark
        )
        panel.contentView?.addSubview(container)

        var recordedHoldEvents: [(isFocused: Bool, hasActiveTyping: Bool)] = []
        var recordedTypingStates: [ComposerTypingState] = []
        var recordedFocusChanges: [Bool] = []
        var submissions: [String] = []

        container.textView.onFocusMotorHoldChange = { isFocused, hasActiveTyping in
            recordedHoldEvents.append((isFocused, hasActiveTyping))
        }
        container.textView.onTypingStateChange = { state in
            recordedTypingStates.append(state)
        }
        container.textView.onFocusChanged = { isFocused in
            recordedFocusChanges.append(isFocused)
        }
        container.textView.onSubmit = { submissions.append($0) }

        XCTAssertFalse(container.textView.isComposerFocused)
        XCTAssertEqual(container.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertFalse(panel.isComposerFocused)

        // Focusing composer activates motor hold and renders 2 pt focus ring.
        XCTAssertTrue(panel.makeFirstResponder(container.textView))
        XCTAssertTrue(container.textView.isComposerFocused)
        XCTAssertTrue(panel.isComposerFocused)
        XCTAssertEqual(container.layer?.borderWidth ?? 0, SkydiveTheme.focusRingWidthPt, accuracy: 0.001)
        XCTAssertEqual(recordedHoldEvents.last?.isFocused, true)
        XCTAssertEqual(recordedHoldEvents.last?.hasActiveTyping, false)
        XCTAssertEqual(recordedTypingStates.last?.holdsMotor, true)

        // Active IME composition reports both isFocused and hasActiveTyping == true.
        container.textView.setMarkedText(
            "やっぱり右",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertEqual(recordedHoldEvents.last?.isFocused, true)
        XCTAssertEqual(recordedHoldEvents.last?.hasActiveTyping, true)
        XCTAssertEqual(recordedTypingStates.last?.hasMarkedText, true)
        XCTAssertEqual(recordedTypingStates.last?.holdsMotor, true)

        // Confirming IME text keeps composer motor hold active while editing continues.
        container.textView.insertText(
            "やっぱり右",
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertFalse(container.textView.hasMarkedText())
        XCTAssertEqual(recordedHoldEvents.last?.isFocused, true)
        XCTAssertEqual(recordedHoldEvents.last?.hasActiveTyping, true)

        // Submitting via Return releases composer focus WITHOUT emitting a standalone
        // onFocusMotorHoldChange(false, false) ahead of onSubmit.
        let holdCountBeforeSubmit = recordedHoldEvents.count
        let returnEvent = try makeKeyEvent(
            characters: "\r",
            keyCode: Self.returnKeyCode,
            modifiers: []
        )
        container.textView.keyDown(with: returnEvent)
        XCTAssertEqual(submissions, ["やっぱり右"])
        XCTAssertFalse(container.textView.isComposerFocused)
        XCTAssertFalse(panel.isComposerFocused)
        XCTAssertEqual(container.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(recordedHoldEvents.count, holdCountBeforeSubmit)
        XCTAssertEqual(recordedHoldEvents.last?.isFocused, true)
        XCTAssertEqual(recordedHoldEvents.last?.hasActiveTyping, true)
        XCTAssertEqual(recordedTypingStates.last?.holdsMotor, false)
        XCTAssertEqual(recordedFocusChanges.last, false)

        // Non-submit focus loss (Escape / makeFirstResponder(nil)) still emits onFocusMotorHoldChange(false, false).
        XCTAssertTrue(panel.makeFirstResponder(container.textView))
        XCTAssertTrue(container.textView.isComposerFocused)
        container.textView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(container.textView.isComposerFocused)
        XCTAssertEqual(recordedHoldEvents.last?.isFocused, false)
        XCTAssertEqual(recordedHoldEvents.last?.hasActiveTyping, false)
        XCTAssertEqual(recordedFocusChanges.last, false)

        XCTAssertTrue(panel.makeFirstResponder(container.textView))
        XCTAssertTrue(panel.makeFirstResponder(nil))
        XCTAssertFalse(container.textView.isComposerFocused)
        XCTAssertEqual(recordedHoldEvents.last?.isFocused, false)
        XCTAssertEqual(recordedHoldEvents.last?.hasActiveTyping, false)
    }

    @MainActor
    func testR13B6ComposerReturnSubmissionExpiresOldTurnTokenBeforeReleasingMotorHold() async throws {
        struct ComposerTestPerception: PerceptionCapturing {
            func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
                let candidate = CandidateElement(
                    id: "#e2",
                    snapshotEpoch: epoch,
                    pid: 5100,
                    bundleID: "app.skydive.test",
                    windowID: 42,
                    role: "AXButton",
                    title: "Target",
                    screenRectPt: CGRect(x: 100, y: 100, width: 80, height: 32)
                )
                return ObservationSnapshot(
                    epoch: epoch,
                    capturedAtContinuousTicks: epoch * 1_000,
                    frontmostPID: 5100,
                    frontmostBundleID: "app.skydive.test",
                    frontmostAppName: "TestApp",
                    windowID: 42,
                    windowTitle: "Test Window",
                    isPartialSnapshot: false,
                    candidates: [candidate],
                    windowBoundsQuartzPt: CGRect(x: 80, y: 80, width: 640, height: 480)
                )
            }
        }
        struct ComposerTestPermissions: PermissionChecking {
            func isGranted(_ kind: PermissionKind) -> Bool { true }
            func hasAudioInputDevice() -> Bool { true }
            func openSystemSettings(for target: SettingsNavigationTarget) {}
        }
        actor ComposerTestSpeechAssets: SpeechAssetManaging {
            func supportedLocales() async -> Set<String> { ["ja_JP"] }
            func installedLocales() async -> Set<String> { ["ja_JP"] }
            func requestInstall(locale: String) async throws {}
        }
        final class ComposerTestBackend: ModelBackend, Sendable {
            private struct State: Sendable {
                var continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation?
                var startWaiters: [CheckedContinuation<Bool, Never>] = []
                var queued: [StepDecision] = []
                var receivedUtterances: [String] = []
            }
            let id: BackendID = .openAICompatible(endpointID: UUID())
            let latencyClass: BackendLatencyClass = .classADirectAPI
            private let lock = OSAllocatedUnfairLock(initialState: State())

            func enqueue(_ decision: StepDecision) {
                lock.withLock { $0.queued.append(decision) }
            }
            func receivedUtterances() -> [String] {
                lock.withLock { $0.receivedUtterances }
            }
            func waitForManualStreamStart(timeout: Duration = .seconds(2)) async -> Bool {
                if lock.withLock({ $0.continuation != nil }) { return true }
                return await withCheckedContinuation { cont in
                    let already = lock.withLock { state -> Bool in
                        if state.continuation != nil { return true }
                        state.startWaiters.append(cont)
                        return false
                    }
                    if already { cont.resume(returning: true); return }
                    Task.detached { [weak self] in
                        try? await Task.sleep(for: timeout)
                        guard let self else { return }
                        let timedOut = self.lock.withLock { state -> [CheckedContinuation<Bool, Never>] in
                            let pending = state.startWaiters
                            state.startWaiters.removeAll()
                            return pending
                        }
                        for w in timedOut { w.resume(returning: false) }
                    }
                }
            }
            func yieldAndFinish(_ event: DecisionStreamEvent) {
                let cont = lock.withLock { state -> AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation? in
                    let c = state.continuation
                    state.continuation = nil
                    return c
                }
                cont?.yield(event)
                cont?.finish()
            }
            func probeReadiness() async -> BackendReadiness { .ready }
            func capabilities() async -> CapabilityDescriptor {
                CapabilityDescriptor(
                    acceptsText: true,
                    acceptsStillImages: true,
                    structuredOutput: .jsonSchema,
                    supportsStreaming: true,
                    contextWindowTokens: 16_384,
                    tokenCounter: .calibratedHeuristic,
                    allowsConcurrentTurns: true
                )
            }
            func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
                ProvenanceBadge(
                    brainLabel: "Test -> local",
                    payerLabel: "Local",
                    transmittedModalities: [.userTranscript],
                    transmitsExternally: false,
                    activeCustomRuleCount: activeCustomRuleCount
                )
            }
            func countTokens(for payload: PromptPayload) async -> Int { 10 }
            func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
                let queuedDecision = lock.withLock { state -> StepDecision? in
                    state.receivedUtterances.append(request.payload.userUtterance)
                    return state.queued.isEmpty ? nil : state.queued.removeFirst()
                }
                return AsyncThrowingStream { continuation in
                    if let queuedDecision {
                        continuation.yield(.completed(queuedDecision, promptTokens: 20))
                        continuation.finish()
                        return
                    }
                    let waiters = self.lock.withLock { state -> [CheckedContinuation<Bool, Never>] in
                        state.continuation = continuation
                        let pending = state.startWaiters
                        state.startWaiters.removeAll()
                        return pending
                    }
                    for w in waiters { w.resume(returning: true) }
                }
            }
            func cancelActiveTurn() async {}
        }
        actor ComposerTestMotor: MotorExecuting {
            private(set) var executedActions: [ActionSpec] = []
            private var onHoldChangeHook: (@Sendable (Bool) async -> Void)?

            func setOnHoldChangeHook(_ hook: (@Sendable (Bool) async -> Void)?) {
                self.onHoldChangeHook = hook
            }
            func execute(
                action: ActionSpec,
                candidate: CandidateElement?,
                snapshotEpoch: UInt64,
                stepIndex: Int,
                speedProfile: ActionSpeedProfile,
                abortToken: AbortToken
            ) async -> MotorOutcome {
                if abortToken.isAborted { return .aborted(nil) }
                executedActions.append(action)
                return .executed(
                    MotorDispatchRecord(
                        stepIndex: stepIndex,
                        kind: .cgMouseClick,
                        emittedAtContinuousTicks: MonotonicTime.nowTicks()
                    )
                )
            }
            func executeResolved(
                action: ActionSpec,
                candidate: CandidateElement?,
                targetContext: MotorTargetContext,
                snapshotEpoch: UInt64,
                stepIndex: Int,
                speedProfile: ActionSpeedProfile,
                abortToken: AbortToken
            ) async -> MotorOutcome {
                await execute(
                    action: action,
                    candidate: candidate,
                    snapshotEpoch: snapshotEpoch,
                    stepIndex: stepIndex,
                    speedProfile: speedProfile,
                    abortToken: abortToken
                )
            }
            func setComposerMotorHold(_ isHeld: Bool) async {
                if let hook = onHoldChangeHook {
                    await hook(isHeld)
                }
            }
            func runScriptedOpenLoopPlan(
                targetsQuartzPt: [CGPoint],
                candidates: [CandidateElement?],
                snapshotEpoch: UInt64,
                speedProfile: ActionSpeedProfile,
                abortToken: AbortToken,
                onStepEmitted: @Sendable (MotorDispatchRecord) -> Void
            ) async -> [MotorDispatchRecord] { [] }
            func drainDispatchLog() async -> [MotorDispatchRecord] { [] }
        }

        let panel = SkydiveHUDPanel(contentRect: NSRect(x: 100, y: 600, width: 520, height: 140))
        defer { panel.close() }
        let container = IMETextComposerContainerView(
            frame: NSRect(x: 12, y: 12, width: 360, height: 36),
            theme: .dark
        )
        panel.contentView?.addSubview(container)

        let backend = ComposerTestBackend()
        let motor = ComposerTestMotor()
        let abortController = LocalAbortEpochController()
        let coordinator = SessionCoordinator(
            perception: ComposerTestPerception(),
            backend: backend,
            motorExecutor: motor,
            abortController: abortController,
            permissionChecker: ComposerTestPermissions(),
            speechAssets: ComposerTestSpeechAssets()
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.syncFromCoordinator()

        var recordedFocusChanges: [Bool] = []
        // Wire the exact SkydiveHUDView callbacks.
        container.textView.onSubmit = { submittedText in
            uiStore.submitUserText(submittedText)
        }
        container.textView.onFocusMotorHoldChange = { isFocused, hasActiveTyping in
            uiStore.setComposerFocusAndTypingHold(
                isFocused: isFocused,
                hasActiveTyping: hasActiveTyping
            )
        }
        container.textView.onFocusChanged = { isFocused in
            recordedFocusChanges.append(isFocused)
        }

        // Launch Turn 1 directly on coordinator so uiStore FIFO stays free for composer hold events.
        let turn1Task = Task {
            await coordinator.submitUserText("旧タスク")
        }
        let started1 = await backend.waitForManualStreamStart(timeout: .seconds(2))
        XCTAssertTrue(started1)

        // Focus composer and type replacement instruction so motor hold is active.
        XCTAssertTrue(panel.makeFirstResponder(container.textView))
        container.textView.insertText("新しい指示", replacementRange: NSRange(location: NSNotFound, length: 0))
        await uiStore.flushCommands()

        backend.yieldAndFinish(
            .completed(
                StepDecision(
                    mode: .act,
                    replyText: "クリックします。",
                    action: ActionSpec(target: .candidateID("#e2"), kind: .click, parameters: ActionParameters())
                ),
                promptTokens: 50
            )
        )
        var enteredActing = false
        for _ in 0..<200 {
            if await coordinator.currentState() == .acting {
                enteredActing = true
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(enteredActing)

        let oldTurnToken = abortController.issueToken(isSessionActing: true)
        XCTAssertFalse(oldTurnToken.isAborted)

        let sawHoldReleaseLock = OSAllocatedUnfairLock(initialState: false)
        let oldTokenAbortedAtReleaseLock = OSAllocatedUnfairLock(initialState: false)
        await motor.setOnHoldChangeHook { isHeld in
            guard !isHeld else { return }
            sawHoldReleaseLock.withLock { $0 = true }
            let aborted = oldTurnToken.isAborted
            oldTokenAbortedAtReleaseLock.withLock { $0 = aborted }
        }

        backend.enqueue(StepDecision(mode: .done, replyText: "新しい指示を完了しました。"))

        // Fire a real Return NSEvent into container.textView.keyDown(with:).
        let returnEvent = try makeKeyEvent(
            characters: "\r",
            keyCode: Self.returnKeyCode,
            modifiers: []
        )
        container.textView.keyDown(with: returnEvent)
        await uiStore.flushCommands()
        await turn1Task.value

        XCTAssertTrue(sawHoldReleaseLock.withLock { $0 }, "Expected setComposerMotorHold(false) to fire during submitUserText")
        XCTAssertTrue(
            oldTokenAbortedAtReleaseLock.withLock { $0 },
            "Old turn's AbortToken must already have isAborted == true when setComposerMotorHold(false) runs"
        )
        let executedActions = await motor.executedActions
        XCTAssertEqual(executedActions.count, 0, "Old turn must dispatch 0 motor actions")
        XCTAssertEqual(backend.receivedUtterances(), ["旧タスク", "新しい指示"])
        let finalCoordState = await coordinator.currentState()
        XCTAssertEqual(finalCoordState, .idle)
        XCTAssertEqual(uiStore.sessionState, .idle)
        XCTAssertFalse(container.textView.isComposerFocused)
        XCTAssertFalse(panel.isComposerFocused)
        XCTAssertEqual(recordedFocusChanges.last, false)
    }

    @MainActor
    func testR14B1HUDSubmittedTurnHonorsMidTurnComposerMotorHoldAndReturnCorrection() async throws {
        struct R14Perception: PerceptionCapturing {
            func captureSnapshot(epoch: UInt64) async -> ObservationSnapshot {
                let candidate = CandidateElement(
                    id: "#e2",
                    snapshotEpoch: epoch,
                    pid: 5100,
                    bundleID: "app.skydive.test",
                    windowID: 42,
                    role: "AXButton",
                    title: "Target",
                    screenRectPt: CGRect(x: 100, y: 100, width: 80, height: 32)
                )
                return ObservationSnapshot(
                    epoch: epoch,
                    capturedAtContinuousTicks: epoch * 1_000,
                    frontmostPID: 5100,
                    frontmostBundleID: "app.skydive.test",
                    frontmostAppName: "TestApp",
                    windowID: 42,
                    windowTitle: "Test Window",
                    isPartialSnapshot: false,
                    candidates: [candidate],
                    windowBoundsQuartzPt: CGRect(x: 80, y: 80, width: 640, height: 480)
                )
            }
        }
        struct R14Permissions: PermissionChecking {
            func isGranted(_ kind: PermissionKind) -> Bool { true }
            func hasAudioInputDevice() -> Bool { true }
            func openSystemSettings(for target: SettingsNavigationTarget) {}
        }
        actor R14SpeechAssets: SpeechAssetManaging {
            func supportedLocales() async -> Set<String> { ["ja_JP"] }
            func installedLocales() async -> Set<String> { ["ja_JP"] }
            func requestInstall(locale: String) async throws {}
        }
        final class R14Backend: ModelBackend, Sendable {
            private struct State: Sendable {
                var continuation: AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation?
                var startWaiters: [CheckedContinuation<Bool, Never>] = []
                var queued: [StepDecision] = []
                var receivedUtterances: [String] = []
            }
            let id: BackendID = .openAICompatible(endpointID: UUID())
            let latencyClass: BackendLatencyClass = .classADirectAPI
            private let lock = OSAllocatedUnfairLock(initialState: State())

            func enqueue(_ decision: StepDecision) {
                lock.withLock { $0.queued.append(decision) }
            }
            func receivedUtterances() -> [String] {
                lock.withLock { $0.receivedUtterances }
            }
            func waitForManualStreamStart(timeout: Duration = .seconds(2)) async -> Bool {
                if lock.withLock({ $0.continuation != nil }) { return true }
                return await withCheckedContinuation { cont in
                    let already = lock.withLock { state -> Bool in
                        if state.continuation != nil { return true }
                        state.startWaiters.append(cont)
                        return false
                    }
                    if already { cont.resume(returning: true); return }
                    Task.detached { [weak self] in
                        try? await Task.sleep(for: timeout)
                        guard let self else { return }
                        let timedOut = self.lock.withLock { state -> [CheckedContinuation<Bool, Never>] in
                            let pending = state.startWaiters
                            state.startWaiters.removeAll()
                            return pending
                        }
                        for w in timedOut { w.resume(returning: false) }
                    }
                }
            }
            func yieldAndFinish(_ event: DecisionStreamEvent) {
                let cont = lock.withLock { state -> AsyncThrowingStream<DecisionStreamEvent, Error>.Continuation? in
                    let c = state.continuation
                    state.continuation = nil
                    return c
                }
                cont?.yield(event)
                cont?.finish()
            }
            func probeReadiness() async -> BackendReadiness { .ready }
            func capabilities() async -> CapabilityDescriptor {
                CapabilityDescriptor(
                    acceptsText: true,
                    acceptsStillImages: true,
                    structuredOutput: .jsonSchema,
                    supportsStreaming: true,
                    contextWindowTokens: 16_384,
                    tokenCounter: .calibratedHeuristic,
                    allowsConcurrentTurns: true
                )
            }
            func provenance(activeCustomRuleCount: Int, imageAttached: Bool) async -> ProvenanceBadge {
                ProvenanceBadge(
                    brainLabel: "Test -> local",
                    payerLabel: "Local",
                    transmittedModalities: [.userTranscript],
                    transmitsExternally: false,
                    activeCustomRuleCount: activeCustomRuleCount
                )
            }
            func countTokens(for payload: PromptPayload) async -> Int { 10 }
            func decide(request: DecisionRequest, abortToken: AbortToken) -> AsyncThrowingStream<DecisionStreamEvent, Error> {
                let queuedDecision = lock.withLock { state -> StepDecision? in
                    state.receivedUtterances.append(request.payload.userUtterance)
                    return state.queued.isEmpty ? nil : state.queued.removeFirst()
                }
                return AsyncThrowingStream { continuation in
                    if let queuedDecision {
                        continuation.yield(.completed(queuedDecision, promptTokens: 20))
                        continuation.finish()
                        return
                    }
                    let waiters = self.lock.withLock { state -> [CheckedContinuation<Bool, Never>] in
                        state.continuation = continuation
                        let pending = state.startWaiters
                        state.startWaiters.removeAll()
                        return pending
                    }
                    for w in waiters { w.resume(returning: true) }
                }
            }
            func cancelActiveTurn() async {}
        }
        actor R14Motor: MotorExecuting {
            private(set) var executedActions: [ActionSpec] = []
            private var onHoldChangeHook: (@Sendable (Bool) async -> Void)?

            func setOnHoldChangeHook(_ hook: (@Sendable (Bool) async -> Void)?) {
                self.onHoldChangeHook = hook
            }
            func execute(
                action: ActionSpec,
                candidate: CandidateElement?,
                snapshotEpoch: UInt64,
                stepIndex: Int,
                speedProfile: ActionSpeedProfile,
                abortToken: AbortToken
            ) async -> MotorOutcome {
                if abortToken.isAborted { return .aborted(nil) }
                executedActions.append(action)
                return .executed(
                    MotorDispatchRecord(
                        stepIndex: stepIndex,
                        kind: .cgMouseClick,
                        emittedAtContinuousTicks: MonotonicTime.nowTicks()
                    )
                )
            }
            func executeResolved(
                action: ActionSpec,
                candidate: CandidateElement?,
                targetContext: MotorTargetContext,
                snapshotEpoch: UInt64,
                stepIndex: Int,
                speedProfile: ActionSpeedProfile,
                abortToken: AbortToken
            ) async -> MotorOutcome {
                await execute(
                    action: action,
                    candidate: candidate,
                    snapshotEpoch: snapshotEpoch,
                    stepIndex: stepIndex,
                    speedProfile: speedProfile,
                    abortToken: abortToken
                )
            }
            func setComposerMotorHold(_ isHeld: Bool) async {
                if let hook = onHoldChangeHook {
                    await hook(isHeld)
                }
            }
            func runScriptedOpenLoopPlan(
                targetsQuartzPt: [CGPoint],
                candidates: [CandidateElement?],
                snapshotEpoch: UInt64,
                speedProfile: ActionSpeedProfile,
                abortToken: AbortToken,
                onStepEmitted: @Sendable (MotorDispatchRecord) -> Void
            ) async -> [MotorDispatchRecord] { [] }
            func drainDispatchLog() async -> [MotorDispatchRecord] { [] }
        }
        final class DecliningFirstResponderWindow: NSWindow {
            var declineNilFirstResponder: Bool = false
            override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
                if declineNilFirstResponder && responder == nil {
                    return false
                }
                return super.makeFirstResponder(responder)
            }
        }

        // Part 1: Both Turn 1 and Turn 2 flow through uiStore.submitUserText(...) (real HUD path).
        let panel = SkydiveHUDPanel(contentRect: NSRect(x: 100, y: 600, width: 520, height: 140))
        defer { panel.close() }
        let container = IMETextComposerContainerView(
            frame: NSRect(x: 12, y: 12, width: 360, height: 36),
            theme: .dark
        )
        panel.contentView?.addSubview(container)

        let backend = R14Backend()
        let motor = R14Motor()
        let abortController = LocalAbortEpochController()
        let coordinator = SessionCoordinator(
            perception: R14Perception(),
            backend: backend,
            motorExecutor: motor,
            abortController: abortController,
            permissionChecker: R14Permissions(),
            speechAssets: R14SpeechAssets()
        )
        let uiStore = SessionUIStore(coordinator: coordinator)
        await uiStore.syncFromCoordinator()

        var recordedFocusChanges: [Bool] = []
        container.textView.onSubmit = { submittedText in
            uiStore.submitUserText(submittedText)
        }
        container.textView.onFocusMotorHoldChange = { isFocused, hasActiveTyping in
            uiStore.setComposerFocusAndTypingHold(
                isFocused: isFocused,
                hasActiveTyping: hasActiveTyping
            )
        }
        container.textView.onFocusChanged = { isFocused in
            recordedFocusChanges.append(isFocused)
        }

        uiStore.submitUserText("旧タスク")
        let started1 = await backend.waitForManualStreamStart(timeout: .seconds(2))
        XCTAssertTrue(started1)

        // Focus composer and type while Turn 1 is still in flight; flush only control commands.
        XCTAssertTrue(panel.makeFirstResponder(container.textView))
        container.textView.insertText("新しい指示", replacementRange: NSRange(location: NSNotFound, length: 0))
        await uiStore.flushCommands(awaitInFlightTurns: false)
        let holdState = await coordinator.projection().composerTypingState
        XCTAssertTrue(holdState.holdsMotor, "Composer motor hold must reach coordinator while HUD-submitted Turn 1 is still in flight")

        backend.yieldAndFinish(
            .completed(
                StepDecision(
                    mode: .act,
                    replyText: "クリックします。",
                    action: ActionSpec(target: .candidateID("#e2"), kind: .click, parameters: ActionParameters())
                ),
                promptTokens: 50
            )
        )
        var enteredActing = false
        for _ in 0..<200 {
            if await coordinator.currentState() == .acting {
                enteredActing = true
                break
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(enteredActing)

        let oldTurnToken = abortController.issueToken(isSessionActing: true)
        XCTAssertFalse(oldTurnToken.isAborted)

        let sawHoldReleaseLock = OSAllocatedUnfairLock(initialState: false)
        let oldTokenAbortedAtReleaseLock = OSAllocatedUnfairLock(initialState: false)
        await motor.setOnHoldChangeHook { isHeld in
            guard !isHeld else { return }
            sawHoldReleaseLock.withLock { $0 = true }
            let aborted = oldTurnToken.isAborted
            oldTokenAbortedAtReleaseLock.withLock { $0 = aborted }
        }

        backend.enqueue(StepDecision(mode: .done, replyText: "新しい指示を完了しました。"))

        let returnEvent = try makeKeyEvent(
            characters: "\r",
            keyCode: Self.returnKeyCode,
            modifiers: []
        )
        container.textView.keyDown(with: returnEvent)
        await uiStore.flushCommands()

        XCTAssertTrue(sawHoldReleaseLock.withLock { $0 }, "Expected setComposerMotorHold(false) during Turn 2 submission")
        XCTAssertTrue(
            oldTokenAbortedAtReleaseLock.withLock { $0 },
            "Old turn's AbortToken must already have isAborted == true when setComposerMotorHold(false) runs"
        )
        let executedActions = await motor.executedActions
        XCTAssertEqual(executedActions.count, 0, "Old turn must dispatch 0 motor actions")
        XCTAssertEqual(backend.receivedUtterances(), ["旧タスク", "新しい指示"])
        let finalCoordState = await coordinator.currentState()
        XCTAssertEqual(finalCoordState, .idle)
        XCTAssertEqual(uiStore.sessionState, .idle)
        XCTAssertFalse(container.textView.isComposerFocused)
        XCTAssertFalse(panel.isComposerFocused)
        XCTAssertEqual(recordedFocusChanges.last, false)

        // Part 2: Declined makeFirstResponder(nil) still resets focus state, border, and callbacks.
        let decliningPanel = DecliningFirstResponderWindow(
            contentRect: NSRect(x: 100, y: 600, width: 520, height: 140),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        decliningPanel.isReleasedWhenClosed = false
        defer { decliningPanel.close() }
        let fallbackContainer = IMETextComposerContainerView(
            frame: NSRect(x: 12, y: 12, width: 360, height: 36),
            theme: .dark
        )
        decliningPanel.contentView?.addSubview(fallbackContainer)
        var fallbackFocusChanges: [Bool] = []
        fallbackContainer.textView.onFocusChanged = { fallbackFocusChanges.append($0) }
        XCTAssertTrue(decliningPanel.makeFirstResponder(fallbackContainer.textView))
        XCTAssertTrue(fallbackContainer.textView.isComposerFocused)
        XCTAssertEqual(fallbackContainer.layer?.borderWidth ?? 0, SkydiveTheme.focusRingWidthPt, accuracy: 0.001)
        decliningPanel.declineNilFirstResponder = true
        fallbackContainer.textView.cancelOperation(nil)
        XCTAssertFalse(fallbackContainer.textView.isComposerFocused)
        XCTAssertEqual(fallbackContainer.layer?.borderWidth ?? 0, 1.0, accuracy: 0.001)
        XCTAssertEqual(fallbackFocusChanges.last, false)
    }

    @MainActor
    func testTabAndEscapeKeyboardNavigationRespectMarkedText() {
        let panel = SkydiveHUDPanel(contentRect: NSRect(x: 100, y: 600, width: 520, height: 140))
        defer { panel.close() }

        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 140))
        let composerContainer = IMETextComposerContainerView(frame: NSRect(x: 12, y: 12, width: 320, height: 36))
        let nextControl = FocusableControlView(frame: NSRect(x: 344, y: 12, width: 80, height: 36))
        rootView.addSubview(composerContainer)
        rootView.addSubview(nextControl)
        panel.contentView = rootView

        composerContainer.textView.nextKeyView = nextControl
        nextControl.nextKeyView = composerContainer.textView

        XCTAssertTrue(panel.makeFirstResponder(composerContainer.textView))
        XCTAssertTrue(panel.firstResponder === composerContainer.textView)

        // During IME marked text, Tab stays inside the composer rather than jumping focus away.
        composerContainer.textView.setMarkedText(
            "てすと",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        composerContainer.textView.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(panel.firstResponder === composerContainer.textView)

        // After unmarking text, Tab moves focus to nextKeyView, and Escape releases composer focus.
        composerContainer.textView.unmarkText()
        XCTAssertFalse(composerContainer.textView.hasMarkedText())

        composerContainer.textView.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(panel.firstResponder === nextControl)

        XCTAssertTrue(panel.makeFirstResponder(composerContainer.textView))
        XCTAssertTrue(composerContainer.textView.isComposerFocused)
        composerContainer.textView.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(composerContainer.textView.isComposerFocused)
    }

    @MainActor
    private func makeKeyEvent(
        characters: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags
    ) throws -> NSEvent {
        let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )
        return try XCTUnwrap(event)
    }
}
