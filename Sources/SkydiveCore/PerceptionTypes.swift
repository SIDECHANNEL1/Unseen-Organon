import CoreGraphics
import Foundation

public extension CGRect {
    func intersectionOverUnion(with other: CGRect) -> Double {
        guard !isNull, !isInfinite, !other.isNull, !other.isInfinite,
              origin.x.isFinite, origin.y.isFinite,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0,
              other.origin.x.isFinite, other.origin.y.isFinite,
              other.size.width.isFinite, other.size.height.isFinite,
              other.size.width > 0, other.size.height > 0 else {
            return 0.0
        }
        let inter = intersection(other)
        guard !inter.isNull, !inter.isInfinite,
              inter.size.width > 0, inter.size.height > 0 else {
            return 0.0
        }
        let interArea = Double(inter.size.width) * Double(inter.size.height)
        let selfArea = Double(size.width) * Double(size.height)
        let otherArea = Double(other.size.width) * Double(other.size.height)
        let unionArea = selfArea + otherArea - interArea
        guard unionArea.isFinite, unionArea > 0 else {
            return 0.0
        }
        return min(1.0, max(0.0, interArea / unionArea))
    }
}

public enum QuartzScreenGeometry {
    /// Height in points of the primary zero-origin display (`CGDisplayBounds(CGMainDisplayID()).height`,
    /// matching `NSScreen.screens.first`). Callers MUST use this (or `NSScreen.screens.first`), NEVER the active-key-window screen query.
    public static func mainDisplayHeightPt() -> CGFloat {
        CGDisplayBounds(CGMainDisplayID()).height
    }

    /// AppKit global screen point (origin bottom-left of primary screen, +Y up) -> global top-left Quartz (+Y down).
    public static func quartzPoint(
        fromAppKit pt: CGPoint,
        primaryScreenHeightPt: CGFloat = mainDisplayHeightPt()
    ) -> CGPoint {
        CGPoint(x: pt.x, y: primaryScreenHeightPt - pt.y)
    }

    /// Global top-left Quartz point (+Y down) -> AppKit global screen point (origin bottom-left of primary screen, +Y up).
    public static func appKitPoint(
        fromQuartz pt: CGPoint,
        primaryScreenHeightPt: CGFloat = mainDisplayHeightPt()
    ) -> CGPoint {
        CGPoint(x: pt.x, y: primaryScreenHeightPt - pt.y)
    }

    /// AppKit global window/view frame -> global top-left Quartz rect (+Y down).
    public static func quartzRect(
        fromAppKit rect: CGRect,
        primaryScreenHeightPt: CGFloat = mainDisplayHeightPt()
    ) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryScreenHeightPt - (rect.origin.y + rect.size.height),
            width: rect.size.width,
            height: rect.size.height
        )
    }

    /// Global top-left Quartz rect (+Y down) -> AppKit global window/view frame (+Y up).
    public static func appKitRect(
        fromQuartz rect: CGRect,
        primaryScreenHeightPt: CGFloat = mainDisplayHeightPt()
    ) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryScreenHeightPt - (rect.origin.y + rect.size.height),
            width: rect.size.width,
            height: rect.size.height
        )
    }
}

public struct DisplayGeometryDescriptor: Sendable, Equatable, Codable {
    public var displayID: UInt32
    public var appKitFramePt: CGRect
    public var quartzFramePt: CGRect
    public var backingScaleFactor: Double
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(
        displayID: UInt32,
        appKitFramePt: CGRect,
        quartzFramePt: CGRect,
        backingScaleFactor: Double,
        pixelWidth: Int,
        pixelHeight: Int
    ) {
        self.displayID = displayID
        self.appKitFramePt = appKitFramePt
        self.quartzFramePt = quartzFramePt
        self.backingScaleFactor = backingScaleFactor
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public struct CandidateElement: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var snapshotEpoch: UInt64
    public var pid: Int32
    public var bundleID: String?
    public var windowID: UInt32
    public var role: String
    public var subrole: String?
    public var title: String?
    public var descriptionText: String?
    public var valuePreview: String?
    public var enabled: Bool
    public var focused: Bool
    public var screenRectPt: CGRect // Global top-left Quartz points

    public init(
        id: String,
        snapshotEpoch: UInt64,
        pid: Int32,
        bundleID: String? = nil,
        windowID: UInt32,
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        descriptionText: String? = nil,
        valuePreview: String? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        screenRectPt: CGRect
    ) {
        self.id = id
        self.snapshotEpoch = snapshotEpoch
        self.pid = pid
        self.bundleID = bundleID
        self.windowID = windowID
        self.role = role
        self.subrole = subrole
        self.title = title
        self.descriptionText = descriptionText
        self.valuePreview = valuePreview
        self.enabled = enabled
        self.focused = focused
        self.screenRectPt = screenRectPt
    }

    public var centerPointPt: CGPoint {
        CGPoint(x: screenRectPt.midX, y: screenRectPt.midY)
    }
}

public extension CandidateElement {
    var isAXCandidate: Bool { id.hasPrefix("#e") }
    var isOCRCandidate: Bool { id.hasPrefix("#o") }
}

public struct CropTransform: Sendable, Equatable, Codable {
    public var cropID: String
    public var originPt: CGPoint
    public var sizePt: CGSize
    public var imageSizePx: CGSize

    public init(
        cropID: String,
        originPt: CGPoint,
        sizePt: CGSize,
        imageSizePx: CGSize
    ) {
        self.cropID = cropID
        self.originPt = originPt
        self.sizePt = sizePt
        self.imageSizePx = imageSizePx
    }

    public var boundsPt: CGRect {
        CGRect(origin: originPt, size: sizePt)
    }

    public func quartzPoint(normalizedX nx: Double, normalizedY ny: Double) -> CGPoint {
        CGPoint(
            x: originPt.x + CGFloat(nx) * sizePt.width,
            y: originPt.y + CGFloat(ny) * sizePt.height
        )
    }

    public func clampedQuartzPoint(normalizedX nx: Double, normalizedY ny: Double) -> CGPoint {
        let clampedX = min(max(nx, 0.0), 1.0)
        let clampedY = min(max(ny, 0.0), 1.0)
        return quartzPoint(normalizedX: clampedX, normalizedY: clampedY)
    }

    public func normalizedPoint(fromQuartz quartzPt: CGPoint) -> CGPoint? {
        guard sizePt.width > 0, sizePt.height > 0 else {
            return nil
        }
        return CGPoint(
            x: (quartzPt.x - originPt.x) / sizePt.width,
            y: (quartzPt.y - originPt.y) / sizePt.height
        )
    }

    public func quartzPoint(fromImagePixel imagePixelPt: CGPoint) -> CGPoint? {
        guard imageSizePx.width > 0, imageSizePx.height > 0 else {
            return nil
        }
        let nx = Double(imagePixelPt.x / imageSizePx.width)
        let ny = Double(imagePixelPt.y / imageSizePx.height)
        return quartzPoint(normalizedX: nx, normalizedY: ny)
    }

    public func imagePixelPoint(
        fromQuartz quartzPt: CGPoint,
        roundedToNearestPixel: Bool = false
    ) -> CGPoint? {
        guard sizePt.width > 0, sizePt.height > 0,
              imageSizePx.width > 0, imageSizePx.height > 0 else {
            return nil
        }
        var pxX = ((quartzPt.x - originPt.x) / sizePt.width) * imageSizePx.width
        var pxY = ((quartzPt.y - originPt.y) / sizePt.height) * imageSizePx.height
        if roundedToNearestPixel {
            pxX = pxX.rounded()
            pxY = pxY.rounded()
        }
        return CGPoint(x: pxX, y: pxY)
    }

    public func quartzRect(fromNormalizedRect normalizedRect: CGRect) -> CGRect {
        CGRect(
            x: originPt.x + normalizedRect.origin.x * sizePt.width,
            y: originPt.y + normalizedRect.origin.y * sizePt.height,
            width: normalizedRect.size.width * sizePt.width,
            height: normalizedRect.size.height * sizePt.height
        )
    }

    /// Maps a Vision bottom-left normalized bounding box (`[0, 1]x[0, 1]`, `+Y` up) inside `self`
    /// to global top-left Quartz points (`+Y` down).
    public func quartzRect(fromVisionBottomLeftNormalizedRect visionBottomLeftRect: CGRect) -> CGRect {
        let topLeftNormalized = CGRect(
            x: visionBottomLeftRect.origin.x,
            y: 1.0 - (visionBottomLeftRect.origin.y + visionBottomLeftRect.size.height),
            width: visionBottomLeftRect.size.width,
            height: visionBottomLeftRect.size.height
        )
        return quartzRect(fromNormalizedRect: topLeftNormalized)
    }
}

public struct ObservationSnapshot: Sendable, Equatable, Codable {
    public var epoch: UInt64
    public var capturedAtContinuousTicks: UInt64
    public var frontmostPID: Int32?
    public var frontmostBundleID: String?
    public var frontmostAppName: String?
    public var windowID: UInt32?
    public var windowTitle: String?
    public var isPartialSnapshot: Bool
    public var candidates: [CandidateElement]
    public var roiCrop: CropTransform?
    public var windowBoundsQuartzPt: CGRect?
    public var roiImagePNG: Data?
    public var lumaGridHash64x36: UInt64?
    public var ocrMergedIntoAXCount: Int
    public var ocrStandaloneCount: Int
    public var visionRecognitionErrorDescription: String?
    public var requiresVisualCanvasGrounding: Bool

    public init(
        epoch: UInt64,
        capturedAtContinuousTicks: UInt64,
        frontmostPID: Int32? = nil,
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil,
        windowID: UInt32? = nil,
        windowTitle: String? = nil,
        isPartialSnapshot: Bool = false,
        candidates: [CandidateElement] = [],
        roiCrop: CropTransform? = nil,
        windowBoundsQuartzPt: CGRect? = nil,
        roiImagePNG: Data? = nil,
        lumaGridHash64x36: UInt64? = nil,
        ocrMergedIntoAXCount: Int = 0,
        ocrStandaloneCount: Int = 0,
        visionRecognitionErrorDescription: String? = nil,
        requiresVisualCanvasGrounding: Bool = false
    ) {
        self.epoch = epoch
        self.capturedAtContinuousTicks = capturedAtContinuousTicks
        self.frontmostPID = frontmostPID
        self.frontmostBundleID = frontmostBundleID
        self.frontmostAppName = frontmostAppName
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.isPartialSnapshot = isPartialSnapshot
        self.candidates = candidates
        self.roiCrop = roiCrop
        self.windowBoundsQuartzPt = windowBoundsQuartzPt
        self.roiImagePNG = roiImagePNG
        self.lumaGridHash64x36 = lumaGridHash64x36
        self.ocrMergedIntoAXCount = ocrMergedIntoAXCount
        self.ocrStandaloneCount = ocrStandaloneCount
        self.visionRecognitionErrorDescription = visionRecognitionErrorDescription
        self.requiresVisualCanvasGrounding = requiresVisualCanvasGrounding
    }

    public func candidate(withID candidateID: String) -> CandidateElement? {
        candidates.first { $0.id == candidateID }
    }
}
