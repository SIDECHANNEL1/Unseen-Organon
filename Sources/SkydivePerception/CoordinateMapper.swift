import AppKit
import CoreGraphics
import Foundation
import SkydiveCore

public struct CoordinateMapper: Sendable, Equatable {
    public struct ResolvedDisplayPixelPoint: Sendable, Equatable {
        public var displayID: UInt32
        public var pixelPoint: CGPoint

        public init(displayID: UInt32, pixelPoint: CGPoint) {
            self.displayID = displayID
            self.pixelPoint = pixelPoint
        }
    }

    public struct ResolvedDisplayPixelRect: Sendable, Equatable {
        public var displayID: UInt32
        public var pixelRect: CGRect

        public init(displayID: UInt32, pixelRect: CGRect) {
            self.displayID = displayID
            self.pixelRect = pixelRect
        }
    }

    public let displays: [DisplayGeometryDescriptor]
    public let primaryScreenHeightPt: CGFloat

    public init(
        displays: [DisplayGeometryDescriptor],
        primaryScreenHeightPt: CGFloat? = nil
    ) {
        self.displays = displays
        if let explicitHeight = primaryScreenHeightPt, explicitHeight > 0 {
            self.primaryScreenHeightPt = explicitHeight
        } else if let zeroOriginDisplay = displays.first(where: {
            abs($0.quartzFramePt.origin.x) < 0.001 && abs($0.quartzFramePt.origin.y) < 0.001
        }), zeroOriginDisplay.quartzFramePt.height > 0 {
            self.primaryScreenHeightPt = zeroOriginDisplay.quartzFramePt.height
        } else if let firstDisplay = displays.first, firstDisplay.quartzFramePt.height > 0 {
            self.primaryScreenHeightPt = firstDisplay.quartzFramePt.height
        } else {
            self.primaryScreenHeightPt = QuartzScreenGeometry.mainDisplayHeightPt()
        }
    }

    // MARK: - Display Descriptor Builders & Live Host Discovery

    public static func makeDisplayDescriptor(
        displayID: UInt32,
        quartzFramePt: CGRect,
        backingScaleFactor: Double,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        primaryScreenHeightPt: CGFloat
    ) -> DisplayGeometryDescriptor {
        let resolvedScale = backingScaleFactor > 0 ? backingScaleFactor : 1.0
        let resolvedPxW = pixelWidth ?? Int((Double(quartzFramePt.width) * resolvedScale).rounded())
        let resolvedPxH = pixelHeight ?? Int((Double(quartzFramePt.height) * resolvedScale).rounded())
        let appKitFrame = QuartzScreenGeometry.appKitRect(
            fromQuartz: quartzFramePt,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
        return DisplayGeometryDescriptor(
            displayID: displayID,
            appKitFramePt: appKitFrame,
            quartzFramePt: quartzFramePt,
            backingScaleFactor: resolvedScale,
            pixelWidth: max(resolvedPxW, 0),
            pixelHeight: max(resolvedPxH, 0)
        )
    }

    public static func makeDisplayDescriptor(
        displayID: UInt32,
        appKitFramePt: CGRect,
        backingScaleFactor: Double,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        primaryScreenHeightPt: CGFloat
    ) -> DisplayGeometryDescriptor {
        let resolvedScale = backingScaleFactor > 0 ? backingScaleFactor : 1.0
        let resolvedPxW = pixelWidth ?? Int((Double(appKitFramePt.width) * resolvedScale).rounded())
        let resolvedPxH = pixelHeight ?? Int((Double(appKitFramePt.height) * resolvedScale).rounded())
        let quartzFrame = QuartzScreenGeometry.quartzRect(
            fromAppKit: appKitFramePt,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
        return DisplayGeometryDescriptor(
            displayID: displayID,
            appKitFramePt: appKitFramePt,
            quartzFramePt: quartzFrame,
            backingScaleFactor: resolvedScale,
            pixelWidth: max(resolvedPxW, 0),
            pixelHeight: max(resolvedPxH, 0)
        )
    }

    public static func liveFromCoreGraphics() -> CoordinateMapper {
        let mainID = CGMainDisplayID()
        let primaryHeight = CGDisplayBounds(mainID).height

        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return CoordinateMapper(displays: [], primaryScreenHeightPt: primaryHeight)
        }

        var activeIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &activeIDs, &displayCount) == .success else {
            return CoordinateMapper(displays: [], primaryScreenHeightPt: primaryHeight)
        }

        var descriptors: [DisplayGeometryDescriptor] = []
        descriptors.reserveCapacity(Int(displayCount))

        for index in 0..<Int(displayCount) {
            let id = activeIDs[index]
            let quartzBounds = CGDisplayBounds(id)
            let pxW: Int
            let pxH: Int
            let scale: Double

            if let mode = CGDisplayCopyDisplayMode(id) {
                pxW = mode.pixelWidth
                pxH = mode.pixelHeight
                if quartzBounds.width > 0 {
                    scale = Double(pxW) / Double(quartzBounds.width)
                } else if mode.width > 0 {
                    scale = Double(pxW) / Double(mode.width)
                } else {
                    scale = 1.0
                }
            } else {
                pxW = CGDisplayPixelsWide(id)
                pxH = CGDisplayPixelsHigh(id)
                scale = quartzBounds.width > 0 ? Double(pxW) / Double(quartzBounds.width) : 1.0
            }

            descriptors.append(
                makeDisplayDescriptor(
                    displayID: id,
                    quartzFramePt: quartzBounds,
                    backingScaleFactor: scale > 0 ? scale : 1.0,
                    pixelWidth: pxW,
                    pixelHeight: pxH,
                    primaryScreenHeightPt: primaryHeight
                )
            )
        }

        return CoordinateMapper(displays: descriptors, primaryScreenHeightPt: primaryHeight)
    }

    @MainActor
    public static func liveFromAppKitScreens(_ screens: [NSScreen] = NSScreen.screens) -> CoordinateMapper {
        let primaryHeight = screens.first?.frame.height ?? QuartzScreenGeometry.mainDisplayHeightPt()
        let screenNumberKey = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")

        var descriptors: [DisplayGeometryDescriptor] = []
        descriptors.reserveCapacity(screens.count)

        for (index, screen) in screens.enumerated() {
            let displayID = (screen.deviceDescription[screenNumberKey] as? NSNumber)?.uint32Value
                ?? UInt32(index + 1)
            let scale = Double(screen.backingScaleFactor)
            descriptors.append(
                makeDisplayDescriptor(
                    displayID: displayID,
                    appKitFramePt: screen.frame,
                    backingScaleFactor: scale > 0 ? scale : 1.0,
                    primaryScreenHeightPt: primaryHeight
                )
            )
        }

        return CoordinateMapper(displays: descriptors, primaryScreenHeightPt: primaryHeight)
    }

    // MARK: - Display Resolution

    public func display(withID displayID: UInt32) -> DisplayGeometryDescriptor? {
        displays.first { $0.displayID == displayID }
    }

    public func display(containingQuartzPoint pointPt: CGPoint) -> DisplayGeometryDescriptor? {
        if let strictMatch = displays.first(where: { $0.quartzFramePt.contains(pointPt) }) {
            return strictMatch
        }
        return displays.first { descriptor in
            let frame = descriptor.quartzFramePt
            guard frame.width > 0, frame.height > 0 else { return false }
            return pointPt.x >= frame.minX && pointPt.x <= frame.maxX
                && pointPt.y >= frame.minY && pointPt.y <= frame.maxY
        }
    }

    public func display(forQuartzRect rectPt: CGRect) -> DisplayGeometryDescriptor? {
        guard !displays.isEmpty else { return nil }

        var bestDisplay: DisplayGeometryDescriptor?
        var bestIntersectionArea: CGFloat = 0

        for candidate in displays {
            let intersection = candidate.quartzFramePt.intersection(rectPt)
            if !intersection.isNull, intersection.width > 0, intersection.height > 0 {
                let area = intersection.width * intersection.height
                if area > bestIntersectionArea {
                    bestIntersectionArea = area
                    bestDisplay = candidate
                }
            }
        }

        if let bestDisplay {
            return bestDisplay
        }

        let center = CGPoint(x: rectPt.midX, y: rectPt.midY)
        if let centerMatch = display(containingQuartzPoint: center) {
            return centerMatch
        }

        return displays.min { lhs, rhs in
            squaredDistance(from: center, to: CGPoint(x: lhs.quartzFramePt.midX, y: lhs.quartzFramePt.midY))
                < squaredDistance(from: center, to: CGPoint(x: rhs.quartzFramePt.midX, y: rhs.quartzFramePt.midY))
        }
    }

    // MARK: - AppKit <-> Global Top-Left Quartz Conversions

    public func quartzPoint(fromAppKit appKitPointPt: CGPoint) -> CGPoint {
        QuartzScreenGeometry.quartzPoint(
            fromAppKit: appKitPointPt,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    public func appKitPoint(fromQuartz quartzPointPt: CGPoint) -> CGPoint {
        QuartzScreenGeometry.appKitPoint(
            fromQuartz: quartzPointPt,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    public func quartzRect(fromAppKit appKitRectPt: CGRect) -> CGRect {
        QuartzScreenGeometry.quartzRect(
            fromAppKit: appKitRectPt,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    public func appKitRect(fromQuartz quartzRectPt: CGRect) -> CGRect {
        QuartzScreenGeometry.appKitRect(
            fromQuartz: quartzRectPt,
            primaryScreenHeightPt: primaryScreenHeightPt
        )
    }

    // MARK: - Multi-Screen Retina Pixel <-> Global Top-Left Quartz Mapping

    public func quartzPoint(fromDisplayPixel pixelPt: CGPoint, displayID: UInt32) -> CGPoint? {
        guard let targetDisplay = display(withID: displayID) else {
            return nil
        }
        return quartzPoint(fromDisplayPixel: pixelPt, on: targetDisplay)
    }

    public func quartzPoint(
        fromDisplayPixel pixelPt: CGPoint,
        on display: DisplayGeometryDescriptor
    ) -> CGPoint {
        let (scaleX, scaleY) = Self.effectiveScales(for: display)
        return CGPoint(
            x: display.quartzFramePt.origin.x + pixelPt.x / scaleX,
            y: display.quartzFramePt.origin.y + pixelPt.y / scaleY
        )
    }

    public func displayPixelPoint(
        fromQuartz quartzPt: CGPoint,
        displayID: UInt32? = nil,
        roundedToNearestPixel: Bool = false
    ) -> ResolvedDisplayPixelPoint? {
        let resolvedDisplay: DisplayGeometryDescriptor?
        if let displayID {
            resolvedDisplay = display(withID: displayID)
        } else {
            resolvedDisplay = display(containingQuartzPoint: quartzPt)
        }
        guard let targetDisplay = resolvedDisplay else {
            return nil
        }

        let (scaleX, scaleY) = Self.effectiveScales(for: targetDisplay)
        var pxX = (quartzPt.x - targetDisplay.quartzFramePt.origin.x) * scaleX
        var pxY = (quartzPt.y - targetDisplay.quartzFramePt.origin.y) * scaleY
        if roundedToNearestPixel {
            pxX = pxX.rounded()
            pxY = pxY.rounded()
        }

        return ResolvedDisplayPixelPoint(
            displayID: targetDisplay.displayID,
            pixelPoint: CGPoint(x: pxX, y: pxY)
        )
    }

    public func quartzRect(fromDisplayPixelRect pixelRect: CGRect, displayID: UInt32) -> CGRect? {
        guard let targetDisplay = display(withID: displayID) else {
            return nil
        }
        return quartzRect(fromDisplayPixelRect: pixelRect, on: targetDisplay)
    }

    public func quartzRect(
        fromDisplayPixelRect pixelRect: CGRect,
        on display: DisplayGeometryDescriptor
    ) -> CGRect {
        let (scaleX, scaleY) = Self.effectiveScales(for: display)
        return CGRect(
            x: display.quartzFramePt.origin.x + pixelRect.origin.x / scaleX,
            y: display.quartzFramePt.origin.y + pixelRect.origin.y / scaleY,
            width: pixelRect.size.width / scaleX,
            height: pixelRect.size.height / scaleY
        )
    }

    public func displayPixelRect(
        fromQuartzRect quartzRectPt: CGRect,
        displayID: UInt32? = nil,
        roundedToNearestPixel: Bool = false
    ) -> ResolvedDisplayPixelRect? {
        let resolvedDisplay: DisplayGeometryDescriptor?
        if let displayID {
            resolvedDisplay = display(withID: displayID)
        } else {
            resolvedDisplay = display(forQuartzRect: quartzRectPt)
        }
        guard let targetDisplay = resolvedDisplay else {
            return nil
        }

        let (scaleX, scaleY) = Self.effectiveScales(for: targetDisplay)
        let rawMinX = (quartzRectPt.minX - targetDisplay.quartzFramePt.origin.x) * scaleX
        let rawMinY = (quartzRectPt.minY - targetDisplay.quartzFramePt.origin.y) * scaleY
        let rawMaxX = (quartzRectPt.maxX - targetDisplay.quartzFramePt.origin.x) * scaleX
        let rawMaxY = (quartzRectPt.maxY - targetDisplay.quartzFramePt.origin.y) * scaleY

        let pixelRect: CGRect
        if roundedToNearestPixel {
            let minX = rawMinX.rounded()
            let minY = rawMinY.rounded()
            let maxX = rawMaxX.rounded()
            let maxY = rawMaxY.rounded()
            pixelRect = CGRect(
                x: minX,
                y: minY,
                width: max(0, maxX - minX),
                height: max(0, maxY - minY)
            )
        } else {
            pixelRect = CGRect(
                x: rawMinX,
                y: rawMinY,
                width: max(0, rawMaxX - rawMinX),
                height: max(0, rawMaxY - rawMinY)
            )
        }

        return ResolvedDisplayPixelRect(
            displayID: targetDisplay.displayID,
            pixelRect: pixelRect
        )
    }

    // MARK: - CropTransform Construction & ROI Coordinate Math

    public func makeCropTransform(
        cropID: String,
        requestedQuartzRectPt: CGRect,
        displayID: UInt32? = nil,
        clampToDisplayBounds: Bool = true,
        maxLongestEdgePx: Int? = nil
    ) -> CropTransform? {
        guard requestedQuartzRectPt.width > 0, requestedQuartzRectPt.height > 0 else {
            return nil
        }

        let resolvedDisplay: DisplayGeometryDescriptor?
        if let displayID {
            resolvedDisplay = display(withID: displayID)
        } else {
            resolvedDisplay = display(forQuartzRect: requestedQuartzRectPt)
        }
        guard let targetDisplay = resolvedDisplay else {
            return nil
        }

        let effectiveQuartzRect: CGRect
        if clampToDisplayBounds {
            let clamped = requestedQuartzRectPt.intersection(targetDisplay.quartzFramePt)
            guard !clamped.isNull, clamped.width > 0, clamped.height > 0 else {
                return nil
            }
            effectiveQuartzRect = clamped
        } else {
            effectiveQuartzRect = requestedQuartzRectPt
        }

        guard let snappedPixelCrop = displayPixelRect(
            fromQuartzRect: effectiveQuartzRect,
            displayID: targetDisplay.displayID,
            roundedToNearestPixel: true
        )?.pixelRect,
        snappedPixelCrop.width > 0,
        snappedPixelCrop.height > 0 else {
            return nil
        }

        let alignedQuartzBounds = quartzRect(
            fromDisplayPixelRect: snappedPixelCrop,
            on: targetDisplay
        )

        var outputWidthPx = snappedPixelCrop.width
        var outputHeightPx = snappedPixelCrop.height
        if let maxEdge = maxLongestEdgePx, maxEdge > 0 {
            let longestEdge = max(outputWidthPx, outputHeightPx)
            if longestEdge > CGFloat(maxEdge) {
                let ratio = CGFloat(maxEdge) / longestEdge
                outputWidthPx = max(1, (outputWidthPx * ratio).rounded())
                outputHeightPx = max(1, (outputHeightPx * ratio).rounded())
            }
        }

        return CropTransform(
            cropID: cropID,
            originPt: alignedQuartzBounds.origin,
            sizePt: alignedQuartzBounds.size,
            imageSizePx: CGSize(width: outputWidthPx, height: outputHeightPx)
        )
    }

    public static func quartzPoint(
        fromNormalizedX nx: Double,
        normalizedY ny: Double,
        in crop: CropTransform,
        clampNormalized: Bool = false
    ) -> CGPoint {
        let resolvedNX = clampNormalized ? min(max(nx, 0.0), 1.0) : nx
        let resolvedNY = clampNormalized ? min(max(ny, 0.0), 1.0) : ny
        return crop.quartzPoint(normalizedX: resolvedNX, normalizedY: resolvedNY)
    }

    public static func normalizedPoint(
        fromQuartz quartzPt: CGPoint,
        in crop: CropTransform
    ) -> CGPoint? {
        guard crop.sizePt.width > 0, crop.sizePt.height > 0 else {
            return nil
        }
        return CGPoint(
            x: (quartzPt.x - crop.originPt.x) / crop.sizePt.width,
            y: (quartzPt.y - crop.originPt.y) / crop.sizePt.height
        )
    }

    public static func quartzPoint(
        fromCropImagePixel imagePixelPt: CGPoint,
        in crop: CropTransform
    ) -> CGPoint? {
        guard crop.imageSizePx.width > 0, crop.imageSizePx.height > 0 else {
            return nil
        }
        let nx = Double(imagePixelPt.x / crop.imageSizePx.width)
        let ny = Double(imagePixelPt.y / crop.imageSizePx.height)
        return crop.quartzPoint(normalizedX: nx, normalizedY: ny)
    }

    public static func cropImagePixelPoint(
        fromQuartz quartzPt: CGPoint,
        in crop: CropTransform,
        roundedToNearestPixel: Bool = false
    ) -> CGPoint? {
        guard crop.sizePt.width > 0, crop.sizePt.height > 0,
              crop.imageSizePx.width > 0, crop.imageSizePx.height > 0 else {
            return nil
        }
        var pxX = ((quartzPt.x - crop.originPt.x) / crop.sizePt.width) * crop.imageSizePx.width
        var pxY = ((quartzPt.y - crop.originPt.y) / crop.sizePt.height) * crop.imageSizePx.height
        if roundedToNearestPixel {
            pxX = pxX.rounded()
            pxY = pxY.rounded()
        }
        return CGPoint(x: pxX, y: pxY)
    }

    public static func quartzRect(
        fromNormalizedRect normalizedRect: CGRect,
        in crop: CropTransform
    ) -> CGRect {
        CGRect(
            x: crop.originPt.x + normalizedRect.origin.x * crop.sizePt.width,
            y: crop.originPt.y + normalizedRect.origin.y * crop.sizePt.height,
            width: normalizedRect.size.width * crop.sizePt.width,
            height: normalizedRect.size.height * crop.sizePt.height
        )
    }

    /// Maps a Vision bottom-left normalized bounding box (+Y up) inside `crop` to global top-left Quartz points (+Y down).
    public static func quartzRect(
        fromVisionNormalizedRect visionBottomLeftRect: CGRect,
        in crop: CropTransform
    ) -> CGRect {
        let topLeftNormalized = CGRect(
            x: visionBottomLeftRect.origin.x,
            y: 1.0 - (visionBottomLeftRect.origin.y + visionBottomLeftRect.size.height),
            width: visionBottomLeftRect.size.width,
            height: visionBottomLeftRect.size.height
        )
        return quartzRect(fromNormalizedRect: topLeftNormalized, in: crop)
    }

    // MARK: - Helpers

    private static func effectiveScales(for display: DisplayGeometryDescriptor) -> (x: CGFloat, y: CGFloat) {
        let fallbackScale = CGFloat(display.backingScaleFactor > 0 ? display.backingScaleFactor : 1.0)
        let scaleX: CGFloat
        if display.quartzFramePt.width > 0, display.pixelWidth > 0 {
            scaleX = CGFloat(display.pixelWidth) / display.quartzFramePt.width
        } else {
            scaleX = fallbackScale
        }

        let scaleY: CGFloat
        if display.quartzFramePt.height > 0, display.pixelHeight > 0 {
            scaleY = CGFloat(display.pixelHeight) / display.quartzFramePt.height
        } else {
            scaleY = fallbackScale
        }

        return (max(scaleX, 0.0001), max(scaleY, 0.0001))
    }

    private func squaredDistance(from lhs: CGPoint, to rhs: CGPoint) -> CGFloat {
        let dx = lhs.x - rhs.x
        let dy = lhs.y - rhs.y
        return dx * dx + dy * dy
    }
}
