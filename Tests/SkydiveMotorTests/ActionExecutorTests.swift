import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveMotor
import XCTest
import os

// MARK: - Deterministic Motor Clock & Mock AX Performer

private final class SteppingTestMotorClock: MotorClock, Sendable {
    private struct State: Sendable {
        var currentTicks: UInt64
        var sleepHooks: [@Sendable (UInt64) -> Void] = []
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(initialTicks: UInt64 = 1_000_000) {
        self.lock = OSAllocatedUnfairLock(initialState: State(currentTicks: initialTicks))
    }

    func nowTicks() -> UInt64 {
        lock.withLock { $0.currentTicks }
    }

    func addSleepHook(_ hook: @escaping @Sendable (UInt64) -> Void) {
        lock.withLock { state in
            state.sleepHooks.append(hook)
        }
    }

    @discardableResult
    func advance(milliseconds: Double) -> UInt64 {
        let deltaNs = UInt64((milliseconds * 1_000_000.0).rounded())
        let deltaTicks = MonotonicTime.nanosecondsToTicks(deltaNs)
        return lock.withLock { state in
            state.currentTicks += deltaTicks
            return state.currentTicks
        }
    }

    func sleep(untilContinuousTicks targetTicks: UInt64, abortToken: AbortToken) async {
        if abortToken.isAborted || Task.isCancelled {
            return
        }
        let hooks: [@Sendable (UInt64) -> Void] = lock.withLock { state in
            if targetTicks > state.currentTicks {
                state.currentTicks = targetTicks
            }
            return state.sleepHooks
        }
        for hook in hooks {
            hook(nowTicks())
        }
        await Task.yield()
    }

    func withDeadline<T: Sendable>(
        nanoseconds: UInt64,
        abortToken: AbortToken,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        if abortToken.isAborted || Task.isCancelled {
            return nil
        }
        let start = nowTicks()
        let result = await operation()
        let end = nowTicks()
        guard !abortToken.isAborted,
              MonotonicTime.elapsedNanoseconds(from: start, to: end) < nanoseconds else {
            return nil
        }
        return result
    }
}

private actor MockAXActionPerformer: AXActionPerforming {
    var liveStates: [String: AXLiveElementState] = [:]
    var liveQueryLatencyMs: Double = 0.2
    var pressAnimationLatencyMs: Double = 0.0
    var pressResults: [String: Bool] = [:]
    var setValueResults: [String: Bool] = [:]
    var focusResults: [String: Bool] = [:]

    private(set) var pressCalls: [(epoch: UInt64, id: String)] = []
    private(set) var pressDispatchTicks: [UInt64] = []
    private(set) var pressCompletionTicks: [UInt64] = []
    private(set) var setValueCalls: [(text: String, epoch: UInt64, id: String)] = []
    private(set) var focusCalls: [(epoch: UInt64, id: String)] = []

    private let clock: SteppingTestMotorClock

    init(clock: SteppingTestMotorClock) {
        self.clock = clock
    }

    func configure(
        id: String,
        liveState: AXLiveElementState?,
        pressResult: Bool = true,
        setValueResult: Bool = true,
        focusResult: Bool = true,
        queryLatencyMs: Double = 0.2
    ) {
        if let liveState {
            liveStates[id] = liveState
        } else {
            liveStates.removeValue(forKey: id)
        }
        pressResults[id] = pressResult
        setValueResults[id] = setValueResult
        focusResults[id] = focusResult
        liveQueryLatencyMs = queryLatencyMs
    }

    func liveElementState(epoch: UInt64, candidateID: String) async -> AXLiveElementState? {
        _ = clock.advance(milliseconds: liveQueryLatencyMs)
        return liveStates[candidateID]
    }

    func setPressAnimationLatencyMs(_ milliseconds: Double) {
        pressAnimationLatencyMs = milliseconds
    }

    func performPress(epoch: UInt64, candidateID: String) async -> Bool {
        pressCalls.append((epoch, candidateID))
        pressDispatchTicks.append(clock.nowTicks())
        if pressAnimationLatencyMs > 0 {
            _ = clock.advance(milliseconds: pressAnimationLatencyMs)
        }
        pressCompletionTicks.append(clock.nowTicks())
        return pressResults[candidateID] ?? false
    }

    func setValue(_ text: String, epoch: UInt64, candidateID: String) async -> Bool {
        setValueCalls.append((text, epoch, candidateID))
        return setValueResults[candidateID] ?? false
    }

    func focusElement(epoch: UInt64, candidateID: String) async -> Bool {
        focusCalls.append((epoch, candidateID))
        return focusResults[candidateID] ?? false
    }
}

private actor RealClockAXPerformerStub: AXActionPerforming {
    var stateToReturn: AXLiveElementState?
    var simulatedHangMilliseconds: Int = 0
    private(set) var pressedIDs: [String] = []

    init(stateToReturn: AXLiveElementState?) {
        self.stateToReturn = stateToReturn
    }

    func setHang(milliseconds: Int) {
        self.simulatedHangMilliseconds = milliseconds
    }

    func liveElementState(epoch: UInt64, candidateID: String) async -> AXLiveElementState? {
        if simulatedHangMilliseconds > 0 {
            try? await ContinuousClock().sleep(
                for: .milliseconds(simulatedHangMilliseconds),
                tolerance: .zero
            )
        }
        return stateToReturn
    }

    func performPress(epoch: UInt64, candidateID: String) async -> Bool {
        pressedIDs.append(candidateID)
        return true
    }

    func setValue(_ text: String, epoch: UInt64, candidateID: String) async -> Bool {
        false
    }

    func focusElement(epoch: UInt64, candidateID: String) async -> Bool {
        false
    }
}

private struct CapturedCGEventRecord: Sendable {
    var type: CGEventType
    var location: CGPoint
    var userData: Int64
    var clickState: Int64
    var keyCode: UInt16
    var flags: CGEventFlags
    var unicodeUTF16: [UniChar]
    var capturedAtTicks: UInt64

    static func from(_ event: CGEvent, capturedAtTicks: UInt64) -> CapturedCGEventRecord {
        var buffer = [UniChar](repeating: 0, count: 64)
        var actualLength = 0
        event.keyboardGetUnicodeString(
            maxStringLength: buffer.count,
            actualStringLength: &actualLength,
            unicodeString: &buffer
        )
        let unicodeSlice = Array(buffer.prefix(max(0, actualLength)))
        let rawKeyCode = event.getIntegerValueField(.keyboardEventKeycode)

        return CapturedCGEventRecord(
            type: event.type,
            location: event.location,
            userData: event.getIntegerValueField(.eventSourceUserData),
            clickState: event.getIntegerValueField(.mouseEventClickState),
            keyCode: UInt16(clamping: max(0, rawKeyCode)),
            flags: event.flags,
            unicodeUTF16: unicodeSlice,
            capturedAtTicks: capturedAtTicks
        )
    }
}

private final class CapturedEventSink: Sendable {
    private struct State: Sendable {
        var records: [CapturedCGEventRecord] = []
        var onEvent: (@Sendable (CapturedCGEventRecord, Int) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let clock: SteppingTestMotorClock

    init(clock: SteppingTestMotorClock) {
        self.clock = clock
    }

    func setHook(_ hook: (@Sendable (CapturedCGEventRecord, Int) -> Void)?) {
        lock.withLock { $0.onEvent = hook }
    }

    private struct HookDispatchSnapshot: Sendable {
        let count: Int
        let onEvent: (@Sendable (CapturedCGEventRecord, Int) -> Void)?
    }

    func record(_ event: CGEvent) {
        let ticks = clock.nowTicks()
        let captured = CapturedCGEventRecord.from(event, capturedAtTicks: ticks)
        let snapshot: HookDispatchSnapshot = lock.withLock { state in
            state.records.append(captured)
            return HookDispatchSnapshot(count: state.records.count, onEvent: state.onEvent)
        }
        snapshot.onEvent?(captured, snapshot.count)
    }

    var records: [CapturedCGEventRecord] {
        lock.withLock { $0.records }
    }

    func clear() {
        lock.withLock { $0.records.removeAll() }
    }
}

// MARK: - ActionExecutorTests

final class ActionExecutorTests: XCTestCase {
    private func makeCandidate(
        id: String = "#e1",
        epoch: UInt64 = 1,
        windowID: UInt32 = 42,
        rect: CGRect = CGRect(x: 200, y: 300, width: 100, height: 40),
        focused: Bool = false
    ) -> CandidateElement {
        CandidateElement(
            id: id,
            snapshotEpoch: epoch,
            pid: 9001,
            bundleID: "app.skydive.fixture",
            windowID: windowID,
            role: "AXButton",
            title: "Step 1",
            enabled: true,
            focused: focused,
            screenRectPt: rect
        )
    }

    func testAXFirstClickAndNonceTaggedCGEventFallbackAcrossAllSpeedProfiles() async {
        let clock = SteppingTestMotorClock()
        let ax = MockAXActionPerformer(clock: clock)
        let sink = CapturedEventSink(clock: clock)
        let nonce = SyntheticEventNonce(rawValue: 0xCAFE_BABE_1234_5678)

        let executor = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: ax,
            clock: clock,
            cgEventSink: { sink.record($0) },
            initialCursorLocationProvider: { CGPoint(x: 10, y: 10) }
        )

        let rect = CGRect(x: 200, y: 300, width: 100, height: 40)
        let candidate = makeCandidate(id: "#e1", epoch: 7, windowID: 42, rect: rect)

        // 1. AX-first press under Deliberate profile (220 ms ease = 15 ticks, 120 ms dwell, 250 ms settle = 590 ms).
        await ax.configure(
            id: "#e1",
            liveState: AXLiveElementState(windowID: 42, isFrontmostLayer: true, screenRectPt: rect),
            pressResult: true,
            queryLatencyMs: 0.0
        )

        let deliberateStart = clock.nowTicks()
        let deliberateOutcome = await executor.execute(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            candidate: candidate,
            snapshotEpoch: 7,
            stepIndex: 1,
            speedProfile: .deliberate,
            abortToken: .never
        )
        let deliberateElapsedMs = MonotonicTime.elapsedMilliseconds(from: deliberateStart, to: clock.nowTicks())

        guard case .executed(let deliberateRecord) = deliberateOutcome else {
            XCTFail("Expected AX press execution, got \(deliberateOutcome)")
            return
        }
        XCTAssertEqual(deliberateRecord.kind, .axPerformPress)
        XCTAssertEqual(deliberateRecord.stepIndex, 1)
        XCTAssertEqual(deliberateElapsedMs, 590.0, accuracy: 1.0)

        let deliberateLog = await executor.drainDispatchLog()
        let easeRecords = deliberateLog.filter { $0.kind == .cgCursorEaseMove }
        XCTAssertEqual(easeRecords.count, 15)
        XCTAssertEqual(deliberateLog.last?.kind, .axPerformPress)
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })
        XCTAssertTrue(sink.records.allSatisfy { $0.type == .mouseMoved })

        // 2. CGEvent click fallback when performPress returns false under Balanced (210 ms) & Fast (52 ms).
        sink.clear()
        await ax.configure(
            id: "#e1",
            liveState: AXLiveElementState(windowID: 42, isFrontmostLayer: true, screenRectPt: rect),
            pressResult: false,
            queryLatencyMs: 0.0
        )

        let balancedStart = clock.nowTicks()
        let balancedOutcome = await executor.execute(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            candidate: candidate,
            snapshotEpoch: 7,
            stepIndex: 2,
            speedProfile: .balanced,
            abortToken: .never
        )
        let balancedElapsedMs = MonotonicTime.elapsedMilliseconds(from: balancedStart, to: clock.nowTicks())

        guard case .executed(let balancedRecord) = balancedOutcome else {
            XCTFail("Expected CGEvent fallback execution, got \(balancedOutcome)")
            return
        }
        XCTAssertEqual(balancedRecord.kind, .cgMouseClick)
        XCTAssertEqual(balancedElapsedMs, 210.0, accuracy: 1.0)

        let balancedEvents = sink.records
        XCTAssertEqual(balancedEvents.filter { $0.type == .mouseMoved }.count, 6)
        XCTAssertEqual(balancedEvents.filter { $0.type == .leftMouseDown }.count, 1)
        XCTAssertEqual(balancedEvents.filter { $0.type == .leftMouseUp }.count, 1)
        XCTAssertEqual(balancedEvents.last?.location, CGPoint(x: 250, y: 320))
        XCTAssertTrue(balancedEvents.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })
        _ = await executor.drainDispatchLog()

        sink.clear()
        let fastStart = clock.nowTicks()
        let fastOutcome = await executor.execute(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            candidate: candidate,
            snapshotEpoch: 7,
            stepIndex: 3,
            speedProfile: .fast,
            abortToken: .never
        )
        let fastElapsedMs = MonotonicTime.elapsedMilliseconds(from: fastStart, to: clock.nowTicks())
        guard case .executed(let fastRecord) = fastOutcome else {
            XCTFail("Expected Fast profile click execution, got \(fastOutcome)")
            return
        }
        XCTAssertEqual(fastRecord.kind, .cgMouseClick)
        XCTAssertEqual(fastElapsedMs, 52.0, accuracy: 1.0)
        XCTAssertEqual(sink.records.filter { $0.type == .mouseMoved }.count, 1)
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })
    }

    func testPreFireEpochZOrder8PointDriftAnd5msDeadlineGuards() async {
        let clock = SteppingTestMotorClock()
        let ax = MockAXActionPerformer(clock: clock)
        let sink = CapturedEventSink(clock: clock)
        let executor = ActionExecutor(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x0102_0304_0506_0708),
            axPerformer: ax,
            clock: clock,
            cgEventSink: { sink.record($0) }
        )

        let baseRect = CGRect(x: 100, y: 200, width: 80, height: 30)
        let candidate = makeCandidate(id: "#e2", epoch: 10, windowID: 77, rect: baseRect)
        let clickAction = ActionSpec(target: .candidateID("#e2"), kind: .click)

        // 1. Stale candidate epoch != snapshotEpoch drops immediately with 0 events.
        let staleEpochOutcome = await executor.execute(
            action: clickAction,
            candidate: candidate,
            snapshotEpoch: 11,
            stepIndex: 1,
            speedProfile: .balanced,
            abortToken: .never
        )
        XCTAssertEqual(staleEpochOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)

        // 2. Occluded window (isFrontmostLayer == false) drops with 0 events.
        await ax.configure(
            id: "#e2",
            liveState: AXLiveElementState(windowID: 77, isFrontmostLayer: false, screenRectPt: baseRect),
            pressResult: false
        )
        let occludedOutcome = await executor.execute(
            action: clickAction,
            candidate: candidate,
            snapshotEpoch: 10,
            stepIndex: 1,
            speedProfile: .balanced,
            abortToken: .never
        )
        XCTAssertEqual(occludedOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)

        // 3. Rect drift > 8 pt (8.5 pt) drops with 0 events.
        let drifted85Rect = baseRect.offsetBy(dx: 8.5, dy: 0)
        await ax.configure(
            id: "#e2",
            liveState: AXLiveElementState(windowID: 77, isFrontmostLayer: true, screenRectPt: drifted85Rect),
            pressResult: false
        )
        let driftedOutcome = await executor.execute(
            action: clickAction,
            candidate: candidate,
            snapshotEpoch: 10,
            stepIndex: 1,
            speedProfile: .balanced,
            abortToken: .never
        )
        XCTAssertEqual(driftedOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)

        // 4. Pre-fire AX check exceeding < 5 ms budget (5.5 ms) drops fail-closed with 0 events.
        await ax.configure(
            id: "#e2",
            liveState: AXLiveElementState(windowID: 77, isFrontmostLayer: true, screenRectPt: baseRect),
            pressResult: false,
            queryLatencyMs: 5.5
        )
        let slowGuardOutcome = await executor.execute(
            action: clickAction,
            candidate: candidate,
            snapshotEpoch: 10,
            stepIndex: 1,
            speedProfile: .balanced,
            abortToken: .never
        )
        XCTAssertEqual(slowGuardOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)

        // 5. Exact 8.0 pt drift within < 5 ms (1.0 ms) passes and clicks at updated live center.
        let valid80Rect = baseRect.offsetBy(dx: 8.0, dy: 0)
        await ax.configure(
            id: "#e2",
            liveState: AXLiveElementState(windowID: 77, isFrontmostLayer: true, screenRectPt: valid80Rect),
            pressResult: false,
            queryLatencyMs: 1.0
        )
        let validOutcome = await executor.execute(
            action: clickAction,
            candidate: candidate,
            snapshotEpoch: 10,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed(let record) = validOutcome {
            XCTAssertEqual(record.kind, .cgMouseClick)
            XCTAssertEqual(sink.records.last?.location, CGPoint(x: valid80Rect.midX, y: valid80Rect.midY))
        } else {
            XCTFail("Expected 8.0 pt drift within < 5 ms guard to succeed, got \(validOutcome)")
        }
    }

    func testChunkedUnicodeTypingPreservesJapaneseAndEmojiSurrogatePairs() async {
        let clock = SteppingTestMotorClock()
        let sink = CapturedEventSink(clock: clock)
        let nonce = SyntheticEventNonce(rawValue: 0xDEAD_BEEF_F00D_CAFE)

        let executor = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: nil,
            clock: clock,
            maxUnicodeChunkUTF16Count: 12,
            cgEventSink: { sink.record($0) }
        )

        let complexText = "編集中ドラフト🚀👨‍👩‍👧‍👦日本語テキスト長文チャンク送信検証12345"
        let outcome = await executor.execute(
            action: ActionSpec(
                target: nil,
                kind: .typeText,
                parameters: ActionParameters(text: complexText)
            ),
            candidate: nil,
            snapshotEpoch: 1,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )

        guard case .executed(let finalRecord) = outcome else {
            XCTFail("Expected chunked Unicode typing to execute, got \(outcome)")
            return
        }
        XCTAssertEqual(finalRecord.kind, .cgKeyUnicode)

        let keyDownEvents = sink.records.filter { $0.type == .keyDown }
        let keyUpEvents = sink.records.filter { $0.type == .keyUp }
        XCTAssertGreaterThan(keyDownEvents.count, 2)
        XCTAssertEqual(keyDownEvents.count, keyUpEvents.count)
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })

        var reconstructedUTF16: [UniChar] = []
        for event in keyDownEvents {
            XCTAssertLessThanOrEqual(event.unicodeUTF16.count, 12)
            XCTAssertFalse(event.unicodeUTF16.isEmpty)
            // Ensure no lone trailing high surrogate or leading low surrogate at chunk boundaries.
            if let lastUnit = event.unicodeUTF16.last {
                XCTAssertFalse((0xD800...0xDBFF).contains(lastUnit), "Chunk split a UTF-16 high surrogate")
            }
            if let firstUnit = event.unicodeUTF16.first {
                XCTAssertFalse((0xDC00...0xDFFF).contains(firstUnit), "Chunk began with an orphaned low surrogate")
            }
            reconstructedUTF16.append(contentsOf: event.unicodeUTF16)
        }

        let reconstructedString = String(decoding: reconstructedUTF16, as: UTF16.self)
        XCTAssertEqual(reconstructedString, complexText)

        let log = await executor.drainDispatchLog()
        XCTAssertEqual(log.filter { $0.kind == .cgKeyUnicode }.count, keyDownEvents.count)
    }

    func testPerTickAbortCheckStopsImmediatelyMidCursorEaseAndMidUnicodeChunks() async {
        let clock = SteppingTestMotorClock()
        let sink = CapturedEventSink(clock: clock)
        let nonce = SyntheticEventNonce(rawValue: 0x4242_4242_4242_4242)
        let abortController = AbortController(
            syntheticEventNonce: nonce,
            eventTapBackend: nil,
            fallbackMonitorBackend: nil,
            clock: { clock.nowTicks() },
            cursorLocationProvider: { .zero }
        )

        let executor = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: nil,
            motorFreezeGate: abortController.motorFreezeGate,
            clock: clock,
            maxUnicodeChunkUTF16Count: 8,
            cgEventSink: { sink.record($0) },
            initialCursorLocationProvider: { CGPoint(x: 0, y: 0) }
        )

        // 1. Abort immediately when ease tick #2 is posted during Balanced 6-tick ease.
        let token1 = abortController.issueToken(isSessionActing: true)
        let triggerTicksBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        sink.setHook { _, eventCount in
            if eventCount == 2 {
                let abortEvent = abortController.triggerExplicitStop(branch: .escDoublePress)
                triggerTicksBox.withLock { $0 = abortEvent.triggerAtContinuousTicks }
            }
        }

        let candidate = makeCandidate(id: "#e5", epoch: 1, rect: CGRect(x: 300, y: 300, width: 60, height: 30))
        let midEaseOutcome = await executor.execute(
            action: ActionSpec(target: .candidateID("#e5"), kind: .click),
            candidate: candidate,
            snapshotEpoch: 1,
            stepIndex: 1,
            speedProfile: .balanced,
            abortToken: token1
        )

        XCTAssertEqual(midEaseOutcome, .aborted(.escDoublePress))
        XCTAssertEqual(sink.records.count, 2, "Ticks 3..6 and click must not emit after abort on tick 2")
        XCTAssertTrue(sink.records.allSatisfy { $0.type == .mouseMoved })

        let tTrigger = triggerTicksBox.withLock { $0 } ?? 0
        let log1 = await executor.drainDispatchLog()
        XCTAssertEqual(log1.count, 2)
        XCTAssertEqual(log1.filter { $0.emittedAtContinuousTicks > tTrigger }.count, 0)

        // 2. Abort after Unicode chunk #1 prevents chunks #2..N from emitting.
        sink.clear()
        let token2 = abortController.issueToken(isSessionActing: true)
        sink.setHook { record, _ in
            if record.type == .keyUp {
                _ = abortController.triggerExplicitStop(branch: .ownSurfaceHUDStop)
            }
        }

        let midUnicodeOutcome = await executor.execute(
            action: ActionSpec(
                target: nil,
                kind: .typeText,
                parameters: ActionParameters(text: "12345678ABCDEFGHabcdefgh")
            ),
            candidate: nil,
            snapshotEpoch: 1,
            stepIndex: 2,
            speedProfile: .fast,
            abortToken: token2
        )
        XCTAssertEqual(midUnicodeOutcome, .aborted(.ownSurfaceHUDStop))
        XCTAssertEqual(sink.records.filter { $0.type == .keyDown }.count, 1)
    }

    func testComposerMotorHoldFreezesQueueWithoutTakeoverAndResumesCleanly() async {
        let clock = SteppingTestMotorClock()
        let sink = CapturedEventSink(clock: clock)
        let executor = ActionExecutor(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x7777_8888_9999_AAAA),
            axPerformer: nil,
            clock: clock,
            cgEventSink: { sink.record($0) }
        )

        await executor.setComposerMotorHold(true)
        let heldFlag = await executor.isComposerMotorHeld
        XCTAssertTrue(heldFlag)

        let candidate = makeCandidate(id: "#e9", epoch: 1)
        let clickTask = Task {
            await executor.execute(
                action: ActionSpec(target: .candidateID("#e9"), kind: .click),
                candidate: candidate,
                snapshotEpoch: 1,
                stepIndex: 1,
                speedProfile: .fast,
                abortToken: .never
            )
        }

        await Task.yield()
        await Task.yield()
        XCTAssertTrue(sink.records.isEmpty, "Zero synthetic events may emit while composer motor hold is active")

        await executor.setComposerMotorHold(false)
        let resumedOutcome = await clickTask.value
        if case .executed(let record) = resumedOutcome {
            XCTAssertEqual(record.kind, .cgMouseClick)
        } else {
            XCTFail("Expected held click to execute cleanly once composer hold released, got \(resumedOutcome)")
        }
    }

    func testScriptedOpenLoopPlanT4aT4bT4cZeroPostTriggerMotorLeaks() async {
        let targets: [CGPoint] = (1...6).map { index in
            CGPoint(x: 100 + CGFloat(index) * 60, y: 500)
        }
        let hudRect = CGRect(x: 460, y: 20, width: 520, height: 140)

        // --- T4a: Physical drag at t_step2_click + 40 ms -> triggerStepIndex == 2, 0 post-trigger dispatches ---
        do {
            let clock = SteppingTestMotorClock()
            let sink = CapturedEventSink(clock: clock)
            let nonce = SyntheticEventNonce(rawValue: 0xA1A1_A1A1_A1A1_A1A1)
            let abortController = AbortController(
                syntheticEventNonce: nonce,
                ownSurfaceSnapshot: OwnSurfaceSnapshot(hudRectQuartzPt: hudRect),
                clock: { clock.nowTicks() },
                cursorLocationProvider: { targets[1] }
            )
            let executor = ActionExecutor(
                syntheticEventNonce: nonce,
                motorFreezeGate: abortController.motorFreezeGate,
                clock: clock,
                cgEventSink: { sink.record($0) }
            )

            abortController.setActingState(true)
            let token = abortController.issueToken(isSessionActing: true)
            let step2ClickTicksBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
            let triggerEventBox = OSAllocatedUnfairLock<AbortEvent?>(initialState: nil)

            clock.addSleepHook { currentTicks in
                guard triggerEventBox.withLock({ $0 }) == nil,
                      let step2Ticks = step2ClickTicksBox.withLock({ $0 }) else {
                    return
                }
                if MonotonicTime.elapsedMilliseconds(from: step2Ticks, to: currentTicks) >= 40.0 {
                    let triggerTicks = step2Ticks + MonotonicTime.nanosecondsToTicks(40_000_000)
                    let event = abortController.processObservedEvent(
                        ObservedHIDEvent(
                            kind: .pointerDragged(quartzPointPt: CGPoint(x: 260, y: 500), buttonNumber: 0),
                            observedAtContinuousTicks: triggerTicks
                        )
                    )
                    triggerEventBox.withLock { $0 = event }
                }
            }

            let emittedSteps = await executor.runScriptedOpenLoopPlan(
                targetsQuartzPt: targets,
                candidates: [],
                snapshotEpoch: 1,
                speedProfile: .balanced,
                abortToken: token
            ) { record in
                if record.stepIndex == 2 {
                    step2ClickTicksBox.withLock { $0 = record.emittedAtContinuousTicks }
                }
            }

            let abortEvent = triggerEventBox.withLock { $0 }
            XCTAssertNotNil(abortEvent)
            XCTAssertEqual(abortEvent?.branch, .nonSkydiveTakeover)
            XCTAssertEqual(emittedSteps.map(\.stepIndex), [1, 2])

            let allDispatches = await executor.drainDispatchLog()
            let tTrigger = abortEvent?.triggerAtContinuousTicks ?? 0
            XCTAssertEqual(allDispatches.filter { $0.emittedAtContinuousTicks > tTrigger }.count, 0)
            XCTAssertEqual(sink.records.filter { $0.capturedAtTicks > tTrigger }.count, 0)
        }

        // --- T4b: Converging HUD move at +30 ms freezes Step 3; HUD Stop at +80 ms stops cleanly ---
        do {
            let clock = SteppingTestMotorClock()
            let sink = CapturedEventSink(clock: clock)
            let nonce = SyntheticEventNonce(rawValue: 0xB2B2_B2B2_B2B2_B2B2)
            let abortController = AbortController(
                syntheticEventNonce: nonce,
                ownSurfaceSnapshot: OwnSurfaceSnapshot(hudRectQuartzPt: hudRect),
                clock: { clock.nowTicks() },
                cursorLocationProvider: { CGPoint(x: 500, y: 500) }
            )
            let executor = ActionExecutor(
                syntheticEventNonce: nonce,
                motorFreezeGate: abortController.motorFreezeGate,
                clock: clock,
                cgEventSink: { sink.record($0) }
            )

            abortController.setActingState(true)
            let token = abortController.issueToken(isSessionActing: true)
            let step2ClickTicksBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
            let freezeDecisionWasNilBox = OSAllocatedUnfairLock(initialState: false)
            let freezeActivatedBox = OSAllocatedUnfairLock(initialState: false)
            let stopEventBox = OSAllocatedUnfairLock<AbortEvent?>(initialState: nil)

            clock.addSleepHook { currentTicks in
                guard stopEventBox.withLock({ $0 }) == nil,
                      let step2Ticks = step2ClickTicksBox.withLock({ $0 }) else {
                    return
                }
                if MonotonicTime.elapsedMilliseconds(from: step2Ticks, to: currentTicks) >= 30.0 {
                    let tFreeze = step2Ticks + MonotonicTime.nanosecondsToTicks(30_000_000)
                    // >= 24 pt converging move toward HUD freezes motor before Step 3 starts at +80 ms.
                    let freezeDecision = abortController.processObservedEvent(
                        ObservedHIDEvent(
                            kind: .pointerMoved(quartzPointPt: CGPoint(x: 500, y: 460)),
                            observedAtContinuousTicks: tFreeze
                        )
                    )
                    freezeDecisionWasNilBox.withLock { $0 = (freezeDecision == nil) }
                    freezeActivatedBox.withLock { $0 = abortController.isMotorFrozenByConvergence }

                    // Arrive inside HUD and click Stop.
                    let tEnterHUD = step2Ticks + MonotonicTime.nanosecondsToTicks(75_000_000)
                    _ = abortController.processObservedEvent(
                        ObservedHIDEvent(
                            kind: .pointerMoved(quartzPointPt: CGPoint(x: 940, y: 80)),
                            observedAtContinuousTicks: tEnterHUD
                        )
                    )
                    _ = abortController.processObservedEvent(
                        ObservedHIDEvent(
                            kind: .pointerButtonDown(quartzPointPt: CGPoint(x: 940, y: 80), buttonNumber: 0),
                            observedAtContinuousTicks: currentTicks
                        )
                    )
                    let stopEvent = abortController.triggerExplicitStop(branch: .ownSurfaceHUDStop)
                    stopEventBox.withLock { $0 = stopEvent }
                }
            }

            let emittedSteps = await executor.runScriptedOpenLoopPlan(
                targetsQuartzPt: targets,
                candidates: [],
                snapshotEpoch: 1,
                speedProfile: .balanced,
                abortToken: token
            ) { record in
                if record.stepIndex == 2 {
                    step2ClickTicksBox.withLock { $0 = record.emittedAtContinuousTicks }
                }
            }

            XCTAssertTrue(freezeDecisionWasNilBox.withLock { $0 })
            XCTAssertTrue(freezeActivatedBox.withLock { $0 })
            let stopEvent = stopEventBox.withLock { $0 }
            XCTAssertEqual(stopEvent?.branch, .ownSurfaceHUDStop)
            XCTAssertEqual(emittedSteps.map(\.stepIndex), [1, 2])

            let allDispatches = await executor.drainDispatchLog()
            XCTAssertTrue(allDispatches.allSatisfy { $0.stepIndex <= 2 })
            let tTrigger = stopEvent?.triggerAtContinuousTicks ?? 0
            XCTAssertEqual(allDispatches.filter { $0.emittedAtContinuousTicks > tTrigger }.count, 0)
        }

        // --- T4c: Esc #1 at +30 ms keeps plan running (>= 3 steps), Esc #2 at +430 ms stops with 0 leaks ---
        do {
            let clock = SteppingTestMotorClock()
            let sink = CapturedEventSink(clock: clock)
            let nonce = SyntheticEventNonce(rawValue: 0xC3C3_C3C3_C3C3_C3C3)
            let abortController = AbortController(
                syntheticEventNonce: nonce,
                ownSurfaceSnapshot: OwnSurfaceSnapshot(hudRectQuartzPt: hudRect),
                clock: { clock.nowTicks() },
                cursorLocationProvider: { CGPoint(x: 500, y: 500) }
            )
            let executor = ActionExecutor(
                syntheticEventNonce: nonce,
                motorFreezeGate: abortController.motorFreezeGate,
                clock: clock,
                cgEventSink: { sink.record($0) }
            )

            abortController.setActingState(true)
            let token = abortController.issueToken(isSessionActing: true)
            let step2ClickTicksBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
            let esc1SentBox = OSAllocatedUnfairLock(initialState: false)
            let esc1OutcomeWasNilBox = OSAllocatedUnfairLock(initialState: false)
            let esc2EventBox = OSAllocatedUnfairLock<AbortEvent?>(initialState: nil)

            clock.addSleepHook { currentTicks in
                guard esc2EventBox.withLock({ $0 }) == nil,
                      let step2Ticks = step2ClickTicksBox.withLock({ $0 }) else {
                    return
                }
                let elapsedMs = MonotonicTime.elapsedMilliseconds(from: step2Ticks, to: currentTicks)
                if elapsedMs >= 30.0 && !esc1SentBox.withLock({ $0 }) {
                    esc1SentBox.withLock { $0 = true }
                    let tEsc1 = step2Ticks + MonotonicTime.nanosecondsToTicks(30_000_000)
                    let outcome = abortController.processObservedEvent(
                        ObservedHIDEvent(
                            kind: .keyDown(keyCode: EscDoublePressDetector.escapeKeyCode, isAutorepeat: false),
                            observedAtContinuousTicks: tEsc1
                        )
                    )
                    esc1OutcomeWasNilBox.withLock { $0 = (outcome == nil) }
                }
                if elapsedMs >= 430.0 {
                    let tEsc2 = step2Ticks + MonotonicTime.nanosecondsToTicks(430_000_000)
                    let outcome = abortController.processObservedEvent(
                        ObservedHIDEvent(
                            kind: .keyDown(keyCode: EscDoublePressDetector.escapeKeyCode, isAutorepeat: false),
                            observedAtContinuousTicks: tEsc2
                        )
                    )
                    esc2EventBox.withLock { $0 = outcome }
                }
            }

            let emittedSteps = await executor.runScriptedOpenLoopPlan(
                targetsQuartzPt: targets,
                candidates: [],
                snapshotEpoch: 1,
                speedProfile: .balanced,
                abortToken: token
            ) { record in
                if record.stepIndex == 2 {
                    step2ClickTicksBox.withLock { $0 = record.emittedAtContinuousTicks }
                }
            }

            XCTAssertTrue(esc1OutcomeWasNilBox.withLock { $0 })
            let esc2Event = esc2EventBox.withLock { $0 }
            XCTAssertEqual(esc2Event?.branch, .escDoublePress)
            XCTAssertGreaterThanOrEqual(emittedSteps.count, 3)
            XCTAssertLessThan(emittedSteps.count, 6)

            let allDispatches = await executor.drainDispatchLog()
            let tTrigger = esc2Event?.triggerAtContinuousTicks ?? 0
            XCTAssertEqual(allDispatches.filter { $0.emittedAtContinuousTicks > tTrigger }.count, 0)
            XCTAssertEqual(sink.records.filter { $0.capturedAtTicks > tTrigger }.count, 0)
        }
    }

    func testConvergenceFreezeSuspendsExecutorUntilHUDStopWithZeroEvents() async {
        let clock = SteppingTestMotorClock()
        let sink = CapturedEventSink(clock: clock)
        let nonce = SyntheticEventNonce(rawValue: 0xD4D4_D4D4_D4D4_D4D4)
        let hudRect = CGRect(x: 460, y: 20, width: 520, height: 140)
        let abortController = AbortController(
            syntheticEventNonce: nonce,
            ownSurfaceSnapshot: OwnSurfaceSnapshot(hudRectQuartzPt: hudRect),
            clock: { clock.nowTicks() },
            cursorLocationProvider: { CGPoint(x: 500, y: 500) }
        )
        // Verify automatic nonce-based MotorFreezeRegistry wiring (motorFreezeGate omitted).
        let executor = ActionExecutor(
            syntheticEventNonce: nonce,
            clock: clock,
            cgEventSink: { sink.record($0) }
        )

        abortController.setActingState(true)
        let token = abortController.issueToken(isSessionActing: true)

        // Converging >= 24 pt move freezes motor gate via shared session nonce.
        let freezeResult = abortController.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerMoved(quartzPointPt: CGPoint(x: 500, y: 460)),
                observedAtContinuousTicks: clock.nowTicks()
            )
        )
        XCTAssertNil(freezeResult)
        XCTAssertTrue(abortController.isMotorFrozenByConvergence)

        let candidate = makeCandidate(id: "#e10", epoch: 1)
        let suspendedTask = Task {
            await executor.execute(
                action: ActionSpec(target: .candidateID("#e10"), kind: .click),
                candidate: candidate,
                snapshotEpoch: 1,
                stepIndex: 3,
                speedProfile: .fast,
                abortToken: token
            )
        }

        await Task.yield()
        await Task.yield()
        XCTAssertTrue(sink.records.isEmpty)

        _ = abortController.triggerExplicitStop(branch: .ownSurfaceHUDStop)
        let outcome = await suspendedTask.value
        XCTAssertEqual(outcome, .aborted(.ownSurfaceHUDStop))
        XCTAssertTrue(sink.records.isEmpty)
        let log = await executor.drainDispatchLog()
        XCTAssertTrue(log.isEmpty)
    }

    func testSetValueDoubleClickRightClickScrollDragShortcutAndActivateApp() async {
        let clock = SteppingTestMotorClock()
        let ax = MockAXActionPerformer(clock: clock)
        let sink = CapturedEventSink(clock: clock)
        let nonce = SyntheticEventNonce(rawValue: 0xE5E5_E5E5_E5E5_E5E5)
        let activatedBundles = OSAllocatedUnfairLock<[String]>(initialState: [])

        let executor = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: ax,
            clock: clock,
            cgEventSink: { sink.record($0) },
            appActivator: { bundleID in
                activatedBundles.withLock { $0.append(bundleID) }
                return true
            }
        )

        let rect = CGRect(x: 300, y: 400, width: 120, height: 36)
        let candidate = makeCandidate(id: "#e3", epoch: 5, windowID: 88, rect: rect, focused: true)
        await ax.configure(
            id: "#e3",
            liveState: AXLiveElementState(windowID: 88, isFrontmostLayer: true, screenRectPt: rect),
            pressResult: true,
            setValueResult: true,
            focusResult: true,
            queryLatencyMs: 0.1
        )

        // 1. AX setValue
        let setValOutcome = await executor.execute(
            action: ActionSpec(
                target: .candidateID("#e3"),
                kind: .setValue,
                parameters: ActionParameters(text: "更新値")
            ),
            candidate: candidate,
            snapshotEpoch: 5,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )
        XCTAssertEqual(
            setValOutcome,
            .executed(MotorDispatchRecord(stepIndex: 1, kind: .axSetValue, emittedAtContinuousTicks: {
                if case .executed(let r) = setValOutcome { return r.emittedAtContinuousTicks }
                return 0
            }()))
        )

        // 2. doubleClick & rightClick
        let dblOutcome = await executor.execute(
            action: ActionSpec(target: .candidateID("#e3"), kind: .doubleClick),
            candidate: candidate,
            snapshotEpoch: 5,
            stepIndex: 2,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed(let r) = dblOutcome {
            XCTAssertEqual(r.kind, .cgMouseDoubleClick)
        } else {
            XCTFail("Expected doubleClick execution, got \(dblOutcome)")
        }

        let rightOutcome = await executor.execute(
            action: ActionSpec(target: .candidateID("#e3"), kind: .rightClick),
            candidate: candidate,
            snapshotEpoch: 5,
            stepIndex: 3,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed(let r) = rightOutcome {
            XCTAssertEqual(r.kind, .cgMouseRightClick)
        } else {
            XCTFail("Expected rightClick execution, got \(rightOutcome)")
        }

        // 3. scroll, drag, shortcut, activateApp
        let scrollOutcome = await executor.execute(
            action: ActionSpec(
                target: nil,
                kind: .scroll,
                parameters: ActionParameters(scrollDeltaXPt: 0, scrollDeltaYPt: -120)
            ),
            candidate: nil,
            snapshotEpoch: 5,
            stepIndex: 4,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed(let r) = scrollOutcome {
            XCTAssertEqual(r.kind, .cgScroll)
        } else {
            XCTFail("Expected scroll execution, got \(scrollOutcome)")
        }

        let dragOutcome = await executor.execute(
            action: ActionSpec(
                target: .candidateID("#e3"),
                kind: .drag,
                parameters: ActionParameters(dragToNormalizedX: 520, dragToNormalizedY: 440)
            ),
            candidate: candidate,
            snapshotEpoch: 5,
            stepIndex: 5,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed(let r) = dragOutcome {
            XCTAssertEqual(r.kind, .cgMouseDrag)
        } else {
            XCTFail("Expected drag execution, got \(dragOutcome)")
        }

        let shortcutOutcome = await executor.execute(
            action: ActionSpec(
                target: nil,
                kind: .shortcut,
                parameters: ActionParameters(keyCombo: "⌘⇧D")
            ),
            candidate: nil,
            snapshotEpoch: 5,
            stepIndex: 6,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed(let r) = shortcutOutcome {
            XCTAssertEqual(r.kind, .cgKeyShortcut)
        } else {
            XCTFail("Expected shortcut execution, got \(shortcutOutcome)")
        }

        let activateOutcome = await executor.execute(
            action: ActionSpec(
                target: nil,
                kind: .activateApp,
                parameters: ActionParameters(bundleIdentifier: "com.apple.Notes")
            ),
            candidate: nil,
            snapshotEpoch: 5,
            stepIndex: 7,
            speedProfile: .fast,
            abortToken: .never
        )
        if case .executed(let r) = activateOutcome {
            XCTAssertEqual(r.kind, .activateApp)
        } else {
            XCTFail("Expected activateApp execution, got \(activateOutcome)")
        }
        XCTAssertEqual(activatedBundles.withLock { $0 }, ["com.apple.Notes"])
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })
    }

    func testLiveMotorClockPreFireGuardCompletesUnder5msWithoutSleeperDrainAndCutsOffHungAXPromptly() async {
        let targetRect = CGRect(x: 120, y: 380, width: 156, height: 48)
        let candidateE3 = makeCandidate(id: "#e3", epoch: 1, windowID: 501, rect: targetRect)
        let liveState = AXLiveElementState(windowID: 501, isFrontmostLayer: true, screenRectPt: targetRect)
        let realAX = RealClockAXPerformerStub(stateToReturn: liveState)
        let emittedEvents = OSAllocatedUnfairLock<Int>(initialState: 0)

        let executor = ActionExecutor(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x1357_2468_ACE0_BDF1),
            axPerformer: realAX,
            clock: LiveMotorClock(),
            cgEventSink: { _ in
                emittedEvents.withLock { $0 += 1 }
            },
            initialCursorLocationProvider: { CGPoint(x: 100, y: 100) }
        )
        await executor.prewarmEventSource()

        // 1. Healthy actor-backed liveElementState passes the real < 5 ms LiveMotorClock deadline and clicks #e3.
        let okOutcome = await executor.execute(
            action: ActionSpec(target: .candidateID("#e3"), kind: .click),
            candidate: candidateE3,
            snapshotEpoch: 1,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let okRecord) = okOutcome else {
            XCTFail("Expected real LiveMotorClock < 5 ms pre-fire guard to pass for #e3, got \(okOutcome)")
            return
        }
        XCTAssertEqual(okRecord.kind, .axPerformPress)
        let pressed = await realAX.pressedIDs
        XCTAssertEqual(pressed, ["#e3"])

        // 2. Hung AX query (80 ms > 5 ms deadline) cuts off promptly via StrictDeadlineRaceGate without waiting 80 ms.
        emittedEvents.withLock { $0 = 0 }
        await realAX.setHang(milliseconds: 80)
        let hangStartTicks = MonotonicTime.nowTicks()
        let hungOutcome = await executor.execute(
            action: ActionSpec(target: .candidateID("#e3"), kind: .click),
            candidate: candidateE3,
            snapshotEpoch: 1,
            stepIndex: 2,
            speedProfile: .fast,
            abortToken: .never
        )
        let hangElapsedMs = MonotonicTime.elapsedMilliseconds(from: hangStartTicks, to: MonotonicTime.nowTicks())
        XCTAssertEqual(hungOutcome, .droppedStaleEpochOrDrift)
        XCTAssertEqual(emittedEvents.withLock { $0 }, 0)
        XCTAssertLessThan(hangElapsedMs, 45.0, "StrictDeadlineRaceGate must cut off at 5 ms without waiting 80 ms for hung task drain")
    }

    func testEmitPrimaryClickRecordsEmittedTicksAtPerformPressDispatchBeforeAnimationCompletes() async throws {
        let clock = SteppingTestMotorClock(initialTicks: 5_000_000)
        let ax = MockAXActionPerformer(clock: clock)
        let sink = CapturedEventSink(clock: clock)
        let executor = ActionExecutor(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x2468_ACE0_1357_9BDF),
            axPerformer: ax,
            clock: clock,
            cgEventSink: { sink.record($0) },
            initialCursorLocationProvider: { CGPoint(x: 40, y: 40) }
        )

        let rect = CGRect(x: 180, y: 260, width: 120, height: 36)
        let candidate = makeCandidate(id: "#e1", epoch: 3, windowID: 42, rect: rect)
        await ax.configure(
            id: "#e1",
            liveState: AXLiveElementState(windowID: 42, isFrontmostLayer: true, screenRectPt: rect),
            pressResult: true,
            queryLatencyMs: 0.4
        )
        // Simulate AppKit NSButton highlight animation advancing the clock by 145 ms inside performPress.
        await ax.setPressAnimationLatencyMs(145.0)

        let outcome = await executor.execute(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            candidate: candidate,
            snapshotEpoch: 3,
            stepIndex: 1,
            speedProfile: .fast,
            abortToken: .never
        )

        guard case .executed(let record) = outcome else {
            XCTFail("Expected .executed(.axPerformPress), got \(outcome)")
            return
        }

        let recordedDispatchTicks = await ax.pressDispatchTicks
        let recordedCompletionTicks = await ax.pressCompletionTicks
        let dispatchTicks = try XCTUnwrap(recordedDispatchTicks.first)
        let completionTicks = try XCTUnwrap(recordedCompletionTicks.first)
        let postSettleTicks = clock.nowTicks()

        XCTAssertEqual(record.kind, .axPerformPress)
        XCTAssertEqual(
            record.emittedAtContinuousTicks,
            dispatchTicks,
            "emittedAtContinuousTicks must reflect performPress dispatch entry rather than post-animation completion"
        )
        XCTAssertLessThan(record.emittedAtContinuousTicks, completionTicks)
        XCTAssertLessThan(completionTicks, postSettleTicks)
        XCTAssertEqual(
            MonotonicTime.elapsedMilliseconds(from: record.emittedAtContinuousTicks, to: completionTicks),
            145.0,
            accuracy: 0.5
        )

        let drained = await executor.drainDispatchLog()
        let loggedPress = try XCTUnwrap(drained.last { $0.kind == .axPerformPress })
        XCTAssertEqual(loggedPress.emittedAtContinuousTicks, dispatchTicks)
    }
}
