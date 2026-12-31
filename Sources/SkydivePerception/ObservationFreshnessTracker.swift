import CoreGraphics
import Foundation
import SkydiveCore

/// Observation payload tier (`docs/REALTIME_PERCEPTION_DESIGN.md` §6.3).
///
/// `eventOnly` represents invalidation signals from OS watchers and is never sufficient
/// on its own for a model decision.
public enum ObservationTier: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case eventOnly
    case axCandidates
    case ocrRegions
    case roiStillImage
    case deltaVisionTokens
    case liveVideoFeed

    public var isSufficientForDecision: Bool {
        self != .eventOnly
    }
}

/// Source backend that produced an observed view or invalidation signal.
public enum CaptureSource: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case screenCaptureKit
    case xdamage
    case wgc
    case sampled
    case accessibility
}

/// Reason an active observation view was invalidated or rejected before dispatch.
public enum LiveInvalidationReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case frameDelta
    case axNotification
    case modalDialog
    case windowGeometry
    case windowMembership
    case pidReuse
    case titleOnly
    case pixelAnchorMismatch
    case captureSourceChanged
}

/// Monotonic freshness metadata bound to one captured observation view.
public struct ObservationFreshness: Sendable, Equatable, Codable {
    public var snapshotEpoch: UInt64
    public var viewGeneration: UInt64
    public var frameSequence: UInt64?
    public var lumaQuantizedHash: UInt64?
    public var capturedAtTicks: UInt64
    public var invalidatedAtTicks: UInt64?
    public var invalidationReason: LiveInvalidationReason?
    public var captureSource: CaptureSource
    public var targetPID: Int32
    public var windowNumber: Int?
    public var windowFramePt: CGRect?
    public var windowTitle: String?

    public init(
        snapshotEpoch: UInt64,
        viewGeneration: UInt64,
        frameSequence: UInt64? = nil,
        lumaQuantizedHash: UInt64? = nil,
        capturedAtTicks: UInt64,
        invalidatedAtTicks: UInt64? = nil,
        invalidationReason: LiveInvalidationReason? = nil,
        captureSource: CaptureSource = .screenCaptureKit,
        targetPID: Int32,
        windowNumber: Int? = nil,
        windowFramePt: CGRect? = nil,
        windowTitle: String? = nil
    ) {
        self.snapshotEpoch = snapshotEpoch
        self.viewGeneration = viewGeneration
        self.frameSequence = frameSequence
        self.lumaQuantizedHash = lumaQuantizedHash
        self.capturedAtTicks = capturedAtTicks
        self.invalidatedAtTicks = invalidatedAtTicks
        self.invalidationReason = invalidationReason
        self.captureSource = captureSource
        self.targetPID = targetPID
        self.windowNumber = windowNumber
        self.windowFramePt = windowFramePt
        self.windowTitle = windowTitle
    }

    public var isInvalidated: Bool {
        invalidatedAtTicks != nil || invalidationReason != nil
    }

    public var isFresh: Bool {
        !isInvalidated
    }
}

/// Policy controlling event-driven invalidation and guarded batch execution.
public struct LiveObservationPolicy: Sendable, Equatable, Codable {
    public static let minBatchSteps: Int = 1
    public static let maxAllowedBatchSteps: Int = 12
    public static let defaultMaxBatchSteps: Int = 4

    public var isEnabled: Bool
    public var maxBatchSteps: Int
    public var requireFreshPixelAnchor: Bool
    public var stopOnModal: Bool
    public var stopOnWindowGeometryChange: Bool
    public var stopOnWindowMembershipChange: Bool
    public var stopOnPidChange: Bool
    public var titleOnlyChangeInvalidates: Bool
    public var allowForegroundFallback: Bool
    public var captureSource: CaptureSource
    public var geometryTolerancePt: CGFloat

    public init(
        isEnabled: Bool = true,
        maxBatchSteps: Int = LiveObservationPolicy.defaultMaxBatchSteps,
        requireFreshPixelAnchor: Bool = true,
        stopOnModal: Bool = true,
        stopOnWindowGeometryChange: Bool = true,
        stopOnWindowMembershipChange: Bool = true,
        stopOnPidChange: Bool = true,
        titleOnlyChangeInvalidates: Bool = false,
        allowForegroundFallback: Bool = false,
        captureSource: CaptureSource = .screenCaptureKit,
        geometryTolerancePt: CGFloat = 1.0
    ) {
        self.isEnabled = isEnabled
        self.maxBatchSteps = maxBatchSteps
        self.requireFreshPixelAnchor = requireFreshPixelAnchor
        self.stopOnModal = stopOnModal
        self.stopOnWindowGeometryChange = stopOnWindowGeometryChange
        self.stopOnWindowMembershipChange = stopOnWindowMembershipChange
        self.stopOnPidChange = stopOnPidChange
        self.titleOnlyChangeInvalidates = titleOnlyChangeInvalidates
        self.allowForegroundFallback = allowForegroundFallback
        self.captureSource = captureSource
        self.geometryTolerancePt = geometryTolerancePt
    }

    public var clampedMaxBatchSteps: Int {
        min(Self.maxAllowedBatchSteps, max(Self.minBatchSteps, maxBatchSteps))
    }

    public static let `default` = LiveObservationPolicy()
}

/// Live window/process/anchor state sampled immediately prior to action dispatch.
public struct LiveStepValidationContext: Sendable, Equatable, Codable {
    public var currentPID: Int32
    public var windowNumber: Int?
    public var windowFramePt: CGRect?
    public var windowTitle: String?
    public var modalDetected: Bool
    public var pixelAnchorMatched: Bool
    public var captureSource: CaptureSource?

    public init(
        currentPID: Int32,
        windowNumber: Int? = nil,
        windowFramePt: CGRect? = nil,
        windowTitle: String? = nil,
        modalDetected: Bool = false,
        pixelAnchorMatched: Bool = false,
        captureSource: CaptureSource? = nil
    ) {
        self.currentPID = currentPID
        self.windowNumber = windowNumber
        self.windowFramePt = windowFramePt
        self.windowTitle = windowTitle
        self.modalDetected = modalDetected
        self.pixelAnchorMatched = pixelAnchorMatched
        self.captureSource = captureSource
    }
}

/// Result of checking a single-use view or guarded batch step against active freshness state.
public enum FreshnessValidationResult: Sendable, Equatable, Codable {
    case valid
    case stale(LiveInvalidationReason)

    public var isValid: Bool {
        if case .valid = self {
            return true
        }
        return false
    }

    public var staleReason: LiveInvalidationReason? {
        if case .stale(let reason) = self {
            return reason
        }
        return nil
    }
}

/// Passive actor tracking Stage 1 event-driven observation freshness (`P1`, `P2`, `E7`).
///
/// Stores only monotonic generation state and never holds model, backend, or callback references;
/// watcher events invalidate the active view without ever triggering model turns.
public actor ObservationFreshnessTracker {
    private var nextViewGeneration: UInt64 = 0
    private var activeFreshness: ObservationFreshness?
    private var activeViewConsumed: Bool = false
    private var lastAcceptedBatchStepIndex: Int?
    private var activeBatchStopped: Bool = false
    private var latestInvalidationEvent: (ticks: UInt64, reason: LiveInvalidationReason)?

    public init() {}

    /// Records a newly captured observation view, monotonically advancing `viewGeneration`
    /// and resetting single-use and batch-step state for that generation.
    ///
    /// Captures with `capturedAtTicks <= latestInvalidationEvent.ticks` are immediately
    /// recorded as invalidated so late-arriving pre-invalidation frames cannot resurrect state.
    @discardableResult
    public func recordCapturedView(
        snapshotEpoch: UInt64,
        frameSequence: UInt64? = nil,
        lumaQuantizedHash: UInt64? = nil,
        capturedAtTicks: UInt64 = MonotonicTime.nowTicks(),
        captureSource: CaptureSource = .screenCaptureKit,
        targetPID: Int32,
        windowNumber: Int? = nil,
        windowFramePt: CGRect? = nil,
        windowTitle: String? = nil
    ) -> ObservationFreshness {
        nextViewGeneration += 1
        let preInvalidation: (ticks: UInt64, reason: LiveInvalidationReason)?
        if let latest = latestInvalidationEvent, capturedAtTicks <= latest.ticks {
            preInvalidation = latest
        } else {
            preInvalidation = nil
        }
        let freshness = ObservationFreshness(
            snapshotEpoch: snapshotEpoch,
            viewGeneration: nextViewGeneration,
            frameSequence: frameSequence,
            lumaQuantizedHash: lumaQuantizedHash,
            capturedAtTicks: capturedAtTicks,
            invalidatedAtTicks: preInvalidation?.ticks,
            invalidationReason: preInvalidation?.reason,
            captureSource: captureSource,
            targetPID: targetPID,
            windowNumber: windowNumber,
            windowFramePt: windowFramePt,
            windowTitle: windowTitle
        )
        activeFreshness = freshness
        activeViewConsumed = false
        lastAcceptedBatchStepIndex = nil
        activeBatchStopped = (preInvalidation != nil)
        return freshness
    }

    /// Returns the most recently captured view's freshness metadata, if any.
    public func currentFreshness() -> ObservationFreshness? {
        activeFreshness
    }

    /// Records a passive watcher invalidation signal (`eventOnly` — never triggers model turns).
    ///
    /// Preserves the first invalidation timestamp and reason on the active view, while
    /// maintaining the latest invalidation watermark across generations (including events
    /// observed before the first capture). Title-only events do not invalidate when
    /// `policy.titleOnlyChangeInvalidates == false`.
    public func recordWatcherEvent(
        _ reason: LiveInvalidationReason,
        atTicks: UInt64 = MonotonicTime.nowTicks(),
        policy: LiveObservationPolicy = LiveObservationPolicy()
    ) {
        if reason == .titleOnly && !policy.titleOnlyChangeInvalidates {
            return
        }
        if let latest = latestInvalidationEvent {
            if atTicks > latest.ticks {
                latestInvalidationEvent = (ticks: atTicks, reason: reason)
            }
        } else {
            latestInvalidationEvent = (ticks: atTicks, reason: reason)
        }
        guard var active = activeFreshness else {
            return
        }
        if active.invalidatedAtTicks != nil || active.invalidationReason != nil {
            return
        }
        active.invalidatedAtTicks = atTicks
        active.invalidationReason = reason
        activeFreshness = active
        activeBatchStopped = true
    }

    /// Atomically validates and consumes a single-use `viewGeneration`.
    ///
    /// Rejecting an older or unknown generation never mutates the newer active view.
    /// Any second call against the same generation returns `.stale(...)`.
    public func consumeSingleUseView(
        generation: UInt64,
        validation: LiveStepValidationContext,
        policy: LiveObservationPolicy = LiveObservationPolicy(),
        nowTicks: UInt64 = MonotonicTime.nowTicks()
    ) -> FreshnessValidationResult {
        guard var active = activeFreshness else {
            return .stale(.frameDelta)
        }
        guard active.viewGeneration == generation else {
            return .stale(.frameDelta)
        }
        if let existingReason = active.invalidationReason {
            return .stale(existingReason)
        }
        if active.invalidatedAtTicks != nil
            || activeViewConsumed
            || activeBatchStopped
            || lastAcceptedBatchStepIndex != nil {
            return .stale(.frameDelta)
        }

        if let failureReason = Self.evaluateValidation(
            against: active,
            validation: validation,
            policy: policy
        ) {
            active.invalidatedAtTicks = nowTicks
            active.invalidationReason = failureReason
            activeFreshness = active
            activeViewConsumed = true
            activeBatchStopped = true
            return .stale(failureReason)
        }

        active.invalidatedAtTicks = nowTicks
        active.invalidationReason = .frameDelta
        activeFreshness = active
        activeViewConsumed = true
        return .valid
    }

    /// Validates one step of a guarded batch sharing a single valid `viewGeneration`.
    ///
    /// Enforces strictly increasing `stepIndex` values within `0..<policy.clampedMaxBatchSteps`
    /// (`1...12`). Any stop-condition violation immediately stops and invalidates the active
    /// generation so zero post-stop steps can execute.
    public func validateBatchStep(
        generation: UInt64,
        stepIndex: Int,
        validation: LiveStepValidationContext,
        policy: LiveObservationPolicy = LiveObservationPolicy(),
        nowTicks: UInt64 = MonotonicTime.nowTicks()
    ) -> FreshnessValidationResult {
        guard var active = activeFreshness else {
            return .stale(.frameDelta)
        }
        guard active.viewGeneration == generation else {
            return .stale(.frameDelta)
        }
        if let existingReason = active.invalidationReason {
            return .stale(existingReason)
        }
        if active.invalidatedAtTicks != nil || activeViewConsumed || activeBatchStopped {
            return .stale(.frameDelta)
        }

        if let failureReason = Self.evaluateValidation(
            against: active,
            validation: validation,
            policy: policy
        ) {
            active.invalidatedAtTicks = nowTicks
            active.invalidationReason = failureReason
            activeFreshness = active
            activeBatchStopped = true
            return .stale(failureReason)
        }

        guard stepIndex >= 0 && stepIndex < policy.clampedMaxBatchSteps else {
            return .stale(.frameDelta)
        }
        if let previousStep = lastAcceptedBatchStepIndex, stepIndex <= previousStep {
            return .stale(.frameDelta)
        }

        lastAcceptedBatchStepIndex = stepIndex
        return .valid
    }

    private static func evaluateValidation(
        against active: ObservationFreshness,
        validation: LiveStepValidationContext,
        policy: LiveObservationPolicy
    ) -> LiveInvalidationReason? {
        if policy.stopOnModal && validation.modalDetected {
            return .modalDialog
        }
        if policy.stopOnPidChange && validation.currentPID != active.targetPID {
            return .pidReuse
        }
        if policy.stopOnWindowMembershipChange {
            guard let capturedWindow = active.windowNumber,
                  let currentWindow = validation.windowNumber,
                  capturedWindow == currentWindow else {
                return .windowMembership
            }
        }
        if policy.stopOnWindowGeometryChange
            && hasGeometryDrift(
                captured: active.windowFramePt,
                current: validation.windowFramePt,
                tolerancePt: policy.geometryTolerancePt
            ) {
            return .windowGeometry
        }
        if let source = validation.captureSource, source != active.captureSource {
            return .captureSourceChanged
        }
        if policy.requireFreshPixelAnchor && !validation.pixelAnchorMatched {
            return .pixelAnchorMismatch
        }
        if policy.titleOnlyChangeInvalidates && validation.windowTitle != active.windowTitle {
            return .titleOnly
        }
        return nil
    }

    private static func hasGeometryDrift(
        captured: CGRect?,
        current: CGRect?,
        tolerancePt: CGFloat
    ) -> Bool {
        guard let a = captured, let b = current else {
            return true
        }
        guard isValidPositiveFiniteRect(a), isValidPositiveFiniteRect(b) else {
            return true
        }
        let tol = tolerancePt.isFinite ? max(0, tolerancePt) : 0
        return abs(b.origin.x - a.origin.x) > tol
            || abs(b.origin.y - a.origin.y) > tol
            || abs(b.size.width - a.size.width) > tol
            || abs(b.size.height - a.size.height) > tol
    }

    private static func isValidPositiveFiniteRect(_ rect: CGRect) -> Bool {
        !rect.isNull
            && !rect.isInfinite
            && rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.size.width.isFinite
            && rect.size.height.isFinite
            && rect.size.width > 0
            && rect.size.height > 0
            && rect.width > 0
            && rect.height > 0
    }
}
