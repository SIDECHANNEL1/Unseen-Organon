import CoreGraphics
import Foundation
import ImageIO
import SkydiveCore

public struct EncodedROICrop: Sendable {
    public let cropTransform: CropTransform
    public let cgImage: CGImage
    public let pngData: Data

    public init(cropTransform: CropTransform, cgImage: CGImage, pngData: Data) {
        self.cropTransform = cropTransform
        self.cgImage = cgImage
        self.pngData = pngData
    }
}

/// Selective still-image ROI cropper and in-memory PNG encoder (`DESIGN.md` §4.4, §5.4; `M2_PLAN.md` §3.5).
///
/// Produces at most one in-memory PNG (`0` disk writes) paired with a pixel-snapped `CropTransform`:
/// - `.focusedWindowOrDirtyROI`: capped at `<= 1,024 px` longest edge
/// - `.denseTargetNativeCrop`: `1:1` native crop capped at `<= 640x640 px`
/// - `.postVerifyRetryTightCrop`: tight retry crop capped at `<= 512x512 px`
public struct ROICropper: Sendable {
    public static let defaultCropID: String = "roi_current"
    public static let standardMaxLongestEdgePx: Int = 1_024
    public static let denseNativeMaxSquarePx: Int = 640
    public static let retryTightCropMaxSquarePx: Int = 512

    public init() {}

    public func cropAndEncodePNG(
        from sourceCGImage: CGImage,
        sourceBoundsQuartzPt: CGRect,
        scope: ROICropScope,
        preferredROIQuartzPt: CGRect? = nil,
        cropID: String = ROICropper.defaultCropID
    ) -> EncodedROICrop? {
        guard let cropped = cropImage(
            from: sourceCGImage,
            sourceBoundsQuartzPt: sourceBoundsQuartzPt,
            scope: scope,
            preferredROIQuartzPt: preferredROIQuartzPt,
            cropID: cropID
        ), let pngData = Self.encodePNGInMemory(cropped.cgImage) else {
            return nil
        }

        return EncodedROICrop(
            cropTransform: cropped.cropTransform,
            cgImage: cropped.cgImage,
            pngData: pngData
        )
    }

    public func cropImage(
        from sourceCGImage: CGImage,
        sourceBoundsQuartzPt: CGRect,
        scope: ROICropScope,
        preferredROIQuartzPt: CGRect? = nil,
        cropID: String = ROICropper.defaultCropID
    ) -> (cropTransform: CropTransform, cgImage: CGImage)? {
        let srcWidthPx = sourceCGImage.width
        let srcHeightPx = sourceCGImage.height
        guard srcWidthPx > 0, srcHeightPx > 0,
              Self.isPositiveFiniteRect(sourceBoundsQuartzPt) else {
            return nil
        }

        let scaleX = CGFloat(srcWidthPx) / sourceBoundsQuartzPt.size.width
        let scaleY = CGFloat(srcHeightPx) / sourceBoundsQuartzPt.size.height
        guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0 else {
            return nil
        }

        switch scope {
        case .omitted:
            return nil

        case .focusedWindowOrDirtyROI(let requestedMaxLongestEdgePx):
            let effectiveMaxEdgePx = min(Self.standardMaxLongestEdgePx, max(1, requestedMaxLongestEdgePx))
            let targetQuartzRect: CGRect
            if let preferred = preferredROIQuartzPt {
                guard Self.isPositiveFiniteRect(preferred) else {
                    return nil
                }
                let inter = preferred.intersection(sourceBoundsQuartzPt)
                guard Self.isPositiveFiniteRect(inter) else {
                    return nil
                }
                targetQuartzRect = inter
            } else {
                targetQuartzRect = sourceBoundsQuartzPt
            }

            guard let pixelRect = Self.snappedSourcePixelRect(
                forQuartzRect: targetQuartzRect,
                in: sourceBoundsQuartzPt,
                srcWidthPx: srcWidthPx,
                srcHeightPx: srcHeightPx,
                scaleX: scaleX,
                scaleY: scaleY
            ) else {
                return nil
            }

            return Self.extractAndCapImage(
                from: sourceCGImage,
                pixelRect: pixelRect,
                sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                scaleX: scaleX,
                scaleY: scaleY,
                maxLongestEdgePx: effectiveMaxEdgePx,
                cropID: cropID
            )

        case .denseTargetNativeCrop(let centerQuartzPt, let requestedMaxSquarePx):
            guard centerQuartzPt.x.isFinite, centerQuartzPt.y.isFinite else {
                return nil
            }
            let paddedBounds = sourceBoundsQuartzPt.insetBy(dx: -0.5, dy: -0.5)
            guard paddedBounds.contains(centerQuartzPt) else {
                return nil
            }

            let effectiveSideCapPx = min(Self.denseNativeMaxSquarePx, max(1, requestedMaxSquarePx))
            let boxWidthPx = min(effectiveSideCapPx, srcWidthPx)
            let boxHeightPx = min(effectiveSideCapPx, srcHeightPx)

            let centerPxX = (centerQuartzPt.x - sourceBoundsQuartzPt.minX) * scaleX
            let centerPxY = (centerQuartzPt.y - sourceBoundsQuartzPt.minY) * scaleY
            let minX = min(max(0, Int((centerPxX - CGFloat(boxWidthPx) * 0.5).rounded())), srcWidthPx - boxWidthPx)
            let minY = min(max(0, Int((centerPxY - CGFloat(boxHeightPx) * 0.5).rounded())), srcHeightPx - boxHeightPx)

            let pixelRect = PixelCropBox(x: minX, y: minY, width: boxWidthPx, height: boxHeightPx)
            // 1:1 native pixel resolution (no downscaling; already <= 640x640 px).
            return Self.extractAndCapImage(
                from: sourceCGImage,
                pixelRect: pixelRect,
                sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                scaleX: scaleX,
                scaleY: scaleY,
                maxLongestEdgePx: nil,
                cropID: cropID
            )

        case .postVerifyRetryTightCrop(let targetRectQuartzPt, let requestedMaxSquarePx):
            guard targetRectQuartzPt.origin.x.isFinite,
                  targetRectQuartzPt.origin.y.isFinite,
                  targetRectQuartzPt.size.width.isFinite,
                  targetRectQuartzPt.size.height.isFinite,
                  !targetRectQuartzPt.isNull,
                  !targetRectQuartzPt.isInfinite else {
                return nil
            }

            let normalizedTarget: CGRect
            if targetRectQuartzPt.size.width > 0, targetRectQuartzPt.size.height > 0 {
                normalizedTarget = targetRectQuartzPt
            } else {
                normalizedTarget = CGRect(
                    x: targetRectQuartzPt.origin.x - 0.5,
                    y: targetRectQuartzPt.origin.y - 0.5,
                    width: 1.0,
                    height: 1.0
                )
            }

            let inter = normalizedTarget.intersection(sourceBoundsQuartzPt)
            guard Self.isPositiveFiniteRect(inter) else {
                return nil
            }

            let effectiveSideCapPx = min(Self.retryTightCropMaxSquarePx, max(1, requestedMaxSquarePx))
            let targetWidthPx = inter.size.width * scaleX
            let targetHeightPx = inter.size.height * scaleY
            let centerPxX = (inter.midX - sourceBoundsQuartzPt.minX) * scaleX
            let centerPxY = (inter.midY - sourceBoundsQuartzPt.minY) * scaleY

            if targetWidthPx <= CGFloat(effectiveSideCapPx),
               targetHeightPx <= CGFloat(effectiveSideCapPx) {
                let boxWidthPx = min(effectiveSideCapPx, srcWidthPx)
                let boxHeightPx = min(effectiveSideCapPx, srcHeightPx)
                let minX = min(max(0, Int((centerPxX - CGFloat(boxWidthPx) * 0.5).rounded())), srcWidthPx - boxWidthPx)
                let minY = min(max(0, Int((centerPxY - CGFloat(boxHeightPx) * 0.5).rounded())), srcHeightPx - boxHeightPx)
                let pixelRect = PixelCropBox(x: minX, y: minY, width: boxWidthPx, height: boxHeightPx)

                return Self.extractAndCapImage(
                    from: sourceCGImage,
                    pixelRect: pixelRect,
                    sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                    scaleX: scaleX,
                    scaleY: scaleY,
                    maxLongestEdgePx: effectiveSideCapPx,
                    cropID: cropID
                )
            } else {
                let desiredSidePx = Int(ceil(max(targetWidthPx, targetHeightPx)))
                let boxWidthPx = min(max(1, desiredSidePx), srcWidthPx)
                let boxHeightPx = min(max(1, desiredSidePx), srcHeightPx)
                let minX = min(max(0, Int((centerPxX - CGFloat(boxWidthPx) * 0.5).rounded())), srcWidthPx - boxWidthPx)
                let minY = min(max(0, Int((centerPxY - CGFloat(boxHeightPx) * 0.5).rounded())), srcHeightPx - boxHeightPx)
                let pixelRect = PixelCropBox(x: minX, y: minY, width: boxWidthPx, height: boxHeightPx)

                return Self.extractAndCapImage(
                    from: sourceCGImage,
                    pixelRect: pixelRect,
                    sourceBoundsQuartzPt: sourceBoundsQuartzPt,
                    scaleX: scaleX,
                    scaleY: scaleY,
                    maxLongestEdgePx: effectiveSideCapPx,
                    cropID: cropID
                )
            }
        }
    }

    public static func encodePNGInMemory(_ cgImage: CGImage) -> Data? {
        let pngUTI: CFString = "public.png" as CFString
        guard cgImage.width > 0, cgImage.height > 0,
              let mutableData = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let destination = CGImageDestinationCreateWithData(mutableData, pngUTI, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    public static func decodeCGImage(fromPNGData data: Data) -> CGImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    public static func resizeCGImage(
        _ cgImage: CGImage,
        widthPx: Int,
        heightPx: Int
    ) -> CGImage? {
        guard widthPx > 0, heightPx > 0 else {
            return nil
        }
        if cgImage.width == widthPx, cgImage.height == heightPx {
            return cgImage
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: widthPx,
            height: heightPx,
            bitsPerComponent: 8,
            bytesPerRow: widthPx * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: widthPx, height: heightPx))
        return ctx.makeImage()
    }

    // MARK: - Helpers

    private struct PixelCropBox {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    private static func snappedSourcePixelRect(
        forQuartzRect rectPt: CGRect,
        in sourceBoundsPt: CGRect,
        srcWidthPx: Int,
        srcHeightPx: Int,
        scaleX: CGFloat,
        scaleY: CGFloat
    ) -> PixelCropBox? {
        let rawMinX = Int(((rectPt.minX - sourceBoundsPt.minX) * scaleX).rounded())
        let rawMinY = Int(((rectPt.minY - sourceBoundsPt.minY) * scaleY).rounded())
        let rawMaxX = Int(((rectPt.maxX - sourceBoundsPt.minX) * scaleX).rounded())
        let rawMaxY = Int(((rectPt.maxY - sourceBoundsPt.minY) * scaleY).rounded())

        let minX = min(max(0, rawMinX), srcWidthPx - 1)
        let minY = min(max(0, rawMinY), srcHeightPx - 1)
        let maxX = min(max(minX + 1, rawMaxX), srcWidthPx)
        let maxY = min(max(minY + 1, rawMaxY), srcHeightPx)

        let width = maxX - minX
        let height = maxY - minY
        guard width > 0, height > 0 else {
            return nil
        }
        return PixelCropBox(x: minX, y: minY, width: width, height: height)
    }

    private static func extractAndCapImage(
        from sourceCGImage: CGImage,
        pixelRect: PixelCropBox,
        sourceBoundsQuartzPt: CGRect,
        scaleX: CGFloat,
        scaleY: CGFloat,
        maxLongestEdgePx: Int?,
        cropID: String
    ) -> (cropTransform: CropTransform, cgImage: CGImage)? {
        let croppedCGImage: CGImage
        if pixelRect.x == 0,
           pixelRect.y == 0,
           pixelRect.width == sourceCGImage.width,
           pixelRect.height == sourceCGImage.height {
            croppedCGImage = sourceCGImage
        } else {
            let rect = CGRect(
                x: pixelRect.x,
                y: pixelRect.y,
                width: pixelRect.width,
                height: pixelRect.height
            )
            guard let subImage = sourceCGImage.cropping(to: rect) else {
                return nil
            }
            croppedCGImage = subImage
        }

        let finalImage: CGImage
        if let maxEdge = maxLongestEdgePx, maxEdge > 0 {
            let longest = max(croppedCGImage.width, croppedCGImage.height)
            if longest > maxEdge {
                let ratio = Double(maxEdge) / Double(longest)
                let targetWidth = max(1, Int((Double(croppedCGImage.width) * ratio).rounded()))
                let targetHeight = max(1, Int((Double(croppedCGImage.height) * ratio).rounded()))
                guard let resized = resizeCGImage(
                    croppedCGImage,
                    widthPx: targetWidth,
                    heightPx: targetHeight
                ) else {
                    return nil
                }
                finalImage = resized
            } else {
                finalImage = croppedCGImage
            }
        } else {
            finalImage = croppedCGImage
        }

        let alignedOriginPt = CGPoint(
            x: sourceBoundsQuartzPt.minX + CGFloat(pixelRect.x) / scaleX,
            y: sourceBoundsQuartzPt.minY + CGFloat(pixelRect.y) / scaleY
        )
        let alignedSizePt = CGSize(
            width: CGFloat(pixelRect.width) / scaleX,
            height: CGFloat(pixelRect.height) / scaleY
        )

        let transform = CropTransform(
            cropID: cropID,
            originPt: alignedOriginPt,
            sizePt: alignedSizePt,
            imageSizePx: CGSize(width: finalImage.width, height: finalImage.height)
        )
        return (transform, finalImage)
    }

    private static func isPositiveFiniteRect(_ rect: CGRect) -> Bool {
        !rect.isNull
            && !rect.isInfinite
            && rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.size.width.isFinite
            && rect.size.height.isFinite
            && rect.size.width > 0
            && rect.size.height > 0
    }
}
