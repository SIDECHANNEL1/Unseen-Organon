import AppKit
import CoreGraphics
import Foundation
import SkydiveCore
import SkydiveUI
import XCTest

final class SpeculativePreviewOverlayTests: XCTestCase {
    @MainActor
    func testPreviewTargetResolvesDisplayClampedRingWithIoUAtLeast065RejectsOffscreenClippedAnchorsAndRendersOpaqueDashedCyanSRGBPixels() throws {
        let primaryHeight: CGFloat = 900
        let primaryQuartz = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let secondaryQuartz = CGRect(x: -1_920, y: -180, width: 1_920, height: 1_080)

        let primaryDisplay = DisplayGeometryDescriptor(
            displayID: 101,
            appKitFramePt: QuartzScreenGeometry.appKitRect(
                fromQuartz: primaryQuartz,
                primaryScreenHeightPt: primaryHeight
            ),
            quartzFramePt: primaryQuartz,
            backingScaleFactor: 2.0,
            pixelWidth: 2_880,
            pixelHeight: 1_800
        )
        let secondaryDisplay = DisplayGeometryDescriptor(
            displayID: 202,
            appKitFramePt: QuartzScreenGeometry.appKitRect(
                fromQuartz: secondaryQuartz,
                primaryScreenHeightPt: primaryHeight
            ),
            quartzFramePt: secondaryQuartz,
            backingScaleFactor: 1.0,
            pixelWidth: 1_920,
            pixelHeight: 1_080
        )
        let displays = [primaryDisplay, secondaryDisplay]
        let displayByID: [UInt32: CGRect] = [
            primaryDisplay.displayID: primaryQuartz,
            secondaryDisplay.displayID: secondaryQuartz
        ]

        // 1. Small controls, edges/corners on both displays, and slightly clipped (>90% on-screen) edge anchor.
        let validAnchors: [(id: String, rect: CGRect, expectedDisplayID: UInt32)] = [
            ("#e1", CGRect(x: 120, y: 140, width: 1, height: 1), primaryDisplay.displayID),
            ("#e2", CGRect(x: 140, y: 140, width: 6, height: 6), primaryDisplay.displayID),
            ("#e3", CGRect(x: 160, y: 140, width: 8, height: 8), primaryDisplay.displayID),
            ("#e4", CGRect(x: 180, y: 140, width: 12, height: 12), primaryDisplay.displayID),
            ("#e5", CGRect(x: 200, y: 140, width: 12.5, height: 12.5), primaryDisplay.displayID),
            ("#e6", CGRect(x: 240, y: 140, width: 120, height: 32), primaryDisplay.displayID),
            ("#e7", CGRect(x: 0, y: 0, width: 80, height: 28), primaryDisplay.displayID),
            ("#e8", CGRect(x: 1_360, y: 872, width: 80, height: 28), primaryDisplay.displayID),
            ("#e9", CGRect(x: -1_920, y: -180, width: 96, height: 32), secondaryDisplay.displayID),
            ("#e10", CGRect(x: -100, y: 868, width: 100, height: 32), secondaryDisplay.displayID),
            ("#e11", CGRect(x: 1_344, y: 200, width: 100, height: 32), primaryDisplay.displayID) // 96% on-screen
        ]

        let utteranceID = UUID()
        for entry in validAnchors {
            let target = try XCTUnwrap(
                SpeculativePreviewTarget(
                    utteranceID: utteranceID,
                    snapshotEpoch: 4,
                    candidateID: entry.id,
                    anchorRectQuartzPt: entry.rect,
                    matchedTerm: "テストメモ",
                    matchedAtContinuousTicks: 1_000
                )
            )
            let ring = try XCTUnwrap(
                AnnotationGeometry.resolveSpeculativePreviewRing(
                    target: target,
                    displays: displays,
                    renderedAtContinuousTicks: 1_025
                ),
                "Expected valid ring for \(entry.id) at \(entry.rect)"
            )
            let displayBounds = try XCTUnwrap(displayByID[ring.displayID])
            XCTAssertEqual(ring.displayID, entry.expectedDisplayID)
            XCTAssertEqual(ring.utteranceID, utteranceID)
            XCTAssertEqual(ring.snapshotEpoch, 4)
            XCTAssertEqual(ring.candidateID, entry.id)
            XCTAssertEqual(ring.matchedTerm, "テストメモ")
            XCTAssertEqual(ring.renderedAtContinuousTicks, 1_025)
            XCTAssertEqual(ring.badgeRectQuartzPt.size, CGSize(width: 58, height: 18))
            assertRectContained(ring.highlightRectQuartzPt, within: displayBounds, context: "\(entry.id) highlight")
            assertRectContained(ring.badgeRectQuartzPt, within: displayBounds, context: "\(entry.id) badge")
            XCTAssertGreaterThanOrEqual(
                SpeculativePreviewGeometry.intersectionOverUnion(ring.highlightRectQuartzPt, ring.anchorRectQuartzPt),
                SpeculativePreviewGeometry.minimumRequiredPreviewIoU,
                "Post-clamp IoU must stay >= 0.65 for \(entry.id)"
            )
        }

        // 2. Completely off-screen and heavily clipped anchors MUST be rejected with nil.
        let rejectedAnchors: [CGRect] = [
            CGRect(x: 2_200, y: 200, width: 100, height: 32),   // Completely off-screen right
            CGRect(x: 200, y: -220, width: 100, height: 32),     // Above primary top edge
            CGRect(x: 1_390, y: 200, width: 100, height: 32),    // 50% clipped off right edge
            CGRect(x: 400, y: 882, width: 100, height: 32)       // ~44% clipped off bottom edge
        ]
        for badRect in rejectedAnchors {
            let target = try XCTUnwrap(
                SpeculativePreviewTarget(
                    utteranceID: utteranceID,
                    snapshotEpoch: 4,
                    candidateID: "#o1",
                    anchorRectQuartzPt: badRect,
                    matchedTerm: "凡例",
                    matchedAtContinuousTicks: 2_000
                )
            )
            XCTAssertNil(
                AnnotationGeometry.resolveSpeculativePreviewRing(
                    target: target,
                    displays: displays,
                    renderedAtContinuousTicks: 2_010
                ),
                "Expected off-screen/heavily-clipped anchor \(badRect) to return nil"
            )
        }

        // 3. Verify canvas invariants (0 ms Reduce Motion, pass-through, 0 blur) & opaque dashed sRGB rendering.
        let canvas = SkydiveOverlayCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 360),
            displayQuartzOriginPt: .zero,
            theme: .dark,
            reduceMotionOverride: true
        )
        XCTAssertEqual(canvas.effectiveTransitionDurationMs, 0)
        XCTAssertNil(canvas.hitTest(NSPoint(x: 140, y: 150)))
        XCTAssertFalse(canvas.acceptsFirstResponder)
        XCTAssertFalse(canvas.needsPanelToBecomeKey)
        XCTAssertFalse(containsBlurEffectView(in: canvas))

        let canvasDisplay = DisplayGeometryDescriptor(
            displayID: 1,
            appKitFramePt: CGRect(x: 0, y: 0, width: 640, height: 360),
            quartzFramePt: CGRect(x: 0, y: 0, width: 640, height: 360),
            backingScaleFactor: 1.0,
            pixelWidth: 640,
            pixelHeight: 360
        )
        let interiorAnchor = CGRect(x: 120, y: 140, width: 140, height: 50)
        let interiorTarget = try XCTUnwrap(
            SpeculativePreviewTarget(
                utteranceID: utteranceID,
                snapshotEpoch: 5,
                candidateID: "#e12",
                anchorRectQuartzPt: interiorAnchor,
                matchedTerm: "テストメモ",
                matchedAtContinuousTicks: 3_000
            )
        )
        let renderedRing = try XCTUnwrap(
            AnnotationGeometry.resolveSpeculativePreviewRing(
                target: interiorTarget,
                displays: [canvasDisplay],
                renderedAtContinuousTicks: 3_010
            )
        )
        XCTAssertEqual(renderedRing.highlightRectQuartzPt, CGRect(x: 116, y: 136, width: 148, height: 58))
        XCTAssertEqual(renderedRing.badgeRectQuartzPt.size, CGSize(width: 58, height: 18))

        // Dark theme exact opaque sRGB + dashed top segment verification
        canvas.setSpeculativePreview(renderedRing, theme: .dark)
        let darkImage = try XCTUnwrap(canvas.renderToSRGBImage(scaleFactor: 1.0))
        XCTAssertTrue(
            imageContainsExactRGB(darkImage, red: 0x38, green: 0xD9, blue: 0xF5),
            "Dark preview ring must render exact opaque accentCyan #38d9f5 pixels"
        )
        XCTAssertTrue(
            imageContainsExactRGB(darkImage, red: 0x0D, green: 0x13, blue: 0x1A),
            "Dark preview ring must render exact opaque surfacePrimary #0d131a contrast casing pixels"
        )
        XCTAssertTrue(
            imageContainsExactRGB(
                darkImage,
                red: 0x15,
                green: 0x1F,
                blue: 0x2B,
                in: renderedRing.badgeRectQuartzPt
            ),
            "Dark Preview chip must render exact opaque surfaceElevated #151f2b pixels inside badgeRect"
        )
        assertHorizontalDashedStroke(
            in: darkImage,
            rowY: Int(floor(renderedRing.highlightRectQuartzPt.minY)),
            startX: Int(ceil(renderedRing.highlightRectQuartzPt.minX + 10)),
            endX: Int(floor(renderedRing.highlightRectQuartzPt.maxX - 10)),
            accentRed: 0x38,
            accentGreen: 0xD9,
            accentBlue: 0xF5
        )

        // Light theme exact opaque sRGB verification
        canvas.setSpeculativePreview(renderedRing, theme: .light)
        let lightImage = try XCTUnwrap(canvas.renderToSRGBImage(scaleFactor: 1.0))
        XCTAssertTrue(
            imageContainsExactRGB(lightImage, red: 0x00, green: 0x71, blue: 0x8A),
            "Light preview ring must render exact opaque accentCyan #00718a pixels"
        )
        XCTAssertTrue(
            imageContainsExactRGB(
                lightImage,
                red: 0xE7,
                green: 0xEF,
                blue: 0xF6,
                in: renderedRing.badgeRectQuartzPt
            ),
            "Light Preview chip must render exact opaque surfaceElevated #e7eff6 pixels inside badgeRect"
        )
    }

    @MainActor
    func testSetSpeculativePreviewCreatesZeroDismissChildPanelsAndLeavesHasActiveOverlaysFalse() throws {
        let syntheticPrimaryHeightPt: CGFloat = 900.0
        let primaryQuartz = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let secondaryQuartz = CGRect(x: 1_440, y: 0, width: 1_280, height: 800)

        let displayA = DisplayGeometryDescriptor(
            displayID: 11,
            appKitFramePt: QuartzScreenGeometry.appKitRect(
                fromQuartz: primaryQuartz,
                primaryScreenHeightPt: syntheticPrimaryHeightPt
            ),
            quartzFramePt: primaryQuartz,
            backingScaleFactor: 2.0,
            pixelWidth: 2_880,
            pixelHeight: 1_800
        )
        let displayB = DisplayGeometryDescriptor(
            displayID: 22,
            appKitFramePt: QuartzScreenGeometry.appKitRect(
                fromQuartz: secondaryQuartz,
                primaryScreenHeightPt: syntheticPrimaryHeightPt
            ),
            quartzFramePt: secondaryQuartz,
            backingScaleFactor: 1.0,
            pixelWidth: 1_280,
            pixelHeight: 800
        )

        let existingHUDRect = CGRect(x: 330, y: 16, width: 780, height: 156)
        let existingSettingsRect = CGRect(x: 120, y: 180, width: 760, height: 580)
        let ownSurfaceBox = OwnSurfaceBox(
            initialSnapshot: OwnSurfaceSnapshot(
                hudRectQuartzPt: existingHUDRect,
                settingsRectQuartzPt: existingSettingsRect,
                onboardingRectQuartzPt: nil,
                overlayDismissRectsQuartzPt: [],
                isComposerFocused: true
            )
        )
        let siblingHUDWindowID: UInt32 = 999_001
        let excludedWindowBox = ExcludedWindowBox(initialWindowIDs: [siblingHUDWindowID])

        var dismissRectsCallbackCount = 0
        let coordinator = OverlayWindowCoordinator(
            ownSurfaceBox: ownSurfaceBox,
            excludedWindowBox: excludedWindowBox,
            appearanceMode: .dark,
            orderWindowsFront: false,
            eagerlyCreateParentPanels: true,
            displaysProvider: { [displayA, displayB] },
            primaryDisplayHeightProvider: { syntheticPrimaryHeightPt },
            nowTicksProvider: { 42_000 }
        )
        coordinator.onDismissRectsChanged = { _ in
            dismissRectsCallbackCount += 1
        }
        defer { coordinator.teardown() }

        let parentA = try XCTUnwrap(coordinator.parentWindow(forDisplayID: 11))
        let parentB = try XCTUnwrap(coordinator.parentWindow(forDisplayID: 22))
        let parentAID = try XCTUnwrap(parentA.cgWindowID)
        let parentBID = try XCTUnwrap(parentB.cgWindowID)
        let presentingExistential: any OverlayPresenting = coordinator

        // 1. Set speculative preview on Display A through `any OverlayPresenting`.
        let targetA = try XCTUnwrap(
            SpeculativePreviewTarget(
                utteranceID: UUID(),
                snapshotEpoch: 9,
                candidateID: "#e1",
                anchorRectQuartzPt: CGRect(x: 200, y: 220, width: 140, height: 36),
                matchedTerm: "テストメモ",
                matchedAtContinuousTicks: 41_900
            )
        )
        let ringA = try XCTUnwrap(presentingExistential.setSpeculativePreview(targetA, appearanceMode: .dark))
        XCTAssertEqual(ringA.displayID, 11)
        XCTAssertEqual(ringA.renderedAtContinuousTicks, 42_000)
        XCTAssertEqual(presentingExistential.speculativePreviewRing, ringA)
        XCTAssertEqual(parentA.speculativePreviewRing, ringA)
        XCTAssertNil(parentB.speculativePreviewRing)

        // Zero child dismiss panels, zero activeAnnotations / hasActiveOverlays pollution, zero OwnSurfaceBox mutation.
        XCTAssertTrue(coordinator.dismissPanelsByAnnotationID.isEmpty)
        XCTAssertTrue((parentA.childWindows ?? []).isEmpty)
        XCTAssertTrue((parentB.childWindows ?? []).isEmpty)
        XCTAssertTrue(presentingExistential.activeAnnotations.isEmpty)
        XCTAssertFalse(coordinator.hasActiveOverlays)
        XCTAssertFalse(
            SkydiveHUDLayoutDescriptor.resolve(
                sessionState: .listening,
                inputModality: .voice,
                actionSpeedProfile: .balanced,
                provenanceBadge: .appleFoundationModelsDefault,
                isTurnInspectorPresented: false,
                hasActiveOverlays: coordinator.hasActiveOverlays
            ).showsClearAnnotationsButton
        )
        XCTAssertTrue(ownSurfaceBox.read().overlayDismissRectsQuartzPt.isEmpty)
        XCTAssertEqual(ownSurfaceBox.read().hudRectQuartzPt, existingHUDRect)
        XCTAssertEqual(ownSurfaceBox.read().settingsRectQuartzPt, existingSettingsRect)
        XCTAssertEqual(dismissRectsCallbackCount, 0)

        // Click-through .statusBar non-activating panel & 100% self-exclusion preserved.
        XCTAssertTrue(parentA.ignoresMouseEvents)
        XCTAssertEqual(parentA.level, .statusBar)
        XCTAssertFalse(parentA.canBecomeKey)
        XCTAssertFalse(parentA.canBecomeMain)
        XCTAssertEqual(presentingExistential.overlayWindowIDs, [parentAID, parentBID])
        XCTAssertEqual(excludedWindowBox.read(), [siblingHUDWindowID, parentAID, parentBID])

        // 2. Replace with preview on Display B in .light mode -> clears Display A ghost ring.
        let targetB = try XCTUnwrap(
            SpeculativePreviewTarget(
                utteranceID: UUID(),
                snapshotEpoch: 10,
                candidateID: "#o2",
                anchorRectQuartzPt: CGRect(x: 1_640, y: 260, width: 120, height: 32),
                matchedTerm: "凡例",
                matchedAtContinuousTicks: 41_950
            )
        )
        let ringB = try XCTUnwrap(presentingExistential.setSpeculativePreview(targetB, appearanceMode: .light))
        XCTAssertEqual(ringB.displayID, 22)
        XCTAssertEqual(presentingExistential.speculativePreviewRing, ringB)
        XCTAssertNil(parentA.speculativePreviewRing)
        XCTAssertEqual(parentB.speculativePreviewRing, ringB)
        XCTAssertTrue(coordinator.dismissPanelsByAnnotationID.isEmpty)
        XCTAssertFalse(coordinator.hasActiveOverlays)
        XCTAssertEqual(dismissRectsCallbackCount, 0)

        // 3. Replace with unresolvable off-screen target -> clears existing ring and returns nil.
        let offscreenTarget = try XCTUnwrap(
            SpeculativePreviewTarget(
                utteranceID: UUID(),
                snapshotEpoch: 11,
                candidateID: "#e9",
                anchorRectQuartzPt: CGRect(x: 5_000, y: 500, width: 100, height: 30),
                matchedTerm: "範囲外",
                matchedAtContinuousTicks: 41_990
            )
        )
        XCTAssertNil(presentingExistential.setSpeculativePreview(offscreenTarget, appearanceMode: .dark))
        XCTAssertNil(presentingExistential.speculativePreviewRing)
        XCTAssertNil(parentA.speculativePreviewRing)
        XCTAssertNil(parentB.speculativePreviewRing)

        // 4. Re-set then explicitly clear with nil -> returns nil and keeps zero side effects.
        XCTAssertNotNil(presentingExistential.setSpeculativePreview(targetA, appearanceMode: .dark))
        XCTAssertNil(presentingExistential.setSpeculativePreview(nil, appearanceMode: .dark))
        XCTAssertNil(presentingExistential.speculativePreviewRing)
        XCTAssertNil(parentA.speculativePreviewRing)
        XCTAssertNil(parentB.speculativePreviewRing)
        XCTAssertFalse(coordinator.hasActiveOverlays)
        XCTAssertEqual(dismissRectsCallbackCount, 0)
    }

    @MainActor
    func testClearingPreviewRingRestoresCleanCanvasWhilePreservingCommittedAnnotations() throws {
        let displayRect = CGRect(x: 0, y: 0, width: 640, height: 360)
        let display = DisplayGeometryDescriptor(
            displayID: 1,
            appKitFramePt: displayRect,
            quartzFramePt: displayRect,
            backingScaleFactor: 1.0,
            pixelWidth: 640,
            pixelHeight: 360
        )
        let ownSurfaceBox = OwnSurfaceBox(initialSnapshot: .empty)
        let excludedWindowBox = ExcludedWindowBox()
        let coordinator = OverlayWindowCoordinator(
            ownSurfaceBox: ownSurfaceBox,
            excludedWindowBox: excludedWindowBox,
            appearanceMode: .dark,
            orderWindowsFront: false,
            eagerlyCreateParentPanels: true,
            displaysProvider: { [display] },
            primaryDisplayHeightProvider: { 360 }
        )
        defer { coordinator.teardown() }

        let parent = try XCTUnwrap(coordinator.parentWindow(forDisplayID: 1))
        let canvas = parent.canvasView

        // 1. Preview alone -> visible pixels -> clear with nil -> 0 non-transparent pixels.
        let previewTarget = try XCTUnwrap(
            SpeculativePreviewTarget(
                utteranceID: UUID(),
                snapshotEpoch: 1,
                candidateID: "#e3",
                anchorRectQuartzPt: CGRect(x: 420, y: 140, width: 120, height: 50),
                matchedTerm: "テストメモ",
                matchedAtContinuousTicks: 500
            )
        )
        XCTAssertNotNil(coordinator.setSpeculativePreview(previewTarget, appearanceMode: .dark))
        let previewOnlyImage = try XCTUnwrap(canvas.renderToSRGBImage(scaleFactor: 1.0))
        XCTAssertGreaterThan(countNonTransparentPixels(in: previewOnlyImage), 0)

        XCTAssertNil(coordinator.setSpeculativePreview(nil, appearanceMode: .dark))
        let clearedOnlyImage = try XCTUnwrap(canvas.renderToSRGBImage(scaleFactor: 1.0))
        XCTAssertEqual(countNonTransparentPixels(in: clearedOnlyImage), 0)

        // 2. Present 2 committed annotations on the left side (x <= 280), then overlay preview on disjoint right region.
        let snapshot = ObservationSnapshot(
            epoch: 2,
            capturedAtContinuousTicks: 800,
            candidates: [
                CandidateElement(
                    id: "#e1",
                    snapshotEpoch: 2,
                    pid: 42,
                    windowID: 10,
                    role: "AXButton",
                    title: "左ボタン",
                    screenRectPt: CGRect(x: 40, y: 140, width: 80, height: 32)
                ),
                CandidateElement(
                    id: "#e2",
                    snapshotEpoch: 2,
                    pid: 42,
                    windowID: 10,
                    role: "AXColorWell",
                    title: "配色",
                    screenRectPt: CGRect(x: 40, y: 240, width: 80, height: 32)
                )
            ]
        )
        let committed = coordinator.present(
            annotations: [
                AnnotationSpec(id: "committed-circle", shape: .circle, targetCandidateID: "#e1"),
                AnnotationSpec(
                    id: "committed-swatch",
                    shape: .colorSwatch,
                    targetCandidateID: "#e2",
                    colorHex: "#f5b942",
                    backgroundHex: "#151f2b"
                )
            ],
            against: snapshot,
            appearanceMode: .dark
        )
        XCTAssertEqual(committed.count, 2)
        XCTAssertTrue(coordinator.hasActiveOverlays)
        let dismissRectsBeforePreview = ownSurfaceBox.read().overlayDismissRectsQuartzPt
        let windowIDsBeforePreview = coordinator.overlayWindowIDs
        XCTAssertEqual(coordinator.dismissPanelsByAnnotationID.count, 2)

        XCTAssertNotNil(coordinator.setSpeculativePreview(previewTarget, appearanceMode: .dark))
        XCTAssertEqual(coordinator.activeAnnotations, committed)
        XCTAssertTrue(coordinator.hasActiveOverlays)
        XCTAssertEqual(coordinator.dismissPanelsByAnnotationID.count, 2)
        XCTAssertEqual(ownSurfaceBox.read().overlayDismissRectsQuartzPt, dismissRectsBeforePreview)
        XCTAssertEqual(coordinator.overlayWindowIDs, windowIDsBeforePreview)

        let previewRegion = CGRect(x: 410, y: 110, width: 140, height: 90)
        let combinedImage = try XCTUnwrap(canvas.renderToSRGBImage(scaleFactor: 1.0))
        XCTAssertTrue(
            imageContainsExactRGB(combinedImage, red: 0xF5, green: 0xB9, blue: 0x42),
            "Committed #f5b942 swatch pixels must remain rendered alongside preview ring"
        )
        XCTAssertTrue(
            imageContainsExactRGB(combinedImage, red: 0x38, green: 0xD9, blue: 0xF5, in: previewRegion),
            "Preview #38d9f5 pixels must render in the disjoint right region"
        )

        // 3. Clearing preview wipes the right preview region while preserving both committed annotations & 2 child panels.
        XCTAssertNil(coordinator.setSpeculativePreview(nil, appearanceMode: .dark))
        XCTAssertNil(coordinator.speculativePreviewRing)
        XCTAssertEqual(coordinator.activeAnnotations, committed)
        XCTAssertTrue(coordinator.hasActiveOverlays)
        XCTAssertEqual(coordinator.dismissPanelsByAnnotationID.count, 2)

        let afterPreviewClearImage = try XCTUnwrap(canvas.renderToSRGBImage(scaleFactor: 1.0))
        XCTAssertEqual(
            countNonTransparentPixels(in: afterPreviewClearImage, region: previewRegion),
            0,
            "Clearing speculative preview must leave zero non-transparent pixels in the preview region"
        )
        XCTAssertTrue(
            imageContainsExactRGB(afterPreviewClearImage, red: 0xF5, green: 0xB9, blue: 0x42),
            "Committed #f5b942 swatch pixels must survive preview clearing"
        )

        // 4. clearAll() clears both committed annotations and any active preview ring.
        XCTAssertNotNil(coordinator.setSpeculativePreview(previewTarget, appearanceMode: .dark))
        coordinator.clearAll()
        XCTAssertTrue(coordinator.activeAnnotations.isEmpty)
        XCTAssertFalse(coordinator.hasActiveOverlays)
        XCTAssertNil(coordinator.speculativePreviewRing)
        XCTAssertTrue(coordinator.dismissPanelsByAnnotationID.isEmpty)

        let fullyClearedImage = try XCTUnwrap(canvas.renderToSRGBImage(scaleFactor: 1.0))
        XCTAssertEqual(countNonTransparentPixels(in: fullyClearedImage), 0)
    }

    // MARK: - Helpers

    @MainActor
    private func containsBlurEffectView(in view: NSView) -> Bool {
        let typeName = String(describing: type(of: view))
        if typeName.contains("VisualEffect") {
            return true
        }
        return view.subviews.contains { containsBlurEffectView(in: $0) }
    }

    private func assertRectContained(
        _ inner: CGRect,
        within outer: CGRect,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let eps: CGFloat = 0.001
        XCTAssertGreaterThanOrEqual(inner.minX, outer.minX - eps, "\(context) minX out of bounds", file: file, line: line)
        XCTAssertGreaterThanOrEqual(inner.minY, outer.minY - eps, "\(context) minY out of bounds", file: file, line: line)
        XCTAssertLessThanOrEqual(inner.maxX, outer.maxX + eps, "\(context) maxX out of bounds", file: file, line: line)
        XCTAssertLessThanOrEqual(inner.maxY, outer.maxY + eps, "\(context) maxY out of bounds", file: file, line: line)
    }

    private func clampedPixelBounds(for region: CGRect?, in image: CGImage) -> (minX: Int, maxX: Int, minY: Int, maxY: Int) {
        guard let region else {
            return (0, image.width - 1, 0, image.height - 1)
        }
        let minX = max(0, Int(floor(region.minX)))
        let maxX = min(image.width - 1, Int(ceil(region.maxX)) - 1)
        let minY = max(0, Int(floor(region.minY)))
        let maxY = min(image.height - 1, Int(ceil(region.maxY)) - 1)
        return (minX, maxX, minY, maxY)
    }

    private func imageContainsExactRGB(
        _ image: CGImage,
        red: UInt8,
        green: UInt8,
        blue: UInt8,
        in region: CGRect? = nil
    ) -> Bool {
        guard let provider = image.dataProvider,
              let cfData = provider.data,
              let ptr = CFDataGetBytePtr(cfData) else {
            return false
        }
        let length = CFDataGetLength(cfData)
        let bytesPerRow = image.bytesPerRow
        let bounds = clampedPixelBounds(for: region, in: image)
        guard bounds.minX <= bounds.maxX, bounds.minY <= bounds.maxY else {
            return false
        }
        for y in bounds.minY...bounds.maxY {
            let rowStart = y * bytesPerRow
            for x in bounds.minX...bounds.maxX {
                let offset = rowStart + x * 4
                guard offset + 3 < length else {
                    continue
                }
                if ptr[offset] == red
                    && ptr[offset + 1] == green
                    && ptr[offset + 2] == blue
                    && ptr[offset + 3] == 255 {
                    return true
                }
            }
        }
        return false
    }

    private func countNonTransparentPixels(
        in image: CGImage,
        region: CGRect? = nil
    ) -> Int {
        guard let provider = image.dataProvider,
              let cfData = provider.data,
              let ptr = CFDataGetBytePtr(cfData) else {
            return 0
        }
        let length = CFDataGetLength(cfData)
        let bytesPerRow = image.bytesPerRow
        let bounds = clampedPixelBounds(for: region, in: image)
        guard bounds.minX <= bounds.maxX, bounds.minY <= bounds.maxY else {
            return 0
        }
        var count = 0
        for y in bounds.minY...bounds.maxY {
            let rowStart = y * bytesPerRow
            for x in bounds.minX...bounds.maxX {
                let offset = rowStart + x * 4
                guard offset + 3 < length else {
                    continue
                }
                if ptr[offset + 3] != 0 {
                    count += 1
                }
            }
        }
        return count
    }

    private func assertHorizontalDashedStroke(
        in image: CGImage,
        rowY: Int,
        startX: Int,
        endX: Int,
        accentRed: UInt8,
        accentGreen: UInt8,
        accentBlue: UInt8,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let provider = image.dataProvider,
              let cfData = provider.data,
              let ptr = CFDataGetBytePtr(cfData),
              rowY >= 0, rowY < image.height,
              startX >= 0, endX < image.width,
              startX <= endX else {
            XCTFail("Unable to inspect dashed stroke row \(rowY) [\(startX)...\(endX)]", file: file, line: line)
            return
        }
        let length = CFDataGetLength(cfData)
        let rowStart = rowY * image.bytesPerRow
        var accentPixels = 0
        var gapPixels = 0
        var dashToGapTransitions = 0
        var previousWasAccent = false

        for x in startX...endX {
            let offset = rowStart + x * 4
            guard offset + 3 < length else {
                continue
            }
            let r = ptr[offset]
            let g = ptr[offset + 1]
            let b = ptr[offset + 2]
            let a = ptr[offset + 3]

            let isAccent = (r == accentRed && g == accentGreen && b == accentBlue && a == 255)
            let isGap = (a == 0)

            if isAccent {
                accentPixels += 1
                previousWasAccent = true
            } else if isGap {
                gapPixels += 1
                if previousWasAccent {
                    dashToGapTransitions += 1
                    previousWasAccent = false
                }
            }
        }

        XCTAssertGreaterThanOrEqual(accentPixels, 20, "Expected >= 20 opaque accentCyan dash pixels on row \(rowY)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(gapPixels, 10, "Expected >= 10 transparent gap pixels on row \(rowY)", file: file, line: line)
        XCTAssertGreaterThanOrEqual(dashToGapTransitions, 2, "Expected >= 2 dash-to-gap transitions on row \(rowY)", file: file, line: line)
    }
}
