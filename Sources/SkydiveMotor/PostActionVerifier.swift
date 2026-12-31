import ApplicationServices
import CoreGraphics
import Darwin
import Dispatch
import Foundation
import SkydiveCore
import os

// MARK: - Dedicated RunLoop Host for AXObserver Registrations

private struct UncheckedSendableRef<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

private final class AXObserverRunLoopHost: @unchecked Sendable {
    static let shared = AXObserverRunLoopHost()

    private static let keepAliveIntervalSeconds: TimeInterval = 86_400

    private let lock = OSAllocatedUnfairLock<UncheckedSendableRef<CFRunLoop>?>(initialState: nil)
    private let timerQueue = DispatchQueue(
        label: "app.skydive.motor.ax-observer-timers",
        qos: .userInteractive,
        attributes: .concurrent
    )

    private init() {}

    var queue: DispatchQueue {
        timerQueue
    }

    func perform(_ block: @escaping @Sendable (CFRunLoop) -> Void) {
        let targetRunLoop = ensureRunLoopStarted()
        let boxedRunLoop = UncheckedSendableRef(targetRunLoop)
        CFRunLoopPerformBlock(targetRunLoop, CFRunLoopMode.commonModes.rawValue) {
            block(boxedRunLoop.value)
        }
        CFRunLoopWakeUp(targetRunLoop)
    }

    private func ensureRunLoopStarted() -> CFRunLoop {
        if let existing = lock.withLock({ $0 })?.value {
            return existing
        }

        let readySemaphore = DispatchSemaphore(value: 0)
        let capturedRunLoopBox = OSAllocatedUnfairLock<UncheckedSendableRef<CFRunLoop>?>(initialState: nil)

        let shouldStartThread: Bool = lock.withLock { slot in
            slot == nil
        }

        if shouldStartThread {
            let thread = Thread { [capturedRunLoopBox, readySemaphore] in
                _ = Darwin.pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
                guard let currentRunLoop = CFRunLoopGetCurrent() else {
                    readySemaphore.signal()
                    return
                }

                let now = CFAbsoluteTimeGetCurrent()
                if let keepAliveTimer = CFRunLoopTimerCreateWithHandler(
                    nil,
                    now + Self.keepAliveIntervalSeconds,
                    Self.keepAliveIntervalSeconds,
                    0,
                    0,
                    { _ in }
                ) {
                    CFRunLoopAddTimer(currentRunLoop, keepAliveTimer, .commonModes)
                }

                capturedRunLoopBox.withLock {
                    $0 = UncheckedSendableRef(currentRunLoop)
                }
                readySemaphore.signal()
                CFRunLoopRun()
            }
            thread.name = "app.skydive.motor.ax-observer-runloop"
            thread.qualityOfService = .userInteractive
            thread.start()
            readySemaphore.wait()

            if let startedRef = capturedRunLoopBox.withLock({ $0 }) {
                let chosenRef = lock.withLock { slot -> UncheckedSendableRef<CFRunLoop> in
                    if let winner = slot {
                        if winner.value !== startedRef.value {
                            CFRunLoopPerformBlock(startedRef.value, CFRunLoopMode.commonModes.rawValue) {
                                CFRunLoopStop(startedRef.value)
                            }
                            CFRunLoopWakeUp(startedRef.value)
                        }
                        return winner
                    }
                    slot = startedRef
                    return startedRef
                }
                return chosenRef.value
            }
        }

        // Spin briefly if another thread raced into initialization simultaneously.
        while true {
            if let ready = lock.withLock({ $0 })?.value {
                return ready
            }
            Darwin.sched_yield()
        }
    }
}

// MARK: - Per-Wait Session Confining Non-Sendable AXObserver Handles to RunLoop Thread

private final class AXObserverWaitSession: @unchecked Sendable {
    private static let postFirstNotificationBurstWindowNs: UInt64 = 5_000_000
    private static let perRegistrationIPCTimeoutSeconds: Float = 0.015

    private struct ProtectedState: @unchecked Sendable {
        var notifications: [String] = []
        var firstReceivedAtContinuousTicks: UInt64?
        var continuation: CheckedContinuation<AXObservedNotificationBatch, Never>?
        var timeoutTimer: (any DispatchSourceTimer)?
        var coalesceTimer: (any DispatchSourceTimer)?
        var completed: Bool = false
        var teardownScheduled: Bool = false
    }

    private let pid: Int32
    private let notificationNames: [String]
    private let startTicks: UInt64
    private let timeoutNanoseconds: UInt64
    private let abortToken: AbortToken
    private let lock = OSAllocatedUnfairLock(initialState: ProtectedState())

    // Accessed strictly on `AXObserverRunLoopHost.shared`'s dedicated CFRunLoop thread.
    private var observer: AXObserver?
    private var appElement: AXUIElement?
    private var registeredNames: [String] = []
    private var retainedSelfForCallback: Unmanaged<AXObserverWaitSession>?

    init(
        pid: Int32,
        notificationNames: [String],
        startTicks: UInt64,
        timeoutNanoseconds: UInt64,
        abortToken: AbortToken
    ) {
        self.pid = pid
        self.notificationNames = notificationNames
        self.startTicks = startTicks
        self.timeoutNanoseconds = timeoutNanoseconds
        self.abortToken = abortToken
    }

    var isCompleted: Bool {
        lock.withLock { $0.completed }
    }

    func armAndStart(continuation: CheckedContinuation<AXObservedNotificationBatch, Never>) {
        let hostQueue = AXObserverRunLoopHost.shared.queue

        let finishImmediately: Bool = lock.withLock { state in
            if state.completed || abortToken.isAborted || Task.isCancelled {
                state.completed = true
                return true
            }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: hostQueue)
            let clampedNs = Int(min(timeoutNanoseconds, UInt64(Int.max)))
            timer.schedule(
                deadline: .now() + .nanoseconds(clampedNs),
                repeating: .never,
                leeway: .nanoseconds(0)
            )
            timer.setEventHandler { [weak self] in
                self?.complete()
            }
            state.continuation = continuation
            state.timeoutTimer = timer
            timer.resume()
            return false
        }

        if finishImmediately {
            continuation.resume(returning: .empty)
            return
        }

        AXObserverRunLoopHost.shared.perform { [self] runLoop in
            self.installOnRunLoop(runLoop)
        }
    }

    func handleCallbackNotification(_ name: String) {
        let nowTicks = MonotonicTime.nowTicks()
        let hostQueue = AXObserverRunLoopHost.shared.queue

        let completeImmediately: Bool = lock.withLock { state in
            guard !state.completed, !abortToken.isAborted else {
                return false
            }

            if !state.notifications.contains(name) {
                state.notifications.append(name)
            }

            guard state.firstReceivedAtContinuousTicks == nil else {
                return false
            }
            state.firstReceivedAtContinuousTicks = nowTicks

            let elapsedNs = MonotonicTime.elapsedNanoseconds(from: startTicks, to: nowTicks)
            guard elapsedNs < timeoutNanoseconds else {
                return true
            }
            let remainingNs = timeoutNanoseconds - elapsedNs
            let burstNs = min(Self.postFirstNotificationBurstWindowNs, remainingNs)
            if burstNs <= 500_000 {
                return true
            }

            let burstTimer = DispatchSource.makeTimerSource(flags: .strict, queue: hostQueue)
            burstTimer.schedule(
                deadline: .now() + .nanoseconds(Int(burstNs)),
                repeating: .never,
                leeway: .nanoseconds(0)
            )
            burstTimer.setEventHandler { [weak self] in
                self?.complete()
            }
            state.coalesceTimer = burstTimer
            burstTimer.resume()
            return false
        }

        if completeImmediately {
            complete()
        }
    }

    func complete() {
        struct CompletionSnapshot: @unchecked Sendable {
            let continuation: CheckedContinuation<AXObservedNotificationBatch, Never>?
            let timeoutTimer: (any DispatchSourceTimer)?
            let coalesceTimer: (any DispatchSourceTimer)?
            let batch: AXObservedNotificationBatch
            let shouldScheduleTeardown: Bool
        }

        let snapshot: CompletionSnapshot = lock.withLock { state in
            let batch: AXObservedNotificationBatch
            if abortToken.isAborted {
                batch = .empty
            } else {
                batch = AXObservedNotificationBatch(
                    notifications: state.notifications,
                    firstReceivedAtContinuousTicks: state.firstReceivedAtContinuousTicks
                )
            }

            let cont = state.continuation
            let tmr = state.timeoutTimer
            let burst = state.coalesceTimer
            state.continuation = nil
            state.timeoutTimer = nil
            state.coalesceTimer = nil

            let scheduleTeardown = !state.teardownScheduled
            state.completed = true
            state.teardownScheduled = true

            return CompletionSnapshot(
                continuation: cont,
                timeoutTimer: tmr,
                coalesceTimer: burst,
                batch: batch,
                shouldScheduleTeardown: scheduleTeardown
            )
        }

        snapshot.timeoutTimer?.cancel()
        snapshot.coalesceTimer?.cancel()
        snapshot.continuation?.resume(returning: snapshot.batch)

        if snapshot.shouldScheduleTeardown {
            AXObserverRunLoopHost.shared.perform { [self] runLoop in
                self.teardownOnRunLoop(runLoop)
            }
        }
    }

    // MARK: - RunLoop-Confined Setup & Teardown

    private func installOnRunLoop(_ runLoop: CFRunLoop) {
        guard !isCompleted, !abortToken.isAborted else {
            return
        }

        let appElem = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(appElem, Self.perRegistrationIPCTimeoutSeconds)

        var createdObserver: AXObserver?
        let createError = AXObserverCreate(pid, liveAXObserverTrampoline, &createdObserver)
        guard createError == .success, let obs = createdObserver else {
            complete()
            return
        }

        let retained = Unmanaged.passRetained(self)
        self.appElement = appElem
        self.observer = obs
        self.retainedSelfForCallback = retained

        let source = AXObserverGetRunLoopSource(obs)
        CFRunLoopAddSource(runLoop, source, .commonModes)

        let refcon = retained.toOpaque()
        for name in notificationNames {
            if isCompleted || abortToken.isAborted {
                break
            }
            let elapsedNs = MonotonicTime.elapsedNanoseconds(from: startTicks, to: MonotonicTime.nowTicks())
            if elapsedNs >= timeoutNanoseconds {
                break
            }
            let addErr = AXObserverAddNotification(obs, appElem, name as CFString, refcon)
            if addErr == .success || addErr == .notificationAlreadyRegistered {
                registeredNames.append(name)
            }
        }

        if registeredNames.isEmpty || isCompleted || abortToken.isAborted {
            teardownOnRunLoop(runLoop)
            complete()
        }
    }

    private func teardownOnRunLoop(_ runLoop: CFRunLoop) {
        if let obs = observer {
            if let appElem = appElement {
                for name in registeredNames {
                    _ = AXObserverRemoveNotification(obs, appElem, name as CFString)
                }
            }
            registeredNames.removeAll()
            let source = AXObserverGetRunLoopSource(obs)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
        }
        observer = nil
        appElement = nil

        if let retained = retainedSelfForCallback {
            retainedSelfForCallback = nil
            retained.release()
        }
    }
}

private func liveAXObserverTrampoline(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else {
        return
    }
    let session = Unmanaged<AXObserverWaitSession>.fromOpaque(refcon).takeUnretainedValue()
    session.handleCallbackNotification(notification as String)
}

// MARK: - LiveAXObserverNotificationWaiter

public struct LiveAXObserverNotificationWaiter: AXNotificationObserving, Sendable {
    public static let watchedNotifications: [String] = [
        kAXValueChangedNotification as String,
        kAXFocusedUIElementChangedNotification as String,
        kAXWindowCreatedNotification as String,
        kAXSheetCreatedNotification as String,
        kAXMenuOpenedNotification as String,
        kAXMenuClosedNotification as String,
        kAXSelectedChildrenChangedNotification as String,
        kAXTitleChangedNotification as String,
        kAXUIElementDestroyedNotification as String
    ]

    public init() {}

    public func waitForNotifications(
        pid: Int32,
        notificationNames: [String],
        timeoutNanoseconds: UInt64,
        abortToken: AbortToken
    ) async -> AXObservedNotificationBatch {
        if abortToken.isAborted || Task.isCancelled {
            return .empty
        }
        guard pid > 0, timeoutNanoseconds > 0 else {
            return .empty
        }
        let uniqueNames = Self.deduplicatedNotificationNames(notificationNames)
        guard !uniqueNames.isEmpty else {
            return .empty
        }
        // Non-prompting Accessibility check: avoids futile IPC when untrusted.
        guard AXIsProcessTrusted() else {
            return .empty
        }

        let session = AXObserverWaitSession(
            pid: pid,
            notificationNames: uniqueNames,
            startTicks: MonotonicTime.nowTicks(),
            timeoutNanoseconds: timeoutNanoseconds,
            abortToken: abortToken
        )

        abortToken.onAbort {
            session.complete()
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<AXObservedNotificationBatch, Never>) in
                session.armAndStart(continuation: continuation)
            }
        } onCancel: {
            session.complete()
        }
    }

    private static func deduplicatedNotificationNames(_ names: [String]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        ordered.reserveCapacity(names.count)
        for raw in names {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                ordered.append(trimmed)
            }
        }
        return ordered
    }
}

// MARK: - PostActionVerifier

/// Bounded post-action delta verifier (`DESIGN.md` §4.8, §5.1 `S7`, `M2_PLAN.md` §3.6).
///
/// - Early-wakes on `AXObserver` notifications at the `25 ms` coalesce floor (`<= 70 ms` p50).
/// - Polls silent/non-AX UIs on the `40, 50, 60, ..., 140 ms` grid (`<= 60 ms` worst-case silent p50).
/// - Caps waiting strictly at `140 ms` + `40 ms` teardown/sample reserve = `180 ms` (`<= 180 ms` p95).
/// - Strike 1 zero-delta requests a `512x512 px` tight ROI retry; Strike 2 pauses fail-closed.
public struct PostActionVerifier: PostActionVerifying, Sendable {
    public static let axNotificationCoalesceFloorNs: UInt64 = 25_000_000  // 25 ms
    public static let silentMinimumSettleNs: UInt64 = 40_000_000          // 40 ms
    public static let silentPollIntervalNs: UInt64 = 10_000_000           // 10 ms
    public static let hardWaitCeilingNs: UInt64 = 140_000_000             // 140 ms
    public static let teardownAndSampleReserveNs: UInt64 = 40_000_000     // 40 ms (140 ms + 40 ms = 180 ms)
    public static let roiContextMarginPt: CGFloat = 48.0

    public static var totalVerificationCeilingNs: UInt64 {
        hardWaitCeilingNs + teardownAndSampleReserveNs
    }

    private let clock: any MotorClock
    private let axNotificationObserver: any AXNotificationObserving

    public init(
        clock: any MotorClock = LiveMotorClock(),
        axNotificationObserver: any AXNotificationObserving = LiveAXObserverNotificationWaiter()
    ) {
        self.clock = clock
        self.axNotificationObserver = axNotificationObserver
    }

    public func verifyPostAction(
        preActionAXDigest: AXSnapshotDigest,
        preActionLumaGrid: LumaGrid64x36?,
        targetPID: Int32?,
        targetWindowID: UInt32?,
        targetRectQuartzPt: CGRect?,
        priorConsecutiveZeroDeltaStrikes: Int,
        abortToken: AbortToken,
        samplePostState: @escaping @Sendable () async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?)
    ) async -> PostActionVerificationOutcome {
        if abortToken.isAborted || Task.isCancelled {
            return .aborted
        }

        let startTicks = clock.nowTicks()
        let verificationROI = Self.verificationROIRectQuartzPt(for: targetRectQuartzPt)
        var observedNotifications: [String] = []
        var sampledAtOrPastSilentFloor = false

        // Phase 1: AXObserver early-wake window (wakes at >= 25 ms coalesce floor when notifications fire,
        // or yields cleanly into the 40 ms silent-UI floor when target is non-AX / silent).
        if let pid = targetPID, pid > 0 {
            let batch = await axNotificationObserver.waitForNotifications(
                pid: pid,
                notificationNames: LiveAXObserverNotificationWaiter.watchedNotifications,
                timeoutNanoseconds: Self.silentMinimumSettleNs,
                abortToken: abortToken
            )
            if abortToken.isAborted || Task.isCancelled {
                return .aborted
            }

            if !batch.notifications.isEmpty {
                observedNotifications = Self.mergeUniqueNotifications(
                    existing: observedNotifications,
                    incoming: batch.notifications
                )

                let coalesceTargetTicks = startTicks &+ MonotonicTime.nanosecondsToTicks(
                    Self.axNotificationCoalesceFloorNs
                )
                await clock.sleep(untilContinuousTicks: coalesceTargetTicks, abortToken: abortToken)
                if abortToken.isAborted || Task.isCancelled {
                    return .aborted
                }

                let elapsedBeforeEarlySampleNs = MonotonicTime.elapsedNanoseconds(
                    from: startTicks,
                    to: clock.nowTicks()
                )
                if elapsedBeforeEarlySampleNs >= Self.silentMinimumSettleNs {
                    sampledAtOrPastSilentFloor = true
                }

                switch await evaluateSingleSample(
                    startTicks: startTicks,
                    preActionAXDigest: preActionAXDigest,
                    preActionLumaGrid: preActionLumaGrid,
                    targetWindowID: targetWindowID,
                    verificationROI: verificationROI,
                    observedNotifications: observedNotifications,
                    abortToken: abortToken,
                    samplePostState: samplePostState
                ) {
                case .verified(let outcome):
                    return outcome
                case .aborted:
                    return .aborted
                case .budgetExhausted, .noDelta:
                    break
                }
            }
        }

        // Phase 2: Silent / remaining settle & 10 ms poll grid (40, 50, 60, ..., 140 ms),
        // stopping waits strictly at 140 ms and reserving 40 ms for teardown/sample (180 ms total ceiling).
        var scheduledOffsetNs: UInt64 = sampledAtOrPastSilentFloor
            ? (Self.silentMinimumSettleNs &+ Self.silentPollIntervalNs)
            : Self.silentMinimumSettleNs

        while scheduledOffsetNs <= Self.hardWaitCeilingNs {
            let pollTargetTicks = startTicks &+ MonotonicTime.nanosecondsToTicks(scheduledOffsetNs)
            await clock.sleep(untilContinuousTicks: pollTargetTicks, abortToken: abortToken)
            if abortToken.isAborted || Task.isCancelled {
                return .aborted
            }

            let sampleResult = await evaluateSingleSample(
                startTicks: startTicks,
                preActionAXDigest: preActionAXDigest,
                preActionLumaGrid: preActionLumaGrid,
                targetWindowID: targetWindowID,
                verificationROI: verificationROI,
                observedNotifications: observedNotifications,
                abortToken: abortToken,
                samplePostState: samplePostState
            )
            switch sampleResult {
            case .verified(let outcome):
                return outcome
            case .aborted:
                return .aborted
            case .budgetExhausted:
                break
            case .noDelta:
                break
            }

            if case .budgetExhausted = sampleResult {
                break
            }
            if scheduledOffsetNs >= Self.hardWaitCeilingNs {
                break
            }

            let currentElapsedNs = MonotonicTime.elapsedNanoseconds(from: startTicks, to: clock.nowTicks())
            if currentElapsedNs >= Self.hardWaitCeilingNs {
                break
            }

            var nextOffsetNs = scheduledOffsetNs &+ Self.silentPollIntervalNs
            while nextOffsetNs < currentElapsedNs && nextOffsetNs < Self.hardWaitCeilingNs {
                nextOffsetNs &+= Self.silentPollIntervalNs
            }
            scheduledOffsetNs = min(nextOffsetNs, Self.hardWaitCeilingNs)
        }

        if abortToken.isAborted || Task.isCancelled {
            return .aborted
        }

        let elapsedNs = MonotonicTime.elapsedNanoseconds(from: startTicks, to: clock.nowTicks())
        if priorConsecutiveZeroDeltaStrikes <= 0 {
            let retryFocusRect = Self.resolveRetryFocusRectQuartzPt(
                targetRectQuartzPt: targetRectQuartzPt,
                fallbackBoundsQuartzPt: preActionLumaGrid?.sourceBoundsQuartzPt
            )
            return .zeroDeltaAttempt1RetryWithTightROI(
                retryFocusRectQuartzPt: retryFocusRect,
                elapsedNanoseconds: elapsedNs
            )
        }

        return .stalledPauseAfterTwoStrikes(elapsedNanoseconds: elapsedNs)
    }

    // MARK: - Sample Evaluation & ROI Geometry Helpers

    private enum SampleEvaluationResult: Sendable {
        case verified(PostActionVerificationOutcome)
        case noDelta
        case budgetExhausted
        case aborted
    }

    private func evaluateSingleSample(
        startTicks: UInt64,
        preActionAXDigest: AXSnapshotDigest,
        preActionLumaGrid: LumaGrid64x36?,
        targetWindowID: UInt32?,
        verificationROI: CGRect?,
        observedNotifications: [String],
        abortToken: AbortToken,
        samplePostState: @escaping @Sendable () async -> (axDigest: AXSnapshotDigest, lumaGrid: LumaGrid64x36?)
    ) async -> SampleEvaluationResult {
        if abortToken.isAborted || Task.isCancelled {
            return .aborted
        }

        let totalCeilingNs = Self.totalVerificationCeilingNs
        let elapsedBeforeNs = MonotonicTime.elapsedNanoseconds(from: startTicks, to: clock.nowTicks())
        guard elapsedBeforeNs < totalCeilingNs else {
            return .budgetExhausted
        }

        let remainingBudgetNs = totalCeilingNs - elapsedBeforeNs
        let sampled = await clock.withDeadline(
            nanoseconds: remainingBudgetNs,
            abortToken: abortToken
        ) {
            await samplePostState()
        }

        if abortToken.isAborted || Task.isCancelled {
            return .aborted
        }

        guard let sampled else {
            return .budgetExhausted
        }

        let windowSwitched: Bool
        if let targetWindowID,
           targetWindowID != 0,
           preActionAXDigest.windowID == targetWindowID,
           let postWindowID = sampled.axDigest.windowID,
           postWindowID != targetWindowID {
            windowSwitched = true
        } else {
            windowSwitched = false
        }

        let axChanged = (sampled.axDigest != preActionAXDigest) || windowSwitched

        let pixelROIChanged: Bool
        if let preGrid = preActionLumaGrid, let postGrid = sampled.lumaGrid {
            let diff = LumaGrid64x36.diff(
                from: preGrid,
                to: postGrid,
                roiQuartzPt: verificationROI
            )
            pixelROIChanged = diff.hasMeaningfulDelta
        } else {
            pixelROIChanged = false
        }

        if axChanged || pixelROIChanged {
            let elapsedNs = MonotonicTime.elapsedNanoseconds(from: startTicks, to: clock.nowTicks())
            return .verified(
                .verifiedDelta(
                    axChanged: axChanged,
                    pixelROIChanged: pixelROIChanged,
                    observedAXNotifications: observedNotifications,
                    elapsedNanoseconds: elapsedNs
                )
            )
        }

        return .noDelta
    }

    public static func verificationROIRectQuartzPt(for targetRectQuartzPt: CGRect?) -> CGRect? {
        guard let rect = targetRectQuartzPt,
              !rect.isNull,
              !rect.isInfinite,
              rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite,
              rect.size.width >= 0,
              rect.size.height >= 0 else {
            return nil
        }
        if rect.size.width == 0 && rect.size.height == 0 && rect.origin == .zero {
            return nil
        }
        return rect.insetBy(dx: -roiContextMarginPt, dy: -roiContextMarginPt)
    }

    public static func resolveRetryFocusRectQuartzPt(
        targetRectQuartzPt: CGRect?,
        fallbackBoundsQuartzPt: CGRect?
    ) -> CGRect {
        if let rect = targetRectQuartzPt,
           !rect.isNull,
           !rect.isInfinite,
           rect.origin.x.isFinite,
           rect.origin.y.isFinite,
           rect.size.width.isFinite,
           rect.size.height.isFinite,
           rect.size.width >= 0,
           rect.size.height >= 0 {
            if rect.size.width > 0 && rect.size.height > 0 {
                return rect
            }
            if rect.origin != .zero {
                return rect.insetBy(dx: -roiContextMarginPt, dy: -roiContextMarginPt)
            }
        }

        if let fallback = fallbackBoundsQuartzPt,
           !fallback.isNull,
           !fallback.isInfinite,
           fallback.origin.x.isFinite,
           fallback.origin.y.isFinite,
           fallback.size.width.isFinite,
           fallback.size.height.isFinite,
           fallback.size.width > 0,
           fallback.size.height > 0 {
            return fallback
        }

        return .zero
    }

    private static func mergeUniqueNotifications(
        existing: [String],
        incoming: [String]
    ) -> [String] {
        var result = existing
        for item in incoming where !result.contains(item) {
            result.append(item)
        }
        return result
    }
}
