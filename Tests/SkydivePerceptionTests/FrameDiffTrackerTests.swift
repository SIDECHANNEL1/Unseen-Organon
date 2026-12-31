import CoreGraphics
import CoreVideo
import Foundation
import SkydiveCore
import SkydivePerception
import XCTest

final class FrameDiffTrackerTests: XCTestCase {
    func testLumaGridExtractionMatchesKnownSyntheticRGBValues() throws {
        // 4 opaque quadrants matching SkydiveTheme Capri In You colours:
        // Top-Left:     #0d131a (R=13,  G=19,  B=26)
        // Top-Right:    #38d9f5 (R=56,  G=217, B=245)
        // Bottom-Left:  #f5b942 (R=245, G=185, B=66)
        // Bottom-Right: #ff5c8a (R=255, G=92,  B=138)
        let tlRGB: (UInt8, UInt8, UInt8) = (13, 19, 26)
        let trRGB: (UInt8, UInt8, UInt8) = (56, 217, 245)
        let blRGB: (UInt8, UInt8, UInt8) = (245, 185, 66)
        let brRGB: (UInt8, UInt8, UInt8) = (255, 92, 138)

        let expectedTL = FrameDiffTracker.rec709Luma(red: tlRGB.0, green: tlRGB.1, blue: tlRGB.2)
        let expectedTR = FrameDiffTracker.rec709Luma(red: trRGB.0, green: trRGB.1, blue: trRGB.2)
        let expectedBL = FrameDiffTracker.rec709Luma(red: blRGB.0, green: blRGB.1, blue: blRGB.2)
        let expectedBR = FrameDiffTracker.rec709Luma(red: brRGB.0, green: brRGB.1, blue: brRGB.2)

        let widthPx = 640
        let heightPx = 360
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 360)
        let tracker = FrameDiffTracker()

        let rgbaImage = try Self.makeQuadrantCGImage(
            widthPx: widthPx,
            heightPx: heightPx,
            isBGRA32Little: false,
            topLeft: tlRGB,
            topRight: trRGB,
            bottomLeft: blRGB,
            bottomRight: brRGB
        )
        let bgraImage = try Self.makeQuadrantCGImage(
            widthPx: widthPx,
            heightPx: heightPx,
            isBGRA32Little: true,
            topLeft: tlRGB,
            topRight: trRGB,
            bottomLeft: blRGB,
            bottomRight: brRGB
        )
        let bgraPixelBuffer = try Self.makeQuadrantBGRAPixelBuffer(
            widthPx: widthPx,
            heightPx: heightPx,
            topLeft: tlRGB,
            topRight: trRGB,
            bottomLeft: blRGB,
            bottomRight: brRGB
        )

        let rgbaGrid = tracker.computeLumaGrid(from: rgbaImage, sourceBoundsQuartzPt: bounds, atContinuousTicks: 100)
        let bgraGrid = tracker.computeLumaGrid(from: bgraImage, sourceBoundsQuartzPt: bounds, atContinuousTicks: 100)
        let cvGrid = try XCTUnwrap(
            tracker.computeLumaGrid(from: bgraPixelBuffer, sourceBoundsQuartzPt: bounds, atContinuousTicks: 100)
        )

        XCTAssertEqual(rgbaGrid.cellMeans.count, LumaGrid64x36.cellCount)
        XCTAssertEqual(rgbaGrid, bgraGrid, "RGBA8 and BGRA8 extraction must yield identical 64x36 luma grids")
        XCTAssertEqual(rgbaGrid, cvGrid, "CVPixelBuffer 32BGRA extraction must match CGImage extraction")

        for row in 0..<LumaGrid64x36.rows {
            for col in 0..<LumaGrid64x36.columns {
                let actual = rgbaGrid.cellMeans[row * LumaGrid64x36.columns + col]
                let expected: UInt8
                if row < 18 && col < 32 {
                    expected = expectedTL
                } else if row < 18 && col >= 32 {
                    expected = expectedTR
                } else if row >= 18 && col < 32 {
                    expected = expectedBL
                } else {
                    expected = expectedBR
                }
                XCTAssertEqual(actual, expected, "Mismatch at cell (col=\(col), row=\(row))")
            }
        }
    }

    func testQuantizedHashStableUnderSubThresholdNoiseAndInvalidatesOnEdit() throws {
        let tracker = FrameDiffTracker()
        let bounds = CGRect(x: 100, y: 80, width: 640, height: 360)

        // Luma 34 (`34 >> 4 == 2`) vs noisy luma 43 (`43 >> 4 == 2`, delta 9 < 12):
        // 4-bit bucket is identical across all 2,304 cells and per-cell delta < 12.
        let baseImage = try Self.makeUniformGrayscaleRGBImage(widthPx: 256, heightPx: 144, gray: 34)
        let noisyImage = try Self.makeUniformGrayscaleRGBImage(widthPx: 256, heightPx: 144, gray: 43)

        let baseGrid = tracker.computeLumaGrid(from: baseImage, sourceBoundsQuartzPt: bounds, atContinuousTicks: 1_000)
        let noisyGrid = tracker.computeLumaGrid(from: noisyImage, sourceBoundsQuartzPt: bounds, atContinuousTicks: 1_500)

        XCTAssertEqual(baseGrid.quantizedHash, noisyGrid.quantizedHash)
        let subThresholdDiff = tracker.diff(previous: baseGrid, current: noisyGrid)
        XCTAssertEqual(subThresholdDiff.changedCellCount, 0)
        XCTAssertFalse(subThresholdDiff.hasMeaningfulDelta)

        // Localized UI edit: paint a bright button region (gray 210, bucket 13) in top-left quadrant.
        let editedImage = try Self.makeEditedPatchImage(
            widthPx: 256,
            heightPx: 144,
            backgroundGray: 34,
            patchPixelRect: CGRect(x: 16, y: 16, width: 48, height: 32),
            patchGray: 210
        )
        let editedGrid = tracker.computeLumaGrid(from: editedImage, sourceBoundsQuartzPt: bounds, atContinuousTicks: 2_000)

        XCTAssertNotEqual(editedGrid.quantizedHash, baseGrid.quantizedHash)
        let editDiff = tracker.diff(previous: baseGrid, current: editedGrid)
        XCTAssertGreaterThan(editDiff.changedCellCount, 0)
        XCTAssertTrue(editDiff.hasMeaningfulDelta)
    }

    func testTargetROIDiffDelegatesToCoreAndNeverCallsModel() throws {
        let tracker = FrameDiffTracker(
            perCellDeltaThreshold: 12,
            globalChangedFractionThreshold: 0.005
        )

        // Passive contract audit: FrameDiffTracker stores only scalar thresholds (zero backend/model references).
        let mirrorChildren = Array(Mirror(reflecting: tracker).children)
        XCTAssertEqual(mirrorChildren.count, 2)

        let bounds = CGRect(x: 0, y: 0, width: 640, height: 360)
        let baseCells = [UInt8](repeating: 40, count: LumaGrid64x36.cellCount)
        let gridBefore = LumaGrid64x36(cellMeans: baseCells, sourceBoundsQuartzPt: bounds, computedAtContinuousTicks: 10)

        // Mutate 3 cells inside top-left button ROI (x: 20..60, y: 20..50) AND 30 cells of background animation at bottom-right.
        var afterCells = baseCells
        afterCells[2 * 64 + 2] = 180
        afterCells[2 * 64 + 3] = 180
        afterCells[3 * 64 + 2] = 180
        for col in 30..<60 {
            afterCells[32 * 64 + col] = 200
        }
        let gridAfter = LumaGrid64x36(cellMeans: afterCells, sourceBoundsQuartzPt: bounds, computedAtContinuousTicks: 20)

        let buttonROI = CGRect(x: 20, y: 20, width: 40, height: 30)
        let untouchedROI = CGRect(x: 200, y: 100, width: 60, height: 40)

        let trackerHitDiff = tracker.diff(previous: gridBefore, current: gridAfter, roiQuartzPt: buttonROI)
        let coreHitDiff = LumaGrid64x36.diff(
            from: gridBefore,
            to: gridAfter,
            roiQuartzPt: buttonROI,
            perCellDeltaThreshold: 12,
            globalChangedFractionThreshold: 0.005
        )
        XCTAssertEqual(trackerHitDiff, coreHitDiff)
        XCTAssertEqual(trackerHitDiff.roiChangedCellCount, 3)
        XCTAssertTrue(trackerHitDiff.hasMeaningfulDelta)

        let trackerUntouchedDiff = tracker.diff(previous: gridBefore, current: gridAfter, roiQuartzPt: untouchedROI)
        let coreUntouchedDiff = LumaGrid64x36.diff(
            from: gridBefore,
            to: gridAfter,
            roiQuartzPt: untouchedROI,
            perCellDeltaThreshold: 12,
            globalChangedFractionThreshold: 0.005
        )
        XCTAssertEqual(trackerUntouchedDiff, coreUntouchedDiff)
        XCTAssertEqual(trackerUntouchedDiff.roiChangedCellCount, 0)
        XCTAssertFalse(trackerUntouchedDiff.hasMeaningfulDelta)
    }

    // MARK: - Synthetic Bitmap Helpers

    private static func makeQuadrantCGImage(
        widthPx: Int,
        heightPx: Int,
        isBGRA32Little: Bool,
        topLeft: (UInt8, UInt8, UInt8),
        topRight: (UInt8, UInt8, UInt8),
        bottomLeft: (UInt8, UInt8, UInt8),
        bottomRight: (UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: UInt32 = isBGRA32Little
            ? (CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            : CGImageAlphaInfo.premultipliedLast.rawValue

        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: widthPx,
                height: heightPx,
                bitsPerComponent: 8,
                bytesPerRow: widthPx * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        )
        let raw = try XCTUnwrap(ctx.data)
        let ptr = raw.assumingMemoryBound(to: UInt8.self)
        let halfW = widthPx / 2
        let halfH = heightPx / 2

        for y in 0..<heightPx {
            let row = ptr + y * widthPx * 4
            for x in 0..<widthPx {
                let rgb: (UInt8, UInt8, UInt8)
                if y < halfH && x < halfW {
                    rgb = topLeft
                } else if y < halfH && x >= halfW {
                    rgb = topRight
                } else if y >= halfH && x < halfW {
                    rgb = bottomLeft
                } else {
                    rgb = bottomRight
                }
                if isBGRA32Little {
                    row[x * 4 + 0] = rgb.2
                    row[x * 4 + 1] = rgb.1
                    row[x * 4 + 2] = rgb.0
                    row[x * 4 + 3] = 255
                } else {
                    row[x * 4 + 0] = rgb.0
                    row[x * 4 + 1] = rgb.1
                    row[x * 4 + 2] = rgb.2
                    row[x * 4 + 3] = 255
                }
            }
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    private static func makeQuadrantBGRAPixelBuffer(
        widthPx: Int,
        heightPx: Int,
        topLeft: (UInt8, UInt8, UInt8),
        topRight: (UInt8, UInt8, UInt8),
        bottomLeft: (UInt8, UInt8, UInt8),
        bottomRight: (UInt8, UInt8, UInt8)
    ) throws -> CVPixelBuffer {
        var pbOpt: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                widthPx,
                heightPx,
                kCVPixelFormatType_32BGRA,
                nil,
                &pbOpt
            ),
            kCVReturnSuccess
        )
        let pb = try XCTUnwrap(pbOpt)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(pb, []), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb))
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let halfW = widthPx / 2
        let halfH = heightPx / 2

        for y in 0..<heightPx {
            let row = ptr + y * bytesPerRow
            for x in 0..<widthPx {
                let rgb: (UInt8, UInt8, UInt8)
                if y < halfH && x < halfW {
                    rgb = topLeft
                } else if y < halfH && x >= halfW {
                    rgb = topRight
                } else if y >= halfH && x < halfW {
                    rgb = bottomLeft
                } else {
                    rgb = bottomRight
                }
                row[x * 4 + 0] = rgb.2
                row[x * 4 + 1] = rgb.1
                row[x * 4 + 2] = rgb.0
                row[x * 4 + 3] = 255
            }
        }
        return pb
    }

    private static func makeUniformGrayscaleRGBImage(
        widthPx: Int,
        heightPx: Int,
        gray: UInt8
    ) throws -> CGImage {
        try makeEditedPatchImage(
            widthPx: widthPx,
            heightPx: heightPx,
            backgroundGray: gray,
            patchPixelRect: .zero,
            patchGray: gray
        )
    }

    private static func makeEditedPatchImage(
        widthPx: Int,
        heightPx: Int,
        backgroundGray: UInt8,
        patchPixelRect: CGRect,
        patchGray: UInt8
    ) throws -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(
            CGContext(
                data: nil,
                width: widthPx,
                height: heightPx,
                bitsPerComponent: 8,
                bytesPerRow: widthPx * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let raw = try XCTUnwrap(ctx.data)
        let ptr = raw.assumingMemoryBound(to: UInt8.self)
        let minX = Int(patchPixelRect.minX)
        let maxX = Int(patchPixelRect.maxX)
        let minY = Int(patchPixelRect.minY)
        let maxY = Int(patchPixelRect.maxY)

        for y in 0..<heightPx {
            let row = ptr + y * widthPx * 4
            for x in 0..<widthPx {
                let insidePatch = patchPixelRect.width > 0
                    && patchPixelRect.height > 0
                    && x >= minX && x < maxX
                    && y >= minY && y < maxY
                let v = insidePatch ? patchGray : backgroundGray
                row[x * 4 + 0] = v
                row[x * 4 + 1] = v
                row[x * 4 + 2] = v
                row[x * 4 + 3] = 255
            }
        }
        return try XCTUnwrap(ctx.makeImage())
    }
}
