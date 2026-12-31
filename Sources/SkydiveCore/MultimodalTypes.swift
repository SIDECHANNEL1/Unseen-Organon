import CoreGraphics
import Foundation
import os

// MARK: - Screen Capture & Luma Dirty-Grid Types

public enum CaptureStreamSamplingMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case inactiveZeroFPS // .idle, .muted, .stopped, and M2 resource-hygiene .paused(_)
    case activeTwoFPS    // .listening, .thinking, .acting (2 fps, queueDepth = 3)

    public static func resolve(for state: SessionState) -> CaptureStreamSamplingMode {
        switch state {
        case .listening, .thinking, .acting:
            return .activeTwoFPS
        case .idle, .muted, .awaitingApproval, .paused, .stopped:
            return .inactiveZeroFPS
        }
    }
}

public struct CapturedFrameMetadata: Sendable, Equatable, Codable {
    public var frameSequence: UInt64
    public var displayID: UInt32
    public var windowID: UInt32?
    public var capturedAtContinuousTicks: UInt64
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var backingScaleFactor: Double
    public var contentRectQuartzPt: CGRect
    public var excludedWindowIDs: Set<UInt32>

    public init(
        frameSequence: UInt64,
        displayID: UInt32,
        windowID: UInt32? = nil,
        capturedAtContinuousTicks: UInt64,
        pixelWidth: Int,
        pixelHeight: Int,
        backingScaleFactor: Double,
        contentRectQuartzPt: CGRect,
        excludedWindowIDs: Set<UInt32> = []
    ) {
        self.frameSequence = frameSequence
        self.displayID = displayID
        self.windowID = windowID
        self.capturedAtContinuousTicks = capturedAtContinuousTicks
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.backingScaleFactor = backingScaleFactor
        self.contentRectQuartzPt = contentRectQuartzPt
        self.excludedWindowIDs = excludedWindowIDs
    }
}

public struct FrameDiffResult: Sendable, Equatable, Codable {
    public var changedCellCount: Int
    public var changedFraction: Double
    public var roiChangedCellCount: Int
    public var roiChangedFraction: Double
    public var dirtyBoundingRectQuartzPt: CGRect?
    public var hasMeaningfulDelta: Bool

    public init(
        changedCellCount: Int,
        changedFraction: Double,
        roiChangedCellCount: Int,
        roiChangedFraction: Double,
        dirtyBoundingRectQuartzPt: CGRect?,
        hasMeaningfulDelta: Bool
    ) {
        self.changedCellCount = changedCellCount
        self.changedFraction = changedFraction
        self.roiChangedCellCount = roiChangedCellCount
        self.roiChangedFraction = roiChangedFraction
        self.dirtyBoundingRectQuartzPt = dirtyBoundingRectQuartzPt
        self.hasMeaningfulDelta = hasMeaningfulDelta
    }

    public static let zero = FrameDiffResult(
        changedCellCount: 0,
        changedFraction: 0.0,
        roiChangedCellCount: 0,
        roiChangedFraction: 0.0,
        dirtyBoundingRectQuartzPt: nil,
        hasMeaningfulDelta: false
    )
}

public struct LumaGrid64x36: Sendable, Equatable, Codable {
    public static let columns = 64
    public static let rows = 36
    public static let cellCount = 2_304
    public static let defaultPerCellDeltaThreshold: UInt8 = 12
    public static let defaultGlobalChangedFractionThreshold: Double = 0.005

    private static let fnv1aOffsetBasis64: UInt64 = 0xcbf2_9ce4_8422_2325
    private static let fnv1aPrime64: UInt64 = 0x0000_0100_0000_01b3

    public var cellMeans: [UInt8]           // Exact count == 2,304 (row-major top-left Quartz order)
    public var quantizedHash: UInt64        // 64-bit FNV-1a over 4-bit quantized buckets (cell >> 4)
    public var sourceBoundsQuartzPt: CGRect
    public var computedAtContinuousTicks: UInt64

    public init(
        cellMeans: [UInt8],
        quantizedHash: UInt64? = nil,
        sourceBoundsQuartzPt: CGRect,
        computedAtContinuousTicks: UInt64 = MonotonicTime.nowTicks()
    ) {
        let normalizedCells: [UInt8]
        if cellMeans.count == Self.cellCount {
            normalizedCells = cellMeans
        } else if cellMeans.count > Self.cellCount {
            normalizedCells = Array(cellMeans.prefix(Self.cellCount))
        } else {
            normalizedCells = cellMeans + [UInt8](repeating: 0, count: Self.cellCount - cellMeans.count)
        }
        self.cellMeans = normalizedCells
        self.quantizedHash = quantizedHash ?? Self.computeQuantizedFNV1aHash(cellMeans: normalizedCells)
        self.sourceBoundsQuartzPt = sourceBoundsQuartzPt
        self.computedAtContinuousTicks = computedAtContinuousTicks
    }

    public static func computeQuantizedFNV1aHash(cellMeans: [UInt8]) -> UInt64 {
        var hash = fnv1aOffsetBasis64
        for index in 0..<cellCount {
            let value: UInt8 = index < cellMeans.count ? cellMeans[index] : 0
            hash ^= UInt64(value >> 4)
            hash &*= fnv1aPrime64
        }
        return hash
    }

    public func cellRectQuartzPt(column: Int, row: Int) -> CGRect {
        guard Self.isPositiveFiniteRect(sourceBoundsQuartzPt),
              column >= 0, column < Self.columns,
              row >= 0, row < Self.rows else {
            return .zero
        }
        let cellWidth = sourceBoundsQuartzPt.size.width / CGFloat(Self.columns)
        let cellHeight = sourceBoundsQuartzPt.size.height / CGFloat(Self.rows)
        return CGRect(
            x: sourceBoundsQuartzPt.origin.x + CGFloat(column) * cellWidth,
            y: sourceBoundsQuartzPt.origin.y + CGFloat(row) * cellHeight,
            width: cellWidth,
            height: cellHeight
        )
    }

    /// Shared pure grid & target-ROI delta computation called by BOTH FrameDiffTracker (SkydivePerception)
    /// and PostActionVerifier (SkydiveMotor) without cross-module coupling.
    public static func diff(
        from previous: LumaGrid64x36,
        to current: LumaGrid64x36,
        roiQuartzPt: CGRect? = nil,
        perCellDeltaThreshold: UInt8 = LumaGrid64x36.defaultPerCellDeltaThreshold,
        globalChangedFractionThreshold: Double = LumaGrid64x36.defaultGlobalChangedFractionThreshold
    ) -> FrameDiffResult {
        let effectiveCellThreshold = max(UInt8(1), perCellDeltaThreshold)
        let effectiveFractionThreshold = max(0.0, globalChangedFractionThreshold)

        let currBounds = current.sourceBoundsQuartzPt
        let prevBounds = previous.sourceBoundsQuartzPt
        let hasValidCurrBounds = isPositiveFiniteRect(currBounds)
        let hasValidPrevBounds = isPositiveFiniteRect(prevBounds)
        let sameSourceBounds = !hasValidCurrBounds
            || !hasValidPrevBounds
            || (abs(currBounds.origin.x - prevBounds.origin.x) <= 1e-3
                && abs(currBounds.origin.y - prevBounds.origin.y) <= 1e-3
                && abs(currBounds.size.width - prevBounds.size.width) <= 1e-3
                && abs(currBounds.size.height - prevBounds.size.height) <= 1e-3)

        let validROI: CGRect?
        if let roi = roiQuartzPt, isPositiveFiniteRect(roi) {
            validROI = roi
        } else {
            validROI = nil
        }

        let cellWidth: CGFloat = hasValidCurrBounds ? (currBounds.size.width / CGFloat(columns)) : 0
        let cellHeight: CGFloat = hasValidCurrBounds ? (currBounds.size.height / CGFloat(rows)) : 0

        var changedCellCount = 0
        var roiCellCount = 0
        var roiChangedCellCount = 0
        var minChangedCol = columns
        var maxChangedCol = -1
        var minChangedRow = rows
        var maxChangedRow = -1

        for row in 0..<rows {
            for col in 0..<columns {
                let index = row * columns + col
                let currVal: UInt8 = index < current.cellMeans.count ? current.cellMeans[index] : 0

                let isCellChanged: Bool
                if sameSourceBounds {
                    let prevVal: UInt8 = index < previous.cellMeans.count ? previous.cellMeans[index] : 0
                    let absDelta = currVal >= prevVal ? (currVal - prevVal) : (prevVal - currVal)
                    isCellChanged = absDelta >= effectiveCellThreshold
                } else {
                    let centerX = currBounds.origin.x + (CGFloat(col) + 0.5) * cellWidth
                    let centerY = currBounds.origin.y + (CGFloat(row) + 0.5) * cellHeight
                    if centerX >= prevBounds.minX, centerX < prevBounds.maxX,
                       centerY >= prevBounds.minY, centerY < prevBounds.maxY {
                        let normX = (centerX - prevBounds.minX) / prevBounds.size.width
                        let normY = (centerY - prevBounds.minY) / prevBounds.size.height
                        let prevCol = min(columns - 1, max(0, Int(normX * CGFloat(columns))))
                        let prevRow = min(rows - 1, max(0, Int(normY * CGFloat(rows))))
                        let prevIndex = prevRow * columns + prevCol
                        let prevVal: UInt8 = prevIndex < previous.cellMeans.count ? previous.cellMeans[prevIndex] : 0
                        let absDelta = currVal >= prevVal ? (currVal - prevVal) : (prevVal - currVal)
                        isCellChanged = absDelta >= effectiveCellThreshold
                    } else {
                        isCellChanged = true
                    }
                }

                if isCellChanged {
                    changedCellCount += 1
                    if col < minChangedCol { minChangedCol = col }
                    if col > maxChangedCol { maxChangedCol = col }
                    if row < minChangedRow { minChangedRow = row }
                    if row > maxChangedRow { maxChangedRow = row }
                }

                if let roi = validROI, hasValidCurrBounds {
                    let cellRect = CGRect(
                        x: currBounds.origin.x + CGFloat(col) * cellWidth,
                        y: currBounds.origin.y + CGFloat(row) * cellHeight,
                        width: cellWidth,
                        height: cellHeight
                    )
                    let inter = cellRect.intersection(roi)
                    if !inter.isNull, inter.size.width > 1e-6, inter.size.height > 1e-6 {
                        roiCellCount += 1
                        if isCellChanged {
                            roiChangedCellCount += 1
                        }
                    }
                }
            }
        }

        let changedFraction = Double(changedCellCount) / Double(cellCount)

        let dirtyBoundingRect: CGRect?
        if changedCellCount > 0, hasValidCurrBounds, maxChangedCol >= minChangedCol, maxChangedRow >= minChangedRow {
            dirtyBoundingRect = CGRect(
                x: currBounds.origin.x + CGFloat(minChangedCol) * cellWidth,
                y: currBounds.origin.y + CGFloat(minChangedRow) * cellHeight,
                width: CGFloat(maxChangedCol - minChangedCol + 1) * cellWidth,
                height: CGFloat(maxChangedRow - minChangedRow + 1) * cellHeight
            )
        } else {
            dirtyBoundingRect = nil
        }

        let roiChangedFraction: Double
        let hasMeaningfulDelta: Bool
        if roiQuartzPt != nil {
            roiChangedFraction = roiCellCount > 0
                ? (Double(roiChangedCellCount) / Double(roiCellCount))
                : 0.0
            hasMeaningfulDelta = roiChangedCellCount > 0 && roiChangedFraction >= effectiveFractionThreshold
        } else {
            roiChangedFraction = 0.0
            hasMeaningfulDelta = changedCellCount > 0 && changedFraction >= effectiveFractionThreshold
        }

        return FrameDiffResult(
            changedCellCount: changedCellCount,
            changedFraction: changedFraction,
            roiChangedCellCount: roiChangedCellCount,
            roiChangedFraction: roiChangedFraction,
            dirtyBoundingRectQuartzPt: dirtyBoundingRect,
            hasMeaningfulDelta: hasMeaningfulDelta
        )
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

// MARK: - Vision OCR & Selective ROI Cropping Types

public enum VisionTriggerReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case sparseOrPartialAX
    case utteranceTermAbsentFromAX
    case explicitRegionInspection
}

public struct QuantizedQuartzRect: Sendable, Equatable, Hashable, Codable {
    public var xPt: Int
    public var yPt: Int
    public var widthPt: Int
    public var heightPt: Int

    public init(xPt: Int, yPt: Int, widthPt: Int, heightPt: Int) {
        self.xPt = xPt
        self.yPt = yPt
        self.widthPt = max(0, widthPt)
        self.heightPt = max(0, heightPt)
    }

    public init(_ rect: CGRect) {
        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            self.xPt = 0
            self.yPt = 0
            self.widthPt = 0
            self.heightPt = 0
            return
        }
        self.xPt = Self.clampedRoundedInt(rect.origin.x)
        self.yPt = Self.clampedRoundedInt(rect.origin.y)
        self.widthPt = max(0, Self.clampedRoundedInt(rect.size.width))
        self.heightPt = max(0, Self.clampedRoundedInt(rect.size.height))
    }

    public var cgRect: CGRect {
        CGRect(x: xPt, y: yPt, width: widthPt, height: heightPt)
    }

    private static func clampedRoundedInt(_ value: CGFloat) -> Int {
        let rounded = Double(value).rounded()
        if rounded >= Double(Int.max) {
            return Int.max
        }
        if rounded <= Double(Int.min) {
            return Int.min
        }
        return Int(rounded)
    }
}

public struct OCRCacheKey: Sendable, Equatable, Hashable, Codable {
    public var windowID: UInt32
    public var windowBounds: QuantizedQuartzRect
    public var quantized64x36LumaHash: UInt64

    public init(
        windowID: UInt32,
        windowBounds: QuantizedQuartzRect,
        quantized64x36LumaHash: UInt64
    ) {
        self.windowID = windowID
        self.windowBounds = windowBounds
        self.quantized64x36LumaHash = quantized64x36LumaHash
    }

    public init(
        windowID: UInt32,
        windowBoundsQuartzPt: CGRect,
        quantized64x36LumaHash: UInt64
    ) {
        self.windowID = windowID
        self.windowBounds = QuantizedQuartzRect(windowBoundsQuartzPt)
        self.quantized64x36LumaHash = quantized64x36LumaHash
    }
}

public struct RecognizedTextBox: Sendable, Equatable, Codable {
    public var text: String
    public var confidence: Float
    public var visionBottomLeftNormalizedRect: CGRect // Vision [0,1]x[0,1], origin bottom-left (+Y up)

    public init(
        text: String,
        confidence: Float,
        visionBottomLeftNormalizedRect: CGRect
    ) {
        self.text = text
        self.confidence = confidence
        self.visionBottomLeftNormalizedRect = visionBottomLeftNormalizedRect
    }
}

public struct VisionSupplementResult: Sendable, Equatable, Codable {
    public var triggerReasons: Set<VisionTriggerReason>
    public var cacheHit: Bool
    public var mergedCandidates: [CandidateElement] // Existing #eN (enriched where IoU>=0.5) + new #o1..#oM
    public var mergedIntoAXCount: Int
    public var standaloneOCRCount: Int
    public var recognitionErrorDescription: String?
    public var latencyNanoseconds: UInt64

    public init(
        triggerReasons: Set<VisionTriggerReason>,
        cacheHit: Bool = false,
        mergedCandidates: [CandidateElement],
        mergedIntoAXCount: Int = 0,
        standaloneOCRCount: Int = 0,
        recognitionErrorDescription: String? = nil,
        latencyNanoseconds: UInt64 = 0
    ) {
        self.triggerReasons = triggerReasons
        self.cacheHit = cacheHit
        self.mergedCandidates = mergedCandidates
        self.mergedIntoAXCount = mergedIntoAXCount
        self.standaloneOCRCount = standaloneOCRCount
        self.recognitionErrorDescription = recognitionErrorDescription
        self.latencyNanoseconds = latencyNanoseconds
    }
}

public enum ROICropScope: Sendable, Equatable, Codable {
    case omitted
    case focusedWindowOrDirtyROI(maxLongestEdgePx: Int)                        // <= 1,024 px
    case denseTargetNativeCrop(centerQuartzPt: CGPoint, maxSquarePx: Int)      // <= 640x640 px 1:1
    case postVerifyRetryTightCrop(targetRectQuartzPt: CGRect, maxSquarePx: Int) // 512x512 px
}

public struct MultimodalCaptureRequest: Sendable, Equatable, Codable {
    public var epoch: UInt64
    public var userUtterance: String
    public var backendAcceptsStillImages: Bool
    public var retryTargetRectQuartzPt: CGRect?
    public var forceRegionInspection: Bool

    public init(
        epoch: UInt64,
        userUtterance: String,
        backendAcceptsStillImages: Bool,
        retryTargetRectQuartzPt: CGRect? = nil,
        forceRegionInspection: Bool = false
    ) {
        self.epoch = epoch
        self.userUtterance = userUtterance
        self.backendAcceptsStillImages = backendAcceptsStillImages
        self.retryTargetRectQuartzPt = retryTargetRectQuartzPt
        self.forceRegionInspection = forceRegionInspection
    }
}

// MARK: - Overlay Annotation Resolution Types

public struct ResolvedAnnotationItem: Sendable, Equatable, Codable, Identifiable {
    public static let dismissBadgeSizePt = CGSize(width: 24, height: 24)

    public var id: String
    public var badgeNumber: Int
    public var spec: AnnotationSpec
    public var displayID: UInt32
    public var anchorRectQuartzPt: CGRect
    public var highlightRectQuartzPt: CGRect       // Clamped padding guaranteeing IoU(highlight, anchor) >= 0.65
    public var visualEnvelopeQuartzPt: CGRect      // Full union of ring/arrow/box/callout/swatch on screen
    public var dismissRectQuartzPt: CGRect         // Exact 24x24 pt top-left X child-panel frame (pairwise disjoint)
    public var arrowTailQuartzPt: CGPoint?
    public var arrowTipQuartzPt: CGPoint?
    public var arrowWingAQuartzPt: CGPoint?
    public var arrowWingBQuartzPt: CGPoint?
    public var calloutCardRectQuartzPt: CGRect?
    public var swatchCardRectQuartzPt: CGRect?
    public var resolvedForegroundHex: String
    public var resolvedBackgroundHex: String?
    public var contrastRatioText: String?          // e.g. "10.3:1" when both colorHex & backgroundHex present

    public init(
        id: String,
        badgeNumber: Int,
        spec: AnnotationSpec,
        displayID: UInt32,
        anchorRectQuartzPt: CGRect,
        highlightRectQuartzPt: CGRect,
        visualEnvelopeQuartzPt: CGRect,
        dismissRectQuartzPt: CGRect,
        arrowTailQuartzPt: CGPoint? = nil,
        arrowTipQuartzPt: CGPoint? = nil,
        arrowWingAQuartzPt: CGPoint? = nil,
        arrowWingBQuartzPt: CGPoint? = nil,
        calloutCardRectQuartzPt: CGRect? = nil,
        swatchCardRectQuartzPt: CGRect? = nil,
        resolvedForegroundHex: String,
        resolvedBackgroundHex: String? = nil,
        contrastRatioText: String? = nil
    ) {
        self.id = id
        self.badgeNumber = badgeNumber
        self.spec = spec
        self.displayID = displayID
        self.anchorRectQuartzPt = anchorRectQuartzPt
        self.highlightRectQuartzPt = highlightRectQuartzPt
        self.visualEnvelopeQuartzPt = visualEnvelopeQuartzPt
        self.dismissRectQuartzPt = dismissRectQuartzPt
        self.arrowTailQuartzPt = arrowTailQuartzPt
        self.arrowTipQuartzPt = arrowTipQuartzPt
        self.arrowWingAQuartzPt = arrowWingAQuartzPt
        self.arrowWingBQuartzPt = arrowWingBQuartzPt
        self.calloutCardRectQuartzPt = calloutCardRectQuartzPt
        self.swatchCardRectQuartzPt = swatchCardRectQuartzPt
        self.resolvedForegroundHex = resolvedForegroundHex
        self.resolvedBackgroundHex = resolvedBackgroundHex
        self.contrastRatioText = contrastRatioText
    }
}

// MARK: - Post-Action Verification & Self-Exclusion Registry Types

public struct AXSnapshotDigest: Sendable, Equatable, Codable {
    public var frontmostPID: Int32?
    public var windowID: UInt32?
    public var windowTitle: String?
    public var focusedCandidateSignature: String?
    public var candidateCount: Int
    public var structuralHash64: UInt64

    public init(
        frontmostPID: Int32? = nil,
        windowID: UInt32? = nil,
        windowTitle: String? = nil,
        focusedCandidateSignature: String? = nil,
        candidateCount: Int = 0,
        structuralHash64: UInt64 = 0
    ) {
        self.frontmostPID = frontmostPID
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.focusedCandidateSignature = focusedCandidateSignature
        self.candidateCount = candidateCount
        self.structuralHash64 = structuralHash64
    }

    public static func compute(from snapshot: ObservationSnapshot) -> AXSnapshotDigest {
        var hasher = DeterministicFNV1a64()
        hasher.mixOptionalInt32(snapshot.frontmostPID)
        hasher.mixOptionalString(snapshot.frontmostBundleID)
        hasher.mixOptionalString(snapshot.frontmostAppName)
        hasher.mixOptionalUInt32(snapshot.windowID)
        hasher.mixOptionalString(snapshot.windowTitle)
        if let windowBounds = snapshot.windowBoundsQuartzPt {
            hasher.mixByte(1)
            hasher.mixQuantizedRect(QuantizedQuartzRect(windowBounds))
        } else {
            hasher.mixByte(0)
        }
        hasher.mixBool(snapshot.isPartialSnapshot)
        hasher.mixInt(snapshot.candidates.count)

        var focusedParts: [String] = []

        for candidate in snapshot.candidates {
            let quantizedRect = QuantizedQuartzRect(candidate.screenRectPt)
            hasher.mixString(candidate.id)
            hasher.mixInt32(candidate.pid)
            hasher.mixOptionalString(candidate.bundleID)
            hasher.mixUInt32(candidate.windowID)
            hasher.mixString(candidate.role)
            hasher.mixOptionalString(candidate.subrole)
            hasher.mixOptionalString(candidate.title)
            hasher.mixOptionalString(candidate.descriptionText)
            hasher.mixOptionalString(candidate.valuePreview)
            hasher.mixBool(candidate.enabled)
            hasher.mixBool(candidate.focused)
            hasher.mixQuantizedRect(quantizedRect)

            if candidate.focused {
                let sig = [
                    candidate.id,
                    candidate.role,
                    candidate.subrole ?? "",
                    candidate.title ?? "",
                    candidate.descriptionText ?? "",
                    candidate.valuePreview ?? "",
                    candidate.enabled ? "1" : "0",
                    "\(quantizedRect.xPt),\(quantizedRect.yPt),\(quantizedRect.widthPt),\(quantizedRect.heightPt)"
                ].joined(separator: "|")
                focusedParts.append(sig)
            }
        }

        let focusedSignature = focusedParts.isEmpty ? nil : focusedParts.joined(separator: "||")

        return AXSnapshotDigest(
            frontmostPID: snapshot.frontmostPID,
            windowID: snapshot.windowID,
            windowTitle: snapshot.windowTitle,
            focusedCandidateSignature: focusedSignature,
            candidateCount: snapshot.candidates.count,
            structuralHash64: hasher.value
        )
    }
}

private struct DeterministicFNV1a64 {
    private static let offsetBasis: UInt64 = 0xcbf2_9ce4_8422_2325
    private static let prime: UInt64 = 0x0000_0100_0000_01b3

    private(set) var value: UInt64 = Self.offsetBasis

    mutating func mixByte(_ byte: UInt8) {
        value ^= UInt64(byte)
        value &*= Self.prime
    }

    mutating func mixBool(_ flag: Bool) {
        mixByte(flag ? 1 : 0)
    }

    mutating func mixUInt32(_ number: UInt32) {
        mixByte(UInt8(truncatingIfNeeded: number))
        mixByte(UInt8(truncatingIfNeeded: number >> 8))
        mixByte(UInt8(truncatingIfNeeded: number >> 16))
        mixByte(UInt8(truncatingIfNeeded: number >> 24))
    }

    mutating func mixInt32(_ number: Int32) {
        mixUInt32(UInt32(bitPattern: number))
    }

    mutating func mixInt(_ number: Int) {
        let bits = UInt64(bitPattern: Int64(number))
        mixByte(UInt8(truncatingIfNeeded: bits))
        mixByte(UInt8(truncatingIfNeeded: bits >> 8))
        mixByte(UInt8(truncatingIfNeeded: bits >> 16))
        mixByte(UInt8(truncatingIfNeeded: bits >> 24))
        mixByte(UInt8(truncatingIfNeeded: bits >> 32))
        mixByte(UInt8(truncatingIfNeeded: bits >> 40))
        mixByte(UInt8(truncatingIfNeeded: bits >> 48))
        mixByte(UInt8(truncatingIfNeeded: bits >> 56))
    }

    mutating func mixOptionalUInt32(_ number: UInt32?) {
        if let number {
            mixByte(1)
            mixUInt32(number)
        } else {
            mixByte(0)
        }
    }

    mutating func mixOptionalInt32(_ number: Int32?) {
        if let number {
            mixByte(1)
            mixInt32(number)
        } else {
            mixByte(0)
        }
    }

    mutating func mixString(_ string: String) {
        for byte in string.utf8 {
            mixByte(byte)
        }
        mixByte(0xff)
    }

    mutating func mixOptionalString(_ string: String?) {
        if let string {
            mixByte(1)
            mixString(string)
        } else {
            mixByte(0)
        }
    }

    mutating func mixQuantizedRect(_ rect: QuantizedQuartzRect) {
        mixInt(rect.xPt)
        mixInt(rect.yPt)
        mixInt(rect.widthPt)
        mixInt(rect.heightPt)
    }
}

public struct AXObservedNotificationBatch: Sendable, Equatable, Codable {
    public var notifications: [String]
    public var firstReceivedAtContinuousTicks: UInt64?

    public init(notifications: [String] = [], firstReceivedAtContinuousTicks: UInt64? = nil) {
        self.notifications = notifications
        self.firstReceivedAtContinuousTicks = firstReceivedAtContinuousTicks
    }

    public static let empty = AXObservedNotificationBatch()
}

public enum PostActionVerificationOutcome: Sendable, Equatable, Codable {
    case verifiedDelta(
        axChanged: Bool,
        pixelROIChanged: Bool,
        observedAXNotifications: [String],
        elapsedNanoseconds: UInt64
    )
    case zeroDeltaAttempt1RetryWithTightROI(
        retryFocusRectQuartzPt: CGRect,
        elapsedNanoseconds: UInt64
    )
    case stalledPauseAfterTwoStrikes(elapsedNanoseconds: UInt64)
    case aborted
}

/// Unfair-lock registry of Skydive-owned CGWindowIDs (HUD, Settings, Onboarding, all per-screen
/// SkydiveOverlayWindows, and all 24x24 SkydiveOverlayDismissPanels) read by ScreenCaptureService.
public final class ExcludedWindowBox: Sendable {
    private let lock: OSAllocatedUnfairLock<Set<UInt32>>

    public init(initialWindowIDs: Set<UInt32> = []) {
        self.lock = OSAllocatedUnfairLock(initialState: initialWindowIDs)
    }

    public func read() -> Set<UInt32> {
        lock.withLock { $0 }
    }

    public func write(_ windowIDs: Set<UInt32>) {
        lock.withLock { $0 = windowIDs }
    }

    public func insert(_ windowIDs: Set<UInt32>) {
        lock.withLock { $0.formUnion(windowIDs) }
    }

    public func insert(_ windowID: UInt32) {
        _ = lock.withLock { $0.insert(windowID) }
    }

    public func remove(_ windowIDs: Set<UInt32>) {
        lock.withLock { $0.subtract(windowIDs) }
    }

    public func remove(_ windowID: UInt32) {
        _ = lock.withLock { $0.remove(windowID) }
    }
}
