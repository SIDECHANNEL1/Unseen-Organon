import CoreGraphics
import Foundation
import SkydiveCore
import Synchronization
import os

/// Per-session non-zero 64-bit value stamped into `CGEventField.eventSourceUserData`
/// on every synthetic `CGEvent` emitted by `ActionExecutor`.
public struct SyntheticEventNonce: Sendable, Equatable, Hashable, Codable {
    public let rawValue: UInt64

    public var eventSourceUserDataValue: Int64 {
        Int64(bitPattern: rawValue)
    }

    public init() {
        var generator = SystemRandomNumberGenerator()
        self = Self.random(using: &generator)
    }

    public init(rawValue: UInt64) {
        precondition(rawValue != 0, "SyntheticEventNonce must be non-zero so untagged events (0) never match.")
        self.rawValue = rawValue
    }

    public static func random<G: RandomNumberGenerator>(using generator: inout G) -> SyntheticEventNonce {
        for _ in 0..<16 {
            let candidate = generator.next()
            if candidate != 0 {
                return SyntheticEventNonce(rawValue: candidate)
            }
        }
        return SyntheticEventNonce(rawValue: 1)
    }

    public func stamp(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: eventSourceUserDataValue)
    }

    public func matches(_ event: CGEvent) -> Bool {
        matches(eventSourceUserData: event.getIntegerValueField(.eventSourceUserData))
    }

    public func matches(eventSourceUserData: Int64) -> Bool {
        rawValue != 0 && UInt64(bitPattern: eventSourceUserData) == rawValue
    }
}

// MARK: - Internal Single-Shot Continuation Helper

final class SingleShotContinuation: Sendable {
    private let storage: OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>

    init(_ continuation: CheckedContinuation<Void, Never>) {
        self.storage = OSAllocatedUnfairLock(initialState: continuation)
    }

    func resumeOnce() {
        let continuation = storage.withLock { slot -> CheckedContinuation<Void, Never>? in
            defer { slot = nil }
            return slot
        }
        continuation?.resume()
    }
}

// MARK: - Lock-Free Motor Freeze & Abort-Branch Coordination Gate

/// Coordinates immediate `< 10 ms` motor emission freezes (e.g. during HUD convergence)
/// and records the causal `AbortTriggerBranch` for tokens shared across a session nonce.
public final class MotorFreezeGate: Sendable {
    private struct State: Sendable {
        var nextGeneration: UInt64 = 0
        var latestAppliedGeneration: UInt64 = 0
        var waiters: [UUID: @Sendable () -> Void] = [:]
        var expiredEpochBranches: [UInt64: AbortTriggerBranch] = [:]
        var latestAbortBranch: AbortTriggerBranch?
    }

    private let frozenFlag: Atomic<Bool>
    private let stateLock: OSAllocatedUnfairLock<State>

    public init(initiallyFrozen: Bool = false) {
        self.frozenFlag = Atomic<Bool>(initiallyFrozen)
        self.stateLock = OSAllocatedUnfairLock(initialState: State())
    }

    public var isFrozen: Bool {
        frozenFlag.load(ordering: .acquiring)
    }

    public func allocateGeneration() -> UInt64 {
        stateLock.withLock { state in
            state.nextGeneration &+= 1
            return state.nextGeneration
        }
    }

    internal func setGenerationForTesting(_ gen: UInt64) {
        stateLock.withLock { state in
            state.nextGeneration = gen
            state.latestAppliedGeneration = gen
        }
    }

    public func setFrozen(_ frozen: Bool) {
        let callbacks: [@Sendable () -> Void] = stateLock.withLock { state in
            state.nextGeneration &+= 1
            state.latestAppliedGeneration = state.nextGeneration
            self.frozenFlag.store(frozen, ordering: .releasing)
            guard !frozen else {
                return []
            }
            let pending = Array(state.waiters.values)
            state.waiters.removeAll()
            return pending
        }
        for callback in callbacks {
            callback()
        }
    }

    public func setFrozen(_ frozen: Bool, generation: UInt64) {
        let callbacks: [@Sendable () -> Void] = stateLock.withLock { state in
            guard Int64(bitPattern: generation &- state.latestAppliedGeneration) > 0 else {
                return []
            }
            state.latestAppliedGeneration = generation
            self.frozenFlag.store(frozen, ordering: .releasing)
            guard !frozen else {
                return []
            }
            let pending = Array(state.waiters.values)
            state.waiters.removeAll()
            return pending
        }
        for callback in callbacks {
            callback()
        }
    }

    public func recordAbortBranch(_ branch: AbortTriggerBranch, forExpiredEpoch expiredEpoch: UInt64) {
        stateLock.withLock { state in
            state.latestAbortBranch = branch
            state.expiredEpochBranches[expiredEpoch] = branch
            if state.expiredEpochBranches.count > 128 {
                let threshold = expiredEpoch > 64 ? (expiredEpoch - 64) : 0
                state.expiredEpochBranches = state.expiredEpochBranches.filter { $0.key >= threshold }
            }
        }
    }

    public func abortBranch(for token: AbortToken) -> AbortTriggerBranch? {
        guard token.isPrimaryAborted else {
            return nil
        }
        return stateLock.withLock { state in
            state.expiredEpochBranches[token.epoch] ?? state.latestAbortBranch
        }
    }

    public func waitUntilUnfrozenOrAborted(abortToken: AbortToken) async {
        if abortToken.isAborted || !isFrozen || Task.isCancelled {
            return
        }

        let waiterID = UUID()
        let resumeBox = OSAllocatedUnfairLock<SingleShotContinuation?>(initialState: nil)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let singleShot = SingleShotContinuation(continuation)
                resumeBox.withLock { $0 = singleShot }

                let wakeImmediately = stateLock.withLock { state -> Bool in
                    if abortToken.isAborted || !self.frozenFlag.load(ordering: .acquiring) || Task.isCancelled {
                        return true
                    }
                    state.waiters[waiterID] = {
                        singleShot.resumeOnce()
                    }
                    return false
                }

                if wakeImmediately {
                    singleShot.resumeOnce()
                    return
                }

                abortToken.onAbort { [stateLock] in
                    _ = stateLock.withLock { $0.waiters.removeValue(forKey: waiterID) }
                    singleShot.resumeOnce()
                }
            }
        } onCancel: { [stateLock] in
            _ = stateLock.withLock { $0.waiters.removeValue(forKey: waiterID) }
            resumeBox.withLock { $0 }?.resumeOnce()
        }
    }
}

enum MotorFreezeRegistry {
    private struct WeakEntry: @unchecked Sendable {
        weak var gate: MotorFreezeGate?
    }

    private static let table = OSAllocatedUnfairLock<[UInt64: WeakEntry]>(initialState: [:])

    static func sharedGate(forNonce nonce: UInt64) -> MotorFreezeGate {
        table.withLock { entries in
            entries = entries.filter { $0.value.gate != nil }
            if let existing = entries[nonce]?.gate {
                return existing
            }
            let created = MotorFreezeGate()
            entries[nonce] = WeakEntry(gate: created)
            return created
        }
    }
}
