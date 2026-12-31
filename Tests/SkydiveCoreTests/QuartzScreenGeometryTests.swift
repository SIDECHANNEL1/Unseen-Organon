import CoreGraphics
import SkydiveCore
import XCTest

final class QuartzScreenGeometryTests: XCTestCase {
    func testTopAnchoredAppKitHUDFrameConvertsToTopQuartzCoordinates() {
        let primaryHeightPt: CGFloat = 1080
        // Top-anchored HUD in AppKit (+Y up from bottom-left): 20 pt below top edge of 1080 pt screen.
        let appKitHUDFrame = CGRect(x: 460, y: 920, width: 520, height: 140)
        let quartzHUDFrame = QuartzScreenGeometry.quartzRect(
            fromAppKit: appKitHUDFrame,
            primaryScreenHeightPt: primaryHeightPt
        )

        XCTAssertEqual(quartzHUDFrame, CGRect(x: 460, y: 20, width: 520, height: 140))
        XCTAssertEqual(
            QuartzScreenGeometry.appKitRect(
                fromQuartz: quartzHUDFrame,
                primaryScreenHeightPt: primaryHeightPt
            ),
            appKitHUDFrame
        )
    }

    func testBottomLeftOriginAndPointConversionRoundTrip() {
        let primaryHeightPt: CGFloat = 1440
        let bottomLeftAppKitRect = CGRect(x: 0, y: 0, width: 300, height: 200)
        let quartzRect = QuartzScreenGeometry.quartzRect(
            fromAppKit: bottomLeftAppKitRect,
            primaryScreenHeightPt: primaryHeightPt
        )
        XCTAssertEqual(quartzRect, CGRect(x: 0, y: 1240, width: 300, height: 200))

        let appKitBottomLeft = CGPoint(x: 120, y: 0)
        let quartzBottomLeft = QuartzScreenGeometry.quartzPoint(
            fromAppKit: appKitBottomLeft,
            primaryScreenHeightPt: primaryHeightPt
        )
        XCTAssertEqual(quartzBottomLeft, CGPoint(x: 120, y: 1440))

        let appKitTopLeft = CGPoint(x: 120, y: 1440)
        let quartzTopLeft = QuartzScreenGeometry.quartzPoint(
            fromAppKit: appKitTopLeft,
            primaryScreenHeightPt: primaryHeightPt
        )
        XCTAssertEqual(quartzTopLeft, CGPoint(x: 120, y: 0))
        XCTAssertEqual(
            QuartzScreenGeometry.appKitPoint(
                fromQuartz: quartzTopLeft,
                primaryScreenHeightPt: primaryHeightPt
            ),
            appKitTopLeft
        )
    }

    func testSecondaryMonitorNegativeAndAboveBelowPrimaryCoordinates() {
        let primaryHeightPt: CGFloat = 1080

        // Secondary display positioned above primary display in AppKit (y = 1080..2160) -> negative Quartz Y.
        let abovePrimaryAppKit = CGRect(x: -400, y: 1180, width: 500, height: 300)
        let abovePrimaryQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: abovePrimaryAppKit,
            primaryScreenHeightPt: primaryHeightPt
        )
        XCTAssertEqual(abovePrimaryQuartz, CGRect(x: -400, y: -400, width: 500, height: 300))
        XCTAssertEqual(
            QuartzScreenGeometry.appKitRect(
                fromQuartz: abovePrimaryQuartz,
                primaryScreenHeightPt: primaryHeightPt
            ),
            abovePrimaryAppKit
        )

        // Secondary display positioned below primary display in AppKit (y < 0) -> Quartz Y > 1080.
        let belowPrimaryAppKit = CGRect(x: 200, y: -600, width: 400, height: 250)
        let belowPrimaryQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: belowPrimaryAppKit,
            primaryScreenHeightPt: primaryHeightPt
        )
        XCTAssertEqual(belowPrimaryQuartz, CGRect(x: 200, y: 1430, width: 400, height: 250))
        XCTAssertEqual(
            QuartzScreenGeometry.appKitRect(
                fromQuartz: belowPrimaryQuartz,
                primaryScreenHeightPt: primaryHeightPt
            ),
            belowPrimaryAppKit
        )
    }

    func testOwnSurfaceSnapshotQuartzHitTesting() {
        let primaryHeightPt: CGFloat = 1080
        let hudQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: CGRect(x: 460, y: 920, width: 520, height: 140),
            primaryScreenHeightPt: primaryHeightPt
        )
        let settingsQuartz = QuartzScreenGeometry.quartzRect(
            fromAppKit: CGRect(x: 100, y: 200, width: 640, height: 480),
            primaryScreenHeightPt: primaryHeightPt
        )

        let surfaces = OwnSurfaceSnapshot(
            hudRectQuartzPt: hudQuartz,
            settingsRectQuartzPt: settingsQuartz,
            onboardingRectQuartzPt: nil,
            overlayDismissRectsQuartzPt: [CGRect(x: 800, y: 500, width: 24, height: 24)],
            isComposerFocused: false
        )

        // Inside top-anchored HUD in Quartz space (y = 20..160), NOT unflipped AppKit y = 920..1060.
        XCTAssertTrue(surfaces.contains(quartzPointPt: CGPoint(x: 500, y: 60)))
        XCTAssertFalse(surfaces.contains(quartzPointPt: CGPoint(x: 500, y: 950)))
        XCTAssertTrue(surfaces.contains(quartzPointPt: CGPoint(x: 250, y: 500)))
        XCTAssertTrue(surfaces.contains(quartzPointPt: CGPoint(x: 812, y: 512)))
    }
}
