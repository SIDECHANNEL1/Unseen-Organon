import CoreGraphics
import SkydiveCore
import SkydivePerception
import XCTest

final class CoordinateMapperTests: XCTestCase {
    private func makeMultiDisplayFixture() -> CoordinateMapper {
        let primaryHeight: CGFloat = 982

        // 1. Primary 2x Retina display at Quartz (0, 0, 1512, 982) -> 3024 x 1964 px
        let primary2x = CoordinateMapper.makeDisplayDescriptor(
            displayID: 1,
            quartzFramePt: CGRect(x: 0, y: 0, width: 1512, height: 982),
            backingScaleFactor: 2.0,
            primaryScreenHeightPt: primaryHeight
        )

        // 2. Left external 1x display at Quartz (-1920, 0, 1920, 1080) -> 1920 x 1080 px
        let left1x = CoordinateMapper.makeDisplayDescriptor(
            displayID: 2,
            quartzFramePt: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            backingScaleFactor: 1.0,
            primaryScreenHeightPt: primaryHeight
        )

        // 3. Right external 2x Retina display with Y offset (1512, 120, 2560, 1440) -> 5120 x 2880 px
        let right2x = CoordinateMapper.makeDisplayDescriptor(
            displayID: 3,
            quartzFramePt: CGRect(x: 1512, y: 120, width: 2560, height: 1440),
            backingScaleFactor: 2.0,
            primaryScreenHeightPt: primaryHeight
        )

        // 4. Above primary 2x display with negative Quartz Y (-524, -1440, 2560, 1440) -> 5120 x 2880 px
        let above2x = CoordinateMapper.makeDisplayDescriptor(
            displayID: 4,
            quartzFramePt: CGRect(x: -524, y: -1440, width: 2560, height: 1440),
            backingScaleFactor: 2.0,
            primaryScreenHeightPt: primaryHeight
        )

        // 5. Below primary 1x display (-408, 1080, 1920, 1080) -> 1920 x 1080 px (non-overlapping with all displays)
        let below1x = CoordinateMapper.makeDisplayDescriptor(
            displayID: 5,
            quartzFramePt: CGRect(x: -408, y: 1080, width: 1920, height: 1080),
            backingScaleFactor: 1.0,
            primaryScreenHeightPt: primaryHeight
        )

        return CoordinateMapper(
            displays: [primary2x, left1x, right2x, above2x, below1x],
            primaryScreenHeightPt: primaryHeight
        )
    }

    func testPrimaryRetina2xExactAndQuantizedPointMapping() {
        let mapper = makeMultiDisplayFixture()

        let topLeftPt = mapper.quartzPoint(fromDisplayPixel: CGPoint(x: 0, y: 0), displayID: 1)
        XCTAssertEqual(topLeftPt, CGPoint(x: 0, y: 0))

        let centerPt = mapper.quartzPoint(fromDisplayPixel: CGPoint(x: 1512, y: 982), displayID: 1)
        XCTAssertEqual(centerPt, CGPoint(x: 756, y: 491))

        let oddPixelPt = mapper.quartzPoint(fromDisplayPixel: CGPoint(x: 501, y: 333), displayID: 1)
        XCTAssertEqual(oddPixelPt, CGPoint(x: 250.5, y: 166.5))

        let resolvedPx = mapper.displayPixelPoint(fromQuartz: CGPoint(x: 250.5, y: 166.5))
        XCTAssertEqual(resolvedPx?.displayID, 1)
        XCTAssertEqual(resolvedPx?.pixelPoint, CGPoint(x: 501, y: 333))
    }

    func testMultiDisplay1xAnd2xQuantizationErrorStaysWithinHalfPoint() {
        let mapper = makeMultiDisplayFixture()
        XCTAssertEqual(mapper.displays.count, 5)

        // Verify the 5-display layout is strictly non-overlapping (like real NSScreen layouts).
        for i in 0..<mapper.displays.count {
            for j in (i + 1)..<mapper.displays.count {
                let intersection = mapper.displays[i].quartzFramePt.intersection(mapper.displays[j].quartzFramePt)
                let overlappingArea = intersection.isNull ? 0 : max(0, intersection.width) * max(0, intersection.height)
                XCTAssertEqual(overlappingArea, 0, "Displays \(i) and \(j) must not overlap")
            }
        }

        let fractionalOffsets: [CGFloat] = [0.01, 0.13, 0.24, 0.25, 0.37, 0.49, 0.50, 0.68, 0.75, 0.99]

        for descriptor in mapper.displays {
            let frame = descriptor.quartzFramePt
            let maxExpectedError: CGFloat = descriptor.backingScaleFactor >= 2.0 ? 0.25 : 0.50
            let baseAnchorsX: [CGFloat] = [frame.minX + 10, frame.midX - 17, frame.maxX - 42]
            let baseAnchorsY: [CGFloat] = [frame.minY + 12, frame.midY - 23, frame.maxY - 35]

            for anchorX in baseAnchorsX {
                for anchorY in baseAnchorsY {
                    for fx in fractionalOffsets {
                        for fy in fractionalOffsets {
                            let targetQuartzPt = CGPoint(x: anchorX + fx, y: anchorY + fy)
                            guard let quantized = mapper.displayPixelPoint(
                                fromQuartz: targetQuartzPt,
                                roundedToNearestPixel: true
                            ) else {
                                XCTFail("Expected display match for \(targetQuartzPt)")
                                continue
                            }
                            XCTAssertEqual(quantized.displayID, descriptor.displayID)

                            guard let roundTrippedPt = mapper.quartzPoint(
                                fromDisplayPixel: quantized.pixelPoint,
                                displayID: quantized.displayID
                            ) else {
                                XCTFail("Expected Quartz mapping for display \(quantized.displayID)")
                                continue
                            }

                            XCTAssertLessThanOrEqual(
                                abs(roundTrippedPt.x - targetQuartzPt.x),
                                maxExpectedError + 1e-9,
                                "X error exceeded \(maxExpectedError) pt on display \(descriptor.displayID)"
                            )
                            XCTAssertLessThanOrEqual(
                                abs(roundTrippedPt.y - targetQuartzPt.y),
                                maxExpectedError + 1e-9,
                                "Y error exceeded \(maxExpectedError) pt on display \(descriptor.displayID)"
                            )
                        }
                    }
                }
            }
        }
    }

    func testAppKitFrameDescriptorBuilderAndCoordinateRoundTrip() {
        let primaryHeight: CGFloat = 982

        // Display positioned above primary in AppKit (+Y up: y = 982..2422) -> Quartz y = -1440..0
        let aboveDescriptor = CoordinateMapper.makeDisplayDescriptor(
            displayID: 10,
            appKitFramePt: CGRect(x: -524, y: 982, width: 2560, height: 1440),
            backingScaleFactor: 2.0,
            primaryScreenHeightPt: primaryHeight
        )
        XCTAssertEqual(aboveDescriptor.quartzFramePt, CGRect(x: -524, y: -1440, width: 2560, height: 1440))
        XCTAssertEqual(aboveDescriptor.pixelWidth, 5120)
        XCTAssertEqual(aboveDescriptor.pixelHeight, 2880)

        // Display positioned below primary in AppKit (+Y up: y = -1080..0) -> Quartz y = 982..2062
        let belowDescriptor = CoordinateMapper.makeDisplayDescriptor(
            displayID: 11,
            appKitFramePt: CGRect(x: 0, y: -1080, width: 1920, height: 1080),
            backingScaleFactor: 1.0,
            primaryScreenHeightPt: primaryHeight
        )
        XCTAssertEqual(belowDescriptor.quartzFramePt, CGRect(x: 0, y: 982, width: 1920, height: 1080))

        let mapper = CoordinateMapper(
            displays: [aboveDescriptor, belowDescriptor],
            primaryScreenHeightPt: primaryHeight
        )
        let appKitWindow = CGRect(x: -200, y: 1200, width: 600, height: 400)
        let quartzWindow = mapper.quartzRect(fromAppKit: appKitWindow)
        XCTAssertEqual(quartzWindow, CGRect(x: -200, y: -618, width: 600, height: 400))
        XCTAssertEqual(mapper.appKitRect(fromQuartz: quartzWindow), appKitWindow)
    }

    func testCrossMonitorWindowSelectsDisplayWithLargestIntersection() {
        let mapper = makeMultiDisplayFixture()

        // Straddles left 1x (-1920..0) and primary 2x (0..1512): 350 pt on left, 150 pt on primary -> display 2.
        let mostlyLeftWindow = CGRect(x: -350, y: 100, width: 500, height: 400)
        XCTAssertEqual(mapper.display(forQuartzRect: mostlyLeftWindow)?.displayID, 2)

        // 100 pt on left, 400 pt on primary -> display 1.
        let mostlyPrimaryWindow = CGRect(x: -100, y: 100, width: 500, height: 400)
        XCTAssertEqual(mapper.display(forQuartzRect: mostlyPrimaryWindow)?.displayID, 1)

        // Bottom-right inclusive boundary point on right 2x monitor (1512 + 2560 = 4072, 120 + 1440 = 1560).
        let boundaryPoint = CGPoint(x: 4072, y: 1560)
        XCTAssertEqual(mapper.display(containingQuartzPoint: boundaryPoint)?.displayID, 3)
    }

    func testCropTransformNativeAndDownscaled1024LongestEdgeMapping() {
        let mapper = makeMultiDisplayFixture()

        // 1. Native 1:1 crop on secondary 2x Retina monitor (display 3 at x=1512, y=120) with fractional request edges.
        let fractionalROI = CGRect(x: 1612.37, y: 240.81, width: 319.62, height: 320.19)
        guard let nativeCrop = mapper.makeCropTransform(
            cropID: "roi_toolbar",
            requestedQuartzRectPt: fractionalROI,
            displayID: 3
        ) else {
            XCTFail("Expected native CropTransform")
            return
        }

        // Edges snap to nearest 2x pixel (<= 0.25 pt per edge).
        XCTAssertLessThanOrEqual(abs(nativeCrop.originPt.x - fractionalROI.origin.x), 0.25 + 1e-9)
        XCTAssertLessThanOrEqual(abs(nativeCrop.originPt.y - fractionalROI.origin.y), 0.25 + 1e-9)
        XCTAssertEqual(nativeCrop.imageSizePx.width, nativeCrop.sizePt.width * 2.0, accuracy: 1e-9)
        XCTAssertEqual(nativeCrop.imageSizePx.height, nativeCrop.sizePt.height * 2.0, accuracy: 1e-9)

        let targetControlPt = CGPoint(x: 1745.3, y: 412.7)
        guard let normalized = CoordinateMapper.normalizedPoint(fromQuartz: targetControlPt, in: nativeCrop),
              let quantizedCropPx = CoordinateMapper.cropImagePixelPoint(
                  fromQuartz: targetControlPt,
                  in: nativeCrop,
                  roundedToNearestPixel: true
              ),
              let mappedFromPx = CoordinateMapper.quartzPoint(
                  fromCropImagePixel: quantizedCropPx,
                  in: nativeCrop
              ) else {
            XCTFail("Expected normalized and pixel mappings inside nativeCrop")
            return
        }

        let mappedFromNormalized = CoordinateMapper.quartzPoint(
            fromNormalizedX: Double(normalized.x),
            normalizedY: Double(normalized.y),
            in: nativeCrop
        )
        XCTAssertEqual(mappedFromNormalized.x, targetControlPt.x, accuracy: 1e-9)
        XCTAssertEqual(mappedFromNormalized.y, targetControlPt.y, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(abs(mappedFromPx.x - targetControlPt.x), 0.25 + 1e-9)
        XCTAssertLessThanOrEqual(abs(mappedFromPx.y - targetControlPt.y), 0.25 + 1e-9)

        // 2. Full-window 2560 x 1440 pt (5120 x 2880 px) crop capped to <= 1024 px longest edge -> 1024 x 576 px.
        let fullRightWindow = CGRect(x: 1512, y: 120, width: 2560, height: 1440)
        guard let downscaledCrop = mapper.makeCropTransform(
            cropID: "roi_current",
            requestedQuartzRectPt: fullRightWindow,
            displayID: 3,
            maxLongestEdgePx: 1024
        ) else {
            XCTFail("Expected downscaled CropTransform")
            return
        }

        XCTAssertEqual(downscaledCrop.imageSizePx, CGSize(width: 1024, height: 576))
        XCTAssertEqual(downscaledCrop.originPt, CGPoint(x: 1512, y: 120))
        XCTAssertEqual(downscaledCrop.sizePt, CGSize(width: 2560, height: 1440))

        let centerFromRoi = CoordinateMapper.quartzPoint(
            fromNormalizedX: 0.5,
            normalizedY: 0.5,
            in: downscaledCrop
        )
        XCTAssertEqual(centerFromRoi, CGPoint(x: 2792, y: 840))

        let quarterFromImagePx = CoordinateMapper.quartzPoint(
            fromCropImagePixel: CGPoint(x: 256, y: 144),
            in: downscaledCrop
        )
        XCTAssertEqual(quarterFromImagePx, CGPoint(x: 2152, y: 480))
    }

    func testCropTransformClampingVisionNormalizedFlipAndInvalidInputs() {
        let mapper = makeMultiDisplayFixture()

        // Overhanging window off top-left of left 1x display (-1920, 0, 1920, 1080) clamps to (-1920, 0, 300, 250).
        let overhangingRect = CGRect(x: -2020, y: -50, width: 400, height: 300)
        let clampedCrop = mapper.makeCropTransform(
            cropID: "roi_clamped",
            requestedQuartzRectPt: overhangingRect,
            displayID: 2,
            clampToDisplayBounds: true
        )
        XCTAssertEqual(clampedCrop?.originPt, CGPoint(x: -1920, y: 0))
        XCTAssertEqual(clampedCrop?.sizePt, CGSize(width: 300, height: 250))
        XCTAssertEqual(clampedCrop?.imageSizePx, CGSize(width: 300, height: 250))

        // Vision bottom-left normalized rect (y=0.10..0.30 from bottom) -> top-left y=0.70..0.90 in Quartz.
        if let clampedCrop {
            let visionBox = CGRect(x: 0.20, y: 0.10, width: 0.50, height: 0.20)
            let quartzBox = CoordinateMapper.quartzRect(fromVisionNormalizedRect: visionBox, in: clampedCrop)
            XCTAssertEqual(quartzBox.origin.x, -1860.0, accuracy: 1e-9)
            XCTAssertEqual(quartzBox.origin.y, 175.0, accuracy: 1e-9)
            XCTAssertEqual(quartzBox.size.width, 150.0, accuracy: 1e-9)
            XCTAssertEqual(quartzBox.size.height, 50.0, accuracy: 1e-9)
        }

        // Degenerate / invalid cases fail cleanly without NaN.
        XCTAssertNil(
            mapper.makeCropTransform(
                cropID: "zero",
                requestedQuartzRectPt: CGRect(x: 10, y: 10, width: 0, height: 100)
            )
        )
        XCTAssertNil(mapper.quartzPoint(fromDisplayPixel: .zero, displayID: 999))
        let zeroCrop = CropTransform(cropID: "empty", originPt: .zero, sizePt: .zero, imageSizePx: .zero)
        XCTAssertNil(CoordinateMapper.normalizedPoint(fromQuartz: CGPoint(x: 5, y: 5), in: zeroCrop))
        XCTAssertNil(CoordinateMapper.quartzPoint(fromCropImagePixel: CGPoint(x: 5, y: 5), in: zeroCrop))
    }
}
