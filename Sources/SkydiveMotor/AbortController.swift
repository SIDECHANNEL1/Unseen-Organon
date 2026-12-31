import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import SkydiveCore
import os

// MARK: - Observed HID Event & Testable Monitor Seams

public struct ObservedHIDEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case tapDisabledByTimeout
        case tapDisabledByUserInput
        case pointerMoved(quartzPointPt: CGPoint)
        case pointerButtonDown(quartzPointPt: CGPoint, buttonNumber: Int)
        case pointerButtonUp(quartzPointPt: CGPoint, buttonNumber: Int)
        case pointerDragged(quartzPointPt: CGPoint, buttonNumber: Int)
        case scrollWheel(quartzPointPt: CGPoint)
        case keyDown(keyCode: UInt16, isAutorepeat: Bool)
        case keyUp(keyCode: UInt16)
    }

    public var kind: Kind
    public var eventSourceUserData: Int64
    public var observedAtContinuousTicks: UInt64
    public var isLocalSkydiveWindowEvent: Bool

    public init(
        kind: Kind,
        eventSourceUserData: Int64 = 0,
        observedAtContinuousTicks: UInt64,
        isLocalSkydiveWindowEvent: Bool = false
    ) {
        self.kind = kind
        self.eventSourceUserData = eventSourceUserData
        self.observedAtContinuousTicks = observedAtContinuousTicks
        self.isLocalSkydiveWindowEvent = isLocalSkydiveWindowEvent
    }

    public var quartzPointPt: CGPoint? {
        switch kind {
        case .pointerMoved(let pt),
             .pointerButtonDown(let pt, _),
             .pointerButtonUp(let pt, _),
             .pointerDragged(let pt, _),
             .scrollWheel(let pt):
            return pt
        case .tapDisabledByTimeout,
             .tapDisabledByUserInput,
             .keyDown,
             .keyUp:
            return nil
        }
    }
}

public protocol EventTapBackend: Sendable {
    func attach(
        to runLoop: CFRunLoop,
        clock: @escaping @Sendable () -> UInt64,
        handler: @escaping @Sendable (ObservedHIDEvent) -> Void
    ) throws -> Bool
    var isTapEnabled: Bool { get }
    func setTapEnabled(_ enabled: Bool)
    func detach(from runLoop: CFRunLoop)
}

public protocol FallbackHIDMonitorBackend: Sendable {
    func start(
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat,
        clock: @escaping @Sendable () -> UInt64,
        handler: @escaping @Sendable (ObservedHIDEvent) -> Void
    ) throws -> Bool
    func stop()
}

// MARK: - AbortController

/// High-priority physical interruption, own-surface exemption, `Esc×2`, adaptive HUD convergence,
/// and `M5a` hard local cutoff controller (`DESIGN.md` §4.9).
public final class AbortController: AbortControlling, Sendable {
    public enum MonitoringMode: String, Sendable, Equatable {
        case stopped
        case cgEventTap
        case nsEventFallback
    }

    public static let defaultWatchdogIntervalSeconds: TimeInterval = 0.500
    public static let defaultConvergencePollIntervalSeconds: TimeInterval = 0.020
    private static let maxRecordedSyntheticTicks = 4_096

    private struct DecisionState: Sendable {
        var isActing: Bool = false
        var activePressStartedOnOwnSurface: Bool = false
        var activePressStartedOnHUDStopButton: Bool = false
        var hudStopButtonRectQuartzPt: CGRect? = nil
        var escDetector: EscDoublePressDetector
        var convergenceTracker: HUDConvergenceTracker
        var tapAutoReenableCount: Int = 0
        var watchdogReenableCount: Int = 0
        var monitoringMode: MonitoringMode = .stopped
        var observedSyntheticTicks: [UInt64] = []
        var latestBroadcastAbortEpoch: UInt64 = 0
        var latestHardStopBroadcastEpoch: UInt64 = 0
        var beforeApplyingFreezeForTesting: (@Sendable () -> Void)? = nil
    }

    private struct SubscriberTable: Sendable {
        var continuations: [UUID: AsyncStream<AbortEvent>.Continuation] = [:]
        var bufferedBeforeFirstSubscriber: [AbortEvent] = []
    }

    private final class RunLoopRuntimeState: @unchecked Sendable {
        var thread: Thread?
        var runLoop: CFRunLoop?
        var watchdogTimer: CFRunLoopTimer?
        var convergenceTimer: CFRunLoopTimer?
        var isUsingEventTap: Bool = false
        var isUsingFallbackMonitor: Bool = false
    }

    private struct UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value

        init(_ value: Value) {
            self.value = value
        }
    }

    private struct InstalledRunLoopHandles: @unchecked Sendable {
        let runLoop: CFRunLoop
        let watchdogTimer: CFRunLoopTimer?
        let convergenceTimer: CFRunLoopTimer?
        let isUsingEventTap: Bool
        let isUsingFallbackMonitor: Bool
    }

    private struct RunLoopTeardownSnapshot: @unchecked Sendable {
        let runLoop: CFRunLoop?
        let watchdogTimer: CFRunLoopTimer?
        let convergenceTimer: CFRunLoopTimer?
        let wasUsingTap: Bool
        let wasUsingFallback: Bool
    }

    private final class WeakControllerRef: @unchecked Sendable {
        weak var controller: AbortController?

        init(_ controller: AbortController) {
            self.controller = controller
        }
    }

    private final class StartupHandshakeBox: @unchecked Sendable {
        var mode: MonitoringMode = .stopped
        var startupError: (any Error)?
    }

    public let nonce: SyntheticEventNonce
    public let motorFreezeGate: MotorFreezeGate

    private let epochSource: AbortEpochSource
    private let ownSurfaceBox: OwnSurfaceBox
    private let eventTapBackend: any EventTapBackend
    private let fallbackMonitorBackend: any FallbackHIDMonitorBackend
    private let clock: @Sendable () -> UInt64
    private let primaryDisplayHeightProvider: @Sendable () -> CGFloat
    private let cursorLocationProvider: @Sendable () -> CGPoint?
    private let watchdogIntervalSeconds: TimeInterval
    private let convergencePollIntervalSeconds: TimeInterval

    private let stateLock: OSAllocatedUnfairLock<DecisionState>
    private let subscriberLock: OSAllocatedUnfairLock<SubscriberTable>
    private let runtimeLock: OSAllocatedUnfairLock<RunLoopRuntimeState>

    public init(
        syntheticEventNonce: SyntheticEventNonce = SyntheticEventNonce(),
        epochSource: AbortEpochSource = AbortEpochSource(),
        ownSurfaceSnapshot: OwnSurfaceSnapshot = .empty,
        motorFreezeGate: MotorFreezeGate? = nil,
        escWindowNanoseconds: UInt64 = EscDoublePressDetector.defaultWindowNanoseconds,
        convergenceTracker: HUDConvergenceTracker = HUDConvergenceTracker(),
        eventTapBackend: (any EventTapBackend)? = nil,
        fallbackMonitorBackend: (any FallbackHIDMonitorBackend)? = nil,
        watchdogIntervalSeconds: TimeInterval = AbortController.defaultWatchdogIntervalSeconds,
        convergencePollIntervalSeconds: TimeInterval = AbortController.defaultConvergencePollIntervalSeconds,
        clock: @escaping @Sendable () -> UInt64 = { MonotonicTime.nowTicks() },
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat = {
            CGDisplayBounds(CGMainDisplayID()).height
        },
        cursorLocationProvider: @escaping @Sendable () -> CGPoint? = {
            CGEvent(source: nil)?.location
        }
    ) {
        self.nonce = syntheticEventNonce
        self.epochSource = epochSource
        self.ownSurfaceBox = OwnSurfaceBox(initialSnapshot: ownSurfaceSnapshot)
        self.motorFreezeGate = motorFreezeGate ?? MotorFreezeRegistry.sharedGate(forNonce: syntheticEventNonce.rawValue)
        self.eventTapBackend = eventTapBackend ?? LiveCGEventTapBackend()
        self.fallbackMonitorBackend = fallbackMonitorBackend ?? LiveNSEventFallbackMonitorBackend()
        self.watchdogIntervalSeconds = max(0.005, watchdogIntervalSeconds)
        self.convergencePollIntervalSeconds = max(0.005, convergencePollIntervalSeconds)
        self.clock = clock
        self.primaryDisplayHeightProvider = primaryDisplayHeightProvider
        self.cursorLocationProvider = cursorLocationProvider

        let initialDecisionState = DecisionState(
            escDetector: EscDoublePressDetector(windowNanoseconds: escWindowNanoseconds),
            convergenceTracker: convergenceTracker
        )
        self.stateLock = OSAllocatedUnfairLock(initialState: initialDecisionState)
        self.subscriberLock = OSAllocatedUnfairLock(initialState: SubscriberTable())
        self.runtimeLock = OSAllocatedUnfairLock(initialState: RunLoopRuntimeState())
    }

    deinit {
        stop()
        let activeContinuations = subscriberLock.withLock { table -> [AsyncStream<AbortEvent>.Continuation] in
            let list = Array(table.continuations.values)
            table.continuations.removeAll()
            table.bufferedBeforeFirstSubscriber.removeAll()
            return list
        }
        for continuation in activeContinuations {
            continuation.finish()
        }
    }

    // MARK: - AbortControlling Conformance

    public var syntheticEventNonce: UInt64 {
        nonce.rawValue
    }

    public var events: AsyncStream<AbortEvent> {
        let subscriberID = UUID()
        return AsyncStream<AbortEvent>(bufferingPolicy: .unbounded) { [subscriberLock] continuation in
            let bufferedEvents: [AbortEvent] = subscriberLock.withLock { table in
                let shouldDrainInitialBuffer = table.continuations.isEmpty
                    && !table.bufferedBeforeFirstSubscriber.isEmpty
                table.continuations[subscriberID] = continuation
                if shouldDrainInitialBuffer {
                    let drained = table.bufferedBeforeFirstSubscriber
                    table.bufferedBeforeFirstSubscriber.removeAll()
                    return drained
                }
                return []
            }

            for event in bufferedEvents {
                continuation.yield(event)
            }

            continuation.onTermination = { _ in
                _ = subscriberLock.withLock { table in
                    table.continuations.removeValue(forKey: subscriberID)
                }
            }
        }
    }

    public func start() throws {
        let alreadyRunning = stateLock.withLock { $0.monitoringMode != .stopped }
        if alreadyRunning {
            return
        }

        let readySemaphore = DispatchSemaphore(value: 0)
        let handshake = StartupHandshakeBox()
        let weakSelf = WeakControllerRef(self)
        let watchdogSeconds = watchdogIntervalSeconds
        let convergenceSeconds = convergencePollIntervalSeconds

        let workerThread = Thread { [weakSelf, handshake, readySemaphore] in
            _ = Darwin.pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
            guard let currentRunLoop = CFRunLoopGetCurrent() else {
                readySemaphore.signal()
                return
            }

            guard let strongSelf = weakSelf.controller else {
                readySemaphore.signal()
                return
            }

            let tapInstalled: Bool
            let fallbackInstalled: Bool

            do {
                let attachedTap = try strongSelf.eventTapBackend.attach(
                    to: currentRunLoop,
                    clock: strongSelf.clock
                ) { [weakSelf] event in
                    weakSelf.controller?.processObservedEvent(event)
                }

                if attachedTap {
                    tapInstalled = true
                    fallbackInstalled = false
                } else {
                    tapInstalled = false
                    fallbackInstalled = try strongSelf.fallbackMonitorBackend.start(
                        primaryDisplayHeightProvider: strongSelf.primaryDisplayHeightProvider,
                        clock: strongSelf.clock
                    ) { [weakSelf] event in
                        weakSelf.controller?.processObservedEvent(event)
                    }
                }
            } catch {
                handshake.startupError = error
                readySemaphore.signal()
                return
            }

            let resolvedMode: MonitoringMode = tapInstalled ? .cgEventTap : .nsEventFallback
            handshake.mode = resolvedMode

            let now = CFAbsoluteTimeGetCurrent()
            let watchdogTimer = CFRunLoopTimerCreateWithHandler(
                nil,
                now + watchdogSeconds,
                watchdogSeconds,
                0,
                0
            ) { [weakSelf] _ in
                weakSelf.controller?.performWatchdogCheck()
            }

            let convergenceTimer = CFRunLoopTimerCreateWithHandler(
                nil,
                now + convergenceSeconds,
                convergenceSeconds,
                0,
                0
            ) { [weakSelf] _ in
                weakSelf.controller?.evaluateConvergenceTimeout()
            }

            if let watchdogTimer {
                CFRunLoopAddTimer(currentRunLoop, watchdogTimer, .commonModes)
            }
            if let convergenceTimer {
                CFRunLoopAddTimer(currentRunLoop, convergenceTimer, .commonModes)
            }

            let installedHandles = InstalledRunLoopHandles(
                runLoop: currentRunLoop,
                watchdogTimer: watchdogTimer,
                convergenceTimer: convergenceTimer,
                isUsingEventTap: tapInstalled,
                isUsingFallbackMonitor: fallbackInstalled
            )

            strongSelf.runtimeLock.withLock { runtime in
                runtime.runLoop = installedHandles.runLoop
                runtime.watchdogTimer = installedHandles.watchdogTimer
                runtime.convergenceTimer = installedHandles.convergenceTimer
                runtime.isUsingEventTap = installedHandles.isUsingEventTap
                runtime.isUsingFallbackMonitor = installedHandles.isUsingFallbackMonitor
            }

            strongSelf.stateLock.withLock { state in
                state.monitoringMode = resolvedMode
            }

            readySemaphore.signal()
            CFRunLoopRun()

            if let watchdogTimer {
                CFRunLoopTimerInvalidate(watchdogTimer)
            }
            if let convergenceTimer {
                CFRunLoopTimerInvalidate(convergenceTimer)
            }
            if tapInstalled {
                weakSelf.controller?.eventTapBackend.detach(from: currentRunLoop)
            }
        }

        workerThread.name = "app.skydive.motor.abort-runloop"
        workerThread.qualityOfService = .userInteractive

        let workerThreadBox = UncheckedSendableBox(workerThread)
        runtimeLock.withLock { runtime in
            runtime.thread = workerThreadBox.value
        }

        workerThread.start()
        readySemaphore.wait()

        if let startupError = handshake.startupError {
            runtimeLock.withLock { runtime in
                runtime.thread = nil
            }
            throw startupError
        }
    }

    public func stop() {
        let teardown: RunLoopTeardownSnapshot = runtimeLock.withLock { runtime in
            let snapshot = RunLoopTeardownSnapshot(
                runLoop: runtime.runLoop,
                watchdogTimer: runtime.watchdogTimer,
                convergenceTimer: runtime.convergenceTimer,
                wasUsingTap: runtime.isUsingEventTap,
                wasUsingFallback: runtime.isUsingFallbackMonitor
            )
            runtime.thread = nil
            runtime.runLoop = nil
            runtime.watchdogTimer = nil
            runtime.convergenceTimer = nil
            runtime.isUsingEventTap = false
            runtime.isUsingFallbackMonitor = false
            return snapshot
        }

        if teardown.wasUsingFallback {
            fallbackMonitorBackend.stop()
        }
        if let watchdogTimer = teardown.watchdogTimer {
            CFRunLoopTimerInvalidate(watchdogTimer)
        }
        if let convergenceTimer = teardown.convergenceTimer {
            CFRunLoopTimerInvalidate(convergenceTimer)
        }
        if let runLoop = teardown.runLoop {
            if teardown.wasUsingTap {
                eventTapBackend.detach(from: runLoop)
            }
            let runLoopBox = UncheckedSendableBox(runLoop)
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(runLoopBox.value)
            }
            CFRunLoopWakeUp(runLoop)
        }

        let freezeGeneration = stateLock.withLock { state -> UInt64 in
            state.monitoringMode = .stopped
            state.isActing = false
            state.activePressStartedOnOwnSurface = false
            state.activePressStartedOnHUDStopButton = false
            state.escDetector.reset()
            state.convergenceTracker.reset()
            return motorFreezeGate.allocateGeneration()
        }
        motorFreezeGate.setFrozen(false, generation: freezeGeneration)
    }

    public func currentEpoch() -> UInt64 {
        epochSource.currentEpoch
    }

    public func issueToken(isSessionActing: Bool = true) -> AbortToken {
        epochSource.issueToken(isSessionActing: isSessionActing)
    }

    internal func setBeforeApplyingFreezeForTesting(_ hook: (@Sendable () -> Void)?) {
        stateLock.withLock { state in
            state.beforeApplyingFreezeForTesting = hook
        }
    }

    public func setActingState(_ isActing: Bool) {
        let initialAnchor = isActing ? cursorLocationProvider() : nil
        let (freezeGeneration, hook) = stateLock.withLock { state -> (UInt64, (@Sendable () -> Void)?) in
            state.isActing = isActing
            state.activePressStartedOnOwnSurface = false
            state.activePressStartedOnHUDStopButton = false
            state.escDetector.reset()
            state.convergenceTracker.reset(anchorPointPt: initialAnchor)
            let gen = motorFreezeGate.allocateGeneration()
            let hook = state.beforeApplyingFreezeForTesting
            state.beforeApplyingFreezeForTesting = nil
            return (gen, hook)
        }
        hook?()
        motorFreezeGate.setFrozen(false, generation: freezeGeneration)
    }

    @discardableResult
    public func triggerExplicitStop(branch: AbortTriggerBranch) -> AbortEvent {
        let triggerTicks = clock()
        return executeHardCutoff(branch: branch, triggerAtTicks: triggerTicks).event
    }

    @discardableResult
    public func triggerExplicitStopWithPreEpoch(branch: AbortTriggerBranch) -> ExplicitStopCutoffResult {
        let triggerTicks = clock()
        return executeHardCutoff(branch: branch, triggerAtTicks: triggerTicks)
    }

    public var broadcastsOnSilentEpochBump: Bool { false }

    public func latestExternalAbortEpoch() -> UInt64 {
        stateLock.withLock { $0.latestBroadcastAbortEpoch }
    }

    public func latestHardStopAbortEpoch() -> UInt64 {
        stateLock.withLock { $0.latestHardStopBroadcastEpoch }
    }

    @discardableResult
    public func bumpEpochSilently() -> UInt64 {
        let (newEpoch, freezeGeneration, invokeCallbacks) = stateLock.withLock { state -> (UInt64, UInt64, @Sendable () -> Void) in
            state.isActing = false
            state.activePressStartedOnOwnSurface = false
            state.activePressStartedOnHUDStopButton = false
            state.escDetector.reset()
            state.convergenceTracker.reset()
            let gen = motorFreezeGate.allocateGeneration()
            let deferred = epochSource.bumpEpochDeferringCallbacks()
            return (deferred.newEpoch, gen, deferred.invokeCallbacks)
        }
        motorFreezeGate.setFrozen(false, generation: freezeGeneration)
        invokeCallbacks()
        return newEpoch
    }

    public func updateOwnSurfaces(_ snapshot: OwnSurfaceSnapshot) {
        ownSurfaceBox.write(snapshot)
    }

    public func updateHUDStopButtonRectQuartzPt(_ rectQuartzPt: CGRect?) {
        stateLock.withLock { state in
            state.hudStopButtonRectQuartzPt = rectQuartzPt
            if rectQuartzPt == nil {
                state.activePressStartedOnHUDStopButton = false
            }
        }
    }

    public var currentHUDStopButtonRectQuartzPt: CGRect? {
        stateLock.withLock { $0.hudStopButtonRectQuartzPt }
    }

    // MARK: - Diagnostics & Test Seam Inspection

    public var monitoringMode: MonitoringMode {
        stateLock.withLock { $0.monitoringMode }
    }

    public var tapAutoReenableCount: Int {
        stateLock.withLock { $0.tapAutoReenableCount }
    }

    public var watchdogReenableCount: Int {
        stateLock.withLock { $0.watchdogReenableCount }
    }

    public var isMotorFrozenByConvergence: Bool {
        motorFreezeGate.isFrozen
    }

    public var currentOwnSurfaces: OwnSurfaceSnapshot {
        ownSurfaceBox.read()
    }

    public func observedSyntheticEventTicks(after thresholdTicks: UInt64) -> [UInt64] {
        stateLock.withLock { state in
            state.observedSyntheticTicks.filter { $0 > thresholdTicks }
        }
    }

    public func drainObservedSyntheticEventTicks() -> [UInt64] {
        stateLock.withLock { state in
            let drained = state.observedSyntheticTicks
            state.observedSyntheticTicks.removeAll()
            return drained
        }
    }

    /// Converts an AppKit bottom-left screen coordinate into global top-left Quartz points
    /// exclusively through `QuartzScreenGeometry` using primary display height.
    public static func quartzPointFromAppKitFallback(
        appKitScreenPoint: CGPoint,
        primaryDisplayHeightPt: CGFloat
    ) -> CGPoint {
        QuartzScreenGeometry.quartzPoint(
            fromAppKit: appKitScreenPoint,
            primaryScreenHeightPt: primaryDisplayHeightPt
        )
    }

    public func performWatchdogCheck() {
        let shouldCheckTap = stateLock.withLock { $0.monitoringMode == .cgEventTap }
        guard shouldCheckTap else {
            return
        }
        if !eventTapBackend.isTapEnabled {
            eventTapBackend.setTapEnabled(true)
            stateLock.withLock { state in
                state.watchdogReenableCount += 1
            }
        }
    }

    private struct LockedCutoffTransition: Sendable {
        let branch: AbortTriggerBranch
        let newEpoch: UInt64
        let previousHardStopEpoch: UInt64
        let freezeGeneration: UInt64
        let invokeCallbacks: @Sendable () -> Void
    }

    @discardableResult
    public func evaluateConvergenceTimeout(atContinuousTicks explicitTicks: UInt64? = nil) -> AbortEvent? {
        let nowTicks = explicitTicks ?? clock()
        let ownSurfaces = ownSurfaceBox.read()

        enum TimeoutAction: Sendable {
            case none
            case setFrozen(Bool, generation: UInt64)
            case cutoff(LockedCutoffTransition)
        }

        let action: TimeoutAction = stateLock.withLock { state in
            guard state.isActing else {
                return .none
            }
            _ = state.escDetector.disarmIfExpired(atContinuousTicks: nowTicks)
            switch state.convergenceTracker.evaluateTimeout(
                atContinuousTicks: nowTicks,
                ownSurfaces: ownSurfaces
            ) {
            case .belowThreshold:
                return .none
            case .insideOwnSurface(let keepFrozen):
                return .setFrozen(keepFrozen, generation: motorFreezeGate.allocateGeneration())
            case .freezeWhileConverging:
                return .setFrozen(true, generation: motorFreezeGate.allocateGeneration())
            case .takeover:
                let locked = executeHardCutoffLocked(state: &state, branch: .nonSkydiveTakeover)
                return .cutoff(
                    LockedCutoffTransition(
                        branch: .nonSkydiveTakeover,
                        newEpoch: locked.newEpoch,
                        previousHardStopEpoch: locked.previousHardStopEpoch,
                        freezeGeneration: locked.freezeGeneration,
                        invokeCallbacks: locked.invokeCallbacks
                    )
                )
            }
        }

        switch action {
        case .none:
            return nil
        case .setFrozen(let frozen, let generation):
            motorFreezeGate.setFrozen(frozen, generation: generation)
            return nil
        case .cutoff(let transition):
            return finalizeHardCutoff(
                branch: transition.branch,
                triggerAtTicks: nowTicks,
                newEpoch: transition.newEpoch,
                previousHardStopEpoch: transition.previousHardStopEpoch,
                freezeGeneration: transition.freezeGeneration,
                invokeCallbacks: transition.invokeCallbacks
            ).event
        }
    }

    @discardableResult
    public func processObservedEvent(_ event: ObservedHIDEvent) -> AbortEvent? {
        // 1. Immediate (< 1 ms) event-tap timeout / user-input auto-reenable.
        switch event.kind {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            eventTapBackend.setTapEnabled(true)
            stateLock.withLock { state in
                state.tapAutoReenableCount += 1
            }
            return nil
        default:
            break
        }

        // 2. Ignore synthetic events tagged with this session's 64-bit nonce while logging ticks.
        if nonce.matches(eventSourceUserData: event.eventSourceUserData) {
            stateLock.withLock { state in
                if state.observedSyntheticTicks.count >= Self.maxRecordedSyntheticTicks {
                    state.observedSyntheticTicks.removeFirst(state.observedSyntheticTicks.count - (Self.maxRecordedSyntheticTicks - 1))
                }
                state.observedSyntheticTicks.append(event.observedAtContinuousTicks)
                if let syntheticPt = event.quartzPointPt {
                    state.convergenceTracker.recordSyntheticCursorPosition(syntheticPt)
                }
            }
            return nil
        }

        let ownSurfaces = ownSurfaceBox.read()

        enum PendingAction: Sendable {
            case none
            case setFrozen(Bool, generation: UInt64)
            case cutoff(LockedCutoffTransition)
        }

        @Sendable func triggerCutoffLocked(_ branch: AbortTriggerBranch, state: inout DecisionState) -> PendingAction {
            let locked = executeHardCutoffLocked(state: &state, branch: branch)
            return .cutoff(
                LockedCutoffTransition(
                    branch: branch,
                    newEpoch: locked.newEpoch,
                    previousHardStopEpoch: locked.previousHardStopEpoch,
                    freezeGeneration: locked.freezeGeneration,
                    invokeCallbacks: locked.invokeCallbacks
                )
            )
        }

        let action: PendingAction = stateLock.withLock { state in
            guard state.isActing else {
                return .none
            }

            switch event.kind {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                return .none

            case .keyDown(let keyCode, let isAutorepeat):
                if EscDoublePressDetector.isEscapeKeyCode(keyCode) {
                    let evaluation = state.escDetector.evaluateEscapeEvent(
                        isKeyDown: true,
                        isAutorepeat: isAutorepeat,
                        atContinuousTicks: event.observedAtContinuousTicks,
                        isActing: true
                    )
                    if case .triggeredSecondPressStop = evaluation {
                        return triggerCutoffLocked(.escDoublePress, state: &state)
                    }
                    return .none
                }

                // Non-Esc keystroke: exempt when composer is focused or inside Skydive's own key window.
                if ownSurfaces.isComposerFocused || event.isLocalSkydiveWindowEvent {
                    return .none
                }
                return triggerCutoffLocked(.nonSkydiveTakeover, state: &state)

            case .keyUp(let keyCode):
                if EscDoublePressDetector.isEscapeKeyCode(keyCode) {
                    _ = state.escDetector.evaluateEscapeEvent(
                        isKeyDown: false,
                        isAutorepeat: false,
                        atContinuousTicks: event.observedAtContinuousTicks,
                        isActing: true
                    )
                }
                return .none

            case .pointerButtonDown(let pt, let buttonNumber):
                if ownSurfaces.contains(quartzPointPt: pt) {
                    if buttonNumber == 0,
                       let stopRect = state.hudStopButtonRectQuartzPt,
                       !stopRect.isNull,
                       !stopRect.isEmpty,
                       stopRect.contains(pt) {
                        state.activePressStartedOnOwnSurface = false
                        state.activePressStartedOnHUDStopButton = false
                        return triggerCutoffLocked(.ownSurfaceHUDStop, state: &state)
                    }
                    state.activePressStartedOnOwnSurface = true
                    state.activePressStartedOnHUDStopButton = false
                    return .none
                }
                state.activePressStartedOnOwnSurface = false
                state.activePressStartedOnHUDStopButton = false
                return triggerCutoffLocked(.nonSkydiveTakeover, state: &state)

            case .pointerButtonUp(let pt, let buttonNumber):
                state.activePressStartedOnOwnSurface = false
                state.activePressStartedOnHUDStopButton = false
                if buttonNumber == 0,
                   ownSurfaces.contains(quartzPointPt: pt),
                   let stopRect = state.hudStopButtonRectQuartzPt,
                   !stopRect.isNull,
                   !stopRect.isEmpty,
                   stopRect.contains(pt) {
                    return triggerCutoffLocked(.ownSurfaceHUDStop, state: &state)
                }
                return .none

            case .pointerDragged(let pt, _):
                if state.activePressStartedOnOwnSurface || ownSurfaces.contains(quartzPointPt: pt) {
                    return .none
                }
                return triggerCutoffLocked(.nonSkydiveTakeover, state: &state)

            case .scrollWheel(let pt):
                if ownSurfaces.contains(quartzPointPt: pt) {
                    return .none
                }
                return triggerCutoffLocked(.nonSkydiveTakeover, state: &state)

            case .pointerMoved(let pt):
                switch state.convergenceTracker.evaluatePointerMove(
                    to: pt,
                    atContinuousTicks: event.observedAtContinuousTicks,
                    ownSurfaces: ownSurfaces
                ) {
                case .belowThreshold:
                    return .none
                case .insideOwnSurface(let keepFrozen):
                    return .setFrozen(keepFrozen, generation: motorFreezeGate.allocateGeneration())
                case .freezeWhileConverging:
                    return .setFrozen(true, generation: motorFreezeGate.allocateGeneration())
                case .takeover:
                    return triggerCutoffLocked(.nonSkydiveTakeover, state: &state)
                }
            }
        }

        switch action {
        case .none:
            return nil
        case .setFrozen(let frozen, let generation):
            motorFreezeGate.setFrozen(frozen, generation: generation)
            return nil
        case .cutoff(let transition):
            return finalizeHardCutoff(
                branch: transition.branch,
                triggerAtTicks: event.observedAtContinuousTicks,
                newEpoch: transition.newEpoch,
                previousHardStopEpoch: transition.previousHardStopEpoch,
                freezeGeneration: transition.freezeGeneration,
                invokeCallbacks: transition.invokeCallbacks
            ).event
        }
    }

    // MARK: - M5a Hard Local Cutoff

    private func executeHardCutoffLocked(
        state: inout DecisionState,
        branch: AbortTriggerBranch
    ) -> (newEpoch: UInt64, previousHardStopEpoch: UInt64, freezeGeneration: UInt64, invokeCallbacks: @Sendable () -> Void) {
        state.isActing = false
        state.activePressStartedOnOwnSurface = false
        state.activePressStartedOnHUDStopButton = false
        state.escDetector.reset()
        state.convergenceTracker.reset()
        let expiringEpoch = epochSource.currentEpoch
        motorFreezeGate.recordAbortBranch(branch, forExpiredEpoch: expiringEpoch)
        let deferred = epochSource.bumpEpochDeferringCallbacks()
        let previousHardStop = state.latestHardStopBroadcastEpoch
        state.latestBroadcastAbortEpoch = max(state.latestBroadcastAbortEpoch, deferred.newEpoch)
        if branch.resultingSessionState == .stopped {
            state.latestHardStopBroadcastEpoch = max(state.latestHardStopBroadcastEpoch, deferred.newEpoch)
        }
        let freezeGeneration = motorFreezeGate.allocateGeneration()
        return (deferred.newEpoch, previousHardStop, freezeGeneration, deferred.invokeCallbacks)
    }

    private func finalizeHardCutoff(
        branch: AbortTriggerBranch,
        triggerAtTicks: UInt64,
        newEpoch: UInt64,
        previousHardStopEpoch: UInt64,
        freezeGeneration: UInt64,
        invokeCallbacks: @Sendable () -> Void
    ) -> ExplicitStopCutoffResult {
        motorFreezeGate.setFrozen(false, generation: freezeGeneration)
        invokeCallbacks()

        let rawCutoffTicks = clock()
        let cutoffTicks = max(rawCutoffTicks, triggerAtTicks)
        let abortEvent = AbortEvent(
            newEpoch: newEpoch,
            branch: branch,
            triggerAtContinuousTicks: triggerAtTicks,
            cutoffCompletedAtContinuousTicks: cutoffTicks
        )

        broadcast(abortEvent)
        return ExplicitStopCutoffResult(
            event: abortEvent,
            previousHardStopAbortEpoch: previousHardStopEpoch
        )
    }

    private func executeHardCutoff(
        branch: AbortTriggerBranch,
        triggerAtTicks: UInt64
    ) -> ExplicitStopCutoffResult {
        // Record causal branch and bump/track external epoch atomically under stateLock
        // before unfreezing so waking tasks see exact AbortTriggerBranch and isAborted == true.
        // Defer onAbort callbacks strictly outside stateLock so re-entrant calls cannot deadlock.
        let (newEpoch, previousHardStopEpoch, freezeGeneration, invokeCallbacks) = stateLock.withLock { state in
            executeHardCutoffLocked(state: &state, branch: branch)
        }
        return finalizeHardCutoff(
            branch: branch,
            triggerAtTicks: triggerAtTicks,
            newEpoch: newEpoch,
            previousHardStopEpoch: previousHardStopEpoch,
            freezeGeneration: freezeGeneration,
            invokeCallbacks: invokeCallbacks
        )
    }

    private func broadcast(_ event: AbortEvent) {
        let activeContinuations: [AsyncStream<AbortEvent>.Continuation] = subscriberLock.withLock { table in
            if table.continuations.isEmpty {
                table.bufferedBeforeFirstSubscriber.append(event)
                if table.bufferedBeforeFirstSubscriber.count > 64 {
                    table.bufferedBeforeFirstSubscriber.removeFirst(table.bufferedBeforeFirstSubscriber.count - 64)
                }
                return []
            }
            return Array(table.continuations.values)
        }

        for continuation in activeContinuations {
            continuation.yield(event)
        }
    }
}

// MARK: - Live Passive CGEventTap Backend

final class LiveCGEventTapBackend: EventTapBackend, Sendable {
    private struct TapActivityState: Sendable {
        var lastHealthyEventTicks: UInt64 = 0
        var observedDisableNotification: Bool = false
    }

    private final class TapCallbackContext: @unchecked Sendable {
        let clock: @Sendable () -> UInt64
        let activityLock: OSAllocatedUnfairLock<TapActivityState>
        let handler: @Sendable (ObservedHIDEvent) -> Void

        init(
            clock: @escaping @Sendable () -> UInt64,
            activityLock: OSAllocatedUnfairLock<TapActivityState>,
            handler: @escaping @Sendable (ObservedHIDEvent) -> Void
        ) {
            self.clock = clock
            self.activityLock = activityLock
            self.handler = handler
        }
    }

    private final class TapHandleState: @unchecked Sendable {
        var machPort: CFMachPort?
        var runLoopSource: CFRunLoopSource?
        var retainedContext: Unmanaged<TapCallbackContext>?
    }

    private struct InstalledTapHandles: @unchecked Sendable {
        let machPort: CFMachPort?
        let runLoopSource: CFRunLoopSource?
        let retainedContext: Unmanaged<TapCallbackContext>?
    }

    /// Avoid blocking `app.skydive.motor.abort-runloop` on a synchronous `_CGSEventTapIsEnabled`
    /// WindowServer Mach RPC when live HID events were just delivered on this tap within `< 450 ms`.
    private static let recentActivityBypassWindowNs: UInt64 = 450_000_000

    private let handleLock = OSAllocatedUnfairLock(initialState: TapHandleState())
    private let activityLock = OSAllocatedUnfairLock(initialState: TapActivityState())

    func attach(
        to runLoop: CFRunLoop,
        clock: @escaping @Sendable () -> UInt64,
        handler: @escaping @Sendable (ObservedHIDEvent) -> Void
    ) throws -> Bool {
        let context = TapCallbackContext(
            clock: clock,
            activityLock: activityLock,
            handler: handler
        )
        let retainedContext = Unmanaged.passRetained(context)
        let mask = Self.makeDefaultEventMask()

        let callback: CGEventTapCallBack = { _, type, cgEvent, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(cgEvent)
            }
            let ctx = Unmanaged<TapCallbackContext>.fromOpaque(userInfo).takeUnretainedValue()
            let observedTicks = ctx.clock()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                ctx.activityLock.withLock { state in
                    state.observedDisableNotification = true
                }
            } else {
                ctx.activityLock.withLock { state in
                    state.lastHealthyEventTicks = observedTicks
                    state.observedDisableNotification = false
                }
            }
            if let translated = LiveCGEventTapBackend.translate(
                type: type,
                cgEvent: cgEvent,
                observedAtTicks: observedTicks
            ) {
                ctx.handler(translated)
            }
            return Unmanaged.passUnretained(cgEvent)
        }

        guard let machPort = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: retainedContext.toOpaque()
        ) else {
            retainedContext.release()
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(nil, machPort, 0) else {
            CFMachPortInvalidate(machPort)
            retainedContext.release()
            return false
        }

        CFRunLoopAddSource(runLoop, source, .commonModes)
        CGEvent.tapEnable(tap: machPort, enable: true)
        activityLock.withLock { state in
            state.lastHealthyEventTicks = clock()
            state.observedDisableNotification = false
        }

        let installedHandles = InstalledTapHandles(
            machPort: machPort,
            runLoopSource: source,
            retainedContext: retainedContext
        )
        handleLock.withLock { state in
            state.machPort = installedHandles.machPort
            state.runLoopSource = installedHandles.runLoopSource
            state.retainedContext = installedHandles.retainedContext
        }
        return true
    }

    var isTapEnabled: Bool {
        let hasMachPort = handleLock.withLock { $0.machPort != nil }
        guard hasMachPort else {
            return false
        }
        let verifiedByRecentEvent: Bool = activityLock.withLock { state in
            if state.observedDisableNotification || state.lastHealthyEventTicks == 0 {
                return false
            }
            let nowTicks = MonotonicTime.nowTicks()
            return MonotonicTime.elapsedNanoseconds(from: state.lastHealthyEventTicks, to: nowTicks)
                < Self.recentActivityBypassWindowNs
        }
        if verifiedByRecentEvent {
            return true
        }
        return handleLock.withLock { state in
            guard let machPort = state.machPort else {
                return false
            }
            return CGEvent.tapIsEnabled(tap: machPort)
        }
    }

    func setTapEnabled(_ enabled: Bool) {
        handleLock.withLock { state in
            guard let machPort = state.machPort else {
                return
            }
            CGEvent.tapEnable(tap: machPort, enable: enabled)
        }
        activityLock.withLock { state in
            if enabled {
                state.observedDisableNotification = false
                state.lastHealthyEventTicks = MonotonicTime.nowTicks()
            } else {
                state.observedDisableNotification = true
            }
        }
    }

    func detach(from runLoop: CFRunLoop) {
        let extracted: InstalledTapHandles = handleLock.withLock { state in
            let current = InstalledTapHandles(
                machPort: state.machPort,
                runLoopSource: state.runLoopSource,
                retainedContext: state.retainedContext
            )
            state.machPort = nil
            state.runLoopSource = nil
            state.retainedContext = nil
            return current
        }

        if let source = extracted.runLoopSource {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
        }
        if let machPort = extracted.machPort {
            CFMachPortInvalidate(machPort)
        }
        extracted.retainedContext?.release()
    }

    private static func makeDefaultEventMask() -> CGEventMask {
        let types: [CGEventType] = [
            .mouseMoved,
            .leftMouseDown,
            .leftMouseUp,
            .rightMouseDown,
            .rightMouseUp,
            .otherMouseDown,
            .otherMouseUp,
            .leftMouseDragged,
            .rightMouseDragged,
            .otherMouseDragged,
            .scrollWheel,
            .keyDown,
            .keyUp
        ]
        var mask: CGEventMask = 0
        for item in types {
            mask |= (1 as CGEventMask) << CGEventMask(item.rawValue)
        }
        return mask
    }

    static func translate(
        type: CGEventType,
        cgEvent: CGEvent,
        observedAtTicks: UInt64
    ) -> ObservedHIDEvent? {
        let userData = cgEvent.getIntegerValueField(.eventSourceUserData)
        let kind: ObservedHIDEvent.Kind

        switch type {
        case .tapDisabledByTimeout:
            kind = .tapDisabledByTimeout
        case .tapDisabledByUserInput:
            kind = .tapDisabledByUserInput
        case .mouseMoved:
            kind = .pointerMoved(quartzPointPt: cgEvent.location)
        case .leftMouseDown:
            kind = .pointerButtonDown(quartzPointPt: cgEvent.location, buttonNumber: 0)
        case .rightMouseDown, .otherMouseDown:
            let button = max(1, Int(cgEvent.getIntegerValueField(.mouseEventButtonNumber)))
            kind = .pointerButtonDown(quartzPointPt: cgEvent.location, buttonNumber: button)
        case .leftMouseUp:
            kind = .pointerButtonUp(quartzPointPt: cgEvent.location, buttonNumber: 0)
        case .rightMouseUp, .otherMouseUp:
            let button = max(1, Int(cgEvent.getIntegerValueField(.mouseEventButtonNumber)))
            kind = .pointerButtonUp(quartzPointPt: cgEvent.location, buttonNumber: button)
        case .leftMouseDragged:
            kind = .pointerDragged(quartzPointPt: cgEvent.location, buttonNumber: 0)
        case .rightMouseDragged, .otherMouseDragged:
            let button = max(1, Int(cgEvent.getIntegerValueField(.mouseEventButtonNumber)))
            kind = .pointerDragged(quartzPointPt: cgEvent.location, buttonNumber: button)
        case .scrollWheel:
            kind = .scrollWheel(quartzPointPt: cgEvent.location)
        case .keyDown:
            let rawCode = cgEvent.getIntegerValueField(.keyboardEventKeycode)
            let keyCode = UInt16(clamping: max(0, rawCode))
            let isRepeat = cgEvent.getIntegerValueField(.keyboardEventAutorepeat) != 0
            kind = .keyDown(keyCode: keyCode, isAutorepeat: isRepeat)
        case .keyUp:
            let rawCode = cgEvent.getIntegerValueField(.keyboardEventKeycode)
            let keyCode = UInt16(clamping: max(0, rawCode))
            kind = .keyUp(keyCode: keyCode)
        default:
            return nil
        }

        return ObservedHIDEvent(
            kind: kind,
            eventSourceUserData: userData,
            observedAtContinuousTicks: observedAtTicks,
            isLocalSkydiveWindowEvent: false
        )
    }
}

// MARK: - Live NSEvent Fallback Monitor Backend (QuartzScreenGeometry Converted)

final class LiveNSEventFallbackMonitorBackend: FallbackHIDMonitorBackend, Sendable {
    private final class MonitorTokens: @unchecked Sendable {
        var globalToken: Any?
        var localToken: Any?
    }

    private struct InstalledMonitorPair: @unchecked Sendable {
        let globalToken: Any?
        let localToken: Any?
    }

    private let tokenLock = OSAllocatedUnfairLock(initialState: MonitorTokens())

    func start(
        primaryDisplayHeightProvider: @escaping @Sendable () -> CGFloat,
        clock: @escaping @Sendable () -> UInt64,
        handler: @escaping @Sendable (ObservedHIDEvent) -> Void
    ) throws -> Bool {
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved,
            .leftMouseDown,
            .leftMouseUp,
            .rightMouseDown,
            .rightMouseUp,
            .otherMouseDown,
            .otherMouseUp,
            .leftMouseDragged,
            .rightMouseDragged,
            .otherMouseDragged,
            .scrollWheel,
            .keyDown,
            .keyUp
        ]

        let globalToken = NSEvent.addGlobalMonitorForEvents(matching: mask) { nsEvent in
            if let observed = LiveNSEventFallbackMonitorBackend.translate(
                nsEvent: nsEvent,
                isLocalMonitor: false,
                primaryDisplayHeightPt: primaryDisplayHeightProvider(),
                observedAtTicks: clock()
            ) {
                handler(observed)
            }
        }

        let localToken = NSEvent.addLocalMonitorForEvents(matching: mask) { nsEvent in
            if let observed = LiveNSEventFallbackMonitorBackend.translate(
                nsEvent: nsEvent,
                isLocalMonitor: true,
                primaryDisplayHeightPt: primaryDisplayHeightProvider(),
                observedAtTicks: clock()
            ) {
                handler(observed)
            }
            return nsEvent
        }

        let hasInstalledMonitor = (globalToken != nil || localToken != nil)
        let installedPair = InstalledMonitorPair(
            globalToken: globalToken,
            localToken: localToken
        )
        tokenLock.withLock { tokens in
            tokens.globalToken = installedPair.globalToken
            tokens.localToken = installedPair.localToken
        }

        return hasInstalledMonitor
    }

    func stop() {
        let removed: InstalledMonitorPair = tokenLock.withLock { tokens in
            let current = InstalledMonitorPair(
                globalToken: tokens.globalToken,
                localToken: tokens.localToken
            )
            tokens.globalToken = nil
            tokens.localToken = nil
            return current
        }

        if let global = removed.globalToken {
            NSEvent.removeMonitor(global)
        }
        if let local = removed.localToken {
            NSEvent.removeMonitor(local)
        }
    }

    static func translate(
        nsEvent: NSEvent,
        isLocalMonitor: Bool,
        primaryDisplayHeightPt: CGFloat,
        observedAtTicks: UInt64
    ) -> ObservedHIDEvent? {
        let userData = nsEvent.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
        let appKitScreenPoint: CGPoint = (isLocalMonitor && nsEvent.windowNumber != 0)
            ? NSEvent.mouseLocation
            : nsEvent.locationInWindow
        let quartzPoint = AbortController.quartzPointFromAppKitFallback(
            appKitScreenPoint: appKitScreenPoint,
            primaryDisplayHeightPt: primaryDisplayHeightPt
        )

        let kind: ObservedHIDEvent.Kind
        switch nsEvent.type {
        case .mouseMoved:
            kind = .pointerMoved(quartzPointPt: quartzPoint)
        case .leftMouseDown:
            kind = .pointerButtonDown(quartzPointPt: quartzPoint, buttonNumber: 0)
        case .rightMouseDown, .otherMouseDown:
            kind = .pointerButtonDown(quartzPointPt: quartzPoint, buttonNumber: max(1, nsEvent.buttonNumber))
        case .leftMouseUp:
            kind = .pointerButtonUp(quartzPointPt: quartzPoint, buttonNumber: 0)
        case .rightMouseUp, .otherMouseUp:
            kind = .pointerButtonUp(quartzPointPt: quartzPoint, buttonNumber: max(1, nsEvent.buttonNumber))
        case .leftMouseDragged:
            kind = .pointerDragged(quartzPointPt: quartzPoint, buttonNumber: 0)
        case .rightMouseDragged, .otherMouseDragged:
            kind = .pointerDragged(quartzPointPt: quartzPoint, buttonNumber: max(1, nsEvent.buttonNumber))
        case .scrollWheel:
            kind = .scrollWheel(quartzPointPt: quartzPoint)
        case .keyDown:
            kind = .keyDown(keyCode: nsEvent.keyCode, isAutorepeat: nsEvent.isARepeat)
        case .keyUp:
            kind = .keyUp(keyCode: nsEvent.keyCode)
        default:
            return nil
        }

        return ObservedHIDEvent(
            kind: kind,
            eventSourceUserData: userData,
            observedAtContinuousTicks: observedAtTicks,
            isLocalSkydiveWindowEvent: isLocalMonitor
        )
    }
}
