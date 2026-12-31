import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Dispatch
import Foundation
import SkydiveCore
import os

// MARK: - Deterministic Motor Clock Seam

public protocol MotorClock: Sendable {
    func nowTicks() -> UInt64
    func sleep(untilContinuousTicks targetTicks: UInt64, abortToken: AbortToken) async
    func withDeadline<T: Sendable>(
        nanoseconds: UInt64,
        abortToken: AbortToken,
        operation: @escaping @Sendable () async -> T?
    ) async -> T?
}

private final class StrictMotorSleepGate: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var continuation: CheckedContinuation<Void, Never>?
        var timer: (any DispatchSourceTimer)?
        var completed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func arm(
        remainingNs: UInt64,
        queue: DispatchQueue,
        abortToken: AbortToken,
        continuation: CheckedContinuation<Void, Never>
    ) {
        let resumeImmediately: Bool = lock.withLock { state in
            if state.completed || abortToken.isAborted || Task.isCancelled {
                state.completed = true
                return true
            }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            let clampedNs = Int(min(remainingNs, UInt64(Int.max)))
            timer.schedule(
                deadline: .now() + .nanoseconds(clampedNs),
                repeating: .never,
                leeway: .nanoseconds(0)
            )
            timer.setEventHandler { [weak self] in
                self?.complete()
            }
            state.continuation = continuation
            state.timer = timer
            timer.resume()
            return false
        }

        if resumeImmediately {
            continuation.resume()
        }
    }

    func complete() {
        let extracted: (CheckedContinuation<Void, Never>?, (any DispatchSourceTimer)?) = lock.withLock { state in
            guard !state.completed else {
                return (nil, nil)
            }
            state.completed = true
            let cont = state.continuation
            let tmr = state.timer
            state.continuation = nil
            state.timer = nil
            return (cont, tmr)
        }
        extracted.1?.cancel()
        extracted.0?.resume()
    }
}

private final class StrictDeadlineRaceGate<T: Sendable>: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var continuation: CheckedContinuation<T?, Never>?
        var timer: (any DispatchSourceTimer)?
        var completed: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func arm(
        nanoseconds: UInt64,
        queue: DispatchQueue,
        abortToken: AbortToken,
        continuation: CheckedContinuation<T?, Never>
    ) -> Bool {
        let failImmediately: Bool = lock.withLock { state in
            if state.completed || abortToken.isAborted || Task.isCancelled {
                state.completed = true
                return true
            }
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            let clampedNs = Int(min(nanoseconds, UInt64(Int.max)))
            timer.schedule(
                deadline: .now() + .nanoseconds(clampedNs),
                repeating: .never,
                leeway: .nanoseconds(0)
            )
            timer.setEventHandler { [weak self] in
                self?.complete(with: nil)
            }
            state.continuation = continuation
            state.timer = timer
            timer.resume()
            return false
        }

        if failImmediately {
            continuation.resume(returning: nil)
            return false
        }
        return true
    }

    func complete(with value: T?) {
        let extracted: (CheckedContinuation<T?, Never>?, (any DispatchSourceTimer)?) = lock.withLock { state in
            guard !state.completed else {
                return (nil, nil)
            }
            state.completed = true
            let cont = state.continuation
            let tmr = state.timer
            state.continuation = nil
            state.timer = nil
            return (cont, tmr)
        }
        extracted.1?.cancel()
        extracted.0?.resume(returning: value)
    }
}

public struct LiveMotorClock: MotorClock, Sendable {
    private static let strictTimerQueue = DispatchQueue(
        label: "app.skydive.motor.strict-clock",
        qos: .userInteractive,
        attributes: .concurrent
    )
    private static let prewarmedFlag = OSAllocatedUnfairLock(initialState: false)

    public static func prewarm() {
        let shouldPrewarm = prewarmedFlag.withLock { alreadyPrewarmed in
            if alreadyPrewarmed {
                return false
            }
            alreadyPrewarmed = true
            return true
        }
        if shouldPrewarm {
            strictTimerQueue.async {}
            _ = Task.detached(priority: .userInteractive) {}
        }
    }

    public init() {
        Self.prewarm()
    }

    public func nowTicks() -> UInt64 {
        MonotonicTime.nowTicks()
    }

    public func sleep(untilContinuousTicks targetTicks: UInt64, abortToken: AbortToken) async {
        while !abortToken.isAborted && !Task.isCancelled {
            let current = MonotonicTime.nowTicks()
            if targetTicks <= current {
                return
            }
            let remainingNs = MonotonicTime.elapsedNanoseconds(from: current, to: targetTicks)
            if remainingNs == 0 {
                return
            }
            if remainingNs <= 80_000 {
                Darwin.sched_yield()
                continue
            }

            let gate = StrictMotorSleepGate()
            abortToken.onAbort {
                gate.complete()
            }

            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    gate.arm(
                        remainingNs: remainingNs,
                        queue: Self.strictTimerQueue,
                        abortToken: abortToken,
                        continuation: continuation
                    )
                }
            } onCancel: {
                gate.complete()
            }
        }
    }

    public func withDeadline<T: Sendable>(
        nanoseconds: UInt64,
        abortToken: AbortToken,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        if abortToken.isAborted || Task.isCancelled {
            return nil
        }
        let startTicks = MonotonicTime.nowTicks()
        let gate = StrictDeadlineRaceGate<T>()
        abortToken.onAbort {
            gate.complete(with: nil)
        }

        let workerBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let racedResult: T? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                guard gate.arm(
                    nanoseconds: nanoseconds,
                    queue: Self.strictTimerQueue,
                    abortToken: abortToken,
                    continuation: continuation
                ) else {
                    return
                }
                let worker = Task.detached(priority: .userInteractive) {
                    let result = await operation()
                    gate.complete(with: result)
                }
                workerBox.withLock { $0 = worker }
            }
        } onCancel: {
            gate.complete(with: nil)
            workerBox.withLock { $0 }?.cancel()
        }

        guard let value = racedResult, !abortToken.isAborted else {
            workerBox.withLock { $0 }?.cancel()
            return nil
        }
        let endTicks = MonotonicTime.nowTicks()
        guard MonotonicTime.elapsedNanoseconds(from: startTicks, to: endTicks) < nanoseconds else {
            return nil
        }
        return value
    }
}

// MARK: - ActionExecutor

/// AX-first + nonce-tagged `CGEvent` motor executor (`DESIGN.md` §4.7.2, §4.8.1, §8.2 T4).
///
/// Decoupled from perception internals via `any AXActionPerforming` and never touches the system clipboard.
public actor ActionExecutor: MotorExecuting {
    public typealias CGEventSink = @Sendable (CGEvent) -> Void

    public static let defaultPreFireGuardDeadlineNs: UInt64 = 5_000_000
    public static let defaultMaxAllowedRectDriftPt: CGFloat = 8.0
    public static let defaultMaxUnicodeChunkUTF16Count: Int = 16
    private static let cursorEaseFrameIntervalMs: Int = 15

    public let nonce: SyntheticEventNonce

    private let executorQueue: DispatchSerialQueue
    private let axPerformer: (any AXActionPerforming)?
    private let convergenceFreezeGate: MotorFreezeGate
    private let composerHoldGate: MotorFreezeGate
    private let clock: any MotorClock
    private let preFireGuardDeadlineNs: UInt64
    private let maxAllowedRectDriftPt: CGFloat
    private let maxUnicodeChunkUTF16Count: Int
    private let cgEventSink: CGEventSink
    private let appActivator: @Sendable (String) -> Bool

    private var currentCursorPt: CGPoint
    private var cachedPrivateEventSource: CGEventSource?
    private var dispatchLog: [MotorDispatchRecord] = []

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    public init(
        syntheticEventNonce: SyntheticEventNonce = SyntheticEventNonce(),
        axPerformer: (any AXActionPerforming)? = nil,
        motorFreezeGate: MotorFreezeGate? = nil,
        clock: any MotorClock = LiveMotorClock(),
        preFireGuardDeadlineNs: UInt64 = ActionExecutor.defaultPreFireGuardDeadlineNs,
        maxAllowedRectDriftPt: CGFloat = ActionExecutor.defaultMaxAllowedRectDriftPt,
        maxUnicodeChunkUTF16Count: Int = ActionExecutor.defaultMaxUnicodeChunkUTF16Count,
        cgEventSink: @escaping CGEventSink = { $0.post(tap: .cghidEventTap) },
        initialCursorLocationProvider: @escaping @Sendable () -> CGPoint = {
            CGEvent(source: nil)?.location ?? .zero
        },
        appActivator: @escaping @Sendable (String) -> Bool = ActionExecutor.defaultActivateApplication
    ) {
        let queue = DispatchSerialQueue(
            label: "app.skydive.motor.action-executor",
            qos: .userInteractive
        )
        queue.async {}
        self.executorQueue = queue
        self.nonce = syntheticEventNonce
        self.axPerformer = axPerformer
        self.convergenceFreezeGate = motorFreezeGate
            ?? MotorFreezeRegistry.sharedGate(forNonce: syntheticEventNonce.rawValue)
        self.composerHoldGate = MotorFreezeGate(initiallyFrozen: false)
        self.clock = clock
        self.preFireGuardDeadlineNs = preFireGuardDeadlineNs
        self.maxAllowedRectDriftPt = maxAllowedRectDriftPt
        self.maxUnicodeChunkUTF16Count = max(1, min(maxUnicodeChunkUTF16Count, 20))
        self.cgEventSink = cgEventSink
        self.currentCursorPt = initialCursorLocationProvider()
        self.appActivator = appActivator
    }

    public static func defaultActivateApplication(_ bundleIdentifier: String) -> Bool {
        guard let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleIdentifier)
            .first(where: { !$0.isTerminated }) else {
            return false
        }

        let pid = running.processIdentifier
        let selector = NSSelectorFromString("activateWithOptions:")
        let activated: Bool
        if running.responds(to: selector), let imp: IMP = running.method(for: selector) {
            typealias ActivateWithOptionsIMP = @convention(c) (UnsafeMutableRawPointer, Selector, UInt) -> Bool
            let fn = unsafeBitCast(imp, to: ActivateWithOptionsIMP.self)
            let nonCooperativeOptions: UInt = (1 << 0) | (1 << 1)
            activated = fn(Unmanaged.passUnretained(running).toOpaque(), selector, nonCooperativeOptions)
        } else {
            activated = running.activate()
        }

        if pid > 0 && AXIsProcessTrusted() {
            let axApp = AXUIElementCreateApplication(pid)
            _ = AXUIElementSetMessagingTimeout(axApp, 0.04)
            _ = AXUIElementSetAttributeValue(
                axApp,
                kAXFrontmostAttribute as CFString,
                kCFBooleanTrue
            )

            var mainWindowValue: CFTypeRef?
            var targetWindowElement: AXUIElement?
            if AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &mainWindowValue) == .success,
               let mainEl = extractAXUIElement(mainWindowValue) {
                targetWindowElement = mainEl
            } else {
                var windowsValue: CFTypeRef?
                if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue) == .success,
                   let windowsValue,
                   CFGetTypeID(windowsValue) == CFArrayGetTypeID() {
                    let arrayPtr = Unmanaged.passUnretained(windowsValue).toOpaque()
                    let cfArray = Unmanaged<CFArray>.fromOpaque(arrayPtr).takeUnretainedValue()
                    if CFArrayGetCount(cfArray) > 0,
                       let firstPtr = CFArrayGetValueAtIndex(cfArray, 0) {
                        let firstObj = Unmanaged<AnyObject>.fromOpaque(firstPtr).takeUnretainedValue()
                        if CFGetTypeID(firstObj) == AXUIElementGetTypeID() {
                            targetWindowElement = Unmanaged<AXUIElement>.fromOpaque(firstPtr).takeUnretainedValue()
                        }
                    }
                }
            }

            if let winEl = targetWindowElement {
                _ = AXUIElementSetMessagingTimeout(winEl, 0.04)
                _ = AXUIElementPerformAction(winEl, kAXRaiseAction as CFString)
            }
        }

        if pid > 0 && NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            let waitStartTicks = MonotonicTime.nowTicks()
            let maxWaitNanoseconds: UInt64 = 180_000_000
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
                let elapsedNs = MonotonicTime.elapsedNanoseconds(
                    from: waitStartTicks,
                    to: MonotonicTime.nowTicks()
                )
                if elapsedNs >= maxWaitNanoseconds {
                    break
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }

        return activated
            || running.isActive
            || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private static func extractAXUIElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        let rawPtr = Unmanaged.passUnretained(value).toOpaque()
        return Unmanaged<AXUIElement>.fromOpaque(rawPtr).takeUnretainedValue()
    }

    // MARK: - MotorExecuting Conformance

    public func setComposerMotorHold(_ isHeld: Bool) async {
        composerHoldGate.setFrozen(isHeld)
    }

    public nonisolated func setComposerMotorHoldImmediate(_ isHeld: Bool) {
        composerHoldGate.setFrozen(isHeld)
    }

    public var isComposerMotorHeld: Bool {
        composerHoldGate.isFrozen
    }

    public func drainDispatchLog() async -> [MotorDispatchRecord] {
        let drained = dispatchLog
        dispatchLog.removeAll()
        return drained
    }

    /// Pre-allocates the private `CGEventSource` while idle so the first live motor step incurs zero source-creation IPC.
    public func prewarmEventSource() {
        _ = sharedPrivateEventSource()
        LiveMotorClock.prewarm()
    }

    /// Pre-warms `CGEventSource`, strict deadline timer scheduling, and the live AX/WindowServer pre-fire query path
    /// against an already-observed idle candidate before user turn execution, emitting zero motor events.
    public func prewarmLivePreFirePath(
        probeCandidate: CandidateElement? = nil
    ) async {
        _ = sharedPrivateEventSource()
        LiveMotorClock.prewarm()
        guard let probeCandidate, let axPerformer else {
            return
        }
        let probeEpoch = probeCandidate.snapshotEpoch
        let probeID = probeCandidate.id
        let warmupBudgetNs = max(preFireGuardDeadlineNs, 25_000_000)
        _ = await clock.withDeadline(
            nanoseconds: warmupBudgetNs,
            abortToken: .never
        ) {
            await axPerformer.liveElementState(epoch: probeEpoch, candidateID: probeID)
        }
    }

    public func execute(
        action: ActionSpec,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        await executeResolved(
            action: action,
            candidate: candidate,
            targetContext: .empty,
            snapshotEpoch: snapshotEpoch,
            stepIndex: stepIndex,
            speedProfile: speedProfile,
            abortToken: abortToken
        )
    }

    public func executeResolved(
        action: ActionSpec,
        candidate: CandidateElement?,
        targetContext: MotorTargetContext,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }

        _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }

        if action.kind == .activateApp {
            if let candidate,
               case .candidateID(let targetID) = action.target,
               targetID.trimmingCharacters(in: .whitespacesAndNewlines) != candidate.id {
                return .targetUnresolvable
            }
            return await executeActivateApp(
                action: action,
                candidate: candidate,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )
        }

        let resolvedTarget: ResolvedSpatialTarget?
        switch Self.resolveSpatialTarget(
            action: action,
            candidate: candidate,
            targetContext: targetContext
        ) {
        case .none:
            resolvedTarget = nil
        case .resolved(let target):
            resolvedTarget = target
        case .unresolvable:
            return .targetUnresolvable
        }

        switch action.kind {
        case .click:
            return await executeClickLike(
                kind: .click,
                target: resolvedTarget,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )

        case .doubleClick:
            return await executeClickLike(
                kind: .doubleClick,
                target: resolvedTarget,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )

        case .rightClick:
            return await executeClickLike(
                kind: .rightClick,
                target: resolvedTarget,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )

        case .setValue:
            return await executeSetValue(
                action: action,
                target: resolvedTarget,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )

        case .typeText:
            return await executeTypeText(
                action: action,
                target: resolvedTarget,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )

        case .shortcut:
            return await executeShortcut(
                action: action,
                target: resolvedTarget,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )

        case .scroll:
            return await executeScroll(
                action: action,
                target: resolvedTarget,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )

        case .drag:
            return await executeDrag(
                action: action,
                target: resolvedTarget,
                targetContext: targetContext,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )

        case .activateApp:
            return await executeActivateApp(
                action: action,
                candidate: candidate,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )
        }
    }

    /// Executes a scripted open-loop multi-step click plan (used by T4 in `DESIGN.md` §8.2).
    ///
    /// - `onStepEmitted` fires immediately upon each step's primary click emission (1-based `stepIndex`),
    ///   prior to the step's settle window, and the returned array collects those emitted step click records.
    /// - `drainDispatchLog()` returns the complete low-level motor trace including intermediate
    ///   `.cgCursorEaseMove` ticks and click dispatches.
    public func runScriptedOpenLoopPlan(
        targetsQuartzPt: [CGPoint],
        candidates: [CandidateElement?],
        snapshotEpoch: UInt64,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken,
        onStepEmitted: @Sendable (MotorDispatchRecord) -> Void
    ) async -> [MotorDispatchRecord] {
        guard !targetsQuartzPt.isEmpty, !abortToken.isAborted else {
            return []
        }

        var emittedStepRecords: [MotorDispatchRecord] = []
        var scheduledStepStartTicks = clock.nowTicks()
        let stepPeriodTicks = MonotonicTime.nanosecondsToTicks(speedProfile.totalStepDurationNs)
        let settleTicks = MonotonicTime.nanosecondsToTicks(speedProfile.settleDurationNs)
        let emergencyPostHandoffSettleTicks = (settleTicks * 3) / 4
        let maxPhaseLagTicks = MonotonicTime.nanosecondsToTicks(15_000_000)

        for index in targetsQuartzPt.indices {
            if abortToken.isAborted {
                break
            }

            let didWaitAtBoundary = await waitWhileHeldOrFrozen(abortToken: abortToken)
            if abortToken.isAborted {
                break
            }
            let nowAtStepEntry = clock.nowTicks()
            if didWaitAtBoundary {
                scheduledStepStartTicks = max(scheduledStepStartTicks, nowAtStepEntry)
            }

            let stepIndex = index + 1
            let candidate = index < candidates.count ? candidates[index] : nil
            var targetPointPt = targetsQuartzPt[index]

            if let candidate {
                switch await verifyLiveCandidatePreFireGuard(
                    candidate: candidate,
                    snapshotEpoch: snapshotEpoch,
                    abortToken: abortToken
                ) {
                case .verified(let liveCenterPt):
                    targetPointPt = liveCenterPt
                case .staleOrDrifted:
                    return emittedStepRecords
                case .aborted:
                    return emittedStepRecords
                }
            }

            let stepStartTicks: UInt64
            if nowAtStepEntry > scheduledStepStartTicks &+ maxPhaseLagTicks {
                stepStartTicks = nowAtStepEntry
            } else {
                stepStartTicks = scheduledStepStartTicks
            }
            let easeResult = await easeCursor(
                to: targetPointPt,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                stepStartTicks: stepStartTicks,
                abortToken: abortToken
            )
            guard easeResult else {
                break
            }

            let clickTargetTicks = stepStartTicks + MonotonicTime.nanosecondsToTicks(speedProfile.clickOffsetNs)
            await clock.sleep(untilContinuousTicks: clickTargetTicks, abortToken: abortToken)
            if abortToken.isAborted {
                break
            }

            let didHoldDuringDwell = await waitWhileHeldOrFrozen(abortToken: abortToken)
            if abortToken.isAborted {
                break
            }

            if didHoldDuringDwell, let candidate {
                switch await verifyLiveCandidatePreFireGuard(
                    candidate: candidate,
                    snapshotEpoch: snapshotEpoch,
                    abortToken: abortToken
                ) {
                case .verified(let refreshedPt):
                    targetPointPt = refreshedPt
                case .staleOrDrifted, .aborted:
                    return emittedStepRecords
                }
            }

            guard let clickRecord = await emitPrimaryClick(
                at: targetPointPt,
                candidate: candidate,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                abortToken: abortToken
            ) else {
                break
            }

            emittedStepRecords.append(clickRecord)
            onStepEmitted(clickRecord)

            let postHandoffTicks = clock.nowTicks()
            let nominalStepEndTicks = stepStartTicks &+ stepPeriodTicks
            let emergencyFloorEndTicks = postHandoffTicks &+ emergencyPostHandoffSettleTicks
            let stepEndTicks = max(nominalStepEndTicks, emergencyFloorEndTicks)
            await clock.sleep(untilContinuousTicks: stepEndTicks, abortToken: abortToken)
            if abortToken.isAborted {
                break
            }

            scheduledStepStartTicks = stepEndTicks
        }

        return emittedStepRecords
    }

    // MARK: - Spatial Target Resolution & Pre-Fire < 5 ms Epoch / <= 8 pt Drift Guards

    private enum ResolvedSpatialTarget: Sendable {
        case axCandidate(CandidateElement)
        case ocrCandidate(CandidateElement, MotorTargetContext)
        case roiPoint(crop: CropTransform, nx: Double, ny: Double, context: MotorTargetContext)

        var axCandidateForPress: CandidateElement? {
            switch self {
            case .axCandidate(let candidate):
                return candidate
            case .ocrCandidate, .roiPoint:
                return nil
            }
        }

        var isAlreadyFocused: Bool {
            switch self {
            case .axCandidate(let candidate), .ocrCandidate(let candidate, _):
                return candidate.focused
            case .roiPoint:
                return false
            }
        }

        var diagnosticLabel: String {
            switch self {
            case .axCandidate(let candidate), .ocrCandidate(let candidate, _):
                return candidate.id
            case .roiPoint(let crop, let nx, let ny, _):
                return "\(crop.cropID)(\(nx),\(ny))"
            }
        }
    }

    private enum TargetResolutionOutcome: Sendable {
        case none
        case resolved(ResolvedSpatialTarget)
        case unresolvable
    }

    private static func resolveSpatialTarget(
        action: ActionSpec,
        candidate: CandidateElement?,
        targetContext: MotorTargetContext
    ) -> TargetResolutionOutcome {
        if let explicitTarget = action.target {
            switch explicitTarget {
            case .candidateID(let rawTargetID):
                let trimmedID = rawTargetID.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedID.isEmpty,
                      let candidate,
                      candidate.id == trimmedID else {
                    return .unresolvable
                }
                return classifyCandidateTarget(candidate, targetContext: targetContext)

            case .roiPoint(let cropID, let nx, let ny):
                guard nx.isFinite,
                      ny.isFinite,
                      nx >= 0.0,
                      nx <= 1.0,
                      ny >= 0.0,
                      ny <= 1.0,
                      let crop = targetContext.roiCrop,
                      crop.cropID == cropID,
                      crop.originPt.x.isFinite,
                      crop.originPt.y.isFinite,
                      crop.sizePt.width.isFinite,
                      crop.sizePt.height.isFinite,
                      crop.sizePt.width > 0,
                      crop.sizePt.height > 0 else {
                    return .unresolvable
                }
                return .resolved(.roiPoint(crop: crop, nx: nx, ny: ny, context: targetContext))
            }
        }

        if let candidate {
            return classifyCandidateTarget(candidate, targetContext: targetContext)
        }
        return .none
    }

    private static func classifyCandidateTarget(
        _ candidate: CandidateElement,
        targetContext: MotorTargetContext
    ) -> TargetResolutionOutcome {
        let rect = candidate.screenRectPt
        guard !rect.isNull,
              !rect.isInfinite,
              rect.origin.x.isFinite,
              rect.origin.y.isFinite,
              rect.size.width.isFinite,
              rect.size.height.isFinite,
              rect.size.width >= 0,
              rect.size.height >= 0 else {
            return .unresolvable
        }
        if candidate.isOCRCandidate {
            return .resolved(.ocrCandidate(candidate, targetContext))
        }
        return .resolved(.axCandidate(candidate))
    }

    private enum PreFireGuardStatus: Sendable {
        case verified(liveCenterPt: CGPoint)
        case staleOrDrifted
        case aborted
    }

    private struct VerifiedSpatialTargetPoint: Sendable {
        let pointPt: CGPoint
        let windowDriftOffsetPt: CGVector
    }

    private enum SpatialPreFireGuardStatus: Sendable {
        case verified(VerifiedSpatialTargetPoint)
        case staleOrDrifted
        case aborted
    }

    private func verifyLiveCandidatePreFireGuard(
        candidate: CandidateElement,
        snapshotEpoch: UInt64,
        abortToken: AbortToken
    ) async -> PreFireGuardStatus {
        if abortToken.isAborted {
            return .aborted
        }
        guard candidate.snapshotEpoch == snapshotEpoch else {
            return .staleOrDrifted
        }
        guard let axPerformer else {
            return .verified(liveCenterPt: candidate.centerPointPt)
        }

        let startTicks = clock.nowTicks()
        let deadlineNs = preFireGuardDeadlineNs
        let candidateID = candidate.id

        let liveState = await clock.withDeadline(
            nanoseconds: deadlineNs,
            abortToken: abortToken
        ) {
            await axPerformer.liveElementState(epoch: snapshotEpoch, candidateID: candidateID)
        }

        if abortToken.isAborted {
            return .aborted
        }

        let endTicks = clock.nowTicks()
        guard MonotonicTime.elapsedNanoseconds(from: startTicks, to: endTicks) < deadlineNs else {
            return .staleOrDrifted
        }

        guard let liveState else {
            return .staleOrDrifted
        }
        guard liveState.windowID == candidate.windowID,
              liveState.isFrontmostLayer else {
            return .staleOrDrifted
        }

        let driftPt = Self.maxRectDriftPt(from: candidate.screenRectPt, to: liveState.screenRectPt)
        guard driftPt <= maxAllowedRectDriftPt else {
            return .staleOrDrifted
        }

        let liveCenter = CGPoint(x: liveState.screenRectPt.midX, y: liveState.screenRectPt.midY)
        return .verified(liveCenterPt: liveCenter)
    }

    private func verifySpatialTargetPreFireGuard(
        for target: ResolvedSpatialTarget,
        snapshotEpoch: UInt64,
        abortToken: AbortToken
    ) async -> SpatialPreFireGuardStatus {
        switch target {
        case .axCandidate(let candidate):
            switch await verifyLiveCandidatePreFireGuard(
                candidate: candidate,
                snapshotEpoch: snapshotEpoch,
                abortToken: abortToken
            ) {
            case .verified(let liveCenter):
                let baseCenter = candidate.centerPointPt
                return .verified(
                    VerifiedSpatialTargetPoint(
                        pointPt: liveCenter,
                        windowDriftOffsetPt: CGVector(
                            dx: liveCenter.x - baseCenter.x,
                            dy: liveCenter.y - baseCenter.y
                        )
                    )
                )
            case .staleOrDrifted:
                return .staleOrDrifted
            case .aborted:
                return .aborted
            }

        case .ocrCandidate(let candidate, let context):
            if abortToken.isAborted {
                return .aborted
            }
            guard candidate.snapshotEpoch == snapshotEpoch else {
                return .staleOrDrifted
            }
            let basePointPt = candidate.centerPointPt
            guard basePointPt.x.isFinite, basePointPt.y.isFinite else {
                return .staleOrDrifted
            }
            return await verifyLiveWindowPreFireGuard(
                basePointPt: basePointPt,
                candidateWindowID: candidate.windowID,
                candidateOwnerPID: candidate.pid,
                context: context,
                abortToken: abortToken
            )

        case .roiPoint(let crop, let nx, let ny, let context):
            if abortToken.isAborted {
                return .aborted
            }
            let basePointPt = crop.quartzPoint(normalizedX: nx, normalizedY: ny)
            guard basePointPt.x.isFinite, basePointPt.y.isFinite else {
                return .staleOrDrifted
            }
            return await verifyLiveWindowPreFireGuard(
                basePointPt: basePointPt,
                candidateWindowID: nil,
                candidateOwnerPID: nil,
                context: context,
                abortToken: abortToken
            )
        }
    }

    private func verifyLiveWindowPreFireGuard(
        basePointPt: CGPoint,
        candidateWindowID: UInt32?,
        candidateOwnerPID: Int32?,
        context: MotorTargetContext,
        abortToken: AbortToken
    ) async -> SpatialPreFireGuardStatus {
        if abortToken.isAborted {
            return .aborted
        }
        guard let axPerformer else {
            return .verified(VerifiedSpatialTargetPoint(pointPt: basePointPt, windowDriftOffsetPt: .zero))
        }

        let resolvedWindowID: UInt32? = {
            if let candidateWindowID, candidateWindowID != 0 {
                return candidateWindowID
            }
            if let snapshotWindowID = context.snapshotWindowID, snapshotWindowID != 0 {
                return snapshotWindowID
            }
            return nil
        }()

        let resolvedOwnerPID: Int32? = {
            if let candidateOwnerPID, candidateOwnerPID != 0 {
                return candidateOwnerPID
            }
            if let snapshotOwnerPID = context.snapshotWindowOwnerPID, snapshotOwnerPID != 0 {
                return snapshotOwnerPID
            }
            return nil
        }()

        guard let windowID = resolvedWindowID,
              let ownerPID = resolvedOwnerPID else {
            return .staleOrDrifted
        }

        let startTicks = clock.nowTicks()
        let deadlineNs = preFireGuardDeadlineNs

        let liveWindow = await clock.withDeadline(
            nanoseconds: deadlineNs,
            abortToken: abortToken
        ) {
            await axPerformer.liveWindowState(windowID: windowID, ownerPID: ownerPID)
        }

        if abortToken.isAborted {
            return .aborted
        }

        let endTicks = clock.nowTicks()
        guard MonotonicTime.elapsedNanoseconds(from: startTicks, to: endTicks) < deadlineNs else {
            return .staleOrDrifted
        }

        guard let liveWindow else {
            return .staleOrDrifted
        }
        guard liveWindow.windowID == windowID,
              liveWindow.ownerPID == ownerPID,
              liveWindow.isFrontmostLayer else {
            return .staleOrDrifted
        }

        let liveBounds = liveWindow.boundsQuartzPt
        guard !liveBounds.isNull,
              !liveBounds.isInfinite,
              liveBounds.origin.x.isFinite,
              liveBounds.origin.y.isFinite,
              liveBounds.size.width.isFinite,
              liveBounds.size.height.isFinite,
              liveBounds.size.width > 0,
              liveBounds.size.height > 0 else {
            return .staleOrDrifted
        }

        let snapshotBoundsMatchesWindow = (context.snapshotWindowID == nil)
            || (context.snapshotWindowID == 0)
            || (context.snapshotWindowID == windowID)

        if snapshotBoundsMatchesWindow,
           let snapshotBounds = context.snapshotWindowBoundsQuartzPt,
           !snapshotBounds.isNull,
           !snapshotBounds.isInfinite,
           snapshotBounds.origin.x.isFinite,
           snapshotBounds.origin.y.isFinite,
           snapshotBounds.size.width.isFinite,
           snapshotBounds.size.height.isFinite,
           snapshotBounds.size.width > 0,
           snapshotBounds.size.height > 0 {
            let driftPt = Self.maxRectDriftPt(from: snapshotBounds, to: liveBounds)
            guard driftPt <= maxAllowedRectDriftPt else {
                return .staleOrDrifted
            }
            let dx = liveBounds.origin.x - snapshotBounds.origin.x
            let dy = liveBounds.origin.y - snapshotBounds.origin.y
            let adjustedPt = CGPoint(x: basePointPt.x + dx, y: basePointPt.y + dy)
            return .verified(
                VerifiedSpatialTargetPoint(
                    pointPt: adjustedPt,
                    windowDriftOffsetPt: CGVector(dx: dx, dy: dy)
                )
            )
        }

        guard liveBounds.insetBy(dx: -maxAllowedRectDriftPt, dy: -maxAllowedRectDriftPt).contains(basePointPt) else {
            return .staleOrDrifted
        }
        return .verified(VerifiedSpatialTargetPoint(pointPt: basePointPt, windowDriftOffsetPt: .zero))
    }

    public static func maxRectDriftPt(from original: CGRect, to live: CGRect) -> CGFloat {
        let topLeftDrift = hypot(live.minX - original.minX, live.minY - original.minY)
        let bottomRightDrift = hypot(live.maxX - original.maxX, live.maxY - original.maxY)
        let centerDrift = hypot(live.midX - original.midX, live.midY - original.midY)
        return max(topLeftDrift, max(bottomRightDrift, centerDrift))
    }

    // MARK: - Action Kind Implementations

    private func executeClickLike(
        kind: ActionKind,
        target: ResolvedSpatialTarget?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        guard let target else {
            return .targetUnresolvable
        }

        var targetPt: CGPoint
        switch await verifySpatialTargetPreFireGuard(
            for: target,
            snapshotEpoch: snapshotEpoch,
            abortToken: abortToken
        ) {
        case .verified(let verified):
            targetPt = verified.pointPt
        case .staleOrDrifted:
            return .droppedStaleEpochOrDrift
        case .aborted:
            return abortedOutcome(for: abortToken)
        }

        let stepStartTicks = clock.nowTicks()
        let didEase = await easeCursor(
            to: targetPt,
            stepIndex: stepIndex,
            speedProfile: speedProfile,
            stepStartTicks: stepStartTicks,
            abortToken: abortToken
        )
        guard didEase else {
            return abortedOutcome(for: abortToken)
        }

        let clickTicks = stepStartTicks + MonotonicTime.nanosecondsToTicks(speedProfile.clickOffsetNs)
        await clock.sleep(untilContinuousTicks: clickTicks, abortToken: abortToken)
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }

        let didHold = await waitWhileHeldOrFrozen(abortToken: abortToken)
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }
        if didHold {
            switch await verifySpatialTargetPreFireGuard(
                for: target,
                snapshotEpoch: snapshotEpoch,
                abortToken: abortToken
            ) {
            case .verified(let refreshed):
                targetPt = refreshed.pointPt
            case .staleOrDrifted:
                return .droppedStaleEpochOrDrift
            case .aborted:
                return abortedOutcome(for: abortToken)
            }
        }

        let record: MotorDispatchRecord?
        switch kind {
        case .click:
            record = await emitPrimaryClick(
                at: targetPt,
                candidate: target.axCandidateForPress,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                abortToken: abortToken
            )
        case .doubleClick:
            record = postMouseClickSequence(
                at: targetPt,
                button: .left,
                downType: .leftMouseDown,
                upType: .leftMouseUp,
                clickCount: 2,
                recordKind: .cgMouseDoubleClick,
                stepIndex: stepIndex,
                abortToken: abortToken
            )
        case .rightClick:
            record = postMouseClickSequence(
                at: targetPt,
                button: .right,
                downType: .rightMouseDown,
                upType: .rightMouseUp,
                clickCount: 1,
                recordKind: .cgMouseRightClick,
                stepIndex: stepIndex,
                abortToken: abortToken
            )
        default:
            return .failed("Unsupported click action kind: \(kind.rawValue)")
        }

        guard let emittedRecord = record else {
            if abortToken.isAborted {
                return abortedOutcome(for: abortToken)
            }
            return .failed("Failed to construct or post synthetic click event.")
        }

        await settleAfterAction(speedProfile: speedProfile, abortToken: abortToken)
        return .executed(emittedRecord)
    }

    private func executeSetValue(
        action: ActionSpec,
        target: ResolvedSpatialTarget?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        guard let text = action.parameters.text else {
            return .failed("setValue requires parameters.text.")
        }
        guard let target else {
            return .targetUnresolvable
        }

        let targetPt: CGPoint
        switch await verifySpatialTargetPreFireGuard(
            for: target,
            snapshotEpoch: snapshotEpoch,
            abortToken: abortToken
        ) {
        case .verified(let verified):
            targetPt = verified.pointPt
        case .staleOrDrifted:
            return .droppedStaleEpochOrDrift
        case .aborted:
            return abortedOutcome(for: abortToken)
        }

        if case .axCandidate(let axCandidate) = target, let axPerformer {
            _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
            if abortToken.isAborted {
                return abortedOutcome(for: abortToken)
            }
            let succeeded = await axPerformer.setValue(text, epoch: snapshotEpoch, candidateID: axCandidate.id)
            if abortToken.isAborted && !succeeded {
                return abortedOutcome(for: abortToken)
            }
            if succeeded {
                let record = recordDispatch(stepIndex: stepIndex, kind: .axSetValue)
                await settleAfterAction(speedProfile: speedProfile, abortToken: abortToken)
                return .executed(record)
            }
        }

        // Fallback: focus element via AX or click, then emit chunked Unicode keystrokes (zero system clipboard usage).
        let focusResult = await ensureSpatialTargetFocused(
            target: target,
            targetPt: targetPt,
            snapshotEpoch: snapshotEpoch,
            stepIndex: stepIndex,
            speedProfile: speedProfile,
            abortToken: abortToken
        )
        switch focusResult {
        case .focused:
            break
        case .droppedStaleEpochOrDrift:
            return .droppedStaleEpochOrDrift
        case .failedOrAborted:
            if abortToken.isAborted {
                return abortedOutcome(for: abortToken)
            }
            return .failed("Unable to focus target \(target.diagnosticLabel) for Unicode typing fallback.")
        }

        return await emitChunkedUnicodeString(
            text,
            stepIndex: stepIndex,
            speedProfile: speedProfile,
            abortToken: abortToken
        )
    }

    private func executeTypeText(
        action: ActionSpec,
        target: ResolvedSpatialTarget?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        guard let text = action.parameters.text else {
            return .failed("typeText requires parameters.text.")
        }

        if let target {
            let targetPt: CGPoint
            switch await verifySpatialTargetPreFireGuard(
                for: target,
                snapshotEpoch: snapshotEpoch,
                abortToken: abortToken
            ) {
            case .verified(let verified):
                targetPt = verified.pointPt
            case .staleOrDrifted:
                return .droppedStaleEpochOrDrift
            case .aborted:
                return abortedOutcome(for: abortToken)
            }

            let focusResult = await ensureSpatialTargetFocused(
                target: target,
                targetPt: targetPt,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )
            switch focusResult {
            case .focused:
                break
            case .droppedStaleEpochOrDrift:
                return .droppedStaleEpochOrDrift
            case .failedOrAborted:
                if abortToken.isAborted {
                    return abortedOutcome(for: abortToken)
                }
                return .failed("Unable to focus target \(target.diagnosticLabel) before typeText.")
            }
        }

        return await emitChunkedUnicodeString(
            text,
            stepIndex: stepIndex,
            speedProfile: speedProfile,
            abortToken: abortToken
        )
    }

    private func executeShortcut(
        action: ActionSpec,
        target: ResolvedSpatialTarget?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        guard let rawCombo = action.parameters.keyCombo,
              let parsed = ShortcutKeyParser.parse(rawCombo) else {
            return .failed("Invalid or missing parameters.keyCombo.")
        }

        if let target {
            let targetPt: CGPoint
            switch await verifySpatialTargetPreFireGuard(
                for: target,
                snapshotEpoch: snapshotEpoch,
                abortToken: abortToken
            ) {
            case .verified(let verified):
                targetPt = verified.pointPt
            case .staleOrDrifted:
                return .droppedStaleEpochOrDrift
            case .aborted:
                return abortedOutcome(for: abortToken)
            }

            if !target.isAlreadyFocused {
                let focusResult = await ensureSpatialTargetFocused(
                    target: target,
                    targetPt: targetPt,
                    snapshotEpoch: snapshotEpoch,
                    stepIndex: stepIndex,
                    speedProfile: speedProfile,
                    abortToken: abortToken
                )
                switch focusResult {
                case .focused:
                    break
                case .droppedStaleEpochOrDrift:
                    return .droppedStaleEpochOrDrift
                case .failedOrAborted:
                    if abortToken.isAborted {
                        return abortedOutcome(for: abortToken)
                    }
                }
            }
        }

        _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }

        let source = sharedPrivateEventSource()
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: parsed.keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: parsed.keyCode, keyDown: false) else {
            return .failed("Failed to construct CGEvent for shortcut \(rawCombo).")
        }

        keyDown.flags = parsed.flags
        keyUp.flags = parsed.flags
        nonce.stamp(keyDown)
        nonce.stamp(keyUp)

        if isHoldOrFreezeActive {
            _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
        }
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }
        let emittedTicks = clock.nowTicks()
        cgEventSink(keyDown)
        if !abortToken.isAborted {
            cgEventSink(keyUp)
        }
        let record = appendRecord(stepIndex: stepIndex, kind: .cgKeyShortcut, ticks: emittedTicks)

        await settleAfterAction(speedProfile: speedProfile, abortToken: abortToken)
        return .executed(record)
    }

    private func executeScroll(
        action: ActionSpec,
        target: ResolvedSpatialTarget?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        var scrollPointPt = currentCursorPt

        if let target {
            switch await verifySpatialTargetPreFireGuard(
                for: target,
                snapshotEpoch: snapshotEpoch,
                abortToken: abortToken
            ) {
            case .verified(let verified):
                scrollPointPt = verified.pointPt
            case .staleOrDrifted:
                return .droppedStaleEpochOrDrift
            case .aborted:
                return abortedOutcome(for: abortToken)
            }

            let stepStartTicks = clock.nowTicks()
            let eased = await easeCursor(
                to: scrollPointPt,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                stepStartTicks: stepStartTicks,
                abortToken: abortToken
            )
            guard eased else {
                return abortedOutcome(for: abortToken)
            }
        }

        let didHold = await waitWhileHeldOrFrozen(abortToken: abortToken)
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }
        if didHold, let target {
            switch await verifySpatialTargetPreFireGuard(
                for: target,
                snapshotEpoch: snapshotEpoch,
                abortToken: abortToken
            ) {
            case .verified(let refreshed):
                scrollPointPt = refreshed.pointPt
            case .staleOrDrifted:
                return .droppedStaleEpochOrDrift
            case .aborted:
                return abortedOutcome(for: abortToken)
            }
        }

        let deltaX = Int32((action.parameters.scrollDeltaXPt ?? 0).rounded())
        let deltaY = Int32((action.parameters.scrollDeltaYPt ?? 0).rounded())
        let source = sharedPrivateEventSource()

        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ) else {
            return .failed("Failed to construct scroll CGEvent.")
        }

        scrollEvent.location = scrollPointPt
        nonce.stamp(scrollEvent)

        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }
        let emittedTicks = clock.nowTicks()
        cgEventSink(scrollEvent)
        currentCursorPt = scrollPointPt
        let record = appendRecord(stepIndex: stepIndex, kind: .cgScroll, ticks: emittedTicks)

        await settleAfterAction(speedProfile: speedProfile, abortToken: abortToken)
        return .executed(record)
    }

    private enum DragDestinationResolution: Sendable {
        case resolved(CGPoint)
        case unresolvable
        case staleOrDrifted
        case aborted
    }

    private func resolveDragDestinationPoint(
        action: ActionSpec,
        targetContext: MotorTargetContext,
        windowDriftOffsetPt: CGVector,
        snapshotEpoch: UInt64,
        abortToken: AbortToken
    ) async -> DragDestinationResolution {
        if let rawDestID = action.parameters.dragToCandidateID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDestID.isEmpty {
            guard let destCandidate = targetContext.dragDestinationCandidate,
                  destCandidate.id == rawDestID else {
                return .unresolvable
            }
            let classifiedDest: ResolvedSpatialTarget
            switch Self.classifyCandidateTarget(destCandidate, targetContext: targetContext) {
            case .resolved(let resolved):
                classifiedDest = resolved
            case .none, .unresolvable:
                return .unresolvable
            }
            switch await verifySpatialTargetPreFireGuard(
                for: classifiedDest,
                snapshotEpoch: snapshotEpoch,
                abortToken: abortToken
            ) {
            case .verified(let verifiedDest):
                return .resolved(verifiedDest.pointPt)
            case .staleOrDrifted:
                return .staleOrDrifted
            case .aborted:
                return .aborted
            }
        }

        guard let destX = action.parameters.dragToNormalizedX,
              let destY = action.parameters.dragToNormalizedY,
              destX.isFinite,
              destY.isFinite else {
            return .unresolvable
        }

        if destX >= 0.0 && destX <= 1.0 && destY >= 0.0 && destY <= 1.0 {
            if let roiCrop = targetContext.roiCrop,
               roiCrop.originPt.x.isFinite,
               roiCrop.originPt.y.isFinite,
               roiCrop.sizePt.width.isFinite,
               roiCrop.sizePt.height.isFinite,
               roiCrop.sizePt.width > 0,
               roiCrop.sizePt.height > 0 {
                let cropDest = roiCrop.quartzPoint(normalizedX: destX, normalizedY: destY)
                return .resolved(
                    CGPoint(
                        x: cropDest.x + windowDriftOffsetPt.dx,
                        y: cropDest.y + windowDriftOffsetPt.dy
                    )
                )
            }
            let mainBounds = CGDisplayBounds(CGMainDisplayID())
            return .resolved(
                CGPoint(
                    x: mainBounds.origin.x + CGFloat(destX) * mainBounds.width,
                    y: mainBounds.origin.y + CGFloat(destY) * mainBounds.height
                )
            )
        }

        return .resolved(
            CGPoint(
                x: CGFloat(destX) + windowDriftOffsetPt.dx,
                y: CGFloat(destY) + windowDriftOffsetPt.dy
            )
        )
    }

    private func executeDrag(
        action: ActionSpec,
        target: ResolvedSpatialTarget?,
        targetContext: MotorTargetContext,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        guard let target else {
            return .targetUnresolvable
        }

        var startVerified: VerifiedSpatialTargetPoint
        switch await verifySpatialTargetPreFireGuard(
            for: target,
            snapshotEpoch: snapshotEpoch,
            abortToken: abortToken
        ) {
        case .verified(let verified):
            startVerified = verified
        case .staleOrDrifted:
            return .droppedStaleEpochOrDrift
        case .aborted:
            return abortedOutcome(for: abortToken)
        }

        var destinationPt: CGPoint
        switch await resolveDragDestinationPoint(
            action: action,
            targetContext: targetContext,
            windowDriftOffsetPt: startVerified.windowDriftOffsetPt,
            snapshotEpoch: snapshotEpoch,
            abortToken: abortToken
        ) {
        case .resolved(let pt):
            destinationPt = pt
        case .unresolvable:
            return .targetUnresolvable
        case .staleOrDrifted:
            return .droppedStaleEpochOrDrift
        case .aborted:
            return abortedOutcome(for: abortToken)
        }

        var startPt = startVerified.pointPt
        let stepStartTicks = clock.nowTicks()
        let easedToStart = await easeCursor(
            to: startPt,
            stepIndex: stepIndex,
            speedProfile: speedProfile,
            stepStartTicks: stepStartTicks,
            abortToken: abortToken
        )
        guard easedToStart else {
            return abortedOutcome(for: abortToken)
        }

        let didHold = await waitWhileHeldOrFrozen(abortToken: abortToken)
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }
        if didHold {
            switch await verifySpatialTargetPreFireGuard(
                for: target,
                snapshotEpoch: snapshotEpoch,
                abortToken: abortToken
            ) {
            case .verified(let refreshedStart):
                startVerified = refreshedStart
                startPt = refreshedStart.pointPt
            case .staleOrDrifted:
                return .droppedStaleEpochOrDrift
            case .aborted:
                return abortedOutcome(for: abortToken)
            }

            switch await resolveDragDestinationPoint(
                action: action,
                targetContext: targetContext,
                windowDriftOffsetPt: startVerified.windowDriftOffsetPt,
                snapshotEpoch: snapshotEpoch,
                abortToken: abortToken
            ) {
            case .resolved(let refreshedDest):
                destinationPt = refreshedDest
            case .unresolvable:
                return .targetUnresolvable
            case .staleOrDrifted:
                return .droppedStaleEpochOrDrift
            case .aborted:
                return abortedOutcome(for: abortToken)
            }
        }

        let source = sharedPrivateEventSource()
        guard let downEvent = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseDown,
            mouseCursorPosition: startPt,
            mouseButton: .left
        ) else {
            return .failed("Failed to construct drag mouseDown CGEvent.")
        }
        nonce.stamp(downEvent)

        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }
        cgEventSink(downEvent)
        currentCursorPt = startPt

        let dragTickCount = max(1, speedProfile.easeDurationMs / Self.cursorEaseFrameIntervalMs)
        let dragStartTicks = clock.nowTicks()
        let dragDurationNs = max(speedProfile.easeDurationNs, 15_000_000)

        for tickIndex in 1...dragTickCount {
            let progress = Double(tickIndex) / Double(dragTickCount)
            let targetTickOffsetNs = UInt64((Double(dragDurationNs) * progress).rounded())
            let tickDeadline = dragStartTicks + MonotonicTime.nanosecondsToTicks(targetTickOffsetNs)
            await clock.sleep(untilContinuousTicks: tickDeadline, abortToken: abortToken)

            _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
            if abortToken.isAborted {
                return abortedOutcome(for: abortToken)
            }

            let easedProgress = Self.cubicEaseInOut(progress)
            let dragPt = Self.interpolate(from: startPt, to: destinationPt, t: easedProgress)
            guard let dragEvent = CGEvent(
                mouseEventSource: source,
                mouseType: .leftMouseDragged,
                mouseCursorPosition: dragPt,
                mouseButton: .left
            ) else {
                return .failed("Failed to construct drag move CGEvent.")
            }
            nonce.stamp(dragEvent)

            if abortToken.isAborted {
                return abortedOutcome(for: abortToken)
            }
            cgEventSink(dragEvent)
            currentCursorPt = dragPt
        }

        _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }

        guard let upEvent = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseUp,
            mouseCursorPosition: destinationPt,
            mouseButton: .left
        ) else {
            return .failed("Failed to construct drag mouseUp CGEvent.")
        }
        nonce.stamp(upEvent)

        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }
        let completedTicks = clock.nowTicks()
        cgEventSink(upEvent)
        currentCursorPt = destinationPt
        let record = appendRecord(stepIndex: stepIndex, kind: .cgMouseDrag, ticks: completedTicks)

        await settleAfterAction(speedProfile: speedProfile, abortToken: abortToken)
        return .executed(record)
    }

    private func executeActivateApp(
        action: ActionSpec,
        candidate: CandidateElement?,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        guard let bundleID = action.parameters.bundleIdentifier ?? candidate?.bundleID,
              !bundleID.isEmpty else {
            return .failed("activateApp requires parameters.bundleIdentifier.")
        }

        _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }

        guard appActivator(bundleID) else {
            return .failed("Failed to activate application \(bundleID).")
        }

        let record = recordDispatch(stepIndex: stepIndex, kind: .activateApp)
        await settleAfterAction(speedProfile: speedProfile, abortToken: abortToken)
        return .executed(record)
    }

    // MARK: - Cursor Easing, Primary Click & Unicode Typing Primitives

    private func sharedPrivateEventSource() -> CGEventSource? {
        if let existing = cachedPrivateEventSource {
            return existing
        }
        let created = CGEventSource(stateID: .privateState)
        cachedPrivateEventSource = created
        return created
    }

    private func easeCursor(
        to destinationPt: CGPoint,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        stepStartTicks: UInt64,
        abortToken: AbortToken
    ) async -> Bool {
        let originPt = currentCursorPt
        let easeMs = speedProfile.easeDurationMs
        let source = sharedPrivateEventSource()

        if easeMs <= 0 {
            _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
            guard !abortToken.isAborted else {
                return false
            }
            guard let warpEvent = CGEvent(
                mouseEventSource: source,
                mouseType: .mouseMoved,
                mouseCursorPosition: destinationPt,
                mouseButton: .left
            ) else {
                return false
            }
            nonce.stamp(warpEvent)

            guard !abortToken.isAborted else {
                return false
            }
            let emittedTicks = clock.nowTicks()
            cgEventSink(warpEvent)
            currentCursorPt = destinationPt
            _ = appendRecord(stepIndex: stepIndex, kind: .cgCursorEaseMove, ticks: emittedTicks)
            return true
        }

        let tickCount = max(1, Int(ceil(Double(easeMs) / Double(Self.cursorEaseFrameIntervalMs))))
        let totalEaseNs = speedProfile.easeDurationNs

        for tickIndex in 1...tickCount {
            let linearProgress = Double(tickIndex) / Double(tickCount)
            let tickOffsetNs = UInt64((Double(totalEaseNs) * linearProgress).rounded())
            let tickTargetTicks = stepStartTicks + MonotonicTime.nanosecondsToTicks(tickOffsetNs)

            await clock.sleep(untilContinuousTicks: tickTargetTicks, abortToken: abortToken)
            if abortToken.isAborted {
                return false
            }

            _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
            if abortToken.isAborted {
                return false
            }

            let easedT = (tickIndex == tickCount) ? 1.0 : Self.cubicEaseInOut(linearProgress)
            let tickPt = (tickIndex == tickCount)
                ? destinationPt
                : Self.interpolate(from: originPt, to: destinationPt, t: easedT)

            guard let moveEvent = CGEvent(
                mouseEventSource: source,
                mouseType: .mouseMoved,
                mouseCursorPosition: tickPt,
                mouseButton: .left
            ) else {
                return false
            }
            nonce.stamp(moveEvent)

            // Mandatory per-tick abort check immediately preceding CGEvent emission.
            guard !abortToken.isAborted else {
                return false
            }
            let emittedTicks = clock.nowTicks()
            cgEventSink(moveEvent)
            currentCursorPt = tickPt
            _ = appendRecord(stepIndex: stepIndex, kind: .cgCursorEaseMove, ticks: emittedTicks)
        }

        return true
    }

    private func emitPrimaryClick(
        at targetPt: CGPoint,
        candidate: CandidateElement?,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        abortToken: AbortToken
    ) async -> MotorDispatchRecord? {
        _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
        guard !abortToken.isAborted else {
            return nil
        }

        if let candidate, !candidate.isOCRCandidate, let axPerformer {
            guard !abortToken.isAborted else {
                return nil
            }
            let dispatchTicks = clock.nowTicks()
            let pressedViaAX = await axPerformer.performPress(epoch: snapshotEpoch, candidateID: candidate.id)
            if pressedViaAX {
                return appendRecord(stepIndex: stepIndex, kind: .axPerformPress, ticks: dispatchTicks)
            }
            _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
            guard !abortToken.isAborted else {
                return nil
            }
        }

        return postMouseClickSequence(
            at: targetPt,
            button: .left,
            downType: .leftMouseDown,
            upType: .leftMouseUp,
            clickCount: 1,
            recordKind: .cgMouseClick,
            stepIndex: stepIndex,
            abortToken: abortToken
        )
    }

    private func postMouseClickSequence(
        at pointPt: CGPoint,
        button: CGMouseButton,
        downType: CGEventType,
        upType: CGEventType,
        clickCount: Int,
        recordKind: MotorDispatchKind,
        stepIndex: Int,
        abortToken: AbortToken
    ) -> MotorDispatchRecord? {
        guard !abortToken.isAborted else {
            return nil
        }

        let source = sharedPrivateEventSource()
        var pairs: [(down: CGEvent, up: CGEvent)] = []
        pairs.reserveCapacity(clickCount)

        for clickState in 1...max(1, clickCount) {
            guard let down = CGEvent(
                mouseEventSource: source,
                mouseType: downType,
                mouseCursorPosition: pointPt,
                mouseButton: button
            ),
            let up = CGEvent(
                mouseEventSource: source,
                mouseType: upType,
                mouseCursorPosition: pointPt,
                mouseButton: button
            ) else {
                return nil
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            nonce.stamp(down)
            nonce.stamp(up)
            pairs.append((down, up))
        }

        guard !abortToken.isAborted else {
            return nil
        }
        let emittedTicks = clock.nowTicks()
        for pair in pairs {
            guard !abortToken.isAborted else {
                return nil
            }
            cgEventSink(pair.down)
            if !abortToken.isAborted {
                cgEventSink(pair.up)
            }
        }
        currentCursorPt = pointPt
        return appendRecord(stepIndex: stepIndex, kind: recordKind, ticks: emittedTicks)
    }

    private enum TargetFocusOutcome: Sendable {
        case focused
        case droppedStaleEpochOrDrift
        case failedOrAborted
    }

    private func ensureSpatialTargetFocused(
        target: ResolvedSpatialTarget,
        targetPt: CGPoint,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> TargetFocusOutcome {
        switch target {
        case .axCandidate(let candidate):
            let ok = await ensureCandidateFocused(
                candidate: candidate,
                targetPt: targetPt,
                snapshotEpoch: snapshotEpoch,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                abortToken: abortToken
            )
            return ok ? .focused : .failedOrAborted

        case .ocrCandidate(let candidate, _) where candidate.focused:
            return abortToken.isAborted ? .failedOrAborted : .focused

        case .ocrCandidate, .roiPoint:
            var focusPointPt = targetPt
            let startTicks = clock.nowTicks()
            let eased = await easeCursor(
                to: focusPointPt,
                stepIndex: stepIndex,
                speedProfile: speedProfile,
                stepStartTicks: startTicks,
                abortToken: abortToken
            )
            guard eased else {
                return .failedOrAborted
            }

            let clickTicks = startTicks + MonotonicTime.nanosecondsToTicks(speedProfile.clickOffsetNs)
            await clock.sleep(untilContinuousTicks: clickTicks, abortToken: abortToken)
            if abortToken.isAborted {
                return .failedOrAborted
            }

            let didHold = await waitWhileHeldOrFrozen(abortToken: abortToken)
            guard !abortToken.isAborted else {
                return .failedOrAborted
            }
            if didHold {
                switch await verifySpatialTargetPreFireGuard(
                    for: target,
                    snapshotEpoch: snapshotEpoch,
                    abortToken: abortToken
                ) {
                case .verified(let refreshed):
                    focusPointPt = refreshed.pointPt
                case .staleOrDrifted:
                    return .droppedStaleEpochOrDrift
                case .aborted:
                    return .failedOrAborted
                }
            }

            let clicked = postMouseClickSequence(
                at: focusPointPt,
                button: .left,
                downType: .leftMouseDown,
                upType: .leftMouseUp,
                clickCount: 1,
                recordKind: .cgMouseClick,
                stepIndex: stepIndex,
                abortToken: abortToken
            ) != nil
            return clicked ? .focused : .failedOrAborted
        }
    }

    private func ensureCandidateFocused(
        candidate: CandidateElement,
        targetPt: CGPoint,
        snapshotEpoch: UInt64,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> Bool {
        _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
        if abortToken.isAborted {
            return false
        }

        if let axPerformer {
            let focusedByAX = await axPerformer.focusElement(epoch: snapshotEpoch, candidateID: candidate.id)
            if focusedByAX {
                return !abortToken.isAborted
            }
            if abortToken.isAborted {
                return false
            }
        }

        if candidate.focused {
            return true
        }

        let startTicks = clock.nowTicks()
        let eased = await easeCursor(
            to: targetPt,
            stepIndex: stepIndex,
            speedProfile: speedProfile,
            stepStartTicks: startTicks,
            abortToken: abortToken
        )
        guard eased else {
            return false
        }

        let clickTicks = startTicks + MonotonicTime.nanosecondsToTicks(speedProfile.clickOffsetNs)
        await clock.sleep(untilContinuousTicks: clickTicks, abortToken: abortToken)
        _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
        guard !abortToken.isAborted else {
            return false
        }

        return postMouseClickSequence(
            at: targetPt,
            button: .left,
            downType: .leftMouseDown,
            upType: .leftMouseUp,
            clickCount: 1,
            recordKind: .cgMouseClick,
            stepIndex: stepIndex,
            abortToken: abortToken
        ) != nil
    }

    private func emitChunkedUnicodeString(
        _ text: String,
        stepIndex: Int,
        speedProfile: ActionSpeedProfile,
        abortToken: AbortToken
    ) async -> MotorOutcome {
        _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
        if abortToken.isAborted {
            return abortedOutcome(for: abortToken)
        }

        if text.isEmpty {
            let record = recordDispatch(stepIndex: stepIndex, kind: .cgKeyUnicode)
            await settleAfterAction(speedProfile: speedProfile, abortToken: abortToken)
            return .executed(record)
        }

        let chunks = Self.chunkUTF16CodeUnits(of: text, maxUTF16UnitsPerChunk: maxUnicodeChunkUTF16Count)
        let source = sharedPrivateEventSource()
        var latestRecord: MotorDispatchRecord?

        for chunk in chunks {
            _ = await waitWhileHeldOrFrozen(abortToken: abortToken)
            if abortToken.isAborted {
                return abortedOutcome(for: abortToken)
            }

            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
                return .failed("Failed to construct Unicode keyboard CGEvent.")
            }

            chunk.withUnsafeBufferPointer { buffer in
                keyDown.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
                keyUp.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
            }
            nonce.stamp(keyDown)
            nonce.stamp(keyUp)

            if abortToken.isAborted {
                return abortedOutcome(for: abortToken)
            }
            let emittedTicks = clock.nowTicks()
            cgEventSink(keyDown)
            if !abortToken.isAborted {
                cgEventSink(keyUp)
            }
            latestRecord = appendRecord(stepIndex: stepIndex, kind: .cgKeyUnicode, ticks: emittedTicks)
        }

        guard let finalRecord = latestRecord else {
            return .failed("No Unicode key chunks were emitted.")
        }

        await settleAfterAction(speedProfile: speedProfile, abortToken: abortToken)
        return .executed(finalRecord)
    }

    /// Splits a Swift `String` into UTF-16 `UniChar` chunks without ever splitting a UTF-16 surrogate pair
    /// or breaking ordinary extended grapheme clusters when they fit within `maxUTF16UnitsPerChunk`.
    public static func chunkUTF16CodeUnits(
        of text: String,
        maxUTF16UnitsPerChunk: Int = ActionExecutor.defaultMaxUnicodeChunkUTF16Count
    ) -> [[UniChar]] {
        let limit = max(2, min(maxUTF16UnitsPerChunk, 20))
        var result: [[UniChar]] = []
        var activeChunk: [UniChar] = []
        activeChunk.reserveCapacity(limit)

        for character in text {
            let charUnits = Array(String(character).utf16)
            if charUnits.count <= limit {
                if !activeChunk.isEmpty && activeChunk.count + charUnits.count > limit {
                    result.append(activeChunk)
                    activeChunk.removeAll(keepingCapacity: true)
                }
                activeChunk.append(contentsOf: charUnits)
            } else {
                if !activeChunk.isEmpty {
                    result.append(activeChunk)
                    activeChunk.removeAll(keepingCapacity: true)
                }
                for scalar in String(character).unicodeScalars {
                    let scalarUnits = Array(String(scalar).utf16)
                    if !activeChunk.isEmpty && activeChunk.count + scalarUnits.count > limit {
                        result.append(activeChunk)
                        activeChunk.removeAll(keepingCapacity: true)
                    }
                    activeChunk.append(contentsOf: scalarUnits)
                }
            }
        }

        if !activeChunk.isEmpty {
            result.append(activeChunk)
        }
        return result
    }

    // MARK: - Hold, Settle & Dispatch Log Helpers

    private var isHoldOrFreezeActive: Bool {
        composerHoldGate.isFrozen || convergenceFreezeGate.isFrozen
    }

    private func waitWhileHeldOrFrozen(abortToken: AbortToken) async -> Bool {
        var didSuspend = false
        while !abortToken.isAborted && !Task.isCancelled {
            if composerHoldGate.isFrozen {
                didSuspend = true
                await composerHoldGate.waitUntilUnfrozenOrAborted(abortToken: abortToken)
                continue
            }
            if convergenceFreezeGate.isFrozen {
                didSuspend = true
                await convergenceFreezeGate.waitUntilUnfrozenOrAborted(abortToken: abortToken)
                continue
            }
            break
        }
        return didSuspend
    }

    private func settleAfterAction(speedProfile: ActionSpeedProfile, abortToken: AbortToken) async {
        guard speedProfile.settleDurationNs > 0 && !abortToken.isAborted else {
            return
        }
        let targetTicks = clock.nowTicks() + MonotonicTime.nanosecondsToTicks(speedProfile.settleDurationNs)
        await clock.sleep(untilContinuousTicks: targetTicks, abortToken: abortToken)
    }

    private func abortedOutcome(for token: AbortToken) -> MotorOutcome {
        .aborted(convergenceFreezeGate.abortBranch(for: token))
    }

    private func recordDispatch(stepIndex: Int, kind: MotorDispatchKind) -> MotorDispatchRecord {
        appendRecord(stepIndex: stepIndex, kind: kind, ticks: clock.nowTicks())
    }

    private func appendRecord(
        stepIndex: Int,
        kind: MotorDispatchKind,
        ticks: UInt64
    ) -> MotorDispatchRecord {
        let record = MotorDispatchRecord(
            stepIndex: stepIndex,
            kind: kind,
            emittedAtContinuousTicks: ticks
        )
        dispatchLog.append(record)
        return record
    }

    private static func cubicEaseInOut(_ t: Double) -> Double {
        let clamped = min(max(t, 0.0), 1.0)
        return clamped * clamped * (3.0 - 2.0 * clamped)
    }

    private static func interpolate(from a: CGPoint, to b: CGPoint, t: Double) -> CGPoint {
        CGPoint(
            x: a.x + (b.x - a.x) * CGFloat(t),
            y: a.y + (b.y - a.y) * CGFloat(t)
        )
    }
}

// MARK: - US-ANSI Virtual Key & Modifier Shortcut Parser

enum ShortcutKeyParser {
    struct ParsedShortcut: Sendable, Equatable {
        let keyCode: CGKeyCode
        let flags: CGEventFlags
    }

    static func parse(_ rawCombo: String) -> ParsedShortcut? {
        var working = rawCombo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else {
            return nil
        }

        var flags: CGEventFlags = []
        let symbolModifiers: [(Character, CGEventFlags)] = [
            ("\u{2318}", .maskCommand),   // ⌘
            ("\u{21E7}", .maskShift),     // ⇧
            ("\u{2325}", .maskAlternate), // ⌥
            ("\u{2303}", .maskControl)    // ⌃
        ]

        var strippedSymbols = ""
        for ch in working {
            if let match = symbolModifiers.first(where: { $0.0 == ch }) {
                flags.insert(match.1)
            } else {
                strippedSymbols.append(ch)
            }
        }
        working = strippedSymbols

        let tokens = working
            .split(separator: "+", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }

        guard !tokens.isEmpty else {
            return nil
        }

        var resolvedKeyCode: CGKeyCode?
        for token in tokens {
            switch token {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            default:
                guard resolvedKeyCode == nil, let code = keyCodeMap[token] else {
                    return nil
                }
                resolvedKeyCode = code
            }
        }

        guard let finalCode = resolvedKeyCode else {
            return nil
        }
        return ParsedShortcut(keyCode: finalCode, flags: flags)
    }

    private static let keyCodeMap: [String: CGKeyCode] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
        "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
        "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
        "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
        "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, "`": 0x32,
        "return": 0x24, "enter": 0x24,
        "tab": 0x30,
        "space": 0x31,
        "delete": 0x33, "backspace": 0x33, "\u{232B}": 0x33,
        "escape": 0x35, "esc": 0x35,
        "forwarddelete": 0x75, "\u{2326}": 0x75,
        "left": 0x7B, "leftarrow": 0x7B,
        "right": 0x7C, "rightarrow": 0x7C,
        "down": 0x7D, "downarrow": 0x7D,
        "up": 0x7E, "uparrow": 0x7E,
        "home": 0x73,
        "end": 0x77,
        "pageup": 0x74,
        "pagedown": 0x79,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61,
        "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F
    ]
}
