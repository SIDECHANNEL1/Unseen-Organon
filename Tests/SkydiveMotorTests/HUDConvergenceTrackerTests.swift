import CoreGraphics
import SkydiveCore
import SkydiveMotor
import XCTest

final class HUDConvergenceTrackerTests: XCTestCase {
    private let topHUDQuartz = CGRect(x: 460, y: 20, width: 520, height: 140)

    private func ticks(ms: UInt64, from base: UInt64 = 1_000_000) -> UInt64 {
        base + MonotonicTime.nanosecondsToTicks(ms * 1_000_000)
    }

    func testDisplacementUnder24PointsDoesNotFreezeOrLatchTakeover() {
        var tracker = HUDConvergenceTracker()
        let surfaces = OwnSurfaceSnapshot(hudRectQuartzPt: topHUDQuartz)

        tracker.reset(anchorPointPt: CGPoint(x: 500, y: 500))

        XCTAssertEqual(
            tracker.evaluatePointerMove(
                to: CGPoint(x: 510, y: 510),
                atContinuousTicks: ticks(ms: 10),
                ownSurfaces: surfaces
            ),
            .belowThreshold
        )
        XCTAssertFalse(tracker.isConvergingFreezeActive)

        // 23.9 pt away from HUD still below 24.0 pt threshold.
        XCTAssertEqual(
            tracker.evaluatePointerMove(
                to: CGPoint(x: 500, y: 523.9),
                atContinuousTicks: ticks(ms: 20),
                ownSurfaces: surfaces
            ),
            .belowThreshold
        )
        XCTAssertFalse(tracker.isConvergingFreezeActive)
    }

    func testMonotonicQuartzConvergenceTowardHUDFreezesAt24PtAndArrivesCleanly() {
        var tracker = HUDConvergenceTracker()
        let surfaces = OwnSurfaceSnapshot(hudRectQuartzPt: topHUDQuartz)

        tracker.reset(anchorPointPt: CGPoint(x: 520, y: 400))

        // Exact 24 pt upward displacement toward top-anchored Quartz HUD (y: 20..160).
        let at24Pt = tracker.evaluatePointerMove(
            to: CGPoint(x: 520, y: 376),
            atContinuousTicks: ticks(ms: 15),
            ownSurfaces: surfaces
        )
        XCTAssertEqual(at24Pt, .freezeWhileConverging)
        XCTAssertTrue(tracker.isConvergingFreezeActive)

        // Diagonal convergence toward right-side HUD Stop button at (950, 70).
        let midApproach = tracker.evaluatePointerMove(
            to: CGPoint(x: 735, y: 240),
            atContinuousTicks: ticks(ms: 45),
            ownSurfaces: surfaces
        )
        XCTAssertEqual(midApproach, .freezeWhileConverging)

        let arrived = tracker.evaluatePointerMove(
            to: CGPoint(x: 950, y: 70),
            atContinuousTicks: ticks(ms: 80),
            ownSurfaces: surfaces
        )
        XCTAssertEqual(arrived, .insideOwnSurface(keepMotorFrozen: true))
        XCTAssertTrue(tracker.hasArrivedAtOwnSurface)
    }

    func testDivergingMotionOrMissingOwnSurfaceTriggersImmediateTakeover() {
        // 1. No own surfaces visible -> >= 24 pt move immediately triggers takeover.
        var noSurfaceTracker = HUDConvergenceTracker()
        noSurfaceTracker.reset(anchorPointPt: CGPoint(x: 500, y: 400))
        XCTAssertEqual(
            noSurfaceTracker.evaluatePointerMove(
                to: CGPoint(x: 500, y: 370),
                atContinuousTicks: ticks(ms: 10),
                ownSurfaces: .empty
            ),
            .takeover
        )

        // 2. Moving >= 24 pt away from HUD immediately triggers takeover.
        let surfaces = OwnSurfaceSnapshot(hudRectQuartzPt: topHUDQuartz)
        var awayTracker = HUDConvergenceTracker()
        awayTracker.reset(anchorPointPt: CGPoint(x: 500, y: 400))
        XCTAssertEqual(
            awayTracker.evaluatePointerMove(
                to: CGPoint(x: 500, y: 430),
                atContinuousTicks: ticks(ms: 10),
                ownSurfaces: surfaces
            ),
            .takeover
        )

        // 3. Horizontal tangential motion far below HUD (ray never approaches HUD) triggers takeover.
        var lateralTracker = HUDConvergenceTracker()
        lateralTracker.reset(anchorPointPt: CGPoint(x: 380, y: 600))
        XCTAssertEqual(
            lateralTracker.evaluatePointerMove(
                to: CGPoint(x: 420, y: 600),
                atContinuousTicks: ticks(ms: 10),
                ownSurfaces: surfaces
            ),
            .takeover
        )

        // 4. Converging initially, then reversing direction away from HUD triggers takeover.
        var reversingTracker = HUDConvergenceTracker()
        reversingTracker.reset(anchorPointPt: CGPoint(x: 500, y: 400))
        XCTAssertEqual(
            reversingTracker.evaluatePointerMove(
                to: CGPoint(x: 500, y: 360),
                atContinuousTicks: ticks(ms: 20),
                ownSurfaces: surfaces
            ),
            .freezeWhileConverging
        )
        XCTAssertEqual(
            reversingTracker.evaluatePointerMove(
                to: CGPoint(x: 500, y: 372),
                atContinuousTicks: ticks(ms: 40),
                ownSurfaces: surfaces
            ),
            .takeover
        )
    }

    func testStallAtOrBeyond180msOutsideOwnSurfaceTriggersTakeover() {
        var tracker = HUDConvergenceTracker()
        let surfaces = OwnSurfaceSnapshot(hudRectQuartzPt: topHUDQuartz)
        tracker.reset(anchorPointPt: CGPoint(x: 600, y: 400))

        XCTAssertEqual(
            tracker.evaluatePointerMove(
                to: CGPoint(x: 600, y: 370),
                atContinuousTicks: ticks(ms: 100),
                ownSurfaces: surfaces
            ),
            .freezeWhileConverging
        )

        // 179 ms stationary (< 180 ms) remains frozen and deferred.
        XCTAssertEqual(
            tracker.evaluateTimeout(
                atContinuousTicks: ticks(ms: 279),
                ownSurfaces: surfaces
            ),
            .freezeWhileConverging
        )

        // 180 ms stationary (>= 180 ms) triggers manualTakeover.
        XCTAssertEqual(
            tracker.evaluateTimeout(
                atContinuousTicks: ticks(ms: 280),
                ownSurfaces: surfaces
            ),
            .takeover
        )
    }

    func testTotalTravelBeyond1500msTriggersTakeoverEvenWithoutStalling() {
        var tracker = HUDConvergenceTracker()
        let surfaces = OwnSurfaceSnapshot(hudRectQuartzPt: topHUDQuartz)
        tracker.reset(anchorPointPt: CGPoint(x: 600, y: 900))

        // Start convergence at t = 100 ms.
        XCTAssertEqual(
            tracker.evaluatePointerMove(
                to: CGPoint(x: 600, y: 870),
                atContinuousTicks: ticks(ms: 100),
                ownSurfaces: surfaces
            ),
            .freezeWhileConverging
        )

        // Advance every 100 ms (< 180 ms stall) by 20 pt upward through t = 1,600 ms (exact 1.5 s travel).
        var currentY: CGFloat = 870
        for stepMs in stride(from: UInt64(200), through: 1_600, by: 100) {
            currentY -= 20
            XCTAssertEqual(
                tracker.evaluatePointerMove(
                    to: CGPoint(x: 600, y: currentY),
                    atContinuousTicks: ticks(ms: stepMs),
                    ownSurfaces: surfaces
                ),
                .freezeWhileConverging,
                "Expected convergence to remain valid at \(stepMs - 100) ms travel"
            )
        }

        // At t = 1,601 ms (1,501 ms > 1.5 s total travel), travel cap triggers takeover.
        XCTAssertEqual(
            tracker.evaluatePointerMove(
                to: CGPoint(x: 600, y: currentY - 10),
                atContinuousTicks: ticks(ms: 1_601),
                ownSurfaces: surfaces
            ),
            .takeover
        )
    }

    func testSettingsOnboardingAndOverlayDismissBadgeRectsAllConvergeAsOwnSurfaces() {
        let surfaces = OwnSurfaceSnapshot(
            hudRectQuartzPt: nil,
            settingsRectQuartzPt: CGRect(x: 100, y: 500, width: 640, height: 420),
            onboardingRectQuartzPt: CGRect(x: 800, y: 450, width: 480, height: 360),
            overlayDismissRectsQuartzPt: [CGRect(x: 300, y: 200, width: 24, height: 24)]
        )

        var overlayTracker = HUDConvergenceTracker()
        overlayTracker.reset(anchorPointPt: CGPoint(x: 312, y: 300))

        XCTAssertEqual(
            overlayTracker.evaluatePointerMove(
                to: CGPoint(x: 312, y: 270),
                atContinuousTicks: ticks(ms: 20),
                ownSurfaces: surfaces
            ),
            .freezeWhileConverging
        )
        XCTAssertEqual(
            overlayTracker.evaluatePointerMove(
                to: CGPoint(x: 312, y: 212),
                atContinuousTicks: ticks(ms: 50),
                ownSurfaces: surfaces
            ),
            .insideOwnSurface(keepMotorFrozen: true)
        )
    }
}
