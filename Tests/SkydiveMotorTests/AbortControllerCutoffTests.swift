import CoreGraphics
import Foundation
import SkydiveCore
@testable import SkydiveMotor
import XCTest
import os

// MARK: - Deterministic Test Doubles for AbortController

private final class ManualTickClock: Sendable {
    private let storage: OSAllocatedUnfairLock<UInt64>

    init(initialTicks: UInt64 = 10_000_000) {
        self.storage = OSAllocatedUnfairLock(initialState: initialTicks)
    }

    func nowTicks() -> UInt64 {
        storage.withLock { $0 }
    }

    @discardableResult
    func advance(milliseconds: Double) -> UInt64 {
        let deltaNs = UInt64((milliseconds * 1_000_000.0).rounded())
        let deltaTicks = MonotonicTime.nanosecondsToTicks(deltaNs)
        return storage.withLock { ticks in
            ticks += deltaTicks
            return ticks
        }
    }

    @discardableResult
    func advance(microseconds: UInt64) -> UInt64 {
        let deltaTicks = MonotonicTime.nanosecondsToTicks(microseconds * 1_000)
        return storage.withLock { ticks in
            ticks += deltaTicks
            return ticks
        }
    }
}

private final class SimulatedEventTapBackend: EventTapBackend, Sendable {
    private struct State: Sendable {
        var attachReturnsSuccess: Bool
        var isEnabled: Bool
        var enableTransitionHistory: [Bool] = []
        var detachCount: Int = 0
        var handler: (@Sendable (ObservedHIDEvent) -> Void)?
        var clock: (@Sendable () -> UInt64)?
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(attachReturnsSuccess: Bool = true, initiallyEnabled: Bool = true) {
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                attachReturnsSuccess: attachReturnsSuccess,
                isEnabled: initiallyEnabled
            )
        )
    }

    func attach(
        to runLoop: CFRunLoop,
        clock: @escaping @Sendable () -> UInt64,
        handler: @escaping @Sendable (ObservedHIDEvent) -> Void
    ) throws -> Bool {
        lock.withLock { state in
            guard state.attachReturnsSuccess else {
                return false
            }
            state.clock = clock
            state.handler = handler
            state.isEnabled = true
            return true
        }
    }

    var isTapEnabled: Bool {
        lock.withLock { $0.isEnabled }
    }

    func setTapEnabled(_ enabled: Bool) {
        lock.withLock { state in
            state.isEnabled = enabled
            state.enableTransitionHistory.append(enabled)
        }
    }

    func detach(from runLoop: CFRunLoop) {
        lock.withLock { state in
            state.detachCount += 1
            state.handler = nil
        }
    }

    var detachCount: Int {
        lock.withLock { $0.detachCount }
    }

    var enableTransitionHistory: [Bool] {
        lock.withLock { $0.enableTransitionHistory }
    }

    func simulateSystemTapDisableWithoutNotification() {
        lock.withLock { state in
            state.isEnabled = false
        }
    }

    private struct TapEmitSnapshot: Sendable {
        let handler: (@Sendable (ObservedHIDEvent) -> Void)?
        let ticks: UInt64
    }

    func emit(_ kind: ObservedHIDEvent.Kind, userData: Int64 = 0) {
        let snapshot: TapEmitSnapshot = lock.withLock { state in
            if case .tapDisabledByTimeout = kind {
                state.isEnabled = false
            } else if case .tapDisabledByUserInput = kind {
                state.isEnabled = false
            }
            let ticks = state.clock?() ?? MonotonicTime.nowTicks()
            return TapEmitSnapshot(handler: state.handler, ticks: ticks)
        }

        snapshot.handler?(
            ObservedHIDEvent(
                kind: kind,
                eventSourceUserData: userData,
                observedAtContinuousTicks: snapshot.ticks
            )
        )
    }
}

private final class SimulatedFallbackMonitorBackend: FallbackHIDMonitorBackend, Sendable {
    private struct State: Sendable {
        var started: Bool = false
        var stopCount: Int = 0
        var primaryDisplayHeightProvider: (@Sendable () -> CGFloat)?
        var clock: (@Sendable () -> UInt64)?
        var handler: (@Sendable (ObservedHIDEvent) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func start(
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat,
        clock: @escaping @Sendable () -> UInt64,
        handler: @escaping @Sendable (ObservedHIDEvent) -> Void
    ) throws -> Bool {
        lock.withLock { state in
            state.started = true
            state.primaryDisplayHeightProvider = primaryDisplayHeightProvider
            state.clock = clock
            state.handler = handler
            return true
        }
    }

    func stop() {
        lock.withLock { state in
            state.started = false
            state.stopCount += 1
            state.handler = nil
        }
    }

    var isStarted: Bool {
        lock.withLock { $0.started }
    }

    private struct FallbackClickSnapshot: Sendable {
        let height: CGFloat
        let ticks: UInt64
        let handler: (@Sendable (ObservedHIDEvent) -> Void)?
    }

    func emitAppKitClick(appKitScreenPt: CGPoint, isLocalSkydiveWindow: Bool = false) {
        let snapshot: FallbackClickSnapshot? = lock.withLock { state in
            guard let heightProvider = state.primaryDisplayHeightProvider,
                  let clock = state.clock else {
                return nil
            }
            return FallbackClickSnapshot(
                height: heightProvider(),
                ticks: clock(),
                handler: state.handler
            )
        }

        guard let snapshot else {
            return
        }
        let quartzPt = AbortController.quartzPointFromAppKitFallback(
            appKitScreenPoint: appKitScreenPt,
            primaryDisplayHeightPt: snapshot.height
        )
        snapshot.handler?(
            ObservedHIDEvent(
                kind: .pointerButtonDown(quartzPointPt: quartzPt, buttonNumber: 0),
                eventSourceUserData: 0,
                observedAtContinuousTicks: snapshot.ticks,
                isLocalSkydiveWindowEvent: isLocalSkydiveWindow
            )
        )
    }
}

// MARK: - AbortControllerCutoffTests

final class AbortControllerCutoffTests: XCTestCase {
    func testSyntheticEventNonceInvariantsAndSyntheticEventExemption() {
        // Random session nonces are non-zero 64-bit values and preserve high-bit patterns across CGEvent.
        for _ in 0..<32 {
            let randomNonce = SyntheticEventNonce()
            XCTAssertNotEqual(randomNonce.rawValue, 0)
            XCTAssertFalse(randomNonce.matches(eventSourceUserData: 0))
        }

        let highBitNonce = SyntheticEventNonce(rawValue: 0xFEDC_BA98_7654_3211)
        guard let cgEvent = CGEvent(
            mouseEventSource: CGEventSource(stateID: .privateState),
            mouseType: .leftMouseDown,
            mouseCursorPosition: CGPoint(x: 320, y: 240),
            mouseButton: .left
        ) else {
            XCTFail("Expected in-memory CGEvent allocation to succeed")
            return
        }
        XCTAssertFalse(highBitNonce.matches(cgEvent))
        highBitNonce.stamp(cgEvent)
        XCTAssertTrue(highBitNonce.matches(cgEvent))

        // Synthetic events on AbortController never trigger takeover and record continuous ticks.
        let clock = ManualTickClock()
        let controller = AbortController(
            syntheticEventNonce: highBitNonce,
            eventTapBackend: SimulatedEventTapBackend(),
            fallbackMonitorBackend: SimulatedFallbackMonitorBackend(),
            clock: { clock.nowTicks() },
            cursorLocationProvider: { CGPoint(x: 100, y: 100) }
        )
        controller.setActingState(true)
        let token = controller.issueToken(isSessionActing: true)

        let tSynthetic = clock.advance(milliseconds: 5)
        let syntheticResult = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerButtonDown(quartzPointPt: CGPoint(x: 300, y: 500), buttonNumber: 0),
                eventSourceUserData: highBitNonce.eventSourceUserDataValue,
                observedAtContinuousTicks: tSynthetic
            )
        )
        XCTAssertNil(syntheticResult)
        XCTAssertFalse(token.isAborted)
        XCTAssertEqual(controller.observedSyntheticEventTicks(after: tSynthetic - 1), [tSynthetic])
        XCTAssertEqual(controller.drainObservedSyntheticEventTicks(), [tSynthetic])
        XCTAssertTrue(controller.observedSyntheticEventTicks(after: 0).isEmpty)
    }

    func testPhysicalTakeoverCutsOffUnderM5aBudgetAndMulticastsEvents() async {
        let clock = ManualTickClock()
        let nonce = SyntheticEventNonce(rawValue: 0x1234_5678_9ABC_DEF0)
        let controller = AbortController(
            syntheticEventNonce: nonce,
            ownSurfaceSnapshot: OwnSurfaceSnapshot(hudRectQuartzPt: CGRect(x: 460, y: 20, width: 520, height: 140)),
            eventTapBackend: SimulatedEventTapBackend(),
            fallbackMonitorBackend: SimulatedFallbackMonitorBackend(),
            clock: { clock.nowTicks() },
            cursorLocationProvider: { CGPoint(x: 400, y: 600) }
        )

        // Two concurrent subscribers (mirroring SessionCoordinator + T4Runner).
        var streamIteratorA = controller.events.makeAsyncIterator()
        var streamIteratorB = controller.events.makeAsyncIterator()

        // Physical pointer movement while NOT acting never triggers takeover.
        let idleMove = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerMoved(quartzPointPt: CGPoint(x: 400, y: 700)),
                observedAtContinuousTicks: clock.nowTicks()
            )
        )
        XCTAssertNil(idleMove)

        // Enter .acting and inject T4a physical drag outside HUD.
        controller.setActingState(true)
        let token = controller.issueToken(isSessionActing: true)
        let epochBefore = controller.currentEpoch()

        let triggerTicks = clock.advance(milliseconds: 10)
        _ = clock.advance(microseconds: 40) // 0.04 ms simulated cutoff overhead (<= 10 ms M5a gate).

        let abortEvent = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerDragged(quartzPointPt: CGPoint(x: 440, y: 600), buttonNumber: 0),
                eventSourceUserData: 0,
                observedAtContinuousTicks: triggerTicks
            )
        )

        XCTAssertNotNil(abortEvent)
        XCTAssertTrue(token.isAborted)
        XCTAssertEqual(controller.currentEpoch(), epochBefore + 1)
        XCTAssertEqual(abortEvent?.branch, .nonSkydiveTakeover)
        XCTAssertEqual(abortEvent?.resultingSessionState, .paused(.manualTakeover))
        XCTAssertLessThanOrEqual(abortEvent?.cutoffLatencyMs ?? 999, 10.0)

        let deliveredA = await streamIteratorA.next()
        let deliveredB = await streamIteratorB.next()
        XCTAssertEqual(deliveredA, abortEvent)
        XCTAssertEqual(deliveredB, abortEvent)
    }

    func testOwnSurfaceExemptionComposerFocusAndConvergingHUDStopPrecedence() {
        let clock = ManualTickClock()
        let hudRect = CGRect(x: 460, y: 20, width: 520, height: 140)
        let controller = AbortController(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0xAABB_CCDD_EEFF_0011),
            ownSurfaceSnapshot: OwnSurfaceSnapshot(
                hudRectQuartzPt: hudRect,
                isComposerFocused: true
            ),
            eventTapBackend: SimulatedEventTapBackend(),
            fallbackMonitorBackend: SimulatedFallbackMonitorBackend(),
            clock: { clock.nowTicks() },
            cursorLocationProvider: { CGPoint(x: 500, y: 400) }
        )

        controller.setActingState(true)
        let token = controller.issueToken(isSessionActing: true)

        // 1. Non-Esc keystroke while composer is focused does NOT trigger manualTakeover.
        let composerKey = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .keyDown(keyCode: 0x00, isAutorepeat: false),
                observedAtContinuousTicks: clock.advance(milliseconds: 10)
            )
        )
        XCTAssertNil(composerKey)
        XCTAssertFalse(token.isAborted)

        // 2. T4b: >= 24 pt converging Quartz move toward HUD freezes motor without firing takeover.
        let converge1 = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerMoved(quartzPointPt: CGPoint(x: 500, y: 370)),
                observedAtContinuousTicks: clock.advance(milliseconds: 20)
            )
        )
        XCTAssertNil(converge1)
        XCTAssertTrue(controller.isMotorFrozenByConvergence)
        XCTAssertFalse(token.isAborted)

        // Enter HUD at (950, 70) and click Stop button inside HUD.
        let enterHUD = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerMoved(quartzPointPt: CGPoint(x: 950, y: 70)),
                observedAtContinuousTicks: clock.advance(milliseconds: 30)
            )
        )
        XCTAssertNil(enterHUD)
        XCTAssertTrue(controller.isMotorFrozenByConvergence)

        let hudStopMouseDown = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerButtonDown(quartzPointPt: CGPoint(x: 950, y: 70), buttonNumber: 0),
                observedAtContinuousTicks: clock.advance(milliseconds: 5)
            )
        )
        XCTAssertNil(hudStopMouseDown, "Click inside own HUD rect must not classify as manualTakeover")
        XCTAssertFalse(token.isAborted)

        // HUD Stop action invokes triggerExplicitStop(.ownSurfaceHUDStop).
        let stopEvent = controller.triggerExplicitStop(branch: .ownSurfaceHUDStop)
        XCTAssertTrue(token.isAborted)
        XCTAssertFalse(controller.isMotorFrozenByConvergence)
        XCTAssertEqual(stopEvent.branch, .ownSurfaceHUDStop)
        XCTAssertEqual(stopEvent.resultingSessionState, .stopped)
    }

    func testEscDoublePressViaAbortControllerMatchesT4cContract() {
        let clock = ManualTickClock()
        let controller = AbortController(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x9988_7766_5544_3322),
            eventTapBackend: SimulatedEventTapBackend(),
            fallbackMonitorBackend: SimulatedFallbackMonitorBackend(),
            clock: { clock.nowTicks() },
            cursorLocationProvider: { CGPoint(x: 300, y: 300) }
        )
        controller.setActingState(true)
        let token = controller.issueToken(isSessionActing: true)

        // Esc #1 keyDown + keyUp leaves session acting and token valid.
        let esc1Down = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .keyDown(keyCode: EscDoublePressDetector.escapeKeyCode, isAutorepeat: false),
                observedAtContinuousTicks: clock.nowTicks()
            )
        )
        XCTAssertNil(esc1Down)
        XCTAssertFalse(token.isAborted)

        let esc1Up = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .keyUp(keyCode: EscDoublePressDetector.escapeKeyCode),
                observedAtContinuousTicks: clock.advance(milliseconds: 30)
            )
        )
        XCTAssertNil(esc1Up)
        XCTAssertFalse(token.isAborted)

        // Esc #2 at +400 ms cuts off immediately with esc_double_press.
        let tEsc2 = clock.advance(milliseconds: 370)
        let esc2Down = controller.processObservedEvent(
            ObservedHIDEvent(
                kind: .keyDown(keyCode: EscDoublePressDetector.escapeKeyCode, isAutorepeat: false),
                observedAtContinuousTicks: tEsc2
            )
        )
        XCTAssertNotNil(esc2Down)
        XCTAssertTrue(token.isAborted)
        XCTAssertEqual(esc2Down?.branch, .escDoublePress)
        XCTAssertEqual(esc2Down?.resultingSessionState, .stopped)
    }

    func testDedicatedRunLoopTapAutoReenableAndWatchdogRecovery() throws {
        XCTAssertEqual(AbortController.defaultWatchdogIntervalSeconds, 0.500, accuracy: 0.0001)

        let simulatedTap = SimulatedEventTapBackend(attachReturnsSuccess: true)
        let controller = AbortController(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x1111_2222_3333_4444),
            eventTapBackend: simulatedTap,
            fallbackMonitorBackend: SimulatedFallbackMonitorBackend(),
            watchdogIntervalSeconds: 0.030,
            convergencePollIntervalSeconds: 0.015,
            cursorLocationProvider: { CGPoint(x: 200, y: 200) }
        )

        try controller.start()
        defer { controller.stop() }
        XCTAssertEqual(controller.monitoringMode, .cgEventTap)
        XCTAssertTrue(simulatedTap.isTapEnabled)

        // 1. Immediate (< 1 ms) auto-reenable on .tapDisabledByTimeout and .tapDisabledByUserInput.
        let beforeTimeoutTicks = MonotonicTime.nowTicks()
        simulatedTap.emit(.tapDisabledByTimeout)
        let afterTimeoutTicks = MonotonicTime.nowTicks()
        XCTAssertTrue(simulatedTap.isTapEnabled)
        XCTAssertEqual(controller.tapAutoReenableCount, 1)
        XCTAssertLessThan(
            MonotonicTime.elapsedMilliseconds(from: beforeTimeoutTicks, to: afterTimeoutTicks),
            1.0
        )

        simulatedTap.emit(.tapDisabledByUserInput)
        XCTAssertTrue(simulatedTap.isTapEnabled)
        XCTAssertEqual(controller.tapAutoReenableCount, 2)

        // 2. Watchdog timer reenables silently disabled tap on the dedicated CFRunLoop thread.
        simulatedTap.simulateSystemTapDisableWithoutNotification()
        XCTAssertFalse(simulatedTap.isTapEnabled)

        let deadline = Date().addingTimeInterval(0.5)
        while !simulatedTap.isTapEnabled && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.010)
        }
        XCTAssertTrue(simulatedTap.isTapEnabled)
        XCTAssertGreaterThanOrEqual(controller.watchdogReenableCount, 1)

        controller.stop()
        XCTAssertEqual(controller.monitoringMode, .stopped)
    }

    func testNSEventFallbackConvertsAppKitCoordinatesThroughQuartzScreenGeometry() throws {
        let primaryHeightPt: CGFloat = 1080
        // Top-anchored HUD in AppKit (+Y up from bottom-left): y = 920..1060 -> Quartz y = 20..160.
        let hudAppKitRect = CGRect(x: 460, y: 920, width: 520, height: 140)
        let hudQuartzRect = QuartzScreenGeometry.quartzRect(
            fromAppKit: hudAppKitRect,
            primaryScreenHeightPt: primaryHeightPt
        )
        XCTAssertEqual(hudQuartzRect, CGRect(x: 460, y: 20, width: 520, height: 140))

        let unavailableTap = SimulatedEventTapBackend(attachReturnsSuccess: false)
        let fallbackBackend = SimulatedFallbackMonitorBackend()
        let clock = ManualTickClock()

        let controller = AbortController(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x5555_6666_7777_8888),
            ownSurfaceSnapshot: OwnSurfaceSnapshot(hudRectQuartzPt: hudQuartzRect),
            eventTapBackend: unavailableTap,
            fallbackMonitorBackend: fallbackBackend,
            clock: { clock.nowTicks() },
            primaryDisplayHeightProvider: { primaryHeightPt },
            cursorLocationProvider: { CGPoint(x: 500, y: 500) }
        )

        try controller.start()
        defer { controller.stop() }
        XCTAssertEqual(controller.monitoringMode, .nsEventFallback)
        XCTAssertTrue(fallbackBackend.isStarted)

        controller.setActingState(true)
        let token = controller.issueToken(isSessionActing: true)

        // AppKit point (500, 1000) -> Quartz (500, 80), inside HUD -> exempt from takeover.
        fallbackBackend.emitAppKitClick(appKitScreenPt: CGPoint(x: 500, y: 1000))
        XCTAssertFalse(token.isAborted)

        // AppKit point (500, 120) -> Quartz (500, 960), outside HUD -> triggers manualTakeover.
        _ = clock.advance(milliseconds: 10)
        fallbackBackend.emitAppKitClick(appKitScreenPt: CGPoint(x: 500, y: 120))
        XCTAssertTrue(token.isAborted)
    }

    func testR9A5OnAbortCallbacksReenteringAbortControllerDoNotDeadlock() {
        // 1. Direct AbortEpochSource.bumpEpochDeferringCallbacks() advances epoch BEFORE invokeCallbacks runs.
        let source = AbortEpochSource(initialEpoch: 10)
        let token = source.issueToken(isSessionActing: true)
        let callbackEpochLock = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        token.onAbort {
            callbackEpochLock.withLock { $0 = source.currentEpoch }
        }
        let deferred = source.bumpEpochDeferringCallbacks()
        XCTAssertEqual(deferred.newEpoch, 11)
        XCTAssertEqual(source.currentEpoch, 11)
        XCTAssertNil(callbackEpochLock.withLock { $0 }, "Callbacks must not execute until invokeCallbacks() is called")
        deferred.invokeCallbacks()
        XCTAssertEqual(callbackEpochLock.withLock { $0 }, 11)

        // 2. Real AbortController: onAbort re-entering latestExternalAbortEpoch() and setActingState(false)
        // during both bumpEpochSilently() and triggerExplicitStop(...) must complete cleanly without deadlock.
        let controller = AbortController(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x0909_A5A5_1111_2222),
            cursorLocationProvider: { CGPoint(x: 100, y: 100) }
        )

        controller.setActingState(true)
        let silentToken = controller.issueToken(isSessionActing: true)
        let silentCallbackSawEpoch = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        let silentCallbackFired = OSAllocatedUnfairLock<Bool>(initialState: false)
        silentToken.onAbort {
            let ext = controller.latestExternalAbortEpoch()
            controller.setActingState(false)
            silentCallbackSawEpoch.withLock { $0 = ext }
            silentCallbackFired.withLock { $0 = true }
        }
        _ = controller.bumpEpochSilently()
        XCTAssertTrue(silentCallbackFired.withLock { $0 })
        XCTAssertEqual(silentCallbackSawEpoch.withLock { $0 }, 0)

        controller.setActingState(true)
        let stopToken = controller.issueToken(isSessionActing: true)
        let stopCallbackSawEpoch = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
        let stopCallbackFired = OSAllocatedUnfairLock<Bool>(initialState: false)
        stopToken.onAbort {
            let ext = controller.latestExternalAbortEpoch()
            controller.setActingState(false)
            stopCallbackSawEpoch.withLock { $0 = ext }
            stopCallbackFired.withLock { $0 = true }
        }
        let stopEvent = controller.triggerExplicitStop(branch: .ownSurfaceHUDStop)
        XCTAssertTrue(stopCallbackFired.withLock { $0 })
        XCTAssertEqual(stopCallbackSawEpoch.withLock { $0 }, stopEvent.newEpoch)
    }

    func testR15B4MotorFreezeGateRejectsStaleGenerationUnfreeze() async {
        let gate = MotorFreezeGate()
        let epochSource = AbortEpochSource()
        let token = epochSource.issueToken(isSessionActing: true)

        gate.setFrozen(true, generation: 2)
        XCTAssertTrue(gate.isFrozen)

        let waiterFinished = OSAllocatedUnfairLock<Bool>(initialState: false)
        let waiterTask = Task {
            await gate.waitUntilUnfrozenOrAborted(abortToken: token)
            waiterFinished.withLock { $0 = true }
        }

        // Give waiter a moment to suspend on the gate.
        for _ in 0..<10 {
            await Task.yield()
        }

        // Stale (1) and equal (2) generations must NOT unfreeze or wake waiters.
        gate.setFrozen(false, generation: 1)
        XCTAssertTrue(gate.isFrozen)
        gate.setFrozen(false, generation: 2)
        XCTAssertTrue(gate.isFrozen)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(waiterFinished.withLock { $0 })

        // Newer generation (3) unfreezes and wakes the suspended waiter.
        gate.setFrozen(false, generation: 3)
        XCTAssertFalse(gate.isFrozen)
        await waiterTask.value
        XCTAssertTrue(waiterFinished.withLock { $0 })
    }

    func testR15B4AbortControllerStaleSetActingStateUnfreezeCannotOverrideNewerConvergenceFreeze() {
        let clock = ManualTickClock()
        let hudRect = CGRect(x: 460, y: 20, width: 520, height: 140)
        let controller = AbortController(
            syntheticEventNonce: SyntheticEventNonce(rawValue: 0x15B4_0000_0000_0001),
            ownSurfaceSnapshot: OwnSurfaceSnapshot(hudRectQuartzPt: hudRect),
            eventTapBackend: SimulatedEventTapBackend(),
            fallbackMonitorBackend: SimulatedFallbackMonitorBackend(),
            clock: { clock.nowTicks() },
            cursorLocationProvider: { CGPoint(x: 500, y: 400) }
        )

        let hookRan = OSAllocatedUnfairLock<Bool>(initialState: false)
        let convergenceReturnedNil = OSAllocatedUnfairLock<Bool>(initialState: false)
        controller.setBeforeApplyingFreezeForTesting {
            hookRan.withLock { $0 = true }
            let result = controller.processObservedEvent(
                ObservedHIDEvent(
                    kind: .pointerMoved(quartzPointPt: CGPoint(x: 500, y: 370)),
                    observedAtContinuousTicks: clock.advance(milliseconds: 20)
                )
            )
            convergenceReturnedNil.withLock { $0 = (result == nil) }
        }

        controller.setActingState(true)
        XCTAssertTrue(hookRan.withLock { $0 })
        XCTAssertTrue(convergenceReturnedNil.withLock { $0 })
        XCTAssertTrue(controller.motorFreezeGate.isFrozen, "Stale setActingState(true) unfreeze must not override newer convergence freeze")
        XCTAssertTrue(controller.isMotorFrozenByConvergence)

        // Subsequent newer unfreeze clears the freeze cleanly.
        controller.setActingState(false)
        XCTAssertFalse(controller.motorFreezeGate.isFrozen)
    }

    func testR16A3SharedNonceAbortControllersAndWraparoundUseMonotonicGateGenerations() {
        // 1. Two AbortController instances sharing the same nonce share one MotorFreezeGate and monotonic allocator.
        let sharedNonce = SyntheticEventNonce(rawValue: 0x16A3_0000_0000_0001)
        let clock = ManualTickClock()
        let hudRect = CGRect(x: 460, y: 20, width: 520, height: 140)
        let controllerA = AbortController(
            syntheticEventNonce: sharedNonce,
            ownSurfaceSnapshot: OwnSurfaceSnapshot(hudRectQuartzPt: hudRect),
            eventTapBackend: SimulatedEventTapBackend(),
            fallbackMonitorBackend: SimulatedFallbackMonitorBackend(),
            clock: { clock.nowTicks() },
            cursorLocationProvider: { CGPoint(x: 500, y: 400) }
        )
        let controllerB = AbortController(
            syntheticEventNonce: sharedNonce,
            ownSurfaceSnapshot: OwnSurfaceSnapshot(hudRectQuartzPt: hudRect),
            eventTapBackend: SimulatedEventTapBackend(),
            fallbackMonitorBackend: SimulatedFallbackMonitorBackend(),
            clock: { clock.nowTicks() },
            cursorLocationProvider: { CGPoint(x: 500, y: 400) }
        )
        XCTAssertTrue(controllerA.motorFreezeGate === controllerB.motorFreezeGate)

        // Advance controllerA several generations ahead.
        for _ in 0..<5 {
            controllerA.setActingState(true)
            controllerA.setActingState(false)
        }
        // controllerB must still apply its freeze and unfreeze cleanly on the shared gate.
        controllerB.setActingState(true)
        let convergeB = controllerB.processObservedEvent(
            ObservedHIDEvent(
                kind: .pointerMoved(quartzPointPt: CGPoint(x: 500, y: 370)),
                observedAtContinuousTicks: clock.advance(milliseconds: 20)
            )
        )
        XCTAssertNil(convergeB)
        XCTAssertTrue(controllerB.isMotorFrozenByConvergence)
        XCTAssertTrue(controllerA.motorFreezeGate.isFrozen)
        controllerB.setActingState(false)
        XCTAssertFalse(controllerB.motorFreezeGate.isFrozen)

        // A stale controllerA.setActingState(true) unfreeze must not override a newer freeze from controllerB.
        controllerB.setActingState(true)
        let hookRan = OSAllocatedUnfairLock<Bool>(initialState: false)
        controllerA.setBeforeApplyingFreezeForTesting {
            hookRan.withLock { $0 = true }
            let res = controllerB.processObservedEvent(
                ObservedHIDEvent(
                    kind: .pointerMoved(quartzPointPt: CGPoint(x: 500, y: 370)),
                    observedAtContinuousTicks: clock.advance(milliseconds: 20)
                )
            )
            XCTAssertNil(res)
        }
        controllerA.setActingState(true)
        XCTAssertTrue(hookRan.withLock { $0 })
        XCTAssertTrue(controllerB.motorFreezeGate.isFrozen)
        controllerB.setActingState(false)
        XCTAssertFalse(controllerB.motorFreezeGate.isFrozen)

        // 2. MotorFreezeGate handles UInt64.max -> 0 -> 1 wraparound with wrap-safe signed delta checks.
        let gate = MotorFreezeGate()
        gate.setGenerationForTesting(UInt64.max - 1)
        let genMax = gate.allocateGeneration()
        let genZero = gate.allocateGeneration()
        let genOne = gate.allocateGeneration()
        XCTAssertEqual(genMax, UInt64.max)
        XCTAssertEqual(genZero, 0)
        XCTAssertEqual(genOne, 1)

        // Applying genZero succeeds after UInt64.max - 1.
        gate.setFrozen(true, generation: genZero)
        XCTAssertTrue(gate.isFrozen)

        // Stale UInt64.max and duplicate 0 are rejected after 0.
        gate.setFrozen(false, generation: genMax)
        XCTAssertTrue(gate.isFrozen)
        gate.setFrozen(false, generation: genZero)
        XCTAssertTrue(gate.isFrozen)

        // Newer genOne is accepted.
        gate.setFrozen(false, generation: genOne)
        XCTAssertFalse(gate.isFrozen)

        // Unversioned setFrozen(true) advances nextGeneration & latestAppliedGeneration so genOne is rejected.
        gate.setFrozen(true)
        XCTAssertTrue(gate.isFrozen)
        gate.setFrozen(false, generation: genOne)
        XCTAssertTrue(gate.isFrozen)
        let genAfterUnversioned = gate.allocateGeneration()
        gate.setFrozen(false, generation: genAfterUnversioned)
        XCTAssertFalse(gate.isFrozen)
    }

    func testMotorFreezeGateIgnoresSecondaryOnlyAbortOnCompositeToken() {
        let gate = MotorFreezeGate()
        let primarySource = AbortEpochSource()
        let secondarySource = AbortEpochSource()
        let primaryToken = primarySource.issueToken(isSessionActing: true)
        let secondaryToken = secondarySource.issueToken(isSessionActing: true)
        let composite = primaryToken.linked(with: secondaryToken)

        gate.recordAbortBranch(.escDoublePress, forExpiredEpoch: primaryToken.epoch)
        secondarySource.bumpEpoch()
        XCTAssertTrue(composite.isAborted)
        XCTAssertFalse(composite.isPrimaryAborted)
        XCTAssertNil(gate.abortBranch(for: composite))

        primarySource.bumpEpoch()
        XCTAssertTrue(composite.isPrimaryAborted)
        XCTAssertEqual(gate.abortBranch(for: composite), .escDoublePress)
    }
}
