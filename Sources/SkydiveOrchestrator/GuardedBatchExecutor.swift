import Foundation
import SkydiveCore
import SkydiveMotor
import SkydivePerception

/// Reason a guarded batch stopped executing further steps (`docs/REALTIME_PERCEPTION_DESIGN.md` §6.4).
public enum GuardedBatchStopReason: Sendable, Equatable {
    case completed
    case aborted
    case stale(LiveInvalidationReason)
    case highConsequenceApprovalRequired(
        stepIndex: Int,
        action: ActionSpec,
        classification: ConsequenceClassificationResult
    )
    case batchLimitReached(maxSteps: Int)
    case dispatchFailed(stepIndex: Int, message: String)
}

/// Outcome of one guarded batch execution pass.
public struct GuardedBatchResult: Sendable, Equatable {
    public let viewGeneration: UInt64
    public let executedCount: Int
    public let stopReason: GuardedBatchStopReason
    public let classifications: [ConsequenceClassificationResult]

    public init(
        viewGeneration: UInt64,
        executedCount: Int,
        stopReason: GuardedBatchStopReason,
        classifications: [ConsequenceClassificationResult]
    ) {
        self.viewGeneration = viewGeneration
        self.executedCount = executedCount
        self.stopReason = stopReason
        self.classifications = classifications
    }
}

/// Stage 3 guarded local batch executor (`P5`, `E8`).
///
/// Enforces:
/// - Batch size hard-capped at `policy.clampedMaxBatchSteps` (`1...12`, default `4`).
/// - Immediate abort check via `AbortToken` and Swift task cancellation before every step.
/// - Local fail-closed consequence classification before every step: any Q5 action
///   (`externalSend`, `publicPublish`, `permanentDelete`) immediately breaks the batch
///   without executing that step or carrying approval across steps.
/// - Fresh PID/window/geometry/modal/pixel-anchor validation through `ObservationFreshnessTracker`
///   immediately before dispatch; zero post-stop steps ever execute, and stopped batches never auto-replay.
public struct GuardedBatchExecutor: Sendable {
    public let freshnessTracker: ObservationFreshnessTracker
    public let classifier: LocalConsequenceClassifier
    public let policy: LiveObservationPolicy

    public init(
        freshnessTracker: ObservationFreshnessTracker,
        classifier: LocalConsequenceClassifier = LocalConsequenceClassifier(),
        policy: LiveObservationPolicy = .default
    ) {
        self.freshnessTracker = freshnessTracker
        self.classifier = classifier
        self.policy = policy
    }

    public func execute(
        actions: [ActionSpec],
        viewGeneration: UInt64,
        snapshot: ObservationSnapshot,
        abortToken: AbortToken,
        sampleValidation: @Sendable () async -> LiveStepValidationContext,
        dispatch: @Sendable (_ stepIndex: Int, _ action: ActionSpec) async throws -> Void
    ) async -> GuardedBatchResult {
        let limit = policy.clampedMaxBatchSteps
        var executed = 0
        var classifications: [ConsequenceClassificationResult] = []
        classifications.reserveCapacity(min(actions.count, limit))

        for (stepIndex, action) in actions.enumerated() {
            if stepIndex >= limit {
                return GuardedBatchResult(
                    viewGeneration: viewGeneration,
                    executedCount: executed,
                    stopReason: .batchLimitReached(maxSteps: limit),
                    classifications: classifications
                )
            }
            if abortToken.isAborted || Task.isCancelled {
                return GuardedBatchResult(
                    viewGeneration: viewGeneration,
                    executedCount: executed,
                    stopReason: .aborted,
                    classifications: classifications
                )
            }

            // E8 invariant: Q5 high-consequence actions ALWAYS break the batch before dispatch.
            let classification = classifier.classify(action: action, snapshot: snapshot)
            classifications.append(classification)
            if classification.effectiveClass != .none {
                return GuardedBatchResult(
                    viewGeneration: viewGeneration,
                    executedCount: executed,
                    stopReason: .highConsequenceApprovalRequired(
                        stepIndex: stepIndex,
                        action: action,
                        classification: classification
                    ),
                    classifications: classifications
                )
            }

            let validation = await sampleValidation()
            let freshnessResult = await freshnessTracker.validateBatchStep(
                generation: viewGeneration,
                stepIndex: stepIndex,
                validation: validation,
                policy: policy
            )
            if let staleReason = freshnessResult.staleReason {
                return GuardedBatchResult(
                    viewGeneration: viewGeneration,
                    executedCount: executed,
                    stopReason: .stale(staleReason),
                    classifications: classifications
                )
            }

            if abortToken.isAborted || Task.isCancelled {
                return GuardedBatchResult(
                    viewGeneration: viewGeneration,
                    executedCount: executed,
                    stopReason: .aborted,
                    classifications: classifications
                )
            }

            do {
                try await dispatch(stepIndex, action)
                executed += 1
            } catch is CancellationError {
                return GuardedBatchResult(
                    viewGeneration: viewGeneration,
                    executedCount: executed,
                    stopReason: .aborted,
                    classifications: classifications
                )
            } catch let error as ProviderError where error == .cancelled {
                return GuardedBatchResult(
                    viewGeneration: viewGeneration,
                    executedCount: executed,
                    stopReason: .aborted,
                    classifications: classifications
                )
            } catch {
                return GuardedBatchResult(
                    viewGeneration: viewGeneration,
                    executedCount: executed,
                    stopReason: .dispatchFailed(stepIndex: stepIndex, message: String(describing: error)),
                    classifications: classifications
                )
            }
        }

        return GuardedBatchResult(
            viewGeneration: viewGeneration,
            executedCount: executed,
            stopReason: .completed,
            classifications: classifications
        )
    }
}
