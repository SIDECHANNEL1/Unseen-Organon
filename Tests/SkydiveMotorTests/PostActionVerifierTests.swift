import ApplicationServices
import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveMotor
import XCTest
import os

// MARK: - Deterministic Simulated Motor Clock & Mock AX Notification Observer

private final class SimulatedVerifierClock: MotorClock, Sendable {
    private struct State: Sendable {
        var currentTicks: UInt64
        var sleepTargetsNs: [UInt64] = []
        var sleepHooks: [@Sendable (UInt64) -> Void] = []
    }

    private let initialTicks: UInt64
    private let lock: OSAllocatedUnfairLock<State>

    init(initialTicks: UInt64 = 10_000_000) {
        self.initialTicks = initialTicks
        self.lock = OSAllocatedUnfairLock(initialState: State(currentTicks: initialTicks))
    }

    func nowTicks() -> UInt64 {
        lock.withLock { $0.currentTicks }
    }

    func elapsedNanosecondsSinceInit() -> UInt64 {
        MonotonicTime.elapsedNanoseconds(from: initialTicks, to: nowTicks())
    }

    func elapsedMillisecondsSinceInit() -> Double {
        MonotonicTime.elapsedMilliseconds(from: initialTicks, to: nowTicks())
    }

    var recordedSleepOffsetsMs: [Double] {
        lock.withLock { state in
            state.sleepTargetsNs.map { Double($0) / 1_000_000.0 }
        }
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
        let baseTicks = initialTicks
        let hooks: [@Sendable (UInt64) -> Void] = lock.withLock { state in
            if targetTicks > state.currentTicks {
                state.currentTicks = targetTicks
            }
            let offsetNs = MonotonicTime.elapsedNanoseconds(from: baseTicks, to: state.currentTicks)
            state.sleepTargetsNs.append(offsetNs)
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
            // Model StrictDeadlineRaceGate cutting off at `start + nanoseconds`.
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

private actor SimulatedAXNotificationObserver: AXNotificationObserving {
    enum Behavior: Sendable {
        case silentAdvanceToTimeout
        case silentInstantReturn
        case emitAfter(milliseconds: Double, notifications: [String])
    }

    private let clock: SimulatedVerifierClock
    private var behavior: Behavior
    private(set) var callCount: Int = 0
    private(set) var lastObservedPID: Int32?
    private(set) var lastRequestedNotifications: [String] = []
    private(set) var lastTimeoutNanoseconds: UInt64?

    init(clock: SimulatedVerifierClock, behavior: Behavior) {
        self.clock = clock
        self.behavior = behavior
    }

    func setBehavior(_ newBehavior: Behavior) {
        self.behavior = newBehavior
    }

    func waitForNotifications(
        pid: Int32,
        notificationNames: [String],
        timeoutNanoseconds: UInt64,
        abortToken: AbortToken
    ) async -> AXObservedNotificationBatch {
        callCount += 1
        lastObservedPID = pid
        lastRequestedNotifications = notificationNames
        lastTimeoutNanoseconds = timeoutNanoseconds

        if abortToken.isAborted {
            return .empty
        }

        switch behavior {
        case .silentInstantReturn:
            return .empty

        case .silentAdvanceToTimeout:
            let targetTicks = clock.nowTicks() &+ MonotonicTime.nanosecondsToTicks(timeoutNanoseconds)
            await clock.sleep(untilContinuousTicks: targetTicks, abortToken: abortToken)
            return .empty

        case .emitAfter(let milliseconds, let notifications):
            let delayNs = min(
                UInt64((milliseconds * 1_000_000.0).rounded()),
                timeoutNanoseconds
            )
            let arrivalTicks: UInt64
            if delayNs > 0 {
                let target = clock.nowTicks() &+ MonotonicTime.nanosecondsToTicks(delayNs)
                await clock.sleep(untilContinuousTicks: target, abortToken: abortToken)
                arrivalTicks = clock.nowTicks()
            } else {
                arrivalTicks = clock.nowTicks()
            }
            if abortToken.isAborted {
                return .empty
            }
            return AXObservedNotificationBatch(
                notifications: notifications,
                firstReceivedAtContinuousTicks: arrivalTicks
            )
        }
    }
}

// MARK: - PostActionVerifierTests

final class PostActionVerifierTests: XCTestCase {
    private let windowBounds = CGRect(x: 0, y: 0, width: 640, height: 360)

    private func makeUniformLumaGrid(value: UInt8 = 40, ticks: UInt64 = 1_000) -> LumaGrid64x36 {
        LumaGrid64x36(
            cellMeans: [UInt8](repeating: value, count: LumaGrid64x36.cellCount),
            sourceBoundsQuartzPt: windowBounds,
            computedAtContinuousTicks: ticks
        )
    }

    func testEarlyWakesOnAXObserverNotificationAt25MsCoalesceFloor() async {
        // Verify canonical 9-notification list matches DESIGN.md §4.8 / M2_PLAN §3.6.
        XCTAssertEqual(
            Set(LiveAXObserverNotificationWaiter.watchedNotifications),
            Set([
                kAXValueChangedNotification as String,
                kAXFocusedUIElementChangedNotification as String,
                kAXWindowCreatedNotification as String,
                kAXSheetCreatedNotification as String,
                kAXMenuOpenedNotification as String,
                kAXMenuClosedNotification as String,
                kAXSelectedChildrenChangedNotification as String,
                kAXTitleChangedNotification as String,
                kAXUIElementDestroyedNotification as String
            ])
        )
        XCTAssertEqual(PostActionVerifier.axNotificationCoalesceFloorNs, 25_000_000)

        let preDigest = AXSnapshotDigest(
            frontmostPID: 7100,
            windowID: 44,
            windowTitle: "SkydiveChartFixture",
            focusedCandidateSignature: "#e1|AXRadioButton||折れ線||1|1|120,140,80,28",
            candidateCount: 9,
            structuralHash64: 0x1111_2222_3333_4444
        )
        let postDigest = AXSnapshotDigest(
            frontmostPID: 7100,
            windowID: 44,
            windowTitle: "SkydiveChartFixture",
            focusedCandidateSignature: "#e2|AXRadioButton||棒グラフ||1|1|210,140,80,28",
            candidateCount: 9,
            structuralHash64: 0x9999_AAAA_BBBB_CCCC
        )

        // 1. AX notification arriving at 6 ms coalesces until exact 25 ms floor (well under <= 70 ms S7 p50).
        do {
            let clock = SimulatedVerifierClock()
            let observer = SimulatedAXNotificationObserver(
                clock: clock,
                behavior: .emitAfter(
                    milliseconds: 6.0,
                    notifications: [
                        kAXFocusedUIElementChangedNotification as String,
                        kAXValueChangedNotification as String
                    ]
                )
            )
            let verifier: any PostActionVerifying = PostActionVerifier(
                clock: clock,
                axNotificationObserver: observer
            )
            let sampleTimesMs = OSAllocatedUnfairLock<[Double]>(initialState: [])
            let uniformGrid = makeUniformLumaGrid()

            let outcome = await verifier.verifyPostAction(
                preActionAXDigest: preDigest,
                preActionLumaGrid: uniformGrid,
                targetPID: 7100,
                targetWindowID: 44,
                targetRectQuartzPt: CGRect(x: 210, y: 140, width: 80, height: 28),
                priorConsecutiveZeroDeltaStrikes: 0,
                abortToken: .never
            ) {
                sampleTimesMs.withLock { $0.append(clock.elapsedMillisecondsSinceInit()) }
                return (postDigest, uniformGrid)
            }

            guard case .verifiedDelta(let axChanged, let pixelChanged, let notifications, let elapsedNs) = outcome else {
                XCTFail("Expected verifiedDelta at 25 ms coalesce floor, got \(outcome)")
                return
            }
            XCTAssertTrue(axChanged)
            XCTAssertFalse(pixelChanged)
            XCTAssertEqual(
                notifications,
                [
                    kAXFocusedUIElementChangedNotification as String,
                    kAXValueChangedNotification as String
                ]
            )
            XCTAssertEqual(Double(elapsedNs) / 1_000_000.0, 25.0, accuracy: 0.5)
            XCTAssertEqual(sampleTimesMs.withLock { $0 }.count, 1)
            XCTAssertEqual(sampleTimesMs.withLock { $0 }.first ?? 0, 25.0, accuracy: 0.5)

            let observerCalls = await observer.callCount
            let observedPID = await observer.lastObservedPID
            XCTAssertEqual(observerCalls, 1)
            XCTAssertEqual(observedPID, 7100)
        }

        // 2. AX notification arriving at 32 ms (between 25 ms floor and 40 ms silent floor) wakes immediately at 32 ms.
        do {
            let clock = SimulatedVerifierClock()
            let observer = SimulatedAXNotificationObserver(
                clock: clock,
                behavior: .emitAfter(
                    milliseconds: 32.0,
                    notifications: [kAXValueChangedNotification as String]
                )
            )
            let verifier = PostActionVerifier(clock: clock, axNotificationObserver: observer)

            let outcome = await verifier.verifyPostAction(
                preActionAXDigest: preDigest,
                preActionLumaGrid: nil,
                targetPID: 7100,
                targetWindowID: 44,
                targetRectQuartzPt: CGRect(x: 210, y: 140, width: 80, height: 28),
                priorConsecutiveZeroDeltaStrikes: 0,
                abortToken: .never
            ) {
                (postDigest, nil)
            }

            guard case .verifiedDelta(let axChanged, _, let notifications, let elapsedNs) = outcome else {
                XCTFail("Expected verifiedDelta at 32 ms, got \(outcome)")
                return
            }
            XCTAssertTrue(axChanged)
            XCTAssertEqual(notifications, [kAXValueChangedNotification as String])
            XCTAssertEqual(Double(elapsedNs) / 1_000_000.0, 32.0, accuracy: 0.5)
        }

        // 3. Early AX notification where 25 ms sample is not yet mutated continues into 40/50 ms poll and preserves notifications.
        do {
            let clock = SimulatedVerifierClock()
            let observer = SimulatedAXNotificationObserver(
                clock: clock,
                behavior: .emitAfter(
                    milliseconds: 4.0,
                    notifications: [kAXMenuOpenedNotification as String]
                )
            )
            let verifier = PostActionVerifier(clock: clock, axNotificationObserver: observer)
            let sampledTimesMs = OSAllocatedUnfairLock<[Double]>(initialState: [])

            let outcome = await verifier.verifyPostAction(
                preActionAXDigest: preDigest,
                preActionLumaGrid: nil,
                targetPID: 7100,
                targetWindowID: 44,
                targetRectQuartzPt: CGRect(x: 210, y: 140, width: 80, height: 28),
                priorConsecutiveZeroDeltaStrikes: 0,
                abortToken: .never
            ) {
                let nowMs = clock.elapsedMillisecondsSinceInit()
                sampledTimesMs.withLock { $0.append(nowMs) }
                return (nowMs >= 49.5 ? postDigest : preDigest, nil)
            }

            guard case .verifiedDelta(let axChanged, _, let notifications, let elapsedNs) = outcome else {
                XCTFail("Expected verifiedDelta on 50 ms follow-up sample, got \(outcome)")
                return
            }
            XCTAssertTrue(axChanged)
            XCTAssertEqual(notifications, [kAXMenuOpenedNotification as String])
            XCTAssertEqual(Double(elapsedNs) / 1_000_000.0, 50.0, accuracy: 0.5)
            let recorded = sampledTimesMs.withLock { $0 }
            XCTAssertEqual(recorded.count, 3)
            XCTAssertEqual(recorded[0], 25.0, accuracy: 0.5)
            XCTAssertEqual(recorded[1], 40.0, accuracy: 0.5)
            XCTAssertEqual(recorded[2], 50.0, accuracy: 0.5)
        }
    }

    func testSilentUISamplesAt40MsWith10MsPollAndCapsWaitAt140MsWith40MsReserve() async {
        XCTAssertEqual(PostActionVerifier.axNotificationCoalesceFloorNs, 25_000_000)
        XCTAssertEqual(PostActionVerifier.silentMinimumSettleNs, 40_000_000)
        XCTAssertEqual(PostActionVerifier.silentPollIntervalNs, 10_000_000)
        XCTAssertEqual(PostActionVerifier.hardWaitCeilingNs, 140_000_000)
        XCTAssertEqual(PostActionVerifier.teardownAndSampleReserveNs, 40_000_000)
        XCTAssertEqual(PostActionVerifier.totalVerificationCeilingNs, 180_000_000)
        XCTAssertEqual(PostActionVerifier.roiContextMarginPt, 48.0, accuracy: 1e-9)

        let staticDigest = AXSnapshotDigest(
            frontmostPID: 8200,
            windowID: 88,
            windowTitle: "SkydiveCanvasFixture",
            candidateCount: 0,
            structuralHash64: 0xABCD_1234
        )
        let targetRect = CGRect(x: 100, y: 100, width: 40, height: 20)
        // Expanded ROI: (52, 52, 136, 116) -> intersects cells in cols 5..18, rows 5..16 on 640x360 (10x10 pt cells).
        XCTAssertEqual(
            PostActionVerifier.verificationROIRectQuartzPt(for: targetRect),
            CGRect(x: 52, y: 52, width: 136, height: 116)
        )

        // 1. Completely static silent UI polls exact [40, 50, 60, 70, 80, 90, 100, 110, 120, 130, 140] ms grid
        //    and stops waiting at 140 ms (both with advancing observer and instant-return observer).
        for observerMode in [
            SimulatedAXNotificationObserver.Behavior.silentAdvanceToTimeout,
            SimulatedAXNotificationObserver.Behavior.silentInstantReturn
        ] {
            let clock = SimulatedVerifierClock()
            let observer = SimulatedAXNotificationObserver(clock: clock, behavior: observerMode)
            let verifier = PostActionVerifier(clock: clock, axNotificationObserver: observer)
            let sampleTimestampsMs = OSAllocatedUnfairLock<[Double]>(initialState: [])
            let baselineGrid = makeUniformLumaGrid(value: 40)

            let outcome = await verifier.verifyPostAction(
                preActionAXDigest: staticDigest,
                preActionLumaGrid: baselineGrid,
                targetPID: 8200,
                targetWindowID: 88,
                targetRectQuartzPt: targetRect,
                priorConsecutiveZeroDeltaStrikes: 0,
                abortToken: .never
            ) {
                sampleTimestampsMs.withLock { $0.append(clock.elapsedMillisecondsSinceInit()) }
                return (staticDigest, baselineGrid)
            }

            guard case .zeroDeltaAttempt1RetryWithTightROI(_, let elapsedNs) = outcome else {
                XCTFail("Expected Strike-1 retry outcome at 140 ms cap, got \(outcome)")
                return
            }
            XCTAssertEqual(Double(elapsedNs) / 1_000_000.0, 140.0, accuracy: 0.5)

            let expectedGridMs: [Double] = [40, 50, 60, 70, 80, 90, 100, 110, 120, 130, 140]
            let actualGridMs = sampleTimestampsMs.withLock { $0 }
            XCTAssertEqual(actualGridMs.count, expectedGridMs.count)
            for (actual, expected) in zip(actualGridMs, expectedGridMs) {
                XCTAssertEqual(actual, expected, accuracy: 0.5)
            }
        }

        // 2. Non-AX canvas pixel change via LumaGrid64x36.diff:
        //    - At 40 ms: background animation mutates 24 cells far outside targetRect.insetBy(-48, -48) -> ignored!
        //    - At 50 ms: 4 cells inside target ROI mutate (+40 luma >= 12) -> verifiedDelta at 50 ms (<= 70 ms S7 p50)!
        do {
            let clock = SimulatedVerifierClock()
            let observer = SimulatedAXNotificationObserver(clock: clock, behavior: .silentAdvanceToTimeout)
            let verifier = PostActionVerifier(clock: clock, axNotificationObserver: observer)
            let preGrid = makeUniformLumaGrid(value: 40)
            let bounds = windowBounds

            let outcome = await verifier.verifyPostAction(
                preActionAXDigest: staticDigest,
                preActionLumaGrid: preGrid,
                targetPID: 8200,
                targetWindowID: 88,
                targetRectQuartzPt: targetRect,
                priorConsecutiveZeroDeltaStrikes: 0,
                abortToken: .never
            ) {
                let nowMs = clock.elapsedMillisecondsSinceInit()
                var cells = [UInt8](repeating: 40, count: LumaGrid64x36.cellCount)
                // Background distraction in bottom-right corner (rows 30..31, cols 50..61).
                for col in 50..<62 {
                    cells[30 * 64 + col] = 180
                    cells[31 * 64 + col] = 180
                }
                if nowMs >= 49.5 {
                    // Target click ripple inside (100, 100, 40, 20) -> cols 10..13, row 10.
                    for col in 10...13 {
                        cells[10 * 64 + col] = 96
                    }
                }
                let postGrid = LumaGrid64x36(
                    cellMeans: cells,
                    sourceBoundsQuartzPt: bounds,
                    computedAtContinuousTicks: clock.nowTicks()
                )
                return (staticDigest, postGrid)
            }

            guard case .verifiedDelta(let axChanged, let pixelChanged, let notifications, let elapsedNs) = outcome else {
                XCTFail("Expected silent canvas pixel delta at 50 ms, got \(outcome)")
                return
            }
            XCTAssertFalse(axChanged)
            XCTAssertTrue(pixelChanged)
            XCTAssertTrue(notifications.isEmpty)
            XCTAssertEqual(Double(elapsedNs) / 1_000_000.0, 50.0, accuracy: 0.5)
            XCTAssertLessThanOrEqual(Double(elapsedNs) / 1_000_000.0, 70.0)
        }

        // 3. Final 140 ms sample taking 22 ms (within 40 ms reserve -> 162 ms <= 180 ms) succeeds;
        //    hung 80 ms sample at 140 ms is cut off strictly at 180 ms (140 ms + 40 ms reserve).
        do {
            let clock = SimulatedVerifierClock()
            let observer = SimulatedAXNotificationObserver(clock: clock, behavior: .silentAdvanceToTimeout)
            let verifier = PostActionVerifier(clock: clock, axNotificationObserver: observer)
            let preGrid = makeUniformLumaGrid(value: 40)
            let mutatedDigest = AXSnapshotDigest(
                frontmostPID: 8200,
                windowID: 88,
                windowTitle: "Updated @ 140ms",
                candidateCount: 1,
                structuralHash64: 0xFFFF_0001
            )

            let withinReserveOutcome = await verifier.verifyPostAction(
                preActionAXDigest: staticDigest,
                preActionLumaGrid: preGrid,
                targetPID: 8200,
                targetWindowID: 88,
                targetRectQuartzPt: targetRect,
                priorConsecutiveZeroDeltaStrikes: 0,
                abortToken: .never
            ) {
                let startSampleMs = clock.elapsedMillisecondsSinceInit()
                if startSampleMs >= 139.5 {
                    _ = clock.advance(milliseconds: 22.0) // 140 + 22 = 162 ms <= 180 ms ceiling
                    return (mutatedDigest, preGrid)
                }
                return (staticDigest, preGrid)
            }

            guard case .verifiedDelta(let axChanged, _, _, let elapsedNs) = withinReserveOutcome else {
                XCTFail("Expected 22 ms post-140ms sample within 40 ms reserve to verify, got \(withinReserveOutcome)")
                return
            }
            XCTAssertTrue(axChanged)
            XCTAssertEqual(Double(elapsedNs) / 1_000_000.0, 162.0, accuracy: 0.5)
            XCTAssertLessThanOrEqual(elapsedNs, PostActionVerifier.totalVerificationCeilingNs)
        }

        do {
            let clock = SimulatedVerifierClock()
            let observer = SimulatedAXNotificationObserver(clock: clock, behavior: .silentAdvanceToTimeout)
            let verifier = PostActionVerifier(clock: clock, axNotificationObserver: observer)
            let preGrid = makeUniformLumaGrid(value: 40)
            let lateMutatedDigest = AXSnapshotDigest(
                frontmostPID: 8200,
                windowID: 88,
                windowTitle: "Too Late Past 180ms",
                candidateCount: 1,
                structuralHash64: 0xFFFF_9999
            )

            let hungReserveOutcome = await verifier.verifyPostAction(
                preActionAXDigest: staticDigest,
                preActionLumaGrid: preGrid,
                targetPID: 8200,
                targetWindowID: 88,
                targetRectQuartzPt: targetRect,
                priorConsecutiveZeroDeltaStrikes: 0,
                abortToken: .never
            ) {
                let startSampleMs = clock.elapsedMillisecondsSinceInit()
                if startSampleMs >= 139.5 {
                    _ = clock.advance(milliseconds: 80.0) // Exceeds 40 ms reserve -> cut off at 180 ms
                    return (lateMutatedDigest, preGrid)
                }
                return (staticDigest, preGrid)
            }

            guard case .zeroDeltaAttempt1RetryWithTightROI(_, let elapsedNs) = hungReserveOutcome else {
                XCTFail("Expected hung sample exceeding 40 ms reserve to cut off at 180 ms, got \(hungReserveOutcome)")
                return
            }
            XCTAssertEqual(Double(elapsedNs) / 1_000_000.0, 180.0, accuracy: 0.5)
            XCTAssertLessThanOrEqual(elapsedNs, PostActionVerifier.totalVerificationCeilingNs)
        }
    }

    func testFirstZeroDeltaReturns512PxTightROIRetryAndSecondStrikeReturnsStalledPause() async {
        let unchangedDigest = AXSnapshotDigest(
            frontmostPID: 9500,
            windowID: 120,
            windowTitle: "Inert Locked Control",
            candidateCount: 0,
            structuralHash64: 0x7777_7777
        )
        let unchangedGrid = makeUniformLumaGrid(value: 52)
        let lockedControlRect = CGRect(x: 240, y: 160, width: 92, height: 32)

        // Strike 1 (priorConsecutiveZeroDeltaStrikes == 0) -> .zeroDeltaAttempt1RetryWithTightROI
        let clock1 = SimulatedVerifierClock()
        let observer1 = SimulatedAXNotificationObserver(clock: clock1, behavior: .silentAdvanceToTimeout)
        let verifier1 = PostActionVerifier(clock: clock1, axNotificationObserver: observer1)

        let strike1Outcome = await verifier1.verifyPostAction(
            preActionAXDigest: unchangedDigest,
            preActionLumaGrid: unchangedGrid,
            targetPID: 9500,
            targetWindowID: 120,
            targetRectQuartzPt: lockedControlRect,
            priorConsecutiveZeroDeltaStrikes: 0,
            abortToken: .never
        ) {
            (unchangedDigest, unchangedGrid)
        }

        guard case .zeroDeltaAttempt1RetryWithTightROI(let retryRect, let strike1ElapsedNs) = strike1Outcome else {
            XCTFail("Expected zeroDeltaAttempt1RetryWithTightROI on Strike 1, got \(strike1Outcome)")
            return
        }
        XCTAssertEqual(retryRect, lockedControlRect)
        XCTAssertEqual(Double(strike1ElapsedNs) / 1_000_000.0, 140.0, accuracy: 0.5)

        // Point-sized .roiPoint target (width == 0, height == 0) expands to positive 96x96 retry focus rect.
        let clockPoint = SimulatedVerifierClock()
        let verifierPoint = PostActionVerifier(
            clock: clockPoint,
            axNotificationObserver: SimulatedAXNotificationObserver(clock: clockPoint, behavior: .silentInstantReturn)
        )
        let pointStrike1 = await verifierPoint.verifyPostAction(
            preActionAXDigest: unchangedDigest,
            preActionLumaGrid: unchangedGrid,
            targetPID: nil,
            targetWindowID: 120,
            targetRectQuartzPt: CGRect(x: 300, y: 200, width: 0, height: 0),
            priorConsecutiveZeroDeltaStrikes: 0,
            abortToken: .never
        ) {
            (unchangedDigest, unchangedGrid)
        }
        if case .zeroDeltaAttempt1RetryWithTightROI(let expandedPointRect, _) = pointStrike1 {
            XCTAssertEqual(expandedPointRect, CGRect(x: 252, y: 152, width: 96, height: 96))
        } else {
            XCTFail("Expected expanded positive retry rect for zero-size roiPoint target, got \(pointStrike1)")
        }

        // Strike 2 (priorConsecutiveZeroDeltaStrikes == 1) -> .stalledPauseAfterTwoStrikes
        let clock2 = SimulatedVerifierClock()
        let observer2 = SimulatedAXNotificationObserver(clock: clock2, behavior: .silentAdvanceToTimeout)
        let verifier2 = PostActionVerifier(clock: clock2, axNotificationObserver: observer2)

        let strike2Outcome = await verifier2.verifyPostAction(
            preActionAXDigest: unchangedDigest,
            preActionLumaGrid: unchangedGrid,
            targetPID: 9500,
            targetWindowID: 120,
            targetRectQuartzPt: lockedControlRect,
            priorConsecutiveZeroDeltaStrikes: 1,
            abortToken: .never
        ) {
            (unchangedDigest, unchangedGrid)
        }

        guard case .stalledPauseAfterTwoStrikes(let strike2ElapsedNs) = strike2Outcome else {
            XCTFail("Expected stalledPauseAfterTwoStrikes on Strike 2, got \(strike2Outcome)")
            return
        }
        XCTAssertEqual(Double(strike2ElapsedNs) / 1_000_000.0, 140.0, accuracy: 0.5)
    }

    func testAbortsImmediatelyWhenAbortTokenBumped() async {
        let digest = AXSnapshotDigest(frontmostPID: 5000, windowID: 10, candidateCount: 3, structuralHash64: 42)
        let grid = makeUniformLumaGrid(value: 60)

        // 1. Pre-aborted token exits immediately at 0 ms with 0 observer and 0 sample calls.
        do {
            let clock = SimulatedVerifierClock()
            let observer = SimulatedAXNotificationObserver(clock: clock, behavior: .silentAdvanceToTimeout)
            let verifier = PostActionVerifier(clock: clock, axNotificationObserver: observer)
            let sampleCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

            let preAbortedOutcome = await verifier.verifyPostAction(
                preActionAXDigest: digest,
                preActionLumaGrid: grid,
                targetPID: 5000,
                targetWindowID: 10,
                targetRectQuartzPt: CGRect(x: 80, y: 80, width: 60, height: 24),
                priorConsecutiveZeroDeltaStrikes: 0,
                abortToken: .preAborted
            ) {
                sampleCalls.withLock { $0 += 1 }
                return (digest, grid)
            }

            XCTAssertEqual(preAbortedOutcome, .aborted)
            XCTAssertEqual(clock.elapsedNanosecondsSinceInit(), 0)
            XCTAssertEqual(sampleCalls.withLock { $0 }, 0)
            let observerCallCount = await observer.callCount
            XCTAssertEqual(observerCallCount, 0)
        }

        // 2. Mid-poll epoch bump at 60 ms cuts off immediately without polling 70..140 ms.
        do {
            let clock = SimulatedVerifierClock()
            let observer = SimulatedAXNotificationObserver(clock: clock, behavior: .silentAdvanceToTimeout)
            let verifier = PostActionVerifier(clock: clock, axNotificationObserver: observer)
            let epochSource = AbortEpochSource(initialEpoch: 1)
            let token = epochSource.issueToken(isSessionActing: true)
            let sampleCalls = OSAllocatedUnfairLock<Int>(initialState: 0)

            clock.addSleepHook { _ in
                if clock.elapsedMillisecondsSinceInit() >= 59.5 && !token.isAborted {
                    epochSource.bumpEpoch()
                }
            }

            let midPollOutcome = await verifier.verifyPostAction(
                preActionAXDigest: digest,
                preActionLumaGrid: grid,
                targetPID: 5000,
                targetWindowID: 10,
                targetRectQuartzPt: CGRect(x: 80, y: 80, width: 60, height: 24),
                priorConsecutiveZeroDeltaStrikes: 0,
                abortToken: token
            ) {
                sampleCalls.withLock { $0 += 1 }
                return (digest, grid)
            }

            XCTAssertEqual(midPollOutcome, .aborted)
            XCTAssertEqual(clock.elapsedMillisecondsSinceInit(), 60.0, accuracy: 0.5)
            // Sampled at 40 ms and 50 ms only; aborted on wakeup at 60 ms before the 60 ms sample.
            XCTAssertEqual(sampleCalls.withLock { $0 }, 2)
        }

        // 3. LiveAXObserverNotificationWaiter fast-returns .empty on pre-aborted token, invalid PID, or 0 timeout.
        let liveWaiter = LiveAXObserverNotificationWaiter()
        let abortedBatch = await liveWaiter.waitForNotifications(
            pid: 9999,
            notificationNames: LiveAXObserverNotificationWaiter.watchedNotifications,
            timeoutNanoseconds: 25_000_000,
            abortToken: .preAborted
        )
        XCTAssertEqual(abortedBatch, .empty)

        let invalidPIDBatch = await liveWaiter.waitForNotifications(
            pid: 0,
            notificationNames: LiveAXObserverNotificationWaiter.watchedNotifications,
            timeoutNanoseconds: 25_000_000,
            abortToken: .never
        )
        XCTAssertEqual(invalidPIDBatch, .empty)

        let zeroTimeoutBatch = await liveWaiter.waitForNotifications(
            pid: 9999,
            notificationNames: LiveAXObserverNotificationWaiter.watchedNotifications,
            timeoutNanoseconds: 0,
            abortToken: .never
        )
        XCTAssertEqual(zeroTimeoutBatch, .empty)
    }
}
