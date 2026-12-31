import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveMotor
import XCTest
import os

// MARK: - Deterministic Simulated Motor Clock & Window-Aware AX Mock

private final class SimulatedROIMotorClock: MotorClock, Sendable {
    private struct State: Sendable {
        var currentTicks: UInt64
        var sleepHooks: [@Sendable (UInt64) -> Void] = []
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(initialTicks: UInt64 = 2_000_000) {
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
            state.currentTicks &+= deltaTicks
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
        let startTicks = nowTicks()
        let deadlineTicks = startTicks &+ MonotonicTime.nanosecondsToTicks(nanoseconds)
        let result = await operation()
        let endTicks = nowTicks()
        guard !abortToken.isAborted,
              MonotonicTime.elapsedNanoseconds(from: startTicks, to: endTicks) < nanoseconds else {
            lock.withLock { state in
                if state.currentTicks > deadlineTicks {
                    state.currentTicks = deadlineTicks
                }
            }
            return nil
        }
        return result
    }
}

private actor WindowAwareMockAXPerformer: AXActionPerforming {
    struct WindowKey: Hashable, Sendable {
        let windowID: UInt32
        let ownerPID: Int32
    }

    private let clock: SimulatedROIMotorClock
    private var elementStates: [String: AXLiveElementState] = [:]
    private var windowStates: [WindowKey: AXLiveWindowState] = [:]
    private var elementQueryLatencyMs: Double = 0.2
    private var windowQueryLatencyMs: Double = 0.2
    private var pressResults: [String: Bool] = [:]

    private(set) var liveElementQueries: [(epoch: UInt64, candidateID: String)] = []
    private(set) var liveWindowQueries: [(windowID: UInt32, ownerPID: Int32)] = []
    private(set) var performPressCalls: [(epoch: UInt64, candidateID: String)] = []
    private(set) var setValueCalls: [(text: String, epoch: UInt64, candidateID: String)] = []
    private(set) var focusElementCalls: [(epoch: UInt64, candidateID: String)] = []

    init(clock: SimulatedROIMotorClock) {
        self.clock = clock
    }

    func configureWindow(
        windowID: UInt32,
        ownerPID: Int32,
        liveState: AXLiveWindowState?,
        queryLatencyMs: Double = 0.2
    ) {
        let key = WindowKey(windowID: windowID, ownerPID: ownerPID)
        if let liveState {
            windowStates[key] = liveState
        } else {
            windowStates.removeValue(forKey: key)
        }
        self.windowQueryLatencyMs = queryLatencyMs
    }

    func configureElement(
        candidateID: String,
        liveState: AXLiveElementState?,
        pressResult: Bool = true,
        queryLatencyMs: Double = 0.2
    ) {
        if let liveState {
            elementStates[candidateID] = liveState
        } else {
            elementStates.removeValue(forKey: candidateID)
        }
        pressResults[candidateID] = pressResult
        self.elementQueryLatencyMs = queryLatencyMs
    }

    func resetCounters() {
        liveElementQueries.removeAll()
        liveWindowQueries.removeAll()
        performPressCalls.removeAll()
        setValueCalls.removeAll()
        focusElementCalls.removeAll()
    }

    func liveElementState(epoch: UInt64, candidateID: String) async -> AXLiveElementState? {
        liveElementQueries.append((epoch, candidateID))
        _ = clock.advance(milliseconds: elementQueryLatencyMs)
        return elementStates[candidateID]
    }

    func liveWindowState(windowID: UInt32, ownerPID: Int32) async -> AXLiveWindowState? {
        liveWindowQueries.append((windowID, ownerPID))
        _ = clock.advance(milliseconds: windowQueryLatencyMs)
        return windowStates[WindowKey(windowID: windowID, ownerPID: ownerPID)]
    }

    func performPress(epoch: UInt64, candidateID: String) async -> Bool {
        performPressCalls.append((epoch, candidateID))
        return pressResults[candidateID] ?? false
    }

    func setValue(_ text: String, epoch: UInt64, candidateID: String) async -> Bool {
        setValueCalls.append((text, epoch, candidateID))
        return false
    }

    func focusElement(epoch: UInt64, candidateID: String) async -> Bool {
        focusElementCalls.append((epoch, candidateID))
        return false
    }
}

private actor LegacyM1DefaultExtensionAXPerformer: AXActionPerforming {
    func liveElementState(epoch: UInt64, candidateID: String) async -> AXLiveElementState? {
        nil
    }

    func performPress(epoch: UInt64, candidateID: String) async -> Bool {
        false
    }

    func setValue(_ text: String, epoch: UInt64, candidateID: String) async -> Bool {
        false
    }

    func focusElement(epoch: UInt64, candidateID: String) async -> Bool {
        false
    }
}

private struct RecordedROICGEvent: Sendable {
    var type: CGEventType
    var location: CGPoint
    var userData: Int64
    var clickState: Int64
    var scrollDeltaAxis1: Int64
    var scrollDeltaAxis2: Int64
    var unicodeUTF16: [UniChar]
    var capturedAtTicks: UInt64

    static func from(_ event: CGEvent, capturedAtTicks: UInt64) -> RecordedROICGEvent {
        var buffer = [UniChar](repeating: 0, count: 64)
        var actualLength = 0
        event.keyboardGetUnicodeString(
            maxStringLength: buffer.count,
            actualStringLength: &actualLength,
            unicodeString: &buffer
        )
        let unicodeSlice = Array(buffer.prefix(max(0, actualLength)))
        return RecordedROICGEvent(
            type: event.type,
            location: event.location,
            userData: event.getIntegerValueField(.eventSourceUserData),
            clickState: event.getIntegerValueField(.mouseEventClickState),
            scrollDeltaAxis1: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1),
            scrollDeltaAxis2: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2),
            unicodeUTF16: unicodeSlice,
            capturedAtTicks: capturedAtTicks
        )
    }
}

private final class RecordedROIEventSink: Sendable {
    private let lock = OSAllocatedUnfairLock<[RecordedROICGEvent]>(initialState: [])
    private let clock: SimulatedROIMotorClock

    init(clock: SimulatedROIMotorClock) {
        self.clock = clock
    }

    func record(_ event: CGEvent) {
        let entry = RecordedROICGEvent.from(event, capturedAtTicks: clock.nowTicks())
        lock.withLock { $0.append(entry) }
    }

    var records: [RecordedROICGEvent] {
        lock.withLock { $0 }
    }

    func clear() {
        lock.withLock { $0.removeAll() }
    }
}

// MARK: - ActionExecutorROIOcrTests

final class ActionExecutorROIOcrTests: XCTestCase {
    private func makeOCRCandidate(
        id: String = "#o1",
        epoch: UInt64 = 12,
        pid: Int32 = 9400,
        windowID: UInt32 = 301,
        rect: CGRect = CGRect(x: 180, y: 240, width: 80, height: 24),
        title: String = "凡例",
        focused: Bool = false
    ) -> CandidateElement {
        CandidateElement(
            id: id,
            snapshotEpoch: epoch,
            pid: pid,
            bundleID: "app.skydive.canvas-fixture",
            windowID: windowID,
            role: "OCRText",
            title: title,
            enabled: true,
            focused: focused,
            screenRectPt: rect
        )
    }

    func testExecuteResolvedDispatchesOCRCandidateAndROIPointClickDoubleClickDragAndScrollWithNonce() async {
        let clock = SimulatedROIMotorClock()
        let ax = WindowAwareMockAXPerformer(clock: clock)
        let sink = RecordedROIEventSink(clock: clock)
        let nonce = SyntheticEventNonce(rawValue: 0x5152_5354_5556_5758)

        let concreteExecutor = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: ax,
            clock: clock,
            cgEventSink: { sink.record($0) },
            initialCursorLocationProvider: { CGPoint(x: 20, y: 20) }
        )
        // Dispatch through the `any MotorExecuting` existential to exercise dynamic protocol dispatch.
        let executor: any MotorExecuting = concreteExecutor

        let windowBounds = CGRect(x: 100, y: 120, width: 520, height: 312)
        let roiCrop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 100, y: 200),
            sizePt: CGSize(width: 400, height: 200),
            imageSizePx: CGSize(width: 800, height: 400)
        )
        let targetContext = MotorTargetContext(
            roiCrop: roiCrop,
            snapshotWindowID: 301,
            snapshotWindowOwnerPID: 9400,
            snapshotWindowBoundsQuartzPt: windowBounds
        )
        await ax.configureWindow(
            windowID: 301,
            ownerPID: 9400,
            liveState: AXLiveWindowState(
                windowID: 301,
                ownerPID: 9400,
                isFrontmostLayer: true,
                boundsQuartzPt: windowBounds
            ),
            queryLatencyMs: 0.4
        )

        // 1. #o1 OCR candidate primary click -> calls liveWindowState (never liveElementState/performPress),
        //    eases cursor to OCR box centre (220, 252), and posts nonce-tagged CGEvent mouse click.
        let ocrCandidate = makeOCRCandidate(
            id: "#o1",
            epoch: 12,
            pid: 9400,
            windowID: 301,
            rect: CGRect(x: 180, y: 240, width: 80, height: 24)
        )
        let ocrClickOutcome = await executor.executeResolved(
            action: ActionSpec(target: .candidateID("#o1"), kind: .click),
            candidate: ocrCandidate,
            targetContext: targetContext,
            snapshotEpoch: 12,
            stepIndex: 1,
            speedProfile: .balanced,
            abortToken: .never
        )
        guard case .executed(let ocrClickRecord) = ocrClickOutcome else {
            XCTFail("Expected #o1 click execution, got \(ocrClickOutcome)")
            return
        }
        XCTAssertEqual(ocrClickRecord.kind, .cgMouseClick)
        XCTAssertEqual(ocrClickRecord.stepIndex, 1)

        let elementCallsAfterOCR = await ax.liveElementQueries
        let windowCallsAfterOCR = await ax.liveWindowQueries
        let pressCallsAfterOCR = await ax.performPressCalls
        XCTAssertTrue(elementCallsAfterOCR.isEmpty, "OCR candidates have no AXUIElement handle in AXElementRegistry")
        XCTAssertEqual(windowCallsAfterOCR.count, 1)
        XCTAssertEqual(windowCallsAfterOCR.first?.windowID, 301)
        XCTAssertEqual(windowCallsAfterOCR.first?.ownerPID, 9400)
        XCTAssertTrue(pressCallsAfterOCR.isEmpty)

        let ocrEvents = sink.records
        XCTAssertEqual(ocrEvents.filter { $0.type == .mouseMoved }.count, 6)
        XCTAssertEqual(ocrEvents.filter { $0.type == .leftMouseDown }.count, 1)
        XCTAssertEqual(ocrEvents.filter { $0.type == .leftMouseUp }.count, 1)
        XCTAssertEqual(ocrEvents.last?.location, CGPoint(x: 220, y: 252))
        XCTAssertTrue(ocrEvents.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })

        // 2. .roiPoint("roi_current", nx: 0.25, ny: 0.75) click & doubleClick:
        //    origin (100, 200) + (0.25 * 400, 0.75 * 200) = Quartz (200, 350).
        sink.clear()
        let roiClickOutcome = await executor.executeResolved(
            action: ActionSpec(
                target: .roiPoint(cropID: "roi_current", nx: 0.25, ny: 0.75),
                kind: .click
            ),
            candidate: nil,
            targetContext: targetContext,
            snapshotEpoch: 12,
            stepIndex: 2,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let roiClickRecord) = roiClickOutcome else {
            XCTFail("Expected roiPoint click execution, got \(roiClickOutcome)")
            return
        }
        XCTAssertEqual(roiClickRecord.kind, .cgMouseClick)
        XCTAssertEqual(sink.records.last?.location, CGPoint(x: 200, y: 350))
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })

        sink.clear()
        let roiDoubleClickOutcome = await executor.executeResolved(
            action: ActionSpec(
                target: .roiPoint(cropID: "roi_current", nx: 0.75, ny: 0.25),
                kind: .doubleClick
            ),
            candidate: nil,
            targetContext: targetContext,
            snapshotEpoch: 12,
            stepIndex: 3,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let roiDoubleClickRecord) = roiDoubleClickOutcome else {
            XCTFail("Expected roiPoint doubleClick execution, got \(roiDoubleClickOutcome)")
            return
        }
        XCTAssertEqual(roiDoubleClickRecord.kind, .cgMouseDoubleClick)
        let downStates = sink.records.filter { $0.type == .leftMouseDown }.map(\.clickState)
        let upStates = sink.records.filter { $0.type == .leftMouseUp }.map(\.clickState)
        XCTAssertEqual(downStates, [1, 2])
        XCTAssertEqual(upStates, [1, 2])
        XCTAssertEqual(sink.records.last?.location, CGPoint(x: 400, y: 250))
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })

        // 3. .roiPoint rightClick
        sink.clear()
        let roiRightClickOutcome = await executor.executeResolved(
            action: ActionSpec(
                target: .roiPoint(cropID: "roi_current", nx: 0.50, ny: 0.50),
                kind: .rightClick
            ),
            candidate: nil,
            targetContext: targetContext,
            snapshotEpoch: 12,
            stepIndex: 4,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let roiRightRecord) = roiRightClickOutcome else {
            XCTFail("Expected roiPoint rightClick execution, got \(roiRightClickOutcome)")
            return
        }
        XCTAssertEqual(roiRightRecord.kind, .cgMouseRightClick)
        XCTAssertEqual(sink.records.filter { $0.type == .rightMouseDown }.count, 1)
        XCTAssertEqual(sink.records.filter { $0.type == .rightMouseUp }.count, 1)
        XCTAssertEqual(sink.records.last?.location, CGPoint(x: 300, y: 300))
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })

        // 4. .roiPoint drag to normalized ROI destination:
        //    start (0.20, 0.50) -> (180, 300), end (0.80, 0.50) -> (420, 300).
        sink.clear()
        let roiDragOutcome = await executor.executeResolved(
            action: ActionSpec(
                target: .roiPoint(cropID: "roi_current", nx: 0.20, ny: 0.50),
                kind: .drag,
                parameters: ActionParameters(dragToNormalizedX: 0.80, dragToNormalizedY: 0.50)
            ),
            candidate: nil,
            targetContext: targetContext,
            snapshotEpoch: 12,
            stepIndex: 5,
            speedProfile: .balanced,
            abortToken: .never
        )
        guard case .executed(let roiDragRecord) = roiDragOutcome else {
            XCTFail("Expected roiPoint drag execution, got \(roiDragOutcome)")
            return
        }
        XCTAssertEqual(roiDragRecord.kind, .cgMouseDrag)
        let dragDown = sink.records.first { $0.type == .leftMouseDown }
        let dragMoves = sink.records.filter { $0.type == .leftMouseDragged }
        let dragUp = sink.records.last { $0.type == .leftMouseUp }
        XCTAssertEqual(dragDown?.location, CGPoint(x: 180, y: 300))
        XCTAssertGreaterThanOrEqual(dragMoves.count, 6)
        XCTAssertEqual(dragUp?.location, CGPoint(x: 420, y: 300))
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })

        // 5. #o1 drag to dragDestinationCandidate (#o2)
        sink.clear()
        let ocrDest = makeOCRCandidate(
            id: "#o2",
            epoch: 12,
            pid: 9400,
            windowID: 301,
            rect: CGRect(x: 440, y: 340, width: 60, height: 24)
        )
        var candidateDragContext = targetContext
        candidateDragContext.dragDestinationCandidate = ocrDest
        let candidateDragOutcome = await executor.executeResolved(
            action: ActionSpec(
                target: .candidateID("#o1"),
                kind: .drag,
                parameters: ActionParameters(dragToCandidateID: "#o2")
            ),
            candidate: ocrCandidate,
            targetContext: candidateDragContext,
            snapshotEpoch: 12,
            stepIndex: 6,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let candDragRecord) = candidateDragOutcome else {
            XCTFail("Expected #o1 -> #o2 drag execution, got \(candidateDragOutcome)")
            return
        }
        XCTAssertEqual(candDragRecord.kind, .cgMouseDrag)
        XCTAssertEqual(sink.records.first { $0.type == .leftMouseDown }?.location, CGPoint(x: 220, y: 252))
        XCTAssertEqual(sink.records.last { $0.type == .leftMouseUp }?.location, CGPoint(x: 470, y: 352))
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })

        // 6. .roiPoint scroll with pixel deltas (-160 Y, +24 X) at (0.60, 0.40) -> (340, 280)
        sink.clear()
        let roiScrollOutcome = await executor.executeResolved(
            action: ActionSpec(
                target: .roiPoint(cropID: "roi_current", nx: 0.60, ny: 0.40),
                kind: .scroll,
                parameters: ActionParameters(scrollDeltaXPt: 24, scrollDeltaYPt: -160)
            ),
            candidate: nil,
            targetContext: targetContext,
            snapshotEpoch: 12,
            stepIndex: 7,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let roiScrollRecord) = roiScrollOutcome else {
            XCTFail("Expected roiPoint scroll execution, got \(roiScrollOutcome)")
            return
        }
        XCTAssertEqual(roiScrollRecord.kind, .cgScroll)
        let scrollEvents = sink.records.filter { $0.type == .scrollWheel }
        XCTAssertEqual(scrollEvents.count, 1)
        XCTAssertEqual(scrollEvents.first?.location, CGPoint(x: 340, y: 280))
        XCTAssertEqual(scrollEvents.first?.scrollDeltaAxis1, -160)
        XCTAssertEqual(scrollEvents.first?.scrollDeltaAxis2, 24)
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })
    }

    func testPreFireWindowGuardDropsOCROrROIPointWhenObscuredOrDriftedOver8PtOrPast5MsSimulatedDeadline() async {
        let clock = SimulatedROIMotorClock()
        let ax = WindowAwareMockAXPerformer(clock: clock)
        let sink = RecordedROIEventSink(clock: clock)
        let nonce = SyntheticEventNonce(rawValue: 0x6162_6364_6566_6768)

        let executor = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: ax,
            clock: clock,
            cgEventSink: { sink.record($0) },
            initialCursorLocationProvider: { CGPoint(x: 50, y: 50) }
        )

        let baseWindowBounds = CGRect(x: 120, y: 90, width: 600, height: 400)
        let roiCrop = CropTransform(
            cropID: "roi_current",
            originPt: CGPoint(x: 120, y: 90),
            sizePt: CGSize(width: 600, height: 400),
            imageSizePx: CGSize(width: 1200, height: 800)
        )
        let context = MotorTargetContext(
            roiCrop: roiCrop,
            snapshotWindowID: 707,
            snapshotWindowOwnerPID: 4321,
            snapshotWindowBoundsQuartzPt: baseWindowBounds
        )
        let ocrCandidate = makeOCRCandidate(
            id: "#o3",
            epoch: 20,
            pid: 4321,
            windowID: 707,
            rect: CGRect(x: 200, y: 180, width: 100, height: 28)
        )
        let ocrClick = ActionSpec(target: .candidateID("#o3"), kind: .click)
        let roiClick = ActionSpec(
            target: .roiPoint(cropID: "roi_current", nx: 0.50, ny: 0.50),
            kind: .click
        )

        // 1. Stale epoch on #o3 drops immediately with 0 events and 0 window queries.
        let staleEpochOutcome = await executor.executeResolved(
            action: ocrClick,
            candidate: ocrCandidate,
            targetContext: context,
            snapshotEpoch: 21,
            stepIndex: 1,
            speedProfile: .balanced,
            abortToken: .never
        )
        XCTAssertEqual(staleEpochOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)
        let queriesAfterStale = await ax.liveWindowQueries
        XCTAssertTrue(queriesAfterStale.isEmpty)

        // 2. Obscured window (isFrontmostLayer == false) drops BOTH #o3 and .roiPoint with 0 events.
        await ax.configureWindow(
            windowID: 707,
            ownerPID: 4321,
            liveState: AXLiveWindowState(
                windowID: 707,
                ownerPID: 4321,
                isFrontmostLayer: false,
                boundsQuartzPt: baseWindowBounds
            ),
            queryLatencyMs: 0.5
        )
        let obscuredOCROutcome = await executor.executeResolved(
            action: ocrClick,
            candidate: ocrCandidate,
            targetContext: context,
            snapshotEpoch: 20,
            stepIndex: 2,
            speedProfile: .balanced,
            abortToken: .never
        )
        let obscuredROIOutcome = await executor.executeResolved(
            action: roiClick,
            candidate: nil,
            targetContext: context,
            snapshotEpoch: 20,
            stepIndex: 3,
            speedProfile: .balanced,
            abortToken: .never
        )
        XCTAssertEqual(obscuredOCROutcome, .droppedStaleEpochOrDrift)
        XCTAssertEqual(obscuredROIOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)

        // 3. Window bounds drift > 8.0 pt (8.2 pt) drops BOTH #o3 and .roiPoint with 0 events.
        let drifted82Bounds = baseWindowBounds.offsetBy(dx: 8.2, dy: 0.0)
        await ax.configureWindow(
            windowID: 707,
            ownerPID: 4321,
            liveState: AXLiveWindowState(
                windowID: 707,
                ownerPID: 4321,
                isFrontmostLayer: true,
                boundsQuartzPt: drifted82Bounds
            ),
            queryLatencyMs: 0.5
        )
        let driftedOCROutcome = await executor.executeResolved(
            action: ocrClick,
            candidate: ocrCandidate,
            targetContext: context,
            snapshotEpoch: 20,
            stepIndex: 4,
            speedProfile: .balanced,
            abortToken: .never
        )
        let driftedROIOutcome = await executor.executeResolved(
            action: roiClick,
            candidate: nil,
            targetContext: context,
            snapshotEpoch: 20,
            stepIndex: 5,
            speedProfile: .balanced,
            abortToken: .never
        )
        XCTAssertEqual(driftedOCROutcome, .droppedStaleEpochOrDrift)
        XCTAssertEqual(driftedROIOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)

        // 4. Pre-fire liveWindowState reaching or exceeding < 5.0 ms simulated budget (5.0 ms & 5.4 ms) drops fail-closed.
        await ax.configureWindow(
            windowID: 707,
            ownerPID: 4321,
            liveState: AXLiveWindowState(
                windowID: 707,
                ownerPID: 4321,
                isFrontmostLayer: true,
                boundsQuartzPt: baseWindowBounds
            ),
            queryLatencyMs: 5.0
        )
        let boundary5msOCROutcome = await executor.executeResolved(
            action: ocrClick,
            candidate: ocrCandidate,
            targetContext: context,
            snapshotEpoch: 20,
            stepIndex: 6,
            speedProfile: .balanced,
            abortToken: .never
        )
        await ax.configureWindow(
            windowID: 707,
            ownerPID: 4321,
            liveState: AXLiveWindowState(
                windowID: 707,
                ownerPID: 4321,
                isFrontmostLayer: true,
                boundsQuartzPt: baseWindowBounds
            ),
            queryLatencyMs: 5.4
        )
        let over5msROIOutcome = await executor.executeResolved(
            action: roiClick,
            candidate: nil,
            targetContext: context,
            snapshotEpoch: 20,
            stepIndex: 7,
            speedProfile: .balanced,
            abortToken: .never
        )
        XCTAssertEqual(boundary5msOCROutcome, .droppedStaleEpochOrDrift)
        XCTAssertEqual(over5msROIOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)

        // 5. Missing window (nil liveWindowState) or legacy M1 AXActionPerforming default extension drops fail-closed.
        await ax.configureWindow(windowID: 707, ownerPID: 4321, liveState: nil, queryLatencyMs: 0.2)
        let missingWindowOutcome = await executor.executeResolved(
            action: roiClick,
            candidate: nil,
            targetContext: context,
            snapshotEpoch: 20,
            stepIndex: 8,
            speedProfile: .fast,
            abortToken: .never
        )
        XCTAssertEqual(missingWindowOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)

        let legacyExecutor = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: LegacyM1DefaultExtensionAXPerformer(),
            clock: clock,
            cgEventSink: { sink.record($0) }
        )
        let legacyDropOutcome = await legacyExecutor.executeResolved(
            action: roiClick,
            candidate: nil,
            targetContext: context,
            snapshotEpoch: 20,
            stepIndex: 9,
            speedProfile: .fast,
            abortToken: .never
        )
        XCTAssertEqual(legacyDropOutcome, .droppedStaleEpochOrDrift)
        XCTAssertTrue(sink.records.isEmpty)

        // 6. Exact 8.0 pt drift within < 5.0 ms (1.1 ms) succeeds and compensates click point by (+8.0, 0.0).
        let valid80Bounds = baseWindowBounds.offsetBy(dx: 8.0, dy: 0.0)
        await ax.configureWindow(
            windowID: 707,
            ownerPID: 4321,
            liveState: AXLiveWindowState(
                windowID: 707,
                ownerPID: 4321,
                isFrontmostLayer: true,
                boundsQuartzPt: valid80Bounds
            ),
            queryLatencyMs: 1.1
        )
        let validROIOutcome = await executor.executeResolved(
            action: roiClick,
            candidate: nil,
            targetContext: context,
            snapshotEpoch: 20,
            stepIndex: 10,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let validROIRecord) = validROIOutcome else {
            XCTFail("Expected exact 8.0 pt window drift within 1.1 ms to pass, got \(validROIOutcome)")
            return
        }
        XCTAssertEqual(validROIRecord.kind, .cgMouseClick)
        // Base centre (420, 290) + (+8.0, 0.0) drift offset = (428, 290).
        XCTAssertEqual(sink.records.last?.location, CGPoint(x: 428, y: 290))
    }

    func testExecuteResolvedValidatesCropBoundsPreservesAXCandidatesAndReVerifiesAfterComposerHold() async {
        let clock = SimulatedROIMotorClock()
        let ax = WindowAwareMockAXPerformer(clock: clock)
        let sink = RecordedROIEventSink(clock: clock)
        let nonce = SyntheticEventNonce(rawValue: 0x7172_7374_7576_7778)

        let executor = ActionExecutor(
            syntheticEventNonce: nonce,
            axPerformer: ax,
            clock: clock,
            maxUnicodeChunkUTF16Count: 10,
            cgEventSink: { sink.record($0) }
        )

        let winBounds = CGRect(x: 80, y: 80, width: 500, height: 320)
        let crop = CropTransform(
            cropID: "roi_current",
            originPt: winBounds.origin,
            sizePt: winBounds.size,
            imageSizePx: CGSize(width: 1000, height: 640)
        )
        let context = MotorTargetContext(
            roiCrop: crop,
            snapshotWindowID: 99,
            snapshotWindowOwnerPID: 5555,
            snapshotWindowBoundsQuartzPt: winBounds
        )
        await ax.configureWindow(
            windowID: 99,
            ownerPID: 5555,
            liveState: AXLiveWindowState(
                windowID: 99,
                ownerPID: 5555,
                isFrontmostLayer: true,
                boundsQuartzPt: winBounds
            ),
            queryLatencyMs: 0.2
        )

        // 1. Mismatched cropID and out-of-range normalized coordinates fail closed as .targetUnresolvable.
        let invalidTargets: [ActionTarget] = [
            .roiPoint(cropID: "roi_previous_turn", nx: 0.5, ny: 0.5),
            .roiPoint(cropID: "roi_current", nx: -0.01, ny: 0.5),
            .roiPoint(cropID: "roi_current", nx: 0.5, ny: 1.01),
            .roiPoint(cropID: "roi_current", nx: .nan, ny: 0.5),
            .roiPoint(cropID: "roi_current", nx: 0.5, ny: .infinity)
        ]
        for badTarget in invalidTargets {
            let outcome = await executor.executeResolved(
                action: ActionSpec(target: badTarget, kind: .click),
                candidate: nil,
                targetContext: context,
                snapshotEpoch: 1,
                stepIndex: 1,
                speedProfile: .fast,
                abortToken: .never
            )
            XCTAssertEqual(outcome, .targetUnresolvable)
        }
        XCTAssertTrue(sink.records.isEmpty)

        // 2. Traditional #e1 AX candidate dispatched via executeResolved still uses AX-first performPress.
        let axRect = CGRect(x: 150, y: 150, width: 90, height: 30)
        let axCandidate = CandidateElement(
            id: "#e1",
            snapshotEpoch: 3,
            pid: 5555,
            bundleID: "app.skydive.chart-fixture",
            windowID: 99,
            role: "AXButton",
            title: "棒グラフ",
            enabled: true,
            focused: false,
            screenRectPt: axRect
        )
        await ax.resetCounters()
        await ax.configureElement(
            candidateID: "#e1",
            liveState: AXLiveElementState(windowID: 99, isFrontmostLayer: true, screenRectPt: axRect),
            pressResult: true,
            queryLatencyMs: 0.2
        )
        let axOutcome = await executor.executeResolved(
            action: ActionSpec(target: .candidateID("#e1"), kind: .click),
            candidate: axCandidate,
            targetContext: context,
            snapshotEpoch: 3,
            stepIndex: 2,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let axRecord) = axOutcome else {
            XCTFail("Expected #e1 AX-first click execution, got \(axOutcome)")
            return
        }
        XCTAssertEqual(axRecord.kind, .axPerformPress)
        let elementQueries = await ax.liveElementQueries
        let windowQueries = await ax.liveWindowQueries
        XCTAssertEqual(elementQueries.count, 1)
        XCTAssertTrue(windowQueries.isEmpty)

        // 3. OCR candidate setValue click-focuses target and emits chunked UTF-16 Unicode events (zero clipboard).
        sink.clear()
        let ocrField = makeOCRCandidate(
            id: "#o5",
            epoch: 3,
            pid: 5555,
            windowID: 99,
            rect: CGRect(x: 200, y: 200, width: 140, height: 28)
        )
        let setValOutcome = await executor.executeResolved(
            action: ActionSpec(
                target: .candidateID("#o5"),
                kind: .setValue,
                parameters: ActionParameters(text: "棒グラフタイトル")
            ),
            candidate: ocrField,
            targetContext: context,
            snapshotEpoch: 3,
            stepIndex: 3,
            speedProfile: .fast,
            abortToken: .never
        )
        guard case .executed(let setValRecord) = setValOutcome else {
            XCTFail("Expected #o5 setValue Unicode fallback execution, got \(setValOutcome)")
            return
        }
        XCTAssertEqual(setValRecord.kind, .cgKeyUnicode)
        XCTAssertEqual(sink.records.filter { $0.type == .leftMouseDown }.count, 1)
        let typedUTF16 = sink.records
            .filter { $0.type == .keyDown }
            .flatMap(\.unicodeUTF16)
        XCTAssertEqual(String(decoding: typedUTF16, as: UTF16.self), "棒グラフタイトル")
        XCTAssertTrue(sink.records.allSatisfy { $0.userData == nonce.eventSourceUserDataValue })

        // 4. If window drifts > 8 pt while held during dwell on .roiPoint, post-hold re-verification drops click.
        sink.clear()
        let didArmHoldBox = OSAllocatedUnfairLock(initialState: false)
        clock.addSleepHook { _ in
            let shouldArm = didArmHoldBox.withLock { armed -> Bool in
                if armed { return false }
                armed = true
                return true
            }
            if shouldArm {
                executor.setComposerMotorHoldImmediate(true)
            }
        }

        let heldClickTask = Task {
            await executor.executeResolved(
                action: ActionSpec(
                    target: .roiPoint(cropID: "roi_current", nx: 0.5, ny: 0.5),
                    kind: .click
                ),
                candidate: nil,
                targetContext: context,
                snapshotEpoch: 3,
                stepIndex: 4,
                speedProfile: .fast,
                abortToken: .never
            )
        }

        await Task.yield()
        await Task.yield()
        await ax.configureWindow(
            windowID: 99,
            ownerPID: 5555,
            liveState: AXLiveWindowState(
                windowID: 99,
                ownerPID: 5555,
                isFrontmostLayer: true,
                boundsQuartzPt: winBounds.offsetBy(dx: 24.0, dy: 0.0)
            ),
            queryLatencyMs: 0.2
        )
        await executor.setComposerMotorHold(false)

        let postHoldOutcome = await heldClickTask.value
        XCTAssertEqual(postHoldOutcome, .droppedStaleEpochOrDrift)
        XCTAssertEqual(sink.records.filter { $0.type == .leftMouseDown }.count, 0)
    }
}
