import CoreGraphics
import CoreVideo
import Foundation
import SkydiveCore

/// Passive strided `64x36` luma dirty-grid extractor (`DESIGN.md` §4.8, §5.2; `M2_PLAN.md` §3.3).
///
/// Computes `2,304`-byte cell means and a 4-bit quantized 64-bit FNV-1a cache hash directly from
/// `CGImage` or `CVPixelBuffer` memory, delegating pure grid comparison to `LumaGrid64x36.diff`
/// in `SkydiveCore`. Never triggers unsolicited model turns.
public struct FrameDiffTracker: Sendable {
    public static let maxSamplesPerCellAxis: Int = 8

    public let perCellDeltaThreshold: UInt8
    public let globalChangedFractionThreshold: Double

    public init(
        perCellDeltaThreshold: UInt8 = LumaGrid64x36.defaultPerCellDeltaThreshold,
        globalChangedFractionThreshold: Double = LumaGrid64x36.defaultGlobalChangedFractionThreshold
    ) {
        self.perCellDeltaThreshold = perCellDeltaThreshold
        self.globalChangedFractionThreshold = globalChangedFractionThreshold
    }

    /// Integer Rec.709 luma (`0.2126 R + 0.7152 G + 0.0722 B`, rounded to nearest `0...255`).
    @inline(__always)
    public static func rec709Luma(red: UInt8, green: UInt8, blue: UInt8) -> UInt8 {
        let weighted = 2126 * Int(red) + 7152 * Int(green) + 722 * Int(blue) + 5000
        return UInt8(weighted / 10_000)
    }

    public func computeLumaGrid(
        from cgImage: CGImage,
        sourceBoundsQuartzPt: CGRect,
        atContinuousTicks: UInt64 = MonotonicTime.nowTicks()
    ) -> LumaGrid64x36 {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else {
            return LumaGrid64x36(
                cellMeans: [UInt8](repeating: 0, count: LumaGrid64x36.cellCount),
                sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                computedAtContinuousTicks: atContinuousTicks
            )
        }

        if let directMeans = Self.extractDirect8BitCGImageCellMeans(cgImage) {
            return LumaGrid64x36(
                cellMeans: directMeans,
                sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                computedAtContinuousTicks: atContinuousTicks
            )
        }

        let fallbackMeans = Self.extractViaNormalizedContextCellMeans(cgImage)
        return LumaGrid64x36(
            cellMeans: fallbackMeans,
            sourceBoundsQuartzPt: sourceBoundsQuartzPt,
            computedAtContinuousTicks: atContinuousTicks
        )
    }

    public func computeLumaGrid(
        from pixelBuffer: CVPixelBuffer,
        sourceBoundsQuartzPt: CGRect,
        atContinuousTicks: UInt64 = MonotonicTime.nowTicks()
    ) -> LumaGrid64x36? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else {
            return nil
        }

        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        }

        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)

        if CVPixelBufferIsPlanar(pixelBuffer) {
            // Bi-planar YCbCr (`420v` / `420f`): plane 0 is an 8-bit luma plane.
            guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1,
                  let planeBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
                return nil
            }
            let planeWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let planeHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            guard planeWidth > 0, planeHeight > 0, bytesPerRow >= planeWidth else {
                return nil
            }
            let ptr = planeBase.assumingMemoryBound(to: UInt8.self)
            let means = Self.sampleMonochrome8Buffer(
                basePtr: ptr,
                width: planeWidth,
                height: planeHeight,
                bytesPerRow: bytesPerRow
            )
            return LumaGrid64x36(
                cellMeans: means,
                sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                computedAtContinuousTicks: atContinuousTicks
            )
        }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)

        switch pixelFormat {
        case kCVPixelFormatType_32BGRA:
            guard bytesPerRow >= width * 4 else { return nil }
            let means = Self.samplePacked32RGBBuffer(
                basePtr: ptr,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                redOffset: 2,
                greenOffset: 1,
                blueOffset: 0
            )
            return LumaGrid64x36(
                cellMeans: means,
                sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                computedAtContinuousTicks: atContinuousTicks
            )
        case kCVPixelFormatType_32RGBA:
            guard bytesPerRow >= width * 4 else { return nil }
            let means = Self.samplePacked32RGBBuffer(
                basePtr: ptr,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                redOffset: 0,
                greenOffset: 1,
                blueOffset: 2
            )
            return LumaGrid64x36(
                cellMeans: means,
                sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                computedAtContinuousTicks: atContinuousTicks
            )
        case kCVPixelFormatType_32ARGB:
            guard bytesPerRow >= width * 4 else { return nil }
            let means = Self.samplePacked32RGBBuffer(
                basePtr: ptr,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                redOffset: 1,
                greenOffset: 2,
                blueOffset: 3
            )
            return LumaGrid64x36(
                cellMeans: means,
                sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                computedAtContinuousTicks: atContinuousTicks
            )
        case kCVPixelFormatType_OneComponent8:
            guard bytesPerRow >= width else { return nil }
            let means = Self.sampleMonochrome8Buffer(
                basePtr: ptr,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow
            )
            return LumaGrid64x36(
                cellMeans: means,
                sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                computedAtContinuousTicks: atContinuousTicks
            )
        default:
            return nil
        }
    }

    public func diff(
        previous: LumaGrid64x36,
        current: LumaGrid64x36,
        roiQuartzPt: CGRect? = nil
    ) -> FrameDiffResult {
        LumaGrid64x36.diff(
            from: previous,
            to: current,
            roiQuartzPt: roiQuartzPt,
            perCellDeltaThreshold: perCellDeltaThreshold,
            globalChangedFractionThreshold: globalChangedFractionThreshold
        )
    }

    // MARK: - Internal Strided Samplers

    private static func extractDirect8BitCGImageCellMeans(_ cgImage: CGImage) -> [UInt8]? {
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = cgImage.bytesPerRow
        guard cgImage.bitsPerComponent == 8,
              let colorModel = cgImage.colorSpace?.model,
              let provider = cgImage.dataProvider,
              let cfData = provider.data,
              let basePtr = CFDataGetBytePtr(cfData) else {
            return nil
        }

        let byteCount = CFDataGetLength(cfData)

        if colorModel == .monochrome, cgImage.bitsPerPixel == 8 {
            let requiredBytes = (height - 1) * bytesPerRow + width
            guard bytesPerRow >= width, byteCount >= requiredBytes else {
                return nil
            }
            return sampleMonochrome8Buffer(
                basePtr: basePtr,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow
            )
        }

        if colorModel == .rgb, cgImage.bitsPerPixel == 32 {
            let requiredBytes = (height - 1) * bytesPerRow + width * 4
            guard bytesPerRow >= width * 4, byteCount >= requiredBytes,
                  let offsets = rgbChannelOffsets(for: cgImage) else {
                return nil
            }
            return samplePacked32RGBBuffer(
                basePtr: basePtr,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                redOffset: offsets.red,
                greenOffset: offsets.green,
                blueOffset: offsets.blue
            )
        }

        return nil
    }

    private static func rgbChannelOffsets(for cgImage: CGImage) -> (red: Int, green: Int, blue: Int)? {
        let alphaInfo = cgImage.alphaInfo
        let rawByteOrder = cgImage.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue
        let isLittleEndian32 = (rawByteOrder == CGBitmapInfo.byteOrder32Little.rawValue)

        switch alphaInfo {
        case .premultipliedLast, .last, .noneSkipLast:
            if isLittleEndian32 {
                // 0xRRGGBBAA stored little-endian -> [A, B, G, R]
                return (red: 3, green: 2, blue: 1)
            }
            // Big-endian / default byte order -> [R, G, B, A]
            return (red: 0, green: 1, blue: 2)
        case .premultipliedFirst, .first, .noneSkipFirst:
            if isLittleEndian32 {
                // 0xAARRGGBB stored little-endian (kCVPixelFormatType_32BGRA) -> [B, G, R, A]
                return (red: 2, green: 1, blue: 0)
            }
            // Big-endian / default byte order -> [A, R, G, B]
            return (red: 1, green: 2, blue: 3)
        case .none, .alphaOnly:
            return nil
        @unknown default:
            return nil
        }
    }

    private static func extractViaNormalizedContextCellMeans(_ cgImage: CGImage) -> [UInt8] {
        // Compact 4x supersampled scratch buffer (256x144 = 147 KiB) handles arbitrary exotic CGImage formats.
        let scratchWidth = min(max(LumaGrid64x36.columns, cgImage.width), LumaGrid64x36.columns * 4)
        let scratchHeight = min(max(LumaGrid64x36.rows, cgImage.height), LumaGrid64x36.rows * 4)
        let bytesPerRow = scratchWidth * 4
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: scratchWidth,
            height: scratchHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let rawData = ctx.data else {
            return [UInt8](repeating: 0, count: LumaGrid64x36.cellCount)
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: scratchWidth, height: scratchHeight))
        let ptr = rawData.assumingMemoryBound(to: UInt8.self)
        return samplePacked32RGBBuffer(
            basePtr: ptr,
            width: scratchWidth,
            height: scratchHeight,
            bytesPerRow: bytesPerRow,
            redOffset: 0,
            greenOffset: 1,
            blueOffset: 2
        )
    }

    private static func samplePacked32RGBBuffer(
        basePtr: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        redOffset: Int,
        greenOffset: Int,
        blueOffset: Int
    ) -> [UInt8] {
        let cols = LumaGrid64x36.columns
        let rows = LumaGrid64x36.rows
        var means = [UInt8](repeating: 0, count: LumaGrid64x36.cellCount)

        for row in 0..<rows {
            let yStart = min(height - 1, (row * height) / rows)
            let yEnd = min(height, max(yStart + 1, ((row + 1) * height) / rows))
            let cellH = max(1, yEnd - yStart)
            let samplesY = min(cellH, maxSamplesPerCellAxis)

            for col in 0..<cols {
                let xStart = min(width - 1, (col * width) / cols)
                let xEnd = min(width, max(xStart + 1, ((col + 1) * width) / cols))
                let cellW = max(1, xEnd - xStart)
                let samplesX = min(cellW, maxSamplesPerCellAxis)

                var lumaSum = 0
                var sampleCount = 0

                for sy in 0..<samplesY {
                    let y: Int
                    if samplesY == cellH {
                        y = yStart + sy
                    } else {
                        y = yStart + ((2 * sy + 1) * cellH) / (2 * samplesY)
                    }
                    let rowBase = basePtr + y * bytesPerRow

                    for sx in 0..<samplesX {
                        let x: Int
                        if samplesX == cellW {
                            x = xStart + sx
                        } else {
                            x = xStart + ((2 * sx + 1) * cellW) / (2 * samplesX)
                        }
                        let pixelPtr = rowBase + (x << 2)
                        let r = pixelPtr[redOffset]
                        let g = pixelPtr[greenOffset]
                        let b = pixelPtr[blueOffset]
                        lumaSum += Int(rec709Luma(red: r, green: g, blue: b))
                        sampleCount += 1
                    }
                }

                if sampleCount > 0 {
                    means[row * cols + col] = UInt8((lumaSum + sampleCount / 2) / sampleCount)
                }
            }
        }

        return means
    }

    private static func sampleMonochrome8Buffer(
        basePtr: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> [UInt8] {
        let cols = LumaGrid64x36.columns
        let rows = LumaGrid64x36.rows
        var means = [UInt8](repeating: 0, count: LumaGrid64x36.cellCount)

        for row in 0..<rows {
            let yStart = min(height - 1, (row * height) / rows)
            let yEnd = min(height, max(yStart + 1, ((row + 1) * height) / rows))
            let cellH = max(1, yEnd - yStart)
            let samplesY = min(cellH, maxSamplesPerCellAxis)

            for col in 0..<cols {
                let xStart = min(width - 1, (col * width) / cols)
                let xEnd = min(width, max(xStart + 1, ((col + 1) * width) / cols))
                let cellW = max(1, xEnd - xStart)
                let samplesX = min(cellW, maxSamplesPerCellAxis)

                var lumaSum = 0
                var sampleCount = 0

                for sy in 0..<samplesY {
                    let y = (samplesY == cellH)
                        ? (yStart + sy)
                        : (yStart + ((2 * sy + 1) * cellH) / (2 * samplesY))
                    let rowBase = basePtr + y * bytesPerRow

                    for sx in 0..<samplesX {
                        let x = (samplesX == cellW)
                            ? (xStart + sx)
                            : (xStart + ((2 * sx + 1) * cellW) / (2 * samplesX))
                        lumaSum += Int(rowBase[x])
                        sampleCount += 1
                    }
                }

                if sampleCount > 0 {
                    means[row * cols + col] = UInt8((lumaSum + sampleCount / 2) / sampleCount)
                }
            }
        }

        return means
    }
}
