import Foundation
import os
import SkydiveCore

public enum EvalStage: String, Sendable, Equatable, Hashable, CaseIterable, Codable {
    case s1
    case s2
    case s3
    case s4
    case s5
    case s6
    case s7

    public var displayLabel: String {
        switch self {
        case .s1:
            return "S1_ProgressiveSTT"
        case .s2:
            return "S2_ObservationSnapshot"
        case .s3:
            return "S3_VisionOCRAndROI"
        case .s4:
            return "S4_PromptBudgetBuild"
        case .s5:
            return "S5_ModelDecision"
        case .s6:
            return "S6_MotorExecution"
        case .s7:
            return "S7_PostActionVerify"
        }
    }
}

public struct EvalStageIntervalToken: Sendable, Equatable {
    public let stage: EvalStage
    public let isActive: Bool
    public let startContinuousTicks: UInt64
    fileprivate let tokenID: UInt64

    fileprivate init(
        stage: EvalStage,
        isActive: Bool,
        startContinuousTicks: UInt64,
        tokenID: UInt64
    ) {
        self.stage = stage
        self.isActive = isActive
        self.startContinuousTicks = startContinuousTicks
        self.tokenID = tokenID
    }
}

/// Thread-safe `OSSignposter` + `mach_continuous_time()` `S1..S7` and `M5a` latency collector
/// for `SkydiveEval` runners (`WS-7`). Safe zero-side-effect no-op when `isEnabled == false`.
public final class SignpostInstrumentation: Sendable {
    public static let disabled = SignpostInstrumentation(isEnabled: false, emitOSSignposts: false)

    private struct ActiveInterval {
        let stage: EvalStage
        let startContinuousTicks: UInt64
        let signpostState: OSSignpostIntervalState?
    }

    private final class LockedStorage: @unchecked Sendable {
        private let lock = NSLock()
        private var nextTokenID: UInt64 = 1
        private var activeIntervals: [UInt64: ActiveInterval] = [:]
        private var timestamps: StageTimestampsNs = .empty

        func withLock<R>(_ body: (
            _ nextTokenID: inout UInt64,
            _ activeIntervals: inout [UInt64: ActiveInterval],
            _ timestamps: inout StageTimestampsNs
        ) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&nextTokenID, &activeIntervals, &timestamps)
        }
    }

    private struct SignposterBox: @unchecked Sendable {
        let raw: OSSignposter
    }

    public let isEnabled: Bool
    public let emitOSSignposts: Bool

    private let signposterBox: SignposterBox
    private let storage = LockedStorage()

    private var signposter: OSSignposter {
        signposterBox.raw
    }

    public init(
        isEnabled: Bool = true,
        emitOSSignposts: Bool = true,
        subsystem: String = "app.skydive.eval",
        category: String = "StageLatency"
    ) {
        self.isEnabled = isEnabled
        self.emitOSSignposts = isEnabled && emitOSSignposts
        if isEnabled && emitOSSignposts {
            self.signposterBox = SignposterBox(raw: OSSignposter(subsystem: subsystem, category: category))
        } else {
            self.signposterBox = SignposterBox(raw: .disabled)
        }
    }

    public func beginStage(_ stage: EvalStage) -> EvalStageIntervalToken {
        guard isEnabled else {
            return EvalStageIntervalToken(
                stage: stage,
                isActive: false,
                startContinuousTicks: 0,
                tokenID: 0
            )
        }

        let startTicks = MonotonicTime.nowTicks()
        let signpostState: OSSignpostIntervalState? = emitOSSignposts
            ? beginSignpostInterval(for: stage)
            : nil

        let assignedTokenID: UInt64 = storage.withLock { nextTokenID, activeIntervals, _ in
            let id = nextTokenID
            nextTokenID &+= 1
            activeIntervals[id] = ActiveInterval(
                stage: stage,
                startContinuousTicks: startTicks,
                signpostState: signpostState
            )
            return id
        }

        return EvalStageIntervalToken(
            stage: stage,
            isActive: true,
            startContinuousTicks: startTicks,
            tokenID: assignedTokenID
        )
    }

    @discardableResult
    public func endStage(_ token: EvalStageIntervalToken) -> UInt64 {
        guard isEnabled, token.isActive, token.tokenID != 0 else {
            return 0
        }

        let endTicks = MonotonicTime.nowTicks()
        let removed: ActiveInterval? = storage.withLock { _, activeIntervals, _ in
            activeIntervals.removeValue(forKey: token.tokenID)
        }

        guard let active = removed else {
            return 0
        }

        if let signpostState = active.signpostState {
            endSignpostInterval(for: active.stage, state: signpostState)
        }

        let durationNs = MonotonicTime.elapsedNanoseconds(
            from: active.startContinuousTicks,
            to: endTicks
        )
        storage.withLock { _, _, timestamps in
            Self.assignStage(&timestamps, stage: active.stage, nanoseconds: durationNs)
        }
        return durationNs
    }

    public func measure<T>(
        _ stage: EvalStage,
        _ operation: () throws -> T
    ) rethrows -> T {
        guard isEnabled else {
            return try operation()
        }
        let token = beginStage(stage)
        defer {
            _ = endStage(token)
        }
        return try operation()
    }

    public func measure<T>(
        _ stage: EvalStage,
        _ operation: () async throws -> T
    ) async rethrows -> T {
        guard isEnabled else {
            return try await operation()
        }
        let token = beginStage(stage)
        defer {
            _ = endStage(token)
        }
        return try await operation()
    }

    public func recordStageDurationNs(_ stage: EvalStage, nanoseconds: UInt64) {
        guard isEnabled else {
            return
        }
        storage.withLock { _, _, timestamps in
            Self.assignStage(&timestamps, stage: stage, nanoseconds: nanoseconds)
        }
    }

    public func recordInterruption(triggerAtTicks: UInt64, cutoffAtTicks: UInt64) {
        guard isEnabled else {
            return
        }
        let triggerNs = MonotonicTime.ticksToNanoseconds(triggerAtTicks)
        let cutoffNs = MonotonicTime.ticksToNanoseconds(cutoffAtTicks)
        let latencyNs = MonotonicTime.elapsedNanoseconds(from: triggerAtTicks, to: cutoffAtTicks)

        if emitOSSignposts {
            signposter.emitEvent("M5a_CutoffCompleted")
        }

        storage.withLock { _, _, timestamps in
            timestamps.triggerAtNs = triggerNs
            timestamps.cutoffAtNs = cutoffNs
            timestamps.m5aCutoffLatencyNs = latencyNs
        }
    }

    public func recordInterruptionNs(triggerAtNs: UInt64, cutoffAtNs: UInt64) {
        guard isEnabled else {
            return
        }
        let latencyNs: UInt64 = (cutoffAtNs >= triggerAtNs) ? (cutoffAtNs - triggerAtNs) : 0

        if emitOSSignposts {
            signposter.emitEvent("M5a_CutoffCompleted")
        }

        storage.withLock { _, _, timestamps in
            timestamps.triggerAtNs = triggerAtNs
            timestamps.cutoffAtNs = cutoffAtNs
            timestamps.m5aCutoffLatencyNs = latencyNs
        }
    }

    public func snapshot() -> StageTimestampsNs {
        guard isEnabled else {
            return .empty
        }
        return storage.withLock { _, _, timestamps in
            timestamps
        }
    }

    public func reset() {
        guard isEnabled else {
            return
        }
        let orphaned: [ActiveInterval] = storage.withLock { _, activeIntervals, timestamps in
            let remaining = Array(activeIntervals.values)
            activeIntervals.removeAll()
            timestamps = .empty
            return remaining
        }
        for active in orphaned {
            if let signpostState = active.signpostState {
                endSignpostInterval(for: active.stage, state: signpostState)
            }
        }
    }

    // MARK: - Private Helpers

    private static func assignStage(
        _ timestamps: inout StageTimestampsNs,
        stage: EvalStage,
        nanoseconds: UInt64
    ) {
        switch stage {
        case .s1:
            timestamps.s1Ns = nanoseconds
        case .s2:
            timestamps.s2Ns = nanoseconds
        case .s3:
            timestamps.s3Ns = nanoseconds
        case .s4:
            timestamps.s4Ns = nanoseconds
        case .s5:
            timestamps.s5Ns = nanoseconds
        case .s6:
            timestamps.s6Ns = nanoseconds
        case .s7:
            timestamps.s7Ns = nanoseconds
        }
    }

    private func beginSignpostInterval(for stage: EvalStage) -> OSSignpostIntervalState {
        let id = signposter.makeSignpostID()
        switch stage {
        case .s1:
            return signposter.beginInterval("S1_ProgressiveSTT", id: id)
        case .s2:
            return signposter.beginInterval("S2_ObservationSnapshot", id: id)
        case .s3:
            return signposter.beginInterval("S3_VisionOCRAndROI", id: id)
        case .s4:
            return signposter.beginInterval("S4_PromptBudgetBuild", id: id)
        case .s5:
            return signposter.beginInterval("S5_ModelDecision", id: id)
        case .s6:
            return signposter.beginInterval("S6_MotorExecution", id: id)
        case .s7:
            return signposter.beginInterval("S7_PostActionVerify", id: id)
        }
    }

    private func endSignpostInterval(for stage: EvalStage, state: OSSignpostIntervalState) {
        switch stage {
        case .s1:
            signposter.endInterval("S1_ProgressiveSTT", state)
        case .s2:
            signposter.endInterval("S2_ObservationSnapshot", state)
        case .s3:
            signposter.endInterval("S3_VisionOCRAndROI", state)
        case .s4:
            signposter.endInterval("S4_PromptBudgetBuild", state)
        case .s5:
            signposter.endInterval("S5_ModelDecision", state)
        case .s6:
            signposter.endInterval("S6_MotorExecution", state)
        case .s7:
            signposter.endInterval("S7_PostActionVerify", state)
        }
    }
}
