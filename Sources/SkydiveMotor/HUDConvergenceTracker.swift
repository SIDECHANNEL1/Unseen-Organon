import CoreGraphics
import Foundation
import SkydiveCore

/// Adaptive Quartz-space pointer convergence tracker for own-surface arrival while `.acting`.
///
/// Invariants (`DESIGN.md` §4.9):
/// - All coordinates and own-surface rects are in global top-left Quartz points.
/// - Displacement `< 24 pt` outside own surfaces does not freeze motor emission or latch takeover.
/// - Displacement `>= 24 pt` freezes motor emission immediately (`< 10 ms`) and defers `manualTakeover`
///   only while the pointer converges monotonically toward at least one interactive own-surface rect
///   within `<= 1.5 s` total travel and `< 180 ms` between movements.
/// - Diverging away, stalling `>= 180 ms` outside own surfaces, or exceeding `1.5 s` travel triggers takeover.
public struct HUDConvergenceTracker: Sendable, Equatable {
    public static let defaultFreezeDisplacementPt: CGFloat = 24.0
    public static let defaultMaxTravelNanoseconds: UInt64 = 1_500_000_000
    public static let defaultStallTimeoutNanoseconds: UInt64 = 180_000_000

    private static let minimumMotionStepPt: CGFloat = 0.5
    private static let milestoneEvaluationStepPt: CGFloat = 4.0
    private static let monotonicDecreaseEpsilonPt: CGFloat = 0.25
    private static let immediateDivergenceSlopPt: CGFloat = 2.0
    private static let minimumRayCorridorPt: CGFloat = 48.0
    private static let proportionalRayCorridorRatio: CGFloat = 0.35

    public enum Decision: Sendable, Equatable {
        case belowThreshold
        case insideOwnSurface(keepMotorFrozen: Bool)
        case freezeWhileConverging
        case takeover
    }

    private struct TrackedTargetRect: Sendable, Equatable {
        var rect: CGRect
        var bestDistancePt: CGFloat
    }

    public let freezeDisplacementThresholdPt: CGFloat
    public let maxTravelNanoseconds: UInt64
    public let stallTimeoutNanoseconds: UInt64

    public private(set) var anchorPointPt: CGPoint?
    public private(set) var isConvergingFreezeActive: Bool
    public private(set) var hasArrivedAtOwnSurface: Bool

    private var convergenceStartedAtTicks: UInt64?
    private var lastMotionAtTicks: UInt64?
    private var lastObservedPointPt: CGPoint?
    private var lastMilestonePointPt: CGPoint?
    private var candidateTargets: [TrackedTargetRect]

    public init(
        freezeDisplacementThresholdPt: CGFloat = HUDConvergenceTracker.defaultFreezeDisplacementPt,
        maxTravelNanoseconds: UInt64 = HUDConvergenceTracker.defaultMaxTravelNanoseconds,
        stallTimeoutNanoseconds: UInt64 = HUDConvergenceTracker.defaultStallTimeoutNanoseconds
    ) {
        self.freezeDisplacementThresholdPt = freezeDisplacementThresholdPt
        self.maxTravelNanoseconds = maxTravelNanoseconds
        self.stallTimeoutNanoseconds = stallTimeoutNanoseconds
        self.anchorPointPt = nil
        self.isConvergingFreezeActive = false
        self.hasArrivedAtOwnSurface = false
        self.convergenceStartedAtTicks = nil
        self.lastMotionAtTicks = nil
        self.lastObservedPointPt = nil
        self.lastMilestonePointPt = nil
        self.candidateTargets = []
    }

    public mutating func reset(anchorPointPt: CGPoint? = nil) {
        self.anchorPointPt = anchorPointPt
        self.isConvergingFreezeActive = false
        self.hasArrivedAtOwnSurface = false
        self.convergenceStartedAtTicks = nil
        self.lastMotionAtTicks = nil
        self.lastObservedPointPt = anchorPointPt
        self.lastMilestonePointPt = nil
        self.candidateTargets = []
    }

    /// Updates the reference cursor origin from a synthetic motor event when convergence is not active.
    public mutating func recordSyntheticCursorPosition(_ quartzPointPt: CGPoint) {
        guard !isConvergingFreezeActive && !hasArrivedAtOwnSurface else {
            return
        }
        anchorPointPt = quartzPointPt
        lastObservedPointPt = quartzPointPt
    }

    public mutating func evaluatePointerMove(
        to pointPt: CGPoint,
        atContinuousTicks nowTicks: UInt64,
        ownSurfaces: OwnSurfaceSnapshot
    ) -> Decision {
        let validRects = ownSurfaces.allInteractiveRectsQuartzPt.filter { !$0.isNull && !$0.isEmpty }

        if validRects.contains(where: { $0.contains(pointPt) }) {
            let keepFrozen = isConvergingFreezeActive || hasArrivedAtOwnSurface
            if isConvergingFreezeActive {
                hasArrivedAtOwnSurface = true
                isConvergingFreezeActive = false
                convergenceStartedAtTicks = nil
                lastMotionAtTicks = nil
                candidateTargets = []
            }
            anchorPointPt = pointPt
            lastObservedPointPt = pointPt
            lastMilestonePointPt = pointPt
            return .insideOwnSurface(keepMotorFrozen: keepFrozen)
        }

        if hasArrivedAtOwnSurface {
            hasArrivedAtOwnSurface = false
            isConvergingFreezeActive = false
            convergenceStartedAtTicks = nil
            lastMotionAtTicks = nil
            candidateTargets = []
        }

        guard let anchor = anchorPointPt else {
            anchorPointPt = pointPt
            lastObservedPointPt = pointPt
            return .belowThreshold
        }

        if !isConvergingFreezeActive {
            let displacementPt = Self.distance(from: anchor, to: pointPt)
            if displacementPt < freezeDisplacementThresholdPt {
                lastObservedPointPt = pointPt
                return .belowThreshold
            }

            guard !validRects.isEmpty else {
                return .takeover
            }

            let matchingTargets: [TrackedTargetRect] = validRects.compactMap { rect in
                let initialDist = Self.distance(from: anchor, to: rect)
                let currentDist = Self.distance(from: pointPt, to: rect)
                guard currentDist + Self.monotonicDecreaseEpsilonPt < initialDist else {
                    return nil
                }
                guard Self.rayApproachesRect(
                    origin: anchor,
                    through: pointPt,
                    rect: rect,
                    referenceDistancePt: initialDist
                ) else {
                    return nil
                }
                return TrackedTargetRect(rect: rect, bestDistancePt: currentDist)
            }

            guard !matchingTargets.isEmpty else {
                return .takeover
            }

            isConvergingFreezeActive = true
            convergenceStartedAtTicks = nowTicks
            lastMotionAtTicks = nowTicks
            lastObservedPointPt = pointPt
            lastMilestonePointPt = pointPt
            candidateTargets = matchingTargets
            return .freezeWhileConverging
        }

        // Active convergence: enforce <= 1.5 s total travel and < 180 ms stationary stall limits.
        guard !validRects.isEmpty else {
            return .takeover
        }

        if let startedTicks = convergenceStartedAtTicks,
           MonotonicTime.elapsedNanoseconds(from: startedTicks, to: nowTicks) > maxTravelNanoseconds {
            return .takeover
        }

        if let lastMotion = lastMotionAtTicks,
           MonotonicTime.elapsedNanoseconds(from: lastMotion, to: nowTicks) >= stallTimeoutNanoseconds {
            return .takeover
        }

        let stepDeltaPt = lastObservedPointPt.map { Self.distance(from: $0, to: pointPt) } ?? 0
        if stepDeltaPt >= Self.minimumMotionStepPt {
            lastMotionAtTicks = nowTicks
            lastObservedPointPt = pointPt
        }

        // Rebind tracked targets against live rects so window movement/closing fails closed cleanly.
        let reboundTargets: [TrackedTargetRect] = candidateTargets.compactMap { tracked in
            guard let liveRect = Self.matchingLiveRect(for: tracked.rect, in: validRects) else {
                return nil
            }
            return TrackedTargetRect(rect: liveRect, bestDistancePt: tracked.bestDistancePt)
        }
        guard !reboundTargets.isEmpty else {
            return .takeover
        }

        // Immediate reversal guard even on small steps (> 2 pt increase away from every viable target).
        let nonReversingTargets = reboundTargets.filter { tracked in
            Self.distance(from: pointPt, to: tracked.rect) <= tracked.bestDistancePt + Self.immediateDivergenceSlopPt
        }
        guard !nonReversingTargets.isEmpty else {
            return .takeover
        }

        let milestoneOrigin = lastMilestonePointPt ?? anchor
        let milestoneDeltaPt = Self.distance(from: milestoneOrigin, to: pointPt)
        if milestoneDeltaPt >= Self.milestoneEvaluationStepPt {
            let narrowedTargets: [TrackedTargetRect] = nonReversingTargets.compactMap { tracked in
                let newDist = Self.distance(from: pointPt, to: tracked.rect)
                guard newDist + Self.monotonicDecreaseEpsilonPt < tracked.bestDistancePt else {
                    return nil
                }
                guard Self.rayApproachesRect(
                    origin: milestoneOrigin,
                    through: pointPt,
                    rect: tracked.rect,
                    referenceDistancePt: tracked.bestDistancePt
                ) else {
                    return nil
                }
                return TrackedTargetRect(rect: tracked.rect, bestDistancePt: newDist)
            }

            guard !narrowedTargets.isEmpty else {
                return .takeover
            }
            candidateTargets = narrowedTargets
            lastMilestonePointPt = pointPt
        } else {
            candidateTargets = nonReversingTargets.map { tracked in
                let currentDist = Self.distance(from: pointPt, to: tracked.rect)
                return TrackedTargetRect(
                    rect: tracked.rect,
                    bestDistancePt: min(tracked.bestDistancePt, currentDist)
                )
            }
        }

        return .freezeWhileConverging
    }

    public mutating func evaluateTimeout(
        atContinuousTicks nowTicks: UInt64,
        ownSurfaces: OwnSurfaceSnapshot
    ) -> Decision {
        if hasArrivedAtOwnSurface {
            if let lastPt = lastObservedPointPt, ownSurfaces.contains(quartzPointPt: lastPt) {
                return .insideOwnSurface(keepMotorFrozen: true)
            }
            hasArrivedAtOwnSurface = false
        }

        guard isConvergingFreezeActive else {
            return .belowThreshold
        }

        let validRects = ownSurfaces.allInteractiveRectsQuartzPt.filter { !$0.isNull && !$0.isEmpty }
        if let lastPt = lastObservedPointPt, validRects.contains(where: { $0.contains(lastPt) }) {
            hasArrivedAtOwnSurface = true
            isConvergingFreezeActive = false
            convergenceStartedAtTicks = nil
            lastMotionAtTicks = nil
            candidateTargets = []
            return .insideOwnSurface(keepMotorFrozen: true)
        }

        guard !validRects.isEmpty else {
            return .takeover
        }

        if let startedTicks = convergenceStartedAtTicks,
           MonotonicTime.elapsedNanoseconds(from: startedTicks, to: nowTicks) > maxTravelNanoseconds {
            return .takeover
        }

        if let lastMotion = lastMotionAtTicks,
           MonotonicTime.elapsedNanoseconds(from: lastMotion, to: nowTicks) >= stallTimeoutNanoseconds {
            return .takeover
        }

        return .freezeWhileConverging
    }

    // MARK: - Quartz Geometry Helpers

    public static func distance(from a: CGPoint, to b: CGPoint) -> CGFloat {
        hypot(b.x - a.x, b.y - a.y)
    }

    public static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let clampedX = min(max(point.x, rect.minX), rect.maxX)
        let clampedY = min(max(point.y, rect.minY), rect.maxY)
        return hypot(point.x - clampedX, point.y - clampedY)
    }

    static func rayApproachesRect(
        origin: CGPoint,
        through: CGPoint,
        rect: CGRect,
        referenceDistancePt: CGFloat
    ) -> Bool {
        let dx = through.x - origin.x
        let dy = through.y - origin.y
        let normSquared = dx * dx + dy * dy
        guard normSquared > 1e-9 else {
            return false
        }

        var candidateTs: [CGFloat] = [1.0]
        if abs(dx) > 1e-9 {
            candidateTs.append((rect.minX - origin.x) / dx)
            candidateTs.append((rect.maxX - origin.x) / dx)
        }
        if abs(dy) > 1e-9 {
            candidateTs.append((rect.minY - origin.y) / dy)
            candidateTs.append((rect.maxY - origin.y) / dy)
        }

        let corners = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY)
        ]
        for corner in corners {
            let t = ((corner.x - origin.x) * dx + (corner.y - origin.y) * dy) / normSquared
            candidateTs.append(t)
        }

        let corridorLimitPt = max(
            minimumRayCorridorPt,
            proportionalRayCorridorRatio * referenceDistancePt
        )

        var bestForwardDistance = CGFloat.infinity
        for rawT in candidateTs where rawT > 0 {
            let rayPt = CGPoint(x: origin.x + rawT * dx, y: origin.y + rawT * dy)
            let dist = distance(from: rayPt, to: rect)
            if dist < bestForwardDistance {
                bestForwardDistance = dist
            }
        }

        return bestForwardDistance <= corridorLimitPt
    }

    private static func matchingLiveRect(for previous: CGRect, in liveRects: [CGRect]) -> CGRect? {
        if let exact = liveRects.first(where: { $0 == previous }) {
            return exact
        }
        return liveRects.first { candidate in
            hypot(candidate.midX - previous.midX, candidate.midY - previous.midY) <= 24.0
        }
    }
}
