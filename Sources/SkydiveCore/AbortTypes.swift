import CoreGraphics
import Foundation
import Synchronization
import os

private struct AbortCallback: Sendable {
    let id: UUID
    let invoke: @Sendable () -> Void
}

private struct EpochBumpResult: Sendable {
    let newEpoch: UInt64
    let drainedCallbacks: [AbortCallback]
}

private struct CallbackRegistrationOutcome: Sendable {
    let fireImmediately: Bool
}

public final class AbortEpochSource: Sendable {
    public let identifier: UUID
    private let epochStorage: Atomic<UInt64>
    private let callbacks: OSAllocatedUnfairLock<[UInt64: [AbortCallback]]>

    public init(initialEpoch: UInt64 = 1) {
        self.identifier = UUID()
        self.epochStorage = Atomic<UInt64>(initialEpoch)
        self.callbacks = OSAllocatedUnfairLock(initialState: [:])
    }

    public var currentEpoch: UInt64 {
        epochStorage.load(ordering: .acquiring)
    }

    public func issueToken(isSessionActing: Bool = true) -> AbortToken {
        AbortToken(epoch: currentEpoch, source: self, isSessionActing: isSessionActing)
    }

    @discardableResult
    public func bumpEpoch() -> UInt64 {
        let (newEpoch, invokeCallbacks) = bumpEpochDeferringCallbacks()
        invokeCallbacks()
        return newEpoch
    }

    public func bumpEpochDeferringCallbacks() -> (newEpoch: UInt64, invokeCallbacks: @Sendable () -> Void) {
        let result: EpochBumpResult = callbacks.withLock { [self] table in
            let nextEpoch = self.epochStorage.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
            var collected: [AbortCallback] = []
            let expiredKeys = table.keys.filter { $0 < nextEpoch }
            for key in expiredKeys {
                if let list = table.removeValue(forKey: key) {
                    collected.append(contentsOf: list)
                }
            }
            return EpochBumpResult(newEpoch: nextEpoch, drainedCallbacks: collected)
        }
        let invokeCallbacks: @Sendable () -> Void = {
            for callback in result.drainedCallbacks {
                callback.invoke()
            }
        }
        return (newEpoch: result.newEpoch, invokeCallbacks: invokeCallbacks)
    }

    fileprivate func registerCallback(
        forEpoch tokenEpoch: UInt64,
        handler: @escaping @Sendable () -> Void
    ) {
        _ = registerCancellableCallback(forEpoch: tokenEpoch, handler: handler)
    }

    public func registerCancellableCallback(
        forEpoch tokenEpoch: UInt64,
        handler: @escaping @Sendable () -> Void
    ) -> UUID? {
        let id = UUID()
        let wrapped = AbortCallback(id: id, invoke: handler)
        let outcome: CallbackRegistrationOutcome = callbacks.withLock { [self] table in
            if self.epochStorage.load(ordering: .acquiring) != tokenEpoch {
                return CallbackRegistrationOutcome(fireImmediately: true)
            }
            table[tokenEpoch, default: []].append(wrapped)
            return CallbackRegistrationOutcome(fireImmediately: false)
        }
        if outcome.fireImmediately {
            wrapped.invoke()
            return nil
        }
        return id
    }

    public func unregisterCallback(id: UUID, forEpoch tokenEpoch: UInt64) {
        callbacks.withLock { table in
            guard var list = table[tokenEpoch] else { return }
            list.removeAll { $0.id == id }
            if list.isEmpty {
                table.removeValue(forKey: tokenEpoch)
            } else {
                table[tokenEpoch] = list
            }
        }
    }

    internal var registeredCallbackCountForTesting: Int {
        callbacks.withLock { table in
            table.values.reduce(0) { $0 + $1.count }
        }
    }
}

private struct LinkedAbortCondition: Sendable, Equatable {
    let epoch: UInt64
    let source: AbortEpochSource

    var isAborted: Bool {
        source.currentEpoch != epoch
    }

    static func == (lhs: LinkedAbortCondition, rhs: LinkedAbortCondition) -> Bool {
        lhs.epoch == rhs.epoch && lhs.source.identifier == rhs.source.identifier
    }
}

public struct AbortToken: Sendable, Equatable {
    public let epoch: UInt64
    public let isSessionActing: Bool
    private let source: AbortEpochSource
    private let linkedConditions: [LinkedAbortCondition]

    private init(
        epoch: UInt64,
        source: AbortEpochSource,
        isSessionActing: Bool,
        linkedConditions: [LinkedAbortCondition]
    ) {
        self.epoch = epoch
        self.source = source
        self.isSessionActing = isSessionActing
        self.linkedConditions = linkedConditions
    }

    public init(epoch: UInt64, source: AbortEpochSource, isSessionActing: Bool = true) {
        self.init(epoch: epoch, source: source, isSessionActing: isSessionActing, linkedConditions: [])
    }

    public init(source: AbortEpochSource = AbortEpochSource(), isSessionActing: Bool = true) {
        self.init(epoch: source.currentEpoch, source: source, isSessionActing: isSessionActing, linkedConditions: [])
    }

    public static var never: AbortToken {
        AbortEpochSource(initialEpoch: 1).issueToken(isSessionActing: false)
    }

    public static var preAborted: AbortToken {
        let source = AbortEpochSource(initialEpoch: 1)
        let token = source.issueToken(isSessionActing: true)
        source.bumpEpoch()
        return token
    }

    public var currentGlobalEpoch: UInt64 {
        source.currentEpoch
    }

    public var isPrimaryAborted: Bool {
        source.currentEpoch != epoch
    }

    public var isAborted: Bool {
        isPrimaryAborted || linkedConditions.contains(where: \.isAborted)
    }

    public func linked(with secondary: AbortToken) -> AbortToken {
        let combined = linkedConditions
            + [LinkedAbortCondition(epoch: secondary.epoch, source: secondary.source)]
            + secondary.linkedConditions
        return AbortToken(
            epoch: epoch,
            source: source,
            isSessionActing: isSessionActing,
            linkedConditions: combined
        )
    }

    public func throwIfAborted() throws {
        if isAborted {
            throw ProviderError.cancelled
        }
    }

    public func onAbort(_ handler: @escaping @Sendable () -> Void) {
        _ = onAbortCancellable(handler)
    }

    public func onAbortCancellable(_ handler: @escaping @Sendable () -> Void) -> (@Sendable () -> Void) {
        if linkedConditions.isEmpty {
            guard let callbackID = source.registerCancellableCallback(forEpoch: epoch, handler: handler) else {
                return {}
            }
            let capturedSource = source
            let capturedEpoch = epoch
            let removed = OSAllocatedUnfairLock<Bool>(initialState: false)
            return {
                let shouldRemove = removed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldRemove {
                    capturedSource.unregisterCallback(id: callbackID, forEpoch: capturedEpoch)
                }
            }
        }

        let fired = OSAllocatedUnfairLock<Bool>(initialState: false)
        let fireOnce: @Sendable () -> Void = {
            let shouldFire = fired.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if shouldFire {
                handler()
            }
        }

        var registrations: [(source: AbortEpochSource, epoch: UInt64, id: UUID)] = []
        let allConditions: [(source: AbortEpochSource, epoch: UInt64)] = [(source, epoch)]
            + linkedConditions.map { ($0.source, $0.epoch) }
        for condition in allConditions {
            guard let callbackID = condition.source.registerCancellableCallback(
                forEpoch: condition.epoch,
                handler: fireOnce
            ) else {
                for existing in registrations {
                    existing.source.unregisterCallback(id: existing.id, forEpoch: existing.epoch)
                }
                return {}
            }
            registrations.append((condition.source, condition.epoch, callbackID))
        }
        let capturedRegistrations = registrations
        let removed = OSAllocatedUnfairLock<Bool>(initialState: false)
        return {
            let shouldRemove = removed.withLock { flag -> Bool in
                if flag { return false }
                flag = true
                return true
            }
            if shouldRemove {
                for entry in capturedRegistrations {
                    entry.source.unregisterCallback(id: entry.id, forEpoch: entry.epoch)
                }
            }
        }
    }

    public static func == (lhs: AbortToken, rhs: AbortToken) -> Bool {
        lhs.epoch == rhs.epoch
            && lhs.source.identifier == rhs.source.identifier
            && lhs.linkedConditions == rhs.linkedConditions
    }
}

public enum AbortTriggerBranch: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case nonSkydiveTakeover = "non_skydive_takeover"
    case ownSurfaceHUDStop = "own_surface_hud_stop"
    case escDoublePress = "esc_double_press"
    case reviewCancel = "review_cancel"
    case modelSwitch = "model_switch"

    public var resultingSessionState: SessionState {
        switch self {
        case .nonSkydiveTakeover:
            return .paused(.manualTakeover)
        case .ownSurfaceHUDStop, .escDoublePress, .reviewCancel:
            return .stopped
        case .modelSwitch:
            return .paused(.modelChanged)
        }
    }
}

public struct AbortEvent: Sendable, Equatable, Hashable, Codable {
    public var newEpoch: UInt64
    public var branch: AbortTriggerBranch
    public var triggerAtContinuousTicks: UInt64
    public var cutoffCompletedAtContinuousTicks: UInt64

    public init(
        newEpoch: UInt64,
        branch: AbortTriggerBranch,
        triggerAtContinuousTicks: UInt64,
        cutoffCompletedAtContinuousTicks: UInt64
    ) {
        self.newEpoch = newEpoch
        self.branch = branch
        self.triggerAtContinuousTicks = triggerAtContinuousTicks
        self.cutoffCompletedAtContinuousTicks = cutoffCompletedAtContinuousTicks
    }

    public var resultingSessionState: SessionState {
        branch.resultingSessionState
    }

    public var cutoffLatencyNs: UInt64 {
        MonotonicTime.elapsedNanoseconds(
            from: triggerAtContinuousTicks,
            to: cutoffCompletedAtContinuousTicks
        )
    }

    public var cutoffLatencyMs: Double {
        MonotonicTime.elapsedMilliseconds(
            from: triggerAtContinuousTicks,
            to: cutoffCompletedAtContinuousTicks
        )
    }
}

/// INVARIANT: Every rect MUST be in global top-left Quartz points (converted via QuartzScreenGeometry).
public struct OwnSurfaceSnapshot: Sendable, Equatable, Codable {
    public var hudRectQuartzPt: CGRect?
    public var settingsRectQuartzPt: CGRect?
    public var onboardingRectQuartzPt: CGRect?
    public var overlayDismissRectsQuartzPt: [CGRect] // [] in M1
    public var isComposerFocused: Bool

    public init(
        hudRectQuartzPt: CGRect? = nil,
        settingsRectQuartzPt: CGRect? = nil,
        onboardingRectQuartzPt: CGRect? = nil,
        overlayDismissRectsQuartzPt: [CGRect] = [],
        isComposerFocused: Bool = false
    ) {
        self.hudRectQuartzPt = hudRectQuartzPt
        self.settingsRectQuartzPt = settingsRectQuartzPt
        self.onboardingRectQuartzPt = onboardingRectQuartzPt
        self.overlayDismissRectsQuartzPt = overlayDismissRectsQuartzPt
        self.isComposerFocused = isComposerFocused
    }

    public static let empty = OwnSurfaceSnapshot()

    public var allInteractiveRectsQuartzPt: [CGRect] {
        var rects: [CGRect] = []
        if let hudRectQuartzPt {
            rects.append(hudRectQuartzPt)
        }
        if let settingsRectQuartzPt {
            rects.append(settingsRectQuartzPt)
        }
        if let onboardingRectQuartzPt {
            rects.append(onboardingRectQuartzPt)
        }
        rects.append(contentsOf: overlayDismissRectsQuartzPt)
        return rects
    }

    public func contains(quartzPointPt point: CGPoint) -> Bool {
        allInteractiveRectsQuartzPt.contains { $0.contains(point) }
    }
}

public final class OwnSurfaceBox: Sendable {
    private let lock: OSAllocatedUnfairLock<OwnSurfaceSnapshot>

    public init(initialSnapshot: OwnSurfaceSnapshot = .empty) {
        self.lock = OSAllocatedUnfairLock(initialState: initialSnapshot)
    }

    public func read() -> OwnSurfaceSnapshot {
        lock.withLock { $0 }
    }

    public func write(_ snapshot: OwnSurfaceSnapshot) {
        lock.withLock { $0 = snapshot }
    }

    public func update(_ mutate: @Sendable (inout OwnSurfaceSnapshot) -> Void) {
        lock.withLock { snapshot in
            mutate(&snapshot)
        }
    }
}
