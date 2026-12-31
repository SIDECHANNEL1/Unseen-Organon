import AppKit
import CoreGraphics
import SkydiveCore
import SkydiveUI
import XCTest

final class AnnotationGeometryTests: XCTestCase {
    @MainActor
    func testAllFiveShapesCircleArrowBoxLabelAndColorSwatchStayInDisplayBounds() throws {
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

        // Include interior, extreme display corners/edges, and secondary-display candidates.
        let candidates: [CandidateElement] = [
            CandidateElement(
                id: "#e1",
                snapshotEpoch: 7,
                pid: 4_100,
                windowID: 50,
                role: "AXPopUpButton",
                title: "グラフの種類",
                screenRectPt: CGRect(x: 4, y: 4, width: 120, height: 28) // Near top-left corner of primary display
            ),
            CandidateElement(
                id: "#e2",
                snapshotEpoch: 7,
                pid: 4_100,
                windowID: 50,
                role: "AXButton",
                title: "書式バッジ",
                screenRectPt: CGRect(x: 1_330, y: 12, width: 106, height: 28) // Near top-right edge
            ),
            CandidateElement(
                id: "#e3",
                snapshotEpoch: 7,
                pid: 4_100,
                windowID: 50,
                role: "AXGroup",
                title: "メタデータカード",
                screenRectPt: CGRect(x: 1_240, y: 840, width: 196, height: 56) // Near bottom-right corner
            ),
            CandidateElement(
                id: "#o1",
                snapshotEpoch: 7,
                pid: 4_100,
                windowID: 50,
                role: "AXStaticText",
                title: "凡例の配置",
                screenRectPt: CGRect(x: 8, y: 862, width: 112, height: 34) // Near bottom-left corner
            ),
            CandidateElement(
                id: "#e5",
                snapshotEpoch: 7,
                pid: 4_100,
                windowID: 51,
                role: "AXColorWell",
                title: "配色サンプル",
                screenRectPt: CGRect(x: -1_880, y: -160, width: 96, height: 36) // Secondary display corner
            )
        ]

        let snapshot = ObservationSnapshot(
            epoch: 7,
            capturedAtContinuousTicks: 10_000,
            frontmostPID: 4_100,
            windowID: 50,
            windowTitle: "Editor",
            candidates: candidates,
            roiCrop: CropTransform(
                cropID: "roi_current",
                originPt: CGPoint(x: 200, y: 140),
                sizePt: CGSize(width: 600, height: 400),
                imageSizePx: CGSize(width: 1_200, height: 800)
            ),
            windowBoundsQuartzPt: CGRect(x: 100, y: 80, width: 900, height: 640)
        )

        let specs: [AnnotationSpec] = [
            AnnotationSpec(
                id: "ann-circle",
                shape: .circle,
                targetCandidateID: "#e1",
                colorHex: "#38d9f5",
                text: "ここで変更"
            ),
            AnnotationSpec(
                id: "ann-arrow",
                shape: .arrow,
                targetCandidateID: "#e2",
                colorHex: "#f5b942",
                text: "書式を選択"
            ),
            AnnotationSpec(
                id: "ann-box",
                shape: .box,
                targetCandidateID: "#e3",
                colorHex: "#38d9f5",
                text: "メタデータ領域"
            ),
            AnnotationSpec(
                id: "ann-label",
                shape: .label,
                targetCandidateID: "#o1",
                colorHex: "#38d9f5",
                text: "凡例設定ラベル"
            ),
            AnnotationSpec(
                id: "ann-swatch",
                shape: .colorSwatch,
                targetCandidateID: "#e5",
                colorHex: "#38d9f5",
                backgroundHex: "#151f2b",
                text: "Capri Cyan"
            ),
            AnnotationSpec(
                id: "ann-roi-norm",
                shape: .box,
                normalizedRect: CGRect(x: 0.25, y: 0.5, width: 0.2, height: 0.1),
                colorHex: "#ff5c8a"
            )
        ]

        let resolved = AnnotationGeometry.resolve(
            annotations: specs,
            against: snapshot,
            displays: displays,
            theme: .dark
        )
        XCTAssertEqual(resolved.count, 6)
        XCTAssertEqual(
            Set(resolved.prefix(5).map(\.spec.shape)),
            Set(AnnotationSpec.Shape.allCases)
        )

        let displayByID: [UInt32: CGRect] = [
            primaryDisplay.displayID: primaryQuartz,
            secondaryDisplay.displayID: secondaryQuartz
        ]

        for item in resolved {
            let displayBounds = try XCTUnwrap(displayByID[item.displayID])
            assertRectContained(item.anchorRectQuartzPt, within: displayBounds, context: "\(item.id) anchor")
            assertRectContained(item.highlightRectQuartzPt, within: displayBounds, context: "\(item.id) highlight")
            assertRectContained(item.visualEnvelopeQuartzPt, within: displayBounds, context: "\(item.id) envelope")
            assertRectContained(item.dismissRectQuartzPt, within: displayBounds, context: "\(item.id) dismiss")
            XCTAssertEqual(item.dismissRectQuartzPt.size, CGSize(width: 24, height: 24))

            assertRectContained(
                item.highlightRectQuartzPt,
                within: item.visualEnvelopeQuartzPt,
                context: "\(item.id) highlight inside envelope"
            )
            assertRectContained(
                item.dismissRectQuartzPt,
                within: item.visualEnvelopeQuartzPt,
                context: "\(item.id) dismiss inside envelope"
            )

            if let callout = item.calloutCardRectQuartzPt {
                assertRectContained(callout, within: displayBounds, context: "\(item.id) callout")
                assertRectContained(callout, within: item.visualEnvelopeQuartzPt, context: "\(item.id) callout envelope")
            }

            if let swatch = item.swatchCardRectQuartzPt {
                assertRectContained(swatch, within: displayBounds, context: "\(item.id) swatch")
                assertRectContained(swatch, within: item.visualEnvelopeQuartzPt, context: "\(item.id) swatch envelope")
            }

            if item.spec.shape == .arrow {
                let tail = try XCTUnwrap(item.arrowTailQuartzPt)
                let tip = try XCTUnwrap(item.arrowTipQuartzPt)
                let wingA = try XCTUnwrap(item.arrowWingAQuartzPt)
                let wingB = try XCTUnwrap(item.arrowWingBQuartzPt)

                assertPointContained(tail, within: displayBounds, context: "\(item.id) arrowTail")
                assertPointContained(tip, within: displayBounds, context: "\(item.id) arrowTip")
                assertPointContained(wingA, within: displayBounds, context: "\(item.id) wingA")
                assertPointContained(wingB, within: displayBounds, context: "\(item.id) wingB")

                // T3 invariant: arrowTipQuartzPt within <= 4.0 pt of target anchor edge.
                let tipDistToAnchor = distanceFromPointToRect(tip, rect: item.anchorRectQuartzPt)
                XCTAssertLessThanOrEqual(
                    tipDistToAnchor,
                    4.0,
                    "Arrow tip must lie within <= 4.0 pt of target anchor edge, got \(tipDistToAnchor)"
                )
            }
        }

        // Verify secondary display assignment for #e5 and ROI CropTransform normalizedRect mapping for ann-roi-norm.
        XCTAssertEqual(resolved[4].displayID, secondaryDisplay.displayID)
        XCTAssertNotNil(resolved[4].swatchCardRectQuartzPt)
        XCTAssertNotNil(resolved[3].calloutCardRectQuartzPt)
        XCTAssertEqual(
            resolved[5].anchorRectQuartzPt,
            CGRect(x: 350, y: 340, width: 120, height: 40)
        )
    }

    @MainActor
    func testClampedTargetHighlightPaddingGuaranteesIoUAtLeast065OnSmallControls() {
        let displayQuartz = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let display = DisplayGeometryDescriptor(
            displayID: 1,
            appKitFramePt: displayQuartz,
            quartzFramePt: displayQuartz,
            backingScaleFactor: 2.0,
            pixelWidth: 2_880,
            pixelHeight: 1_800
        )

        let testControlSizes: [CGSize] = [
            CGSize(width: 8, height: 8),
            CGSize(width: 12, height: 12),
            CGSize(width: 16, height: 14),
            CGSize(width: 20, height: 16),
            CGSize(width: 24, height: 24),
            CGSize(width: 160, height: 12),
            CGSize(width: 12, height: 160),
            CGSize(width: 100, height: 32),
            CGSize(width: 280, height: 64)
        ]

        for (sizeIndex, size) in testControlSizes.enumerated() {
            let anchor = CGRect(x: 160 + CGFloat(sizeIndex) * 10, y: 200, width: size.width, height: size.height)
            let directClamped = AnnotationGeometry.clampedHighlightRect(
                for: anchor,
                within: displayQuartz
            )
            let directIoU = directClamped.intersectionOverUnion(with: anchor)
            XCTAssertGreaterThanOrEqual(
                directIoU,
                0.65,
                "Direct highlight clamp for \(size) produced IoU \(directIoU) < 0.65"
            )

            let candidate = CandidateElement(
                id: "#e\(sizeIndex + 1)",
                snapshotEpoch: 1,
                pid: 99,
                windowID: 7,
                role: "AXButton",
                title: "Btn \(sizeIndex)",
                screenRectPt: anchor
            )
            let snapshot = ObservationSnapshot(
                epoch: 1,
                capturedAtContinuousTicks: 1,
                candidates: [candidate]
            )

            for shape in AnnotationSpec.Shape.allCases {
                let spec = AnnotationSpec(
                    id: "spec-\(sizeIndex)-\(shape.rawValue)",
                    shape: shape,
                    targetCandidateID: candidate.id,
                    colorHex: "#38d9f5",
                    backgroundHex: (shape == .colorSwatch) ? "#151f2b" : nil,
                    text: "Label"
                )
                let items = AnnotationGeometry.resolve(
                    annotations: [spec],
                    against: snapshot,
                    displays: [display],
                    theme: .dark
                )
                XCTAssertEqual(items.count, 1)
                if let item = items.first {
                    let resolvedIoU = item.highlightRectQuartzPt.intersectionOverUnion(with: item.anchorRectQuartzPt)
                    XCTAssertGreaterThanOrEqual(
                        resolvedIoU,
                        0.65,
                        "Shape \(shape.rawValue) on control \(size) yielded IoU \(resolvedIoU) < 0.65"
                    )
                }
            }
        }
    }

    @MainActor
    func testDisjoint24x24TopLeftDismissRectsAndExactHexContrastCalculation() throws {
        let displayQuartz = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let display = DisplayGeometryDescriptor(
            displayID: 1,
            appKitFramePt: displayQuartz,
            quartzFramePt: displayQuartz,
            backingScaleFactor: 2.0,
            pixelWidth: 2_880,
            pixelHeight: 1_800
        )

        // Place 10 annotations colliding on the exact same top-left corner anchor (0, 0, 48, 24).
        let cornerCandidate = CandidateElement(
            id: "#e1",
            snapshotEpoch: 3,
            pid: 500,
            windowID: 9,
            role: "AXButton",
            title: "Corner",
            screenRectPt: CGRect(x: 0, y: 0, width: 48, height: 24)
        )
        let snapshot = ObservationSnapshot(
            epoch: 3,
            capturedAtContinuousTicks: 50,
            candidates: [cornerCandidate]
        )

        let collidingSpecs: [AnnotationSpec] = (1...10).map { idx in
            let shape = AnnotationSpec.Shape.allCases[(idx - 1) % AnnotationSpec.Shape.allCases.count]
            return AnnotationSpec(
                id: "collide-\(idx)",
                shape: shape,
                targetCandidateID: "#e1",
                colorHex: "#38D9F5",
                backgroundHex: (shape == .colorSwatch) ? "#151F2B" : nil,
                text: "注釈 \(idx)"
            )
        }

        let resolved = AnnotationGeometry.resolve(
            annotations: collidingSpecs,
            against: snapshot,
            displays: [display],
            theme: .dark
        )
        XCTAssertEqual(resolved.count, 10)

        for i in 0..<resolved.count {
            let rectA = resolved[i].dismissRectQuartzPt
            XCTAssertEqual(rectA.size, CGSize(width: 24, height: 24))
            assertRectContained(rectA, within: displayQuartz, context: "dismiss[\(i)]")

            for j in (i + 1)..<resolved.count {
                let rectB = resolved[j].dismissRectQuartzPt
                let overlap = rectA.intersection(rectB)
                let overlapArea = overlap.isNull ? 0 : (max(0, overlap.width) * max(0, overlap.height))
                XCTAssertEqual(
                    overlapArea,
                    0,
                    accuracy: 0.0001,
                    "Dismiss rects [\(i)] \(rectA) and [\(j)] \(rectB) must be pairwise disjoint"
                )
            }
        }

        // Verify hex normalization and exact WCAG 2.1 sRGB contrast ratios.
        let parsedCyan = try XCTUnwrap(AnnotationGeometry.parseHexColor(" #38D9F5 "))
        XCTAssertEqual(parsedCyan.hex, "#38d9f5")
        XCTAssertEqual(parsedCyan.redByte, 0x38)
        XCTAssertEqual(parsedCyan.greenByte, 0xD9)
        XCTAssertEqual(parsedCyan.blueByte, 0xF5)
        XCTAssertTrue(parsedCyan.isOpaque)

        let parsedElevated = try XCTUnwrap(AnnotationGeometry.parseHexColor("0x151F2B"))
        XCTAssertEqual(parsedElevated.hex, "#151f2b")

        let parsedShortWhite = try XCTUnwrap(AnnotationGeometry.parseHexColor("#FFF"))
        XCTAssertEqual(parsedShortWhite.hex, "#ffffff")
        let parsedBlack = try XCTUnwrap(AnnotationGeometry.parseHexColor("#000000"))
        XCTAssertNil(AnnotationGeometry.parseHexColor("#12G45Z"))
        XCTAssertNil(AnnotationGeometry.parseHexColor("#1234"))

        XCTAssertEqual(
            AnnotationGeometry.wcagContrastRatio(between: parsedShortWhite, and: parsedBlack),
            21.0,
            accuracy: 0.01
        )
        XCTAssertEqual(
            AnnotationGeometry.formattedContrastRatio(between: parsedShortWhite, and: parsedBlack),
            "21.0:1"
        )

        let expectedCyanOnElevated = parsedCyan.contrastRatio(against: parsedElevated)
        XCTAssertEqual(expectedCyanOnElevated, 9.817, accuracy: 0.02)
        XCTAssertEqual(
            AnnotationGeometry.formattedContrastRatio(between: parsedCyan, and: parsedElevated),
            "9.8:1"
        )

        let swatchItem = try XCTUnwrap(resolved.first { $0.spec.shape == .colorSwatch })
        XCTAssertEqual(swatchItem.resolvedForegroundHex, "#38d9f5")
        XCTAssertEqual(swatchItem.resolvedBackgroundHex, "#151f2b")
        XCTAssertEqual(swatchItem.contrastRatioText, "9.8:1")

        let circleWithoutBg = try XCTUnwrap(resolved.first { $0.spec.shape == .circle })
        XCTAssertEqual(circleWithoutBg.resolvedForegroundHex, "#38d9f5")
        XCTAssertNil(circleWithoutBg.resolvedBackgroundHex)
        XCTAssertNil(circleWithoutBg.contrastRatioText)

        // Also verify SkydiveOverlayCanvasView opaque sRGB swatch pixel rendering (0 channel delta), zero blur, and Reduce Motion 0 ms.
        XCTAssertEqual(SkydiveOverlayCanvasView.transitionDurationMs(reduceMotion: true), 0)
        XCTAssertLessThanOrEqual(SkydiveOverlayCanvasView.transitionDurationMs(reduceMotion: false), 120)

        let canvas = SkydiveOverlayCanvasView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 360),
            displayQuartzOriginPt: .zero,
            theme: .dark,
            reduceMotionOverride: true
        )
        XCTAssertEqual(canvas.effectiveTransitionDurationMs, 0)
        XCTAssertNil(canvas.hitTest(NSPoint(x: 40, y: 40)))
        XCTAssertFalse(canvas.acceptsFirstResponder)
        XCTAssertFalse(canvas.needsPanelToBecomeKey)

        let swatchDisplay = DisplayGeometryDescriptor(
            displayID: 1,
            appKitFramePt: CGRect(x: 0, y: 0, width: 640, height: 360),
            quartzFramePt: CGRect(x: 0, y: 0, width: 640, height: 360),
            backingScaleFactor: 1.0,
            pixelWidth: 640,
            pixelHeight: 360
        )
        let swatchAnchorCandidate = CandidateElement(
            id: "#e10",
            snapshotEpoch: 1,
            pid: 1,
            windowID: 1,
            role: "AXGroup",
            title: "Anchor",
            screenRectPt: CGRect(x: 60, y: 80, width: 80, height: 36)
        )
        let swatchItems = AnnotationGeometry.resolve(
            annotations: [
                AnnotationSpec(
                    id: "t3-swatch",
                    shape: .colorSwatch,
                    targetCandidateID: "#e10",
                    colorHex: "#38d9f5",
                    backgroundHex: "#151f2b",
                    text: "Capri Swatch"
                )
            ],
            against: ObservationSnapshot(epoch: 1, capturedAtContinuousTicks: 1, candidates: [swatchAnchorCandidate]),
            displays: [swatchDisplay],
            theme: .dark
        )
        canvas.setAnnotations(swatchItems, theme: .dark)
        let rendered = try XCTUnwrap(canvas.renderToSRGBImage(scaleFactor: 1.0))
        XCTAssertTrue(
            imageContainsExactRGB(rendered, red: 0x38, green: 0xD9, blue: 0xF5),
            "Rendered sRGB swatch must contain exact #38d9f5 (56, 217, 245) pixels with 0 channel delta"
        )
        XCTAssertTrue(
            imageContainsExactRGB(rendered, red: 0x15, green: 0x1F, blue: 0x2B),
            "Rendered sRGB swatch must contain exact #151f2b (21, 31, 43) pixels with 0 channel delta"
        )
    }

    // MARK: - Helpers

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

    private func assertPointContained(
        _ pt: CGPoint,
        within outer: CGRect,
        context: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let eps: CGFloat = 0.001
        XCTAssertGreaterThanOrEqual(pt.x, outer.minX - eps, "\(context) x out of bounds", file: file, line: line)
        XCTAssertGreaterThanOrEqual(pt.y, outer.minY - eps, "\(context) y out of bounds", file: file, line: line)
        XCTAssertLessThanOrEqual(pt.x, outer.maxX + eps, "\(context) x out of bounds", file: file, line: line)
        XCTAssertLessThanOrEqual(pt.y, outer.maxY + eps, "\(context) y out of bounds", file: file, line: line)
    }

    private func distanceFromPointToRect(_ pt: CGPoint, rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - pt.x, 0, pt.x - rect.maxX)
        let dy = max(rect.minY - pt.y, 0, pt.y - rect.maxY)
        return hypot(dx, dy)
    }

    private func imageContainsExactRGB(
        _ image: CGImage,
        red: UInt8,
        green: UInt8,
        blue: UInt8
    ) -> Bool {
        guard let provider = image.dataProvider,
              let cfData = provider.data else {
            return false
        }
        let length = CFDataGetLength(cfData)
        guard let ptr = CFDataGetBytePtr(cfData), length >= 4 else {
            return false
        }
        var offset = 0
        while offset + 3 < length {
            if ptr[offset] == red
                && ptr[offset + 1] == green
                && ptr[offset + 2] == blue
                && ptr[offset + 3] == 255 {
                return true
            }
            offset += 4
        }
        return false
    }
}
